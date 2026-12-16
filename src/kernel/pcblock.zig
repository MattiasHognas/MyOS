//! A disk whose driver is a process: the kernel's block device, and its
//! side of the rings the two share (what is in them, and the calls, are
//! `drivers/pcidev_uapi.zig`, "A disk whose driver is the process").
//!
//! The disk is the kernel's for as long as the kernel runs: made for the
//! device's slot by whoever starts its driver, registered as a block
//! device at the driver's first attach (`BLOCK_ATTACH`, which says its
//! block size and count, its largest transfer and its model; its
//! partition table read by a thread of its own then, through the
//! driver), and found the same by every driver after it: an attach that
//! says another disk is refused.
//!
//! **Requests.** Each is one of the kernel's `SLOTS` slots
//! (`pcblock_core.zig`), with its pages: the page cache's own (a run of
//! pages, `read_pages`, `write_pages`, `start_pages`), a caller's buffer
//! when it is whole pages, or pages of the disk's own that the data is
//! copied through when it is not (a buffer that shares its pages with
//! other data, which the device must not reach). Requests are queued in
//! order and put in the submission ring while a driver is attached, as
//! many at a time as there are; the pages of each one too large for
//! the pool (below) mapped in the device's domain then (`iommu.Window`),
//! at bus addresses of its own, writable by the device only for a read,
//! and the batch told to an IOMMU that may hold entries that were not
//! present with one invalidation before the driver can see it. The driver is told only when the ring was
//! empty as far as it had taken it (its `read` ends). Its `BLOCK_KICK`
//! takes in every end it put in: each tag checked (a request it has,
//! not one ended already). Then the pages of all of them are unmapped
//! with one waited invalidation, and only then is any request ended, so
//! a page the device can still reach is never given back to its owner
//! (`finish`): on the driver's thread when it has no other request, else
//! on the kernel's (`ender`), so that the driver goes on meanwhile, and
//! the ends that come during an invalidation share the next.
//!
//! **The pool.** A request small enough (as many pages as are copied in
//! the time an IOMMU invalidation takes, timed at each attach) has its
//! data copied through pages of the disk's own, mapped once in each
//! driver's domain, instead of its own pages mapped: in as it is made,
//! out as it ends. The IOMMU is not told of it at all; the device never
//! reaches the page cache's pages; a write's data is fixed when it is
//! queued. Larger requests have their pages mapped (Linux's copybreak:
//! copy what is cheaper to copy than to map).
//!
//! **A driver that ends.** Its claim is let go of (`detach`, before the
//! device's domain is taken down): the requests it had and did not end
//! go back to the head of the queue in the order they came, and its next
//! run gets them again with the same tags. A read or a write sent again
//! does what it did; the page cache never has two writes of the same
//! blocks at once, so none is reordered. Their pages stay held by the
//! domain until it is taken down, and are not reached by the next driver
//! before they are mapped again in its own. While no driver is attached
//! a request waits up to `wait_ns` (30 s, Linux's I/O timeout) and then
//! ends with `NoDevice`. A request the driver has had longer than
//! `hold_ns` (30 s) gets it killed (`SIGKILL`), and so started again:
//! its recovery is its own, and this is what stops a driver that is
//! stuck. A thread of the kernel's looks every 100 ms.

const std = @import("std");

