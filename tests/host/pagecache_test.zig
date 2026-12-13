//! Host tests for the page cache's core (`src/kernel/pagecache_core.zig`):
//! its states, what may be dropped, write-back by age, by threshold and by
//! `sync`, the errors that stick, and its accounting; then seeded random
//! sequences of reads, writes, truncations, write-backs, failures and
//! memory pressure against a simple model, with the rules checked after
//! every step.

const std = @import("std");
const pc = @import("pagecache");
const block = @import("block");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

/// The C library's, from compiler-rt here: built optimized whatever the
/// tests are built as.
extern fn memcmp(a: [*]const u8, b: [*]const u8, n: usize) c_int;

/// Whether `a` and `b` are the same bytes. By `memcmp`, not
/// `std.mem.eql`: the random runs compare every page of every object with
/// the model after each of their 120 000 steps, and in a Debug build made
/// by LLVM (the one coverage runs) `std.mem.eql` took 90 % of the three
/// runs' 3 minutes 22 seconds; 62 seconds in the other Debug build
/// (measured 2026-12-07, and on CI's machines the coverage job went from
/// 4 minutes to over 20 by the machine it got).
fn sameBytes(a: []const u8, b: []const u8) bool {
    return a.len == b.len and memcmp(a.ptr, b.ptr, a.len) == 0;
}

/// `std.testing.expectEqualSlices`, asked only when the bytes differ
/// (`sameBytes`): it is the one that says where.
fn expectEqualSlices(comptime T: type, want: []const T, got: []const T) !void {
    if (T == u8 and sameBytes(want, got)) return;
    return std.testing.expectEqualSlices(T, want, got);
}

const PAGE = pc.PAGE_SIZE;

/// The environment: no lock (one thread), pages from the testing
/// allocator, a clock the test moves, free memory the test sets.
const Env = struct {
    pages: usize = 0,
    entries: usize = 0,
    locked: bool = false,
    now_ticks: u64 = 0,
    free_memory: usize = 1 << 20,
    kicks: usize = 0,
    notes: usize = 0,
    /// Fail every allocation of a page after this many more.
    alloc_left: ?usize = null,
    /// Pages a mapping holds, and how many times.
    mapped: [8]struct { page: u64, n: u32 } = @splat(.{ .page = 0, .n = 0 }),
    /// Requests are left for "I/O threads" (`queue`) instead of done at
    /// once; a wait does them (all, or with `wait_does_one` the oldest
    /// only), as the threads would while the waiter sleeps.
    io_threads: bool = false,
    wait_does_one: bool = false,
    queue: [pc.RUNS]*pc.Run = undefined,
    queued: usize = 0,
    most_queued: usize = 0,
    /// Waits, and waits that found nothing to do (a waiter that would
    /// sleep for ever).
    waits: usize = 0,
    /// Times the cache's lock was taken.
    locks: usize = 0,
    /// "User memory" for `readUser` (`copyToUser`): `user` at the made-up
    /// address `USER_BASE`, of which the page `user_fault` (a page number
    /// from `USER_BASE`) faults: a copy touching it fails, having written
    /// what came before it on that copy (as `rep movsb` would).
    user: []u8 = &.{},
    user_fault: ?u64 = null,
    user_copies: usize = 0,
    /// Times a chain's lock was taken (`lockIndex`), and whether one is held.
    index_locks: usize = 0,
    index_locked: bool = false,
    pub const IndexHeld = void;
    pub fn lockIndex(e: *Env, _: usize) void {
        std.debug.assert(!e.index_locked);
        e.index_locked = true;
        e.index_locks += 1;
    }
    pub fn unlockIndex(e: *Env, _: usize, _: void) void {
        std.debug.assert(e.index_locked);
        e.index_locked = false;
    }

    pub const Held = void;

    pub fn submit(e: *Env, run: *pc.Run) bool {
        std.debug.assert(e.locked);
        if (!e.io_threads) return false;
        e.queue[e.queued] = run;
        e.queued += 1;
        e.most_queued = @max(e.most_queued, e.queued);
        return true;
    }

    /// Do the oldest request waiting, as an I/O thread does (without the
    /// lock); false if there is none.
    fn doOne(e: *Env) bool {
        std.debug.assert(!e.locked);
        if (e.queued == 0) return false;
        const run = e.queue[0];
        std.mem.copyForwards(*pc.Run, e.queue[0 .. e.queued - 1], e.queue[1..e.queued]);
        e.queued -= 1;
        cacheOf(e).perform(run);
        return true;
    }

    /// Do every request waiting.
    fn drain(e: *Env) void {
        while (e.doOne()) {}
    }

    pub fn lock(e: *Env) void {
        std.debug.assert(!e.locked);
        e.locked = true;
        e.locks += 1;
    }
    pub fn unlock(e: *Env, _: void) void {
        std.debug.assert(e.locked);
        e.locked = false;
    }
    pub fn wait(e: *Env) void {
        // One thread waits only for requests it left to the I/O threads.
        std.debug.assert(e.locked);
        e.waits += 1;
        e.locked = false;
        defer e.locked = true;
        if (e.wait_does_one) {
            if (!e.doOne()) @panic("a wait with no request to wait for");
        } else {
            if (e.queued == 0) @panic("a wait with no request to wait for");
            e.drain();
        }
    }
    pub fn wake(_: *Env) void {}
    pub fn kick(e: *Env) void {
        std.debug.assert(e.locked);
        e.kicks += 1;
    }
    pub fn noteDirty(e: *Env) void {
        e.notes += 1;
    }
    pub fn allocPage(e: *Env) ?u64 {
        std.debug.assert(e.locked);
        if (e.alloc_left) |*left| {
            if (left.* == 0) return null;
            left.* -= 1;
        }
        const p = std.testing.allocator.create(pc.Page) catch return null;
        @memset(p, 0xA5); // whatever was there before
        e.pages += 1;
        return @intFromPtr(p);
    }
    pub fn freePage(e: *Env, page: u64) void {
        // The cache never lets go of a page a mapping has (it is never
        // dropped; a caller cutting an object short takes its entries
        // out first, `filemap.shrink`).
        std.debug.assert(!e.isMapped(page));
        const p: *pc.Page = @ptrFromInt(page);
        @memset(p, 0xDF);
        std.testing.allocator.destroy(p);
        e.pages -= 1;
    }
    pub fn share(e: *Env, page: u64) bool {
        for (&e.mapped) |*m| if (m.page == page and m.n != 0) {
            m.n += 1;
            return true;
        };
        for (&e.mapped) |*m| if (m.n == 0) {
            m.* = .{ .page = page, .n = 1 };
            return true;
        };
        return false;
    }
    pub fn isMapped(e: *Env, page: u64) bool {
        for (e.mapped) |m| if (m.page == page and m.n != 0) return true;
        return false;
    }
    /// A mapping lets go of a page (an entry unmapped).
    fn unshare(e: *Env, page: u64) void {
        for (&e.mapped) |*m| if (m.page == page and m.n != 0) {
            m.n -= 1;
            return;
        };
        unreachable;
    }
    pub fn bytes(_: *Env, page: u64) *pc.Page {
        return @ptrFromInt(page);
    }
    pub fn allocEntry(e: *Env) ?*pc.Entry {
        const x = std.testing.allocator.create(pc.Entry) catch return null;
        e.entries += 1;
        return x;
    }
    pub fn freeEntry(e: *Env, x: *pc.Entry) void {
        std.testing.allocator.destroy(x);
        e.entries -= 1;
    }
    pub fn freeMemory(e: *Env) usize {
        return e.free_memory;
    }
    pub fn now(e: *Env) u64 {
        return e.now_ticks;
    }

    const USER_BASE: u64 = 0x40_0000;
    pub fn copyToUser(e: *Env, addr: u64, src: []const u8) bool {
        e.user_copies += 1;
        const at: usize = @intCast(addr - USER_BASE);
        std.debug.assert(at + src.len <= e.user.len);
        if (e.user_fault) |page| {
            const bad: usize = @intCast(page * PAGE);
            if (at < bad + PAGE and at + src.len > bad) {
                if (bad > at) @memcpy(e.user[at..bad], src[0 .. bad - at]);
                return false;
            }
        }
        @memcpy(e.user[at..][0..src.len], src);
        return true;
    }
};

const Cache = pc.Cache(Env);

fn cacheOf(e: *Env) *Cache {
    return @fieldParentPtr("env", e);
}

const MAX_OBJECT_PAGES = 20; // (more than a run of the index: `pc.RUN_PAGES`)

/// An object kept in memory that records what it was asked and fails on
/// command: the medium the cache writes to.
const Fake = struct {
    medium: [MAX_OBJECT_PAGES * PAGE]u8 = @splat(0),
    size: u64,
    fail_reads: bool = false,
    fail_writes: bool = false,
    fail_flush: bool = false,
    /// Fail writes of this page only.
    bad_page: ?u64 = null,
    reads: usize = 0,
    writes: usize = 0,
    flushes: usize = 0,
    /// The pages whose writes failed, since the test last looked.
    failed_now: [MAX_OBJECT_PAGES]u32 = @splat(0),
    /// Order of events: a write after the last flush is not on the medium.
    events: u64 = 0,
    last_write: u64 = 0,
    last_flush: u64 = 0,

    /// Requests of many pages (`read_pages`, `write_pages`), and the most
    /// pages one had.
    read_requests: usize = 0,
    write_requests: usize = 0,
    largest: usize = 0,

    const ops: pc.Backing.Ops = .{ .read_page = readPage, .write_page = writePage, .flush = flush, .size = sizeOf };
    /// Read and written in runs, as a block device is.
    const run_ops: pc.Backing.Ops = .{ .read_page = readPage, .write_page = writePage, .flush = flush, .size = sizeOf, .read_pages = readPages, .write_pages = writePages };

    fn backing(f: *Fake) pc.Backing {
        return .{ .ctx = f, .ops = &ops };
    }

    fn runBacking(f: *Fake) pc.Backing {
        return .{ .ctx = f, .ops = &run_ops };
    }

    fn readPages(ctx: *anyopaque, first: u64, pages: []const *pc.Page) block.Error!void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.read_requests += 1;
        f.largest = @max(f.largest, pages.len);
        if (f.fail_reads) return error.Io;
        for (pages, 0..) |p, i| {
            const at = (first + i) * PAGE;
            const n: usize = if (at >= f.size) 0 else @intCast(@min(PAGE, f.size - at));
            @memcpy(p[0..n], f.medium[@intCast(at)..][0..n]);
            @memset(p[n..], 0);
        }
    }

    /// As far as the first page that fails, then the error: the pages
    /// before it landed (a request is not atomic). The cache tries a
    /// request of several pages that failed again a page at a time, so the
    /// pages that failed are counted there; a request of one is that page.
    fn writePages(ctx: *anyopaque, first: u64, pages: []const *const pc.Page) block.Error!void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.write_requests += 1;
        f.largest = @max(f.largest, pages.len);
        f.events += 1;
        for (pages, 0..) |p, i| {
            const index = first + i;
            if (f.fail_writes or f.bad_page == index) {
                if (pages.len == 1) f.failed_now[@intCast(index)] += 1;
                return error.Io;
            }
            const at = index * PAGE;
            std.debug.assert(at < f.size);
            const n: usize = @intCast(@min(PAGE, f.size - at));
            @memcpy(f.medium[@intCast(at)..][0..n], p[0..n]);
        }
        f.last_write = f.events;
    }

    fn readPage(ctx: *anyopaque, index: u64, page: *pc.Page) block.Error!void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.reads += 1;
        if (f.fail_reads) return error.Io;
        const at = index * PAGE;
        const n: usize = if (at >= f.size) 0 else @intCast(@min(PAGE, f.size - at));
        @memcpy(page[0..n], f.medium[@intCast(at)..][0..n]);
        @memset(page[n..], 0);
    }

    fn writePage(ctx: *anyopaque, index: u64, page: *const pc.Page) block.Error!void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.writes += 1;
        f.events += 1;
        if (f.fail_writes or f.bad_page == index) {
            f.failed_now[@intCast(index)] += 1;
            return error.Io;
        }
        f.last_write = f.events;
        const at = index * PAGE;
        std.debug.assert(at < f.size); // only pages inside the object
        const n: usize = @intCast(@min(PAGE, f.size - at));
        @memcpy(f.medium[@intCast(at)..][0..n], page[0..n]);
    }

    fn flush(ctx: *anyopaque) block.Error!void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.flushes += 1;
        f.events += 1;
        if (f.fail_flush) return error.Io;
        f.last_flush = f.events;
    }

    fn sizeOf(ctx: *anyopaque) u64 {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        return f.size;
    }

    /// Everything written is flushed.
    fn flushed(f: *const Fake) bool {
        return f.last_write < f.last_flush or f.last_write == 0;
    }
};

