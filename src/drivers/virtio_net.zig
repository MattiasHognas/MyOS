//! virtio-net over PCI, the modern interface (virtio 1.x): the network
//! card QEMU and KVM give a guest without emulating real hardware
//! register by register (`docs/design-beyond-linux.md`, section 3).
//!
//! The device's registers are in its BARs, found through its vendor
//! capabilities (common configuration, notification, the device's own
//! configuration). Frames go through two split virtqueues in the kernel's
//! memory: queue 0 receives (buffers posted for the device to fill),
//! queue 1 transmits. Each buffer starts with a `virtio_net_hdr` of 12
//! bytes (no offloads asked for). The device interrupts through MSI-X
//! (`msix.zig`) when it has used receive buffers; the interrupt only wakes
//! the card's thread, which takes the frames and gives them to whoever
//! listens (`net/netdev.zig`), as Linux's NAPI does: the protocols run on
//! that thread's own stack, not on top of whatever the interrupt landed
//! on. The interrupt also turns itself off: the thread takes the frames
//! `BUDGET` at a time, with other threads of its CPU in between, until
//! the ring is empty, and only then turns it on again (`napiPoll`). A
//! flood costs an interrupt, not one per frame, and never the CPU.
//!
//! The device's configuration has an interrupt of its own (MSI-X entry
//! 1): when it comes, the thread reads the link state and tells whoever
//! listens of a change (`link_changed`: the stack, which stops sending
//! while the cable is out).

const std = @import("std");

