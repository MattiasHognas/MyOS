//! A display whose driver is a process: DRM's card (`drm/drm.zig`), and
//! the kernel's side of the rings it shares with the driver (what is in
//! them, and the calls, are `drivers/pcidev_uapi.zig`, "A display whose
//! driver is the process"). The driver is `drivers/virtio_gpu.zig`.
//!
//! The card is the kernel's for as long as the kernel runs: made for the
//! device's slot by whoever starts its driver, made DRM's device at the
//! driver's first attach (`GPU_ATTACH`, which says its outputs, what it
//! does and its capability sets), and found the same by every driver
//! after it: an attach that says another device is refused.
//!
//! **A driver run by hand.** A display device (PCI class 0x03) the
//! kernel started no driver for is given its display at the first
//! `GPU_ATTACH` of whoever claimed it (`makeLate`). Its card takes the
//! firmware's place only while no program has that one open (`EBUSY`
//! otherwise: the driver the kernel starts takes it under them, as
//! Linux's takes `simpledrm`'s), and once that driver is gone and no
//! program holds the card, DRM's card is the firmware's again
//! (`revert`), and the next driver may say another display.
//!
//! **What is the kernel's.** DRM calls this side as it called a driver
//! in the kernel (`drm.VirtioOps`, `drm.Virgl`), under DRM's lock. The
//! resource numbers are given out here, and each resource is noted with
//! what made it. A resource's memory is the pages DRM pinned, mapped in
//! the device's domain for as long as the resource is, as one run of bus
//! addresses (`iommu.Window`), so its backing is one entry. A command
//! stream is copied into a pool of pages of the kernel's own, mapped once
//! in each driver's domain, and is the device's until its fence is
//! answered. Which contexts there are is noted here too: a request that
//! names a context the device does not have is not sent. The places of
//! the host-visible region are given out here (the region found in the
//! configuration space), so no place is given twice whatever the driver
//! says. An output's EDID comes from the driver as bytes, and is checked
//! and made into modes here.
//!
//! **Requests.** Each is one of `SLOTS` slots (`pcblock_core.zig`), its
//! `driver.GpuRequest` written into the slot of the memory the two
//! share, its tag put in the submission ring. Those of a commit but the
//! last (a scanout, a transfer) are not waited for; the last (the flush)
//! is, and so the commit's commands are told to the driver together and
//! waited for once. A command stream is not waited for: its fence is
//! signalled when its request ends. The others are waited for, for up to
//! `HOLD_NS`: a driver that holds one longer is killed, and so started
//! again.
//!
//! **A driver that ends.** Its requests end with `GPU_NO_DEVICE`: those
//! waited for fail, and the fences of its streams are signalled. Requests
//! made while no driver serves wait up to `WAIT_NS` for one. The next
//! driver's attach is followed by the kernel's own requests, before any
//! other (`replay`): each 2D resource made again with the same number on
//! the same pages, and each output's scanout set again and its picture
//! sent, so the display comes back as it was. What the host's renderer
//! held cannot be made again (the streams that made it are not read
//! here): contexts, 3D resources and blobs of the host's are lost, and
//! DRM ends a file's 3D calls with `ECANCELED` until it closes
//! (`generation`). A place of the host-visible region a mapping still
//! holds stays held until the mapping goes.
//!
//! **A context that hangs.** The kernel's thread watches the streams
//! out (`gpu_watch`): a context whose stream goes unanswered too long is
//! reset alone (`watchStreams`): its streams' fences signalled with
//! `ETIME`, the context destroyed on the host and forgotten here (DRM's
//! calls on it `ECANCELED`, `ctxLost`). Its streams stay the device's
//! until it answers them; too many such, and the driver is killed.

const std = @import("std");