var buckets: [64]?*pc.Entry = undefined;

fn newCache(limits: pc.Limits) Cache {
    return Cache.init(.{}, &buckets, limits);
}

fn pattern(buf: []u8, seed: u8) void {
    for (buf, 0..) |*b, i| b.* = seed +% @as(u8, @truncate(i *% 31 +% i / 251));
}

test "a page is read from its object once and then comes from memory" {
    var c = newCache(.{ .max_pages = 8 });
    var f: Fake = .{ .size = 3 * PAGE };
    pattern(&f.medium, 1);
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol };
    var buf: [PAGE + 100]u8 = undefined;
    try expectEqual(buf.len, try c.read(&o, PAGE - 50, &buf));
    try expectEqualSlices(u8, f.medium[PAGE - 50 ..][0..buf.len], &buf);
    try expectEqual(3, f.reads);
    try expectEqual(buf.len, try c.read(&o, PAGE - 50, &buf));
    try expectEqual(3, f.reads);
    try expectEqual(pc.State.clean, c.stateOf(&o, 0).?);
    // Past the end: nothing; across it: what there is.
    try expectEqual(0, try c.read(&o, 3 * PAGE, &buf));
    try expectEqual(10, try c.read(&o, 3 * PAGE - 10, &buf));
    try expect(c.consistent());
    c.discard(&o);
    try expectEqual(0, c.env.pages);
    try expectEqual(0, c.env.entries);
}

test "a read of cached pages takes no lock of the cache's, only its chains'; a page read so has its second chance before it is dropped" {
    var c = newCache(.{ .max_pages = 8 });
    var f: Fake = .{ .size = 8 * PAGE };
    pattern(&f.medium, 4);
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol };
    var buf: [8 * PAGE]u8 = undefined;
    try expectEqual(buf.len, try c.read(&o, 0, &buf));
    try expectEqual(8, f.reads);
    // All of it again: a chain's lock a page (a kernel's buffer), the cache's never.
    const locks = c.env.locks;
    const chains = c.env.index_locks;
    @memset(&buf, 0);
    try expectEqual(buf.len, try c.read(&o, 0, &buf));
    try expectEqualSlices(u8, f.medium[0..buf.len], &buf);
    try expectEqual(locks, c.env.locks);
    try expectEqual(chains + 8, c.env.index_locks);
    try expectEqual(8, f.reads);
    var one: [10]u8 = undefined;
    try expect(c.readCached(&o, 3 * PAGE + 5, &one));
    try expectEqual(locks, c.env.locks);
    // Each page was read again: marked, and moved to the end of the clean
    // list when looked at; so the room made for a ninth (the cache holds
    // eight) goes past all eight to
    // the oldest once more, page 0 (its mark gone now).
    for (0..8) |i| try expect(c.find(&o, i).?.referenced);
    var f2: Fake = .{ .size = PAGE };
    var o2: pc.Object = .{ .backing = f2.backing(), .volume = &vol };
    _ = try c.read(&o2, 0, buf[0..PAGE]);
    try expectEqual(null, c.stateOf(&o, 0));
    for (1..8) |i| try expectEqual(pc.State.clean, c.stateOf(&o, i).?);
    // Nobody holds a pin, and none is lost.
    for (1..8) |i| try expectEqual(0, c.find(&o, i).?.pins);
    try expect(c.consistent());
    c.discard(&o);
    c.discard(&o2);
    try expectEqual(0, c.env.pages);
}

test "readUser copies the cache's pages straight into user memory, a copy a page; a page that would fault stops it, and the rest is read again from there" {
    var c = newCache(.{ .max_pages = 8 });
    var f: Fake = .{ .size = 6 * PAGE - 300 };
    pattern(&f.medium, 9);
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol };
    var user: [7 * PAGE]u8 = @splat(0);
    c.env.user = &user;
    const base = Env.USER_BASE;
    // From the middle of a page into a buffer that is not aligned either:
    // every byte where it belongs, a copy for each page of the file, the
    // pages read once.
    var r = try c.readUser(&o, 100, base + 50, 5 * PAGE);
    try expectEqual(pc.UserRead{ .n = 5 * PAGE }, r);
    try expectEqualSlices(u8, f.medium[100..][0 .. 5 * PAGE], user[50..][0 .. 5 * PAGE]);
    try expectEqual(6, c.env.user_copies);
    try expectEqual(6, f.reads);
    // Again, cached: no lock of the cache's, the run's lock once.
    @memset(&user, 0);
    const locks = c.env.locks;
    const chains = c.env.index_locks;
    r = try c.readUser(&o, 100, base + 50, 5 * PAGE);
    try expectEqual(pc.UserRead{ .n = 5 * PAGE }, r);
    try expectEqualSlices(u8, f.medium[100..][0 .. 5 * PAGE], user[50..][0 .. 5 * PAGE]);
    try expectEqual(locks, c.env.locks);
    try expectEqual(chains + 1, c.env.index_locks);
    // As far as the file goes; past it, nothing.
    try expectEqual(pc.UserRead{ .n = 300 }, try c.readUser(&o, f.size - 300, base, PAGE));
    try expectEqual(pc.UserRead{ .n = 0 }, try c.readUser(&o, f.size, base, PAGE));
    // User page 2 faults: the copy stops before the file's page that
    // reaches it, having read every whole page before; the bytes it did
    // write are rewritten when the caller reads on from `n`.
    c.env.user_fault = 2;
    @memset(&user, 0);
    r = try c.readUser(&o, 0, base + 100, 5 * PAGE);
    try expectEqual(pc.UserRead{ .n = PAGE, .stopped = true }, r);
    try expectEqualSlices(u8, f.medium[0..PAGE], user[100..][0..PAGE]);
    try expectEqual(0, user[2 * PAGE]);
    // The caller brings the page in and reads on from there.
    c.env.user_fault = null;
    r = try c.readUser(&o, r.n, base + 100 + r.n, 4 * PAGE);
    try expectEqual(pc.UserRead{ .n = 4 * PAGE }, r);
    try expectEqualSlices(u8, f.medium[0 .. 5 * PAGE], user[100..][0 .. 5 * PAGE]);
    // At the first byte: nothing read, stopped.
    c.env.user_fault = 0;
    try expectEqual(pc.UserRead{ .n = 0, .stopped = true }, try c.readUser(&o, 0, base, PAGE));
    c.env.user_fault = null;
    // Nobody holds a pin, and none is lost.
    for (0..6) |i| try expectEqual(0, c.find(&o, i).?.pins);
    // An object that cannot be read: the error, if nothing was read; what
    // was read, if something was.
    var bad: Fake = .{ .size = 3 * PAGE };
    var ob: pc.Object = .{ .backing = bad.backing(), .volume = &vol };
    try expectEqual(pc.UserRead{ .n = PAGE }, try c.readUser(&ob, 0, base, PAGE));
    bad.fail_reads = true;
    try expectError(error.Io, c.readUser(&ob, PAGE, base, PAGE));
    try expectEqual(pc.UserRead{ .n = PAGE }, try c.readUser(&ob, 0, base, 3 * PAGE));
    try expect(c.consistent());
    c.discard(&o);
    c.discard(&ob);
    try expectEqual(0, c.env.pages);
    try expectEqual(0, c.env.entries);
}

test "a read into user memory pins a run of them under the run's lock taken once; a page missing in a run is read, and the rest pinned after it" {
    var c = newCache(.{ .max_pages = 20 });
    var f: Fake = .{ .size = 20 * PAGE };
    pattern(&f.medium, 6);
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol };
    var buf: [10 * PAGE]u8 = undefined;
    try expectEqual(buf.len, try c.read(&o, 10 * PAGE, &buf));
    // Pages 10 to 19 again, into user memory: two runs (10 to 15, 16 to
    // 19), two locks.
    c.env.user = &buf;
    var chains = c.env.index_locks;
    const locks = c.env.locks;
    @memset(&buf, 0);
    try expectEqual(pc.UserRead{ .n = buf.len }, try c.readUser(&o, 10 * PAGE, Env.USER_BASE, buf.len));
    try expectEqualSlices(u8, f.medium[10 * PAGE ..][0..buf.len], &buf);
    try expectEqual(chains + 2, c.env.index_locks);
    try expectEqual(locks, c.env.locks);
    // Page 12 gone: 10 and 11 pinned, 12 read under the cache's lock, 13
    // to 15 pinned, then the next run.
    try expectEqual(1, c.forget(&o, 12, 1));
    const reads = f.reads;
    chains = c.env.index_locks;
    @memset(&buf, 0);
    try expectEqual(pc.UserRead{ .n = buf.len }, try c.readUser(&o, 10 * PAGE, Env.USER_BASE, buf.len));
    try expectEqualSlices(u8, f.medium[10 * PAGE ..][0..buf.len], &buf);
    try expectEqual(reads + 1, f.reads);
    try expect(c.env.locks > locks);
    for (10..20) |i| try expectEqual(0, c.find(&o, i).?.pins);
    try expect(c.consistent());
    c.discard(&o);
    try expectEqual(0, c.env.pages);
}

test "a sequence read again with its pages in the cache: the read-ahead table told under an index lock, the cache's lock never taken" {
    var c = newCache(.{ .max_pages = 12 });
    var f: Fake = .{ .size = 12 * PAGE };
    pattern(&f.medium, 3);
    var vol: pc.Volume = .{};
    var ra: pc.Readahead = .{};
    var o: pc.Object = .{ .backing = f.runBacking(), .volume = &vol, .readahead = &ra };
    var buf: [PAGE]u8 = undefined;
    // The first pass reads ahead: requests of many pages.
    for (0..12) |i| _ = try c.read(&o, i * PAGE, &buf);
    try expect(c.counts.readahead_pages != 0);
    const requests = f.read_requests;
    // Again from the start, windows opening as before: no request, no
    // lock of the cache's; the table's and two chains' a window.
    const locks = c.env.locks;
    for (0..12) |i| {
        _ = try c.read(&o, i * PAGE, &buf);
        try expectEqualSlices(u8, f.medium[i * PAGE ..][0..PAGE], &buf);
    }
    try expectEqual(locks, c.env.locks);
    try expectEqual(requests, f.read_requests);
    // A page of a window gone (the last of the first one, pages 2 to 5):
    // that window is read ahead again, under the cache's lock.
    try expectEqual(1, c.forget(&o, 5, 1));
    var again: pc.Readahead = .{};
    o.readahead = &again;
    for (0..2) |i| _ = try c.read(&o, i * PAGE, &buf);
    try expectEqual(requests + 1, f.read_requests);
    try expectEqual(pc.State.clean, c.stateOf(&o, 5).?);
    try expect(c.consistent());
    c.discard(&o);
    try expectEqual(0, c.env.pages);
}

test "pages forgotten: the clean ones of a range go and are read again; a dirty one stays, and nothing written is lost" {
    var c = newCache(.{ .max_pages = 8 });
    var f: Fake = .{ .size = 4 * PAGE };
    pattern(&f.medium, 3);
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol };
    var buf: [4 * PAGE]u8 = undefined;
    try expectEqual(buf.len, try c.read(&o, 0, &buf));
    const reads = f.reads;
    // Page 2 is written (dirty); pages 1 to 3 are to be forgotten: 1 and
    // 3 go, 2 stays with what was written.
    var page: [PAGE]u8 = @splat(0x5A);
    _ = try c.write(&o, 2 * PAGE, &page);
    try expectEqual(2, c.forget(&o, 1, 3));
    try expectEqual(pc.State.clean, c.stateOf(&o, 0).?);
    try expectEqual(@as(?pc.State, null), c.stateOf(&o, 1));
    try expectEqual(pc.State.dirty, c.stateOf(&o, 2).?);
    try expectEqual(@as(?pc.State, null), c.stateOf(&o, 3));
    try expect(c.consistent());
    // Read again: the two forgotten come from the object, the dirty one
    // from memory, with what was written.
    try expectEqual(buf.len, try c.read(&o, 0, &buf));
    try expect(f.reads > reads);
    try expectEqualSlices(u8, f.medium[0 .. 2 * PAGE], buf[0 .. 2 * PAGE]);
    try expectEqualSlices(u8, &page, buf[2 * PAGE ..][0..PAGE]);
    try c.sync(&o);
    try expectEqualSlices(u8, &page, f.medium[2 * PAGE ..][0..PAGE]);
    // Nothing there to forget, and past the end: nothing happens.
    try expectEqual(0, c.forget(&o, 100, 5));
    c.discard(&o);
    try expectEqual(0, c.env.pages);
}

