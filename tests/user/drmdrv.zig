//! `/test/drmdrv <node>`: a GPU's driver as a process, in small: it
//! serves a DRM render node (`/dev/dri/renderD<n>`, `kernel/drm/served.zig`)
//! whose driver's range the kernel forwards to it, on QEMU's `edu` device
//! behind an IOMMU (the `userdriver` scenarios), driven through the
//! driver interface (`drivers/driver.zig`) with system calls behind it
//! (`drivers/driver_proc.zig`), the node's calls made directly.
//!
//! Its requests (`/test/drmuse` makes them), from `DRM_COMMAND_BASE` on
//! as a DRM driver's own:
//!
//! - `GEM_NEW` (a `GemNew`): a buffer of `size` bytes made
//!   (`DRM_BUFFER_NEW`), filled by the device's DMA, each page with
//!   `fill` and its offset in the page (left zeros for `NO_FILL`); given
//!   to the caller, its handle and offset written into the argument by
//!   the kernel (or the call `ENOMEM` past the caller's `limit gpu`), the
//!   driver's id for it by the driver.
//! - `GEM_INFO` (a `GemInfo`): the buffer of the caller's handle, named
//!   for the driver by the kernel (`NODE_RETRY` with the handle): its id,
//!   the offset the caller's file maps it at, and the sum of its bytes;
//!   `ENOENT` for a handle on none of its buffers.
//! - `EVENT` (an `Event`): answered at once; after `delay_ms` an event
//!   (`EventMsg`, of type `EVENT_TYPE`) sent to the caller's file.
//! - `SUBMIT` (a `Submit`): work of the device's, as a GPU's submit: if it
//!   names a sync object to wait for, the kernel asked to wait for its
//!   point first (`NODE_RETRY` with the wait), and the point's status
//!   given back as the result if it is an error; then answered at once,
//!   a fence of the driver's put in the caller's sync object (at
//!   `point`, or in place of its fence for 0); after `delay_ms` and a DMA
//!   of the device's, the fence signalled (`DRM_FENCE_SIGNAL`), with `EIO`
//!   for `SUBMIT_FAIL`, never for `SUBMIT_HANG`.
//! - `STATS` (a `Stats`): what it was told and did.
//! - `GEM_BAR` (a `GemBar`): a buffer of `size` bytes at `at` of the
//!   device's BAR 0 (its registers: what a program writes there the
//!   device answers, as a GPU's VRAM holds it), made
//!   (`DRM_BUFFER_BAR`) and given as `GEM_NEW`'s.
//! - `BAR_FREE` (a `u64`, the driver's id): the buffer freed
//!   (`DRM_BUFFER_FREE`), every program's mapping of it taken back by the
//!   kernel before it returns.
//! - `GEM_PAIR` (a `GemPair`): two buffers made, left zeros, and given
//!   in one answer; if the second cannot be given, neither is.
//! - `HOLD`: taken and never answered.
//! - any other: `ENOTTY`.
//!
//! A buffer whose last handle is gone, as the ring of releases tells it,
//! is freed. Runs until it is killed; ends with the number of a failing
//! check before it serves.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib;
}
const Sys = lib.Sys;
const proc = @import("driver_proc");
const driver = proc.driver;
const uapi = proc.uapi;

pub const NAME = "edu";
pub const DESC = "QEMU's edu device, as a DRM driver";
pub const DATE = "20261220";
pub const VERSION = [3]i32{ 1, 2, 3 };

