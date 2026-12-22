//! virtio-gpu over PCI, the modern interface (virtio 1.x): QEMU's
//! `virtio-gpu-pci`, and `virtio-gpu-gl-pci` with its 3D side (feature
//! `VIRGL`): the device behind DRM's card (`kernel/drm/drm.zig`). It is
//! written against the driver interface (`driver.zig`) and reaches
//! nothing of the kernel but that; it runs as a process
//! (`virtio_gpu_main.zig`, the interface's calls system calls,
//! `driver_proc.zig`), never in the kernel's ring.
//!
//! What DRM keeps is the kernel's (`kernel/pcgpu.zig`): the resources and
//! their numbers, the pages of each resource's memory and of each command
//! stream (mapped in the device's domain, one run of bus addresses each),
//! which context may name which resource, the places of the host-visible
//! region. The kernel hands the driver requests in those terms
//! (`driver.GpuRequest`); the driver makes each into the device's
//! commands (one, or two: a resource made and its memory attached, a
//! resource's memory detached and the resource let go of), puts them on
//! the control queue, and ends the request when the device has answered
//! all of them. A command stream is sent with a fence (`FLAG_FENCE`),
//! which the host answers once the work it asks for is done: its request
//! ends then, and the kernel signals the stream's fence.
//!
//! Commands go through the control queue (queue 0): a descriptor the
//! device reads the command from (a backing's one entry inline, after
//! the command), one for a command stream's bytes, and one it writes its
//! answer into. Answers come in any order (a fenced command's when its
//! work is done): each is found by its head descriptor. The queue's
//! interrupt (MSI-X entry 1) wakes the driver's one thread, which also
//! looks for answers a while before it waits (`driver_proc.zig`'s
//! `pollGpu`). The cursor queue is not set up: DRM has no cursor planes.
//!
//! The outputs are asked at the start (`GET_DISPLAY_INFO`, and each one's
//! `GET_EDID` with feature `EDID`), and again when the host changes them
//! (its window resized, an output turned on or off): the device sets
//! `EVENT_DISPLAY` in its configuration and interrupts (MSI-X entry 0),
//! as Linux's `virtio_gpu_config_changed_work_func` handles it. The
//! kernel is told each time (`gpu_outputs`); it checks the EDIDs and
//! makes the modes.
//!
//! The device's DMA goes through the IOMMU only when the driver accepts
//! `VIRTIO_F_ACCESS_PLATFORM` (QEMU: `iommu_platform=on`), so a device
//! that does not offer it is not driven (as virtio-net's).

const std = @import("std");
const driver = @import("driver.zig");
const uapi = @import("pcidev_uapi.zig");
pub const cmd = @import("virtio_gpu_cmd.zig");

/// The interface the driver's probe is handed.
var api: *const driver.Api = undefined;

const VENDOR: u16 = 0x1AF4;
/// virtio-gpu (device type 16), modern only.
const IDS = [_]u16{0x1050};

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
const CFG_NUM_CAPSETS = 12;

const DESC_F_NEXT: u16 = 1;
const DESC_F_WRITE: u16 = 2;
const NO_VECTOR: u16 = 0xFFFF;
/// Entries of the control queue: the descriptors fill a page; the avail
/// ring and, from 1 KiB on, the used ring share another.
const QUEUE_LEN = 256;
const USED_AT = 1024;
/// Commands in flight at once, each with a buffer of its own (`BUF`
/// bytes: the command first, its answer from `RESP_AT`), 8 to a page;
/// at most three descriptors each, so they fit the queue.
const NCMD = 64;
const BUF = 512;
const RESP_AT = 256;
const PER_PAGE = 4096 / BUF;

const Desc = extern struct { addr: u64, len: u32, flags: u16, next: u16 };
const UsedElem = extern struct { id: u32, len: u32 };

var common: [*]volatile u8 = undefined;
var common_mapped = false;
var device_cfg: [*]volatile u8 = undefined;

/// The control queue.
var q_size: u16 = 0;
var q_desc: [*]volatile Desc = undefined;
var q_avail_idx: *volatile u16 = undefined;
var q_avail_ring: [*]volatile u16 = undefined;
var q_used_idx: *volatile u16 = undefined;
var q_used_ring: [*]volatile UsedElem = undefined;
var q_notify: *volatile u16 = undefined;
var q_seen: u16 = 0;
/// Commands put on the queue since the device was last told.
var to_notify = false;
/// The descriptors no command holds, a stack.
var free_ids: [QUEUE_LEN]u16 = undefined;
var n_free: u16 = 0;

