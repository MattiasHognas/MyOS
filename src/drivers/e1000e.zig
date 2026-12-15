//! Intel e1000e -- the GbE card QEMU emulates (`-device e1000e`, an
//! 82574L) and real machines have. It is written against the driver
//! interface (`driver.zig`) and reaches nothing of the kernel but that:
//! registers in a BAR0 of memory, a receive ring and a transmit ring of
//! 16-byte legacy descriptors in memory for DMA, and MSI-X interrupts
//! (one vector, for the receive queue and for link changes). It runs as
//! a process (`e1000e_main.zig`, the interface's calls system calls,
//! `driver_proc.zig`), never in the kernel's ring.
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
const driver = @import("driver.zig");

/// The interface the kernel hands the driver's probe: everything the
/// card reaches the kernel through.
var api: *const driver.Api = undefined;

const VENDOR: u16 = 0x8086;
/// The 82574L and its 82574LA: what QEMU emulates. Other e1000e-family
/// ids (I210, I218, I219) share the registers below; they are added
/// when a machine to try them on is.
const IDS = [_]u16{ 0x10D3, 0x10F6 };

/// What the PCI core matches this driver against.
pub const MATCH: driver.Match = .{ .ids = .{ .vendor = VENDOR, .ids = &IDS } };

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

var mac: [6]u8 = @splat(0);
var ready: bool = false;

var rx_descs: [*]volatile RxDesc = undefined;
var rx_bufs: [RING_SLOTS]u64 = undefined;
/// The descriptor looked at last, of the ones the device has used.
var rx_seen: u16 = 0;
/// The receive queue's lock, of the kernel's: held while a frame is
/// given to the stack.
var rx_lock: ?*anyopaque = null;

var tx_descs: [*]volatile TxDesc = undefined;
var tx_bufs: [RING_SLOTS]u64 = undefined;
/// Transmit slots handed to the device and not given back.
var tx_busy: [RING_SLOTS]bool = @splat(false);
/// The transmit slot posted next: the slots go in order, as the device
/// takes them in order.
var tx_next: u16 = 0;
var tx_lock: ?*anyopaque = null;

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

/// A line of log through the interface, formatted here.
fn logf(level: driver.Level, comptime fmt: []const u8, args: anytype) void {
    var buf: [128]u8 = undefined;
    const msg = std.mem.printSentinel(&buf, fmt, args, 0) catch
        std.mem.printSentinel(&buf, "(message too long)", .{}, 0) catch unreachable;
    api.log(level, msg.ptr);
}

/// Bring the e1000e device `d` up: false if it cannot be used.
fn init(d: driver.Device) bool {
    rx_lock = api.lock_new(.net_rx) orelse return fail("no lock");
    tx_lock = api.lock_new(.condition) orelse return fail("no lock");
    api.pci_bus_master(d);
    mmio = @ptrFromInt(api.map_registers(api.pci_bar(d, 0), 128 * 1024));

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

    // One MSI-X vector for the receive queue and the link changes,
    // given out by the kernel and not fixed here.
    if (!api.msix_setup(d, 0, onInterrupt)) return fail("no MSI-X");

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
    const rx_page = api.alloc_page();
    if (rx_page == 0) return fail("no memory");
    const tx_page = api.alloc_page();
    if (tx_page == 0) return fail("no memory");
    const rx_virt: [*]u8 = @ptrFromInt(api.page_address(rx_page));
    const tx_virt: [*]u8 = @ptrFromInt(api.page_address(tx_page));
    rx_descs = @ptrCast(@alignCast(rx_virt));
    tx_descs = @ptrCast(@alignCast(tx_virt));
    var i: usize = 0;
    while (i < RING_SLOTS) : (i += 2) {
        const rx = api.alloc_page();
        if (rx == 0) return fail("no memory");
        const tx = api.alloc_page();
        if (tx == 0) return fail("no memory");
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
    rx_thread = api.thread_spawn(rxWorker) orelse return fail("no thread for it");
    ready = true;
    logf(.info, "{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}, link {s}", .{ mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], if (linkUp()) "up" else "down" });
    return true;
}

fn fail(why: []const u8) bool {
    logf(.warn, "cannot use the device: {s}", .{why});
    return false;
}

/// The card as the kernel's device table knows it: what the driver
/// delivers through, so its frames arrive as its own.
var card: ?*anyopaque = null;