const abi = @import("abi");
const E = abi.E;
const uapi = @import("../drivers/pcidev_uapi.zig");
const driver = @import("../drivers/driver.zig");
const build_options = @import("build_options");
const iommu = @import("../drivers/iommu.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const blk = @import("block/device.zig");
const disks = @import("block/disks.zig");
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
const WaitQueue = @import("sync/wait_queue.zig").WaitQueue;
const Mutex = @import("sync/mutex.zig").Mutex;
const SpinLock = @import("sync/spinlock.zig").SpinLock;

const log = std.log.scoped(.pcblock);

fn err(e: E) u64 {
    return abi.err(e);
}

/// The most disks whose drivers are processes: a machine's few.
pub const MAX_DISKS = 4;
/// The most pages of one request: 512 KiB, the largest transfer of the
/// page cache's write-back (`pagecache_core.MAX_RUN`).
pub const MAX_PAGES = 128;
/// The bus addresses of the requests' pages: a block for each slot,
/// above the memory a claim's process is given (`uapi.DMA_BASE`, 8 MiB
/// at most) and below 256 MiB (what a device with a 28-bit DMA mask,
/// QEMU's `edu`, reaches).
pub const WINDOW_BASE: u64 = 0x0800_0000;
const WINDOW_PAGES: u64 = core.SLOTS * MAX_PAGES;
/// The disk's own pages that small requests' data is copied through
/// (`Disk.pool`): 2 MiB, mapped once at each attach at this bus address,
/// below the window and above the claim's own memory.
pub const POOL_BASE: u64 = 0x0600_0000;
pub const POOL_PAGES = 512;
/// The largest request copied through the pool, in pages: a readahead's
/// most (`pagecache_core.MAX_READ_RUN`).
pub const POOL_MOST = 32;
/// How long a request waits for a driver, and how long a driver may have
/// one, by default: Linux's I/O timeout.
pub const WAIT_NS: u64 = 30 * std.time.ns_per_s;
pub const HOLD_NS: u64 = 30 * std.time.ns_per_s;
/// Pieces of one waited request in flight at once.
const GROUP = 8;
/// The most pages a buffer that is not whole pages is copied through at
/// once.
const BOUNCE_PAGES = 16;

const SHARED_PAGES: usize = @intCast(uapi.BLOCK_SIZE / 4096);

/// A request in its slot.
const Req = struct {
    op: u8 = 0,
    count: u32 = 0,
    bytes: u32 = 0,
    lba: u64 = 0,
    ending: *blk.Ending = undefined,
    /// Its pages, physical; `iova` their bus address while mapped (0: not).
    n_pages: u32 = 0,
    pages: [MAX_PAGES]u64 = undefined,
    iova: u64 = 0,
    /// Its block of the pool's bus addresses when its data is copied
    /// through the pool (0: its own pages are mapped instead).
    pooled: u64 = 0,
    /// When it was queued and last sent (`clock.nanos`), and how often sent.
    queued_at: u64 = 0,
    first_sent_at: u64 = 0,
    sent_at: u64 = 0,
    sends: u32 = 0,
};

/// An end `kick` took in: the request's slot, and how it ended.
const Pend = struct { slot: u16, code: u16 };

/// A request ended, to be told to its owner once no lock is held.
const Done = struct { ending: *blk.Ending, code: u16 };

/// What a disk did, counted from boot.
pub const Stats = struct {
    /// Requests made, put in the ring (and of those, again after a driver
    /// ended), ended by the driver; requests a driver had when it ended.
    submitted: u64 = 0,
    sent: u64 = 0,
    resent: u64 = 0,
    ended: u64 = 0,
    requeued: u64 = 0,
    /// Times the driver was told of requests, and `BLOCK_KICK`s.
    told: u64 = 0,
    kicks: u64 = 0,
    /// Ends whose tag named no request the driver had, statuses that
    /// cannot be, completion counters that cannot be.
    bad_tags: u64 = 0,
    bad_status: u64 = 0,
    bad_counters: u64 = 0,
    /// Attaches taken, and refused for another geometry.
    attaches: u64 = 0,
    refused: u64 = 0,
    /// Requests ended with `NoDevice` for want of a driver; drivers
    /// killed for holding a request too long; pages not mapped.
    no_device: u64 = 0,
    watchdog_kills: u64 = 0,
    map_failed: u64 = 0,
    /// The longest hold of the slot's lock that sent requests to the
    /// driver (`pumpLocked`), in nanoseconds.
    pump_max_ns: u64 = 0,
    /// The most requests the driver had at once (the tests set it back).
    peak_sent: u64 = 0,
    /// Where a request's time goes (`clock.nanos`, from the TSC), summed
    /// over the requests ended: from made to first in the ring
    /// (`queue_ns`), from last put in the ring to its end taken in by a
    /// `BLOCK_KICK` (`driver_ns`: the driver woken, its doorbell, the
    /// device, its interrupt, the kick), and the unmappings of the ends'
    /// pages (`unmaps`), each a waited IOMMU invalidation (`unmap_ns`).
    timed: u64 = 0,
    queue_ns: u64 = 0,
    driver_ns: u64 = 0,
    unmap_ns: u64 = 0,
    unmaps: u64 = 0,
    /// `BLOCK_KICK`s whose ends were left to the kernel's thread (`ender`).
    deferred: u64 = 0,
    /// The kicks that came after a read of the driver's interrupts, and
    /// the time from that read to them (the driver taking its device's
    /// completions in; `pcidev.Claim.wake_ns` has the time before).
    read_kicks: u64 = 0,
    read_kick_ns: u64 = 0,
    /// Batches told to an IOMMU that may hold entries that were not
    /// present, and their time (`tell_ns`); requests copied through the
    /// pool, and the time of the copies out of it (`copy_ns`).
    tells: u64 = 0,
    tell_ns: u64 = 0,
    pooled: u64 = 0,
    copy_ns: u64 = 0,
};

pub const Disk = struct {
    slot: *pcidev.Slot,
    name: [16]u8 = undefined,
    name_len: usize = 0,
    /// What the first attach said the disk is (set once, then only read).
    geometry: uapi.BlockAttach = undefined,
    has_geometry: bool = false,
    model: [40]u8 = undefined,
    model_len: usize = 0,
    /// Blocks of one request.
    piece: u32 = 0,
    /// The block device, once registered.
    device: std.atomic.Value(?*const blk.Device) = .init(null),
    /// Under the slot's lock: the claim attached, its process, the
    /// shared memory's pages, the bus addresses of its domain.
    claim: ?*pcidev.Claim = null,
    pid: u64 = 0,
    shared: [SHARED_PAGES]u64 = undefined,
    window: iommu.Window = undefined,
    /// From a driver's end until its domain is gone (`detach` to
    /// `released`): its requests may still be reached by its device.
    tearing: ?*pcidev.Claim = null,
    /// The claim whose driver said it serves requests (0: none).
    ready: std.atomic.Value(usize) = .init(0),
    /// Under the slot's lock: the slots, the requests, the kernel's own
    /// counters of the two rings, when the last driver ended, and the
    /// driver killed last for a request it held.
    tags: core.Tags = .{},
    reqs: []Req = &.{},
    sq_head: u32 = 0,
    cq_tail: u32 = 0,
    detached_at: u64 = 0,
    killed: u64 = 0,
    /// Threads waiting for a free slot.
    slot_waiters: WaitQueue = .{},
    /// For the tests: how long a request waits for a driver, and how long
    /// a driver may hold one.
    wait_ns: u64 = WAIT_NS,
    hold_ns: u64 = HOLD_NS,
    /// Ends a `BLOCK_KICK` took in, to be ended (`finish`), under the
    /// slot's lock: each request `ending`.
    pend: []Pend = &.{},
    n_pend: usize = 0,
    /// One `finish` at a time; its lists.
    kick_lock: Mutex = .{},
    done: []Done = &.{},
    ranges: []iommu.Range = &.{},
    order: []u16 = &.{},
    /// Requests whose pages could not be mapped, to be ended (`Io`).
    failed: []u16 = &.{},
    n_failed: usize = 0,
    /// A partition-table read to be made by a thread of its own.
    to_register: std.atomic.Value(bool) = .init(false),
    /// The pool: pages of the disk's own for its life (physical, one 2
    /// MiB run where there was one), mapped in each driver's domain at
    /// `POOL_BASE`; its blocks given out under the slot's lock. A request
    /// of at most `pool_max` pages has its data copied through a block of
    /// it (in when it is made, out when it ends) instead of its own pages
    /// mapped: the device never reaches the page cache's pages then, and
    /// the IOMMU is not told of anything. Made at the first attach (unless
    /// the test kernel says not, `poolWanted`), and `pool_max` set at each
    /// (0: none).
    pool: [POOL_PAGES]u64 = undefined,
    pool_state: std.atomic.Value(PoolState) = .init(.none),
    pool_words: [POOL_PAGES / 64]u64 = undefined,
    pool_ids: iommu.iova.Allocator = undefined,
    pool_max: u32 = 0,
    /// For the tests: the most pages of a request copied through the pool
    /// (0: none; null: as `poolWanted` says), at most what `poolLimit` finds.
    pool_max_set: ?u32 = null,
    /// `BLOCK_KICK`'s list of the pooled requests it ended.
    pooled: []u16 = &.{},
    stats: Stats = .{},

    pub fn nameOf(d: *const Disk) []const u8 {
        return d.name[0..d.name_len];
    }
};

var disk_table: [MAX_DISKS]Disk = undefined;
var n_disks: usize = 0;
var watchdog_started = false;

fn count(field: *u64) void {
    _ = @atomicRmw(u64, field, .Add, 1, .monotonic);
}

/// The disks made, for tests.
pub fn all() []Disk {
    return disk_table[0..n_disks];
}

/// A disk named `name` for the device of `slot`, registered when its
/// first driver attaches. Null when none is left, or no memory. From a
/// thread, before the device's driver starts.
pub fn make(slot: *pcidev.Slot, name: []const u8) ?*Disk {
    if (n_disks == MAX_DISKS or slot.disk != null) return null;
    const d = &disk_table[n_disks];
    d.* = .{ .slot = slot };
    d.reqs = heap.allocator.alloc(Req, core.SLOTS) catch return null;
    d.done = heap.allocator.alloc(Done, core.SLOTS) catch return null;
    d.ranges = heap.allocator.alloc(iommu.Range, core.SLOTS) catch return null;
    d.order = heap.allocator.alloc(u16, core.SLOTS) catch return null;
    d.failed = heap.allocator.alloc(u16, core.SLOTS) catch return null;
    d.pooled = heap.allocator.alloc(u16, core.SLOTS) catch return null;
    d.pend = heap.allocator.alloc(Pend, core.SLOTS) catch return null;
    for (d.reqs) |*r| r.* = .{};
    d.tags.init();
    d.name_len = @min(name.len, d.name.len);
    @memcpy(d.name[0..d.name_len], name[0..d.name_len]);
    d.detached_at = clock.nanos();
    if (!watchdog_started) {
        _ = thread.spawn(watchdog, null) catch {
            log.err("no thread to watch over the disks' requests", .{});
            return null;
        };
        _ = thread.spawn(ender, null) catch {
            log.err("no thread to end the disks' requests", .{});
            return null;
        };
        watchdog_started = true;
    }
    n_disks += 1;
    @atomicStore(?*Disk, &slot.disk, d, .release);
    return d;
}

const PoolState = enum(u8) { none, making, made };

/// Whether small requests are copied through a pool of the disk's own
/// (`Disk.pool`): yes, but in the test kernel when the host asks for
/// every request's pages mapped (`opt/myos/block_zero_copy`,
/// `tools/bench/run.sh`'s BENCH_BLOCK_ZERO_COPY=1), to measure the one
/// against the other.
fn poolWanted() bool {
    return !(build_options.is_test and @import("kernel_tests").blockZeroCopy());
}

/// The most pages of a request to be copied through the pool, before
/// `poolLimit` (0: none).
fn poolWant(d: *const Disk) u32 {
    return d.pool_max_set orelse if (poolWanted()) @as(u32, POOL_MOST) else 0;
}

/// The pool's pages: one 2 MiB run if there is one free (the device's
/// accesses then go through one entry of the IOMMU's), else pages apart.
fn makePool(d: *Disk) bool {
    if (pmm.allocHugeZeroed()) |run| {
        for (&d.pool, 0..) |*p, k| p.* = run + k * blk.PAGE;
    } else {
        for (&d.pool, 0..) |*p, k| p.* = pmm.alloc() orelse {
            for (d.pool[0..k]) |q| pmm.free(q);
            return false;
        };
    }
    d.pool_ids = iommu.iova.Allocator.init(POOL_BASE, &d.pool_words);
    return true;
}

/// The largest request copied through the pool, in pages: as many as
/// are copied in the time an invalidation of the IOMMU's takes, which a
/// request whose own pages are mapped needs to be unmapped (an emulated
/// IOMMU's is an exit to the hypervisor, some 6 µs; hardware's is of the
/// order of a microsecond). Each timed at the attach, the least of
/// three; at most `POOL_MOST`. With no lock held.
fn poolLimit(d: *Disk, dom: *const iommu.Domain) u32 {
    const COPY_PAGES = 16;
    const a = pmm.alloc() orelse return 1;
    defer pmm.free(a);
    const b = pmm.alloc() orelse return 1;
    defer pmm.free(b);
    const from = pmm.physToVirt(a)[0..blk.PAGE];
    const to = pmm.physToVirt(b)[0..blk.PAGE];
    var inv: u64 = std.math.maxInt(u64);
    var copy: u64 = std.math.maxInt(u64);
    for (0..3) |_| {
        const t0 = clock.nanos();
        iommu.invalidate(dom, POOL_BASE, POOL_BASE + blk.PAGE);
        const t1 = clock.nanos();
        for (0..COPY_PAGES) |_| {
            @memcpy(to, from);
            asm volatile ("" ::: .{ .memory = true });
        }
        const t2 = clock.nanos();
        inv = @min(inv, t1 -| t0);
        copy = @min(copy, t2 -| t1);
    }
    const per_page = @max(copy / COPY_PAGES, 1);
    const limit: u32 = @intCast(std.math.clamp(inv / per_page, 1, POOL_MOST));
    log.info("{s}: an invalidation {d} ns, a page copied {d} ns: requests of up to {d} pages copied through the pool", .{ d.nameOf(), inv, per_page, limit });
    return limit;
}

/// A block of the pool for `r`, when it is small enough and there is one
/// free, and a write's data copied into it. With no lock held.
fn poolIn(d: *Disk, r: *Req) void {
    r.pooled = 0;
    if (r.n_pages == 0 or r.n_pages > @atomicLoad(u32, &d.pool_max, .monotonic)) return;
    {
        const held = d.slot.lock.acquire();
        defer d.slot.lock.release(held);
        r.pooled = d.pool_ids.alloc(r.n_pages) orelse return;
    }
    count(&d.stats.pooled);
    if (r.op != uapi.BLOCK_READ) poolCopy(d, r, true);
}

/// `r`'s bytes between its pages and its block of the pool: into the
/// pool if `in`, out of it if not.
fn poolCopy(d: *Disk, r: *const Req, in: bool) void {
    const first: usize = @intCast((r.pooled - POOL_BASE) / blk.PAGE);
    var off: usize = 0;
    var k: usize = 0;
    while (off < r.bytes) : (k += 1) {
        const n = @min(blk.PAGE, r.bytes - off);
        const pool = pmm.physToVirt(d.pool[first + k])[0..n];
        const page = pmm.physToVirt(r.pages[k])[0..n];
        if (in) @memcpy(pool, page) else @memcpy(page, pool);
        off += n;
    }
}

/// `r`'s block of the pool given back. Under the slot's lock.
fn poolFreeLocked(d: *Disk, r: *Req) void {
    if (r.pooled == 0) return;
    if (!d.pool_ids.free(r.pooled, r.n_pages)) log.err("{s}: a block of the pool given back that was not given out", .{d.nameOf()});
    r.pooled = 0;
}

fn header(d: *Disk) *uapi.BlockHeader {
    return @ptrCast(@alignCast(pmm.physToVirt(d.shared[0])));
}

fn sqeAt(d: *Disk, i: u32) *uapi.BlockSqe {
    const off = uapi.blockSqe(i);
    return @ptrCast(@alignCast(pmm.physToVirt(d.shared[@intCast(off / 4096)]) + @as(usize, @intCast(off % 4096))));
}

// The block device's functions.

const ops: blk.Ops = .{
    .read = read,
    .write = write,
    .flush = flush,
    .read_pages = readPages,
    .write_pages = writePages,
    .start_pages = startPages,
    .write_fua = writeFua,
    .write_pages_fua = writePagesFua,
};

fn diskOf(ctx: *anyopaque) *Disk {
    return @ptrCast(@alignCast(ctx));
}

fn read(ctx: *anyopaque, lba: u64, n: u32, buf: []u8) blk.Error!void {
    return bufferOp(diskOf(ctx), uapi.BLOCK_READ, lba, n, @intFromPtr(buf.ptr), buf.len);
}

fn write(ctx: *anyopaque, lba: u64, n: u32, data: []const u8) blk.Error!void {
    return bufferOp(diskOf(ctx), uapi.BLOCK_WRITE, lba, n, @intFromPtr(data.ptr), data.len);
}

fn writeFua(ctx: *anyopaque, lba: u64, n: u32, data: []const u8) blk.Error!void {
    return bufferOp(diskOf(ctx), uapi.BLOCK_WRITE_FUA, lba, n, @intFromPtr(data.ptr), data.len);
}

fn readPages(ctx: *anyopaque, lba: u64, n: u32, pages: []const *blk.Page) blk.Error!void {
    return pagesOp(diskOf(ctx), uapi.BLOCK_READ, lba, n, .{ .list = @ptrCast(pages) });
}

fn writePages(ctx: *anyopaque, lba: u64, n: u32, pages: []const *const blk.Page) blk.Error!void {
    return pagesOp(diskOf(ctx), uapi.BLOCK_WRITE, lba, n, .{ .list = pages });
}

fn writePagesFua(ctx: *anyopaque, lba: u64, n: u32, pages: []const *const blk.Page) blk.Error!void {
    return pagesOp(diskOf(ctx), uapi.BLOCK_WRITE_FUA, lba, n, .{ .list = pages });
}

fn flush(ctx: *anyopaque) blk.Error!void {
    const d = diskOf(ctx);
    var g: Group = .{ .d = d };
    var piece: Piece = .{ .group = &g };
    const i = takeSlot(d, true).?;
    d.reqs[i] = .{ .op = uapi.BLOCK_FLUSH, .ending = &piece.ending };
    g.add();
    submit(d, i);
    return g.wait();
}

/// One request started and not waited for: ended through `e` once the
/// driver ends it (or with `NoDevice`, `wait_ns` without a driver). Not
/// started (any error): larger than a request may be, or no slot free.
fn startPages(ctx: *anyopaque, lba: u64, n: u32, pages: []const *const blk.Page, writing: bool, e: *blk.Ending) blk.Error!void {
    const d = diskOf(ctx);
    if (n > d.piece) return error.OutOfRange;
    const i = takeSlot(d, false) orelse return error.Io;
    const r = &d.reqs[i];
    r.* = .{ .op = if (writing) uapi.BLOCK_WRITE else uapi.BLOCK_READ, .lba = lba, .count = n, .bytes = n * d.geometry.block_size, .ending = e };
    if (!fillPages(r, .{ .list = pages }, 0, pageCount(r.bytes))) {
        putSlot(d, i);
        return error.BadBuffer;
    }
    submit(d, i);
}

/// Where a request's pages come from: the page cache's list, or a
/// buffer of whole pages from its address.
const Source = union(enum) {
    list: []const *const blk.Page,
    base: usize,

    fn virt(s: Source, k: usize) usize {
        return switch (s) {
            .list => |l| @intFromPtr(l[k]),
            .base => |b| b + k * blk.PAGE,
        };
    }
};

fn pageCount(bytes: u64) u32 {
    return @intCast(std.math.divCeil(u64, bytes, blk.PAGE) catch unreachable);
}

/// The physical pages `first` to `first + n` of `src` in `r`: false if
/// one is not memory of the kernel's.
fn fillPages(r: *Req, src: Source, first: usize, n: u32) bool {
    r.n_pages = n;
    for (0..n) |k| {
        const v = src.virt(first + k);
        if (v % blk.PAGE != 0) return false;
        r.pages[k] = vmm.translate(vmm.kernel_root, v) orelse return false;
    }
    return true;
}

/// Requests a waiting caller made, ended one by one.
const Group = struct {
    d: *Disk,
    left: u32 = 0,
    code: u16 = 0,
    waiters: WaitQueue = .{},

    fn add(g: *Group) void {
        const held = g.d.slot.lock.acquire();
        defer g.d.slot.lock.release(held);
        g.left += 1;
    }

    fn wait(g: *Group) blk.Error!void {
        const held = g.d.slot.lock.acquire();
        while (g.left != 0) g.waiters.wait(&g.d.slot.lock);
        const code = g.code;
        g.d.slot.lock.release(held);
        return blk.errorOf(code);
    }
};

const Piece = struct {
    ending: blk.Ending = .{ .done = pieceDone },
    group: *Group,
};

fn pieceDone(e: *blk.Ending, code: u16) callconv(.c) void {
    const p: *Piece = @fieldParentPtr("ending", e);
    const g = p.group;
    const held = g.d.slot.lock.acquire();
    defer g.d.slot.lock.release(held);
    if (code != 0 and g.code == 0) g.code = code;
    g.left -= 1;
    // (The waiter frees `g` once it has the lock again: woken under it.)
    if (g.left == 0) _ = g.waiters.wakeAll();
}

/// A request of whole pages, waited for: cut into pieces a request may
/// be, up to `GROUP` of them at once.
fn pagesOp(d: *Disk, op: u8, lba: u64, n: u32, src: Source) blk.Error!void {
    const bs = d.geometry.block_size;
    var g: Group = .{ .d = d };
    var pieces: [GROUP]Piece = undefined;
    var done: u32 = 0;
    while (done < n) {
        var k: usize = 0;
        while (k < GROUP and done < n) : (k += 1) {
            const m = @min(n - done, d.piece);
            const first: usize = @intCast(@as(u64, done) * bs / blk.PAGE);
            const i = takeSlot(d, true).?;
            const r = &d.reqs[i];
            pieces[k] = .{ .group = &g };
            r.* = .{ .op = op, .lba = lba + done, .count = m, .bytes = m * bs, .ending = &pieces[k].ending };
            if (!fillPages(r, src, first, pageCount(r.bytes))) {
                putSlot(d, i);
                try g.wait();
                return error.BadBuffer;
            }
            g.add();
            submit(d, i);
            done += m;
        }
        try g.wait();
    }
}

/// A request of a caller's buffer: as its own pages when it is whole
/// pages, else through pages of the disk's, copied, a few at a time.
fn bufferOp(d: *Disk, op: u8, lba: u64, n: u32, addr: usize, len: usize) blk.Error!void {
    if (addr % blk.PAGE == 0 and len % blk.PAGE == 0) return pagesOp(d, op, lba, n, .{ .base = addr });
    const bs = d.geometry.block_size;
    const most: u32 = @min(d.piece, @as(u32, BOUNCE_PAGES * blk.PAGE) / bs);
    var bounce: [BOUNCE_PAGES]u64 = undefined;
    var done: u32 = 0;
    while (done < n) {
        const m = @min(n - done, most);
        const bytes: usize = @as(usize, m) * bs;
        const np = pageCount(bytes);
        var got: u32 = 0;
        defer for (bounce[0..got]) |p| pmm.free(p);
        while (got < np) : (got += 1) bounce[got] = pmm.alloc() orelse return error.Io;
        const at = addr + @as(usize, done) * bs;
        if (op != uapi.BLOCK_READ) copyPages(bounce[0..np], at, bytes, true);
        var g: Group = .{ .d = d };
        var piece: Piece = .{ .group = &g };
        const i = takeSlot(d, true).?;
        const r = &d.reqs[i];
        r.* = .{ .op = op, .lba = lba + done, .count = m, .bytes = @intCast(bytes), .ending = &piece.ending, .n_pages = np };
        @memcpy(r.pages[0..np], bounce[0..np]);
        g.add();
        submit(d, i);
        try g.wait();
        if (op == uapi.BLOCK_READ) copyPages(bounce[0..np], at, bytes, false);
        done += m;
    }
}

/// `bytes` between the pages `pages` and the buffer at `addr`: into the
/// pages if `in`, out of them if not.
fn copyPages(pages: []const u64, addr: usize, bytes: usize, in: bool) void {
    var off: usize = 0;
    for (pages) |p| {
        const n = @min(blk.PAGE, bytes - off);
        const page = pmm.physToVirt(p)[0..n];
        const buf: [*]u8 = @ptrFromInt(addr + off);
        if (in) @memcpy(page, buf[0..n]) else @memcpy(buf[0..n], page);
        off += n;
    }
}

/// A free slot, `held`: waited for if `wait` (there is one as soon as a
/// request ends), else null when none is.
fn takeSlot(d: *Disk, wait: bool) ?u16 {
    const held = d.slot.lock.acquire();
    defer d.slot.lock.release(held);
    while (true) {
        if (d.tags.take()) |i| return i;
        if (!wait) return null;
        d.slot_waiters.wait(&d.slot.lock);
    }
}

fn putSlot(d: *Disk, i: u16) void {
    const held = d.slot.lock.acquire();
    defer d.slot.lock.release(held);
    d.tags.put(i);
    _ = d.slot_waiters.wakeOne();
}

/// The request in slot `i` queued, and the queue given to the driver.
fn submit(d: *Disk, i: u16) void {
    poolIn(d, &d.reqs[i]);
    {
        const held = d.slot.lock.acquire();
        defer d.slot.lock.release(held);
        d.reqs[i].queued_at = clock.nanos();
        d.reqs[i].sends = 0;
        d.tags.enqueue(i);
        count(&d.stats.submitted);
    }
    pump(d);
}

/// Requests sent to the driver in one hold of the slot's lock at most.
const PUMP_BATCH = 8;

/// The queue's requests put in the submission ring while a driver is
/// attached, `PUMP_BATCH` at a time with the slot's lock let go between:
/// the lock is a spinlock held with interrupts off, and mapping a
/// request's pages costs some tens of nanoseconds a page (more under an
/// emulated IOMMU), so 256 requests of 128 pages at once would be a long
/// time with interrupts off. Then the requests `pumpLocked` could not
/// map ended. With no lock held.
fn pump(d: *Disk) void {
    while (true) {
        const held = d.slot.lock.acquire();
        const more = pumpLocked(d);
        d.slot.lock.release(held);
        if (!more) break;
    }
    endFailed(d);
}

/// Up to `PUMP_BATCH` of the queue's requests put in the submission ring,
/// while a driver is attached: each one's pages mapped, the batch told
/// to the IOMMU, then the ring's counter; the driver told if it had
/// taken everything before them. Under the slot's lock: true if more
/// wait to be sent.
fn pumpLocked(d: *Disk) bool {
    const c = d.claim orelse return false;
    const now = clock.nanos();
    defer {
        const took = clock.nanos() -| now;
        if (took > d.stats.pump_max_ns) d.stats.pump_max_ns = took;
    }
    const h = header(d);
    const before = d.sq_head;
    var lo: u64 = std.math.maxInt(u64);
    var hi: u64 = 0;
    var n: usize = 0;
    const more = while (true) {
        if (n == PUMP_BATCH) break d.tags.waiting_count != 0;
        const i = d.tags.send() orelse break false;
        n += 1;
        const r = &d.reqs[i];
        if (r.pooled != 0) {
            // Mapped since the attach: nothing to tell.
            r.iova = r.pooled;
        } else if (r.n_pages != 0) {
            const at = d.window.mapUntold(r.pages[0..r.n_pages], r.op == uapi.BLOCK_READ) catch {
                // Ended with an I/O error, as a disk's own failure is.
                count(&d.stats.map_failed);
                _ = d.tags.end(d.tags.tag(i)) catch unreachable;
                d.failed[d.n_failed] = i;
                d.n_failed += 1;
                continue;
            };
            r.iova = at;
            lo = @min(lo, at);
            hi = @max(hi, at + @as(u64, r.n_pages) * blk.PAGE);
        }
        sqeAt(d, d.sq_head).* = .{ .tag = d.tags.tag(i), .op = r.op, .count = r.count, .bytes = r.bytes, .lba = r.lba, .iova = r.iova };
        d.sq_head +%= 1;
        if (r.sends == 0) r.first_sent_at = now;
        r.sent_at = now;
        if (r.sends != 0) count(&d.stats.resent);
        r.sends += 1;
        count(&d.stats.sent);
    };
    if (d.tags.sent_count > d.stats.peak_sent) d.stats.peak_sent = d.tags.sent_count;
    if (d.sq_head == before) return more;
    // The driver may use the bus addresses as soon as it sees the counter.
    if (hi > lo and iommu.cachesNotPresent(d.window.dom)) {
        const t0 = clock.nanos();
        d.window.tellMapped(lo, hi);
        d.stats.tells += 1;
        d.stats.tell_ns += clock.nanos() -| t0;
    }
    @atomicStore(u32, &h.sq_head, d.sq_head, .seq_cst);
    // (Pairs with the driver's: it writes its counter, then reads ours
    // again before it waits.)
    asm volatile ("mfence" ::: .{ .memory = true });
    const tail = @atomicLoad(u32, &h.sq_tail, .seq_cst);
    // A counter that cannot be: told, it is the driver's to put right.
    if (tail == before or uapi.blockFilled(before, tail) == null) {
        count(&d.stats.told);
        pcidev.eventLocked(c);
    }
    return more;
}

/// Requests `pumpLocked` could not map, ended with an I/O error. With no
/// lock held.
fn endFailed(d: *Disk) void {
    while (true) {
        var list: [16]Done = undefined;
        var n: usize = 0;
        {
            const held = d.slot.lock.acquire();
            defer d.slot.lock.release(held);
            while (d.n_failed != 0 and n < list.len) {
                d.n_failed -= 1;
                const i = d.failed[d.n_failed];
                list[n] = .{ .ending = d.reqs[i].ending, .code = blk.codeOf(error.Io) };
                n += 1;
                d.tags.put(i);
                _ = d.slot_waiters.wakeOne();
            }
        }
        if (n == 0) return;
        for (list[0..n]) |x| x.ending.done(x.ending, x.code);
    }
}

// The driver's calls (`pcidev.ioctl`).

/// `BLOCK_ATTACH`: the claim becomes the disk's driver.
pub fn attach(claim: *pcidev.Claim, arg: u64) u64 {
    const d = claim.slot.disk orelse return err(.NODEV);
    var req: uapi.BlockAttach = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&req), arg) catch return err(.FAULT);
    if (!uapi.blockGeometryValid(&req)) {
        count(&d.stats.refused);
        return err(.INVAL);
    }
    req.size = 0;
    req.offset = 0;
    if (d.has_geometry and !uapi.blockSameDisk(&d.geometry, &req)) {
        count(&d.stats.refused);
        log.warn("{s}: a driver said the disk is another ({d} blocks of {d} bytes): refused", .{ d.nameOf(), req.blocks, req.block_size });
        return err(.INVAL);
    }
    // The pool made at the first attach that wants it, once.
    if (poolWant(d) != 0 and d.pool_state.cmpxchgStrong(.none, .making, .acq_rel, .acquire) == null)
        d.pool_state.store(if (makePool(d)) .made else .none, .release);
    const mem = memfd.createAnonymous(uapi.BLOCK_SIZE) catch return err(.NOMEM);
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
    const first = blk: {
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        if (claim.block_mem != null or d.claim != null or d.tearing != null) {
            memfd.release(mem);
            w.deinit();
            return err(.BUSY);
        }
        // The pool, at the same bus addresses in every driver's domain:
        // a request copied into it before a driver ended is sent to the
        // next as it was.
        if (d.pool_state.load(.acquire) == .made) iommu.mapPages(&claim.domain, POOL_BASE, &d.pool, true) catch {
            memfd.release(mem);
            w.deinit();
            return err(.NOMEM);
        };
        const first = !d.has_geometry;
        if (first) {
            d.geometry = req;
            d.has_geometry = true;
            d.piece = core.pieceBlocks(req.block_size, req.max_blocks, MAX_PAGES);
            d.model_len = modelText(&req.model, &d.model);
        }
        claim.block_mem = mem;
        d.shared = pages;
        d.window = w;
        d.sq_head = 0;
        d.cq_tail = 0;
        d.killed = 0;
        d.pid = if (thread.current().process) |p| p.pid else 0;
        d.claim = claim;
        count(&d.stats.attaches);
        break :blk first;
    };
    const pool_max = poolWant(d);
    @atomicStore(u32, &d.pool_max, if (pool_max == 0 or d.pool_state.load(.acquire) != .made) 0 else @min(pool_max, poolLimit(d, &claim.domain)), .monotonic);
    // What waited for a driver, to it.
    pump(d);
    log.info("{s}: driver attached, {d} blocks of {d} bytes, \"{s}\"", .{ d.nameOf(), req.blocks, req.block_size, d.model[0..d.model_len] });
    if (first) {
        d.to_register.store(true, .release);
        _ = thread.spawn(registerDisks, null) catch log.err("{s}: no thread to register it", .{d.nameOf()});
    }
    req.size = uapi.BLOCK_SIZE;
    req.offset = uapi.BLOCK_OFFSET;
    uaccess.copyToUser(arg, std.mem.asBytes(&req)) catch return err(.FAULT);
    return 0;
}