const abi = @import("abi");
const E = abi.E;
const uapi = @import("../drivers/pcidev_uapi.zig");
const driver = @import("../drivers/driver.zig");
const cmd = @import("../drivers/virtio_gpu_cmd.zig");
const iommu = @import("../drivers/iommu.zig");
const iova = @import("../drivers/iova.zig");
const pci = @import("../drivers/pci.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const pat = @import("../arch/x86_64/pat.zig");
const drm = @import("drm/drm.zig");
const devtmpfs = @import("fs/devtmpfs.zig");
const edid = @import("drm/edid.zig");
const core = @import("pcblock_core.zig");
const heap = @import("heap.zig");
const memfd = @import("memfd.zig");
const pmm = @import("pmm.zig");
const uaccess = @import("uaccess.zig");
const pcidev = @import("pcidev.zig");
const process = @import("process.zig");
const thread = @import("thread.zig");
const timer = @import("timer.zig");
const clock = @import("clock.zig");
const sync_file = @import("sync_file.zig");
pub const gpu_watch = @import("gpu_watch.zig");
const build_options = @import("build_options");
const WaitQueue = @import("sync/wait_queue.zig").WaitQueue;
const Mutex = @import("sync/mutex.zig").Mutex;
const SpinLock = @import("sync/spinlock.zig").SpinLock;

const kms = drm.kms;
const log = std.log.scoped(.pcgpu);

fn err(e: E) u64 {
    return abi.err(e);
}

pub const SLOTS = core.SLOTS;
comptime {
    std.debug.assert(SLOTS == uapi.GPU_SLOTS);
}

/// The bus addresses of resources' memory: 4 GiB of them, as much as a
/// machine's display memory is, above every DRM node's window and below
/// the high DMA memory (`uapi.GPU_BUS_BASE`).
pub const WINDOW_BASE: u64 = uapi.GPU_WINDOW_BASE;
pub const WINDOW_PAGES: u64 = uapi.GPU_WINDOW_PAGES;
/// The pages command streams are copied into (`Gpu.pool`): 2 MiB, mapped
/// once at each attach at this bus address.
pub const POOL_BASE: u64 = uapi.GPU_POOL_BASE;
pub const POOL_PAGES = uapi.GPU_POOL_PAGES;
/// The most pages of one command stream: as the driver in the kernel
/// took them (half its queue).
pub const MAX_STREAM_PAGES = 126;
/// How long a request waits for a driver, and how long a driver may hold
/// one waited for, by default.
pub const WAIT_NS: u64 = 5 * std.time.ns_per_s;
pub const HOLD_NS: u64 = 10 * std.time.ns_per_s;

/// The test kernel's switches for a context that hangs: while `on`,
/// the streams of a context made by a thread named `name` are kept
/// from the device by the driver (`GPU_FLAG_HOLD`), and a stream is
/// given `ns` before its context is reset. Not in any other kernel:
/// there no context is held back, whatever its thread is named.
pub const hang_test = if (build_options.is_test) struct {
    pub var on: bool = false;
    pub var ns: u64 = gpu_watch.TIMEOUT_NS;
    pub const name = "virgl-hang";
} else struct {};

/// How long a context's stream may go unanswered before the context is
/// reset as hung (`gpu_watch`).
fn hangNs() u64 {
    return if (comptime build_options.is_test) hang_test.ns else gpu_watch.TIMEOUT_NS;
}
/// Streams of reset contexts the device may keep unanswered, in pages of
/// the pool or in slots, before the driver is started again (which
/// resets the whole device, and ends them): a quarter of either.
const ABANDONED_MAX_PAGES = POOL_PAGES / 4;
const ABANDONED_MAX = SLOTS / 4;

const SHARED_PAGES: usize = @intCast(uapi.GPU_SIZE / 4096);

/// What a request's end does: wakes the one who waits for it, ends it
/// alone (the commit's commands before its last), or signals a stream's
/// fence.
const Kind = enum(u8) { waited, posted, fenced };

/// A request in its slot.
const Req = struct {
    kind: Kind = .waited,
    op: u32 = 0,
    done: bool = false,
    /// Its waiter gave up on it: its slot is freed when it ends.
    abandoned: bool = false,
    status: u32 = 0,
    value: u64 = 0,
    fence: ?*sync_file.Fence = null,
    /// Its block of the pool, for a stream (0: none).
    pooled: u64 = 0,
    pool_pages: u32 = 0,
    sent_at: u64 = 0,
    /// A stream's context (`gpu_watch`).
    ctx: u32 = 0,
};

/// A resource, as the kernel notes it.
const Resource = struct {
    id: u32,
    kind: enum(u8) { two_d, three_d, blob },
    /// The attach it was made in (`Gpu.generation`): one of an earlier
    /// is lost but for a 2D one, which `replay` makes again.
    generation: u32,
    width: u32 = 0,
    height: u32 = 0,
    /// Its memory: DRM's pinned pages (held by DRM while it is), and the
    /// bus addresses they are mapped at in the attach `mapped_in` (0:
    /// not mapped).
    pages: []const u64 = &.{},
    at: u64 = 0,
    mapped_in: u32 = 0,
};

/// What an output shows, as last asked.
const Scanout = struct { id: u32 = 0, r: drm.Rect = .{} };

pub const Gpu = struct {
    slot: *pcidev.Slot,
    /// Its driver is run by hand, not started by the kernel: the
    /// display was made at its first attach (`makeLate`). Its card takes
    /// the firmware's place only while no program has that one open,
    /// and gives it back when the driver is gone and no program holds
    /// the card (`revert`).
    hand_run: bool = false,
    /// One attach at a time, and none while the kernel's thread makes
    /// the card or gives it back: what the display is said to be
    /// (`attached`, `has_attach`), `card_made` and `switch_begun`.
    /// Taken before DRM's lock and the slot's.
    attach_lock: Mutex = .{},
    /// What the first attach said: the same for as long as DRM's card is
    /// the display's (a display whose driver is run by hand may be said
    /// anew while it is not).
    attached: uapi.GpuAttach = undefined,
    has_attach: bool = false,
    /// DRM was told the firmware's card is about to be the display's
    /// (`drm.beginSwitch`), and the kernel's thread has yet to make it.
    switch_begun: bool = false,
    /// Under the slot's lock: the claim attached, its process, the
    /// shared memory's pages, the window of bus addresses, and whether
    /// mappings may be made in its domain (until it is detached).
    claim: ?*pcidev.Claim = null,
    pid: u64 = 0,
    shared: [SHARED_PAGES]u64 = undefined,
    window: iommu.Window = undefined,
    window_ok: bool = false,
    tearing: ?*pcidev.Claim = null,
    /// The attaches, counted: the generation of what the device has.
    generation: u32 = 0,
    /// The kernel's requests after an attach are done (`replay`): other
    /// requests are sent from then on.
    serving: bool = false,
    /// Under the slot's lock: the slots, the requests, the kernel's own
    /// counters of the two rings.
    tags: core.Tags = .{},
    reqs: []Req = &.{},
    sq_head: u32 = 0,
    cq_tail: u32 = 0,
    /// Threads waiting for a request's end, a free slot or a driver.
    waiters: WaitQueue = .{},
    /// The pool of the streams' pages (one 2 MiB run where there was
    /// one), its blocks given out under the slot's lock.
    pool: [POOL_PAGES]u64 = undefined,
    pool_words: [POOL_PAGES / 64]u64 = undefined,
    pool_ids: iova.Allocator = undefined,
    /// The resources and the outputs' scanouts (under `res_lock`).
    res_lock: Mutex = .{},
    resources: std.ArrayListUnmanaged(Resource) = .empty,
    scanouts: [kms.MAX_HEADS]Scanout = @splat(.{}),
    next_id: u32 = 1,
    /// The contexts the device has now (under `res_lock`).
    contexts: std.ArrayListUnmanaged(u32) = .empty,
    /// The host-visible region: where it is, and its places.
    host_visible_phys: u64 = 0,
    space: cmd.Space = .{},
    space_lock: SpinLock = .{},
    /// What the kernel's thread has to do (`worker`), under `work_lock`.
    work_lock: SpinLock = .{},
    work_waiters: WaitQueue = .{},
    work_attach: bool = false,
    work_outputs: bool = false,
    /// The firmware's card may be DRM's again (`revert`).
    work_revert: bool = false,
    /// A stream went out while the kernel's thread slept with no time
    /// to look again: the streams to watch.
    work_watch: bool = false,
    /// The kernel's thread sleeps with no time to look again: it saw no
    /// stream out, and none sent, for a whole `hangNs`. Only then does a
    /// stream sent wake it; while streams come and go it looks once a
    /// `hangNs` on its own, and a frame costs no wake-up.
    watch_asleep: bool = false,
    /// Streams sent when the kernel's thread last looked.
    watch_seen: u64 = 0,
    to_unmap: ?*drm.HostMap = null,
    /// The outputs the driver said last.
    outputs: *driver.GpuOutputs = undefined,
    /// DRM's device made, and the outputs given it at least once.
    ready: std.atomic.Value(bool) = .init(false),
    /// DRM's device made (the kernel's thread's, under `attach_lock`).
    card_made: bool = false,
    /// The bools DRM reads.
    has_3d: bool = false,
    context_init: bool = false,
    resource_blob: bool = false,
    host_visible: bool = false,
    /// The fences of a driver that ended (`detach`).
    dead_fences: [SLOTS]?*sync_file.Fence = @splat(null),
    /// Under the slot's lock: the streams out and watched, and those
    /// of reset contexts the device has not answered (still the
    /// device's, their pool pages with them).
    watched: u32 = 0,
    abandoned: u32 = 0,
    abandoned_pages: u32 = 0,
    /// When each context's stream was last answered, and the last reset.
    answered: gpu_watch.Answered = .{},
    /// The fences of a reset context's streams (the kernel's thread's).
    hung_fences: [SLOTS]?*sync_file.Fence = @splat(null),
    /// The context whose streams the driver is to keep from the device
    /// (`GPU_FLAG_HOLD`; 0: none), in the test kernel alone (`hang_test`).
    /// Under `res_lock`.
    hold_ctx: u32 = 0,
    stats: Stats = .{},
};

/// What the kernel's side did, counted (tests).
pub const Stats = struct {
    attaches: u64 = 0,
    refused: u64 = 0,
    /// Requests the device refused, and those that ended with no driver.
    errors: u64 = 0,
    no_device: u64 = 0,
    /// Resources there are now, made since boot, and made again after an
    /// attach; contexts there are now; streams sent; mapped blobs now,
    /// and unmapped since boot.
    resources: u64 = 0,
    resources_made: u64 = 0,
    remade: u64 = 0,
    contexts: u64 = 0,
    submitted: u64 = 0,
    mapped: u64 = 0,
    unmapped: u64 = 0,
    kicks: u64 = 0,
    bad: u64 = 0,
    /// Drivers killed for a request they held too long.
    kills: u64 = 0,
    /// Contexts reset for hanging the GPU, and drivers killed for the
    /// streams of reset contexts the device never answered.
    resets: u64 = 0,
    reset_kills: u64 = 0,
};

/// The one display (a machine's virtio-gpu): the drivers' calls name it
/// by their slot, DRM's by this.
var the: ?*Gpu = null;
var gpu_store: Gpu = .{ .slot = undefined };

fn count(field: *u64) void {
    _ = @atomicRmw(u64, field, .Add, 1, .monotonic);
}

/// The test kernel's: display `g` as one whose driver the kernel
/// started (`on` false) or one run by hand, whatever made it; one run by
/// hand gives the card back if it can.
pub const testing = if (build_options.is_test) struct {
    pub fn handRun(g: *Gpu, on: bool) void {
        {
            g.attach_lock.lock();
            defer g.attach_lock.unlock();
            g.hand_run = on;
        }
        if (on) wantRevert(g);
    }
} else struct {};

/// The display, for tests: null without one.
pub fn get() ?*Gpu {
    return the;
}

/// The display of the device of `slot`, made DRM's at its first driver's
/// attach. Null when one is made already, or there is no memory. From a
/// thread, before the device's driver starts.
pub noinline fn make(slot: *pcidev.Slot) ?*Gpu {
    return makeAs(slot, false);
}

noinline fn makeAs(slot: *pcidev.Slot, hand_run: bool) ?*Gpu {
    if (the != null or slot.gpu != null) return null;
    const g = &gpu_store;
    g.slot = slot;
    g.hand_run = hand_run;
    fill(g) catch |e| {
        if (e == error.NoThread) log.err("no thread for the display", .{});
        return null;
    };
    the = g;
    @atomicStore(?*Gpu, &slot.gpu, g, .release);
    return g;
}

/// What a display is made of: its requests, its outputs, the pool and
/// the kernel's thread. Nothing of it is kept when one cannot be had.
noinline fn fill(g: *Gpu) error{ OutOfMemory, NoThread }!void {
    g.reqs = try heap.allocator.alloc(Req, SLOTS);
    errdefer heap.allocator.free(g.reqs);
    for (g.reqs) |*r| r.* = .{};
    g.outputs = try heap.allocator.create(driver.GpuOutputs);
    errdefer heap.allocator.destroy(g.outputs);
    g.outputs.* = .{};
    g.tags.init();
    const huge = pmm.allocHugeZeroed();
    if (huge) |run| {
        for (&g.pool, 0..) |*p, k| p.* = run + k * 4096;
    } else {
        for (&g.pool, 0..) |*p, k| p.* = pmm.alloc() orelse {
            for (g.pool[0..k]) |q| pmm.free(q);
            return error.OutOfMemory;
        };
    }
    errdefer if (huge) |run| pmm.freeHuge(run) else for (&g.pool) |*q| pmm.free(q.*);
    g.pool_ids = iova.Allocator.init(POOL_BASE, &g.pool_words);
    _ = thread.spawn(worker, null) catch return error.NoThread;
}

/// `make` for a display device whose driver was not started by the
/// kernel, at that driver's first attach: one at a time, the display the
/// slot has by then if another attach made it meanwhile.
var make_lock: Mutex = .{};

noinline fn makeLate(slot: *pcidev.Slot) ?*Gpu {
    make_lock.lock();
    defer make_lock.unlock();
    if (@atomicLoad(?*Gpu, &slot.gpu, .acquire)) |g| return g;
    const g = makeAs(slot, true) orelse return null;
    log.info("{s}: a display of a driver run by hand", .{slot.nodeName()});
    return g;
}

fn header(g: *Gpu) *uapi.GpuHeader {
    return @ptrCast(@alignCast(pmm.physToVirt(g.shared[0])));
}

/// Slot `i`'s request in the shared memory.
fn slotReq(g: *Gpu, i: u16) *driver.GpuRequest {
    const at = uapi.gpuSlot(i);
    return @ptrCast(@alignCast(pmm.physToVirt(g.shared[@intCast(at / 4096)]) + at % 4096));
}

fn dataPage(g: *Gpu) [*]u8 {
    return pmm.physToVirt(g.shared[@intCast(uapi.gpuData() / 4096)]);
}

// Requests.

/// How a request ended for the caller.
const Outcome = struct { status: u32, value: u64 = 0 };

/// Whether the caller's requests may be sent now (`internal`: the
/// kernel's own after an attach, which go before any other). Under the
/// slot's lock.
fn canSend(g: *Gpu, internal: bool) bool {
    return g.claim != null and (g.serving or internal);
}

/// A slot for a request, waited for (a driver, a free slot): held. Null
/// when no driver came within `WAIT_NS`. Under the slot's lock.
fn takeSlotLocked(g: *Gpu, internal: bool) ?u16 {
    const until = clock.nanos() + WAIT_NS;
    while (true) {
        if (canSend(g, internal)) {
            if (g.tags.take()) |i| return i;
        } else if (internal) return null; // the driver it was for ended
        const now = clock.nanos();
        if (now >= until) return null;
        _ = g.waiters.waitTimeout(&g.slot.lock, @max(1, (until - now) * timer.HZ / std.time.ns_per_s));
    }
}

/// Request `r` made in slot `i` and sent. Under the slot's lock, with a
/// driver attached.
fn sendLocked(g: *Gpu, i: u16, r: *const driver.GpuRequest, kind: Kind) void {
    const s = slotReq(g, i);
    s.* = r.*;
    s.tag = g.tags.tag(i);
    g.reqs[i] = .{ .kind = kind, .op = r.op, .sent_at = clock.nanos() };
    g.tags.enqueue(i);
    pumpLocked(g);
}

/// The queue's requests put in the submission ring, the driver told if
/// it had taken everything before them. Under the slot's lock.
fn pumpLocked(g: *Gpu) void {
    const c = g.claim orelse return;
    const h = header(g);
    const before = g.sq_head;
    while (g.tags.send()) |i| {
        @atomicStore(u32, &h.sq[g.sq_head % uapi.GPU_SLOTS], g.tags.tag(i), .monotonic);
        g.sq_head +%= 1;
    }
    if (g.sq_head == before) return;
    @atomicStore(u32, &h.sq_head, g.sq_head, .seq_cst);
    asm volatile ("mfence" ::: .{ .memory = true });
    const tail = @atomicLoad(u32, &h.sq_tail, .seq_cst);
    if (tail == before or uapi.gpuFilled(before, tail) == null) pcidev.eventLocked(c);
}

/// A request sent and its end waited for: how it ended (`GPU_NO_DEVICE`
/// when no driver came, or it died with it). A driver that holds it past
/// `HOLD_NS` is killed. `data`, for a capability set, gets the page of
/// data's first bytes as the request ends.
fn call(g: *Gpu, r: driver.GpuRequest, internal: bool, data: []u8) Outcome {
    var kill: u64 = 0;
    const out: Outcome = blk: {
        const held = g.slot.lock.acquire();
        defer g.slot.lock.release(held);
        const i = takeSlotLocked(g, internal) orelse {
            g.stats.no_device += 1;
            return .{ .status = uapi.GPU_NO_DEVICE };
        };
        sendLocked(g, i, &r, .waited);
        const until = clock.nanos() + HOLD_NS;
        while (!g.reqs[i].done) {
            const now = clock.nanos();
            if (now >= until) {
                // Given up on: its slot goes when it ends.
                g.reqs[i].abandoned = true;
                kill = g.pid;
                g.stats.kills += 1;
                break :blk .{ .status = uapi.GPU_NO_DEVICE };
            }
            _ = g.waiters.waitTimeout(&g.slot.lock, @max(1, (until - now) * timer.HZ / std.time.ns_per_s));
        }
        const req = g.reqs[i];
        if (data.len != 0 and req.status == uapi.GPU_OK) @memcpy(data, dataPage(g)[0..data.len]);
        g.tags.put(i);
        _ = g.waiters.wakeAll();
        break :blk .{ .status = req.status, .value = req.value };
    };
    if (kill != 0) {
        log.warn("the display's driver (process {d}) has held a request too long: killed", .{kill});
        _ = process.signalPid(kill, 9);
    }
    if (out.status != uapi.GPU_OK and out.status != uapi.GPU_NO_DEVICE) count(&g.stats.errors);
    return out;
}

/// A request sent and not waited for (`posted`). False if it could not
/// be sent (no driver came).
fn post(g: *Gpu, r: driver.GpuRequest) bool {
    const held = g.slot.lock.acquire();
    defer g.slot.lock.release(held);
    const i = takeSlotLocked(g, false) orelse return false;
    sendLocked(g, i, &r, .posted);
    return true;
}

fn ok(o: Outcome) bool {
    return o.status == uapi.GPU_OK;
}

/// Wait up to `WAIT_NS` for a driver that serves requests: DRM's calls
/// that make something wait here, before they take the resources' lock,
/// so that the kernel's own requests after an attach (`replay`) are not
/// held up by them. Those that let go of something do not wait: what
/// the device had is gone with its driver, or made again without it.
fn waitServing(g: *Gpu) bool {
    const held = g.slot.lock.acquire();
    defer g.slot.lock.release(held);
    const until = clock.nanos() + WAIT_NS;
    while (!canSend(g, false)) {
        const now = clock.nanos();
        if (now >= until) return false;
        _ = g.waiters.waitTimeout(&g.slot.lock, @max(1, (until - now) * timer.HZ / std.time.ns_per_s));
    }
    return true;
}

// The driver's calls (`pcidev.ioctl`).

/// `GPU_ATTACH`: the claim becomes the display's driver.
pub fn attach(claim: *pcidev.Claim, arg: u64) u64 {
    var req: uapi.GpuAttach = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&req), arg) catch return err(.FAULT);
    const g = claim.slot.gpu orelse blk: {
        // A display device whose driver is run by hand: its display is
        // made now, if what the driver says of it can be one.
        if (!uapi.gpuClass(claim.slot.dev.class)) return err(.NODEV);
        if (!uapi.gpuAttachValid(&req)) return err(.INVAL);
        break :blk makeLate(claim.slot) orelse return err(.NODEV);
    };
    if (!uapi.gpuAttachValid(&req)) {
        count(&g.stats.refused);
        return err(.INVAL);
    }
    req.size = 0;
    req.offset = 0;
    g.attach_lock.lock();
    defer g.attach_lock.unlock();
    // Another display than was said before: only one whose driver is
    // run by hand, while DRM's card is not made of it.
    const again = g.has_attach and !uapi.gpuSameDevice(&g.attached, &req);
    if (again and !(g.hand_run and !g.card_made)) {
        count(&g.stats.refused);
        log.warn("a driver said the display is another ({d} outputs, features 0x{x}): refused", .{ req.outputs, req.features });
        return err(.INVAL);
    }
    // The card of a driver run by hand is to take the place of the
    // firmware's: not while a program has that one open (its
    // framebuffers are of that card). The driver the kernel started
    // takes it under them, as Linux's takes `simpledrm`'s.
    const first = g.hand_run and !g.card_made and !g.switch_begun;
    if (first and !drm.beginSwitch()) {
        count(&g.stats.refused);
        log.warn("a driver attached a display while the firmware's card is open: refused", .{});
        return err(.BUSY);
    }
    var attached_ok = false;
    defer if (first and !attached_ok) drm.endSwitch();
    const mem = memfd.createAnonymous(uapi.GPU_SIZE) catch return err(.NOMEM);
    var pages: [SHARED_PAGES]u64 = undefined;
    if (!memfd.makeAll(mem, &pages)) {
        memfd.release(mem);
        return err(.NOMEM);
    }
    var w: iommu.Window = undefined;
    w.init(&claim.domain, WINDOW_BASE, WINDOW_PAGES) catch {
        memfd.release(mem);
        return err(.NOMEM);
    };
    {
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        if (claim.gpu_mem != null or g.claim != null or g.tearing != null) {
            memfd.release(mem);
            w.deinit();
            return err(.BUSY);
        }
        // The pool, at the same bus addresses in every driver's domain.
        iommu.mapPages(&claim.domain, POOL_BASE, &g.pool, false) catch {
            memfd.release(mem);
            w.deinit();
            return err(.NOMEM);
        };
        if (!g.has_attach or again) {
            g.attached = req;
            g.has_attach = true;
        }
        claim.gpu_mem = mem;
        g.shared = pages;
        g.window = w;
        g.window_ok = true;
        g.sq_head = 0;
        g.cq_tail = 0;
        g.generation += 1;
        g.serving = false;
        g.pid = if (thread.current().process) |p| p.pid else 0;
        g.claim = claim;
        g.stats.attaches += 1;
    }
    attached_ok = true;
    if (first) g.switch_begun = true;
    log.info("driver attached: {d} output(s), features 0x{x}, {d} capability set(s)", .{ req.outputs, req.features, req.n_capsets });
    {
        const held = g.work_lock.acquire();
        defer g.work_lock.release(held);
        g.work_attach = true;
        _ = g.work_waiters.wakeAll();
    }
    req.size = uapi.GPU_SIZE;
    req.offset = uapi.GPU_OFFSET;
    uaccess.copyToUser(arg, std.mem.asBytes(&req)) catch return err(.FAULT);
    return 0;
}

