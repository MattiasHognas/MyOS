//! The kernel's page cache: the core (`pagecache_core.zig`) with the
//! kernel's lock, memory and clock, the write-back thread, and the block
//! devices as its first objects.
//!
//! **The lock** is one spinlock (rank `cached_pages`) for the whole cache,
//! never held across I/O: a page being read or written back is busy, and
//! a thread that needs it sleeps on `busy` until it is not. Pages come
//! from `pmm` and entries from the heap, both taken under the lock (their
//! own locks rank after it). A read of cached pages does not take it: the
//! index's chains have locks of their own (`Env.index`, rank
//! `cached_index`, one for a group of chains), and a page the cache has
//! is found and pinned under its chain's lock alone
//! (`pagecache_core.Cache.pinCached`, a run of 16 pages at a time for a
//! read into user memory: `pinRun`). Before, a 64 KiB `read` of cached
//! pages took the one lock 32 times, 4 to 5 times Linux's time and 4 to 7
//! with four threads, which met at it millions of times (measured
//! 2026-12-01). Such a read is copied straight into the program's memory
//! (`readUser`); with the read-ahead table under a lock of the index's,
//! the index sized to the cache and the runs, a cached 64 KiB `read` went
//! from 6.5 to 2.3 µs (2026-12-02; Linux 1.4).
//!
//! **The write-back thread** sleeps while nothing is dirty (no timer, so
//! an idle system takes no wake-ups for it); once a page is dirty it wakes
//! every `period_ticks` (Linux's 5 s) and writes back what has been dirty
//! longer than `expire_ticks` (30 s) and whatever is above the background
//! threshold; a writer that passes the background threshold wakes it at
//! once. After a pass, if the machine is short of memory, it drops clean
//! pages (`trim`).
//!
//! **The I/O threads** (`ioThread`, `ioThreadsFor`: two per CPU, two to
//! eight) do the requests of many pages (`pagecache_core.Run`): reads of
//! missing pages and read-ahead, write-backs of neighbours, flushes. A
//! thread starts what is queued on the NVMe queue of its CPU and goes on
//! to the next: it waits for none of it. Each request ends through the
//! completion core (`io_core.zig`): the driver's interrupt calls the
//! request's callback (`pagecache_core.Cache.runEnded`), which puts its
//! pages in their new states and wakes whoever waits for them; one that
//! failed is handed back to an I/O thread, which makes it again the
//! waiting way, a page at a time. What cannot be started so (a flush, a
//! request larger than one command, a disk without interrupts yet) is
//! made the waiting way on the I/O thread's stack, so a thread deep in a
//! filesystem waits only for a page's state.
//! A block device's object keeps a read-ahead table (`Slot.readahead`).
//!
//! **The syncers** (`syncer`, `SYNCERS`: two) write back an object for a
//! thread deep in a system call (`syncAway`: `fsync`, `ftruncate`, a
//! commit that writes a volume's files back first), which waits for
//! them: a file's page goes back through its filesystem's tree and the
//! device's pages, which does not fit on a kernel stack below such a
//! call (an `fsync` reached 10.7 KiB of 16 doing it itself). They may
//! wait for the I/O threads; nothing those do waits for a syncer.
//!
//! **Memory** is bounded: at most a quarter of the machine's pages, and
//! below Linux's low watermark of free memory (`min_free_kbytes` and a
//! quarter more) clean pages are dropped before new ones are taken. The
//! page allocator has no way to ask for memory back (it runs with
//! interrupts off, under its own locks), so the cache gives it back
//! itself, at those two moments; what it holds is in `/proc/meminfo`
//! (`Buffers` for block devices, `Dirty`, `Writeback`) and counted as
//! available. Tests that count the kernel's memory empty it with
//! `dropAll`.
//!
//! **Objects.** A block device's object is made on its first use
//! (`openDevice`) in a table of their own and kept for as long as the
//! device is (registered devices are never removed); a device that does
//! go (a test's) is `closeDevice`d, which throws its pages away. A file
//! of a filesystem on a disk that is read, written or mapped shared has
//! an object of its own (`filemap.zig`), its owner's: `write` puts its
//! bytes there only (`copyInDirty`), its pages may be mapped by programs
//! (taken out of their page tables before they are dropped:
//! `pagecache_core.unmapOne`), and only the write-back thread, the
//! syncers and `sync` write them back.

