//! virtio-net over PCI, the modern interface (virtio 1.x): the network
//! card QEMU and KVM give a guest without emulating real hardware
//! register by register (`docs/decisions.md`, "The cards"). It is written
//! against the driver interface (`driver.zig`) and reaches nothing of the
//! kernel but that; it runs as a process (`virtio_net_main.zig`, the
//! interface's calls system calls, `driver_proc.zig`), never in the
//! kernel's ring.
//!
//! The device's registers are in its BARs, found through its vendor
//! capabilities in its configuration space (common configuration,
//! notification, the device's own configuration). Frames go through two
//! split virtqueues in memory for DMA: queue 0 receives (buffers posted
//! for the device to fill), queue 1 transmits. Each buffer starts with a
//! `virtio_net_hdr` of 12 bytes (no offloads asked for).
//!
//! The device's DMA goes through the IOMMU only when the driver accepts
//! `VIRTIO_F_ACCESS_PLATFORM` (QEMU: `iommu_platform=on`); without it the
//! device reads and writes physical memory by the addresses it is told,
//! past the IOMMU, so a device that does not offer it is not driven.
//!
//! MSI-X entry 0 for the receive queue, entry 1 for the device's
//! configuration (its link), each on a vector of the kernel's; the
//! interrupt only wakes the card's thread,
//! which takes the frames and gives them to whoever listens, as Linux's
//! NAPI does. The interrupt also turns the queue's interrupt off: the
//! thread takes the frames `BUDGET` at a time, letting others run in
//! between, until the ring is empty, and only then turns it on again
//! (`pollLoop`). A flood costs an interrupt, not one per frame. Transmit
//! completions are looked at when sending, not on an interrupt.

const std = @import("std");
const driver = @import("driver.zig");

/// The interface the driver's probe is handed: everything the card
/// reaches the kernel through.
var api: *const driver.Api = undefined;

const VENDOR: u16 = 0x1AF4;
/// Transitional (also legacy) and modern-only virtio-net.
const IDS = [_]u16{ 0x1000, 0x1041 };

/// What the PCI core matches this driver against.
pub const MATCH: driver.Match = .{ .ids = .{ .vendor = VENDOR, .ids = &IDS } };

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
/// The device's DMA goes through the platform's IOMMU.
const F_ACCESS_PLATFORM: u6 = 33;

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
    used_flags: *volatile u16,
    used_idx: *volatile u16,
    used_ring: [*]volatile UsedElem,
    /// The used ring's index looked at last.
    seen: u16 = 0,
    notify: *volatile u16,
    /// One buffer (a page half) for each descriptor: its bus address,
    /// which the device is told, and where the driver reaches it.
    buffers: [QUEUE_LEN]u64 = undefined,
    virt: [QUEUE_LEN][*]u8 = undefined,
};

var common: [*]volatile u8 = undefined;
var common_mapped = false;
var device_cfg: [*]volatile u8 = undefined;
var notify_base: usize = 0;
var notify_multiplier: u32 = 0;

var rx: Queue = undefined;
var tx: Queue = undefined;
/// Transmit buffers in use (handed to the device and not given back).
var tx_busy: [QUEUE_LEN]bool = @splat(false);
var tx_lock: ?*anyopaque = null;
var rx_lock: ?*anyopaque = null;

var mac: [6]u8 = @splat(0);
var ready: bool = false;
var has_status: bool = false;
/// The configuration has an interrupt of its own (MSI-X entry 1).
var config_own: bool = false;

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

/// No MSI-X vector: what a field of them says for "none".
const NO_VECTOR: u16 = 0xFFFF;

fn cfg8(d: driver.Device, off: u16) u8 {
    return @truncate(api.pci_config_read(d, off, 1));
}
fn cfg32(d: driver.Device, off: u16) u32 {
    return api.pci_config_read(d, off, 4);
}