/// A command on the queue: its buffer, and what it is part of.
const Cmd = struct {
    /// Its buffer's bus address and the driver's address of it.
    iova: u64 = 0,
    addr: usize = 0,
    /// Its head descriptor while it is on the queue.
    head: u16 = 0,
    busy: bool = false,
    /// The request it is part of (`reqs`), or `INTERNAL` for one of the
    /// driver's own (`syncBig`).
    req: u8 = 0,
};
const INTERNAL: u8 = 0xFF;
var cmds: [NCMD]Cmd = @splat(.{});
/// The command each head descriptor is, while it is on the queue.
var by_head: [QUEUE_LEN]u8 = @splat(0);

/// A request of the kernel's in flight: its tag, its commands not yet
/// answered, how it went, and its answer.
const Req = struct {
    tag: u32 = 0,
    op: u32 = 0,
    busy: bool = false,
    left: u8 = 0,
    status: u32 = 0,
    value: u64 = 0,
    /// A resource made whose memory could not be attached: let go of when
    /// its request ends.
    unref: u32 = 0,
    /// A stream kept from the device (`GPU_FLAG_HOLD`), and its context:
    /// ended as refused when the context is destroyed.
    held: bool = false,
    ctx: u32 = 0,
};
var reqs: [NCMD]Req = @splat(.{});

/// The large buffers, for answers of more than `BUF` (the outputs, an
/// EDID, a capability set): one command at a time, the driver's own or a
/// `GET_CAPSET` request.
var big_cmd: u64 = 0;
var big_resp: u64 = 0;
var big_busy = false;
var big_done = false;
var big_req: ?u8 = null;

var n_scanouts: u32 = 0;
var has_edid = false;
var has_virgl = false;
var has_context_init = false;
var has_blob = false;

/// The fences' numbers: one timeline for the device's commands.
var next_fence_id: u64 = 1;

/// The display, once registered; the thread that takes the answers.
var display: ?*anyopaque = null;
var worker: ?*anyopaque = null;
var counters: *driver.GpuCounters = undefined;
var no_counters: driver.GpuCounters = .{};
var config_pending = false;

/// The device cannot be driven as it is: no start again will change it.
pub var unusable: bool = false;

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

