//! virtio-gpu over PCI, the modern interface (virtio 1.x), its 2D side:
//! QEMU's `virtio-gpu-pci` as the display device DRM shows its pictures
//! on (`kernel/drm/drm.zig`), in place of the firmware's framebuffer, as
//! Linux's virtio-gpu takes `simpledrm`'s place. Its 3D side (virgl) is
//! not asked for.
//!
//! The device has outputs (scanouts), each shown in a window of the
//! host's; their sizes and whether the host shows them come with
//! `GET_DISPLAY_INFO`, their EDIDs with `GET_EDID` (feature `EDID`), and
//! the modes each connector lists are the EDID's (`drm/edid.zig`). An
//! output shows a resource: a picture of the host's with memory of the
//! guest's behind it (`ATTACH_BACKING`). As Linux's driver has it, each
//! dumb buffer is a resource of its own, its pages its memory, given to
//! the device as a list of the runs of pages that follow each other in
//! memory (`create`); a commit has an output show the framebuffer's
//! resource (`SET_SCANOUT`), the host take the part of it written
//! (`TRANSFER_TO_HOST_2D`) and show that (`RESOURCE_FLUSH`). Nothing is
//! copied by the kernel.
//!
//! Commands go one at a time through the control queue (queue 0): a
//! descriptor the device reads the command from (and, for a backing,
//! one for each page of its entries after it) and one it writes its
//! answer into; the driver waits for the answer by looking at the used
//! ring, so a command can be sent at boot and from any thread. The
//! cursor queue is not set up: DRM has no cursor planes.
//!
//! When the host changes an output (its window resized, an output
//! turned on or off), the device sets `EVENT_DISPLAY` in its
//! configuration and interrupts (MSI-X entry 0, the configuration's).
//! The driver's thread then asks the outputs again, as Linux's
//! `virtio_gpu_config_changed_work_func` does, gives DRM their new
//! modes, which sends the card's hotplug event, and clears the event.

const std = @import("std");