/// What the PCI core calls when the e1000e turns up: check the
/// interface it is handed, bring the card up, and register it as a card
/// of its own, so its frames are delivered for it and not for the first
/// device there is.
pub fn probe(api_: *const driver.Api, d: driver.Device, boot: driver.Boot) void {
    _ = boot;
    api = api_;
    if (api.version != driver.VERSION) {
        logf(.err, "driver interface version {d}, the card was written for {d}: not using it", .{ api.version, driver.VERSION });
        return;
    }
    if (!init(d)) return;
    if (api.netdev_register("e1000e0", &mac, sendC, linkUp, poll)) |c| {
        card = c;
    } else {
        _ = fail("no card slot");
    }
}

/// Whether the card was brought up and registered.
pub fn isUp() bool {
    return card != null;
}

/// Whether the cable is in.
fn linkUp() callconv(.c) bool {
    return rd32(STATUS) & STATUS_LU != 0;
}

const SendError = error{ NotReady, TooLong, Busy };

/// Send `frame` (an Ethernet frame, without its checksum): true when
/// it was handed to the device.
fn sendC(data: [*]const u8, len: usize) callconv(.c) bool {
    send(data[0..len]) catch return false;
    return true;
}

/// Send `frame` (an Ethernet frame, without its checksum).
fn send(frame: []const u8) SendError!void {
    if (!ready) return error.NotReady;
    if (frame.len > BUF_LEN) return error.TooLong;
    const held = api.lock_acquire(tx_lock);
    defer api.lock_release(tx_lock, held);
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
    const buf: [*]u8 = @ptrFromInt(api.page_address(tx_bufs[slot]));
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

/// The card's thread, woken by the interrupt.
var rx_thread: ?*anyopaque = null;

/// Frames taken in one round before the card's thread lets others run.
const BUDGET = 64;

/// Whether the card's thread has work to do: set by the interrupt.
var scheduled: std.atomic.Value(bool) = .init(false);
/// The link changed (the device said so): the thread reads it.
var config_pending: std.atomic.Value(bool) = .init(false);
/// The link state the thread saw last.
var link_seen: bool = true;

/// What the card did, counted from boot.
var stats: struct {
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
fn onInterrupt() callconv(.c) void {
    bump(&stats.interrupts);
    // The causes are cleared from ICR when the vector is told of them
    // (EIAC): the handler looks at the rings and the link, not at ICR.
    scheduled.store(true, .release);
    config_pending.store(true, .release);
    if (rx_thread) |t| api.thread_wake(t);
}

/// Whether the card's thread has work to do: the interrupt set it, or
/// the link changed.
fn checkWaiting(_: ?*anyopaque) callconv(.c) bool {
    return scheduled.load(.acquire) or config_pending.load(.acquire);
}

fn rxWorker() callconv(.c) void {
    while (true) {
        api.wait_while(checkWaiting, null);
        if (config_pending.swap(false, .acq_rel)) linkCheck();
        if (scheduled.load(.acquire)) pollLoop();
    }
}

fn pollLoop() void {
    while (true) {
        const n = pollSome(BUDGET);
        bump(&stats.rounds);
        if (n > @atomicLoad(u64, &stats.most_in_round, .monotonic)) @atomicStore(u64, &stats.most_in_round, n, .monotonic);
        if (n == BUDGET) {
            bump(&stats.budget_spent);
            api.thread_yield();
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
    logf(.info, "link {s}", .{if (up) "up" else "down"});
    if (card) |c| api.netdev_link_changed(c, up);
}

/// Take up to `limit` slots the device has used; how many it took.
fn pollSome(limit: usize) usize {
    if (!ready) return 0;
    const held = api.lock_acquire(rx_lock);
    defer api.lock_release(rx_lock, held);
    var given: u16 = 0;
    const head: u16 = @truncate(rd32(RDH));
    while (given < limit and rx_seen != head) : (rx_seen = (rx_seen + 1) % RING_SLOTS) {
        const d = &rx_descs[rx_seen];
        if (d.status & RXD_STAT_DD != 0 and d.status & RXD_STAT_EOP != 0 and d.length != 0) {
            bump(&stats.frames);
            if (card) |c| {
                const n: usize = d.length & 0x1FFF;
                const buf: [*]const u8 = @ptrFromInt(api.page_address(rx_bufs[rx_seen]));
                api.netdev_deliver(c, buf, n);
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
/// for the interrupt.
fn poll() callconv(.c) void {
    _ = pollSome(BUDGET);
}