/// Map the structure a vendor capability of type `kind` points at; its
/// fifth word (the notification's multiplier) in `extra`. Null if the
/// device has none, or its BAR is not memory.
fn mapCap(d: driver.Device, kind: u8, extra: ?*u32) ?usize {
    // The capability list, if the status register says there is one.
    if (api.pci_config_read(d, 0x06, 2) & 0x10 == 0) return null;
    var at: u16 = cfg8(d, 0x34) & 0xFC;
    var hops: usize = 0;
    while (at != 0 and hops < 48) : (hops += 1) {
        const id = cfg8(d, at);
        const next = cfg8(d, at + 1) & 0xFC;
        if (id == CAP_VENDOR and cfg8(d, at + 3) == kind) {
            const bar_index = cfg8(d, at + 4);
            if (bar_index >= 6) return null;
            const offset = cfg32(d, at + 8);
            const length = cfg32(d, at + 12);
            if (extra) |e| e.* = cfg32(d, at + 16);
            const base = api.pci_bar(d, bar_index);
            if (base == 0) return null;
            const mapped = api.map_registers(base + offset, @max(length, 4));
            return if (mapped == 0) null else mapped;
        }
        at = next;
    }
    return null;
}

/// Set up queue `index` in `q` (in place: a queue with its buffer list is
/// too large to be copied about on a stack).
noinline fn setupQueue(q: *Queue, index: u16, writable: bool) error{ NoQueue, OutOfMemory }!void {
    wr16(common, C_QUEUE_SELECT, index);
    const offered = rd16(common, C_QUEUE_SIZE);
    if (offered == 0) return error.NoQueue;
    const size: u16 = @min(offered, QUEUE_LEN);
    wr16(common, C_QUEUE_SIZE, size);
    // Descriptors in one page (16 bytes each); the available ring at the
    // start of a second, the used ring at its middle.
    const desc_page = api.alloc_page();
    if (desc_page == 0) return error.OutOfMemory;
    const rings_page = api.alloc_page();
    if (rings_page == 0) return error.OutOfMemory;
    const rings: [*]u8 = @ptrFromInt(api.page_address(rings_page));
    q.* = .{
        .index = index,
        .size = size,
        .desc = @ptrFromInt(api.page_address(desc_page)),
        .avail_flags = @ptrCast(@alignCast(rings)),
        .avail_idx = @ptrCast(@alignCast(rings + 2)),
        .avail_ring = @ptrCast(@alignCast(rings + 4)),
        .used_flags = @ptrCast(@alignCast(rings + 2048)),
        .used_idx = @ptrCast(@alignCast(rings + 2048 + 2)),
        .used_ring = @ptrCast(@alignCast(rings + 2048 + 4)),
        .notify = @ptrFromInt(notify_base + @as(usize, rd16(common, C_QUEUE_NOTIFY_OFF)) * notify_multiplier),
    };
    // A buffer for each descriptor: two to a page.
    var i: u16 = 0;
    while (i < size) : (i += 2) {
        const page = api.alloc_page();
        if (page == 0) return error.OutOfMemory;
        const virt: [*]u8 = @ptrFromInt(api.page_address(page));
        q.buffers[i] = page;
        q.virt[i] = virt;
        if (i + 1 < size) {
            q.buffers[i + 1] = page + BUF_LEN;
            q.virt[i + 1] = virt + BUF_LEN;
        }
    }
    for (0..size) |k| q.desc[k] = .{ .addr = q.buffers[k], .len = BUF_LEN, .flags = if (writable) DESC_F_WRITE else 0, .next = 0 };
    wr64(common, C_QUEUE_DESC, desc_page);
    wr64(common, C_QUEUE_DRIVER, rings_page);
    wr64(common, C_QUEUE_DEVICE, rings_page + 2048);
}

/// A line of log through the interface, formatted here.
fn logf(level: driver.Level, comptime fmt: []const u8, args: anytype) void {
    var buf: [128]u8 = undefined;
    const msg = std.mem.printSentinel(&buf, fmt, args, 0) catch
        std.mem.printSentinel(&buf, "(message too long)", .{}, 0) catch unreachable;
    api.log(level, msg.ptr);
}

/// Why the device could not be brought up, when it was the device's own
/// doing and starting the driver again would not change it.
pub var unusable: bool = false;