test "a write makes pages dirty; sync writes them back and flushes before it returns" {
    var c = newCache(.{ .max_pages = 8 });
    var f: Fake = .{ .size = 4 * PAGE };
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol };
    var data: [2 * PAGE]u8 = undefined;
    pattern(&data, 7);
    try expectEqual(data.len, try c.write(&o, PAGE, &data)); // two whole pages: nothing read
    try expectEqual(0, f.reads);
    try expectEqual(2, o.dirtyPages());
    try expectEqual(1, c.env.notes);
    try expectEqual(0, f.writes);
    try c.sync(&o);
    try expectEqual(2, f.writes);
    try expectEqual(1, f.flushes);
    try expect(f.flushed());
    try expectEqualSlices(u8, &data, f.medium[PAGE..][0 .. 2 * PAGE]);
    try expectEqual(pc.State.clean, c.stateOf(&o, 1).?);
    // Nothing written since: no write, no flush.
    try c.sync(&o);
    try expectEqual(2, f.writes);
    try expectEqual(1, f.flushes);
    // A part of a page: read first, then dirty.
    try expectEqual(3, try c.write(&o, 3 * PAGE + 5, "abc"));
    try expectEqual(1, f.reads);
    try c.sync(&o);
    try expectEqualSlices(u8, "abc", f.medium[3 * PAGE + 5 ..][0..3]);
    try expectEqual(2, f.flushes);
    // Past the end is refused.
    try expectError(error.OutOfRange, c.write(&o, 4 * PAGE - 1, "xy"));
    c.discard(&o);
    try expect(c.consistent());
}

test "a dirty page is never dropped to make room: it is written back first" {
    var c = newCache(.{ .max_pages = 3 });
    var f: Fake = .{ .size = 8 * PAGE };
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol };
    var held: std.atomic.Value(usize) = .init(0);
    o.pages_group = &held;
    var page: [PAGE]u8 = undefined;
    for (0..8) |i| {
        pattern(&page, @intCast(i));
        _ = try c.write(&o, i * PAGE, &page);
        try expect(c.counts.pages <= 3);
        try expect(c.consistent());
    }
    // Every page is as written, from the cache or the medium.
    for (0..8) |i| {
        pattern(&page, @intCast(i));
        var got: [PAGE]u8 = undefined;
        _ = try c.read(&o, i * PAGE, &got);
        try expectEqualSlices(u8, &page, &got);
    }
    try expect(c.counts.evictions > 0);
    // Counted for the object too, page for page; and its pages held,
    // in its group, until it is discarded.
    try expectEqual(c.counts.evictions, o.evicted);
    try expectEqual(c.counts.pages, held.load(.monotonic));
    c.discard(&o);
    try expectEqual(@as(usize, 0), held.load(.monotonic));
}

test "a failed write-back sticks: every sync fails until the page is rewritten whole" {
    var c = newCache(.{ .max_pages = 8 });
    var f: Fake = .{ .size = 2 * PAGE };
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol };
    var page: [PAGE]u8 = undefined;
    pattern(&page, 3);
    _ = try c.write(&o, 0, &page);
    _ = try c.write(&o, PAGE, &page);
    f.bad_page = 0;
    try expectError(error.Io, c.sync(&o));
    try expectEqual(pc.State.failed, c.stateOf(&o, 0).?);
    try expectEqual(pc.State.clean, c.stateOf(&o, 1).?);
    try expectEqual(1, vol.writeback_errors);
    // The device works again, and still every sync says so; the page is
    // not tried again behind the program's back, nor dropped.
    f.bad_page = null;
    for (0..3) |_| try expectError(error.Io, c.sync(&o));
    try expectEqual(1, f.flushes); // the good page was flushed all the same
    try expectEqual(1, c.dropClean()); // the clean page goes, the failed one stays
    try expectEqual(pc.State.failed, c.stateOf(&o, 0).?);
    _ = c.writebackPass();
    try expectEqual(pc.State.failed, c.stateOf(&o, 0).?);
    // Its data is still there to read.
    var got: [PAGE]u8 = undefined;
    _ = try c.read(&o, 0, &got);
    try expectEqualSlices(u8, &page, &got);
    // Part of it rewritten: still failed.
    _ = try c.write(&o, 10, "x");
    try expectError(error.Io, c.sync(&o));
    // All of it rewritten: an ordinary dirty page, and sync works.
    pattern(&page, 9);
    _ = try c.write(&o, 0, &page);
    try expectEqual(pc.State.dirty, c.stateOf(&o, 0).?);
    try c.sync(&o);
    try expectEqualSlices(u8, &page, f.medium[0..PAGE]);
    c.discard(&o);
}

test "truncation clears the error and retries what is left; a failed flush sticks too" {
    var c = newCache(.{ .max_pages = 8 });
    var f: Fake = .{ .size = 3 * PAGE };
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol };
    var page: [PAGE]u8 = undefined;
    pattern(&page, 5);
    for (0..3) |i| _ = try c.write(&o, i * PAGE, &page);
    f.fail_writes = true;
    try expectError(error.Io, c.sync(&o));
    try expectEqual(3, o.failed);
    f.fail_writes = false;
    f.size = PAGE + 10;
    c.truncate(&o, f.size);
    try expect(!o.hasError());
    try expectEqual(2, o.pages());
    try expectEqual(2, o.dirtyPages()); // retried by the next sync
    try c.sync(&o);
    try expectEqualSlices(u8, page[0..10], f.medium[PAGE..][0..10]);
    // The end of the last page reads as zeroes once it grows again.
    f.size = 2 * PAGE;
    var got: [20]u8 = undefined;
    _ = try c.read(&o, PAGE, &got);
    try expectEqualSlices(u8, page[0..10], got[0..10]);
    try expectEqualSlices(u8, &(@as([10]u8, @splat(0))), got[10..]);
    // A flush that fails: every sync after fails, until truncation.
    _ = try c.write(&o, 0, "q");
    f.fail_flush = true;
    try expectError(error.Io, c.sync(&o));
    f.fail_flush = false;
    try expectError(error.Io, c.sync(&o));
    try expectEqual(1, vol.flush_errors);
    c.truncate(&o, f.size);
    try c.sync(&o);
    c.discard(&o);
    try expectEqual(0, c.env.pages);
}

test "a pass writes back what has expired, and down to the background threshold" {
    var c = newCache(.{ .max_pages = 16, .expire_ticks = 100, .background_pages = 4, .hard_pages = 100 });
    var f: Fake = .{ .size = 10 * PAGE };
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol };
    var page: [PAGE]u8 = undefined;
    pattern(&page, 1);
    _ = try c.write(&o, 0, &page);
    c.env.now_ticks = 50;
    _ = try c.write(&o, PAGE, &page);
    try expectEqual(0, c.writebackPass());
    c.env.now_ticks = 120; // the first has expired, the second not
    try expectEqual(1, c.writebackPass());
    try expectEqual(pc.State.clean, c.stateOf(&o, 0).?);
    try expectEqual(pc.State.dirty, c.stateOf(&o, 1).?);
    // Over the background threshold: the thread is told, and a pass
    // writes back the oldest until it is reached.
    const kicks = c.env.kicks;
    for (2..8) |i| _ = try c.write(&o, i * PAGE, &page);
    try expect(c.env.kicks > kicks);
    try expectEqual(7, c.dirtyNow());
    try expectEqual(3, c.writebackPass());
    try expectEqual(4, c.dirtyNow());
    try expectEqual(pc.State.clean, c.stateOf(&o, 1).?); // the oldest went first
    c.discard(&o);
}

test "a writer at the hard threshold writes back before it goes on" {
    var c = newCache(.{ .max_pages = 32, .background_pages = 2, .hard_pages = 4 });
    var f: Fake = .{ .size = 12 * PAGE };
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol };
    var data: [12 * PAGE]u8 = undefined;
    pattern(&data, 4);
    _ = try c.write(&o, 0, &data);
    try expect(c.dirtyNow() <= 5);
    try expect(c.counts.throttled >= 7);
    try expectEqualSlices(u8, data[0 .. 7 * PAGE], f.medium[0 .. 7 * PAGE]);
    // The thresholds as Linux sets them: 10% and 20% of what could hold pages.
    var d = newCache(.{ .max_pages = 32 });
    d.env.free_memory = 1000;
    try expectEqual(100, d.backgroundLimit());
    try expectEqual(200, d.hardLimit());
    c.discard(&o);
}

test "short of memory, clean pages go first; a cache of failed pages refuses more" {
    var c = newCache(.{ .max_pages = 4, .low_free = 100 });
    var f: Fake = .{ .size = 8 * PAGE };
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol };
    var buf: [3 * PAGE]u8 = undefined;
    _ = try c.read(&o, 0, &buf);
    try expectEqual(3, c.counts.clean);
    c.env.free_memory = 50; // the machine needs its memory
    _ = try c.read(&o, 3 * PAGE, buf[0..10]);
    try expectEqual(1, c.counts.pages);
    try expectEqual(1, c.trim()); // and the thread drops the last one
    try expectEqual(0, c.counts.pages);
    _ = try c.read(&o, 0, &buf);
    c.env.free_memory = 1 << 20;
    // A page cannot be had at all: an error, nothing kept.
    c.env.alloc_left = 0;
    try expectError(error.OutOfMemory, c.read(&o, 7 * PAGE, buf[0..1]));
    c.env.alloc_left = null;
    // Every page failed: nothing can be dropped or written back.
    var page: [PAGE]u8 = @splat(1);
    f.fail_writes = true;
    for (0..4) |i| _ = try c.write(&o, i * PAGE, &page);
    try expectError(error.Io, c.sync(&o));
    try expectEqual(4, c.counts.failed);
    try expectError(error.OutOfMemory, c.write(&o, 5 * PAGE, &page));
    try expect(c.consistent());
    c.discard(&o);
    try expectEqual(0, c.env.pages);
}

test "a read that fails keeps nothing; a read-only object refuses writes" {
    var c = newCache(.{ .max_pages = 4 });
    var f: Fake = .{ .size = PAGE, .fail_reads = true };
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol };
    var buf: [10]u8 = undefined;
    try expectError(error.Io, c.read(&o, 0, &buf));
    try expectError(error.Io, c.write(&o, 0, "x")); // a part of a page must be read first
    try expectEqual(0, c.counts.pages);
    const ro_ops: pc.Backing.Ops = .{ .read_page = Fake.readPage, .size = Fake.sizeOf };
    var r: pc.Object = .{ .backing = .{ .ctx = &f, .ops = &ro_ops }, .volume = &vol };
    try expectError(error.ReadOnly, c.write(&r, 0, "x"));
}

test "a block device as an object: its pages are its blocks, the last one partly" {
    var bytes: [9 * 512 + 3 * 512]u8 = undefined; // 12 blocks: one page and a half
    pattern(&bytes, 2);
    var mem: block.memory.Memory = .{ .bytes = &bytes, .block_size = 512 };
    const dev = mem.device("mem0");
    try expect(pc.DeviceBacking(block.Device).fits(&dev));
    var db: pc.DeviceBacking(block.Device) = .{ .dev = &dev };
    var c = newCache(.{ .max_pages = 4 });
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = db.backing(), .volume = &vol };
    try expectEqual(12 * 512, o.size());
    var got: [12 * 512]u8 = undefined;
    try expectEqual(got.len, try c.read(&o, 0, &got));
    try expectEqualSlices(u8, &bytes, &got);
    var page: [4 * 512]u8 = @splat(0x77); // the whole of the last page
    _ = try c.write(&o, PAGE, &page);
    try expectEqual(pc.State.dirty, c.stateOf(&o, 1).?);
    try c.sync(&o);
    try expectEqualSlices(u8, &page, bytes[PAGE..]);
    c.discard(&o);
    // Blocks larger than a page are not cached.
    var big = dev;
    big.block_size = 8192;
    try expect(!pc.DeviceBacking(block.Device).fits(&big));
}