const apic = @import("../arch/x86_64/apic.zig");
const idt = @import("../arch/x86_64/idt.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const msix = @import("msix.zig");
const pci = @import("pci.zig");
const driver = @import("driver.zig");
const netdev = @import("../kernel/net/netdev.zig");
const pmm = @import("../kernel/pmm.zig");
const SpinLock = @import("../kernel/sync/spinlock.zig").SpinLock;
const thread = @import("../kernel/thread.zig");
const timer = @import("../kernel/timer.zig");
const cpu = @import("../arch/x86_64/cpu.zig");

const log = std.log.scoped(.virtio_net);

/// The interrupt vector of the receive queue.
pub const RX_VECTOR: u8 = 56;
/// The interrupt vector of the device's configuration changes (the link).
pub const CONFIG_VECTOR: u8 = 59;

const VENDOR: u16 = 0x1AF4;
/// Transitional (also legacy) and modern-only virtio-net.
const IDS = [_]u16{ 0x1000, 0x1041 };

/// What the PCI core matches this driver against.
pub const MATCH: pci.Match = .{ .ids = .{ .vendor = VENDOR, .ids = &IDS } };

const CAP_VENDOR: u8 = 0x09;
const CFG_COMMON: u8 = 1;
const CFG_NOTIFY: u8 = 2;
const CFG_DEVICE: u8 = 4;

const STATUS_ACKNOWLEDGE: u8 = 1;
const STATUS_DRIVER: u8 = 2;
const STATUS_DRIVER_OK: u8 = 4;
const STATUS_FEATURES_OK: u8 = 8;
const STATUS_FAILED: u8 = 128;

const F_MAC: u6 = 5;
const F_STATUS: u6 = 16;
const F_VERSION_1: u6 = 32;

const HDR_LEN = 12;
const BUF_LEN = 2048;
/// Entries of each queue (the device may offer more).
const QUEUE_LEN = 128;

const DESC_F_WRITE: u16 = 2;

const Desc = extern struct { addr: u64, len: u32, flags: u16, next: u16 };
const UsedElem = extern struct { id: u32, len: u32 };

/// A split virtqueue: its descriptors, the ring the driver offers buffers
/// in (available) and the one the device gives them back in (used).
const Queue = struct {
    index: u16,
    size: u16,
    desc: [*]volatile Desc,
    avail_flags: *volatile u16,
    avail_idx: *volatile u16,
    avail_ring: [*]volatile u16,
    used_idx: *volatile u16,
    used_ring: [*]volatile UsedElem,
    /// The used ring's index looked at last.
    seen: u16 = 0,
    notify: *volatile u16,
    /// One buffer (a page half) for each descriptor.
    buffers: [QUEUE_LEN]u64 = undefined,
};

var common: [*]volatile u8 = undefined;
var device_cfg: [*]volatile u8 = undefined;
var notify_base: usize = 0;
var notify_multiplier: u32 = 0;

var rx: Queue = undefined;
var tx: Queue = undefined;
/// Transmit buffers in use (handed to the device and not given back).
var tx_busy: [QUEUE_LEN]bool = @splat(false);
var tx_lock: SpinLock = .{};
var rx_lock: SpinLock = .{ .rank = .net_rx };

pub var mac: [6]u8 = @splat(0);
pub var ready: bool = false;
var has_status: bool = false;

/// Frames received, to whoever listens (`netdev.zig`): called from the
/// interrupt, with the frame (without the virtio header) valid only
/// during the call.
pub var receiver: ?*const fn (frame: []const u8) void = null;

fn rd8(base: [*]volatile u8, off: usize) u8 {
    return base[off];
}
fn rd16(base: [*]volatile u8, off: usize) u16 {
    return @as(*volatile u16, @ptrCast(@alignCast(base + off))).*;
}
fn rd32(base: [*]volatile u8, off: usize) u32 {
    return @as(*volatile u32, @ptrCast(@alignCast(base + off))).*;
}
fn wr8(base: [*]volatile u8, off: usize, v: u8) void {
    base[off] = v;
}
fn wr16(base: [*]volatile u8, off: usize, v: u16) void {
    @as(*volatile u16, @ptrCast(@alignCast(base + off))).* = v;
}
fn wr32(base: [*]volatile u8, off: usize, v: u32) void {
    @as(*volatile u32, @ptrCast(@alignCast(base + off))).* = v;
}
fn wr64(base: [*]volatile u8, off: usize, v: u64) void {
    wr32(base, off, @truncate(v));
    wr32(base, off + 4, @truncate(v >> 32));
}

// The common configuration's fields.
const C_DEVICE_FEATURE_SELECT = 0;
const C_DEVICE_FEATURE = 4;
const C_DRIVER_FEATURE_SELECT = 8;
const C_DRIVER_FEATURE = 12;
const C_CONFIG_MSIX = 16;
const C_DEVICE_STATUS = 20;
const C_QUEUE_SELECT = 22;
const C_QUEUE_SIZE = 24;
const C_QUEUE_MSIX = 26;
const C_QUEUE_ENABLE = 28;
const C_QUEUE_NOTIFY_OFF = 30;
const C_QUEUE_DESC = 32;
const C_QUEUE_DRIVER = 40;
const C_QUEUE_DEVICE = 48;

/// Map the structure a vendor capability of type `kind` points at.
fn mapCap(d: pci.Device, kind: u8, extra: ?*u32) ?usize {
    var at: u8 = 0;
    while (pci.findCap(d, CAP_VENDOR, at)) |cap| : (at = cap) {
        if (pci.read8(d, cap + 3) != kind) continue;
        const bar_index = pci.read8(d, cap + 4);
        const offset = pci.read32(d, cap + 8);
        const length = pci.read32(d, cap + 12);
        if (extra) |e| e.* = pci.read32(d, cap + 16);
        return vmm.mapMmio(pci.bar(d, bar_index) + offset, @max(length, 4));
    }
    return null;
}

/// Set up queue `index` in `q` (in place: a queue with its buffer list is
/// too large to be copied about on a kernel stack).
noinline fn setupQueue(q: *Queue, index: u16, writable: bool) !void {
    wr16(common, C_QUEUE_SELECT, index);
    const offered = rd16(common, C_QUEUE_SIZE);
    if (offered == 0) return error.NoQueue;
    const size: u16 = @min(offered, QUEUE_LEN);
    wr16(common, C_QUEUE_SIZE, size);
    // Descriptors in one page (16 bytes each); the available ring at the
    // start of a second, the used ring at its middle.
    const desc_page = pmm.allocZeroed() orelse return error.OutOfMemory;
    const rings_page = pmm.allocZeroed() orelse return error.OutOfMemory;
    const rings: [*]u8 = pmm.physToVirt(rings_page);
    q.* = .{
        .index = index,
        .size = size,
        .desc = @ptrCast(@alignCast(pmm.physToVirt(desc_page))),
        .avail_flags = @ptrCast(@alignCast(rings)),
        .avail_idx = @ptrCast(@alignCast(rings + 2)),
        .avail_ring = @ptrCast(@alignCast(rings + 4)),
        .used_idx = @ptrCast(@alignCast(rings + 2048 + 2)),
        .used_ring = @ptrCast(@alignCast(rings + 2048 + 4)),
        .notify = @ptrFromInt(notify_base + @as(usize, rd16(common, C_QUEUE_NOTIFY_OFF)) * notify_multiplier),
    };
    // A buffer for each descriptor: two to a page.
    var i: u16 = 0;
    while (i < size) : (i += 2) {
        const page = pmm.allocZeroed() orelse return error.OutOfMemory;
        q.buffers[i] = page;
        if (i + 1 < size) q.buffers[i + 1] = page + BUF_LEN;
    }
    for (0..size) |k| q.desc[k] = .{ .addr = q.buffers[k], .len = BUF_LEN, .flags = if (writable) DESC_F_WRITE else 0, .next = 0 };
    wr64(common, C_QUEUE_DESC, desc_page);
    wr64(common, C_QUEUE_DRIVER, rings_page);
    wr64(common, C_QUEUE_DEVICE, rings_page + 2048);
}

/// Bring the virtio-net device `d` up: false if it cannot be used.
pub fn init(d: pci.Device) bool {
    pci.enableBusMaster(d);
    common = @ptrFromInt(mapCap(d, CFG_COMMON, null) orelse return fail("no common configuration"));
    device_cfg = @ptrFromInt(mapCap(d, CFG_DEVICE, null) orelse return fail("no device configuration"));
    notify_base = mapCap(d, CFG_NOTIFY, &notify_multiplier) orelse return fail("no notification area");

    // Reset, then say who we are.
    wr8(common, C_DEVICE_STATUS, 0);
    while (rd8(common, C_DEVICE_STATUS) != 0) std.atomic.spinLoopHint();
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE);
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER);

    // Features: version 1 (the modern layout) is a must; the address and
    // the link state if offered; nothing else (no offloads).
    wr32(common, C_DEVICE_FEATURE_SELECT, 0);
    const low = rd32(common, C_DEVICE_FEATURE);
    wr32(common, C_DEVICE_FEATURE_SELECT, 1);
    const high = rd32(common, C_DEVICE_FEATURE);
    const offered = @as(u64, high) << 32 | low;
    if (offered & (@as(u64, 1) << F_VERSION_1) == 0) return fail("no virtio 1.0");
    var wanted: u64 = @as(u64, 1) << F_VERSION_1;
    if (offered & (@as(u64, 1) << F_MAC) != 0) wanted |= @as(u64, 1) << F_MAC;
    if (offered & (@as(u64, 1) << F_STATUS) != 0) wanted |= @as(u64, 1) << F_STATUS;
    has_status = wanted & (@as(u64, 1) << F_STATUS) != 0;
    wr32(common, C_DRIVER_FEATURE_SELECT, 0);
    wr32(common, C_DRIVER_FEATURE, @truncate(wanted));
    wr32(common, C_DRIVER_FEATURE_SELECT, 1);
    wr32(common, C_DRIVER_FEATURE, @truncate(wanted >> 32));
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK);
    if (rd8(common, C_DEVICE_STATUS) & STATUS_FEATURES_OK == 0) return fail("features refused");

    // Interrupts: the receive queue's on MSI-X entry 0, the configuration's
    // (if the device says what its link is) on entry 1, to the boot CPU.
    const table = msix.find(d) orelse return fail("no MSI-X");
    idt.register(RX_VECTOR, onInterrupt);
    msix.route(table, 0, RX_VECTOR, apic.id());
    const link_interrupt = has_status and table.size > 1;
    if (link_interrupt) {
        idt.register(CONFIG_VECTOR, onConfigInterrupt);
        msix.route(table, 1, CONFIG_VECTOR, apic.id());
    }
    msix.enable(table);
    wr16(common, C_CONFIG_MSIX, if (link_interrupt) 1 else 0xFFFF);
    if (link_interrupt and rd16(common, C_CONFIG_MSIX) != 1) log.warn("no interrupt for link changes: the link is read when asked", .{});

    setupQueue(&rx, 0, true) catch return fail("receive queue");
    wr16(common, C_QUEUE_MSIX, 0);
    if (rd16(common, C_QUEUE_MSIX) != 0) return fail("receive queue's interrupt refused");
    wr16(common, C_QUEUE_ENABLE, 1);
    setupQueue(&tx, 1, false) catch return fail("transmit queue");
    wr16(common, C_QUEUE_MSIX, 0xFFFF); // given back buffers are looked at when sending
    wr16(common, C_QUEUE_ENABLE, 1);

    if (wanted & (@as(u64, 1) << F_MAC) != 0) {
        for (&mac, 0..) |*b, i| b.* = rd8(device_cfg, i);
    }
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK);

    // Every receive buffer offered to the device.
    for (0..rx.size) |i| rx.avail_ring[i] = @intCast(i);
    asm volatile ("" ::: .{ .memory = true });
    rx.avail_idx.* = rx.size;
    asm volatile ("mfence" ::: .{ .memory = true });
    rx.notify.* = rx.index;

    link_seen = linkUp();
    rx_thread = thread.spawn(rxWorker, null) catch return fail("no thread for it");
    ready = true;
    log.info("{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}, link {s}", .{ mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], if (linkUp()) "up" else "down" });
    return true;
}