/// Bring the virtio-net device `d` up: false if it cannot be used.
fn init(d: driver.Device) bool {
    rx_lock = api.lock_new(.net_rx) orelse return fail("no lock");
    tx_lock = api.lock_new(.condition) orelse return fail("no lock");
    api.pci_bus_master(d);
    common = @ptrFromInt(mapCap(d, CFG_COMMON, null) orelse return failDevice("no common configuration"));
    common_mapped = true;
    device_cfg = @ptrFromInt(mapCap(d, CFG_DEVICE, null) orelse return failDevice("no device configuration"));
    notify_base = mapCap(d, CFG_NOTIFY, &notify_multiplier) orelse return failDevice("no notification area");

    // Reset, then say who we are.
    wr8(common, C_DEVICE_STATUS, 0);
    while (rd8(common, C_DEVICE_STATUS) != 0) std.atomic.spinLoopHint();
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE);
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER);

    // Features: version 1 (the modern layout) and the IOMMU are a must;
    // the address and the link state if offered; nothing else (no
    // offloads).
    wr32(common, C_DEVICE_FEATURE_SELECT, 0);
    const low = rd32(common, C_DEVICE_FEATURE);
    wr32(common, C_DEVICE_FEATURE_SELECT, 1);
    const high = rd32(common, C_DEVICE_FEATURE);
    const offered = @as(u64, high) << 32 | low;
    if (offered & (@as(u64, 1) << F_VERSION_1) == 0) return failDevice("no virtio 1.0");
    if (offered & (@as(u64, 1) << F_ACCESS_PLATFORM) == 0)
        return failDevice("its DMA does not go through the IOMMU (no VIRTIO_F_ACCESS_PLATFORM; QEMU: iommu_platform=on)");
    var wanted: u64 = @as(u64, 1) << F_VERSION_1 | @as(u64, 1) << F_ACCESS_PLATFORM;
    if (offered & (@as(u64, 1) << F_MAC) != 0) wanted |= @as(u64, 1) << F_MAC;
    if (offered & (@as(u64, 1) << F_STATUS) != 0) wanted |= @as(u64, 1) << F_STATUS;
    has_status = wanted & (@as(u64, 1) << F_STATUS) != 0;
    wr32(common, C_DRIVER_FEATURE_SELECT, 0);
    wr32(common, C_DRIVER_FEATURE, @truncate(wanted));
    wr32(common, C_DRIVER_FEATURE_SELECT, 1);
    wr32(common, C_DRIVER_FEATURE, @truncate(wanted >> 32));
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK);
    if (rd8(common, C_DEVICE_STATUS) & STATUS_FEATURES_OK == 0) return failDevice("features refused");

    // Interrupts, given out by the kernel: the receive queue's on MSI-X
    // entry 0, the configuration's (when the device says what its link
    // is) on entry 1. Where there is no second, the configuration's
    // comes on the first, and the link is read on each.
    if (!api.msix_setup(d, 0, onInterrupt)) return failDevice("no MSI-X");
    if (has_status) {
        config_own = api.msix_setup(d, 1, onConfigInterrupt);
        const vector: u16 = if (config_own) 1 else 0;
        wr16(common, C_CONFIG_MSIX, vector);
        if (rd16(common, C_CONFIG_MSIX) != vector) {
            logf(.warn, "no interrupt for link changes: the link is read when asked", .{});
            has_status = false;
            config_own = false;
        }
    } else wr16(common, C_CONFIG_MSIX, NO_VECTOR);

    setupQueue(&rx, 0, true) catch return fail("receive queue");
    wr16(common, C_QUEUE_MSIX, 0);
    if (rd16(common, C_QUEUE_MSIX) != 0) return failDevice("receive queue's interrupt refused");
    wr16(common, C_QUEUE_ENABLE, 1);
    setupQueue(&tx, 1, false) catch return fail("transmit queue");
    wr16(common, C_QUEUE_MSIX, NO_VECTOR); // given back buffers are looked at when sending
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
    rx_thread = api.thread_spawn(rxWorker) orelse return fail("no thread for it");
    ready = true;
    logf(.info, "{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}, link {s}", .{ mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], if (linkUp()) "up" else "down" });
    return true;
}

fn fail(why: []const u8) bool {
    logf(.warn, "cannot use the device: {s}", .{why});
    if (common_mapped) wr8(common, C_DEVICE_STATUS, STATUS_FAILED);
    return false;
}

/// The device cannot be driven as it is: no start again will change it.
fn failDevice(why: []const u8) bool {
    unusable = true;
    return fail(why);
}