// Random sequences against a model

const OBJECTS = 3;

/// What the program has been promised, per object: what a read returns,
/// which pages hold a write-back failure not since rewritten, whether a
/// flush failed.
const Model = struct {
    content: [MAX_OBJECT_PAGES * PAGE]u8 = @splat(0),
    failed: [MAX_OBJECT_PAGES]bool = @splat(false),
    flush_failed: bool = false,

    fn hasError(m: *const Model) bool {
        if (m.flush_failed) return true;
        for (m.failed) |f| if (f) return true;
        return false;
    }
};

fn checkAll(c: *Cache, fakes: []Fake, objs: []pc.Object, models: []Model, vols: []pc.Volume, failures: []const u64, flush_failures: []const u64) !void {
    try expect(c.consistent());
    try expect(c.counts.pages <= c.limits.max_pages);
    try expectEqual(c.counts.pages, c.env.pages);
    try expectEqual(c.counts.pages, c.env.entries);
    for (vols, 0..) |v, i| {
        try expectEqual(failures[i], v.writeback_errors);
        try expectEqual(flush_failures[i], v.flush_errors);
    }
    for (fakes, objs, models) |*f, *o, *m| {
        try expect(c.objectConsistent(o));
        try expectEqual(m.hasError(), o.hasError());
        const size: usize = @intCast(f.size);
        for (0..MAX_OBJECT_PAGES) |p| {
            const at = p * PAGE;
            if (at >= size) {
                try expect(c.stateOf(o, p) == null);
                continue;
            }
            const n = @min(PAGE, size - at);
            const state = c.stateOf(o, p);
            // What is written and not on the medium is in the cache and
            // not clean: never dropped, never made clean by a failure.
            if (!sameBytes(f.medium[at..][0..n], m.content[at..][0..n])) {
                const s = state orelse return error.WrittenDataLost;
                try expect(s == .dirty or s == .failed);
            }
            if (m.failed[p]) try expectEqual(pc.State.failed, state.?);
            if (state == .failed) try expect(m.failed[p]);
            // A cached page holds what the program wrote.
            if (state != null and state != .filling) {
                const e = c.find(o, p).?;
                try expectEqualSlices(u8, m.content[at..][0..n], c.env.bytes(e.page)[0..n]);
            }
        }
    }
}

/// How the objects of a random run are read and written: a page at a
/// time; in runs, done at once; in runs left to "I/O threads" (done
/// while someone waits, and now and then between steps), with read-ahead.
const Mode = enum { pages, runs, threads };

fn randomRun(seed: u64, steps: usize, mode: Mode) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var c = newCache(.{
        .max_pages = random.intRangeAtMost(usize, 3, 14),
        .low_free = 64,
        .background_pages = random.intRangeAtMost(usize, 1, 6),
        .hard_pages = random.intRangeAtMost(usize, 4, 10),
        .expire_ticks = 20,
    });
    var fakes: [OBJECTS]Fake = undefined;
    var models: [OBJECTS]Model = @splat(.{});
    // Objects 0 and 1 are on one volume (a mount), 2 on another.
    var vols: [2]pc.Volume = @splat(.{});
    var failures: [2]u64 = @splat(0);
    var flush_failures: [2]u64 = @splat(0);
    var objs: [OBJECTS]pc.Object = undefined;
    var ras: [OBJECTS]pc.Readahead = @splat(.{});
    c.env.io_threads = mode == .threads;
    for (&fakes, &objs, &models, &ras, 0..) |*f, *o, *m, *ra, i| {
        f.* = .{ .size = random.intRangeAtMost(u64, 1, MAX_OBJECT_PAGES * PAGE) };
        random.bytes(f.medium[0..@intCast(f.size)]);
        @memcpy(m.content[0..@intCast(f.size)], f.medium[0..@intCast(f.size)]);
        o.* = .{ .backing = if (mode == .pages) f.backing() else f.runBacking(), .volume = &vols[@min(i, 1)] };
        if (mode == .threads) o.readahead = ra;
    }
    var buf: [3 * PAGE]u8 = undefined;
    var next_read: [OBJECTS]usize = @splat(0);
    defer if (mode == .threads) {
        read_ahead_pages += c.counts.readahead_pages;
    };
    for (0..steps) |_| {
        // The I/O threads get on with what was left to them.
        if (mode == .threads and random.boolean()) _ = c.env.doOne();
        const i = random.uintLessThan(usize, OBJECTS);
        const f = &fakes[i];
        const o = &objs[i];
        const m = &models[i];
        const vol_index = @min(i, 1);
        const size: usize = @intCast(f.size);
        const flushes_before = f.flushes;
        const op = random.uintLessThan(u8, 100);
        errdefer std.debug.print("random run: seed {x}, {t}, operation {d} on object {d}\n", .{ seed, mode, op, i });
        switch (op) {
            0...24 => { // read; with read-ahead, often on from the last read
                const on = mode == .threads and random.uintLessThan(u8, 3) != 0;
                const off = if (on) next_read[i] else random.uintAtMost(usize, size + 10);
                const len = if (on) random.intRangeAtMost(usize, 1, PAGE) else random.uintAtMost(usize, buf.len);
                next_read[i] = if (off + len >= size) 0 else off + len;
                const n = c.read(o, off, buf[0..len]) catch |e| blk: {
                    try expect(e == error.Io and f.fail_reads or e == error.OutOfMemory);
                    break :blk 0;
                };
                const want = if (off >= size) 0 else @min(len, size - off);
                try expect(n <= want);
                if (n != 0) try expectEqualSlices(u8, m.content[off..][0..n], buf[0..n]);
            },
            25...54 => { // a write inside one page
                const page = random.uintLessThan(usize, std.math.divCeil(usize, size, PAGE) catch unreachable);
                const in_page = @min(PAGE, size - page * PAGE);
                const whole = random.boolean();
                const at = if (whole) 0 else random.uintLessThan(usize, in_page);
                const len = if (whole) in_page else random.intRangeAtMost(usize, 1, in_page - at);
                random.bytes(buf[0..len]);
                const off = page * PAGE + at;
                const n = c.write(o, off, buf[0..len]) catch |e| blk: {
                    try expect(e == error.Io or e == error.OutOfMemory);
                    break :blk 0;
                };
                @memcpy(m.content[off..][0..n], buf[0..n]);
                // Failures during it (the writer's own write-backs) first,
                // then the page written whole is no longer failed.
                try noteFailures(&fakes, &models, &failures);
                // (All of the page that is inside the object, however it
                // was chosen.)
                if (n == len and at == 0 and len == in_page) m.failed[page] = false;
                // The writer was held back at the hard threshold.
                try expect(c.dirtyNow() <= c.hardLimit() + 1);
            },
            55...64 => { // sync
                const r = c.sync(o);
                try noteFailures(&fakes, &models, &failures);
                if (f.flushes != flushes_before and f.fail_flush) {
                    m.flush_failed = true;
                    flush_failures[vol_index] += 1;
                }
                if (m.hasError()) {
                    try expectError(error.Io, r);
                } else {
                    try r;
                    // On the medium, and flushed after the last write.
                    try expectEqualSlices(u8, m.content[0..size], f.medium[0..size]);
                    try expect(f.flushed());
                }
            },
            65...74 => { // time passes, the thread makes a pass
                c.env.now_ticks += random.uintAtMost(u64, 30);
                _ = c.writebackPass();
                try noteFailures(&fakes, &models, &failures);
                _ = c.trim();
            },
            75...79 => { // truncate (and maybe grow again)
                const new_size = random.intRangeAtMost(usize, 1, MAX_OBJECT_PAGES * PAGE);
                if (new_size < size) {
                    @memset(f.medium[new_size..size], 0);
                    @memset(m.content[new_size..size], 0);
                }
                f.size = new_size;
                c.truncate(o, new_size);
                m.failed = @splat(false);
                m.flush_failed = false;
                if (new_size > size) {
                    // What a filesystem's grown file holds: zeroes.
                    @memset(f.medium[size..new_size], 0);
                    @memset(m.content[size..new_size], 0);
                }
            },
            80...81 => _ = c.dropClean(),
            // (Whatever the pages' states: only clean ones may go.)
            82...83 => _ = c.forget(o, random.uintLessThan(u64, MAX_OBJECT_PAGES), random.uintAtMost(u64, 4)),
            84...87 => f.fail_writes = random.uintLessThan(u8, 3) == 0,
            88...89 => f.fail_reads = random.uintLessThan(u8, 4) == 0,
            90...91 => f.fail_flush = random.uintLessThan(u8, 3) == 0,
            92...94 => c.env.free_memory = if (random.boolean()) 10 else 1 << 20,
            95...96 => c.env.alloc_left = if (random.uintLessThan(u8, 3) == 0) random.uintAtMost(usize, 2) else null,
            else => f.bad_page = if (random.boolean()) random.uintLessThan(u64, MAX_OBJECT_PAGES) else null,
        }
        try noteFailures(&fakes, &models, &failures);
        try checkAll(&c, &fakes, &objs, &models, &vols, &failures, &flush_failures);
        // Only read-ahead is left behind, and no request is lost.
        try expectEqual(c.env.queued, c.runsInUse());
    }
    for (&objs) |*o| c.discard(o);
    try expectEqual(0, c.env.queued);
    try expectEqual(0, c.runsInUse());
    try expectEqual(0, c.env.pages);
    try expectEqual(0, c.env.entries);
}

/// The pages whose write-backs failed in the last step, into the models
/// and the volumes' counts.
fn noteFailures(fakes: []Fake, models: []Model, failures: []u64) !void {
    for (fakes, models, 0..) |*f, *m, i| {
        for (f.failed_now, 0..) |failed, p| {
            if (failed == 0) continue;
            m.failed[p] = true;
            failures[@min(i, 1)] += failed;
        }
        f.failed_now = @splat(0);
    }
}

test "random sequences keep every rule" {
    var seed: u64 = 0x7061_6765;
    for (0..300) |_| {
        try randomRun(seed, 400, .pages);
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
    }
}

test "random sequences keep every rule with requests of many pages" {
    var seed: u64 = 0x7275_6e73;
    for (0..300) |_| {
        try randomRun(seed, 400, .runs);
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
    }
}

/// Pages the random runs with I/O threads read ahead, all told.
var read_ahead_pages: u64 = 0;

test "random sequences keep every rule with I/O threads and read-ahead" {
    var seed: u64 = 0x7468_7264;
    read_ahead_pages = 0;
    for (0..300) |_| {
        try randomRun(seed, 400, .threads);
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
    }
    try expect(read_ahead_pages > 1000);
}

test "readCached reads only what is in memory, and never the object" {
    var c = newCache(.{ .max_pages = 8 });
    var f: Fake = .{ .size = 3 * PAGE };
    pattern(&f.medium, 2);
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol };
    var buf: [100]u8 = undefined;
    // Not there: nothing read, nothing done.
    try expect(!c.readCached(&o, PAGE + 10, &buf));
    try expectEqual(0, f.reads);
    try expectEqual(@as(?pc.State, null), c.stateOf(&o, 1));
    // Read in once, then from memory only.
    _ = try c.read(&o, PAGE, buf[0..1]);
    try expectEqual(1, f.reads);
    try expect(c.readCached(&o, PAGE + 10, &buf));
    try expectEqualSlices(u8, f.medium[PAGE + 10 ..][0..buf.len], &buf);
    try expectEqual(1, f.reads);
    // Across a page, or past the end: no.
    try expect(!c.readCached(&o, 2 * PAGE - 50, &buf));
    try expect(!c.readCached(&o, 3 * PAGE - 50, &buf));
    try expect(c.consistent());
    c.discard(&o);
    try expectEqual(0, c.env.pages);
}

// A file's pages mapped by programs (`filemap.zig`)