/// The model a driver said, as the block layer keeps it: up to the first
/// NUL, spaces at its end cut, anything not printable a '?'.
fn modelText(src: *const [40]u8, out: *[40]u8) usize {
    var n: usize = 0;
    for (src) |ch| {
        if (ch == 0) break;
        out[n] = if (ch >= 0x20 and ch < 0x7F) ch else '?';
        n += 1;
    }
    while (n > 0 and out[n - 1] == ' ') n -= 1;
    return n;
}

/// The disks whose first driver attached, registered with their
/// partitions: from a thread of their own, as the partition table is
/// read through the driver.
fn registerDisks() void {
    for (all()) |*d| {
        if (!d.to_register.swap(false, .acq_rel)) continue;
        const g = d.geometry;
        const dev = disks.addDisk(.{
            .name = d.nameOf(),
            .block_size = g.block_size,
            .blocks = g.blocks,
            .ctx = d,
            .ops = &ops,
            .model = d.model[0..d.model_len],
        }) catch |e| {
            log.err("{s}: not registered: {s}", .{ d.nameOf(), @errorName(e) });
            continue;
        };
        d.device.store(dev, .release);
    }
}

/// In `Disk.pooled`: the request's data is to be copied out of the pool.
const COPY_OUT: u16 = 0x8000;

