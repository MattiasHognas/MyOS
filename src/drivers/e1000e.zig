//! Intel e1000e -- the GbE card QEMU emulates (`-device e1000e`, an
//! 82574L) and real machines have, under the same interface as
//! virtio-net (`net/netdev.zig`): registers in a BAR0 of memory, a
//! receive ring and a transmit ring of 16-byte legacy descriptors in
//! the kernel's memory, and MSI-X interrupts (one vector, for the
//! receive queue and for link changes).
//!
//! Frames go through the two rings: buffers are posted for the device
//! to fill (receive) and a frame is handed a descriptor to send
//! (transmit). The device interrupts through MSI-X when it has used a
//! receive buffer or when the link changed; the interrupt only wakes
//! the card's thread, which takes the frames and gives them to whoever
//! listens, as in `virtio_net.zig` and as Linux's NAPI does: the
//! protocols run on that thread's own stack, not on top of whatever
//! the interrupt landed on. Transmit completions are looked at when
//! sending, not on an interrupt of their own.
//!
//! The rings follow the device's own arithmetic (its registers, and
//! the code QEMU and Linux run): the driver posts a descriptor by
//! filling it and telling the device the slot's number (`RDT`, `TDT`);
//! the device works from its head (`RDH`, `TDH`) up to that number. A
//! transmit descriptor asks for its write-back (`RS`), so the driver
//! sees the slot is done (`DD`) when it comes to send again.

const std = @import("std");