test "a mapped page: shared with the mapping, never dropped while mapped, dirty when written" {
    var c = newCache(.{ .max_pages = 8 });
    var f: Fake = .{ .size = 3 * PAGE + 10 };
    pattern(&f.medium, 5);
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol, .by_writers = false, .is_file = true };
    // Not in the cache: the fault has it read, without its lock, and asks again.
    try expectEqual(@as(?u64, null), try c.mapPage(&o, 1, false));
    try c.fill(&o, 1);
    try expectEqual(1, f.reads);
    const page = (try c.mapPage(&o, 1, false)).?;
    try expect(c.env.isMapped(page));
    try expectEqual(pc.State.clean, c.stateOf(&o, 1).?);
    try expectEqual(1, c.counts.file_pages);
    // Mapped: not dropped, by `dropClean` or to make room.
    try expectEqual(0, c.dropClean());
    try expect(c.counts.mapped_skips > 0);
    try expectEqual(pc.State.clean, c.stateOf(&o, 1).?);
    // The last page, partly inside; past it, nothing.
    try c.fill(&o, 3);
    const last = (try c.mapPage(&o, 3, true)).?;
    try expectEqual(pc.State.dirty, c.stateOf(&o, 3).?);
    try expectError(error.PastEnd, c.mapPage(&o, 4, false));
    // A write through the read-only entry of page 1: dirty from now on.
    try c.markMappedWrite(&o, 1, page);
    try expectEqual(pc.State.dirty, c.stateOf(&o, 1).?);
    try expectError(error.PastEnd, c.markMappedWrite(&o, 1, last)); // not that page's
    // Written back by `sync` (a file's object is not by writers'), as far
    // as the object goes.
    @memset(c.env.bytes(last)[10..], 0x77); // written past the end through the mapping
    try c.sync(&o);
    try expectEqual(pc.State.clean, c.stateOf(&o, 3).?);
    try expectEqual(@as(u8, 5) +% @as(u8, @truncate((3 * PAGE + 10) *% 31 +% (3 * PAGE + 10) / 251)), f.medium[3 * PAGE + 10]); // as it was
    // Unmapped: droppable again.
    c.env.unshare(page);
    c.env.unshare(last);
    try expectEqual(2, c.dropClean());
    try expectEqual(0, c.counts.file_pages);
    try expect(c.consistent());
    c.discard(&o);
    try expectEqual(0, c.env.pages);
}

var hook_cache: ?*Cache = null;
var hook_object: ?*pc.Object = null;
var hook_page: u64 = 0;

/// A write-back that the program writes during: the page is written again
/// through its mapping while it is being written back.
fn writtenDuringWriteBack(ctx: *anyopaque, index: u64, page: *const pc.Page) block.Error!void {
    const f: *Fake = @ptrCast(@alignCast(ctx));
    _ = page;
    f.writes += 1;
    hook_cache.?.markMappedWrite(hook_object.?, index, hook_page) catch unreachable;
}

test "fill reads a page itself: a failed read leaves nothing behind, a run read object still reads in runs" {
    var c = newCache(.{ .max_pages = 8 });
    var f: Fake = .{ .size = 4 * PAGE };
    pattern(&f.medium, 6);
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol, .by_writers = false, .is_file = true };
    // The read fails: an error, and no page of it in the cache.
    f.fail_reads = true;
    try expectError(error.Io, c.fill(&o, 2));
    try expectEqual(1, f.reads);
    try expectEqual(@as(?pc.State, null), c.stateOf(&o, 2));
    try expectEqual(0, c.env.pages);
    try expect(c.consistent());
    // Then it reads: clean, once, unpinned (it can be dropped), the bytes
    // the object's.
    f.fail_reads = false;
    try c.fill(&o, 2);
    try expectEqual(2, f.reads);
    try expectEqual(pc.State.clean, c.stateOf(&o, 2).?);
    try c.fill(&o, 2); // there already: not read again
    try expectEqual(2, f.reads);
    var buf: [PAGE]u8 = undefined;
    try expect(c.readCached(&o, 2 * PAGE, &buf));
    try expectEqualSlices(u8, f.medium[2 * PAGE ..][0..PAGE], &buf);
    try expectEqual(1, c.dropClean());
    try expect(c.consistent());
    // An object read in runs: by a request, as before.
    var d: Fake = .{ .size = 4 * PAGE };
    var r: pc.Object = .{ .backing = d.runBacking(), .volume = &vol };
    try c.fill(&r, 1);
    try expectEqual(1, d.read_requests);
    try expectEqual(pc.State.clean, c.stateOf(&r, 1).?);
    c.discard(&o);
    c.discard(&r);
    try expectEqual(0, c.env.pages);
}

test "a page written through its mapping during its write-back is dirty again after" {
    var c = newCache(.{ .max_pages = 8 });
    var f: Fake = .{ .size = 2 * PAGE };
    const ops: pc.Backing.Ops = .{ .read_page = Fake.readPage, .write_page = writtenDuringWriteBack, .size = Fake.sizeOf };
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = .{ .ctx = &f, .ops = &ops }, .volume = &vol, .by_writers = false, .is_file = true };
    try c.fill(&o, 0);
    hook_page = (try c.mapPage(&o, 0, true)).?;
    hook_cache = &c;
    hook_object = &o;
    defer hook_cache = null;
    // `sync` writes back what was dirty when it began: once.
    try c.sync(&o);
    try expectEqual(1, f.writes);
    try expectEqual(pc.State.dirty, c.stateOf(&o, 0).?);
    c.env.unshare(hook_page);
    c.discard(&o);
}

test "writers do not write back a file's pages, nor wait for them; the thread and sync do" {
    var c = newCache(.{ .max_pages = 4, .background_pages = 1, .hard_pages = 2 });
    var file: Fake = .{ .size = 4 * PAGE };
    var dev: Fake = .{ .size = 8 * PAGE };
    var vol: pc.Volume = .{};
    var fo: pc.Object = .{ .backing = file.backing(), .volume = &vol, .by_writers = false, .is_file = true };
    var o: pc.Object = .{ .backing = dev.backing(), .volume = &vol };
    // Three of the file's pages written through mappings: over the hard
    // threshold, and the cache nearly full.
    var pages: [3]u64 = undefined;
    for (&pages, 0..) |*p, i| {
        try c.fill(&fo, i);
        p.* = (try c.mapPage(&fo, i, true)).?;
    }
    try expectEqual(3, c.dirtyNow());
    // A writer of the device: held at the threshold, it writes back the
    // device's own pages only, and does not wait for the file's.
    var page: [PAGE]u8 = undefined;
    pattern(&page, 9);
    _ = try c.write(&o, 0, &page);
    try expectEqual(0, file.writes);
    // A full cache: room is made by dropping the device's clean page, not by
    // writing a file's back.
    _ = try c.read(&o, 4 * PAGE, page[0..1]);
    try expectEqual(3, c.counts.dirty);
    try expectEqual(0, file.writes);
    // The write-back thread does write them.
    c.env.now_ticks = 1 << 20;
    _ = c.writebackPass();
    try expectEqual(3, file.writes);
    for (pages) |p| c.env.unshare(p);
    c.discard(&fo);
    c.discard(&o);
    try expectEqual(0, c.env.pages);
}

test "copyIn puts a write in the cache's pages as it is, pinned until let go" {
    var c = newCache(.{ .max_pages = 8 });
    var f: Fake = .{ .size = 4 * PAGE };
    pattern(&f.medium, 3);
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol, .by_writers = false, .is_file = true };
    // Page 0 cached and dirty (a mapping wrote it); 1 and 2 not cached.
    try c.fill(&o, 0);
    const p0 = (try c.mapPage(&o, 0, true)).?;
    var data: [PAGE + 200]u8 = undefined;
    pattern(&data, 77);
    var pinned: Cache.Pinned = .{};
    // From the end of page 0 over the whole of page 1 into page 2.
    try c.copyIn(&o, PAGE - 100, data[0 .. PAGE + 200], &pinned);
    try expectEqual(3, pinned.n);
    try expectEqual(2, f.reads); // pages 0 and 2; page 1 is covered whole
    try expectEqual(pc.State.dirty, c.stateOf(&o, 0).?); // as it was
    try expectEqual(pc.State.clean, c.stateOf(&o, 1).?); // new, as the object will be
    try expectEqual(pc.State.clean, c.stateOf(&o, 2).?);
    // Pinned: not dropped.
    try expectEqual(0, c.dropClean());
    var got: [PAGE + 200]u8 = undefined;
    _ = try c.read(&o, PAGE - 100, &got);
    try expectEqualSlices(u8, &data, &got);
    _ = try c.read(&o, 2 * PAGE + 100, got[0..50]);
    try expectEqualSlices(u8, f.medium[2 * PAGE + 100 ..][0..50], got[0..50]); // the rest of page 2 read in
    c.unpinAll(&pinned);
    try expectEqual(2, c.dropClean());
    // `zeroTail`: past a byte, zeroes, within its page.
    c.zeroTail(&o, 50);
    try expectEqual(@as(u8, 0), c.env.bytes(p0)[50]);
    try expectEqual(@as(u8, 0), c.env.bytes(p0)[PAGE - 1]);
    c.env.unshare(p0);
    c.discard(&o);
    try expect(c.consistent());
}

test "copyInDirty and markWritten: a file's write in its pages only, counted as written until written back" {
    var c = newCache(.{ .max_pages = 8 });
    var f: Fake = .{ .size = 4 * PAGE };
    pattern(&f.medium, 3);
    var vol: pc.Volume = .{};
    var group: std.atomic.Value(usize) = .init(0);
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol, .by_writers = false, .is_file = true, .group = &group };
    var data: [PAGE + 200]u8 = undefined;
    pattern(&data, 41);
    var pinned: Cache.Pinned = .{};
    try c.copyInDirty(&o, PAGE - 100, data[0 .. PAGE + 200], &pinned);
    try expectEqual(3, pinned.n);
    // Copied, not yet written: clean, nothing counted, nothing written.
    try expectEqual(pc.State.clean, c.stateOf(&o, 1).?);
    try expectEqual(0, o.unwritten.load(.acquire));
    try expectEqual(3, c.markWritten(PAGE - 100, PAGE + 200, &pinned));
    try expectEqual(pc.State.dirty, c.stateOf(&o, 0).?);
    try expectEqual(pc.State.dirty, c.stateOf(&o, 1).?);
    try expectEqual(pc.State.dirty, c.stateOf(&o, 2).?);
    try expectEqual(3, o.unwritten.load(.acquire));
    try expectEqual(3, group.load(.acquire));
    try expectEqual(0, f.writes);
    // Written again: no page newly written.
    try expectEqual(0, c.markWritten(PAGE - 100, PAGE + 200, &pinned));
    c.unpinAll(&pinned);
    // The written pages of a range but one, lowest first, pinned.
    var below: Cache.Pinned = .{};
    c.pinUnwritten(&o, 0, 3, 2, &below);
    try expectEqual(2, below.n);
    try expectEqual(0, below.entries[0].index);
    try expectEqual(1, below.entries[1].index);
    try expectEqualSlices(u8, data[100..][0..PAGE], c.bytesOf(below.entries[1])[0..PAGE]);
    c.unpinAll(&below);
    // Written back: counted no more, the object has the bytes.
    try c.sync(&o);
    try expectEqual(0, o.unwritten.load(.acquire));
    try expectEqual(0, group.load(.acquire));
    try expectEqualSlices(u8, &data, f.medium[PAGE - 100 ..][0 .. PAGE + 200]);
    c.discard(&o);
    try expect(c.consistent());
}

test "pinUnwritten looks through the object's pages when the range is wider than they are" {
    var c = newCache(.{ .max_pages = 32 });
    var f: Fake = .{ .size = 1 << 30 };
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol, .by_writers = false, .is_file = true };
    var page: [PAGE]u8 = undefined;
    // Twenty pages written far apart, from the top down.
    var k: u64 = 20;
    while (k > 0) : (k -= 1) {
        pattern(&page, @intCast(k));
        var pinned: Cache.Pinned = .{};
        try c.copyInDirty(&o, k * 1000 * PAGE, &page, &pinned);
        _ = c.markWritten(k * 1000 * PAGE, PAGE, &pinned);
        c.unpinAll(&pinned);
    }
    var got: Cache.Pinned = .{};
    c.pinUnwritten(&o, 0, 1 << 18, 20 * 1000, &got);
    // The lowest of them, in order, as many as fit, the one skipped not.
    try expectEqual(Cache.MAX_PINNED, got.n);
    for (got.entries[0..got.n], 1..) |e, i| try expectEqual(i * 1000, e.index);
    c.unpinAll(&got);
    c.discard(&o);
    try expect(c.consistent());
}

// Read-ahead (`Readahead`)

