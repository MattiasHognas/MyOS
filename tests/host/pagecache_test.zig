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
const expectEqualSlices = std.testing.expectEqualSlices;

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

    pub const Held = void;

    pub fn lock(e: *Env) void {
        std.debug.assert(!e.locked);
        e.locked = true;
    }
    pub fn unlock(e: *Env, _: void) void {
        std.debug.assert(e.locked);
        e.locked = false;
    }
    pub fn wait(_: *Env) void {
        @panic("one thread never waits for a busy page");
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
};

const Cache = pc.Cache(Env);

const MAX_OBJECT_PAGES = 12;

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

    const ops: pc.Backing.Ops = .{ .read_page = readPage, .write_page = writePage, .flush = flush, .size = sizeOf };

    fn backing(f: *Fake) pc.Backing {
        return .{ .ctx = f, .ops = &ops };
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
    c.discard(&o);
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

// ---- Random sequences against a model ----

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
            if (!std.mem.eql(u8, f.medium[at..][0..n], m.content[at..][0..n])) {
                const s = state orelse return error.WrittenDataLost;
                try expect(s == .dirty or s == .failed);
            }
            if (m.failed[p]) try expectEqual(pc.State.failed, state.?);
            if (state == .failed) try expect(m.failed[p]);
            // A cached page holds what the program wrote.
            if (state != null) {
                const e = c.find(o, p).?;
                try expectEqualSlices(u8, m.content[at..][0..n], c.env.bytes(e.page)[0..n]);
            }
        }
    }
}

fn randomRun(seed: u64, steps: usize) !void {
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
    for (&fakes, &objs, &models, 0..) |*f, *o, *m, i| {
        f.* = .{ .size = random.intRangeAtMost(u64, 1, MAX_OBJECT_PAGES * PAGE) };
        random.bytes(f.medium[0..@intCast(f.size)]);
        @memcpy(m.content[0..@intCast(f.size)], f.medium[0..@intCast(f.size)]);
        o.* = .{ .backing = f.backing(), .volume = &vols[@min(i, 1)] };
    }
    var buf: [3 * PAGE]u8 = undefined;
    for (0..steps) |_| {
        const i = random.uintLessThan(usize, OBJECTS);
        const f = &fakes[i];
        const o = &objs[i];
        const m = &models[i];
        const vol_index = @min(i, 1);
        const size: usize = @intCast(f.size);
        const flushes_before = f.flushes;
        switch (random.uintLessThan(u8, 100)) {
            0...24 => { // read
                const off = random.uintAtMost(usize, size + 10);
                const len = random.uintAtMost(usize, buf.len);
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
                if (n == len and whole) m.failed[page] = false;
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
            80...83 => _ = c.dropClean(),
            84...87 => f.fail_writes = random.uintLessThan(u8, 3) == 0,
            88...89 => f.fail_reads = random.uintLessThan(u8, 4) == 0,
            90...91 => f.fail_flush = random.uintLessThan(u8, 3) == 0,
            92...94 => c.env.free_memory = if (random.boolean()) 10 else 1 << 20,
            95...96 => c.env.alloc_left = if (random.uintLessThan(u8, 3) == 0) random.uintAtMost(usize, 2) else null,
            else => f.bad_page = if (random.boolean()) random.uintLessThan(u64, MAX_OBJECT_PAGES) else null,
        }
        try noteFailures(&fakes, &models, &failures);
        try checkAll(&c, &fakes, &objs, &models, &vols, &failures, &flush_failures);
    }
    for (&objs) |*o| c.discard(o);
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
        try randomRun(seed, 400);
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
    }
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

// ---- A file's pages mapped by programs (`filemap.zig`)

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