/// A line of log through the interface, formatted here.
fn logf(level: driver.Level, comptime fmt: []const u8, args: anytype) void {
    var buf: [160]u8 = undefined;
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

/// What a driver program calls for the device: check the interface it is
/// handed, and bring the device up.
pub fn probe(api_: *const driver.Api, d: driver.Device, boot: driver.Boot) void {
    _ = boot;
    api = api_;
    counters = &no_counters;
    if (api.version != driver.VERSION) {
        logf(.err, "driver interface version {d}, the device was written for {d}: not using it", .{ api.version, driver.VERSION });
        return;
    }
    _ = init(d);
}

/// Whether the device was brought up, its display registered.
pub fn isUp() bool {
    return worker != null;
}

/// Bring the device `d` up, register its display and tell the kernel its
/// outputs: false if it cannot be used.
fn init(d: driver.Device) bool {
    api.pci_bus_master(d);
    common = @ptrFromInt(mapCap(d, CFG_COMMON, null) orelse return failDevice("no common configuration"));
    common_mapped = true;
    device_cfg = @ptrFromInt(mapCap(d, CFG_DEVICE, null) orelse return failDevice("no device configuration"));
    var multiplier: u32 = 0;
    const notify_base = mapCap(d, CFG_NOTIFY, &multiplier) orelse return failDevice("no notification area");

    // Reset (what an earlier driver left goes with it), then say who we
    // are: version 1, the IOMMU, and EDIDs and the 3D side if there are.
    wr8(common, C_DEVICE_STATUS, 0);
    while (rd8(common, C_DEVICE_STATUS) != 0) std.atomic.spinLoopHint();
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE);
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER);
    wr32(common, C_DEVICE_FEATURE_SELECT, 0);
    const low = rd32(common, C_DEVICE_FEATURE);
    wr32(common, C_DEVICE_FEATURE_SELECT, 1);
    const high = rd32(common, C_DEVICE_FEATURE);
    if (high & (1 << (F_VERSION_1 - 32)) == 0) return failDevice("no virtio 1.0");
    if (high & (1 << (F_ACCESS_PLATFORM - 32)) == 0)
        return failDevice("its DMA does not go through the IOMMU (no VIRTIO_F_ACCESS_PLATFORM; QEMU: iommu_platform=on)");
    has_edid = low & (1 << cmd.F_EDID) != 0;
    has_virgl = low & (1 << cmd.F_VIRGL) != 0;
    has_context_init = has_virgl and low & (1 << cmd.F_CONTEXT_INIT) != 0;
    has_blob = has_virgl and low & (1 << cmd.F_RESOURCE_BLOB) != 0;
    var wanted: u32 = 0;
    if (has_edid) wanted |= 1 << cmd.F_EDID;
    if (has_virgl) wanted |= 1 << cmd.F_VIRGL;
    if (has_context_init) wanted |= 1 << cmd.F_CONTEXT_INIT;
    if (has_blob) wanted |= 1 << cmd.F_RESOURCE_BLOB;
    wr32(common, C_DRIVER_FEATURE_SELECT, 0);
    wr32(common, C_DRIVER_FEATURE, wanted);
    wr32(common, C_DRIVER_FEATURE_SELECT, 1);
    wr32(common, C_DRIVER_FEATURE, 1 << (F_VERSION_1 - 32) | 1 << (F_ACCESS_PLATFORM - 32));
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK);
    if (rd8(common, C_DEVICE_STATUS) & STATUS_FEATURES_OK == 0) return failDevice("features refused");

    const scanouts = rd32(device_cfg, CFG_NUM_SCANOUTS);
    if (scanouts == 0) return failDevice("no outputs");
    n_scanouts = @min(scanouts, uapi.GPU_MAX_OUTPUTS);

    // The control queue: descriptors in one page, the rings in another,
    // the commands' buffers in pages of their own.
    wr16(common, C_QUEUE_SELECT, cmd.CONTROLQ);
    const offered = rd16(common, C_QUEUE_SIZE);
    if (offered == 0) return failDevice("no control queue");
    q_size = @min(offered, QUEUE_LEN);
    if (q_size < 3 * 4) return failDevice("a control queue too small");
    wr16(common, C_QUEUE_SIZE, q_size);
    const desc_page = api.alloc_page();
    const rings_page = api.alloc_page();
    big_cmd = api.alloc_page();
    big_resp = api.alloc_page();
    if (desc_page == 0 or rings_page == 0 or big_cmd == 0 or big_resp == 0) return fail("no memory");
    var k: usize = 0;
    while (k < NCMD) : (k += PER_PAGE) {
        const page = api.alloc_page();
        if (page == 0) return fail("no memory");
        for (0..PER_PAGE) |j| cmds[k + j] = .{ .iova = page + j * BUF, .addr = api.page_address(page) + j * BUF };
    }
    const rings: [*]u8 = @ptrFromInt(api.page_address(rings_page));
    q_desc = @ptrFromInt(api.page_address(desc_page));
    q_avail_idx = @ptrCast(@alignCast(rings + 2));
    q_avail_ring = @ptrCast(@alignCast(rings + 4));
    q_used_idx = @ptrCast(@alignCast(rings + USED_AT + 2));
    q_used_ring = @ptrCast(@alignCast(rings + USED_AT + 4));
    q_notify = @ptrFromInt(notify_base + @as(usize, rd16(common, C_QUEUE_NOTIFY_OFF)) * multiplier);
    wr64(common, C_QUEUE_DESC, desc_page);
    wr64(common, C_QUEUE_DRIVER, rings_page);
    wr64(common, C_QUEUE_DEVICE, rings_page + USED_AT);
    for (0..q_size) |i| free_ids[i] = @intCast(q_size - 1 - i);
    n_free = q_size;
    q_seen = 0;

    // The configuration's interrupt (the outputs changed) on entry 0, the
    // queue's on entry 1.
    if (!api.msix_setup(d, 0, onConfigInterrupt) or !api.msix_setup(d, 1, onQueueInterrupt)) return failDevice("no MSI-X");
    wr16(common, C_CONFIG_MSIX, 0);
    if (rd16(common, C_CONFIG_MSIX) != 0) logf(.warn, "no interrupt for the outputs' changes", .{});
    wr16(common, C_QUEUE_MSIX, 1);
    if (rd16(common, C_QUEUE_MSIX) != 1) return failDevice("the control queue's interrupt refused");
    wr16(common, C_QUEUE_ENABLE, 1);
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK);

    // What the device has, then the display registered with it.
    // A virtio device takes any bus address (`VIRTIO_F_ACCESS_PLATFORM`).
    var desc: driver.GpuDescription = .{ .outputs = n_scanouts, .features = 0, .n_capsets = 0, .dma_bits = 64 };
    if (has_edid) desc.features |= uapi.GPU_F_EDID;
    if (has_virgl) {
        desc.features |= uapi.GPU_F_3D;
        if (has_context_init) desc.features |= uapi.GPU_F_CONTEXT_INIT;
        if (has_blob) desc.features |= uapi.GPU_F_BLOB;
        askCapsets(&desc, rd32(device_cfg, CFG_NUM_CAPSETS));
    }
    display = api.gpu_register(&desc, submit) orelse return fail("the kernel's display refused it");
    counters = api.gpu_counters(display) orelse &no_counters;
    // Events seen before now are in what is asked now.
    wr32(device_cfg, CFG_EVENTS_CLEAR, cmd.EVENT_DISPLAY);
    askOutputs(false);
    worker = api.thread_spawn(work) orelse return fail("no thread for it");
    logf(.info, "{d} output(s), EDID {s}, 3D {s}", .{ n_scanouts, if (has_edid) "yes" else "no", if (has_virgl) "yes" else "no" });
    for (desc.capsets[0..desc.n_capsets]) |c| logf(.info, "capability set {d}, version {d}, {d} bytes", .{ c.id, c.max_version, c.max_size });
    return true;
}