const apic = @import("../arch/x86_64/apic.zig");
const idt = @import("../arch/x86_64/idt.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const msix = @import("msix.zig");
const pci = @import("pci.zig");
const driver = @import("driver.zig");
const pmm = @import("../kernel/pmm.zig");
const heap = @import("../kernel/heap.zig");
const thread = @import("../kernel/thread.zig");
const SpinLock = @import("../kernel/sync/spinlock.zig").SpinLock;
const drm = @import("../kernel/drm/drm.zig");
const edid = @import("../kernel/drm/edid.zig");
const kms = drm.kms;
const uapi = kms.uapi;
pub const cmd = @import("virtio_gpu_cmd.zig");

const log = std.log.scoped(.virtio_gpu);

const VENDOR: u16 = 0x1AF4;
/// virtio-gpu (device type 16), modern only.
const IDS = [_]u16{0x1050};

/// What the PCI core matches this driver against.
pub const MATCH: pci.Match = .{ .ids = .{ .vendor = VENDOR, .ids = &IDS } };

/// The interrupt vector of the configuration's changes.
pub const CONFIG_VECTOR: u8 = 61;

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

// The device's configuration (`cmd.Config`).
const CFG_EVENTS_READ = 0;
const CFG_EVENTS_CLEAR = 4;
const CFG_NUM_SCANOUTS = 8;

const DESC_F_NEXT: u16 = 1;
const DESC_F_WRITE: u16 = 2;
/// Entries of the control queue (the descriptors fill half a page, the
/// used ring the other half of its page): one command at a time takes
/// two, and a backing's entries one more for each page of them.
const QUEUE_LEN = 128;
/// The most pages of entries one backing is sent with: 32256 runs of
/// pages, more than a picture of 8192 by 8192 has unless its memory is
/// scattered page by page.
const MAX_ENTRY_PAGES = QUEUE_LEN - 2;
const ENTRIES_PER_PAGE = 4096 / @sizeOf(cmd.MemEntry);

const Desc = extern struct { addr: u64, len: u32, flags: u16, next: u16 };
const UsedElem = extern struct { id: u32, len: u32 };

var common: [*]volatile u8 = undefined;
var device_cfg: [*]volatile u8 = undefined;

/// The control queue.
var q_size: u16 = 0;
var q_desc: [*]volatile Desc = undefined;
var q_avail_idx: *volatile u16 = undefined;
var q_avail_ring: [*]volatile u16 = undefined;
var q_used_idx: *volatile u16 = undefined;
var q_notify: *volatile u16 = undefined;
var q_seen: u16 = 0;
/// One page for the command, one for the answer.
var cmd_page: u64 = 0;
var resp_page: u64 = 0;
/// One command at a time.
var q_lock: SpinLock = .{};

var n_scanouts: u8 = 0;
var has_edid = false;

/// The number the next resource is given (under DRM's lock, which every
/// resource is made under).
var next_resource: u32 = 1;

var config_thread: ?*thread.Thread = null;
var config_pending: std.atomic.Value(bool) = .init(false);

/// Commands the device refused, and configuration changes (tests).
pub var errors: u64 = 0;
pub var config_changes: u64 = 0;
/// Resources there are now, and made since boot (tests).
pub var resources: u64 = 0;
pub var resources_made: u64 = 0;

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

fn fail(why: []const u8) void {
    log.warn("cannot use the device: {s}", .{why});
    wr8(common, C_DEVICE_STATUS, STATUS_FAILED);
}

const ops: drm.VirtioOps = .{
    .create = create,
    .destroy = destroy,
    .scanout = setScanout,
    .transfer = transfer,
    .flush = flush,
};

/// What the PCI core calls for a virtio-gpu: bring it up, ask what its
/// outputs are, and make it DRM's device. Only the first is used.
pub fn probe(api: *const driver.Api, d: pci.Device, boot: pci.Boot) void {
    _ = api;
    _ = boot;
    if (n_scanouts != 0) return log.warn("a second virtio-gpu is left out", .{});
    pci.enableBusMaster(d);
    common = @ptrFromInt(mapCap(d, CFG_COMMON, null) orelse return log.warn("no common configuration", .{}));
    device_cfg = @ptrFromInt(mapCap(d, CFG_DEVICE, null) orelse return fail("no device configuration"));
    var multiplier: u32 = 0;
    const notify_base = mapCap(d, CFG_NOTIFY, &multiplier) orelse return fail("no notification area");

    // Reset, then say who we are: version 1, and EDIDs if there are.
    wr8(common, C_DEVICE_STATUS, 0);
    while (rd8(common, C_DEVICE_STATUS) != 0) std.atomic.spinLoopHint();
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE);
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER);
    wr32(common, C_DEVICE_FEATURE_SELECT, 0);
    const low = rd32(common, C_DEVICE_FEATURE);
    wr32(common, C_DEVICE_FEATURE_SELECT, 1);
    if (rd32(common, C_DEVICE_FEATURE) & (1 << (F_VERSION_1 - 32)) == 0) return fail("no virtio 1.0");
    has_edid = low & (1 << cmd.F_EDID) != 0;
    wr32(common, C_DRIVER_FEATURE_SELECT, 0);
    wr32(common, C_DRIVER_FEATURE, if (has_edid) 1 << cmd.F_EDID else 0);
    wr32(common, C_DRIVER_FEATURE_SELECT, 1);
    wr32(common, C_DRIVER_FEATURE, 1 << (F_VERSION_1 - 32));
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK);
    if (rd8(common, C_DEVICE_STATUS) & STATUS_FEATURES_OK == 0) return fail("features refused");

    const scanouts = rd32(device_cfg, CFG_NUM_SCANOUTS);
    if (scanouts == 0) return fail("no outputs");
    const n: u8 = @intCast(@min(scanouts, kms.MAX_HEADS));

    // The control queue: descriptors in one page, the rings in another.
    wr16(common, C_QUEUE_SELECT, cmd.CONTROLQ);
    const offered = rd16(common, C_QUEUE_SIZE);
    if (offered == 0) return fail("no control queue");
    q_size = @min(offered, QUEUE_LEN);
    wr16(common, C_QUEUE_SIZE, q_size);
    const desc_page = pmm.allocZeroed() orelse return fail("no memory");
    const rings_page = pmm.allocZeroed() orelse return fail("no memory");
    cmd_page = pmm.allocZeroed() orelse return fail("no memory");
    resp_page = pmm.allocZeroed() orelse return fail("no memory");
    const rings: [*]u8 = pmm.physToVirt(rings_page);
    q_desc = @ptrCast(@alignCast(pmm.physToVirt(desc_page)));
    q_avail_idx = @ptrCast(@alignCast(rings + 2));
    q_avail_ring = @ptrCast(@alignCast(rings + 4));
    q_used_idx = @ptrCast(@alignCast(rings + 2048 + 2));
    q_notify = @ptrFromInt(notify_base + @as(usize, rd16(common, C_QUEUE_NOTIFY_OFF)) * multiplier);
    wr64(common, C_QUEUE_DESC, desc_page);
    wr64(common, C_QUEUE_DRIVER, rings_page);
    wr64(common, C_QUEUE_DEVICE, rings_page + 2048);
    // Its answers are looked for, not interrupted for.
    wr16(common, C_QUEUE_MSIX, 0xFFFF);
    wr16(common, C_QUEUE_ENABLE, 1);

    // The configuration's interrupt: the outputs changed.
    const table = msix.find(d) orelse return fail("no MSI-X");
    idt.register(CONFIG_VECTOR, onConfigInterrupt);
    msix.route(table, 0, CONFIG_VECTOR, apic.id());
    msix.enable(table);
    wr16(common, C_CONFIG_MSIX, 0);
    if (rd16(common, C_CONFIG_MSIX) != 0) log.warn("no interrupt for the outputs' changes", .{});
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK);
    n_scanouts = n;

    const ids: kms.PciIds = .{
        .vendor = pci.read16(d, 0x00),
        .device = pci.read16(d, 0x02),
        .revision = pci.read8(d, 0x08),
        .class = @truncate(pci.read32(d, 0x08) >> 8),
        .subsystem_vendor = pci.read16(d, 0x2C),
        .subsystem_device = pci.read16(d, 0x2E),
    };
    if (!drm.useVirtioGpu(&ops, n, d.bus, d.dev, d.func, ids, 0)) return fail("no room for the card in /sys");
    // Events seen before now are in what is asked now.
    wr32(device_cfg, CFG_EVENTS_CLEAR, cmd.EVENT_DISPLAY);
    askOutputs(false);
    config_thread = thread.spawn(configWorker, null) catch blk: {
        log.warn("no thread for the outputs' changes", .{});
        break :blk null;
    };
    log.info("{d} output(s), EDID {s}", .{ n, if (has_edid) "yes" else "no" });
}