const std = @import("std");
const core = @import("pagecache_core.zig");
const blk = @import("block/device.zig");
const registry = @import("block/registry.zig");
const pmm = @import("pmm.zig");
const heap = @import("heap.zig");
const thread = @import("thread.zig");
const timer = @import("timer.zig");
const uaccess = @import("uaccess.zig");
const acpi = @import("../firmware/acpi.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const WaitQueue = @import("sync/wait_queue.zig").WaitQueue;

pub const Object = core.Object;
pub const Limits = core.Limits;
pub const Counts = core.Counts;
pub const State = core.State;
pub const Error = core.Error;
pub const UserRead = core.UserRead;
pub const PAGE_SIZE = core.PAGE_SIZE;
pub const Page = core.Page;
const DeviceBacking = core.DeviceBacking(blk.Device);

const log = std.log.scoped(.pagecache);

/// The core's environment in the kernel.
const Env = struct {
    spin: SpinLock = .{ .rank = .cached_pages },
    /// Threads waiting for a page to be no longer busy.
    busy: WaitQueue = .{},
    /// The write-back thread, between passes.
    worker: WaitQueue = .{},
    /// A writer passed the background threshold: a pass now.
    kicked: bool = false,
    /// The requests waiting for an I/O thread (`core.Run.next`), first
    /// in first out, and the I/O threads waiting for one; how many threads
    /// there are.
    io_head: ?*core.Run = null,
    io_tail: ?*core.Run = null,
    io_work: WaitQueue = .{},
    io_threads: usize = 0,

    /// The locks of the index's chains, a group each (`pagecache_core`,
    /// "The index").
    index: [core.INDEX_LOCKS]SpinLock = @splat(.{ .rank = .cached_index }),

    pub const Held = SpinLock.Held;
    pub const IndexHeld = SpinLock.Held;

    /// A group of chains' lock.
    pub fn lockIndex(e: *Env, i: usize) IndexHeld {
        return e.index[i].acquire();
    }
    pub fn unlockIndex(e: *Env, i: usize, held: IndexHeld) void {
        e.index[i].release(held);
    }

    /// A request for an I/O thread (`ioThread`); false if there is none.
    pub fn submit(e: *Env, run: *core.Run) bool {
        if (e.io_threads == 0) return false;
        run.next = null;
        if (e.io_tail) |t| t.next = run else e.io_head = run;
        e.io_tail = run;
        _ = e.io_work.wakeOne();
        return true;
    }

    /// The cache's lock (what each of these must do: `pagecache_core.Cache`).
    pub fn lock(e: *Env) Held {
        return e.spin.acquire();
    }
    /// Release the cache's lock.
    pub fn unlock(e: *Env, held: Held) void {
        e.spin.release(held);
    }
    /// With the lock held: let it go, sleep until `wake`, take it again.
    pub fn wait(e: *Env) void {
        e.busy.wait(&e.spin);
    }
    /// Wake every waiter: a busy page is no longer busy.
    pub fn wake(e: *Env) void {
        _ = e.busy.wakeAll();
    }
    /// Tell the write-back thread there is work beyond the background threshold.
    pub fn kick(e: *Env) void {
        e.kicked = true;
        _ = e.worker.wakeAll();
    }
    /// The first page became dirty: the write-back thread starts counting time.
    pub fn noteDirty(e: *Env) void {
        _ = e.worker.wakeAll();
    }
    /// A page of memory for the cache, contents undefined.
    pub fn allocPage(_: *Env) ?u64 {
        return pmm.alloc();
    }
    /// The cache's own claim on a page: a page a mapping still has (a
    /// file's page whose entry an `munmap` is still flushing) goes with the
    /// mapping's last owner.
    pub fn freePage(_: *Env, page: u64) void {
        pmm.release(page);
    }
    /// One more owner of `page`, for a page-table entry that maps it.
    pub fn share(_: *Env, page: u64) bool {
        return pmm.share(page);
    }
    /// Whether `page` has owners besides the cache: is mapped.
    pub fn isMapped(_: *Env, page: u64) bool {
        return pmm.isShared(page);
    }
    /// The page's bytes, through the direct map.
    pub fn bytes(_: *Env, page: u64) *core.Page {
        return @ptrCast(pmm.physToVirt(page));
    }
    /// An entry for one cached page, from the heap.
    pub fn allocEntry(_: *Env) ?*core.Entry {
        return heap.create(core.Entry);
    }
    /// Give an entry back to the heap.
    pub fn freeEntry(_: *Env, e: *core.Entry) void {
        heap.allocator.destroy(e);
    }
    /// Free pages in the machine.
    pub fn freeMemory(_: *Env) usize {
        return @atomicLoad(usize, &pmm.free_pages, .monotonic);
    }
    /// The clock the cache's limits count in: kernel ticks.
    pub fn now(_: *Env) u64 {
        return timer.now();
    }
    /// Copy a cached page's bytes to user memory, failing at a fault
    /// instead of resolving it (`Cache.readUser`).
    pub fn copyToUser(_: *Env, addr: u64, src: []const u8) bool {
        uaccess.copyToUserNoFault(addr, src) catch return false;
        return true;
    }
};

const Cache = core.Cache(Env);

/// The index: a chain for every two pages the cache may hold (a quarter
/// of memory), to the next power of two, from the heap at boot: 256 KiB
/// for 1 GiB, 4 bytes a page it may hold (Linux's index, an `xarray` per
/// file, takes about 9 a cached page). At least `MIN_BUCKETS`, the table
/// it had before, kept for a machine whose heap cannot give the larger.
/// (Those 4096 chains for 65536 pages were 16 entries long when the
/// cache was full, walked for every page a read found: a cached 64 KiB
/// read spent more time there than in its copy, measured 2026-12-02.)
const MIN_BUCKETS = 4096;
var small_buckets: [MIN_BUCKETS]?*core.Entry = undefined;
var cache: Cache = undefined;

/// The index's table for a cache of at most `max_pages` (`init`).
fn bucketsFor(max_pages: usize) []?*core.Entry {
    const want = std.math.ceilPowerOfTwo(usize, @max(max_pages / 2, MIN_BUCKETS)) catch return &small_buckets;
    if (want == MIN_BUCKETS) return &small_buckets;
    return heap.allocator.alloc(?*core.Entry, want) catch &small_buckets;
}
var ready = false;

/// Passes the write-back thread has made, for tests.
pub var passes: std.atomic.Value(u64) = .init(0);

/// A block device's object.
const Slot = struct {
    used: bool = false,
    dev: DeviceBacking = undefined,
    volume: core.Volume = .{},
    readahead: core.Readahead = .{},
    obj: Object = undefined,
};

/// The registry's devices, and a few more for tests' own.
var slots: [registry.CAPACITY + 8]Slot = @splat(.{});

/// Linux's low watermark for `pages` pages of memory: `min_free_kbytes`
/// (the square root of 16 times the memory in KiB, at least 128 KiB) and
/// a quarter more, in pages.
fn lowWatermark(pages: usize) usize {
    const kib = pages * (pmm.PAGE_SIZE / 1024);
    const min_kib = @max(128, std.math.sqrt(kib * 16));
    return (min_kib + min_kib / 4) / (pmm.PAGE_SIZE / 1024);
}

/// The limits as they are at boot.
pub fn defaultLimits() Limits {
    const total = pmm.totalPages();
    return .{ .max_pages = total / 4, .low_free = lowWatermark(total) };
}

/// Set up the cache and start its write-back thread. Once, at boot,
/// once threads can be made.
pub fn init() void {
    const l = defaultLimits();
    cache.initAt(.{}, bucketsFor(l.max_pages), l);
    ready = true;
    _ = thread.spawn(worker, null) catch log.warn("no write-back thread: pages are written back only by sync and by writers", .{});
    const want = ioThreadsFor(acpi.cpu_count);
    for (0..want) |_| {
        _ = thread.spawn(ioThread, null) catch break;
        const held = cache.env.lock();
        defer cache.env.unlock(held);
        cache.env.io_threads += 1;
    }
    if (cache.env.io_threads == 0) log.warn("no I/O threads: the disks are read and written on the stack of whoever asks", .{});
    for (0..SYNCERS) |_| {
        _ = thread.spawn(syncer, null) catch break;
        const held = away_lock.acquire();
        defer away_lock.release(held);
        syncers += 1;
    }
}

// Syncs on a stack of their own

/// Threads that sync objects for others (`syncAway`).
const SYNCERS = 2;
var syncers: usize = 0;

/// A sync asked of the syncers: the object, how it went once `done`, and
/// the thread that asked, which alone is woken for it.
const Away = struct {
    o: *Object,
    result: Error!void = {},
    done: bool = false,
    next: ?*Away = null,
    asker: WaitQueue = .{},
};

/// The syncs waiting for a syncer, first in first out, and the syncers
/// waiting for one, under a lock of their own (`away_lock`), not the
/// cache's: an asker and a syncer meet there only, and a writer of
/// pages does not wait for them (they were a third of the waits at the
/// cache's lock while many small files were made, 2026-12-13).
var away_lock: SpinLock = .{ .rank = .condition };
var away_head: ?*Away = null;
var away_tail: ?*Away = null;
var away_work: WaitQueue = .{};

/// `sync` of `o` by a thread of its own, this one waiting for it: for a
/// caller already deep in a system call (`fsync`, `ftruncate`, a commit
/// that writes the volume's files back first), below which a file's
/// write-back (its filesystem's tree, the device's pages, the heap) does
/// not fit on a kernel stack. Without syncers, done here.
pub fn syncAway(o: *Object) Error!void {
    var req: Away = .{ .o = o };
    {
        const held = away_lock.acquire();
        defer away_lock.release(held);
        if (syncers != 0) {
            if (away_tail) |t| t.next = &req else away_head = &req;
            away_tail = &req;
            _ = away_work.wakeOne();
            while (!req.done) req.asker.wait(&away_lock);
            return req.result;
        }
    }
    return cache.sync(o);
}

fn syncer() void {
    while (true) {
        const req = blk: {
            const held = away_lock.acquire();
            defer away_lock.release(held);
            while (away_head == null) away_work.wait(&away_lock);
            const r = away_head.?;
            away_head = r.next;
            if (away_head == null) away_tail = null;
            break :blk r;
        };
        const result = cache.sync(req.o);
        // The request is on the asker's stack: it is left alone once the
        // lock is let go of, when the asker may have returned.
        const held = away_lock.acquire();
        defer away_lock.release(held);
        req.result = result;
        req.done = true;
        _ = req.asker.wakeOne();
    }
}

/// The I/O threads for `cpus` CPUs: two each, at least two and at most
/// eight. Each starts up to eight requests at a time (`MANY`) and waits
/// for none it could start, so a disk sees as many at once as read-ahead
/// and write-back ask for, up to the cache's pool of requests
/// (`core.RUNS`); the threads are for what must be made the waiting way.
pub fn ioThreadsFor(cpus: usize) usize {
    return std.math.clamp(2 * cpus, 2, 8);
}

comptime {
    // The cache's `Ending` is the block layer's (`DeviceBacking`).
    std.debug.assert(@sizeOf(core.Ending) == @sizeOf(blk.Ending) and @offsetOf(core.Ending, "driver") == @offsetOf(blk.Ending, "driver"));
}

/// An I/O thread: requests (`core.Run`) started, or done on a stack of
/// its own where they must be waited for, so that a thread deep in a
/// filesystem never waits for the driver on its own (a path walk, the VFS
/// and a filesystem's structures leave no room for the driver's wait
/// below them).
fn ioThread() void {
    // Where the pages of the requests it has in flight are listed: more
    // than its stack has room for (8 KiB). Without it, one at a time.
    const scratch: ?[]*core.Page = heap.allocator.alloc(*core.Page, MANY * core.MAX_RUN) catch null;
    var runs: [MANY]*core.Run = undefined;
    while (true) {
        var n: usize = 0;
        {
            const held = cache.env.lock();
            defer cache.env.unlock(held);
            while (cache.env.io_head == null) cache.env.io_work.wait(&cache.env.spin);
            // What is waiting, as far as it goes together: a flush is
            // made alone, after what was asked for before it.
            const most: usize = if (scratch == null) 1 else MANY;
            while (n < most) {
                const r = cache.env.io_head orelse break;
                if (r.kind == .flush and n != 0) break;
                cache.env.io_head = r.next;
                if (cache.env.io_head == null) cache.env.io_tail = null;
                runs[n] = r;
                n += 1;
                if (r.kind == .flush) break;
            }
        }
        // A flush, or without room to list pages: the waiting way.
        if (runs[0].kind == .flush or scratch == null) cache.perform(runs[0]) else cache.performMany(runs[0..n], scratch.?);
    }
}

/// The requests one I/O thread has in flight at most.
const MANY = core.Cache(Env).MANY;

/// The longest the thread sleeps between passes while anything is dirty,
/// whatever `period_ticks` says (30 s): the timer cannot be armed
/// arbitrarily far ahead, and a pass that finds nothing due is cheap.
const MAX_PERIOD = 30 * timer.HZ;

fn worker() void {
    while (true) {
        {
            const held = cache.env.lock();
            defer cache.env.unlock(held);
            while (!cache.env.kicked and cache.dirtyNow() == 0) cache.env.worker.wait(&cache.env.spin);
            if (!cache.env.kicked) _ = cache.env.worker.waitTimeout(&cache.env.spin, std.math.clamp(cache.limits.period_ticks, 1, MAX_PERIOD));
            cache.env.kicked = false;
        }
        _ = cache.writebackPass();
        _ = cache.trim();
        _ = passes.fetchAdd(1, .monotonic);
    }
}

/// The object of the block device `dev`, made on its first use. Null if
/// its blocks are larger than a page or every slot is taken.
pub fn openDevice(dev: *const blk.Device) ?*Object {
    if (!ready or !DeviceBacking.fits(dev)) return null;
    const held = cache.env.lock();
    defer cache.env.unlock(held);
    var free: ?*Slot = null;
    for (&slots) |*s| {
        if (s.used and s.dev.dev == dev) return &s.obj;
        if (!s.used and free == null) free = s;
    }
    const s = free orelse return null;
    s.* = .{ .used = true, .dev = .{ .dev = dev } };
    s.obj = .{ .backing = s.dev.backing(), .volume = &s.volume, .readahead = &s.readahead };
    return &s.obj;
}

/// Throw away the pages of a device's object, dirty ones too, and forget
/// it: for a device that is going away.
pub fn closeDevice(o: *Object) void {
    cache.discard(o);
    const held = cache.env.lock();
    defer cache.env.unlock(held);
    const s: *Slot = @fieldParentPtr("obj", o);
    s.used = false;
}

/// The counts of writes and flushes that failed on `o`'s device.
pub fn volumeOf(o: *const Object) core.Volume {
    const held = cache.env.lock();
    defer cache.env.unlock(held);
    return o.volume.*;
}

/// Read `buf.len` bytes of `o` from `offset` through the cache.
pub inline fn read(o: *Object, offset: u64, buf: []u8) Error!usize {
    return cache.read(o, offset, buf);
}

/// `read` into user memory at `addr`, straight from the cache's pages;
/// stops at a page of it that is not there to be written without a fault
/// (`Cache.readUser`). On the thread of the process the address is of.
pub fn readUser(o: *Object, offset: u64, addr: u64, len: usize) Error!core.UserRead {
    return cache.readUser(o, offset, addr, len);
}

/// The read-ahead of `read`, without the read (`Cache.ahead`).
pub inline fn ahead(o: *Object, offset: u64, len: usize) void {
    cache.ahead(o, offset, len);
}

/// `read` that says nothing about what is read next, and reads nothing
/// ahead (`Cache.readPlain`).
pub inline fn readPlain(o: *Object, offset: u64, buf: []u8) Error!usize {
    return cache.readPlain(o, offset, buf);
}

/// Have pages `first .. first + n` of `o` read by requests nobody waits
/// for (`Cache.prefetch`).
pub fn prefetch(o: *Object, first: u64, n: u64) void {
    cache.prefetch(o, first, n);
}

/// `read` within one page, only from memory: false if the page is not in
/// the cache (`pagecache_core.Cache.readCached`).
pub fn readCached(o: *Object, offset: u64, buf: []u8) bool {
    return cache.readCached(o, offset, buf);
}

/// Write `data` to `o` at `offset` through the cache: dirty pages, written
/// back later (or now, by a writer held at the hard threshold).
pub fn write(o: *Object, offset: u64, data: []const u8) Error!usize {
    return cache.write(o, offset, data);
}

/// `fsync` for `o`: on the medium when it returns without an error.
pub fn sync(o: *Object) Error!void {
    return cache.sync(o);
}

/// `sync`, its writes with Force Unit Access where the device has it, and
/// a flush only for what was written back without it
/// (`pagecache_core.Cache.syncDurable`).
pub fn syncDurable(o: *Object) Error!void {
    return cache.syncDurable(o);
}

/// Make `o` `size` bytes in the cache (`pagecache_core.Cache.truncate`).
pub fn truncate(o: *Object, size: u64) void {
    cache.truncate(o, size);
}

pub const MapError = Cache.MapError;
pub const Pinned = Cache.Pinned;
pub const MAX_PINNED = Cache.MAX_PINNED;

/// `pagecache_core.Cache.mapPage`: a page of a file's object for a
/// page-table entry, one more owner of it; null if it is to be read first.
pub fn mapPage(o: *Object, index: u64, writing: bool) MapError!?u64 {
    return cache.mapPage(o, index, writing);
}

/// `pagecache_core.Cache.markMappedWrite`.
pub fn markMappedWrite(o: *Object, index: u64, page: u64) error{PastEnd}!void {
    return cache.markMappedWrite(o, index, page);
}

/// `pagecache_core.Cache.fill`: sleeps.
pub fn fill(o: *Object, index: u64) Error!void {
    return cache.fill(o, index);
}

/// `pagecache_core.Cache.copyIn` and `unpinAll`.
pub fn copyIn(o: *Object, offset: u64, data: []const u8, out: *Pinned) Error!void {
    return cache.copyIn(o, offset, data, out);
}

/// `pagecache_core.Cache.copyInDirty`: a file's `write`, into its pages
/// only, made written by `markWritten` once the file's size is set.
pub fn copyInDirty(o: *Object, offset: u64, data: []const u8, out: *Pinned) Error!void {
    return cache.copyInDirty(o, offset, data, out);
}

/// `pagecache_core.Cache.markWritten`.
pub fn markWritten(offset: u64, len: u64, p: *const Pinned) usize {
    return cache.markWritten(offset, len, p);
}

/// `pagecache_core.Cache.pinUnwritten`.
pub fn pinUnwritten(o: *Object, from: u64, to: u64, skip: u64, out: *Pinned) void {
    cache.pinUnwritten(o, from, to, skip, out);
}

/// The bytes of a page pinned.
pub fn bytesOf(e: *const core.Entry) *core.Page {
    return cache.bytesOf(e);
}

/// Let go of the pages `copyIn` pinned.
pub fn unpinAll(p: *Pinned) void {
    cache.unpinAll(p);
}

/// `pagecache_core.Cache.zeroTail`.
pub fn zeroTail(o: *Object, from: u64) void {
    cache.zeroTail(o, from);
}

/// Throw away every page of `o`, dirty ones too: an object going away.
pub fn discard(o: *Object) void {
    cache.discard(o);
}

/// `pagecache_core.Cache.ungroup`.
pub fn ungroup(o: *Object) void {
    cache.ungroup(o);
}

/// Whether a `sync` of `o` would fail now (its sticky error).
pub fn hasError(o: *const Object) bool {
    const held = cache.env.lock();
    defer cache.env.unlock(held);
    return o.hasError();
}

/// How many pages of `o` have been asked of its backing, ever
/// (`Object.asked`: counted when each read starts).
pub fn askedOf(o: *const Object) u64 {
    const held = cache.env.lock();
    defer cache.env.unlock(held);
    return o.asked;
}

/// How many pages of `o` have been dropped to make room, ever
/// (`Object.evicted`).
pub fn evictedOf(o: *const Object) u64 {
    const held = cache.env.lock();
    defer cache.env.unlock(held);
    return o.evicted;
}

/// How many pages of `o` the cache holds now. For tests that count an
/// object's own pages rather than every object's (`stats().pages`).
pub fn pagesOf(o: *const Object) usize {
    const held = cache.env.lock();
    defer cache.env.unlock(held);
    return o.entries.len;
}

/// How many write-backs of `o` have failed, ever: a sequence a holder
/// samples, to tell an error that came after it looked (`Object.errors`).
/// Without the cache's lock: every `close` of a file asks (`myfsfs.flush`).
pub fn errorCount(o: *const Object) u64 {
    return @atomicLoad(u64, &o.errors, .acquire);
}

/// `sync(2)`: every object written back and flushed. False if any of
/// them has an error.
pub fn syncAll() bool {
    if (!ready) return true;
    var ok = true;
    for (&slots) |*s| {
        const o = blk: {
            const held = cache.env.lock();
            defer cache.env.unlock(held);
            if (!s.used) continue;
            break :blk &s.obj;
        };
        cache.sync(o) catch {
            ok = false;
        };
    }
    return ok;
}

/// Write back everything that can be, and drop every clean page: what a
/// test does when it is done with the cache, so the kernel's memory is as
/// it was. Pages that cannot be dropped (failed, or a device's that is
/// still in use) stay; returns how many pages the cache still holds.
pub fn dropAll() usize {
    _ = syncAll();
    _ = cache.dropClean();
    return stats().pages;
}

/// Drop the clean pages `first` to `first + count - 1` of `o` that nobody
/// is using (`Cache.forget`); returns how many.
pub fn forget(o: *Object, first: u64, count: u64) usize {
    return cache.forget(o, first, count);
}

/// Drop the clean pages nobody is using; returns how many.
pub fn dropClean() usize {
    return cache.dropClean();
}

/// The cache's counts, for `/proc/meminfo` and the tests (zeroes before
/// `init`).
pub fn stats() Counts {
    if (!ready) return .{};
    return cache.stats();
}

/// The state of `o`'s page `index` in the cache, or null if it is not there.
pub fn stateOf(o: *const Object, index: u64) ?State {
    return cache.stateOf(o, index);
}

/// The limits now; tests change them with `setLimits` and put them back.
pub fn limits() Limits {
    const held = cache.env.lock();
    defer cache.env.unlock(held);
    return cache.limits;
}

/// New limits; the write-back thread is woken to go by them.
pub fn setLimits(l: Limits) void {
    const held = cache.env.lock();
    defer cache.env.unlock(held);
    cache.limits = l;
    _ = cache.env.worker.wakeAll();
}

/// The thresholds now, in pages.
pub fn thresholds() struct { background: usize, hard: usize } {
    const held = cache.env.lock();
    defer cache.env.unlock(held);
    return .{ .background = cache.backgroundLimit(), .hard = cache.hardLimit() };
}

/// What `/proc/meminfo` says of the cache, in pages: block devices'
/// (Linux's `Buffers`) and files' own (`Cached`, `filemap.zig`).
pub fn meminfo() struct { buffers: usize, cached: usize, dirty: usize, writeback: usize, reclaimable: usize } {
    const c = stats();
    return .{ .buffers = c.pages - c.file_pages, .cached = c.file_pages, .dirty = c.dirty + c.failed, .writeback = c.writeback, .reclaimable = c.clean };
}