fn onConfigInterrupt() callconv(.c) void {
    config_pending = true;
}

fn onQueueInterrupt() callconv(.c) void {
    counters.interrupts += 1;
}

/// The driver's thread: the answers taken in as they come (by the check
/// of its wait, `wake`), and the outputs asked again when the host has
/// changed them.
fn work() callconv(.c) void {
    while (true) {
        api.wait_while(wake, null);
        if (config_pending) {
            config_pending = false;
            const events = rd32(device_cfg, CFG_EVENTS_READ);
            if (events & cmd.EVENT_DISPLAY != 0) {
                counters.config_changes += 1;
                // Cleared first: a change while they are asked comes again.
                wr32(device_cfg, CFG_EVENTS_CLEAR, cmd.EVENT_DISPLAY);
                askOutputs(true);
            }
        }
    }
}

/// The wait's check: the device told of the commands put on the queue,
/// its answers taken in; true when the thread has something to do.
fn wake(_: ?*anyopaque) callconv(.c) bool {
    renotify();
    tellDevice();
    reap();
    return config_pending;
}

/// How long a command may go unanswered before the device is told of
/// the queue again (`renotify`).
const STALE_NS = 50 * 1000 * 1000;
var notified_at: u64 = 0;
var used_seen: u16 = 0;

/// Whether the device has commands it has not answered: the wait ends
/// every few milliseconds meanwhile (`driver_proc.device_busy`).
pub fn deviceBusy() bool {
    return n_free != q_size;
}

/// The device told of the queue again when a command has gone
/// unanswered for `STALE_NS`. QEMU's `virtio-gpu-gl` can leave what was
/// put in unread: reset while a blob of the host's was still being
/// unmapped, it puts its first look at the queue off until the unmapping
/// ends, and then does not look again until it is told (QEMU 11.1,
/// `virtio_gpu_gl_handle_ctrl` returns before it takes the commands).
fn renotify() void {
    if (n_free == q_size) return;
    const now = api.clock_ns();
    if (q_used_idx.* != used_seen) {
        used_seen = q_used_idx.*;
        notified_at = now;
    } else if (now -% notified_at >= STALE_NS) {
        to_notify = true;
        counters.renotified += 1;
    }
}

fn tellDevice() void {
    if (!to_notify) return;
    to_notify = false;
    notified_at = api.clock_ns();
    asm volatile ("mfence" ::: .{ .memory = true });
    q_notify.* = cmd.CONTROLQ;
}

/// Put a command on the queue: `len` bytes of buffer `c` (at `cmd_iova`),
/// then `more_len` bytes at `more` (a command stream), then room for an
/// answer of `resp_len` bytes at `resp_iova`. Its head descriptor. The
/// caller made sure there are descriptors for it.
fn put(cmd_iova: u64, len: usize, more: u64, more_len: usize, resp_iova: u64, resp_len: usize) u16 {
    const head = takeDesc();
    var d = head;
    q_desc[d] = .{ .addr = cmd_iova, .len = @intCast(len), .flags = DESC_F_NEXT, .next = 0 };
    if (more_len != 0) {
        const next = takeDesc();
        q_desc[d].next = next;
        d = next;
        q_desc[d] = .{ .addr = more, .len = @intCast(more_len), .flags = DESC_F_NEXT, .next = 0 };
    }
    const last = takeDesc();
    q_desc[d].next = last;
    q_desc[last] = .{ .addr = resp_iova, .len = @intCast(resp_len), .flags = DESC_F_WRITE, .next = 0 };
    const at = q_avail_idx.*;
    q_avail_ring[at % q_size] = head;
    asm volatile ("" ::: .{ .memory = true });
    q_avail_idx.* = at +% 1;
    to_notify = true;
    counters.commands += 1;
    const in_flight: u64 = (q_size - n_free) / 2;
    if (in_flight > counters.peak_in_flight) counters.peak_in_flight = in_flight;
    return head;
}