/// The card as the kernel knows it: what the driver delivers through.
var card: ?*anyopaque = null;

/// What the card did, counted from its start: until the card is
/// registered here, then where the kernel can read it.
var own_counters: driver.NetCounters = .{};
var stats: *driver.NetCounters = &own_counters;

/// What the PCI core (or a driver program) calls for the device: check
/// the interface it is handed, bring the card up, and register it.
pub fn probe(api_: *const driver.Api, d: driver.Device, boot: driver.Boot) void {
    _ = boot;
    api = api_;
    if (api.version != driver.VERSION) {
        logf(.err, "driver interface version {d}, the card was written for {d}: not using it", .{ api.version, driver.VERSION });
        return;
    }
    if (!init(d)) return;
    if (api.netdev_register("virtio-net0", &mac, sendC, linkUpC, poll)) |c| {
        card = c;
        if (api.netdev_counters(c)) |shared| {
            shared.* = own_counters;
            stats = shared;
        }
    } else {
        _ = fail("no card slot");
    }
}

/// Whether the card was brought up and registered.
pub fn isUp() bool {
    return card != null;
}

/// Whether the cable is in (always, if the device does not say).
fn linkUp() bool {
    if (!has_status) return true;
    return rd16(device_cfg, 6) & 1 != 0;
}

fn linkUpC() callconv(.c) bool {
    return linkUp();
}

const SendError = error{ NotReady, TooLong, Busy };

/// Send `frame`: true when it was handed to the device.
fn sendC(data: [*]const u8, len: usize) callconv(.c) bool {
    send(data[0..len]) catch {
        bump(&stats.send_busy);
        return false;
    };
    bump(&stats.sent);
    return true;
}

/// Send `frame` (an Ethernet frame, without its checksum).
fn send(frame: []const u8) SendError!void {
    if (!ready) return error.NotReady;
    if (frame.len > BUF_LEN - HDR_LEN) return error.TooLong;
    const held = api.lock_acquire(tx_lock);
    defer api.lock_release(tx_lock, held);
    reclaimTx();
    const slot = for (0..tx.size) |i| {
        if (!tx_busy[i]) break i;
    } else return error.Busy;
    tx_busy[slot] = true;
    const buf = tx.virt[slot];
    @memset(buf[0..HDR_LEN], 0);
    @memcpy(buf[HDR_LEN..][0..frame.len], frame);
    tx.desc[slot].len = @intCast(HDR_LEN + frame.len);
    tx.desc[slot].flags = 0;
    const at = tx.avail_idx.*;
    tx.avail_ring[at % tx.size] = @intCast(slot);
    asm volatile ("" ::: .{ .memory = true });
    tx.avail_idx.* = at +% 1;
    asm volatile ("mfence" ::: .{ .memory = true });
    kick(&tx);
}

/// Transmit buffers the device has given back: free again.
fn reclaimTx() void {
    while (tx.seen != tx.used_idx.*) : (tx.seen +%= 1) {
        const e = tx.used_ring[tx.seen % tx.size];
        tx_busy[e.id % tx.size] = false;
    }
}

/// The card's thread, woken by the interrupt.
var rx_thread: ?*anyopaque = null;

/// Frames taken in one round before the card's thread lets others run:
/// Linux's NAPI weight (`NAPI_POLL_WEIGHT`, 64), and never more.
pub const BUDGET = 64;

/// The available ring's flag that asks the device for no interrupt when it
/// uses a buffer (virtio 1.x, 2.7.7: without `VIRTIO_F_EVENT_IDX` a hint
/// the device may ignore; QEMU honours it). Memory, not a register: no
/// exit to the hypervisor to set or clear it.
const AVAIL_F_NO_INTERRUPT: u16 = 1;

/// Whether the card's thread has the receive queue: set by the interrupt
/// (which turns the queue's interrupt off as it sets it), cleared by the
/// thread when the ring is empty and the interrupt is on again (Linux's
/// `NAPI_STATE_SCHED`).
var scheduled: std.atomic.Value(bool) = .init(false);
/// An interrupt came that may be the configuration's: the thread reads
/// the link.
var config_pending: std.atomic.Value(bool) = .init(false);
/// The link state the thread saw last.
var link_seen: bool = true;