const apic = @import("../arch/x86_64/apic.zig");
const idt = @import("../arch/x86_64/idt.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const msix = @import("msix.zig");
const pci = @import("pci.zig");
const netdev = @import("../kernel/net/netdev.zig");
const pmm = @import("../kernel/pmm.zig");
const SpinLock = @import("../kernel/sync/spinlock.zig").SpinLock;
const thread = @import("../kernel/thread.zig");
const cpu = @import("../arch/x86_64/cpu.zig");

const log = std.log.scoped(.e1000e);

/// The interrupt vector: the receive queue's and the link changes'.
pub const VECTOR: u8 = 61;

const VENDOR: u16 = 0x8086;
/// The 82574L and its 82574LA: what QEMU emulates. Other e1000e-family
/// ids (I210, I218, I219) share the registers below; they are added
/// when a machine to try them on is.
const IDS = [_]u16{ 0x10D3, 0x10F6 };

/// What the PCI core matches this driver against.
pub const MATCH: pci.Match = .{ .ids = .{ .vendor = VENDOR, .ids = &IDS } };

// Registers, in the BAR0 of memory (Intel's 82574 datasheet, as Linux's
// `regs.h` and QEMU's model have them).
const CTRL = 0x00000;
const STATUS = 0x00008;
const CTRL_EXT = 0x00018;
const ICR = 0x000C0;
const IMS = 0x000D0;
const EIAC = 0x000DC;
const IVAR = 0x000E4;
const RCTL = 0x00100;
const TCTL = 0x00400;
const RDBAL = 0x02800;
const RDLEN = 0x02808;
const RDH = 0x02810;
const RDT = 0x02818;
const TDBAL = 0x03800;
const TDLEN = 0x03808;
const TDH = 0x03810;
const TDT = 0x03818;
const RA = 0x05400; // the device's address: the low half at +0, the high at +4

const CTRL_RST = 0x0400_0000; // the global reset, as the device does it
const CTRL_EXT_IAME = 0x0800_0000; // the mask keeps its causes when told

const STATUS_LU = 0x0000_0002; // link up

// Causes and their masks: the same bits in ICR (cause) and IMS (mask).
const ICR_RXQ0 = 0x0010_0000; // a frame is in the receive ring
const ICR_TXQ0 = 0x0040_0000; // a transmit descriptor was written back
const ICR_OTHER = 0x0100_0000; // the causes below, gathered (the link change among them)

const RCTL_EN = 0x0000_0002;
const RCTL_UPE = 0x0000_0008; // unicast promiscuous: every frame in
const RCTL_BAM = 0x0000_8000; // broadcast
const RCTL_SECRC = 0x0400_0000; // the Ethernet CRC is stripped

const TCTL_EN = 0x0000_0002;
const TCTL_PSP = 0x0000_0008; // short frames are padded

// A transmit descriptor's command and done bits (the low and the high
// halves of the descriptor's second word).
const TXD_CMD_EOP = 0x0100_0000;
const TXD_CMD_IFCS = 0x0200_0000;
const TXD_CMD_RS = 0x0800_0000;
const TXD_STAT_DD = 0x0000_0001;

const RXD_STAT_DD = 0x01;
const RXD_STAT_EOP = 0x02;

/// Slots of each ring: 64 descriptors of 16 bytes in one page. The
/// device works from its head up to the number the driver tells it, so
/// one slot of the 64 is always the gap between "full" and "empty":
/// 63 descriptors in flight, as on the hardware.
const RING_SLOTS = 64;
const DESC_LEN = 16;
const BUF_LEN = 2048;

/// A receive descriptor, as the device writes it back: the buffer's
/// address, the length of the frame in it, and the done bit.
const RxDesc = extern struct {
    addr: u64,
    length: u16,
    csum: u16,
    status: u8,
    errors: u8,
    special: u16,
};

/// A transmit descriptor: the buffer's address, its length and the
/// commands in the low half, the done bit the device writes in the
/// high half.
const TxDesc = extern struct {
    addr: u64,
    lower: u32,
    upper: u32,
};

var mmio: [*]volatile u8 = undefined;

pub var mac: [6]u8 = @splat(0);
pub var ready: bool = false;

var rx_descs: [*]volatile RxDesc = undefined;
var rx_bufs: [RING_SLOTS]u64 = undefined;
/// The descriptor looked at last, of the ones the device has used.
var rx_seen: u16 = 0;
var rx_lock: SpinLock = .{ .rank = .net_rx };

var tx_descs: [*]volatile TxDesc = undefined;
var tx_bufs: [RING_SLOTS]u64 = undefined;
/// Transmit slots handed to the device and not given back.
var tx_busy: [RING_SLOTS]bool = @splat(false);
/// The transmit slot posted next: the slots go in order, as the device
/// takes them in order.
var tx_next: u16 = 0;
var tx_lock: SpinLock = .{};

/// Frames received, to whoever listens (`netdev.zig`): called on the
/// card's thread, the frame valid only during the call.
pub var receiver: ?*const fn (frame: []const u8) void = null;
/// Who is told when the link goes down or comes up (`netdev.zig`): on
/// the card's thread, with no lock held.
pub var link_changed: ?*const fn (up: bool) void = null;

fn rd32(off: usize) u32 {
    return @as(*volatile u32, @ptrCast(@alignCast(mmio + off))).*;
}
fn wr32(off: usize, v: u32) void {
    @as(*volatile u32, @ptrCast(@alignCast(mmio + off))).* = v;
}
fn wr64(off: usize, v: u64) void {
    wr32(off, @truncate(v));
    wr32(off + 4, @truncate(v >> 32));
}

fn bump(field: *u64) void {
    _ = @atomicRmw(u64, field, .Add, 1, .monotonic);
}

/// Bring the e1000e device `d` up: false if it cannot be used.
pub fn init(d: pci.Device) bool {
    pci.enableBusMaster(d);
    mmio = @ptrFromInt(vmm.mapMmio(pci.bar(d, 0), 128 * 1024));

    // Reset, then the device's own address.
    wr32(CTRL, CTRL_RST);
    const ral = rd32(RA);
    const rah = rd32(RA + 4);
    mac[0] = @truncate(ral);
    mac[1] = @truncate(ral >> 8);
    mac[2] = @truncate(ral >> 16);
    mac[3] = @truncate(ral >> 24);
    mac[4] = @truncate(rah);
    mac[5] = @truncate(rah >> 8);

    // One MSI-X vector for the receive queue and the link changes.
    const table = msix.find(d) orelse return fail("no MSI-X");
    idt.register(VECTOR, onInterrupt);
    msix.route(table, 0, VECTOR, apic.id());
    msix.enable(table);

    // Where the vector of each cause is: all of them vector 0. An entry
    // is the slot's number with the valid bit; the receive queue's is
    // the first of the register, the other causes' the fifth.
    const valid = 0x8;
    wr32(IVAR, valid | (valid << 16));
    wr32(IVAR + 4, 0);
    // The causes are cleared from ICR when the vector is told of them,
    // and the mask keeps its causes: the thread looks at the rings,
    // not at the mask.
    wr32(EIAC, ICR_RXQ0 | ICR_TXQ0 | ICR_OTHER);
    wr32(CTRL_EXT, CTRL_EXT_IAME);
    wr32(IMS, ICR_RXQ0 | ICR_OTHER);

    // The rings: descriptors in one page each, a buffer of 2 KiB for
    // each slot, two to a page -- one set of pages for each ring.
    const rx_page = pmm.allocZeroed() orelse return fail("no memory");
    const tx_page = pmm.allocZeroed() orelse return fail("no memory");
    rx_descs = @ptrCast(@alignCast(pmm.physToVirt(rx_page)));
    tx_descs = @ptrCast(@alignCast(pmm.physToVirt(tx_page)));
    var i: usize = 0;
    while (i < RING_SLOTS) : (i += 2) {
        const rx = pmm.allocZeroed() orelse return fail("no memory");
        const tx = pmm.allocZeroed() orelse return fail("no memory");
        rx_bufs[i] = rx;
        tx_bufs[i] = tx;
        if (i + 1 < RING_SLOTS) {
            rx_bufs[i + 1] = rx + BUF_LEN;
            tx_bufs[i + 1] = tx + BUF_LEN;
        }
    }
    wr64(RDBAL, rx_page);
    wr32(RDLEN, RING_SLOTS * DESC_LEN);
    wr32(RDH, 0);
    wr64(TDBAL, tx_page);
    wr32(TDLEN, RING_SLOTS * DESC_LEN);
    wr32(TDH, 0);

    // Every receive slot offered to the device, the last one told of.
    for (0..RING_SLOTS) |k| {
        rx_descs[k] = .{ .addr = rx_bufs[k], .length = 0, .csum = 0, .status = 0, .errors = 0, .special = 0 };
    }
    asm volatile ("" ::: .{ .memory = true });
    wr32(RDT, RING_SLOTS - 1);

    wr32(TCTL, TCTL_EN | TCTL_PSP);
    wr32(RCTL, RCTL_EN | RCTL_UPE | RCTL_BAM | RCTL_SECRC);

    link_seen = linkUp();
    rx_thread = thread.spawn(rxWorker, null) catch return fail("no thread for it");
    ready = true;
    log.info("{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}, link {s}", .{ mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], if (linkUp()) "up" else "down" });
    return true;
}