// The requests: DRM's encoding (type 'd'), from DRM_COMMAND_BASE.
fn ioc(dir: u32, nr: u32, size: u32) u32 {
    return (dir << 30) | (size << 16) | (0x64 << 8) | (0x40 + nr);
}
pub const GemNew = extern struct { size: u64, fill: u32, handle: u32 = 0, offset: u64 = 0, id: u64 = 0 };
pub const GemInfo = extern struct { handle: u32, _pad: u32 = 0, id: u64 = 0, offset: u64 = 0, sum: u64 = 0 };
pub const Event = extern struct { value: u64, delay_ms: u64 };
pub const Stats = extern struct { opens: u64 = 0, releases: u64 = 0, gone: u64 = 0, freed: u64 = 0, buffers: u64 = 0, submits: u64 = 0, signalled: u64 = 0, refused: u64 = 0 };
pub const Submit = extern struct { syncobj: u32, flags: u32 = 0, point: u64 = 0, delay_ms: u64 = 0, wait_syncobj: u32 = 0, _pad: u32 = 0, wait_point: u64 = 0 };
pub const SUBMIT_HANG: u32 = 1;
pub const SUBMIT_FAIL: u32 = 2;
pub const GEM_NEW = ioc(3, 0, @sizeOf(GemNew));
pub const GEM_INFO = ioc(3, 1, @sizeOf(GemInfo));
pub const EVENT = ioc(1, 2, @sizeOf(Event));
pub const STATS = ioc(2, 3, @sizeOf(Stats));
pub const HOLD = ioc(0, 4, 0);
pub const GemBar = extern struct { at: u64, size: u64, handle: u32 = 0, _pad: u32 = 0, offset: u64 = 0, id: u64 = 0 };
pub const GEM_BAR = ioc(3, 6, @sizeOf(GemBar));
pub const BAR_FREE = ioc(1, 7, 8);
pub const GemPair = extern struct { size: [2]u64, handle: [2]u32 = .{ 0, 0 }, offset: [2]u64 = .{ 0, 0 } };
pub const GEM_PAIR = ioc(3, 8, @sizeOf(GemPair));
pub const SUBMIT = ioc(1, 5, @sizeOf(Submit));

/// The event `EVENT` sends: a DRM event of the driver's own type.
pub const EVENT_TYPE: u32 = 0x8000_0001;
pub const EventMsg = extern struct { type: u32, length: u32, value: u64 };

/// The largest buffer `GEM_NEW` makes.
pub const MAX_SIZE: u64 = 4 << 20;
/// A `GemNew.fill` for a buffer left as it is made, zeros, not filled by
/// the device (a DMA of a page takes it a tenth of a second).
pub const NO_FILL: u32 = 0xFFFF_FFFF;

const ENOENT = 2;
const EIO = 5;
const ENOMEM = 12;
const EEXIST = 17;
const EINVAL = 22;
const ENOTTY = 25;

// The edu device's registers (QEMU's `hw/misc/edu.c`).
const R_IDENT = 0x00;
const R_IRQ_STATUS = 0x24;
const R_IRQ_ACK = 0x64;
const R_DMA_SRC = 0x80;
const R_DMA_DST = 0x88;
const R_DMA_COUNT = 0x90;
const R_DMA_CMD = 0x98;
const EDU_BUFFER = 0x40000;
const IRQ_DMA = 0x100;

var api: *const driver.Api = undefined;
var regs: [*]volatile u32 = undefined;
var seen: u32 = 0;
/// A page of the driver's own the device's DMA starts from.
var staging: u64 = 0;
var staging_mem: [*]u8 = undefined;
/// The memory shared with the kernel.
var shared: [*]u8 = undefined;
var stats: Stats = .{};

/// A buffer of the driver's: its id, bus address, mapping here, size.
const Buffer = struct { id: u64 = 0, iova: u64 = 0, addr: u64 = 0, size: u64 = 0 };
var buffers: [64]Buffer = @splat(.{});
var next_id: u64 = 1;
/// The id of the next fence a submit's answer names.
var next_fence: u64 = 1;

fn reg(off: usize) *volatile u32 {
    return &regs[off / 4];
}

fn check(ok: bool, n: u8) void {
    if (!ok) {
        lib.print("drmdrv: check {d} failed\n", .{n});
        lib.exit(n);
    }
}

fn onIrq() callconv(.c) void {
    const status = reg(R_IRQ_STATUS).*;
    seen |= status;
    reg(R_IRQ_ACK).* = status;
}