/// Send the command of `len` bytes in the command page, followed by
/// `more_len` bytes in the pages at `more` (a backing's entries), and
/// wait for the answer of up to `resp_len` bytes in the answer page. Its
/// type, or 0 if none came. Under `q_lock`.
fn sendWith(len: usize, more: []const u64, more_len: usize, resp_len: usize) u32 {
    const resp: *volatile cmd.Header = @ptrCast(@alignCast(pmm.physToVirt(resp_page)));
    resp.type = 0;
    q_desc[0] = .{ .addr = cmd_page, .len = @intCast(len), .flags = DESC_F_NEXT, .next = 1 };
    var d: u16 = 1;
    var left = more_len;
    for (more) |page| {
        const n = @min(left, 4096);
        q_desc[d] = .{ .addr = page, .len = @intCast(n), .flags = DESC_F_NEXT, .next = d + 1 };
        left -= n;
        d += 1;
    }
    q_desc[d] = .{ .addr = resp_page, .len = @intCast(resp_len), .flags = DESC_F_WRITE, .next = 0 };
    const at = q_avail_idx.*;
    q_avail_ring[at % q_size] = 0;
    asm volatile ("" ::: .{ .memory = true });
    q_avail_idx.* = at +% 1;
    asm volatile ("mfence" ::: .{ .memory = true });
    q_notify.* = cmd.CONTROLQ;
    // The host answers from its own thread: a few microseconds, or
    // milliseconds for a large transfer. Two seconds is a dead device.
    var spins: u64 = 0;
    while (q_used_idx.* == q_seen) : (spins += 1) {
        if (spins > 500_000_000) {
            log.err("the device did not answer", .{});
            return 0;
        }
        std.atomic.spinLoopHint();
    }
    q_seen +%= 1;
    asm volatile ("" ::: .{ .memory = true });
    const t = resp.type;
    if (t >= cmd.RESP.ERR_FIRST) {
        errors += 1;
        const sent: *const cmd.Header = @ptrCast(@alignCast(pmm.physToVirt(cmd_page)));
        log.warn("command 0x{x} refused: 0x{x}", .{ sent.type, t });
    }
    return t;
}

fn send(len: usize, resp_len: usize) u32 {
    return sendWith(len, &.{}, 0, resp_len);
}

/// Send `c` (a command structure) and wait for an answer with no data.
/// Whether it was OK.
fn simple(c: anytype) bool {
    const held = q_lock.acquire();
    defer q_lock.release(held);
    const page: [*]u8 = pmm.physToVirt(cmd_page);
    const bytes = std.mem.asBytes(&c);
    @memcpy(page[0..bytes.len], bytes);
    return send(bytes.len, @sizeOf(cmd.Header)) == cmd.RESP.OK_NODATA;
}