fn fail(why: []const u8) bool {
    log.warn("cannot use the device: {s}", .{why});
    return false;
}

/// The card as the network device table knows it: what the driver
/// delivers through, so its frames arrive as its own.
var card: ?*netdev.Device = null;

fn deliverFrame(frame: []const u8) void {
    if (card) |c| netdev.deliver(c, frame);
}

fn linkToNetdev(up: bool) void {
    if (card) |c| netdev.linkChanged(c, up);
}

/// What the PCI core calls when the e1000e turns up: bring it up, and
/// register it as a card of its own, so its frames are delivered for it
/// and not for the first device there is.
pub fn probe(d: pci.Device, boot: pci.Boot) void {
    _ = boot;
    if (!init(d)) return;
    card = netdev.register(.{
        .name = "e1000e0",
        .mac = mac,
        .send = send,
        .link_up = linkUp,
        .poll = poll,
    });
    receiver = deliverFrame;
    link_changed = linkToNetdev;
}

/// Whether the cable is in.
pub fn linkUp() bool {
    return rd32(STATUS) & STATUS_LU != 0;
}

pub const SendError = error{ NotReady, TooLong, Busy };

/// Send `frame` (an Ethernet frame, without its checksum).
pub fn send(frame: []const u8) SendError!void {
    if (!ready) return error.NotReady;
    if (frame.len > BUF_LEN) return error.TooLong;
    const held = tx_lock.acquire();
    defer tx_lock.release(held);
    reclaimTx();
    var busy: usize = 0;
    for (tx_busy) |b| {
        if (b) busy += 1;
    }
    // One slot of the 64 is the gap between "full" and "empty", as in
    // the receive ring: the device works from its head up to the tail.
    if (busy >= RING_SLOTS - 1) return error.Busy;
    const slot = tx_next;
    tx_next = @intCast((@as(usize, slot) + 1) % RING_SLOTS);
    const buf: [*]u8 = pmm.physToVirt(tx_bufs[slot]);
    @memcpy(buf[0..frame.len], frame);
    tx_descs[slot].addr = tx_bufs[slot];
    tx_descs[slot].lower = @as(u32, @intCast(frame.len)) | TXD_CMD_EOP | TXD_CMD_IFCS | TXD_CMD_RS;
    tx_descs[slot].upper = 0;
    tx_busy[slot] = true;
    asm volatile ("" ::: .{ .memory = true });
    wr32(TDT, tx_next);
}

/// Transmit slots the device has given back: free again.
fn reclaimTx() void {
    for (0..RING_SLOTS) |k| {
        if (tx_busy[k] and tx_descs[k].upper & TXD_STAT_DD != 0) tx_busy[k] = false;
    }
}