/// The pooled requests a `BLOCK_KICK` ended (slots, `COPY_OUT` on those
/// whose data is to be copied out of the pool): the reads' data copied to
/// their pages, then each block of the pool and each slot given back.
/// With no lock held; their slots stay `ending` until then, so none is
/// used again meanwhile.
fn poolOut(d: *Disk, list: []const u16) void {
    const t0 = clock.nanos();
    for (list) |x| if (x & COPY_OUT != 0) poolCopy(d, &d.reqs[x & ~COPY_OUT], false);
    d.stats.copy_ns += clock.nanos() -| t0;
    const held = d.slot.lock.acquire();
    defer d.slot.lock.release(held);
    for (list) |x| {
        const i = x & ~COPY_OUT;
        poolFreeLocked(d, &d.reqs[i]);
        d.tags.put(i);
    }
    _ = d.slot_waiters.wakeAll();
}

/// `BLOCK_KICK`: every end the driver put in taken in, each tag checked
/// (`EINVAL` if one named no request it has, or its counter cannot be),
/// and the requests ended (`finish`): here, when the driver has no other
/// request (it has nothing to do meanwhile) or none of them has pages to
/// unmap (copied through the pool: nothing to wait for), else by the
/// kernel's thread that ends requests (`ender`), so that the driver goes
/// on with its device while their pages are unmapped; the ends that come
/// meanwhile are ended with them, under one invalidation.
pub fn kick(claim: *pcidev.Claim) u64 {
    const d = claim.slot.disk orelse return err(.NODEV);
    var bad = false;
    const here = blk: {
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        if (d.claim != claim) return err(.INVAL);
        count(&d.stats.kicks);
        const h = header(d);
        const head = @atomicLoad(u32, &h.cq_head, .acquire);
        const n = uapi.blockFilled(head, d.cq_tail) orelse none: {
            count(&d.stats.bad_counters);
            bad = true;
            break :none 0;
        };
        const now = clock.nanos();
        if (claim.read_at != 0) {
            count(&d.stats.read_kicks);
            _ = @atomicRmw(u64, &d.stats.read_kick_ns, .Add, now -| claim.read_at, .monotonic);
            claim.read_at = 0;
        }
        for (0..n) |_| {
            // One load of the whole entry: the driver cannot change it
            // between the look and the use.
            const word = @atomicLoad(u64, @as(*const u64, @ptrCast(&h.cq[d.cq_tail % uapi.BLOCK_SLOTS])), .monotonic);
            d.cq_tail +%= 1;
            const tag: u32 = @truncate(word);
            const status: u16 = @truncate(word >> 32);
            const i = d.tags.end(tag) catch {
                count(&d.stats.bad_tags);
                bad = true;
                continue;
            };
            if (!core.statusKnown(status)) {
                count(&d.stats.bad_status);
                bad = true;
            }
            const r = &d.reqs[i];
            d.stats.timed += 1;
            d.stats.queue_ns += r.first_sent_at -| r.queued_at;
            d.stats.driver_ns += now -| r.sent_at;
            d.pend[d.n_pend] = .{ .slot = i, .code = core.codeOfStatus(status) };
            d.n_pend += 1;
        }
        @atomicStore(u32, &h.cq_tail, d.cq_tail, .release);
        if (d.tags.sent_count == 0) break :blk true;
        for (d.pend[0..d.n_pend]) |p| {
            if (d.reqs[p.slot].pooled == 0 and d.reqs[p.slot].iova != 0) break :blk false;
        }
        break :blk true;
    };
    if (here) finish(d) else {
        count(&d.stats.deferred);
        wakeEnder();
    }
    return if (bad) err(.INVAL) else 0;
}