/// `GPU_KICK`: every end the driver put in taken in, each tag checked
/// (`EINVAL` if one named no request it has, or its counter cannot be):
/// a waited request's waiter woken, a stream's fence signalled.
pub fn kick(claim: *pcidev.Claim) u64 {
    const g = claim.slot.gpu orelse return err(.NODEV);
    var bad = false;
    var fences: [32]*sync_file.Fence = undefined;
    var n_fences: usize = 0;
    while (true) {
        var more = false;
        {
            const held = claim.slot.lock.acquire();
            defer claim.slot.lock.release(held);
            if (g.claim != claim) return err(.INVAL);
            g.stats.kicks += 1;
            const h = header(g);
            const head = @atomicLoad(u32, &h.cq_head, .acquire);
            var n = uapi.gpuFilled(head, g.cq_tail) orelse none: {
                bad = true;
                break :none 0;
            };
            while (n != 0) : (n -= 1) {
                if (n_fences == fences.len) {
                    more = true;
                    break;
                }
                const word = @atomicLoad(u64, @as(*const u64, @ptrCast(&h.cq[g.cq_tail % uapi.GPU_SLOTS])), .monotonic);
                g.cq_tail +%= 1;
                const tag: u32 = @truncate(word);
                const status: u32 = @truncate(word >> 32);
                const i = g.tags.end(tag) catch {
                    bad = true;
                    continue;
                };
                if (status > uapi.GPU_UNKNOWN) bad = true;
                const value = @atomicLoad(u64, &slotReq(g, i).value, .monotonic);
                if (endLocked(g, i, if (status > uapi.GPU_UNKNOWN) uapi.GPU_REFUSED else status, value)) |f| {
                    fences[n_fences] = f;
                    n_fences += 1;
                }
            }
            @atomicStore(u32, &h.cq_tail, g.cq_tail, .release);
            _ = g.waiters.wakeAll();
        }
        for (fences[0..n_fences]) |f| {
            sync_file.signal(f);
            sync_file.release(f);
        }
        n_fences = 0;
        if (!more) break;
    }
    if (bad) count(&g.stats.bad);
    return if (bad) err(.INVAL) else 0;
}

