//! virtio-input over PCI, the modern interface (virtio 1.x): QEMU's
//! `virtio-keyboard`, `virtio-mouse` and `virtio-tablet`, reported as
//! input devices (`/dev/input/event<N>`) as Linux's `virtio_input`
//! reports them. It is written against the driver interface
//! (`driver.zig`) and reaches nothing of the kernel but that; it runs as
//! a process (`virtio_input_main.zig`, the interface's calls system
//! calls, `driver_proc.zig`), one for each device, never in the kernel's
//! ring.
//!
//! The device speaks evdev already. Its configuration says what it is,
//! one question at a time (a select and a subselect written, the answer
//! read): its name and serial, its IDs, its properties, the codes it has
//! of each event type, and the range of each absolute axis. Its events
//! come on its first virtqueue as `struct virtio_input_event` (type,
//! code, value, little-endian), `SYN_REPORT` among them, and go to the
//! input layer as they are; each buffer is offered again once read. The
//! status queue, by which a driver would set the keyboard's lights on
//! the host, is not set up.
//!
//! The device's DMA goes through the IOMMU only when the driver accepts
//! `VIRTIO_F_ACCESS_PLATFORM` (QEMU: `iommu_platform=on`), so a device
//! that does not offer it is not driven (as virtio-net's).
//!
//! One interrupt (MSI-X entry 0), for the event queue; the driver's
//! thread, which waits for it, takes the events.

const std = @import("std");
const driver = @import("driver.zig");

/// The interface the driver's probe is handed.
var api: *const driver.Api = undefined;

const VENDOR: u16 = 0x1AF4;
/// virtio-input (device type 18), modern only.
const IDS = [_]u16{0x1052};

/// What a driver program declares it matches.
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

const F_VERSION_1: u6 = 32;
/// The device's DMA goes through the platform's IOMMU.
const F_ACCESS_PLATFORM: u6 = 33;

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

// The device configuration: `select`, `subsel`, `size`, then the answer.
const CFG_SELECT = 0;
const CFG_SUBSEL = 1;
const CFG_SIZE = 2;
const CFG_DATA = 8;

const SEL_ID_NAME: u8 = 0x01;
const SEL_ID_SERIAL: u8 = 0x02;
const SEL_ID_DEVIDS: u8 = 0x03;
const SEL_PROP_BITS: u8 = 0x10;
const SEL_EV_BITS: u8 = 0x11;
const SEL_ABS_INFO: u8 = 0x12;

// Event types, as evdev numbers them.
const EV_KEY = 0x01;
const EV_REL = 0x02;
const EV_ABS = 0x03;
const EV_MSC = 0x04;
const EV_SW = 0x05;
const EV_LED = 0x11;
const EV_SND = 0x12;
const EV_REP = 0x14;
const ABS_CNT = 64;
/// `BUS_VIRTUAL`, for a device that gives no IDs.
const BUS_VIRTUAL = 0x06;

const NO_VECTOR: u16 = 0xFFFF;
const DESC_F_WRITE: u16 = 2;
/// Entries of the event queue (the device may offer more).
const QUEUE_LEN = 64;

const Desc = extern struct { addr: u64, len: u32, flags: u16, next: u16 };
const UsedElem = extern struct { id: u32, len: u32 };
/// `struct virtio_input_event`.
const Event = extern struct { type: u16, code: u16, value: u32 };

var common: [*]volatile u8 = undefined;
var common_mapped = false;
var cfg: [*]volatile u8 = undefined;

/// The event queue: its size, its descriptors and rings, its doorbell,
/// and a page of events, one for each descriptor.
var size: u16 = 0;
var avail_idx: *volatile u16 = undefined;
var avail_ring: [*]volatile u16 = undefined;
var used_idx: *volatile u16 = undefined;
var used_ring: [*]volatile UsedElem = undefined;
/// The used ring's index looked at last.
var seen: u16 = 0;
var notify: *volatile u16 = undefined;
var events: [*]volatile Event = undefined;