/// The ends `kick` took in ended, until none is left: the pages of
/// those whose own pages were mapped unmapped with one waited
/// invalidation, and only then any of them ended (a page its owner gets
/// back is out of the device's reach); a pooled read's data copied out
/// of the pool. One at a time (`kick_lock`); with no lock held.
fn finish(d: *Disk) void {
    d.kick_lock.lock();
    defer d.kick_lock.unlock();
    finishLocked(d);
}

/// `finish`, `kick_lock` held.
fn finishLocked(d: *Disk) void {
    while (true) {
        var n_done: usize = 0;
        var n_mapped: usize = 0;
        var n_pooled: usize = 0;
        var n_ranges: usize = 0;
        {
            const held = d.slot.lock.acquire();
            defer d.slot.lock.release(held);
            for (d.pend[0..d.n_pend]) |p| {
                const r = &d.reqs[p.slot];
                if (r.pooled != 0) {
                    // Its slot kept until its data is out of the pool (a
                    // read that worked) and its block given back.
                    d.pooled[n_pooled] = if (r.op == uapi.BLOCK_READ and p.code == 0) p.slot | COPY_OUT else p.slot;
                    n_pooled += 1;
                } else {
                    if (r.iova != 0) {
                        d.ranges[n_ranges] = .{ .iova = r.iova, .pages = r.n_pages };
                        n_ranges += 1;
                    }
                    d.order[n_mapped] = p.slot;
                    n_mapped += 1;
                }
                r.iova = 0;
                d.done[n_done] = .{ .ending = r.ending, .code = p.code };
                n_done += 1;
            }
            d.n_pend = 0;
        }
        if (n_done == 0) return;
        // Out of the device's reach before any is ended: one waited
        // invalidation for all of them. (The window is the one they were
        // mapped in: a driver's end waits for this, `detach`.)
        if (n_ranges != 0) {
            const t0 = clock.nanos();
            d.window.unmap(d.ranges[0..n_ranges]);
            d.stats.unmap_ns += clock.nanos() -| t0;
            d.stats.unmaps += 1;
        }
        if (n_mapped != 0) {
            const held = d.slot.lock.acquire();
            defer d.slot.lock.release(held);
            for (d.order[0..n_mapped]) |i| d.tags.put(i);
            _ = d.slot_waiters.wakeAll();
        }
        // The next requests to the driver before these are told of.
        pump(d);
        if (n_pooled != 0) poolOut(d, d.pooled[0..n_pooled]);
        _ = @atomicRmw(u64, &d.stats.ended, .Add, n_done, .monotonic);
        for (d.done[0..n_done]) |x| x.ending.done(x.ending, x.code);
    }
}