/// The pages a backing's entries are written in while it is sent: here,
/// not on the stack (`create` is called under DRM's lock, one at a time).
var entry_pages: [MAX_ENTRY_PAGES]u64 = undefined;

/// DRM's `create`: a resource of `width` by `height` (`XRGB8888`, rows
/// of `width` pixels) whose memory is the pages at `pages`, as Linux's
/// `virtio_gpu_object_create` makes one for a dumb buffer. Its number,
/// or 0 if it could not be made.
fn create(width: u32, height: u32, pages: []const u64) u32 {
    const n_entries = cmd.countRuns(pages);
    const n_pages = std.math.divCeil(usize, n_entries, ENTRIES_PER_PAGE) catch unreachable;
    if (n_pages > @min(MAX_ENTRY_PAGES, q_size - 2)) {
        log.warn("a buffer in {d} pieces is more than a backing is sent with", .{n_entries});
        return 0;
    }
    for (0..n_pages) |i| {
        entry_pages[i] = pmm.alloc() orelse {
            for (entry_pages[0..i]) |p| pmm.free(p);
            return 0;
        };
    }
    defer for (entry_pages[0..n_pages]) |p| pmm.free(p);
    var next: usize = 0;
    for (entry_pages[0..n_pages]) |p| {
        const room: [*]cmd.MemEntry = @ptrCast(@alignCast(pmm.physToVirt(p)));
        next = cmd.runs(pages, next, room[0..ENTRIES_PER_PAGE]).next;
    }

    const id = next_resource;
    next_resource += 1;
    if (!simple(cmd.ResourceCreate2d{ .resource_id = id, .format = cmd.FORMAT_B8G8R8X8_UNORM, .width = width, .height = height })) return 0;
    const attached = blk: {
        const held = q_lock.acquire();
        defer q_lock.release(held);
        const c: cmd.AttachBacking = .{ .resource_id = id, .nr_entries = @intCast(n_entries) };
        const page: [*]u8 = pmm.physToVirt(cmd_page);
        @memcpy(page[0..@sizeOf(cmd.AttachBacking)], std.mem.asBytes(&c));
        const t = sendWith(@sizeOf(cmd.AttachBacking), entry_pages[0..n_pages], n_entries * @sizeOf(cmd.MemEntry), @sizeOf(cmd.Header));
        break :blk t == cmd.RESP.OK_NODATA;
    };
    if (!attached) {
        _ = simple(cmd.ResourceUnref{ .resource_id = id });
        return 0;
    }
    resources += 1;
    resources_made += 1;
    return id;
}

/// DRM's `destroy`: resource `id` gone, its memory the kernel's alone
/// again (`DETACH_BACKING`, then `RESOURCE_UNREF`, as Linux's
/// `virtio_gpu_cleanup_object`). On no output by then.
fn destroy(id: u32) void {
    _ = simple(cmd.DetachBacking{ .resource_id = id });
    _ = simple(cmd.ResourceUnref{ .resource_id = id });
    resources -= 1;
}

/// DRM's `scanout`: output `head` to show the rectangle `r` of resource
/// `id`, or nothing for 0.
fn setScanout(head: u8, id: u32, r: drm.Rect) void {
    const rect: cmd.Rect = if (id == 0) .{} else .{ .x = r.x, .y = r.y, .width = r.width, .height = r.height };
    _ = simple(cmd.SetScanout{ .r = rect, .scanout_id = head, .resource_id = id });
}

/// DRM's `transfer`: the rectangle `r` of resource `id`, whose rows are
/// `stride` bytes, from its memory to the host's picture.
fn transfer(id: u32, r: drm.Rect, stride: u32) void {
    const rect: cmd.Rect = .{ .x = r.x, .y = r.y, .width = r.width, .height = r.height };
    _ = simple(cmd.TransferToHost2d{ .r = rect, .offset = @as(u64, r.y) * stride + @as(u64, r.x) * 4, .resource_id = id });
}

/// DRM's `flush`: the rectangle `r` of resource `id` shown again on
/// every output that shows it.
fn flush(id: u32, r: drm.Rect) void {
    _ = simple(cmd.ResourceFlush{ .r = .{ .x = r.x, .y = r.y, .width = r.width, .height = r.height }, .resource_id = id });
}