fn hasSeen(arg: ?*anyopaque) callconv(.c) bool {
    const want: u32 = @intCast(@intFromPtr(arg));
    return seen & want == want;
}

fn waitFor(cause: u32) void {
    api.wait_while(&hasSeen, @ptrFromInt(cause));
    seen &= ~cause;
}

/// A DMA of the device's, waited for: `count` bytes from `src` to `dst`,
/// into memory if `to_ram`.
fn dma(src: u64, dst: u64, count: u32, to_ram: bool) void {
    reg(R_DMA_SRC).* = @intCast(src);
    reg(R_DMA_DST).* = @intCast(dst);
    reg(R_DMA_COUNT).* = count;
    reg(R_DMA_CMD).* = 1 | (if (to_ram) @as(u32, 2) else 0) | 4;
    waitFor(IRQ_DMA);
}

fn ioctl(cmd: u32, arg: u64) u64 {
    return lib.syscall(Sys.ioctl, proc.descriptor(), cmd, arg);
}

fn isErr(r: u64, e: u64) bool {
    return r == @as(u64, @bitCast(-@as(i64, @intCast(e))));
}

fn errno(e: u64) i64 {
    return -@as(i64, @intCast(e));
}

fn header() *uapi.NodeHeader {
    return @ptrCast(@alignCast(shared));
}

fn request(i: u32) *uapi.NodeRequest {
    return @ptrCast(@alignCast(shared + uapi.nodeSlot(i)));
}

fn data(i: u32) [*]u8 {
    return shared + uapi.nodeData(i);
}

fn find(id: u64) ?*Buffer {
    if (id == 0) return null;
    for (&buffers) |*b| if (b.id == id) return b;
    return null;
}

/// The releases the kernel has told: a file's counted, a buffer's freed.
fn takeReleases(h: *uapi.NodeHeader) void {
    while (@atomicLoad(u32, &h.rel_head, .acquire) != h.rel_tail) {
        const entry = h.rel[h.rel_tail % uapi.NODE_RELEASES];
        @atomicStore(u32, &h.rel_tail, h.rel_tail +% 1, .release);
        if (entry & uapi.NODE_RELEASE_BUFFER == 0) {
            stats.releases += 1;
            continue;
        }
        stats.gone += 1;
        const id = entry & ~uapi.NODE_RELEASE_BUFFER;
        const b = find(id) orelse continue;
        if (b.addr != 0) _ = lib.munmap(b.addr, b.size);
        if (ioctl(uapi.DRM_BUFFER_FREE, @intFromPtr(&id)) == 0) stats.freed += 1;
        b.* = .{};
    }
}

fn hasWork(_: ?*anyopaque) callconv(.c) bool {
    const h = header();
    return @atomicLoad(u32, &h.sq_head, .acquire) != h.sq_tail or
        @atomicLoad(u32, &h.rel_head, .acquire) != h.rel_tail;
}

/// The answer to the request `tag` put in, the kernel told.
fn answer(tag: u32, how: u32, result: i64) void {
    const q = request(tag & 0xFFFF);
    q.answer = how;
    q.result = result;
    const h = header();
    @atomicStore(u32, &h.cq[h.cq_head % uapi.NODE_SLOTS], tag, .monotonic);
    @atomicStore(u32, &h.cq_head, h.cq_head +% 1, .release);
    _ = lib.syscall(Sys.ioctl, proc.descriptor(), uapi.NODE_KICK, 0);
}