// The kernel's thread that ends requests for the drivers that have more
// to do (`kick`), one for every disk.

var ender_lock: SpinLock = .{};
var ender_waiters: WaitQueue = .{};
var ender_work = false;

fn wakeEnder() void {
    const held = ender_lock.acquire();
    defer ender_lock.release(held);
    ender_work = true;
    _ = ender_waiters.wakeOne();
}

fn ender() void {
    while (true) {
        {
            const held = ender_lock.acquire();
            defer ender_lock.release(held);
            while (!ender_work) ender_waiters.wait(&ender_lock);
            ender_work = false;
        }
        for (all()) |*d| finish(d);
    }
}

/// `BLOCK_READY`: the driver serves requests.
pub fn setReady(claim: *pcidev.Claim) u64 {
    const d = claim.slot.disk orelse return err(.NODEV);
    {
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        if (d.claim != claim) return err(.INVAL);
    }
    d.ready.store(@intFromPtr(claim), .release);
    return 0;
}

/// Whether a driver attached now has said it serves requests.
pub fn isReady(d: *Disk) bool {
    const c = d.ready.load(.acquire);
    return c != 0 and c == @intFromPtr(@atomicLoad(?*pcidev.Claim, &d.slot.claim, .acquire));
}

/// The claim is let go of (`pcidev.stop`, before its domain is taken
/// down): no driver from here on, the requests it had back in the queue
/// for the next, in order; the shared memory is the caller's to free.
pub fn detach(claim: *pcidev.Claim) void {
    const d = claim.slot.disk orelse return;
    _ = d.ready.cmpxchgStrong(@intFromPtr(claim), 0, .acq_rel, .monotonic);
    {
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        if (d.claim != claim) return;
        d.claim = null;
        d.tearing = claim;
        d.detached_at = clock.nanos();
    }
    // The ends its last kicks took in ended first, their pages unmapped
    // from its domain while it is there.
    d.kick_lock.lock();
    defer d.kick_lock.unlock();
    finishLocked(d);
    const n = blk: {
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        // Their mappings go with the domain.
        const n = d.tags.requeue(d.order);
        for (d.order[0..n]) |i| d.reqs[i].iova = 0;
        _ = @atomicRmw(u64, &d.stats.requeued, .Add, n, .monotonic);
        break :blk n;
    };
    if (n != 0) log.warn("{s}: its driver ended with {d} requests: they go to the next", .{ d.nameOf(), n });
}