/// What the outputs are, from the device, made into DRM's: each
/// enabled one connected, its modes its EDID's (or, with none, those of
/// any size up to the most, the host's size preferred), as Linux's
/// virtio-gpu lists them. `announce`: a change, which DRM tells programs
/// of.
fn askOutputs(announce: bool) void {
    var info: [cmd.MAX_SCANOUTS]cmd.Output = undefined;
    {
        const held = q_lock.acquire();
        defer q_lock.release(held);
        const page: [*]u8 = pmm.physToVirt(cmd_page);
        const c: cmd.Header = .{ .type = cmd.CMD.GET_DISPLAY_INFO };
        @memcpy(page[0..@sizeOf(cmd.Header)], std.mem.asBytes(&c));
        _ = send(@sizeOf(cmd.Header), @sizeOf(cmd.RespDisplayInfo));
        const resp: *const cmd.RespDisplayInfo = @ptrCast(@alignCast(pmm.physToVirt(resp_page)));
        cmd.displayInfo(resp, n_scanouts, &info) orelse {
            log.warn("no display info", .{});
            return;
        };
    }
    var list: [kms.MAX_HEADS]drm.Output = @splat(.{});
    for (list[0..n_scanouts], info[0..n_scanouts], 0..) |*o, in, h| {
        o.connected = in.enabled;
        o.width = in.width;
        o.height = in.height;
        if (has_edid) o.edid = getEdid(@intCast(h));
        o.modes = modesOf(o);
    }
    drm.outputsChanged(list[0..n_scanouts], announce);
}

/// The EDID of output `scanout`, a copy of the kernel's; empty for none.
noinline fn getEdid(scanout: u32) []u8 {
    const held = q_lock.acquire();
    defer q_lock.release(held);
    const page: [*]u8 = pmm.physToVirt(cmd_page);
    const c: cmd.GetEdid = .{ .scanout = scanout };
    @memcpy(page[0..@sizeOf(cmd.GetEdid)], std.mem.asBytes(&c));
    _ = send(@sizeOf(cmd.GetEdid), @sizeOf(cmd.RespEdid));
    const resp: *const cmd.RespEdid = @ptrCast(@alignCast(pmm.physToVirt(resp_page)));
    const bytes = cmd.edidOf(resp) orelse return &.{};
    if (!edid.valid(bytes)) return &.{};
    return heap.allocator.dupe(u8, edid.trimmed(bytes)) catch &.{};
}

/// The most modes a connector lists here.
const MAX_MODES = 64;

/// The modes of output `o` (the kernel's memory). Made in the heap's
/// memory, not on the stack: they are over 4 KiB.
noinline fn modesOf(o: *drm.Output) []uapi.ModeInfo {
    const buf = heap.allocator.alloc(uapi.ModeInfo, MAX_MODES) catch return &.{};
    defer heap.allocator.free(buf);
    var n: usize = 0;
    if (o.edid.len != 0) {
        n = edid.modes(o.edid, buf);
        const i = edid.info(o.edid);
        o.mm_width = i.mm_width;
        o.mm_height = i.mm_height;
    }
    if (n == 0) {
        n = edid.modesWithout(kms.ANY_MAX, kms.ANY_MAX, o.width, o.height, buf);
    }
    return heap.allocator.dupe(uapi.ModeInfo, buf[0..n]) catch &.{};
}

fn onConfigInterrupt(_: *idt.Frame) void {
    config_pending.store(true, .release);
    if (config_thread) |t| thread.wake(t);
}

/// The driver's thread: when the configuration says the outputs changed,
/// asks them again (`askOutputs`) and clears the event.
fn configWorker() void {
    _ = cpu.saveAndDisableInterrupts(); // `block` wants them off
    while (true) {
        while (!config_pending.load(.acquire)) thread.block();
        cpu.restoreInterrupts(1 << 9);
        _ = config_pending.swap(false, .acq_rel);
        const events = rd32(device_cfg, CFG_EVENTS_READ);
        if (events & cmd.EVENT_DISPLAY != 0) {
            config_changes += 1;
            // Cleared first: a change while they are asked comes again.
            wr32(device_cfg, CFG_EVENTS_CLEAR, cmd.EVENT_DISPLAY);
            askOutputs(true);
        }
        _ = cpu.saveAndDisableInterrupts();
    }
}

/// Whether a virtio-gpu is DRM's device (tests).
pub fn isPresent() bool {
    return n_scanouts != 0;
}