/// A new buffer of `size` bytes, each page filled by the device with
/// `fill` and the byte's offset in the page: its entry, or the error.
fn newBuffer(size: u64, fill: u32) union(enum) { b: *Buffer, err: u64 } {
    const free = for (&buffers) |*b| {
        if (b.id == 0) break b;
    } else return .{ .err = ENOMEM };
    var nb: uapi.DrmBuffer = .{ .size = size, .id = next_id };
    const r = ioctl(uapi.DRM_BUFFER_NEW, @intFromPtr(&nb));
    if (lib.isError(r)) return .{ .err = 0 -% r };
    next_id += 1;
    const len = std.mem.alignForward(u64, size, 4096);
    const m = lib.syscall6(Sys.mmap, 0, len, 3, 1, proc.descriptor(), nb.offset);
    if (lib.isError(m)) return .{ .err = EIO };
    free.* = .{ .id = nb.id, .iova = nb.iova, .addr = m, .size = len };
    stats.buffers += 1;
    if (fill == NO_FILL) return .{ .b = free };
    for (0..4096) |j| staging_mem[j] = @truncate(fill +% @as(u32, @intCast(j)));
    // Into the device's buffer, and from there into each page of it.
    dma(staging, EDU_BUFFER, 4096, false);
    var at: u64 = 0;
    while (at < len) : (at += 4096) dma(EDU_BUFFER, nb.iova + at, 4096, true);
    return .{ .b = free };
}

fn handle(tag: u32) void {
    const i = tag & 0xFFFF;
    const q = request(i);
    const d = data(i);
    q.n_ranges = 0;
    q.n_handles = 0;
    q.n_gives = 0;
    if (q.op == uapi.NODE_OPEN) {
        stats.opens += 1;
        return answer(tag, uapi.NODE_DONE, 0);
    }
    switch (q.cmd) {
        GEM_NEW => {
            const g = std.mem.bytesAsValue(GemNew, d[0..@sizeOf(GemNew)]);
            if (g.size == 0 or g.size > MAX_SIZE) return answer(tag, uapi.NODE_DONE, errno(EINVAL));
            const b = switch (newBuffer(g.size, g.fill)) {
                .b => |b| b,
                .err => |e| return answer(tag, uapi.NODE_DONE, errno(e)),
            };
            g.id = b.id;
            q.gives[0] = .{ .id = b.id, .handle_at = @offsetOf(GemNew, "handle"), .offset_at = @offsetOf(GemNew, "offset") };
            q.n_gives = 1;
            answer(tag, uapi.NODE_DONE, 0);
        },
        GEM_INFO => {
            const g = std.mem.bytesAsValue(GemInfo, d[0..@sizeOf(GemInfo)]);
            if (q.round == 0) {
                q.handles[0] = g.handle;
                q.n_handles = 1;
                return answer(tag, uapi.NODE_RETRY, 0);
            }
            const b = find(q.ids[0]) orelse return answer(tag, uapi.NODE_DONE, errno(ENOENT));
            // (One in the BAR it does not map: its sum 0.)
            var sum: u64 = 0;
            if (b.addr != 0) {
                for (@as([*]const u8, @ptrFromInt(b.addr))[0..b.size]) |byte| sum += byte;
            }
            g.id = b.id;
            g.sum = sum;
            q.gives[0] = .{ .id = b.id, .offset_at = @offsetOf(GemInfo, "offset") };
            q.n_gives = 1;
            answer(tag, uapi.NODE_DONE, 0);
        },
        EVENT => {
            const e = std.mem.bytesAsValue(Event, d[0..@sizeOf(Event)]).*;
            const file = q.file;
            answer(tag, uapi.NODE_DONE, 0);
            const ts = [2]u64{ e.delay_ms / 1000, (e.delay_ms % 1000) * 1_000_000 };
            _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
            var de: uapi.DrmEvent = .{ .file = file };
            const msg: EventMsg = .{ .type = EVENT_TYPE, .length = @sizeOf(EventMsg), .value = e.value };
            @memcpy(de.event[0..@sizeOf(EventMsg)], std.mem.asBytes(&msg));
            check(ioctl(uapi.DRM_EVENT, @intFromPtr(&de)) == 0, 40);
        },
        STATS => {
            @memcpy(d[0..@sizeOf(Stats)], std.mem.asBytes(&stats));
            answer(tag, uapi.NODE_DONE, 0);
        },
        SUBMIT => submit(tag, q, std.mem.bytesAsValue(Submit, d[0..@sizeOf(Submit)]).*),
        GEM_BAR => {
            const g = std.mem.bytesAsValue(GemBar, d[0..@sizeOf(GemBar)]);
            const free = for (&buffers) |*b| {
                if (b.id == 0) break b;
            } else return answer(tag, uapi.NODE_DONE, errno(ENOMEM));
            var bb: uapi.DrmBarBuffer = .{ .id = next_id, .bar = 0, .at = g.at, .size = g.size };
            const r = ioctl(uapi.DRM_BUFFER_BAR, @intFromPtr(&bb));
            if (lib.isError(r)) return answer(tag, uapi.NODE_DONE, -@as(i64, @bitCast(0 -% r)));
            next_id += 1;
            free.* = .{ .id = bb.id, .size = g.size };
            stats.buffers += 1;
            g.id = bb.id;
            q.gives[0] = .{ .id = bb.id, .handle_at = @offsetOf(GemBar, "handle"), .offset_at = @offsetOf(GemBar, "offset") };
            q.n_gives = 1;
            answer(tag, uapi.NODE_DONE, 0);
        },
        GEM_PAIR => {
            const g = std.mem.bytesAsValue(GemPair, d[0..@sizeOf(GemPair)]);
            for (0..2) |k| {
                if (g.size[k] == 0 or g.size[k] > MAX_SIZE) return answer(tag, uapi.NODE_DONE, errno(EINVAL));
                const b = switch (newBuffer(g.size[k], NO_FILL)) {
                    .b => |b| b,
                    .err => |e| return answer(tag, uapi.NODE_DONE, errno(e)),
                };
                q.gives[k] = .{ .id = b.id, .handle_at = @intCast(@offsetOf(GemPair, "handle") + 4 * k), .offset_at = @intCast(@offsetOf(GemPair, "offset") + 8 * k) };
            }
            q.n_gives = 2;
            answer(tag, uapi.NODE_DONE, 0);
        },
        BAR_FREE => {
            const id = std.mem.bytesAsValue(u64, d[0..8]).*;
            const b = find(id) orelse return answer(tag, uapi.NODE_DONE, errno(ENOENT));
            const r = ioctl(uapi.DRM_BUFFER_FREE, @intFromPtr(&id));
            if (r == 0) stats.freed += 1;
            b.* = .{};
            answer(tag, uapi.NODE_DONE, if (r == 0) 0 else errno(EIO));
        },
        HOLD => {}, // never answered
        else => answer(tag, uapi.NODE_DONE, errno(ENOTTY)),
    }
}