/// The input device, once registered; the thread that takes the events.
var device: ?*anyopaque = null;
var worker: ?*anyopaque = null;

/// Events taken from the device.
pub var events_taken: u64 = 0;

/// The device cannot be driven as it is: no start again will change it.
pub var unusable: bool = false;

/// What the device is, as the kernel is told: too large for a stack.
var desc: driver.InputDescription = .{};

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

/// Ask the configuration `select`/`subsel`: the answer's bytes, copied
/// into `out` as far as they fit (its size).
fn ask(select: u8, subsel: u8, out: []u8) usize {
    wr8(cfg, CFG_SELECT, select);
    wr8(cfg, CFG_SUBSEL, subsel);
    const n_all: usize = rd8(cfg, CFG_SIZE);
    const n = @min(n_all, out.len);
    for (out[0..n], 0..) |*b, i| b.* = rd8(cfg, CFG_DATA + i);
    return n_all;
}

/// A bit map of the configuration into `words` (bit `n` in byte `n / 8`
/// of the answer, as evdev's): whether the device has one.
fn askBits(select: u8, subsel: u8, words: []u64) bool {
    var buf: [128]u8 = @splat(0);
    const n_all = ask(select, subsel, &buf);
    if (n_all == 0) return false;
    const n: usize = @min(n_all, buf.len, words.len * 8);
    for (0..n * 8) |b| {
        if (buf[b / 8] & (@as(u8, 1) << @intCast(b % 8)) != 0) driver.InputDescription.set(words, b);
    }
    return true;
}

/// A string of the configuration into `out`, up to its NUL.
fn askString(select: u8, out: []u8) void {
    const n = @min(ask(select, 0, out[0 .. out.len - 1]), out.len - 1);
    @memset(out[n..], 0);
}

/// What the device is, from its configuration, as Linux's
/// `virtinput_probe` asks it.
fn describe(d: driver.Device) void {
    desc = .{};
    askString(SEL_ID_NAME, &desc.name);
    askString(SEL_ID_SERIAL, &desc.uniq);
    _ = std.fmt.bufPrint(desc.phys[0 .. desc.phys.len - 1], "virtio{d}/input0", .{d.dev}) catch {};
    var ids: [8]u8 = @splat(0);
    if (ask(SEL_ID_DEVIDS, 0, &ids) >= 8) {
        desc.bustype = std.mem.readInt(u16, ids[0..2], .little);
        desc.vendor = std.mem.readInt(u16, ids[2..4], .little);
        desc.product = std.mem.readInt(u16, ids[4..6], .little);
        desc.version = std.mem.readInt(u16, ids[6..8], .little);
    } else desc.bustype = BUS_VIRTUAL;
    const set = driver.InputDescription.set;
    _ = askBits(SEL_PROP_BITS, 0, &desc.prop);
    var one: [1]u8 = undefined;
    if (ask(SEL_EV_BITS, EV_REP, &one) != 0) set(&desc.ev, EV_REP);
    if (askBits(SEL_EV_BITS, EV_KEY, &desc.key)) set(&desc.ev, EV_KEY);
    if (askBits(SEL_EV_BITS, EV_REL, &desc.rel)) set(&desc.ev, EV_REL);
    if (askBits(SEL_EV_BITS, EV_ABS, &desc.abs)) set(&desc.ev, EV_ABS);
    if (askBits(SEL_EV_BITS, EV_MSC, &desc.msc)) set(&desc.ev, EV_MSC);
    if (askBits(SEL_EV_BITS, EV_SW, &desc.sw)) set(&desc.ev, EV_SW);
    if (askBits(SEL_EV_BITS, EV_LED, &desc.led)) set(&desc.ev, EV_LED);
    if (askBits(SEL_EV_BITS, EV_SND, &desc.snd)) set(&desc.ev, EV_SND);
    if (!driver.InputDescription.has(&desc.ev, EV_ABS)) return;
    for (0..ABS_CNT) |axis| {
        if (!driver.InputDescription.has(&desc.abs, axis)) continue;
        var info: [20]u8 = @splat(0);
        _ = ask(SEL_ABS_INFO, @intCast(axis), &info);
        desc.absinfo[axis] = .{
            0,
            std.mem.readInt(i32, info[0..4], .little),
            std.mem.readInt(i32, info[4..8], .little),
            std.mem.readInt(i32, info[8..12], .little),
            std.mem.readInt(i32, info[12..16], .little),
            std.mem.readInt(i32, info[16..20], .little),
        };
    }
}