fn fail(why: []const u8) bool {
    log.warn("cannot use the device: {s}", .{why});
    if (@intFromPtr(common) != 0) wr8(common, C_DEVICE_STATUS, STATUS_FAILED);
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

/// What the PCI core calls when the virtio-net device turns up: bring it
/// up, and register it as a card of its own, so its frames are delivered
/// for it and not for the first device there is.
pub fn probe(api: *const driver.Api, d: pci.Device, boot: pci.Boot) void {
    _ = api;
    _ = boot;
    if (!init(d)) return;
    card = netdev.register(.{
        .name = "virtio0",
        .mac = mac,
        .send = send,
        .link_up = linkUp,
        .poll = poll,
    });
    receiver = deliverFrame;
    link_changed = linkToNetdev;
}

/// Whether the cable is in (always, if the device does not say).
pub fn linkUp() bool {
    if (!has_status) return true;
    return rd16(device_cfg, 6) & 1 != 0;
}

pub const SendError = error{ NotReady, TooLong, Busy };

/// Send `frame` (an Ethernet frame, without its checksum).
pub fn send(frame: []const u8) SendError!void {
    if (!ready) return error.NotReady;
    if (frame.len > BUF_LEN - HDR_LEN) return error.TooLong;
    const held = tx_lock.acquire();
    defer tx_lock.release(held);
    reclaimTx();
    const slot = for (0..tx.size) |i| {
        if (!tx_busy[i]) break i;
    } else return error.Busy;
    tx_busy[slot] = true;
    const buf: [*]u8 = pmm.physToVirt(tx.buffers[slot]);
    @memset(buf[0..HDR_LEN], 0);
    @memcpy(buf[HDR_LEN..][0..frame.len], frame);
    tx.desc[slot].len = @intCast(HDR_LEN + frame.len);
    tx.desc[slot].flags = 0;
    const at = tx.avail_idx.*;
    tx.avail_ring[at % tx.size] = @intCast(slot);
    asm volatile ("" ::: .{ .memory = true });
    tx.avail_idx.* = at +% 1;
    asm volatile ("mfence" ::: .{ .memory = true });
    tx.notify.* = tx.index;
}

/// Transmit buffers the device has given back: free again.
fn reclaimTx() void {
    while (tx.seen != tx.used_idx.*) : (tx.seen +%= 1) {
        const e = tx.used_ring[tx.seen % tx.size];
        tx_busy[e.id % tx.size] = false;
    }
}

/// The card's thread (tests keep it to a CPU).
pub var rx_thread: ?*thread.Thread = null;

/// Frames taken in one round before the card's thread lets others run:
/// Linux's NAPI weight (`NAPI_POLL_WEIGHT`, 64), and never more. Linux
/// also ends a round of all its cards at 300 frames (`netdev_budget`);
/// with one card and a look at the CPU's queue after every 64, this is
/// stricter.
pub const BUDGET = 64;

/// The available ring's flag that asks the device for no interrupt when it
/// uses a buffer (virtio 1.x, 2.7.7: without `VIRTIO_F_EVENT_IDX` a hint
/// the device may ignore; QEMU honours it). Memory, not a register: no
/// exit to the hypervisor to set or clear it.
const AVAIL_F_NO_INTERRUPT: u16 = 1;

/// Whether the card's thread has the receive queue: set by the interrupt
/// (which turns the queue's interrupt off as it sets it), cleared by the
/// thread when the ring is empty and the interrupt is on again (Linux's
/// `NAPI_STATE_SCHED`). While it is set no interrupt is asked for: a
/// flood costs one interrupt, not one per frame.
var scheduled: std.atomic.Value(bool) = .init(false);
/// The device's configuration changed (its own interrupt): the thread
/// reads the link state.
var config_pending: std.atomic.Value(bool) = .init(false);
/// The link state the thread saw last.
var link_seen: bool = true;

/// For tests: the card's thread takes nothing in while this is set, as
/// on a CPU busy with other work; frames wait in the ring.
pub var hold: std.atomic.Value(bool) = .init(false);

/// What the receive side did, counted from boot, for tests and the
/// benchmark. Each change of the queue's interrupt is counted: when the
/// card's thread is idle, `irq_off == irq_on`.
pub var stats: struct {
    /// Receive interrupts taken.
    interrupts: u64 = 0,
    /// Frames taken from the receive ring.
    frames: u64 = 0,
    /// The queue's interrupt turned off (the thread given the queue).
    irq_off: u64 = 0,
    /// Turned on again (the ring empty).
    irq_on: u64 = 0,
    /// Rounds of at most `BUDGET` frames.
    rounds: u64 = 0,
    /// Rounds that used all of their budget: more was waiting.
    budget_spent: u64 = 0,
    /// Frames found in the ring just after the interrupt came back on:
    /// off again and another round, with no interrupt.
    rearmed_busy: u64 = 0,
    /// The most frames one round took.
    most_in_round: u64 = 0,
    /// Configuration interrupts taken.
    config_interrupts: u64 = 0,
    /// Times the link went down or came up.
    link_changes: u64 = 0,
} = .{};

fn bump(field: *u64) void {
    _ = @atomicRmw(u64, field, .Add, 1, .monotonic);
}

/// Who is told when the link goes down or comes up (`netdev.zig`): on the
/// card's thread, with no lock held.
pub var link_changed: ?*const fn (up: bool) void = null;

/// The receive queue's interrupt (Linux's `skb_recv_done` and
/// `napi_schedule`): unless the card's thread has the queue already, the
/// queue's interrupt goes off and the thread is woken.
fn onInterrupt(_: *idt.Frame) void {
    bump(&stats.interrupts);
    if (scheduled.swap(true, .acq_rel)) return; // (the device did not take the hint)
    rx.avail_flags.* = AVAIL_F_NO_INTERRUPT;
    bump(&stats.irq_off);
    if (rx_thread) |t| thread.wake(t);
}

/// The configuration-change interrupt: the thread looks at the link.
fn onConfigInterrupt(_: *idt.Frame) void {
    bump(&stats.config_interrupts);
    config_pending.store(true, .release);
    if (rx_thread) |t| thread.wake(t);
}

/// The card's thread: the link when the device says it changed, and the
/// receive queue while it has it.
fn rxWorker() void {
    _ = cpu.saveAndDisableInterrupts(); // `block` wants them off
    while (true) {
        while (!scheduled.load(.acquire) and !config_pending.load(.acquire)) thread.block();
        cpu.restoreInterrupts(1 << 9);
        if (config_pending.swap(false, .acq_rel)) linkCheck();
        if (scheduled.load(.acquire)) napiPoll();
        _ = cpu.saveAndDisableInterrupts();
    }
}

/// Take frames, `BUDGET` a round, with the queue's interrupt off, until the
/// ring is empty; then the interrupt goes back on and the ring is looked
/// at once more, for a frame that came in between (which no interrupt
/// would announce). After a round that used its whole budget, a thread
/// waiting for this CPU runs first: a flood takes the card's thread's
/// turns, never the CPU.
fn napiPoll() void {
    while (true) {
        while (hold.load(.acquire)) timer.sleepTicks(1);
        const n = pollSome(BUDGET);
        bump(&stats.rounds);
        if (n > @atomicLoad(u64, &stats.most_in_round, .monotonic)) @atomicStore(u64, &stats.most_in_round, n, .monotonic);
        if (n == BUDGET) {
            bump(&stats.budget_spent);
            thread.yieldIfWaiting();
            continue;
        }
        // Empty: the interrupt on again, then a last look. (A full fence
        // between the two: the device writes the used index, then reads
        // the flag; this writes the flag, then reads the index.)
        rx.avail_flags.* = 0;
        bump(&stats.irq_on);
        scheduled.store(false, .seq_cst);
        asm volatile ("mfence" ::: .{ .memory = true });
        if (waiting() == 0) return;
        // The interrupt took the queue meanwhile, and woke this thread.
        if (scheduled.swap(true, .acq_rel)) return;
        rx.avail_flags.* = AVAIL_F_NO_INTERRUPT;
        bump(&stats.irq_off);
        bump(&stats.rearmed_busy);
    }
}

/// Frames waiting in the receive ring, not taken yet.
pub fn waiting() u16 {
    if (!ready) return 0;
    return rx.used_idx.* -% @atomicLoad(u16, &rx.seen, .monotonic);
}

/// Whether the receive queue's interrupt is on, the card's thread idle, as
/// between floods.
pub fn interruptOn() bool {
    return !scheduled.load(.acquire) and rx.avail_flags.* == 0;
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

/// Take up to `limit` frames the device has received; how many it took.
fn pollSome(limit: usize) usize {
    if (!ready) return 0;
    const held = rx_lock.acquire();
    defer rx_lock.release(held);
    var given: u16 = 0;
    while (given < limit and rx.seen != rx.used_idx.*) : (rx.seen +%= 1) {
        const e = rx.used_ring[rx.seen % rx.size];
        const id: u16 = @intCast(e.id % rx.size);
        const buf: [*]const u8 = pmm.physToVirt(rx.buffers[id]);
        if (e.len > HDR_LEN) {
            bump(&stats.frames);
            if (receiver) |r| r(buf[HDR_LEN..e.len]);
        }
        // Offered again.
        rx.desc[id].len = BUF_LEN;
        rx.desc[id].flags = DESC_F_WRITE;
        rx.avail_ring[(rx.avail_idx.* +% given) % rx.size] = id;
        given += 1;
    }
    if (given != 0) {
        asm volatile ("" ::: .{ .memory = true });
        rx.avail_idx.* = rx.avail_idx.* +% given;
        asm volatile ("mfence" ::: .{ .memory = true });
        rx.notify.* = rx.index;
    }
    return given;
}

/// Take what the device has received, a budget's worth, without waiting
/// for the interrupt (`netdev.Device.poll`).
pub fn poll() void {
    _ = pollSome(BUDGET);
}