fn sleepMs(ms: u64) void {
    const ts = [2]u64{ ms / 1000, (ms % 1000) * 1_000_000 };
    _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
}

fn submit(tag: u32, q: *uapi.NodeRequest, s: Submit) void {
    if (s.wait_syncobj != 0) {
        if (q.round == 0) {
            q.waits[0] = .{ .handle = s.wait_syncobj, .point = s.wait_point };
            q.n_waits = 1;
            return answer(tag, uapi.NODE_RETRY, 0);
        }
        if (q.n_waits != 1 or q.waits[0].handle != s.wait_syncobj) return answer(tag, uapi.NODE_DONE, errno(EIO));
        if (q.waits[0].status != 0) return answer(tag, uapi.NODE_DONE, q.waits[0].status);
    }
    const id = next_fence;
    next_fence += 1;
    q.signals[0] = .{ .handle = s.syncobj, .point = s.point, .fence = id };
    q.n_signals = 1;
    answer(tag, uapi.NODE_DONE, 0);
    stats.submits += 1;
    if (s.flags & SUBMIT_HANG != 0) return;
    sleepMs(s.delay_ms);
    dma(staging, EDU_BUFFER, 4096, false);
    var f: uapi.DrmFence = .{ .id = id, .err = if (s.flags & SUBMIT_FAIL != 0) errno32(EIO) else 0 };
    // Refused (`ENOENT`) where the kernel put the fence in no object:
    // the call named a handle the caller has not.
    if (ioctl(uapi.DRM_FENCE_SIGNAL, @intFromPtr(&f)) == 0) stats.signalled += 1 else stats.refused += 1;
}