test "read-ahead: a sequence opens windows that grow to the most, ahead of the reader" {
    var ra: pc.Readahead = .{};
    const max = pc.MAX_READ_RUN;
    // The first read: nothing yet (it may be a random one).
    try expectEqual(@as(?pc.Readahead.Window, null), ra.access(100, 1, 10_000, max));
    // The second in a row: a window of four pages after it.
    try expectEqual(pc.Readahead.Window{ .first = 102, .n = 4 }, ra.access(101, 1, 10_000, max).?);
    // Reading on into the window opens the next, after it, larger each
    // time: 8, 16, 32, and then 32.
    var at: u64 = 102;
    var expect_first: u64 = 106;
    for ([_]u64{ 8, 16, 32, 32, 32 }) |size| {
        var opened: ?pc.Readahead.Window = null;
        while (opened == null) : (at += 1) opened = ra.access(at, 1, 10_000, max);
        try expectEqual(pc.Readahead.Window{ .first = expect_first, .n = size }, opened.?);
        expect_first += size;
    }
    // Never past the end.
    var end: pc.Readahead = .{};
    _ = end.access(0, 4, 6, max);
    try expectEqual(pc.Readahead.Window{ .first = 5, .n = 1 }, end.access(4, 1, 6, max).?);
    try expectEqual(@as(?pc.Readahead.Window, null), end.access(5, 1, 6, max));
    try expectEqual(@as(?pc.Readahead.Window, null), end.access(6, 1, 6, max));
    // A large read starts with the largest window.
    var big: pc.Readahead = .{};
    _ = big.access(0, 16, 10_000, max);
    try expectEqual(pc.Readahead.Window{ .first = 32, .n = 32 }, big.access(16, 16, 10_000, max).?);
}

test "read-ahead: random reads read nothing ahead; a page read again says nothing" {
    var ra: pc.Readahead = .{};
    var prng = std.Random.DefaultPrng.init(7);
    var opened: usize = 0;
    for (0..1000) |_| {
        const page = prng.random().uintLessThan(u64, 1 << 30);
        if (ra.access(page, 1, 1 << 31, pc.MAX_READ_RUN) != null) opened += 1;
    }
    try expectEqual(0, opened);
    // Pieces of one page, read one after another: not a sequence.
    var same: pc.Readahead = .{};
    for (0..8) |_| try expectEqual(@as(?pc.Readahead.Window, null), same.access(40, 1, 100, pc.MAX_READ_RUN));
}

test "read-ahead: files read at once on one device are streams of their own" {
    var ra: pc.Readahead = .{};
    const max = pc.MAX_READ_RUN;
    // Two files, page by page in turn, with a block of metadata read
    // between each: both are seen as sequences.
    var windows: [2]usize = @splat(0);
    for (0..40) |k| {
        for ([_]u64{ 1000, 5000 }, 0..) |base, f| {
            if (ra.access(base + k, 1, 10_000, max) != null) windows[f] += 1;
            _ = ra.access(7, 1, 10_000, max);
        }
    }
    try expect(windows[0] >= 3 and windows[1] >= 3);
}

// Requests of many pages (`Run`)

/// A disk in memory read and written in requests of pages, which counts
/// them and fails on command: a block device as the cache sees one.
const RunDisk = struct {
    bytes: []u8,
    fail_reads: bool = false,
    fail_writes: bool = false,
    /// Fail writes that cover this block.
    bad_lba: ?u64 = null,
    read_requests: usize = 0,
    write_requests: usize = 0,
    flushes: usize = 0,
    /// The order of writes and flushes: a write after the last flush is
    /// not known to be on the medium.
    events: u64 = 0,
    last_write: u64 = 0,
    last_flush: u64 = 0,
    /// It writes with Force Unit Access (`Device.hasFua`): such writes, and
    /// the last of them.
    fua: bool = false,
    fua_requests: usize = 0,
    last_fua: u64 = 0,

    const ops: block.device.Ops = .{ .read = read, .write = write, .flush = flush, .read_pages = readPages, .write_pages = writePages };
    const fua_ops: block.device.Ops = .{ .read = read, .write = write, .flush = flush, .read_pages = readPages, .write_pages = writePages, .write_fua = writeFua, .write_pages_fua = writePagesFua };

    fn device(d: *RunDisk) block.Device {
        return .{ .name = "runs", .block_size = 512, .blocks = d.bytes.len / 512, .ctx = d, .ops = if (d.fua) &fua_ops else &ops };
    }

    fn writeFua(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) block.Error!void {
        const d = of(ctx);
        try write(ctx, lba, count, data);
        d.fua_requests += 1;
        d.last_fua = d.events;
    }

    fn writePagesFua(ctx: *anyopaque, lba: u64, count: u32, pages: []const *const block.device.Page) block.Error!void {
        const d = of(ctx);
        try writePages(ctx, lba, count, pages);
        d.write_requests -= 1; // counted as one with Force Unit Access
        d.fua_requests += 1;
        d.last_fua = d.events;
    }

    fn of(ctx: *anyopaque) *RunDisk {
        return @ptrCast(@alignCast(ctx));
    }

    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) block.Error!void {
        const d = of(ctx);
        if (d.fail_reads) return error.Io;
        @memcpy(buf, d.bytes[@intCast(lba * 512)..][0 .. @as(usize, count) * 512]);
    }

    fn write(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) block.Error!void {
        const d = of(ctx);
        d.events += 1;
        if (d.fail_writes) return error.Io;
        if (d.bad_lba) |bad| if (bad >= lba and bad < lba + count) return error.Io;
        @memcpy(d.bytes[@intCast(lba * 512)..][0 .. @as(usize, count) * 512], data);
        d.last_write = d.events;
    }

    fn readPages(ctx: *anyopaque, lba: u64, count: u32, pages: []const *block.device.Page) block.Error!void {
        const d = of(ctx);
        d.read_requests += 1;
        for (pages, 0..) |p, i| {
            const k: usize = @min(8, count - i * 8);
            try read(ctx, lba + i * 8, @intCast(k), p[0 .. k * 512]);
        }
    }

    fn writePages(ctx: *anyopaque, lba: u64, count: u32, pages: []const *const block.device.Page) block.Error!void {
        const d = of(ctx);
        d.write_requests += 1;
        for (pages, 0..) |p, i| {
            const k: usize = @min(8, count - i * 8);
            try write(ctx, lba + i * 8, @intCast(k), p[0 .. k * 512]);
        }
    }

    fn flush(ctx: *anyopaque) block.Error!void {
        const d = of(ctx);
        d.flushes += 1;
        d.events += 1;
        d.last_flush = d.events;
    }
};

/// A cache, a `RunDisk` of `pages` pages and its object, with or without
/// I/O threads, read-ahead on.
const RunSetup = struct {
    c: Cache,
    disk: RunDisk,
    dev: block.Device,
    db: pc.DeviceBacking(block.Device),
    vol: pc.Volume = .{},
    ra: pc.Readahead = .{},
    o: pc.Object,

    fn init(s: *RunSetup, pages: usize, max_pages: usize, threads: bool) !void {
        const bytes = try std.testing.allocator.alloc(u8, pages * PAGE);
        pattern(bytes, 3);
        s.c = newCache(.{ .max_pages = max_pages });
        s.c.env.io_threads = threads;
        s.disk = .{ .bytes = bytes };
        s.dev = s.disk.device();
        s.db = .{ .dev = &s.dev };
        s.vol = .{};
        s.ra = .{};
        s.o = .{ .backing = s.db.backing(), .volume = &s.vol, .readahead = &s.ra };
    }

    /// Pages `p` and `p + 1` read in, then read one after the other from
    /// the cache: a sequence, whose first window is left to the threads.
    fn readTwo(s: *RunSetup, p: u64) !void {
        var buf: [2 * PAGE]u8 = undefined;
        s.o.readahead = null;
        _ = try s.c.read(&s.o, p * PAGE, &buf);
        s.o.readahead = &s.ra;
        _ = try s.c.read(&s.o, p * PAGE, buf[0..PAGE]);
        _ = try s.c.read(&s.o, (p + 1) * PAGE, buf[0..PAGE]);
    }

    fn deinit(s: *RunSetup) void {
        s.c.discard(&s.o);
        std.debug.assert(s.c.env.pages == 0 and s.c.runsInUse() == 0);
        std.testing.allocator.free(s.disk.bytes);
    }
};

test "a read that misses reads the missing pages as one request" {
    var s: RunSetup = undefined;
    try s.init(64, 64, false);
    defer s.deinit();
    s.o.readahead = null;
    var buf: [10 * PAGE]u8 = undefined;
    try expectEqual(buf.len, try s.c.read(&s.o, 0, &buf));
    try expectEqualSlices(u8, s.disk.bytes[0..buf.len], &buf);
    try expectEqual(1, s.disk.read_requests);
    try expectEqual(10, s.c.counts.reads);
    // With a page in the middle already there: two requests, around it.
    _ = s.c.dropClean();
    _ = try s.c.read(&s.o, 4 * PAGE, buf[0..1]);
    s.disk.read_requests = 0;
    try expectEqual(buf.len, try s.c.read(&s.o, 0, &buf));
    try expectEqual(2, s.disk.read_requests);
    try expectEqualSlices(u8, s.disk.bytes[0..buf.len], &buf);
    // A request is at most `MAX_READ_RUN` pages.
    _ = s.c.dropClean();
    s.disk.read_requests = 0;
    var big: [40 * PAGE]u8 = undefined;
    _ = try s.c.read(&s.o, 0, &big);
    try expectEqual(2, s.disk.read_requests);
    try expect(s.c.consistent());
}

test "sync writes neighbours as one request, at most MAX_RUN pages, then flushes" {
    var s: RunSetup = undefined;
    try s.init(300, 300, false);
    defer s.deinit();
    var page: [PAGE]u8 = undefined;
    pattern(&page, 9);
    // Pages 0..9 and 20..22 dirty: two requests.
    for (0..10) |p| _ = try s.c.write(&s.o, p * PAGE, &page);
    for (20..23) |p| _ = try s.c.write(&s.o, p * PAGE, &page);
    try s.c.sync(&s.o);
    try expectEqual(2, s.disk.write_requests);
    try expectEqual(1, s.disk.flushes);
    try expect(s.disk.last_flush > s.disk.last_write);
    for (0..10) |p| try expectEqualSlices(u8, &page, s.disk.bytes[p * PAGE ..][0..PAGE]);
    // 200 pages in a row: two requests, of 128 and 72.
    for (0..200) |p| _ = try s.c.write(&s.o, p * PAGE, &page);
    s.disk.write_requests = 0;
    try s.c.sync(&s.o);
    try expectEqual(2, s.disk.write_requests);
    try expectEqual(@as(usize, 0), s.c.counts.dirty);
}

test "a durable sync writes with Force Unit Access and flushes only for what was written back without it" {
    for ([_]bool{ false, true }) |threads| {
        var s: RunSetup = undefined;
        try s.init(64, 64, threads);
        defer s.deinit();
        s.disk.fua = true;
        s.dev = s.disk.device();
        try expect(s.dev.hasFua());
        s.o.backing = s.db.backing();
        var page: [PAGE]u8 = undefined;
        pattern(&page, 6);
        // A commit's body, then its last block: a flush, then one write
        // with Force Unit Access and no flush after it.
        for (4..8) |p| _ = try s.c.write(&s.o, p * PAGE, &page);
        try s.c.sync(&s.o);
        try expectEqual(1, s.disk.flushes);
        try expectEqual(0, s.disk.fua_requests);
        pattern(&page, 7);
        _ = try s.c.write(&s.o, 1 * PAGE, &page);
        try s.c.syncDurable(&s.o);
        try expectEqual(1, s.disk.flushes);
        try expectEqual(1, s.disk.fua_requests);
        try expect(s.disk.last_fua > s.disk.last_flush);
        try expectEqualSlices(u8, &page, s.disk.bytes[PAGE..][0..PAGE]);
        try expectEqual(pc.State.clean, s.c.stateOf(&s.o, 1).?);
        // Nothing dirty: nothing written, nothing flushed.
        try s.c.syncDurable(&s.o);
        try expectEqual(1, s.disk.flushes);
        try expectEqual(1, s.disk.fua_requests);
        // A page written back without it (the write-back thread's pass)
        // is not on the medium: the durable sync flushes for it.
        s.c.limits.expire_ticks = 10;
        _ = try s.c.write(&s.o, 20 * PAGE, &page);
        s.c.env.now_ticks += 100;
        try expectEqual(1, s.c.writebackPass());
        try s.c.syncDurable(&s.o);
        try expectEqual(2, s.disk.flushes);
        try expectEqual(1, s.disk.fua_requests);
        try expect(s.c.consistent());
    }
    // A disk without it: the same call writes and flushes.
    var s: RunSetup = undefined;
    try s.init(16, 16, false);
    defer s.deinit();
    try expect(!s.dev.hasFua());
    var page: [PAGE]u8 = undefined;
    pattern(&page, 8);
    _ = try s.c.write(&s.o, 0, &page);
    try s.c.syncDurable(&s.o);
    try expectEqual(1, s.disk.write_requests);
    try expectEqual(1, s.disk.flushes);
    try expect(s.disk.last_flush > s.disk.last_write);
}