/// Slot `i`'s request ended with `status`, its slot `ending`: what its
/// kind does. The fence to signal after the lock, if it has one. Under
/// the slot's lock.
fn endLocked(g: *Gpu, i: u16, status: u32, value: u64) ?*sync_file.Fence {
    const r = &g.reqs[i];
    r.status = status;
    r.value = value;
    if (status == uapi.GPU_NO_DEVICE) g.stats.no_device += 1;
    if (r.abandoned) {
        // A stream of a reset context: its pages are the pool's again
        // only now that the device is done with them.
        if (r.kind == .fenced) {
            g.abandoned -= 1;
            g.abandoned_pages -= r.pool_pages;
            freePooled(g, r);
        }
        g.tags.put(i);
        return null;
    }
    switch (r.kind) {
        .waited => {
            r.done = true;
            return null;
        },
        .posted => {
            if (status != uapi.GPU_OK and status != uapi.GPU_NO_DEVICE) g.stats.errors += 1;
            g.tags.put(i);
            return null;
        },
        .fenced => {
            if (status != uapi.GPU_OK and status != uapi.GPU_NO_DEVICE) g.stats.errors += 1;
            freePooled(g, r);
            g.watched -= 1;
            // The host runs a context's streams in order: the next of
            // this one is waited for from now.
            g.answered.answered(r.ctx, clock.nanos());
            const f = r.fence;
            r.fence = null;
            g.tags.put(i);
            return f;
        },
    }
}

fn freePooled(g: *Gpu, r: *Req) void {
    if (r.pooled != 0) _ = g.pool_ids.free(r.pooled, r.pool_pages);
    r.pooled = 0;
}

/// Slot `r` as `gpu_watch` sees it: a stream out and watched (not one of
/// a reset context), or not. Under the slot's lock.
fn watchedStream(r: *const Req) ?gpu_watch.Stream {
    if (r.kind != .fenced or r.abandoned or r.fence == null) return null;
    return .{ .ctx = r.ctx, .sent = r.sent_at };
}

/// `GPU_OUTPUTS`: what the outputs are, given to DRM by the kernel's
/// thread (the driver goes on meanwhile: DRM's lock may be held by a
/// call that waits for it).
pub fn setOutputs(claim: *pcidev.Claim, arg: u64) u64 {
    const g = claim.slot.gpu orelse return err(.NODEV);
    {
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        if (g.claim != claim) return err(.INVAL);
    }
    const o = heap.allocator.create(driver.GpuOutputs) catch return err(.NOMEM);
    defer heap.allocator.destroy(o);
    uaccess.copyFromUser(std.mem.asBytes(o), arg) catch return err(.FAULT);
    if (o.n != g.attached.outputs) return err(.INVAL);
    for (o.outputs[0..o.n]) |*x| if (x.edid_len > x.edid.len) return err(.INVAL);
    const held = g.work_lock.acquire();
    defer g.work_lock.release(held);
    // The last said wins; an announced change stays announced.
    const announce = g.work_outputs and g.outputs.announce != 0;
    @memcpy(std.mem.asBytes(g.outputs), std.mem.asBytes(o));
    if (announce) g.outputs.announce = 1;
    g.work_outputs = true;
    _ = g.work_waiters.wakeAll();
    return 0;
}

/// The claim is let go of (`pcidev.stop`, before its domain is taken
/// down): no driver from here on; its requests end with `GPU_NO_DEVICE`.
pub fn detach(claim: *pcidev.Claim) void {
    const g = claim.slot.gpu orelse return;
    // The fences to signal after the lock (in the display: too many for
    // the stack; the next attach waits for `released`, after this).
    const fences = &g.dead_fences;
    @memset(fences, null);
    {
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        if (g.claim != claim) return;
        g.claim = null;
        g.tearing = claim;
        g.window_ok = false;
        g.serving = false;
        for (0..SLOTS) |k| {
            const i: u16 = @intCast(k);
            switch (g.tags.state[k]) {
                .sent => {
                    _ = g.tags.end(g.tags.tag(i)) catch continue;
                    fences[k] = endLocked(g, i, uapi.GPU_NO_DEVICE, 0);
                },
                .waiting => {
                    if (!g.tags.unqueue(i)) continue;
                    fences[k] = endLocked(g, i, uapi.GPU_NO_DEVICE, 0);
                },
                else => {},
            }
        }
        _ = g.waiters.wakeAll();
    }
    for (fences) |*f| if (f.*) |one| {
        f.* = null;
        sync_file.signal(one);
        sync_file.release(one);
    };
    log.warn("the display's driver ended: its requests ended, the display waits for the next", .{});
    if (g.hand_run) wantRevert(g);
}

/// The kernel's thread told to give DRM the firmware's card again if
/// it can now (`revert`): the driver run by hand is gone, the card's
/// last file closed, or its last resource went. Nothing is waited for.
fn wantRevert(g: *Gpu) void {
    const held = g.work_lock.acquire();
    defer g.work_lock.release(held);
    g.work_revert = true;
    _ = g.work_waiters.wakeAll();
}

/// The claim's domain is taken down (`pcidev.stop`): the device reaches
/// none of the resources' pages any more.
pub fn released(claim: *pcidev.Claim) void {
    const g = claim.slot.gpu orelse return;
    var w: iommu.Window = undefined;
    {
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        if (g.tearing != claim) return;
        g.tearing = null;
        w = g.window;
    }
    w.deinit();
}

// The kernel's thread: DRM made at the first attach, the display made
// again at each other, the outputs given to DRM, mapped blobs unmapped.