fn takeDesc() u16 {
    n_free -= 1;
    return free_ids[n_free];
}

/// The chain of descriptors from `head` free again.
fn freeChain(head: u16) void {
    var d = head;
    while (true) {
        const flags = q_desc[d].flags;
        const next = q_desc[d].next;
        free_ids[n_free] = d;
        n_free += 1;
        if (flags & DESC_F_NEXT == 0) break;
        d = next;
    }
}

/// The answers the device has given since the last look: each command
/// freed and its request ended once all of its commands are answered.
fn reap() void {
    while (q_used_idx.* != q_seen) {
        asm volatile ("" ::: .{ .memory = true });
        const head: u16 = @intCast(q_used_ring[q_seen % q_size].id % q_size);
        q_seen +%= 1;
        freeChain(head);
        counters.answers += 1;
        if (big_busy and head == big_head) {
            answeredBig();
            continue;
        }
        const ci = by_head[head];
        const c = &cmds[ci];
        if (!c.busy) continue;
        c.busy = false;
        const resp: *const cmd.Header = @ptrFromInt(c.addr + RESP_AT);
        answered(c.req, resp);
    }
}

/// One command of request `ri` answered with `resp`.
fn answered(ri: u8, resp: *const cmd.Header) void {
    const r = &reqs[ri];
    const t = resp.type;
    if (t >= cmd.RESP.ERR_FIRST or t == 0) {
        counters.refused += 1;
        if (r.status == uapi.GPU_OK) r.status = uapi.GPU_REFUSED;
    } else if (t == cmd.RESP_OK_MAP_INFO) {
        const m: *const cmd.RespMapInfo = @ptrCast(@alignCast(resp));
        r.value = m.map_info;
    }
    if (r.op == uapi.GPU_SUBMIT) counters.fences += 1;
    r.left -= 1;
    if (r.left != 0) return;
    if (r.unref != 0 and r.status != uapi.GPU_OK) {
        // Made, its memory not attached: let go of, not waited for.
        const id = r.unref;
        r.unref = 0;
        if (startCmd(ri)) |c| {
            r.left = 1;
            send(c, cmd.ResourceUnref{ .resource_id = id });
            return;
        }
    }
    r.busy = false;
    api.gpu_complete(display, r.tag, r.status, r.value);
}

var big_head: u16 = 0;

/// The large buffers' command answered: the driver's own waits for it
/// (`syncBig`); a `GET_CAPSET` request has its data copied to the kernel.
fn answeredBig() void {
    big_busy = false;
    const ri = big_req orelse {
        big_done = true;
        return;
    };
    big_req = null;
    const r = &reqs[ri];
    const resp: [*]const u8 = @ptrFromInt(api.page_address(big_resp));
    const hdr: *const cmd.Header = @ptrCast(@alignCast(resp));
    if (hdr.type != cmd.RESP3D.OK_CAPSET) {
        counters.refused += 1;
        r.status = uapi.GPU_REFUSED;
    } else if (api.gpu_data(display)) |out| {
        const n: usize = @intCast(@min(r.value, 4096 - @sizeOf(cmd.Header)));
        @memcpy(out[0..n], resp[@sizeOf(cmd.Header)..][0..n]);
    }
    r.value = 0;
    r.busy = false;
    api.gpu_complete(display, r.tag, r.status, 0);
}

/// A free command buffer for request `ri` (its descriptors there too),
/// or null.
fn startCmd(ri: u8) ?*Cmd {
    if (n_free < 3) return null;
    for (&cmds) |*c| {
        if (c.busy) continue;
        c.busy = true;
        c.req = ri;
        return c;
    }
    return null;
}

/// Command `c` (its structure `v`) sent, waiting for an answer with no
/// data.
fn send(c: *Cmd, v: anytype) void {
    sendWith(c, std.mem.asBytes(&v), &.{}, 0, 0, @sizeOf(cmd.Header));
}