/// The card's thread (tests keep it to a CPU), as in `virtio_net.zig`.
pub var rx_thread: ?*thread.Thread = null;

/// Frames taken in one round before the card's thread lets others run.
pub const BUDGET = 64;

/// Whether the card's thread has work to do: set by the interrupt.
var scheduled: std.atomic.Value(bool) = .init(false);
/// The link changed (the device said so): the thread reads it.
var config_pending: std.atomic.Value(bool) = .init(false);
/// The link state the thread saw last.
var link_seen: bool = true;

/// What the card did, counted from boot, for tests and the benchmark.
pub var stats: struct {
    /// Interrupts taken.
    interrupts: u64 = 0,
    /// Frames taken from the receive ring.
    frames: u64 = 0,
    /// Rounds of at most `BUDGET` frames.
    rounds: u64 = 0,
    /// Rounds that used all of their budget: more was waiting.
    budget_spent: u64 = 0,
    /// The most frames one round took.
    most_in_round: u64 = 0,
    /// Link changes seen.
    link_changes: u64 = 0,
} = .{};

/// The receive queue's interrupt (Linux's `skb_recv_done` and
/// `napi_schedule`), and the link's.
fn onInterrupt(_: *idt.Frame) void {
    bump(&stats.interrupts);
    // The causes are cleared from ICR when the vector is told of them
    // (EIAC): the handler looks at the rings and the link, not at ICR.
    scheduled.store(true, .release);
    config_pending.store(true, .release);
    if (rx_thread) |t| thread.wake(t);
}

fn rxWorker() void {
    _ = cpu.saveAndDisableInterrupts(); // `block` wants them off
    while (true) {
        while (!scheduled.load(.acquire) and !config_pending.load(.acquire)) thread.block();
        cpu.restoreInterrupts(1 << 9);
        if (config_pending.swap(false, .acq_rel)) linkCheck();
        if (scheduled.load(.acquire)) pollLoop();
        _ = cpu.saveAndDisableInterrupts();
    }
}

fn pollLoop() void {
    while (true) {
        const n = pollSome(BUDGET);
        bump(&stats.rounds);
        if (n > @atomicLoad(u64, &stats.most_in_round, .monotonic)) @atomicStore(u64, &stats.most_in_round, n, .monotonic);
        if (n == BUDGET) {
            bump(&stats.budget_spent);
            thread.yieldIfWaiting();
            continue;
        }
        // Empty: give the queue up, then a last look, for a frame that
        // came in between (which no interrupt would announce).
        scheduled.store(false, .seq_cst);
        asm volatile ("mfence" ::: .{ .memory = true });
        if (rd32(RDH) == rx_seen) return;
        scheduled.store(true, .seq_cst);
    }
}

/// The link as the device says it is now, against what was seen last:
/// whoever listens is told of a change.
fn linkCheck() void {
    const up = linkUp();
    if (up == link_seen) return;
    link_seen = up;
    bump(&stats.link_changes);
    log.info("link {s}", .{if (up) "up" else "down"});
    if (link_changed) |f| f(up);
}

/// Take up to `limit` slots the device has used; how many it took.
fn pollSome(limit: usize) usize {
    if (!ready) return 0;
    const held = rx_lock.acquire();
    defer rx_lock.release(held);
    var given: u16 = 0;
    const head: u16 = @truncate(rd32(RDH));
    while (given < limit and rx_seen != head) : (rx_seen = (rx_seen + 1) % RING_SLOTS) {
        const d = &rx_descs[rx_seen];
        if (d.status & RXD_STAT_DD != 0 and d.status & RXD_STAT_EOP != 0 and d.length != 0) {
            bump(&stats.frames);
            if (receiver) |r| {
                const buf: [*]const u8 = pmm.physToVirt(rx_bufs[rx_seen]);
                r(buf[0..(d.length & 0x1FFF)]);
            }
        }
        // Offered again, at the slot the device comes back to.
        d.* = .{ .addr = rx_bufs[rx_seen], .length = 0, .csum = 0, .status = 0, .errors = 0, .special = 0 };
        asm volatile ("" ::: .{ .memory = true });
        wr32(RDT, rx_seen);
        given += 1;
    }
    return given;
}

/// Take what the device has received, a budget's worth, without waiting
/// for the interrupt (`netdev.Device.poll`).
pub fn poll() void {
    _ = pollSome(BUDGET);
}