fn worker() void {
    const g = while (true) {
        if (@atomicLoad(?*Gpu, &the, .acquire)) |one| break one;
        timer.sleepMs(10);
    };
    while (true) {
        var do_attach = false;
        var do_outputs = false;
        var do_revert = false;
        var unmap: ?*drm.HostMap = null;
        // When to look at the streams again.
        const next = nextWatch(g);
        {
            const held = g.work_lock.acquire();
            defer g.work_lock.release(held);
            while (!g.work_attach and !g.work_outputs and !g.work_revert and g.to_unmap == null and !g.work_watch) {
                if (next == std.math.maxInt(u64)) {
                    // A whole `hangNs` with no stream: until one is sent.
                    g.watch_asleep = true;
                    g.work_waiters.wait(&g.work_lock);
                    g.watch_asleep = false;
                    continue;
                }
                const now = clock.nanos();
                if (now >= next) break;
                _ = g.work_waiters.waitTimeout(&g.work_lock, @max(1, (next - now) / (std.time.ns_per_s / timer.HZ)));
            }
            g.work_watch = false;
            do_attach = g.work_attach;
            g.work_attach = false;
            unmap = g.to_unmap;
            g.to_unmap = null;
            // The outputs once the display is made again.
            do_outputs = g.work_outputs and !do_attach;
            if (do_outputs) g.work_outputs = false;
            do_revert = g.work_revert;
            g.work_revert = false;
        }
        if (do_attach) attached(g);
        if (do_outputs) giveOutputs(g);
        if (do_revert) revert(g);
        if (unmap) |list| unmapDropped(g, list);
        watchStreams(g);
    }
}

/// The kernel's thread told a stream went out with none out before;
/// woken only if it sleeps with no time to look again (`watch_asleep`).
fn wakeWorker(g: *Gpu) void {
    const held = g.work_lock.acquire();
    defer g.work_lock.release(held);
    // Seen at its next look if it is not asleep: no wake-up for a frame.
    g.work_watch = true;
    if (g.watch_asleep) _ = g.work_waiters.wakeAll();
}

/// When to look at the streams again: when a stream out could first be
/// found to hang; with none out, a `hangNs` from now if streams were
/// sent since the last look (they may come again), else never
/// (`maxInt`: until a stream is sent).
fn nextWatch(g: *Gpu) u64 {
    const held = g.slot.lock.acquire();
    defer g.slot.lock.release(held);
    const sent = g.stats.submitted;
    defer g.watch_seen = sent;
    if (g.watched != 0) return gpu_watch.nextCheck(Req, g.reqs, watchedStream, &g.answered, hangNs()) orelse clock.nanos();
    if (sent == g.watch_seen) return std.math.maxInt(u64);
    return clock.nanos() +| hangNs();
}

/// A context whose stream has gone unanswered for `hangNs` is reset
/// (`gpu_watch` says which): its streams given up on, their fences
/// signalled with `ETIME` (Linux's error for the work of a context that
/// hung), the context destroyed on the host, and DRM's calls on it
/// `ECANCELED` from then on (`ctxLost`). Every other context's streams
/// are given their whole time again. The device keeps the streams it was
/// given until it answers them; if it keeps too many, its driver is
/// started again, which resets it whole.
noinline fn watchStreams(g: *Gpu) void {
    var kill: u64 = 0;
    var ctx: u32 = 0;
    var n: usize = 0;
    {
        // Looked at first without the resources' lock, which a call
        // waiting for the driver may hold for seconds.
        const held = g.slot.lock.acquire();
        defer g.slot.lock.release(held);
        if (g.watched == 0) return;
        if (gpu_watch.guilty(Req, g.reqs, watchedStream, &g.answered, clock.nanos(), hangNs()) == null) return;
    }
    {
        g.res_lock.lock();
        defer g.res_lock.unlock();
        const fences = &g.hung_fences;
        {
            const held = g.slot.lock.acquire();
            defer g.slot.lock.release(held);
            if (g.watched == 0) return;
            const now = clock.nanos();
            ctx = gpu_watch.guilty(Req, g.reqs, watchedStream, &g.answered, now, hangNs()) orelse return;
            for (g.reqs) |*r| {
                const s = watchedStream(r) orelse continue;
                if (s.ctx != ctx) continue;
                fences[n] = r.fence;
                n += 1;
                r.fence = null;
                r.abandoned = true;
                g.watched -= 1;
                g.abandoned += 1;
                g.abandoned_pages += r.pool_pages;
            }
            if (g.abandoned > ABANDONED_MAX or g.abandoned_pages > ABANDONED_MAX_PAGES) {
                kill = g.pid;
                g.stats.reset_kills += 1;
            }
            _ = @atomicRmw(u64, &g.stats.resets, .Add, 1, .release);
            // Every other context's streams get their whole time again.
            g.answered.reset = now;
        }
        for (fences[0..n]) |*f| {
            const one = f.* orelse continue;
            f.* = null;
            sync_file.signalError(one, -@as(i32, @backingInt(E.TIME)));
            sync_file.release(one);
        }
        if (std.mem.indexOfScalar(u32, g.contexts.items, ctx)) |at| {
            _ = g.contexts.swapRemove(at);
            g.stats.contexts -= 1;
        }
        // The driver ends what it kept of the context as it destroys it.
        if (kill == 0 and isServing(g)) _ = call(g, .{ .op = uapi.GPU_CTX_DESTROY, .ctx = ctx }, false, &.{});
        if (g.hold_ctx == ctx) g.hold_ctx = 0;
    }
    log.warn("context {d} hung the GPU: reset, {d} stream(s) given up on", .{ ctx, n });
    if (kill != 0) {
        log.warn("the device keeps too many streams of reset contexts: its driver (process {d}) killed", .{kill});
        _ = process.signalPid(kill, 9);
    }
}

/// After an attach: at the first, DRM's device made of the display; at
/// each after it, the display made again as it was (`replay`). Then the
/// other requests are sent.
noinline fn attached(g: *Gpu) void {
    const made_before = made: {
        g.attach_lock.lock();
        defer g.attach_lock.unlock();
        if (g.card_made) break :made true;
        if (g.hand_run and !hasClaim(g)) {
            // Run by hand and gone already: the firmware's card stays.
            if (g.switch_begun) drm.endSwitch();
            g.switch_begun = false;
            g.has_attach = false;
            break :made false;
        }
        // A card that could not be made is tried again at the next attach.
        g.card_made = makeCard(g);
        g.switch_begun = false;
        break :made false;
    };
    if (made_before) replay(g);
    const held = g.slot.lock.acquire();
    defer g.slot.lock.release(held);
    if (g.claim != null) g.serving = true;
    _ = g.waiters.wakeAll();
}

fn hasClaim(g: *Gpu) bool {
    const held = g.slot.lock.acquire();
    defer g.slot.lock.release(held);
    return g.claim != null;
}

/// DRM's card is the firmware's again, if the display's driver is run
/// by hand and gone, and nothing holds the card (`drm.dropVirtioGpu`):
/// the next driver says what the display is anew. While a program holds
/// the card it stays the display's, its calls answered with no device
/// until a driver that says the same display attaches.
noinline fn revert(g: *Gpu) void {
    g.attach_lock.lock();
    defer g.attach_lock.unlock();
    if (!g.hand_run or !g.card_made or hasClaim(g)) return;
    if (!drm.dropVirtioGpu(&ops)) return;
    g.card_made = false;
    g.has_attach = false;
    g.ready.store(false, .release);
    {
        g.res_lock.lock();
        defer g.res_lock.unlock();
        g.scanouts = @splat(.{});
    }
    log.info("the display's driver is gone and nothing holds its card: DRM's card is the firmware's again", .{});
}

/// DRM's device made of the display: the card in `/sys` with the PCI
/// device's numbers, and its 3D side where it has one. Whether it was
/// made. Under `attach_lock`.
noinline fn makeCard(g: *Gpu) bool {
    const d = g.slot.dev;
    const a = g.attached;
    g.has_3d = a.features & uapi.GPU_F_3D != 0;
    g.context_init = a.features & uapi.GPU_F_CONTEXT_INIT != 0;
    g.resource_blob = a.features & uapi.GPU_F_BLOB != 0;
    if (g.resource_blob) findHostVisible(g);
    const ids: kms.PciIds = .{
        .vendor = pci.read16(d, 0x00),
        .device = pci.read16(d, 0x02),
        .revision = pci.read8(d, 0x08),
        .class = @truncate(pci.read32(d, 0x08) >> 8),
        .subsystem_vendor = pci.read16(d, 0x2C),
        .subsystem_device = pci.read16(d, 0x2E),
    };
    drm.useVirtioGpu(&ops, @intCast(a.outputs), d.bus, d.dev, d.func, ids, 0, g.has_3d, !g.hand_run) catch |e| {
        switch (e) {
            error.Busy => log.err("a program opened the firmware's card before the display's was made: tried again at the next attach", .{}),
            error.NoRoom => log.err("no room for the card in /sys: tried again at the next attach", .{}),
        }
        return false;
    };
    if (g.has_3d) {
        drm.useVirgl(&virgl_ops);
        devtmpfs.renderAdded();
    }
    if (g.resource_blob and g.host_visible) log.info("blob resources, host-visible region of {d} MiB", .{g.space.size >> 20});
    return true;
}