/// The claim's domain is taken down (`pcidev.stop`): its device reaches
/// none of the requests' pages any more, and they may go to the next
/// driver.
pub fn released(claim: *pcidev.Claim) void {
    const d = claim.slot.disk orelse return;
    var w: iommu.Window = undefined;
    {
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        if (d.tearing != claim) return;
        d.tearing = null;
        w = d.window;
    }
    w.deinit();
}

/// Wait until the disk's driver has said it serves requests, for up to
/// `ms` milliseconds: false if it has not by then.
pub fn waitReady(d: *Disk, ms: u64) bool {
    const until = timer.now() + ms * timer.HZ / 1000;
    while (!isReady(d)) {
        if (timer.now() >= until) return false;
        timer.sleepTicks(1);
    }
    return true;
}

// The watchdog.

fn watchdog() void {
    while (true) {
        timer.sleepMs(100);
        for (all()) |*d| look(d);
    }
}

/// A disk's requests looked at: those that waited too long for a driver
/// ended with `NoDevice`; a driver that held one too long killed.
fn look(d: *Disk) void {
    var list: [16]Done = undefined;
    var n: usize = 0;
    var kill: u64 = 0;
    {
        const held = d.slot.lock.acquire();
        defer d.slot.lock.release(held);
        const now = clock.nanos();
        if (d.claim != null) {
            for (0..core.SLOTS) |k| {
                if (d.tags.state[k] != .sent or d.killed == d.pid) continue;
                if (now -| d.reqs[k].sent_at > d.hold_ns) {
                    kill = d.pid;
                    d.killed = d.pid;
                    break;
                }
            }
        } else if (d.tearing == null) {
            for (0..core.SLOTS) |k| {
                if (n == list.len) break;
                if (d.tags.state[k] != .waiting) continue;
                const i: u16 = @intCast(k);
                const r = &d.reqs[i];
                if (now -| @max(r.queued_at, d.detached_at) <= d.wait_ns) continue;
                if (!d.tags.unqueue(i)) continue;
                list[n] = .{ .ending = r.ending, .code = blk.codeOf(error.NoDevice) };
                n += 1;
                poolFreeLocked(d, r);
                d.tags.put(i);
                _ = d.slot_waiters.wakeOne();
            }
            _ = @atomicRmw(u64, &d.stats.no_device, .Add, n, .monotonic);
        }
    }
    for (list[0..n]) |x| x.ending.done(x.ending, x.code);
    if (n != 0) log.warn("{s}: {d} requests waited too long for a driver: ended", .{ d.nameOf(), n });
    if (kill != 0) {
        count(&d.stats.watchdog_kills);
        log.warn("{s}: its driver (process {d}) has held a request too long: killed", .{ d.nameOf(), kill });
        _ = process.signalPid(kill, 9);
    }
}