fn bump(field: *u64) void {
    _ = @atomicRmw(u64, field, .Add, 1, .monotonic);
}

/// The interrupt (Linux's `skb_recv_done` and `napi_schedule`): unless
/// the card's thread has the queue already, the queue's interrupt goes
/// off and the thread is woken. Where the configuration has no vector
/// of its own, the link is looked at as well.
fn onInterrupt() callconv(.c) void {
    bump(&stats.interrupts);
    if (has_status and !config_own) config_pending.store(true, .release);
    if (!scheduled.swap(true, .acq_rel)) {
        rx.avail_flags.* = AVAIL_F_NO_INTERRUPT;
        bump(&stats.irq_off);
    }
    if (rx_thread) |t| api.thread_wake(t);
}

/// The configuration-change interrupt: the thread looks at the link.
fn onConfigInterrupt() callconv(.c) void {
    config_pending.store(true, .release);
    if (rx_thread) |t| api.thread_wake(t);
}

/// Whether the card's thread has work to do.
fn checkWaiting(_: ?*anyopaque) callconv(.c) bool {
    return scheduled.load(.acquire) or config_pending.load(.acquire);
}

/// The card's thread: the link when an interrupt came, and the receive
/// queue while it has it.
fn rxWorker() callconv(.c) void {
    while (true) {
        api.wait_while(checkWaiting, null);
        if (config_pending.swap(false, .acq_rel)) linkCheck();
        if (scheduled.load(.acquire)) pollLoop();
    }
}

/// Take frames, `BUDGET` a round, with the queue's interrupt off, until the
/// ring is empty; then the interrupt goes back on and the ring is looked
/// at once more, for a frame that came in between (which no interrupt
/// would announce). After a round that used its whole budget, others
/// run first: a flood takes the card's thread's turns, never the CPU.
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
        // Empty: the interrupt on again, then a last look. (A full fence
        // between the two: the device writes the used index, then reads
        // the flag; this writes the flag, then reads the index.)
        rx.avail_flags.* = 0;
        bump(&stats.irq_on);
        scheduled.store(false, .seq_cst);
        asm volatile ("mfence" ::: .{ .memory = true });
        if (rx.used_idx.* == rx.seen) return;
        // Frames came meanwhile, which no interrupt may announce.
        if (scheduled.swap(true, .acq_rel)) return;
        rx.avail_flags.* = AVAIL_F_NO_INTERRUPT;
        bump(&stats.irq_off);
        bump(&stats.rearmed_busy);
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

/// Take up to `limit` frames the device has received; how many it took.
fn pollSome(limit: usize) usize {
    if (!ready) return 0;
    const held = api.lock_acquire(rx_lock);
    defer api.lock_release(rx_lock, held);
    var given: u16 = 0;
    while (given < limit and rx.seen != rx.used_idx.*) : (rx.seen +%= 1) {
        const e = rx.used_ring[rx.seen % rx.size];
        const id: u16 = @intCast(e.id % rx.size);
        if (e.len > HDR_LEN and e.len <= BUF_LEN) {
            bump(&stats.frames);
            if (card) |c| api.netdev_deliver(c, rx.virt[id] + HDR_LEN, e.len - HDR_LEN);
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
        kick(&rx);
    }
    return given;
}

/// Take what the device has received, a budget's worth, without waiting
/// for the interrupt.
fn poll() callconv(.c) void {
    _ = pollSome(BUDGET);
}

/// The used ring's flag by which the device says it needs no
/// notification of buffers offered (virtio 1.x, 2.7.7: QEMU sets it on a
/// queue it is working through or that has buffers to spare).
const USED_F_NO_NOTIFY: u16 = 1;

/// Tell the device of buffers just offered in `q`, unless it said it
/// does not need to be (Linux's `virtqueue_kick_prepare` without
/// `VIRTIO_F_EVENT_IDX`): the notification is a register, a VM exit,
/// and the flag is memory. The caller's full fence is between its
/// write of the available index and this read of the flag.
fn kick(q: *Queue) void {
    if (q.used_flags.* & USED_F_NO_NOTIFY != 0) return;
    q.notify.* = q.index;
}