/// The device's host-visible region (`VIRTIO_GPU_SHM_ID_HOST_VISIBLE`),
/// where a vendor capability of shared memory (virtio 1.2, 4.1.4.7) says
/// it is: in a BAR, at an offset and of a size of 64 bits each.
fn findHostVisible(g: *Gpu) void {
    const d = g.slot.dev;
    var at: u8 = 0;
    while (pci.findCap(d, 0x09, at)) |c| : (at = c) {
        if (pci.read8(d, c + 3) != cmd.PCI_CAP_SHARED_MEMORY or pci.read8(d, c + 5) != cmd.SHM_ID_HOST_VISIBLE) continue;
        const bar_index = pci.read8(d, c + 4);
        if (bar_index >= 6) return;
        const offset = @as(u64, pci.read32(d, c + 8)) | @as(u64, pci.read32(d, c + 16)) << 32;
        const length = @as(u64, pci.read32(d, c + 12)) | @as(u64, pci.read32(d, c + 20)) << 32;
        const base = pci.bar(d, bar_index);
        if (base == 0 or length < 4096) return log.warn("the host-visible region is not in a BAR the firmware placed", .{});
        g.host_visible_phys = base + offset;
        g.space.size = length & ~@as(u64, 4095);
        g.host_visible = true;
        return;
    }
}

/// The display made again after a driver's attach, before any other
/// request: each 2D resource with its number and its pages, then each
/// output's scanout and its picture. What the host's renderer had is
/// lost: its contexts are forgotten (DRM's calls on them are `ECANCELED`).
noinline fn replay(g: *Gpu) void {
    g.res_lock.lock();
    defer g.res_lock.unlock();
    const gen = generationNow(g);
    g.contexts.clearRetainingCapacity();
    g.stats.contexts = 0;
    g.hold_ctx = 0;
    var made: u64 = 0;
    for (g.resources.items) |*r| {
        if (r.kind != .two_d) continue;
        r.generation = 0;
        if (!mapResource(g, r)) continue;
        const o = call(g, .{ .op = uapi.GPU_CREATE_2D, .resource = r.id, .w = r.width, .h = r.height, .iova = r.at, .bytes = r.pages.len * 4096 }, true, &.{});
        if (!ok(o)) continue;
        r.generation = gen;
        made += 1;
    }
    for (&g.scanouts, 0..) |s, h| {
        if (s.id == 0) continue;
        const r = findLive(g, s.id) orelse continue;
        const stride = r.width * 4;
        _ = call(g, .{ .op = uapi.GPU_SCANOUT, .head = @intCast(h), .resource = s.id, .x = s.r.x, .y = s.r.y, .w = s.r.width, .h = s.r.height }, true, &.{});
        _ = call(g, .{ .op = uapi.GPU_TRANSFER_2D, .resource = s.id, .x = s.r.x, .y = s.r.y, .w = s.r.width, .h = s.r.height, .offset = @as(u64, s.r.y) * stride + @as(u64, s.r.x) * 4 }, true, &.{});
        _ = call(g, .{ .op = uapi.GPU_FLUSH, .resource = s.id, .x = s.r.x, .y = s.r.y, .w = s.r.width, .h = s.r.height }, true, &.{});
    }
    g.stats.remade += made;
    log.info("the display made again: {d} resource(s), the outputs' scanouts set", .{made});
}

fn generationNow(g: *Gpu) u32 {
    const held = g.slot.lock.acquire();
    defer g.slot.lock.release(held);
    return g.generation;
}

/// What the driver said the outputs are, made DRM's: each enabled one
/// connected, its modes its EDID's (or, with none, those of any size up
/// to the most, the host's size preferred), as Linux's virtio-gpu lists
/// them. Once DRM has them, the boot may go on (`isReady`).
noinline fn giveOutputs(g: *Gpu) void {
    // Only to a card that is the display's: the firmware's has its own.
    g.attach_lock.lock();
    defer g.attach_lock.unlock();
    if (!g.card_made) return;
    const o = heap.allocator.create(driver.GpuOutputs) catch return;
    defer heap.allocator.destroy(o);
    {
        const held = g.work_lock.acquire();
        defer g.work_lock.release(held);
        @memcpy(std.mem.asBytes(o), std.mem.asBytes(g.outputs));
        g.outputs.announce = 0;
    }
    const n: usize = @min(o.n, kms.MAX_HEADS);
    var list: [kms.MAX_HEADS]drm.Output = @splat(.{});
    for (list[0..n], o.outputs[0..n]) |*out, *in| {
        out.connected = in.enabled != 0;
        out.width = in.width;
        out.height = in.height;
        const bytes = in.edid[0..@min(in.edid_len, in.edid.len)];
        if (bytes.len != 0 and edid.valid(bytes)) out.edid = heap.allocator.dupe(u8, edid.trimmed(bytes)) catch &.{};
        out.modes = modesOf(out);
    }
    drm.outputsChanged(list[0..n], o.announce != 0);
    g.ready.store(true, .release);
}

/// The most modes a connector lists here.
const MAX_MODES = 64;

/// The modes of output `o` (the kernel's memory). Made in the heap's
/// memory, not on the stack: they are over 4 KiB.
noinline fn modesOf(o: *drm.Output) []kms.uapi.ModeInfo {
    const buf = heap.allocator.alloc(kms.uapi.ModeInfo, MAX_MODES) catch return &.{};
    defer heap.allocator.free(buf);
    var n: usize = 0;
    if (o.edid.len != 0) {
        n = edid.modes(o.edid, buf);
        const i = edid.info(o.edid);
        o.mm_width = i.mm_width;
        o.mm_height = i.mm_height;
    }
    if (n == 0) n = edid.modesWithout(kms.ANY_MAX, kms.ANY_MAX, o.width, o.height, buf);
    return heap.allocator.dupe(kms.uapi.ModeInfo, buf[0..n]) catch &.{};
}

/// Whether DRM's device is made and has its outputs (the boot waits for
/// this, `driver_programs.waitDisplay`).
pub fn isReady(g: *Gpu) bool {
    return g.ready.load(.acquire);
}

/// Whether a driver is attached and serves requests now.
pub fn isServing(g: *Gpu) bool {
    const held = g.slot.lock.acquire();
    defer g.slot.lock.release(held);
    return g.claim != null and g.serving;
}

/// The process of the display's driver now (0: none).
pub fn driverPid(g: *Gpu) u64 {
    const held = g.slot.lock.acquire();
    defer g.slot.lock.release(held);
    return if (g.claim != null) g.pid else 0;
}

/// The attaches so far.
pub fn attaches(g: *Gpu) u64 {
    return @atomicLoad(u64, &g.stats.attaches, .acquire);
}

/// The counters the display's driver keeps (`driver.GpuCounters`), as
/// they are now; null while no driver is attached.
pub fn driverCounters(g: *Gpu) ?driver.GpuCounters {
    const held = g.slot.lock.acquire();
    defer g.slot.lock.release(held);
    if (g.claim == null) return null;
    var out: driver.GpuCounters = undefined;
    const from: *const [@sizeOf(driver.GpuCounters)]u8 = @ptrCast(&header(g).counters);
    @memcpy(std.mem.asBytes(&out), from);
    return out;
}

// Resources.

fn findLive(g: *Gpu, id: u32) ?*Resource {
    for (g.resources.items) |*r| {
        if (r.id == id) return if (r.generation == g.generation) r else null;
    }
    return null;
}

fn findAny(g: *Gpu, id: u32) ?usize {
    for (g.resources.items, 0..) |r, i| {
        if (r.id == id) return i;
    }
    return null;
}

/// Resource `r`'s pages mapped in the domain of the driver attached now
/// (not again if they are). Whether they are. Under `res_lock`.
fn mapResource(g: *Gpu, r: *Resource) bool {
    if (r.pages.len == 0) return true;
    const held = g.slot.lock.acquire();
    defer g.slot.lock.release(held);
    if (!g.window_ok) return false;
    if (r.mapped_in == g.generation and r.at != 0) return true;
    r.at = g.window.map(r.pages, true) catch return false;
    r.mapped_in = g.generation;
    return true;
}

/// Resource `r`'s pages unmapped, if they are mapped in the domain of the
/// driver attached now (one that ended took its mappings with it). Under
/// `res_lock`.
fn unmapResource(g: *Gpu, r: *Resource) void {
    if (r.at == 0) return;
    const held = g.slot.lock.acquire();
    defer g.slot.lock.release(held);
    if (g.window_ok and r.mapped_in == g.generation) {
        g.window.unmap(&.{.{ .iova = r.at, .pages = r.pages.len }});
    }
    r.at = 0;
}