fn errno32(e: u64) i32 {
    return @intCast(errno(e));
}

fn attachAs(name: []const u8) uapi.DrmAttach {
    var a: uapi.DrmAttach = .{ .name = @splat(0), .major = VERSION[0], .minor = VERSION[1], .patchlevel = VERSION[2] };
    @memcpy(a.name[0..name.len], name);
    @memcpy(a.desc[0..DESC.len], DESC);
    @memcpy(a.date[0..DATE.len], DATE);
    a.dma_bits = 28; // the edu device's DMA reach
    return a;
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len < 2) lib.exit(100);
    api = &proc.api;
    proc.name = "drmdrv";
    check(api.version == driver.VERSION, 1);
    const dev = proc.openWaiting(args[1], 300) orelse lib.exit(2);
    check(dev.vendor == 0x1234 and dev.device == 0x11e8, 3);
    const at = api.map_registers(api.pci_bar(dev, 0), 4096);
    check(at != 0, 4);
    regs = @ptrFromInt(at);
    check(reg(R_IDENT).* == 0x010000ED, 5);
    check(api.msix_setup(dev, 0, &onIrq), 6);
    api.pci_bus_master(dev);
    staging = api.alloc_page();
    check(staging != 0, 7);
    staging_mem = @ptrFromInt(api.page_address(staging));

    // Calls of a DRM node's before there is one: refused.
    var nb: uapi.DrmBuffer = .{ .size = 4096, .id = 1 };
    check(isErr(ioctl(uapi.DRM_BUFFER_NEW, @intFromPtr(&nb)), EINVAL), 8);
    // A name that is no name, a description that is not text: refused.
    var bad = attachAs("a/b");
    check(isErr(ioctl(uapi.DRM_ATTACH, @intFromPtr(&bad)), EINVAL), 9);
    bad = attachAs(NAME);
    bad.desc[0] = 0x07;
    check(isErr(ioctl(uapi.DRM_ATTACH, @intFromPtr(&bad)), EINVAL), 10);
    // A DMA reach too small for a window: refused.
    bad = attachAs(NAME);
    bad.dma_bits = uapi.DRM_DMA_BITS_MIN - 1;
    check(isErr(ioctl(uapi.DRM_ATTACH, @intFromPtr(&bad)), EINVAL), 16);
    var na = attachAs(NAME);
    check(ioctl(uapi.DRM_ATTACH, @intFromPtr(&na)) == 0, 11);
    check(na.window == uapi.DRM_WINDOW_SIZE, 17);
    check(na.size == uapi.NODE_SIZE and na.offset == uapi.NODE_OFFSET, 12);
    check(na.node_minor >= uapi.DRM_MINOR_BASE and na.node_minor < uapi.DRM_MINOR_BASE + 8, 13);
    // One node to a driver.
    var again = attachAs(NAME);
    check(isErr(ioctl(uapi.DRM_ATTACH, @intFromPtr(&again)), 16), 14); // EBUSY
    const m = lib.syscall6(Sys.mmap, 0, na.size, 3, 1, proc.descriptor(), na.offset); // read, write; shared
    check(!lib.isError(m), 15);
    shared = @ptrFromInt(m);

    // Its own calls, refused where they cannot be: an id of 0, one it
    // has, a buffer it has not, an event of DRM's own type, a file there
    // is not.
    nb = .{ .size = 4096, .id = 0 };
    check(isErr(ioctl(uapi.DRM_BUFFER_NEW, @intFromPtr(&nb)), EINVAL), 20);
    nb = .{ .size = uapi.DRM_WINDOW_SIZE + 1, .id = 1000 };
    check(isErr(ioctl(uapi.DRM_BUFFER_NEW, @intFromPtr(&nb)), EINVAL), 21);
    nb = .{ .size = 4096, .id = 1000 };
    check(ioctl(uapi.DRM_BUFFER_NEW, @intFromPtr(&nb)) == 0, 22);
    check(nb.iova >= uapi.DRM_WINDOW_BASE and nb.iova < uapi.DRM_WINDOW_BASE + uapi.DRM_WINDOW_SIZE, 23);
    check(nb.offset == uapi.DRM_BUFFER_OFFSET + nb.iova, 24);
    var dup: uapi.DrmBuffer = .{ .size = 4096, .id = 1000 };
    check(isErr(ioctl(uapi.DRM_BUFFER_NEW, @intFromPtr(&dup)), EEXIST), 25);
    var gone_id: u64 = 1000;
    check(ioctl(uapi.DRM_BUFFER_FREE, @intFromPtr(&gone_id)) == 0, 26);
    check(isErr(ioctl(uapi.DRM_BUFFER_FREE, @intFromPtr(&gone_id)), ENOENT), 27);
    // A buffer in its BAR: refused where it is no BAR's, past its end,
    // not of whole pages, of an id it has; made and freed.
    var bb: uapi.DrmBarBuffer = .{ .id = 1001, .bar = 1, .at = 0, .size = 4096 };
    check(isErr(ioctl(uapi.DRM_BUFFER_BAR, @intFromPtr(&bb)), EINVAL), 33);
    bb = .{ .id = 1001, .bar = 0, .at = 1 << 20, .size = 4096 };
    check(isErr(ioctl(uapi.DRM_BUFFER_BAR, @intFromPtr(&bb)), EINVAL), 34);
    bb = .{ .id = 1001, .bar = 0, .at = 0, .size = 100 };
    check(isErr(ioctl(uapi.DRM_BUFFER_BAR, @intFromPtr(&bb)), EINVAL), 35);
    bb = .{ .id = 1001, .bar = 0, .at = 0x80000, .size = 4096 };
    check(ioctl(uapi.DRM_BUFFER_BAR, @intFromPtr(&bb)) == 0, 36);
    check(isErr(ioctl(uapi.DRM_BUFFER_BAR, @intFromPtr(&bb)), EEXIST), 37);
    gone_id = 1001;
    check(ioctl(uapi.DRM_BUFFER_FREE, @intFromPtr(&gone_id)) == 0, 38);
    var de: uapi.DrmEvent = .{ .file = 1 };
    de.event[4] = 16; // a length, of type 0 (a vertical blank's)
    check(isErr(ioctl(uapi.DRM_EVENT, @intFromPtr(&de)), EINVAL), 28);
    const msg: EventMsg = .{ .type = EVENT_TYPE, .length = 16, .value = 0 };
    de = .{ .file = 1 << 40 };
    @memcpy(de.event[0..16], std.mem.asBytes(&msg));
    check(isErr(ioctl(uapi.DRM_EVENT, @intFromPtr(&de)), ENOENT), 29);
    // A fence signalled that it has not, of id 0, or with no error
    // number.
    var df: uapi.DrmFence = .{ .id = 77 };
    check(isErr(ioctl(uapi.DRM_FENCE_SIGNAL, @intFromPtr(&df)), ENOENT), 30);
    df = .{ .id = 0 };
    check(isErr(ioctl(uapi.DRM_FENCE_SIGNAL, @intFromPtr(&df)), EINVAL), 31);
    df = .{ .id = 77, .err = 5 };
    check(isErr(ioctl(uapi.DRM_FENCE_SIGNAL, @intFromPtr(&df)), EINVAL), 32);

    while (true) {
        api.wait_while(&hasWork, null);
        const h = header();
        takeReleases(h);
        while (@atomicLoad(u32, &h.sq_head, .acquire) != h.sq_tail) {
            // Releases first, before each request (as `/test/nodedrv`).
            takeReleases(h);
            const tag = h.sq[h.sq_tail % uapi.NODE_SLOTS];
            @atomicStore(u32, &h.sq_tail, h.sq_tail +% 1, .release);
            handle(tag);
        }
    }
}