test "a request that fails is written again a page at a time: only the bad page fails" {
    var s: RunSetup = undefined;
    try s.init(16, 16, false);
    defer s.deinit();
    var page: [PAGE]u8 = undefined;
    pattern(&page, 4);
    for (0..8) |p| _ = try s.c.write(&s.o, p * PAGE, &page);
    s.disk.bad_lba = 5 * 8 + 3; // in page 5
    try expectError(error.Io, s.c.sync(&s.o));
    try expectEqual(pc.State.failed, s.c.stateOf(&s.o, 5).?);
    for ([_]u64{ 0, 1, 2, 3, 4, 6, 7 }) |p| {
        try expectEqual(pc.State.clean, s.c.stateOf(&s.o, p).?);
        try expectEqualSlices(u8, &page, s.disk.bytes[p * PAGE ..][0..PAGE]);
    }
    try expectEqual(1, s.vol.writeback_errors);
    // It sticks.
    s.disk.bad_lba = null;
    try expectError(error.Io, s.c.sync(&s.o));
    // Rewritten whole: written back with the rest again.
    _ = try s.c.write(&s.o, 5 * PAGE, &page);
    try s.c.sync(&s.o);
}

test "a read request that fails: the reader sees the error, nothing is kept" {
    var s: RunSetup = undefined;
    try s.init(16, 16, false);
    defer s.deinit();
    s.disk.fail_reads = true;
    var buf: [4 * PAGE]u8 = undefined;
    try expectError(error.Io, s.c.read(&s.o, 0, &buf));
    try expectEqual(0, s.c.counts.pages);
    s.disk.fail_reads = false;
    try expectEqual(buf.len, try s.c.read(&s.o, 0, &buf));
    try expectEqualSlices(u8, s.disk.bytes[0..buf.len], &buf);
}

test "I/O threads: a page being read is nobody's until it is whole" {
    var s: RunSetup = undefined;
    try s.init(64, 64, true);
    defer s.deinit();
    var buf: [PAGE]u8 = undefined;
    // Two reads in a row: a window read ahead, left to the threads.
    try s.readTwo(10);
    try expect(s.c.env.queued != 0);
    try expectEqual(pc.State.filling, s.c.stateOf(&s.o, 12).?);
    // Not to be seen before the request is done: not by a read that must
    // not wait, nor a mapping.
    try expect(!s.c.readCached(&s.o, 12 * PAGE, buf[0..10]));
    try expectEqual(@as(?u64, null), try s.c.mapPage(&s.o, 12, false));
    // A whole-page write to it waits for it, then writes over it.
    var page: [PAGE]u8 = undefined;
    pattern(&page, 200);
    const waits = s.c.env.waits;
    _ = try s.c.write(&s.o, 12 * PAGE, &page);
    try expect(s.c.env.waits > waits);
    try expectEqual(pc.State.dirty, s.c.stateOf(&s.o, 12).?);
    _ = try s.c.read(&s.o, 12 * PAGE, &buf);
    try expectEqualSlices(u8, &page, &buf);
    // The rest, as on the disk.
    _ = try s.c.read(&s.o, 13 * PAGE, &buf);
    try expectEqualSlices(u8, s.disk.bytes[13 * PAGE ..][0..PAGE], &buf);
    s.c.env.drain();
    try s.c.sync(&s.o);
}

test "I/O threads: read-ahead is counted as asked of its object when it starts and as read when it ends; a read of what is cached asks nothing" {
    var s: RunSetup = undefined;
    try s.init(64, 64, true);
    defer s.deinit();
    var buf: [PAGE]u8 = undefined;
    try s.readTwo(10);
    try expect(s.c.env.queued != 0);
    // The window is asked for, not read yet.
    const asked = s.o.asked;
    try expectEqual(2 + s.c.counts.readahead_pages, asked);
    try expect(s.c.counts.reads < asked);
    // It ends later, with nobody reading: read now, nothing more asked.
    s.c.env.drain();
    try expectEqual(asked, s.c.counts.reads);
    try expectEqual(asked, s.o.asked);
    // What is cached, read again: nothing asked, nothing read.
    _ = try s.c.read(&s.o, 10 * PAGE, &buf);
    _ = try s.c.read(&s.o, 11 * PAGE, &buf);
    try expectEqual(asked, s.o.asked);
    // A page it has not: asked for once.
    _ = try s.c.readPlain(&s.o, 40 * PAGE, &buf);
    try expectEqual(asked + 1, s.o.asked);
    s.c.env.drain();
}

test "I/O threads: read-ahead that fails is dropped; the reader reads again and sees its own error" {
    var s: RunSetup = undefined;
    try s.init(64, 64, true);
    defer s.deinit();
    var buf: [PAGE]u8 = undefined;
    try s.readTwo(0);
    try expect(s.c.env.queued != 0);
    // The window fails: its pages are dropped, nobody is told.
    s.disk.fail_reads = true;
    s.c.env.drain();
    try expectEqual(@as(?pc.State, null), s.c.stateOf(&s.o, 2));
    try expectEqual(0, s.c.runsInUse());
    // Read again: with the disk well, the data; failing, the error.
    try expectError(error.Io, s.c.read(&s.o, 2 * PAGE, &buf));
    s.disk.fail_reads = false;
    _ = try s.c.read(&s.o, 2 * PAGE, &buf);
    try expectEqualSlices(u8, s.disk.bytes[2 * PAGE ..][0..PAGE], &buf);
    s.c.env.drain();
}

test "I/O threads: cut short while read ahead, the pages past the end go" {
    var s: RunSetup = undefined;
    try s.init(64, 64, true);
    defer s.deinit();
    try s.readTwo(0);
    try expect(s.c.env.queued != 0);
    // `truncate` waits for the busy pages it cuts away (the threads end
    // them meanwhile).
    s.c.truncate(&s.o, 2 * PAGE);
    try expectEqual(0, s.c.env.queued);
    try expectEqual(@as(?pc.State, null), s.c.stateOf(&s.o, 2));
    try expect(s.c.consistent());
}

test "I/O threads: sync has at most BATCH_IN_FLIGHT requests in flight, all done before its flush" {
    var s: RunSetup = undefined;
    try s.init(100, 100, true);
    defer s.deinit();
    s.c.env.wait_does_one = true;
    var page: [PAGE]u8 = undefined;
    pattern(&page, 6);
    // Every other page: 40 requests of one page.
    for (0..40) |k| _ = try s.c.write(&s.o, 2 * k * PAGE, &page);
    try s.c.sync(&s.o);
    try expectEqual(40, s.disk.write_requests);
    try expectEqual(pc.BATCH_IN_FLIGHT, s.c.env.most_queued);
    try expectEqual(1, s.disk.flushes);
    try expect(s.disk.last_flush > s.disk.last_write);
    for (0..40) |k| try expectEqualSlices(u8, &page, s.disk.bytes[2 * k * PAGE ..][0..PAGE]);
    try expectEqual(0, s.c.runsInUse());
}

test "I/O threads: a write-back pass writes requests together and waits for them" {
    var s: RunSetup = undefined;
    try s.init(64, 64, true);
    defer s.deinit();
    s.c.limits.expire_ticks = 10;
    var page: [PAGE]u8 = undefined;
    pattern(&page, 8);
    for (0..10) |p| _ = try s.c.write(&s.o, p * PAGE, &page);
    for (30..33) |p| _ = try s.c.write(&s.o, p * PAGE, &page);
    s.c.env.now_ticks = 100;
    try expectEqual(13, s.c.writebackPass());
    try expectEqual(2, s.disk.write_requests);
    try expectEqual(0, s.c.counts.dirty + s.c.counts.writeback);
    try expectEqual(0, s.c.runsInUse());
}

// Mapped pages taken back when the cache is full (`unmapOne`)

var unmap_cache: ?*Cache = null;
var unmap_object: ?*pc.Object = null;
/// What the "page tables" map of each page of the object, whether the
/// "program" used it since it was last asked, and whether it writes it
/// while the cache asks.
var unmap_pages: [8]u64 = @splat(0);
var unmap_used: [8]bool = @splat(false);
var unmap_writes: [8]bool = @splat(false);
var unmap_asked: usize = 0;

fn fakeUnmap(_: *anyopaque, index: u64) pc.Unmapped {
    const c = unmap_cache.?;
    const i: usize = @intCast(index);
    unmap_asked += 1;
    if (unmap_used[i]) {
        unmap_used[i] = false;
        return .referenced;
    }
    if (unmap_writes[i]) {
        // A write through the mapping, just before its entry goes.
        unmap_writes[i] = false;
        c.markMappedWrite(unmap_object.?, index, unmap_pages[i]) catch unreachable;
    }
    c.env.unshare(unmap_pages[i]);
    unmap_pages[i] = 0;
    return .gone;
}

const unmap_ops: pc.Backing.Ops = .{ .read_page = Fake.readPage, .write_page = Fake.writePage, .flush = Fake.flush, .size = Fake.sizeOf, .unmap = fakeUnmap };

test "a cache full of mapped pages: the oldest unused one is unmapped and dropped; one used gets a second chance; one written stays" {
    var c = newCache(.{ .max_pages = 4 });
    var f: Fake = .{ .size = 8 * PAGE };
    pattern(&f.medium, 9);
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = .{ .ctx = &f, .ops = &unmap_ops }, .volume = &vol, .by_writers = false, .is_file = true };
    unmap_cache = &c;
    unmap_object = &o;
    unmap_pages = @splat(0);
    unmap_used = @splat(false);
    unmap_writes = @splat(false);
    unmap_asked = 0;
    // Four pages read and mapped: the cache is full, and nothing in it
    // can be dropped as it is.
    for (0..4) |i| {
        try c.fill(&o, i);
        unmap_pages[i] = (try c.mapPage(&o, i, false)).?;
    }
    try expectEqual(0, c.dropClean());
    // A fifth: the oldest goes out of the page tables and out of the cache.
    try c.fill(&o, 4);
    try expectEqual(1, c.counts.unmapped);
    try expectEqual(@as(?pc.State, null), c.stateOf(&o, 0));
    try expectEqual(pc.State.clean, c.stateOf(&o, 1).?);
    try expectEqual(4, c.env.pages);
    unmap_pages[4] = (try c.mapPage(&o, 4, false)).?;
    // Page 1 was used since: it stays, and page 2 goes in its place.
    unmap_used[1] = true;
    try c.fill(&o, 5);
    try expectEqual(1, c.counts.unmap_referenced);
    try expectEqual(2, c.counts.unmapped);
    try expectEqual(pc.State.clean, c.stateOf(&o, 1).?);
    try expectEqual(@as(?pc.State, null), c.stateOf(&o, 2));
    try expect(c.env.isMapped(unmap_pages[1]));
    unmap_pages[5] = (try c.mapPage(&o, 5, false)).?;
    // Page 3 is written while the cache asks for it: its entry goes, the
    // page stays, dirty, and the next oldest goes instead (page 4).
    unmap_writes[3] = true;
    try c.fill(&o, 6);
    try expectEqual(pc.State.dirty, c.stateOf(&o, 3).?);
    try expectEqual(@as(?pc.State, null), c.stateOf(&o, 4));
    try expectEqual(pc.State.clean, c.stateOf(&o, 1).?);
    try expectEqual(3, c.counts.unmapped);
    try expectEqual(4, c.env.pages);
    // What was dropped is read again, the same; a page nothing maps
    // (page 6) makes the room before any that is mapped.
    var buf: [64]u8 = undefined;
    const reads = f.reads;
    _ = try c.read(&o, 100, &buf);
    try expectEqualSlices(u8, f.medium[100..][0..buf.len], &buf);
    try expectEqual(reads + 1, f.reads);
    try expectEqual(@as(?pc.State, null), c.stateOf(&o, 6));
    try expectEqual(pc.State.clean, c.stateOf(&o, 1).?);
    try expectEqual(3, c.counts.unmapped);
    try expect(c.consistent());
    // Nothing of it is in a page table once it is let go of.
    try c.sync(&o);
    for (&unmap_pages) |*p| if (p.* != 0) {
        c.env.unshare(p.*);
        p.* = 0;
    };
    c.discard(&o);
    try expectEqual(0, c.env.pages);
}