// What the tests and benchmarks see of a disk's driver.

pub const Counters = driver.BlockCounters;

/// The counters the disk's driver keeps (`driver.BlockCounters`, the
/// header's), as they are now; null while no driver is attached.
pub fn driverCounters(d: *Disk) ?driver.BlockCounters {
    const held = d.slot.lock.acquire();
    defer d.slot.lock.release(held);
    if (d.claim == null) return null;
    var out: driver.BlockCounters = undefined;
    const from: *const [@sizeOf(driver.BlockCounters)]u8 = @ptrCast(&header(d).counters);
    @memcpy(std.mem.asBytes(&out), from);
    return out;
}

/// The process of the disk's driver now (0: none).
pub fn driverPid(d: *Disk) u64 {
    const held = d.slot.lock.acquire();
    defer d.slot.lock.release(held);
    return if (d.claim != null) d.pid else 0;
}

/// Test kernel only: words 1 to 7 of the driver's `test_control` written
/// (what each means is its driver's), then a new sequence number in word
/// 0, and the driver told. The sequence number, which the driver puts in
/// `control_seen` once it has taken them in; 0 if no driver is attached.
/// A kernel that is not the test kernel never writes there.
pub fn setTestControl(d: *Disk, words: [7]u64) u64 {
    comptime std.debug.assert(build_options.is_test);
    const held = d.slot.lock.acquire();
    defer d.slot.lock.release(held);
    const c = d.claim orelse return 0;
    const ctl: *[8]u64 = @ptrCast(&@as(*driver.BlockCounters, @ptrCast(&header(d).counters)).test_control);
    for (words, 1..) |w, i| @atomicStore(u64, &ctl[i], w, .monotonic);
    const seq = @atomicLoad(u64, &ctl[0], .monotonic) + 1;
    @atomicStore(u64, &ctl[0], seq, .release);
    pcidev.eventLocked(c);
    return seq;
}