/// A new resource of `kind` noted, its pages mapped: its number, or 0.
/// Under `res_lock`.
fn newResource(g: *Gpu, r: Resource) ?*Resource {
    g.resources.append(heap.allocator, r) catch return null;
    const one = &g.resources.items[g.resources.items.len - 1];
    one.id = g.next_id;
    one.generation = generationNow(g);
    if (!mapResource(g, one)) {
        _ = g.resources.pop();
        return null;
    }
    g.next_id +%= 1;
    if (g.next_id == 0) g.next_id = 1;
    return one;
}

/// Resource at `index` forgotten, its pages unmapped. Under `res_lock`.
fn dropAt(g: *Gpu, index: usize) void {
    unmapResource(g, &g.resources.items[index]);
    _ = g.resources.swapRemove(index);
    _ = @atomicRmw(u64, &g.stats.resources, .Sub, 1, .monotonic);
}

/// A resource the device was asked to make and did not: forgotten.
fn failedNew(g: *Gpu, id: u32) void {
    if (findAny(g, id)) |i| {
        unmapResource(g, &g.resources.items[i]);
        _ = g.resources.swapRemove(i);
    }
}

fn countMade(g: *Gpu) void {
    _ = @atomicRmw(u64, &g.stats.resources, .Add, 1, .monotonic);
    count(&g.stats.resources_made);
}

// DRM's calls (`drm.VirtioOps`, `drm.Virgl`), under DRM's lock.

const ops: drm.VirtioOps = .{
    .create = create,
    .destroy = destroy,
    .scanout = setScanout,
    .transfer = transfer,
    .flush = flush,
    .unheld = unheld,
};

/// DRM's `unheld`: the card's last file is closed.
fn unheld() void {
    const g = the orelse return;
    if (g.hand_run) wantRevert(g);
}

const virgl_ops: drm.Virgl = .{
    .context_init = &gpu_store.context_init,
    .capsets = capsetList,
    .getCapset = getCapset,
    .ctxCreate = ctxCreate,
    .ctxDestroy = ctxDestroy,
    .ctxLost = ctxLost,
    .resets = resetsNow,
    .ctxAttach = ctxAttach,
    .create3d = create3d,
    .transfer3d = transfer3d,
    .submit = submit,
    .maxSubmitPages = maxSubmitPages,
    .resource_blob = &gpu_store.resource_blob,
    .host_visible = &gpu_store.host_visible,
    .host_visible_size = &gpu_store.space.size,
    .createBlob = createBlob,
    .mapBlob = mapBlob,
    .destroyBlob = destroyBlob,
    .dropMapped = dropMapped,
    .generation = generationOf,
};

fn create(width: u32, height: u32, pages: []const u64) u32 {
    const g = the.?;
    if (!waitServing(g)) return 0;
    g.res_lock.lock();
    defer g.res_lock.unlock();
    const r = newResource(g, .{ .id = 0, .kind = .two_d, .generation = 0, .width = width, .height = height, .pages = pages }) orelse return 0;
    const id = r.id;
    const o = call(g, .{ .op = uapi.GPU_CREATE_2D, .resource = id, .w = width, .h = height, .iova = r.at, .bytes = pages.len * 4096 }, false, &.{});
    if (!ok(o)) {
        failedNew(g, id);
        return 0;
    }
    countMade(g);
    return id;
}

fn destroy(id: u32) void {
    const g = the.?;
    g.res_lock.lock();
    defer g.res_lock.unlock();
    const i = findAny(g, id) orelse return;
    const r = g.resources.items[i];
    if (r.generation == generationNow(g) and isServing(g)) {
        _ = call(g, .{ .op = uapi.GPU_DESTROY, .resource = id, .flags = if (r.pages.len != 0) uapi.GPU_FLAG_DETACH else 0 }, false, &.{});
    }
    for (&g.scanouts) |*s| {
        if (s.id == id) s.* = .{};
    }
    dropAt(g, i);
    if (g.hand_run and g.resources.items.len == 0) wantRevert(g);
}

fn setScanout(head: u8, id: u32, r: drm.Rect) void {
    const g = the.?;
    if (!waitServing(g)) return;
    g.res_lock.lock();
    defer g.res_lock.unlock();
    g.scanouts[head] = .{ .id = id, .r = r };
    if (id != 0 and findLive(g, id) == null) return;
    _ = post(g, .{ .op = uapi.GPU_SCANOUT, .head = head, .resource = id, .x = r.x, .y = r.y, .w = r.width, .h = r.height });
}

fn transfer(id: u32, r: drm.Rect, stride: u32) void {
    const g = the.?;
    if (!waitServing(g)) return;
    g.res_lock.lock();
    defer g.res_lock.unlock();
    if (findLive(g, id) == null) return;
    _ = post(g, .{ .op = uapi.GPU_TRANSFER_2D, .resource = id, .x = r.x, .y = r.y, .w = r.width, .h = r.height, .offset = @as(u64, r.y) * stride + @as(u64, r.x) * 4 });
}

/// The last of a commit's commands: waited for, and the ones before it
/// with it (the driver ends them in order).
fn flush(id: u32, r: drm.Rect) void {
    const g = the.?;
    if (!waitServing(g)) return;
    g.res_lock.lock();
    defer g.res_lock.unlock();
    if (findLive(g, id) == null) return;
    _ = call(g, .{ .op = uapi.GPU_FLUSH, .resource = id, .x = r.x, .y = r.y, .w = r.width, .h = r.height }, false, &.{});
}

var capset_list: [uapi.GPU_MAX_CAPSETS]drm.Capset = undefined;

fn capsetList() []const drm.Capset {
    const g = the.?;
    const a = &g.attached;
    for (capset_list[0..a.n_capsets], a.capsets[0..a.n_capsets]) |*o, c| o.* = .{ .id = c.id, .max_version = c.max_version, .max_size = c.max_size };
    return capset_list[0..a.n_capsets];
}

fn getCapset(id: u32, version: u32, out: []u8) bool {
    const g = the.?;
    if (!waitServing(g)) return false;
    const size = for (capsetList()) |c| {
        if (c.id == id) break c.max_size;
    } else return false;
    const n = @min(out.len, size, uapi.GPU_MAX_CAPSET_SIZE);
    return ok(call(g, .{ .op = uapi.GPU_GET_CAPSET, .capset = id, .version = version, .size = size }, false, out[0..n]));
}

fn hasContext(g: *Gpu, ctx: u32) bool {
    return std.mem.indexOfScalar(u32, g.contexts.items, ctx) != null;
}

/// DRM's `ctxLost`: context `ctx`, made and not destroyed by DRM, is
/// no longer the device's: reset for hanging it, or lost with a driver
/// that ended.
fn resetsNow() u64 {
    return @atomicLoad(u64, &the.?.stats.resets, .acquire);
}

fn ctxLost(ctx: u32) bool {
    const g = the.?;
    g.res_lock.lock();
    defer g.res_lock.unlock();
    return !hasContext(g, ctx);
}

fn ctxCreate(ctx: u32, capset: u32, name: []const u8) bool {
    const g = the.?;
    if (!waitServing(g)) return false;
    g.res_lock.lock();
    defer g.res_lock.unlock();
    g.contexts.ensureUnusedCapacity(heap.allocator, 1) catch return false;
    var r: driver.GpuRequest = .{ .op = uapi.GPU_CTX_CREATE, .ctx = ctx, .capset = capset };
    const n = @min(name.len, r.name.len);
    @memcpy(r.name[0..n], name[0..n]);
    r.name_len = @intCast(n);
    if (!ok(call(g, r, false, &.{}))) return false;
    g.contexts.appendAssumeCapacity(ctx);
    g.stats.contexts += 1;
    if (comptime build_options.is_test) {
        if (hang_test.on and std.mem.eql(u8, name, hang_test.name)) g.hold_ctx = ctx;
    }
    return true;
}

fn ctxDestroy(ctx: u32) void {
    const g = the.?;
    g.res_lock.lock();
    defer g.res_lock.unlock();
    const at = std.mem.indexOfScalar(u32, g.contexts.items, ctx) orelse return;
    _ = g.contexts.swapRemove(at);
    g.stats.contexts -= 1;
    if (g.hold_ctx == ctx) g.hold_ctx = 0;
    if (isServing(g)) _ = call(g, .{ .op = uapi.GPU_CTX_DESTROY, .ctx = ctx }, false, &.{});
}

fn ctxAttach(ctx: u32, id: u32, on: bool) void {
    const g = the.?;
    if (!waitServing(g)) return;
    g.res_lock.lock();
    defer g.res_lock.unlock();
    if (!hasContext(g, ctx) or findLive(g, id) == null) return;
    _ = post(g, .{ .op = if (on) uapi.GPU_CTX_ATTACH else uapi.GPU_CTX_DETACH, .ctx = ctx, .resource = id });
}