test "mapped pages of an object that cannot find its mappings stay: no room is out of memory" {
    var c = newCache(.{ .max_pages = 2 });
    var f: Fake = .{ .size = 4 * PAGE };
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = f.backing(), .volume = &vol, .by_writers = false, .is_file = true };
    var pages: [2]u64 = undefined;
    for (&pages, 0..) |*p, i| {
        try c.fill(&o, i);
        p.* = (try c.mapPage(&o, i, false)).?;
    }
    try expectError(error.OutOfMemory, c.fill(&o, 2));
    try expectEqual(0, c.counts.unmapped);
    for (pages) |p| c.env.unshare(p);
    c.discard(&o);
    try expectEqual(0, c.env.pages);
}

test "a cache full of files' dirty pages: a device's object goes past the bound, a file's does not" {
    var c = newCache(.{ .max_pages = 2 });
    var file: Fake = .{ .size = 4 * PAGE };
    var disk: Fake = .{ .size = 8 * PAGE };
    pattern(&disk.medium, 3);
    var vol: pc.Volume = .{};
    var fo: pc.Object = .{ .backing = file.backing(), .volume = &vol, .by_writers = false, .is_file = true };
    var dev: pc.Object = .{ .backing = disk.backing(), .volume = &vol };
    // Two pages of the file, written through mappings: nothing here may
    // write them back, and they are not dropped.
    var pages: [2]u64 = undefined;
    for (&pages, 0..) |*p, i| {
        try c.fill(&fo, i);
        p.* = (try c.mapPage(&fo, i, true)).?;
    }
    try expectEqual(2, c.counts.dirty);
    // The filesystem's own blocks are still read and written: as many as
    // the bound, beside the file's.
    var buf: [16]u8 = undefined;
    _ = try c.read(&dev, 0, &buf);
    try expectEqualSlices(u8, disk.medium[0..16], &buf);
    _ = try c.write(&dev, PAGE, &buf);
    try expect(c.counts.over_bound >= 2);
    try expectEqual(3, c.counts.pages);
    // Not more of them than the bound: the oldest is dropped or written.
    _ = try c.read(&dev, 2 * PAGE, &buf);
    try expectEqual(3, c.counts.pages);
    // And not when the machine is short of memory: refused then.
    try c.sync(&dev);
    c.env.free_memory = 0;
    c.limits.low_free = 10;
    try expectError(error.OutOfMemory, c.read(&dev, 3 * PAGE, &buf));
    c.env.free_memory = 1 << 20;
    c.limits.low_free = 0;
    for (pages) |p| c.env.unshare(p);
    try c.sync(&fo);
    c.discard(&fo);
    c.discard(&dev);
    try expectEqual(0, c.env.pages);
}

// A file read ahead by its own pages (`Backing.Ops.ahead`, `prefetch`, `readPlain`)

var ahead_cache: ?*Cache = null;
var ahead_dev: ?*pc.Object = null;
var ahead_calls: usize = 0;
var ahead_last: pc.Readahead.Window = .{ .first = 0, .n = 0 };

/// A "file" of 12 pages whose page `i` is the "device's" page `11 - i`:
/// in pieces, last first.
fn aheadWhere(index: u64) u64 {
    return 11 - index;
}

fn aheadHook(_: *anyopaque, first: u64, n: u64) void {
    ahead_calls += 1;
    ahead_last = .{ .first = first, .n = n };
    for (first..first + n) |i| ahead_cache.?.prefetch(ahead_dev.?, aheadWhere(i), 1);
}

fn aheadReadPage(_: *anyopaque, index: u64, page: *pc.Page) pc.IoError!void {
    const n = ahead_cache.?.readPlain(ahead_dev.?, aheadWhere(index) * PAGE, page) catch return error.Io;
    if (n != PAGE) return error.Io;
}

fn aheadSize(_: *anyopaque) u64 {
    return 12 * PAGE;
}

const ahead_ops: pc.Backing.Ops = .{ .read_page = aheadReadPage, .size = aheadSize, .ahead = aheadHook };

test "a file read in sequence has its pages' blocks read ahead where they are, and the device reads nothing else" {
    var c = newCache(.{ .max_pages = 64 });
    var disk: Fake = .{ .size = 12 * PAGE };
    pattern(&disk.medium, 4);
    var vol: pc.Volume = .{};
    var dev_ra: pc.Readahead = .{};
    var dev: pc.Object = .{ .backing = disk.runBacking(), .volume = &vol, .readahead = &dev_ra };
    var file_ra: pc.Readahead = .{};
    var marker: u8 = 0;
    var file: pc.Object = .{ .backing = .{ .ctx = &marker, .ops = &ahead_ops }, .volume = &vol, .by_writers = false, .is_file = true, .readahead = &file_ra };
    ahead_cache = &c;
    ahead_dev = &dev;
    ahead_calls = 0;
    var buf: [PAGE]u8 = undefined;
    // The first read: nothing yet. The second in a row: the window after it.
    _ = try c.read(&file, 0, &buf);
    try expectEqualSlices(u8, disk.medium[11 * PAGE ..][0..PAGE], &buf);
    try expectEqual(0, ahead_calls);
    _ = try c.read(&file, PAGE, &buf);
    try expectEqual(1, ahead_calls);
    try expectEqual(pc.Readahead.Window{ .first = 2, .n = 4 }, ahead_last);
    // The window's blocks are the device's pages now, wherever they are,
    // and no others: the reads of the file's blocks, going down the
    // device, opened no window of the device's own.
    for ([_]u64{ 9, 8, 7, 6 }) |p| try expectEqual(pc.State.clean, c.stateOf(&dev, p).?);
    for ([_]u64{ 5, 4, 0 }) |p| try expectEqual(@as(?pc.State, null), c.stateOf(&dev, p));
    const read_before = disk.reads + disk.read_requests;
    for (2..6) |i| {
        _ = try c.read(&file, i * PAGE, &buf);
        try expectEqualSlices(u8, disk.medium[aheadWhere(i) * PAGE ..][0..PAGE], &buf);
    }
    // Reading on opened the next windows; every page came from memory or
    // from a block read ahead.
    try expect(ahead_calls >= 2);
    for (6..12) |i| _ = try c.read(&file, i * PAGE, &buf);
    try expect(disk.reads + disk.read_requests <= read_before + 8);
    // Read again from the start, all of it in the cache: nothing is asked.
    const calls = ahead_calls;
    for (0..12) |i| _ = try c.read(&file, i * PAGE, &buf);
    try expectEqual(calls, ahead_calls);
    try expect(c.consistent());
    c.discard(&file);
    c.discard(&dev);
    try expectEqual(0, c.env.pages);
}

// Several requests started by one thread (`performMany`), ended later

var many_scratch: [Cache.MANY * pc.MAX_RUN]*pc.Page = undefined;
/// The requests started and not ended yet, as a driver keeps them: the
/// object's, its first page, its pages, whether a write.
const Started = struct { ctx: *anyopaque, first: u64, pages: [pc.MAX_RUN]*const pc.Page, n: usize, writing: bool, e: *pc.Ending };
var many_started: [16]Started = undefined;
var many_in_flight: usize = 0;
var many_peak: usize = 0;
/// A request from this page is not started; one from this page fails
/// when it ends.
var many_refuse: ?u64 = null;
var many_fail: ?u64 = null;

/// Started: noted, and ended only by `manyInterrupt` (so what was started
/// together is seen to be in flight together, and nobody waited).
fn manyStart(ctx: *anyopaque, first: u64, pages: []const *const pc.Page, writing: bool, e: *pc.Ending) pc.IoError!void {
    if (many_refuse == first) return error.NoDevice;
    var s: Started = .{ .ctx = ctx, .first = first, .pages = undefined, .n = pages.len, .writing = writing, .e = e };
    @memcpy(s.pages[0..pages.len], pages); // (the caller's list is its scratch)
    many_started[many_in_flight] = s;
    many_in_flight += 1;
    many_peak = @max(many_peak, many_in_flight);
}

/// What the driver's interrupt does: each request started ends, the
/// failing one with an error.
fn manyInterrupt() void {
    const n = many_in_flight;
    many_in_flight = 0;
    for (many_started[0..n]) |s| {
        if (many_fail == s.first) {
            s.e.done(s.e, 3); // `Io`
            continue;
        }
        if (s.writing) Fake.writePages(s.ctx, s.first, s.pages[0..s.n]) catch unreachable else Fake.readPages(s.ctx, s.first, @ptrCast(s.pages[0..s.n])) catch unreachable;
        s.e.done(s.e, 0);
    }
}

const many_ops: pc.Backing.Ops = .{ .read_page = Fake.readPage, .write_page = Fake.writePage, .flush = Fake.flush, .size = Fake.sizeOf, .read_pages = Fake.readPages, .write_pages = Fake.writePages, .start = manyStart };

/// The requests waiting, performed together as one I/O thread does.
fn performWaiting(c: *Cache) usize {
    const n = c.env.queued;
    var runs: [Cache.MANY]*pc.Run = undefined;
    @memcpy(runs[0..n], c.env.queue[0..n]);
    c.env.queued = 0;
    c.performMany(runs[0..n], &many_scratch);
    return n;
}

test "several requests by one thread: all started, none waited for, ended later; one not started is made the waiting way, one that fails is handed back and made so" {
    var c = newCache(.{ .max_pages = 64 });
    c.env.io_threads = true;
    var f: Fake = .{ .size = 12 * PAGE };
    pattern(&f.medium, 6);
    var vol: pc.Volume = .{};
    var o: pc.Object = .{ .backing = .{ .ctx = &f, .ops = &many_ops }, .volume = &vol };
    many_in_flight = 0;
    many_peak = 0;
    many_refuse = null;
    many_fail = null;
    var buf: [PAGE]u8 = undefined;
    // Every other page read; then all asked for: the four between are
    // four requests, in flight together, and the thread is done with
    // them before any has ended.
    for ([_]u64{ 0, 2, 4, 6, 8 }) |i| _ = try c.read(&o, i * PAGE, &buf);
    c.prefetch(&o, 0, 9);
    try expectEqual(4, performWaiting(&c));
    try expectEqual(4, many_peak);
    try expectEqual(4, many_in_flight);
    try expectEqual(4, c.counts.started);
    try expect(!c.readCached(&o, 1 * PAGE, &buf)); // filling still
    manyInterrupt();
    try expectEqual(0, c.runsInUse());
    for ([_]u64{ 1, 3, 5, 7 }) |i| {
        try expect(c.readCached(&o, i * PAGE, &buf));
        try expectEqualSlices(u8, f.medium[i * PAGE ..][0..PAGE], &buf);
    }
    // Again, one of them not started and one that fails when it ends:
    // the first is read the waiting way at once, the second handed back
    // to the threads and read so then; all four are there.
    for ([_]u64{ 1, 3, 5, 7 }) |i| try expectEqual(1, c.forget(&o, i, 1));
    many_refuse = 3;
    many_fail = 5;
    many_peak = 0;
    c.prefetch(&o, 0, 9);
    try expectEqual(4, performWaiting(&c));
    try expectEqual(3, many_peak);
    try expectEqual(7, c.counts.started);
    manyInterrupt();
    try expectEqual(1, c.env.queued); // the one that failed, handed back
    try expectEqual(1, performWaiting(&c)); // the waiting way now, not started again
    try expectEqual(0, many_in_flight);
    try expectEqual(7, c.counts.started);
    for ([_]u64{ 1, 3, 5, 7 }) |i| {
        try expect(c.readCached(&o, i * PAGE, &buf));
        try expectEqualSlices(u8, f.medium[i * PAGE ..][0..PAGE], &buf);
    }
    many_refuse = null;
    many_fail = null;
    try expect(c.consistent());
    c.discard(&o);
    try expectEqual(0, c.env.pages);
}