/// A line of log through the interface, formatted here.
fn logf(level: driver.Level, comptime fmt: []const u8, args: anytype) void {
    var buf: [128]u8 = undefined;
    const msg = std.mem.printSentinel(&buf, fmt, args, 0) catch
        std.mem.printSentinel(&buf, "(message too long)", .{}, 0) catch unreachable;
    api.log(level, msg.ptr);
}

fn fail(why: []const u8) bool {
    logf(.warn, "cannot use the device: {s}", .{why});
    if (common_mapped) wr8(common, C_DEVICE_STATUS, STATUS_FAILED);
    return false;
}

/// The device cannot be driven as it is.
fn failDevice(why: []const u8) bool {
    unusable = true;
    return fail(why);
}

/// Bring the device `d` up and register its input device: false if it
/// cannot be used.
fn init(d: driver.Device) bool {
    api.pci_bus_master(d);
    common = @ptrFromInt(mapCap(d, CFG_COMMON, null) orelse return failDevice("no common configuration"));
    common_mapped = true;
    cfg = @ptrFromInt(mapCap(d, CFG_DEVICE, null) orelse return failDevice("no device configuration"));
    var multiplier: u32 = 0;
    const notify_base = mapCap(d, CFG_NOTIFY, &multiplier) orelse return failDevice("no notification area");

    // Reset, then say who we are; version 1 and the IOMMU the features.
    wr8(common, C_DEVICE_STATUS, 0);
    while (rd8(common, C_DEVICE_STATUS) != 0) std.atomic.spinLoopHint();
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE);
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER);
    wr32(common, C_DEVICE_FEATURE_SELECT, 1);
    const high = rd32(common, C_DEVICE_FEATURE);
    if (high & (1 << (F_VERSION_1 - 32)) == 0) return failDevice("no virtio 1.0");
    if (high & (1 << (F_ACCESS_PLATFORM - 32)) == 0)
        return failDevice("its DMA does not go through the IOMMU (no VIRTIO_F_ACCESS_PLATFORM; QEMU: iommu_platform=on)");
    wr32(common, C_DRIVER_FEATURE_SELECT, 0);
    wr32(common, C_DRIVER_FEATURE, 0);
    wr32(common, C_DRIVER_FEATURE_SELECT, 1);
    wr32(common, C_DRIVER_FEATURE, 1 << (F_VERSION_1 - 32) | 1 << (F_ACCESS_PLATFORM - 32));
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK);
    if (rd8(common, C_DEVICE_STATUS) & STATUS_FEATURES_OK == 0) return failDevice("features refused");

    describe(d);

    // The event queue: descriptors in one page, the rings in a second,
    // the events in a third.
    wr16(common, C_QUEUE_SELECT, 0);
    const offered = rd16(common, C_QUEUE_SIZE);
    if (offered == 0) return failDevice("no event queue");
    size = @min(offered, QUEUE_LEN);
    wr16(common, C_QUEUE_SIZE, size);
    const desc_page = api.alloc_page();
    const rings_page = api.alloc_page();
    const events_page = api.alloc_page();
    if (desc_page == 0 or rings_page == 0 or events_page == 0) return fail("no memory");
    const rings: [*]u8 = @ptrFromInt(api.page_address(rings_page));
    const descs: [*]volatile Desc = @ptrFromInt(api.page_address(desc_page));
    for (0..size) |k| descs[k] = .{ .addr = events_page + k * @sizeOf(Event), .len = @sizeOf(Event), .flags = DESC_F_WRITE, .next = 0 };
    wr64(common, C_QUEUE_DESC, desc_page);
    wr64(common, C_QUEUE_DRIVER, rings_page);
    wr64(common, C_QUEUE_DEVICE, rings_page + 2048);
    avail_idx = @ptrCast(@alignCast(rings + 2));
    avail_ring = @ptrCast(@alignCast(rings + 4));
    used_idx = @ptrCast(@alignCast(rings + 2048 + 2));
    used_ring = @ptrCast(@alignCast(rings + 2048 + 4));
    notify = @ptrFromInt(notify_base + @as(usize, rd16(common, C_QUEUE_NOTIFY_OFF)) * multiplier);
    events = @ptrFromInt(api.page_address(events_page));
    seen = 0;

    if (!api.msix_setup(d, 0, onInterrupt)) return failDevice("no MSI-X");
    wr16(common, C_CONFIG_MSIX, NO_VECTOR);
    wr16(common, C_QUEUE_MSIX, 0);
    if (rd16(common, C_QUEUE_MSIX) != 0) return failDevice("event queue's interrupt refused");
    wr16(common, C_QUEUE_ENABLE, 1);

    // Said before the device is registered, so that the line is out
    // before anyone waiting for the device to attach goes on.
    logf(.info, "{s}", .{std.mem.sliceTo(&desc.name, 0)});
    device = api.input_register(&desc) orelse return fail("no input device for it");
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK);

    // Every buffer offered to the device.
    for (0..size) |k| avail_ring[k] = @intCast(k);
    asm volatile ("" ::: .{ .memory = true });
    avail_idx.* = size;
    asm volatile ("mfence" ::: .{ .memory = true });
    notify.* = 0;

    worker = api.thread_spawn(work) orelse return fail("no thread for it");
    return true;
}