/// Command `c`: `head`, then `inline_bytes` after it, then `more_len`
/// bytes at `more`; room for `resp_len` bytes of answer.
fn sendWith(c: *Cmd, head: []const u8, inline_bytes: []const u8, more: u64, more_len: usize, resp_len: usize) void {
    const buf: [*]u8 = @ptrFromInt(c.addr);
    @memcpy(buf[0..head.len], head);
    @memcpy(buf[head.len..][0..inline_bytes.len], inline_bytes);
    const resp: *cmd.Header = @ptrFromInt(c.addr + RESP_AT);
    resp.type = 0;
    const h = put(c.iova, head.len + inline_bytes.len, more, more_len, c.iova + RESP_AT, resp_len);
    by_head[h] = @intCast((@intFromPtr(c) - @intFromPtr(&cmds[0])) / @sizeOf(Cmd));
}

/// A free request record, or null.
fn takeReq() ?u8 {
    for (&reqs, 0..) |*r, i| {
        if (r.busy) continue;
        r.* = .{ .busy = true };
        return @intCast(i);
    }
    return null;
}

/// How many of the queue's commands a request makes.
fn commandsOf(req: *const driver.GpuRequest) u8 {
    return switch (req.op) {
        uapi.GPU_CREATE_2D, uapi.GPU_CREATE_3D, uapi.GPU_UNMAP_BLOB => 2,
        uapi.GPU_DESTROY => if (req.flags & uapi.GPU_FLAG_DETACH != 0) 2 else 1,
        else => 1,
    };
}

