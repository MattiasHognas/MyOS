//! virtio-input over PCI, the modern interface (virtio 1.x): QEMU's
//! `virtio-keyboard`, `virtio-mouse` and `virtio-tablet`, reported as
//! input devices (`kernel/input/evdev.zig`) as Linux's `virtio_input`
//! reports them.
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
//! One interrupt (MSI-X entry 0) per device, for its event queue; the
//! handler takes the events itself: a few at a time, and quick.

const std = @import("std");

const apic = @import("../arch/x86_64/apic.zig");
const idt = @import("../arch/x86_64/idt.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const msix = @import("msix.zig");
const pci = @import("pci.zig");
const driver = @import("driver.zig");
const pmm = @import("../kernel/pmm.zig");
const evdev = @import("../kernel/input/evdev.zig");
const core = @import("../kernel/input/evdev_core.zig");

const log = std.log.scoped(.virtio_input);

const VENDOR: u16 = 0x1AF4;
/// virtio-input (device type 18), modern only.
const IDS = [_]u16{0x1052};

/// What the PCI core matches this driver against.
pub const MATCH: pci.Match = .{ .ids = .{ .vendor = VENDOR, .ids = &IDS } };

/// The interrupt vectors the devices are given, one each: below those
/// the driver interface hands out (64 and on), above the kernel's own.
const VECTORS = [_]u8{ 52, 53, 54, 55 };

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

const DESC_F_WRITE: u16 = 2;
/// Entries of the event queue (the device may offer more).
const QUEUE_LEN = 64;

const Desc = extern struct { addr: u64, len: u32, flags: u16, next: u16 };
const UsedElem = extern struct { id: u32, len: u32 };
/// `struct virtio_input_event`.
const Event = extern struct { type: u16, code: u16, value: u32 };

/// A device bound: its registers, its event queue and its input device.
const Instance = struct {
    common: [*]volatile u8,
    cfg: [*]volatile u8,
    size: u16,
    desc: [*]volatile Desc,
    avail_idx: *volatile u16,
    avail_ring: [*]volatile u16,
    used_idx: *volatile u16,
    used_ring: [*]volatile UsedElem,
    /// The used ring's index looked at last.
    seen: u16 = 0,
    notify: *volatile u16,
    /// A page of events, one for each descriptor.
    events: [*]volatile Event,
    device: *evdev.Device,
};

var instances: [VECTORS.len]Instance = undefined;
/// The description of the device being probed: too big for a kernel
/// stack's frame, and probes run one at a time.
var scratch: evdev.Description = undefined;
var n_instances: usize = 0;

/// Events taken from the devices, for tests.
pub var events_taken: u64 = 0;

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

/// Ask the configuration `select`/`subsel`: the answer's bytes, copied
/// into `out` as far as they fit (its size).
fn ask(cfg: [*]volatile u8, select: u8, subsel: u8, out: []u8) usize {
    wr8(cfg, CFG_SELECT, select);
    wr8(cfg, CFG_SUBSEL, subsel);
    const size: usize = rd8(cfg, CFG_SIZE);
    const n = @min(size, out.len);
    for (out[0..n], 0..) |*b, i| b.* = rd8(cfg, CFG_DATA + i);
    return size;
}

/// A bit map of the configuration (bit `n` in byte `n / 8`, as evdev's).
fn askBits(cfg: [*]volatile u8, select: u8, subsel: u8, bits: anytype) bool {
    var buf: [128]u8 = @splat(0);
    const size = ask(cfg, select, subsel, &buf);
    if (size == 0) return false;
    const n: usize = @min(size, buf.len, @TypeOf(bits.*).WORDS * 8);
    for (0..n * 8) |bit| {
        if (buf[bit / 8] & (@as(u8, 1) << @intCast(bit % 8)) != 0) bits.set(bit);
    }
    return true;
}

/// What the device is, from its configuration, as Linux's `virtinput_probe`
/// asks it.
fn describe(cfg: [*]volatile u8, number: usize, desc: *evdev.Description, name: *[80]u8, serial: *[80]u8, phys: *[32]u8) void {
    var n = ask(cfg, SEL_ID_NAME, 0, name);
    // (A string ends at its NUL, if the device counts one: QEMU's do.)
    desc.name = std.mem.sliceTo(name[0..@min(n, name.len)], 0);
    n = ask(cfg, SEL_ID_SERIAL, 0, serial);
    desc.uniq = std.mem.sliceTo(serial[0..@min(n, serial.len)], 0);
    desc.phys = std.fmt.bufPrint(phys, "virtio{d}/input0", .{number}) catch "";
    var ids: [8]u8 = @splat(0);
    if (ask(cfg, SEL_ID_DEVIDS, 0, &ids) >= 8) {
        desc.id = .{
            .bustype = std.mem.readInt(u16, ids[0..2], .little),
            .vendor = std.mem.readInt(u16, ids[2..4], .little),
            .product = std.mem.readInt(u16, ids[4..6], .little),
            .version = std.mem.readInt(u16, ids[6..8], .little),
        };
    } else desc.id = .{ .bustype = core.BUS.VIRTUAL, .vendor = 0, .product = 0, .version = 0 };
    const c = &desc.caps;
    _ = askBits(cfg, SEL_PROP_BITS, 0, &c.prop);
    var one: [1]u8 = undefined;
    if (ask(cfg, SEL_EV_BITS, core.EV.REP, &one) != 0) c.ev.set(core.EV.REP);
    if (askBits(cfg, SEL_EV_BITS, core.EV.KEY, &c.key)) c.ev.set(core.EV.KEY);
    if (askBits(cfg, SEL_EV_BITS, core.EV.REL, &c.rel)) c.ev.set(core.EV.REL);
    if (askBits(cfg, SEL_EV_BITS, core.EV.ABS, &c.abs)) c.ev.set(core.EV.ABS);
    if (askBits(cfg, SEL_EV_BITS, core.EV.MSC, &c.msc)) c.ev.set(core.EV.MSC);
    if (askBits(cfg, SEL_EV_BITS, core.EV.SW, &c.sw)) c.ev.set(core.EV.SW);
    if (askBits(cfg, SEL_EV_BITS, core.EV.LED, &c.led)) c.ev.set(core.EV.LED);
    if (askBits(cfg, SEL_EV_BITS, core.EV.SND, &c.snd)) c.ev.set(core.EV.SND);
    if (!c.ev.has(core.EV.ABS)) return;
    for (0..core.ABS_CNT) |axis| {
        if (!c.abs.has(axis)) continue;
        var info: [20]u8 = @splat(0);
        _ = ask(cfg, SEL_ABS_INFO, @intCast(axis), &info);
        c.absinfo[axis] = .{
            .minimum = std.mem.readInt(i32, info[0..4], .little),
            .maximum = std.mem.readInt(i32, info[4..8], .little),
            .fuzz = std.mem.readInt(i32, info[8..12], .little),
            .flat = std.mem.readInt(i32, info[12..16], .little),
            .resolution = std.mem.readInt(i32, info[16..20], .little),
        };
    }
}

fn fail(common: [*]volatile u8, why: []const u8) void {
    log.warn("cannot use the device: {s}", .{why});
    wr8(common, C_DEVICE_STATUS, STATUS_FAILED);
}

/// What the PCI core calls for each virtio-input device: bring it up and
/// register its input device.
pub fn probe(api: *const driver.Api, d: pci.Device, boot: pci.Boot) void {
    _ = api;
    _ = boot;
    if (n_instances == VECTORS.len) {
        log.warn("more devices than interrupts kept for them: one left out", .{});
        return;
    }
    pci.enableBusMaster(d);
    const common: [*]volatile u8 = @ptrFromInt(mapCap(d, CFG_COMMON, null) orelse return log.warn("no common configuration", .{}));
    const cfg: [*]volatile u8 = @ptrFromInt(mapCap(d, CFG_DEVICE, null) orelse return fail(common, "no device configuration"));
    var multiplier: u32 = 0;
    const notify_base = mapCap(d, CFG_NOTIFY, &multiplier) orelse return fail(common, "no notification area");

    // Reset, then say who we are; version 1 the only feature.
    wr8(common, C_DEVICE_STATUS, 0);
    while (rd8(common, C_DEVICE_STATUS) != 0) std.atomic.spinLoopHint();
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE);
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER);
    wr32(common, C_DEVICE_FEATURE_SELECT, 1);
    if (rd32(common, C_DEVICE_FEATURE) & (1 << (F_VERSION_1 - 32)) == 0) return fail(common, "no virtio 1.0");
    wr32(common, C_DRIVER_FEATURE_SELECT, 0);
    wr32(common, C_DRIVER_FEATURE, 0);
    wr32(common, C_DRIVER_FEATURE_SELECT, 1);
    wr32(common, C_DRIVER_FEATURE, 1 << (F_VERSION_1 - 32));
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK);
    if (rd8(common, C_DEVICE_STATUS) & STATUS_FEATURES_OK == 0) return fail(common, "features refused");

    const desc = &scratch;
    desc.* = .{ .name = "", .id = .{}, .caps = .{} };
    var name: [80]u8 = undefined;
    var serial: [80]u8 = undefined;
    var phys: [32]u8 = undefined;
    describe(cfg, n_instances, desc, &name, &serial, &phys);

    // The event queue: descriptors in one page, the rings in a second,
    // the events in a third.
    wr16(common, C_QUEUE_SELECT, 0);
    const offered = rd16(common, C_QUEUE_SIZE);
    if (offered == 0) return fail(common, "no event queue");
    const size: u16 = @min(offered, QUEUE_LEN);
    wr16(common, C_QUEUE_SIZE, size);
    const desc_page = pmm.allocZeroed() orelse return fail(common, "no memory");
    const rings_page = pmm.allocZeroed() orelse return fail(common, "no memory");
    const events_page = pmm.allocZeroed() orelse return fail(common, "no memory");
    const rings: [*]u8 = pmm.physToVirt(rings_page);
    const descs: [*]volatile Desc = @ptrCast(@alignCast(pmm.physToVirt(desc_page)));
    for (0..size) |k| descs[k] = .{ .addr = events_page + k * @sizeOf(Event), .len = @sizeOf(Event), .flags = DESC_F_WRITE, .next = 0 };
    wr64(common, C_QUEUE_DESC, desc_page);
    wr64(common, C_QUEUE_DRIVER, rings_page);
    wr64(common, C_QUEUE_DEVICE, rings_page + 2048);

    const table = msix.find(d) orelse return fail(common, "no MSI-X");
    const vector = VECTORS[n_instances];
    wr16(common, C_CONFIG_MSIX, 0xFFFF);
    wr16(common, C_QUEUE_MSIX, 0);
    if (rd16(common, C_QUEUE_MSIX) != 0) return fail(common, "event queue's interrupt refused");
    wr16(common, C_QUEUE_ENABLE, 1);

    const dev = evdev.register(desc) orelse return fail(common, "no room for another input device");
    const inst = &instances[n_instances];
    inst.* = .{
        .common = common,
        .cfg = cfg,
        .size = size,
        .desc = descs,
        .avail_idx = @ptrCast(@alignCast(rings + 2)),
        .avail_ring = @ptrCast(@alignCast(rings + 4)),
        .used_idx = @ptrCast(@alignCast(rings + 2048 + 2)),
        .used_ring = @ptrCast(@alignCast(rings + 2048 + 4)),
        .notify = @ptrFromInt(notify_base + @as(usize, rd16(common, C_QUEUE_NOTIFY_OFF)) * multiplier),
        .events = @ptrCast(@alignCast(pmm.physToVirt(events_page))),
        .device = dev,
    };
    n_instances += 1;

    idt.register(vector, onInterrupt);
    msix.route(table, 0, vector, apic.id());
    msix.enable(table);
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK);

    // Every buffer offered to the device.
    for (0..size) |k| inst.avail_ring[k] = @intCast(k);
    asm volatile ("" ::: .{ .memory = true });
    inst.avail_idx.* = size;
    asm volatile ("mfence" ::: .{ .memory = true });
    inst.notify.* = 0;
}

/// The event queue's interrupt: the events the device has written, to
/// the input layer, and their buffers offered again.
fn onInterrupt(frame: *idt.Frame) void {
    for (VECTORS[0..n_instances], instances[0..n_instances]) |v, *inst| {
        if (v == frame.vector) return take(inst);
    }
}

fn take(inst: *Instance) void {
    var given: u16 = 0;
    while (inst.seen != inst.used_idx.*) : (inst.seen +%= 1) {
        const e = inst.used_ring[inst.seen % inst.size];
        const id: u16 = @intCast(e.id % inst.size);
        const ev = inst.events[id];
        events_taken += 1;
        evdev.report(inst.device, ev.type, ev.code, @bitCast(ev.value));
        inst.avail_ring[(inst.avail_idx.* +% given) % inst.size] = id;
        given += 1;
    }
    if (given == 0) return;
    asm volatile ("" ::: .{ .memory = true });
    inst.avail_idx.* = inst.avail_idx.* +% given;
    asm volatile ("mfence" ::: .{ .memory = true });
    inst.notify.* = 0;
}