/// What a driver program calls for the device: check the interface it is
/// handed, and bring the device up.
pub fn probe(api_: *const driver.Api, d: driver.Device, boot: driver.Boot) void {
    _ = boot;
    api = api_;
    if (api.version != driver.VERSION) {
        logf(.err, "driver interface version {d}, the device was written for {d}: not using it", .{ api.version, driver.VERSION });
        return;
    }
    _ = init(d);
}

/// Whether the device was brought up, its input device registered.
pub fn isUp() bool {
    return worker != null;
}

/// The event queue's interrupt: the thread is woken (in a process, the
/// thread's wait itself ends with it).
fn onInterrupt() callconv(.c) void {
    if (worker) |t| api.thread_wake(t);
}

/// Whether the device has given back buffers not yet looked at.
fn waiting(_: ?*anyopaque) callconv(.c) bool {
    return seen != used_idx.*;
}

/// The driver's thread: the events the device has written, to the input
/// layer, and their buffers offered again; then the wait for more.
fn work() callconv(.c) void {
    while (true) {
        api.wait_while(waiting, null);
        take();
    }
}

fn take() void {
    var given: u16 = 0;
    while (seen != used_idx.*) : (seen +%= 1) {
        const e = used_ring[seen % size];
        const id: u16 = @intCast(e.id % size);
        const ev = events[id];
        events_taken += 1;
        api.input_report(device, ev.type, ev.code, @bitCast(ev.value));
        avail_ring[(avail_idx.* +% given) % size] = id;
        given += 1;
    }
    if (given == 0) return;
    asm volatile ("" ::: .{ .memory = true });
    avail_idx.* = avail_idx.* +% given;
    asm volatile ("mfence" ::: .{ .memory = true });
    notify.* = 0;
}