/// The kernel's request handed to the driver: its commands put on the
/// queue. False when there is no room for them now (it is handed again).
fn submit(req: *const driver.GpuRequest) callconv(.c) bool {
    if (req.op == uapi.GPU_SUBMIT and req.flags & uapi.GPU_FLAG_HOLD != 0) {
        const ri = takeReq() orelse return false;
        reqs[ri] = .{ .busy = true, .tag = req.tag, .op = req.op, .left = 1, .held = true, .ctx = req.ctx };
        return true;
    }
    const n = commandsOf(req);
    if (n_free < 3 * @as(u16, n)) return false;
    var free_cmds: usize = 0;
    for (cmds) |c| free_cmds += @intFromBool(!c.busy);
    if (free_cmds < n) return false;
    if (req.op == uapi.GPU_GET_CAPSET and big_busy) return false;
    const ri = takeReq() orelse return false;
    const r = &reqs[ri];
    r.tag = req.tag;
    r.op = req.op;
    r.left = n;
    const one = startCmd(ri).?;
    const Rect = cmd.Rect{ .x = req.x, .y = req.y, .width = req.w, .height = req.h };
    switch (req.op) {
        uapi.GPU_CREATE_2D => {
            send(one, cmd.ResourceCreate2d{ .resource_id = req.resource, .format = cmd.FORMAT_B8G8R8X8_UNORM, .width = req.w, .height = req.h });
            attach(startCmd(ri).?, req);
            r.unref = req.resource;
        },
        uapi.GPU_CREATE_3D => {
            send(one, cmd.ResourceCreate3d{
                .resource_id = req.resource,
                .target = req.target,
                .format = req.format,
                .bind = req.bind,
                .width = req.w,
                .height = req.h,
                .depth = req.depth,
                .array_size = req.array_size,
                .last_level = req.last_level,
                .nr_samples = req.nr_samples,
                .flags = req.res_flags,
            });
            attach(startCmd(ri).?, req);
            r.unref = req.resource;
        },
        uapi.GPU_CREATE_BLOB => {
            const entry: cmd.MemEntry = .{ .addr = req.iova, .length = @intCast(req.bytes) };
            const c: cmd.ResourceCreateBlob = .{
                .hdr = .{ .type = cmd.CMD_BLOB.RESOURCE_CREATE_BLOB, .ctx_id = req.ctx },
                .resource_id = req.resource,
                .blob_mem = req.blob_mem,
                .blob_flags = req.blob_flags,
                .nr_entries = @intFromBool(req.bytes != 0),
                .blob_id = req.blob_id,
                .size = req.size,
            };
            sendWith(one, std.mem.asBytes(&c), if (req.bytes != 0) std.mem.asBytes(&entry) else &.{}, 0, 0, @sizeOf(cmd.Header));
        },
        uapi.GPU_DESTROY => if (req.flags & uapi.GPU_FLAG_DETACH != 0) {
            send(one, cmd.DetachBacking{ .resource_id = req.resource });
            send(startCmd(ri).?, cmd.ResourceUnref{ .resource_id = req.resource });
        } else send(one, cmd.ResourceUnref{ .resource_id = req.resource }),
        uapi.GPU_SCANOUT => send(one, cmd.SetScanout{ .r = if (req.resource == 0) .{} else Rect, .scanout_id = req.head, .resource_id = req.resource }),
        uapi.GPU_TRANSFER_2D => send(one, cmd.TransferToHost2d{ .r = Rect, .offset = req.offset, .resource_id = req.resource }),
        uapi.GPU_FLUSH => send(one, cmd.ResourceFlush{ .r = Rect, .resource_id = req.resource }),
        uapi.GPU_CTX_CREATE => {
            var c: cmd.CtxCreate = .{ .hdr = .{ .type = cmd.CMD3D.CTX_CREATE, .ctx_id = req.ctx }, .context_init = req.capset };
            const len = @min(req.name_len, c.debug_name.len);
            @memcpy(c.debug_name[0..len], req.name[0..len]);
            c.nlen = len;
            send(one, c);
        },
        uapi.GPU_CTX_DESTROY => {
            endHeld(req.ctx);
            send(one, cmd.CtxDestroy{ .hdr = .{ .type = cmd.CMD3D.CTX_DESTROY, .ctx_id = req.ctx } });
        },
        uapi.GPU_CTX_ATTACH, uapi.GPU_CTX_DETACH => {
            const t = if (req.op == uapi.GPU_CTX_ATTACH) cmd.CMD3D.CTX_ATTACH_RESOURCE else cmd.CMD3D.CTX_DETACH_RESOURCE;
            send(one, cmd.CtxResource{ .hdr = .{ .type = t, .ctx_id = req.ctx }, .resource_id = req.resource });
        },
        uapi.GPU_TRANSFER_3D => {
            const t = if (req.flags & uapi.GPU_FLAG_TO_HOST != 0) cmd.CMD3D.TRANSFER_TO_HOST_3D else cmd.CMD3D.TRANSFER_FROM_HOST_3D;
            send(one, cmd.TransferHost3d{
                .hdr = .{ .type = t, .ctx_id = req.ctx },
                .box = .{ .x = req.x, .y = req.y, .z = req.z, .w = req.w, .h = req.h, .d = req.d },
                .offset = req.offset,
                .resource_id = req.resource,
                .level = req.level,
                .stride = req.stride,
                .layer_stride = req.layer_stride,
            });
        },
        uapi.GPU_SUBMIT => {
            var c: cmd.CmdSubmit = .{ .hdr = .{ .type = cmd.CMD3D.SUBMIT_3D, .flags = cmd.FLAG_FENCE, .ctx_id = req.ctx, .fence_id = next_fence_id }, .size = @intCast(req.size) };
            next_fence_id += 1;
            if (req.flags & uapi.GPU_FLAG_RING != 0) {
                c.hdr.flags |= cmd.FLAG_INFO_RING_IDX;
                c.hdr.ring_idx = @truncate(req.ring);
            }
            sendWith(one, std.mem.asBytes(&c), &.{}, req.iova, @intCast(req.size), @sizeOf(cmd.Header));
            counters.submitted += 1;
        },
        uapi.GPU_MAP_BLOB => {
            const c: cmd.ResourceMapBlob = .{ .resource_id = req.resource, .offset = req.offset };
            sendWith(one, std.mem.asBytes(&c), &.{}, 0, 0, @sizeOf(cmd.RespMapInfo));
        },
        uapi.GPU_UNMAP_BLOB => {
            send(one, cmd.ResourceUnmapBlob{ .resource_id = req.resource });
            send(startCmd(ri).?, cmd.ResourceUnref{ .resource_id = req.resource });
        },
        uapi.GPU_GET_CAPSET => {
            // Through the large buffers, its answer copied out
            // (`answeredBig`); the command buffer taken is given back.
            one.busy = false;
            r.value = req.size;
            big_req = ri;
            const c: cmd.GetCapset = .{ .capset_id = req.capset, .capset_version = req.version };
            putBig(std.mem.asBytes(&c), @sizeOf(cmd.Header) + @as(usize, @intCast(@min(req.size, 4096 - @sizeOf(cmd.Header)))));
        },
        else => {
            one.busy = false;
            r.busy = false;
            counters.refused += 1;
            api.gpu_complete(display, req.tag, uapi.GPU_UNKNOWN, 0);
        },
    }
    return true;
}

/// The streams of context `ctx` kept from the device ended as refused:
/// the context is destroyed, and they will never be done.
fn endHeld(ctx: u32) void {
    for (&reqs) |*r| {
        if (!r.busy or !r.held or r.ctx != ctx) continue;
        r.busy = false;
        r.held = false;
        api.gpu_complete(display, r.tag, uapi.GPU_REFUSED, 0);
    }
}