fn create3d(p: drm.Resource3d, pages: []const u64) u32 {
    const g = the.?;
    if (!waitServing(g)) return 0;
    g.res_lock.lock();
    defer g.res_lock.unlock();
    const r = newResource(g, .{ .id = 0, .kind = .three_d, .generation = 0, .width = p.width, .height = p.height, .pages = pages }) orelse return 0;
    const id = r.id;
    const o = call(g, .{
        .op = uapi.GPU_CREATE_3D,
        .resource = id,
        .target = p.target,
        .format = p.format,
        .bind = p.bind,
        .w = p.width,
        .h = p.height,
        .depth = p.depth,
        .array_size = p.array_size,
        .last_level = p.last_level,
        .nr_samples = p.nr_samples,
        .res_flags = p.flags,
        .iova = r.at,
        .bytes = pages.len * 4096,
    }, false, &.{});
    if (!ok(o)) {
        failedNew(g, id);
        return 0;
    }
    countMade(g);
    return id;
}

fn transfer3d(ctx: u32, to_host: bool, id: u32, t: drm.Transfer3d) bool {
    const g = the.?;
    if (!waitServing(g)) return false;
    g.res_lock.lock();
    defer g.res_lock.unlock();
    if (!hasContext(g, ctx) or findLive(g, id) == null) return false;
    return ok(call(g, .{
        .op = uapi.GPU_TRANSFER_3D,
        .flags = if (to_host) uapi.GPU_FLAG_TO_HOST else 0,
        .ctx = ctx,
        .resource = id,
        .x = t.x,
        .y = t.y,
        .z = t.z,
        .w = t.w,
        .h = t.h,
        .d = t.d,
        .level = t.level,
        .offset = t.offset,
        .stride = t.stride,
        .layer_stride = t.layer_stride,
    }, false, &.{}));
}

/// DRM's `submit`: the stream in `pages` copied into a block of the pool
/// (waited for while the pool is full) and sent with its fence, which
/// is numbered as it is put in the queue (`drm.nextFenceSeqno`); the
/// pages are freed here. False, the pages still the caller's, if it
/// could not be sent.
fn submit(ctx: u32, ring: ?u8, pages: []const u64, size: u32, fence: *sync_file.Fence) bool {
    const g = the.?;
    if (pages.len == 0 or pages.len > MAX_STREAM_PAGES) return false;
    g.res_lock.lock();
    defer g.res_lock.unlock();
    if (!hasContext(g, ctx)) return false;
    const first_out = submitLocked(g, ctx, ring, pages, size, fence) orelse return false;
    for (pages) |p| pmm.free(p);
    // The kernel's thread watches the streams while there are some.
    if (first_out) wakeWorker(g);
    return true;
}

/// `submit` under the slot's lock: whether the stream is the only one
/// out now, null if it could not be sent.
fn submitLocked(g: *Gpu, ctx: u32, ring: ?u8, pages: []const u64, size: u32, fence: *sync_file.Fence) ?bool {
    const held = g.slot.lock.acquire();
    defer g.slot.lock.release(held);
    const until = clock.nanos() + WAIT_NS;
    const block, const i = while (true) {
        if (canSend(g, false)) {
            if (g.pool_ids.alloc(pages.len)) |b| {
                if (g.tags.take()) |i| break .{ b, i };
                _ = g.pool_ids.free(b, pages.len);
            }
        }
        const now = clock.nanos();
        if (now >= until) return null;
        _ = g.waiters.waitTimeout(&g.slot.lock, @max(1, (until - now) * timer.HZ / std.time.ns_per_s));
    };
    const first: usize = @intCast((block - POOL_BASE) / 4096);
    for (pages, 0..) |p, k| {
        const len = @min(4096, size - k * 4096);
        @memcpy(pmm.physToVirt(g.pool[first + k])[0..len], pmm.physToVirt(p)[0..len]);
    }
    var r: driver.GpuRequest = .{ .op = uapi.GPU_SUBMIT, .ctx = ctx, .iova = block, .bytes = size, .size = size };
    if (ring) |x| {
        r.flags = uapi.GPU_FLAG_RING;
        r.ring = x;
    }
    if (comptime build_options.is_test) {
        if (ctx == g.hold_ctx) r.flags |= uapi.GPU_FLAG_HOLD;
    }
    sync_file.retain(fence);
    // Numbered under the lock it is queued with: the numbers of a
    // timeline in the order the device takes its streams.
    fence.seqno = drm.nextFenceSeqno();
    sendLocked(g, i, &r, .fenced);
    const q = &g.reqs[i];
    q.fence = fence;
    q.pooled = block;
    q.pool_pages = @intCast(pages.len);
    q.ctx = ctx;
    g.watched += 1;
    g.stats.submitted += 1;
    return g.watched == 1;
}

fn maxSubmitPages() usize {
    return MAX_STREAM_PAGES;
}

fn createBlob(ctx: u32, b: drm.BlobParams, pages: []const u64) u32 {
    const g = the.?;
    if (!waitServing(g)) return 0;
    g.res_lock.lock();
    defer g.res_lock.unlock();
    if (ctx != 0 and !hasContext(g, ctx)) return 0;
    const r = newResource(g, .{ .id = 0, .kind = .blob, .generation = 0, .pages = pages }) orelse return 0;
    const id = r.id;
    const o = call(g, .{
        .op = uapi.GPU_CREATE_BLOB,
        .ctx = ctx,
        .resource = id,
        .blob_mem = b.mem,
        .blob_flags = b.flags,
        .blob_id = b.id,
        .size = b.size,
        .iova = r.at,
        .bytes = pages.len * 4096,
    }, false, &.{});
    if (!ok(o)) {
        failedNew(g, id);
        return 0;
    }
    countMade(g);
    return id;
}

fn mapBlob(id: u32, size: u64) ?*drm.HostMap {
    const g = the.?;
    if (!waitServing(g)) return null;
    g.res_lock.lock();
    defer g.res_lock.unlock();
    if (findLive(g, id) == null) return null;
    const m = heap.allocator.create(drm.HostMap) catch return null;
    const offset = blk: {
        const held = g.space_lock.acquire();
        defer g.space_lock.release(held);
        break :blk g.space.take(heap.allocator, size);
    } orelse {
        heap.allocator.destroy(m);
        return null;
    };
    const o = call(g, .{ .op = uapi.GPU_MAP_BLOB, .resource = id, .offset = offset }, false, &.{});
    if (!ok(o)) {
        giveBack(g, offset);
        heap.allocator.destroy(m);
        return null;
    }
    const cache: u64 = switch (o.value & cmd.MAP_CACHE.MASK) {
        cmd.MAP_CACHE.CACHED => 0,
        cmd.MAP_CACHE.WC => pat.writeCombining(false),
        else => vmm.PCD | vmm.PWT,
    };
    m.* = .{ .resource = id, .offset = offset, .phys = g.host_visible_phys + offset, .size = size, .cache = cache };
    count(&g.stats.mapped);
    return m;
}

fn giveBack(g: *Gpu, offset: u64) void {
    const held = g.space_lock.acquire();
    defer g.space_lock.release(held);
    _ = g.space.give(offset);
}

fn destroyBlob(id: u32) void {
    const g = the.?;
    g.res_lock.lock();
    defer g.res_lock.unlock();
    const i = findAny(g, id) orelse return;
    if (g.resources.items[i].generation == generationNow(g) and isServing(g)) _ = call(g, .{ .op = uapi.GPU_DESTROY, .resource = id }, false, &.{});
    dropAt(g, i);
}

/// DRM's `dropMapped`: nothing holds `m` any more. Put on the list the
/// kernel's thread unmaps from (`unmapDropped`): this may be called with
/// a process's address-space lock held, where nothing can be waited for.
fn dropMapped(m: *drm.HostMap) void {
    const g = the.?;
    const held = g.work_lock.acquire();
    defer g.work_lock.release(held);
    m.next = g.to_unmap;
    g.to_unmap = m;
    _ = g.work_waiters.wakeAll();
}

/// The mapped blobs nothing holds: each one's place unmapped, its
/// resource let go of, and only then its place given back, so that no
/// place is given to a second blob while the first's memory is still
/// shown there. A blob the device lost needs neither.
noinline fn unmapDropped(g: *Gpu, list: *drm.HostMap) void {
    var next: ?*drm.HostMap = list;
    while (next) |m| {
        next = m.next;
        {
            g.res_lock.lock();
            defer g.res_lock.unlock();
            if (findLive(g, m.resource) != null and isServing(g)) _ = call(g, .{ .op = uapi.GPU_UNMAP_BLOB, .resource = m.resource }, false, &.{});
            if (findAny(g, m.resource)) |i| dropAt(g, i);
        }
        giveBack(g, m.offset);
        heap.allocator.destroy(m);
        count(&g.stats.unmapped);
        _ = @atomicRmw(u64, &g.stats.mapped, .Sub, 1, .monotonic);
    }
}

/// DRM's `generation`: the device's, which a context made before it is
/// lost in.
fn generationOf() u32 {
    return generationNow(the.?);
}