/// A resource's memory attached (`ATTACH_BACKING`): one entry, the run
/// of bus addresses the kernel mapped its pages at.
fn attach(c: *Cmd, req: *const driver.GpuRequest) void {
    const a: cmd.AttachBacking = .{ .resource_id = req.resource, .nr_entries = 1 };
    const entry: cmd.MemEntry = .{ .addr = req.iova, .length = @intCast(req.bytes) };
    sendWith(c, std.mem.asBytes(&a), std.mem.asBytes(&entry), 0, 0, @sizeOf(cmd.Header));
}

/// The command of `bytes` put on the queue through the large buffers,
/// room for `resp_len` bytes of answer. They are free.
fn putBig(bytes: []const u8, resp_len: usize) void {
    big_busy = true;
    big_done = false;
    const page: [*]u8 = @ptrFromInt(api.page_address(big_cmd));
    @memcpy(page[0..bytes.len], bytes);
    const resp: *cmd.Header = @ptrFromInt(api.page_address(big_resp));
    resp.type = 0;
    big_head = put(big_cmd, bytes.len, 0, 0, big_resp, resp_len);
}

fn bigFree(_: ?*anyopaque) callconv(.c) bool {
    renotify();
    tellDevice();
    reap();
    return !big_busy and n_free >= 3;
}

fn bigAnswered(_: ?*anyopaque) callconv(.c) bool {
    renotify();
    tellDevice();
    reap();
    return big_done;
}

/// The driver's own command of `bytes` sent through the large buffers
/// and waited for (the requests in flight go on meanwhile): the answer's
/// type, its data in `big_resp`.
fn syncBig(bytes: []const u8, resp_len: usize) u32 {
    api.wait_while(bigFree, null);
    putBig(bytes, resp_len);
    api.wait_while(bigAnswered, null);
    const resp: *const cmd.Header = @ptrFromInt(api.page_address(big_resp));
    if (resp.type >= cmd.RESP.ERR_FIRST) counters.refused += 1;
    return resp.type;
}

/// The capability sets the device has, into `desc`: those whose data
/// fits a page.
fn askCapsets(desc: *driver.GpuDescription, count: u32) void {
    for (0..@min(count, desc.capsets.len)) |i| {
        const c: cmd.GetCapsetInfo = .{ .capset_index = @intCast(i) };
        if (syncBig(std.mem.asBytes(&c), @sizeOf(cmd.RespCapsetInfo)) != cmd.RESP3D.OK_CAPSET_INFO) continue;
        const resp: *const cmd.RespCapsetInfo = @ptrFromInt(api.page_address(big_resp));
        if (resp.capset_max_size == 0 or resp.capset_max_size > 4096 - @sizeOf(cmd.Header)) continue;
        desc.capsets[desc.n_capsets] = .{ .id = resp.capset_id, .max_version = resp.capset_max_version, .max_size = resp.capset_max_size };
        desc.n_capsets += 1;
    }
}

/// What the outputs are (too large for the stack).
var outputs: driver.GpuOutputs = .{};

/// The outputs asked of the device and told to the kernel; `announce` for
/// a change, which programs are told of.
fn askOutputs(announce: bool) void {
    const c: cmd.Header = .{ .type = cmd.CMD.GET_DISPLAY_INFO };
    if (syncBig(std.mem.asBytes(&c), @sizeOf(cmd.RespDisplayInfo)) != cmd.RESP.OK_DISPLAY_INFO) {
        logf(.warn, "no display info", .{});
        return;
    }
    var info: [cmd.MAX_SCANOUTS]cmd.Output = undefined;
    const resp: *const cmd.RespDisplayInfo = @ptrFromInt(api.page_address(big_resp));
    cmd.displayInfo(resp, n_scanouts, &info) orelse return;
    outputs = .{ .announce = @intFromBool(announce), .n = n_scanouts };
    for (outputs.outputs[0..n_scanouts], info[0..n_scanouts], 0..) |*o, in, h| {
        o.* = .{ .enabled = @intFromBool(in.enabled), .width = in.width, .height = in.height };
        if (!has_edid) continue;
        const e: cmd.GetEdid = .{ .scanout = @intCast(h) };
        if (syncBig(std.mem.asBytes(&e), @sizeOf(cmd.RespEdid)) != cmd.RESP.OK_EDID) continue;
        const r: *const cmd.RespEdid = @ptrFromInt(api.page_address(big_resp));
        const bytes = cmd.edidOf(r) orelse continue;
        @memcpy(o.edid[0..bytes.len], bytes);
        o.edid_len = @intCast(bytes.len);
    }
    api.gpu_outputs(display, &outputs);
}
