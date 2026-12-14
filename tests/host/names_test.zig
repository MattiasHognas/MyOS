//! Host tests for the VFS's cache of names (`src/kernel/names_core.zig`):
//! keeping and finding names, links' targets, removal, a change racing an
//! insert, the clock's eviction, shrinking, and lookups from several
//! threads while others change the cache.

const std = @import("std");
/// (Through `vfs`, whose module it is part of.)
const names = @import("vfs").names_core;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The host's environment: a spinning lock, read sections counted in one
/// counter (`synchronize` waits for it to be 0: stricter than it needs
/// to be, as it waits for sections begun after it too).
pub const HostEnv = struct {
    pub const Lock = struct {
        flag: std.atomic.Value(bool) = .init(false),
        pub const Held = void;
        pub fn acquire(l: *Lock) Held {
            while (l.flag.swap(true, .acquire)) std.atomic.spinLoopHint();
        }
        pub fn release(l: *Lock, _: Held) void {
            l.flag.store(false, .release);
        }
    };

    var readers: std.atomic.Value(usize) = .init(0);
    pub var low: bool = false;
    pub var syncs: usize = 0;

    pub fn readBegin() void {
        _ = readers.fetchAdd(1, .seq_cst);
    }
    pub fn readEnd(_: void) void {
        _ = readers.fetchSub(1, .seq_cst);
    }
    pub fn synchronize() void {
        syncs += 1;
        while (readers.load(.seq_cst) != 0) std.atomic.spinLoopHint();
    }
    pub fn allocator() std.mem.Allocator {
        return std.heap.page_allocator;
    }
    pub fn memoryLow() bool {
        return low;
    }
    /// A new key for each cache made, as each boot has one.
    pub var seeds: u64 = SEED;
    pub fn seed() u64 {
        seeds +%= 0x9E37_79B9_7F4A_7C15;
        return seeds;
    }
};

/// The key the hash tests use.
const SEED: u64 = 0x5eed_0f_b007;

pub const Cache = names.Cache(HostEnv);

/// A change count that never moves.
var still: std.atomic.Value(u64) = .init(7);

test "names: a name kept is found, with what it is; another is not" {
    var c: Cache = undefined;
    try c.init(1024);
    defer c.deinit();
    const id = c.insert(1, "etc", false, &.{ .kind = .directory, .handle = 42 }, &still, 7).?;
    const got = c.find(1, "etc", false, &.{}).?;
    try expectEqual(names.Kind.directory, got.kind);
    try expectEqual(id, got.id);
    try expectEqual(@as(u64, 42), got.handle);
    try expect(c.find(1, "et", false, &.{}) == null);
    try expect(c.find(2, "etc", false, &.{}) == null); // another directory's
    // A name below it, keyed by its id.
    _ = c.insert(id, "passwd", false, &.{ .kind = .file, .handle = 9 }, &still, 7).?;
    try expectEqual(names.Kind.file, c.find(id, "passwd", false, &.{}).?.kind);
    try expectEqual(@as(usize, 2), c.count());
}

test "names: a negative entry, a FIFO's number, a link's target" {
    var c: Cache = undefined;
    try c.init(1024);
    defer c.deinit();
    _ = c.insert(1, "missing", false, &.{ .kind = .none }, &still, 7).?;
    try expectEqual(names.Kind.none, c.find(1, "missing", false, &.{}).?.kind);
    _ = c.insert(1, "pipe", false, &.{ .kind = .fifo, .fifo = 77 }, &still, 7).?;
    try expectEqual(@as(u64, 77), c.find(1, "pipe", false, &.{}).?.fifo);
    _ = c.insert(1, "lib", false, &.{ .kind = .symlink, .target = "usr/lib" }, &still, 7).?;
    var buf: [16]u8 = undefined;
    const l = c.find(1, "lib", false, &buf).?;
    try expectEqual(@as(?u16, 7), l.target_len);
    try std.testing.expectEqualStrings("usr/lib", buf[0..7]);
    // A buffer too short gets what fits, and the whole length.
    var short: [3]u8 = undefined;
    try expectEqual(@as(?u16, 7), c.find(1, "lib", false, &short).?.target_len);
    try std.testing.expectEqualStrings("usr", &short);
    // A target too long to keep: the link is kept, its target is not.
    const long: [names.MAX_TARGET + 1]u8 = @splat('x');
    _ = c.insert(1, "far", false, &.{ .kind = .symlink, .target = &long }, &still, 7).?;
    const far = c.find(1, "far", false, &buf).?;
    try expectEqual(names.Kind.symlink, far.kind);
    try expect(far.target_len == null);
    // Nothing is kept of what the filesystem could not say.
    try expect(c.insert(1, "broken", false, &.{ .kind = .unknown }, &still, 7) == null);
    try expect(c.find(1, "broken", false, &.{}) == null);
}

test "names: removed, a name is asked again; a directory's names go with it" {
    var c: Cache = undefined;
    try c.init(1024);
    defer c.deinit();
    const dir = c.insert(1, "d", false, &.{ .kind = .directory }, &still, 7).?;
    _ = c.insert(dir, "f", false, &.{ .kind = .file }, &still, 7).?;
    c.remove(1, "d", false);
    try expect(c.find(1, "d", false, &.{}) == null);
    // Looked up again, the directory is a new entry: what was below the
    // old one is found by nobody.
    const again = c.insert(1, "d", false, &.{ .kind = .directory }, &still, 7).?;
    try expect(again != dir);
    try expect(c.find(again, "f", false, &.{}) == null);
    c.remove(1, "nothing", false); // nothing kept: nothing done
}

test "names: a filesystem that finds names in either case has one entry for every spelling" {
    var c: Cache = undefined;
    try c.init(1024);
    defer c.deinit();
    const id = c.insert(1, "ReadMe.TXT", true, &.{ .kind = .file }, &still, 7).?;
    try expectEqual(id, c.find(1, "readme.txt", true, &.{}).?.id);
    try expectEqual(id, c.insert(1, "README.TXT", true, &.{ .kind = .file }, &still, 7).?);
    try expectEqual(@as(usize, 1), c.count());
    c.remove(1, "readme.TXT", true);
    try expect(c.find(1, "ReadMe.TXT", true, &.{}) == null);
    // Without folding, the case counts.
    _ = c.insert(1, "Big", false, &.{ .kind = .file }, &still, 7).?;
    try expect(c.find(1, "big", false, &.{}) == null);
}

test "names: the hash folds case only when asked, at every length, and spreads names alike but for a digit" {
    const pairs = [_][2][]const u8{
        .{ "A", "a" },                                           .{ "ReadMe.TXT", "readme.txt" },
        .{ "LONGER-THAN-16-BYTES.Z", "longer-than-16-bytes.z" }, .{ "@[`{", "@[`{" },
    };
    for (pairs) |p| {
        try expectEqual(names.hashOf(SEED, 9, p[0], true), names.hashOf(SEED, 9, p[1], true));
        if (!std.mem.eql(u8, p[0], p[1])) try expect(names.hashOf(SEED, 9, p[0], false) != names.hashOf(SEED, 9, p[1], false));
    }
    // (`@`, `[`, `` ` `` and `{` are next to the letters: not folded.)
    try expect(names.hashOf(SEED, 9, "@", true) != names.hashOf(SEED, 9, "`", true));
    try expect(names.hashOf(SEED, 9, "[", true) != names.hashOf(SEED, 9, "{", true));
    // The parent counts, and the length (a name of NULs is not the empty
    // one).
    try expect(names.hashOf(SEED, 9, "f", false) != names.hashOf(SEED, 10, "f", false));
    try expect(names.hashOf(SEED, 9, "", false) != names.hashOf(SEED, 9, "\x00", false));
    // 10 000 names of a directory, as a benchmark makes them, over 8192
    // chains: no chain much longer than a random spread gives.
    var load: [8192]u8 = @splat(0);
    var buf: [16]u8 = undefined;
    for (0..10_000) |i| {
        const n = try std.fmt.bufPrint(&buf, "B{d:0>7}", .{i});
        load[names.hashOf(SEED, 1 << 62 | 5, n, false) & (load.len - 1)] += 1;
    }
    var most: u8 = 0;
    for (load) |l| most = @max(most, l);
    try expect(most <= 8);
}

test "names: the hash is keyed: names that share a chain under one key are apart under another, and each cache has its own key" {
    // Pairs of names that go to one chain of 1024 under one key: under
    // another, about one in 1024 of them still does.
    var buf: [16]u8 = undefined;
    var other: [16]u8 = undefined;
    var pairs: usize = 0;
    var still_together: usize = 0;
    for (0..2000) |i| {
        const a = try std.fmt.bufPrint(&buf, "n{d}", .{i});
        const ha = names.hashOf(SEED, 9, a, false) & 1023;
        for (i + 1..2000) |j| {
            const b = try std.fmt.bufPrint(&other, "n{d}", .{j});
            if (names.hashOf(SEED, 9, b, false) & 1023 != ha) continue;
            pairs += 1;
            if (names.hashOf(SEED ^ 1, 9, a, false) & 1023 == names.hashOf(SEED ^ 1, 9, b, false) & 1023) still_together += 1;
        }
    }
    try expect(pairs > 1000);
    try expect(still_together * 100 < pairs);
    var c1: Cache = undefined;
    try c1.init(64);
    defer c1.deinit();
    var c2: Cache = undefined;
    try c2.init(64);
    defer c2.deinit();
    try expect(c1.seed != 0 and c2.seed != 0 and c1.seed != c2.seed);
}

test "names: an insert after a change began is not kept" {
    var c: Cache = undefined;
    try c.init(1024);
    defer c.deinit();
    var gen: std.atomic.Value(u64) = .init(3);
    const seen = gen.load(.acquire);
    // A change of a name began after the filesystem was asked.
    _ = gen.fetchAdd(1, .seq_cst);
    try expect(c.insert(1, "new", false, &.{ .kind = .none }, &gen, seen) == null);
    try expect(c.find(1, "new", false, &.{}) == null);
    try expectEqual(@as(usize, 0), c.count());
}

test "names: the same name put in twice is one entry; a different answer replaces it" {
    var c: Cache = undefined;
    try c.init(1024);
    defer c.deinit();
    const a = c.insert(1, "x", false, &.{ .kind = .directory, .handle = 5 }, &still, 7).?;
    try expectEqual(a, c.insert(1, "x", false, &.{ .kind = .directory, .handle = 5 }, &still, 7).?);
    try expectEqual(@as(usize, 1), c.count());
    const b = c.insert(1, "x", false, &.{ .kind = .file, .handle = 6 }, &still, 7).?;
    try expect(a != b);
    try expectEqual(names.Kind.file, c.find(1, "x", false, &.{}).?.kind);
    try expectEqual(@as(usize, 1), c.count());
    // A link kept without its target, then with it: the second is kept.
    _ = c.insert(1, "l", false, &.{ .kind = .symlink }, &still, 7).?;
    _ = c.insert(1, "l", false, &.{ .kind = .symlink, .target = "/t" }, &still, 7).?;
    var buf: [4]u8 = undefined;
    try expectEqual(@as(?u16, 2), c.find(1, "l", false, &buf).?.target_len);
}

test "names: bounded, those not used lately go first" {
    var c: Cache = undefined;
    // One entry a group.
    try c.init(names.GROUPS);
    defer c.deinit();
    var name_buf: [16]u8 = undefined;
    for (0..2000) |i| {
        const n = try std.fmt.bufPrint(&name_buf, "n{d}", .{i});
        _ = c.insert(1, n, false, &.{ .kind = .file }, &still, 7);
    }
    try expect(c.count() <= names.GROUPS);
    // The clock: a name looked up again since the hand went by stays.
    c.deinit();
    try c.init(names.GROUPS * 4);
    var kept: usize = 0;
    _ = c.insert(9, "hot", false, &.{ .kind = .file }, &still, 7).?;
    for (0..2000) |i| {
        const n = try std.fmt.bufPrint(&name_buf, "c{d}", .{i});
        _ = c.insert(9, n, false, &.{ .kind = .file }, &still, 7);
        if (c.find(9, "hot", false, &.{}) != null) kept += 1;
    }
    try expectEqual(@as(usize, 2000), kept);
}

test "names: an insert into a full group takes another entry, never the one it puts in" {
    var c: Cache = undefined;
    // Two entries a group, and a chain a group: the hand goes down the
    // one chain, newest first, and an entry put in is at its head.
    try c.init(names.GROUPS * 2);
    defer c.deinit();
    try expectEqual(@as(usize, names.GROUPS), c.chains.len);
    var name_buf: [16]u8 = undefined;
    for (0..names.GROUPS) |t| {
        const fresh = try std.fmt.bufPrint(&name_buf, "fresh{d}", .{t});
        const chain = names.hashOf(c.seed, 9, fresh, false) & (c.chains.len - 1);
        // The group full of names nobody looks up.
        var orphans: usize = 0;
        var i: usize = 0;
        while (orphans < 2) : (i += 1) {
            var buf: [24]u8 = undefined;
            const n = try std.fmt.bufPrint(&buf, "o{d}-{d}", .{ t, i });
            if (names.hashOf(c.seed, 5, n, false) & (c.chains.len - 1) != chain) continue;
            _ = c.insert(5, n, false, &.{ .kind = .file }, &still, 7).?;
            orphans += 1;
        }
        // The name just asked for and kept is not what goes for it.
        _ = c.insert(9, fresh, false, &.{ .kind = .file }, &still, 7).?;
        try expect(c.find(9, fresh, false, &.{}) != null and c.count() == 2);
        c.clear();
    }
}

test "names: memory short, entries go; shrink halves; clear empties" {
    var c: Cache = undefined;
    try c.init(1 << 16);
    defer c.deinit();
    var name_buf: [16]u8 = undefined;
    for (0..4000) |i| {
        const n = try std.fmt.bufPrint(&name_buf, "n{d}", .{i});
        _ = c.insert(1, n, false, &.{ .kind = .file }, &still, 7);
    }
    try expectEqual(@as(usize, 4000), c.count());
    c.shrink();
    try expect(c.count() <= 2000 + names.GROUPS);
    HostEnv.low = true;
    for (0..200) |i| {
        const n = try std.fmt.bufPrint(&name_buf, "m{d}", .{i});
        _ = c.insert(1, n, false, &.{ .kind = .file }, &still, 7);
    }
    HostEnv.low = false;
    try expect(c.count() < 2000);
    c.clear();
    try expectEqual(@as(usize, 0), c.count());
    try expectEqual(@as(usize, 0), c.retiredCount());
}

test "names: removed entries are freed after the read sections, in batches" {
    var c: Cache = undefined;
    try c.init(1 << 12);
    defer c.deinit();
    const before = HostEnv.syncs;
    var name_buf: [16]u8 = undefined;
    for (0..1000) |i| {
        const n = try std.fmt.bufPrint(&name_buf, "n{d}", .{i});
        _ = c.insert(1, n, false, &.{ .kind = .file }, &still, 7);
    }
    for (0..1000) |i| {
        const n = try std.fmt.bufPrint(&name_buf, "n{d}", .{i});
        c.remove(1, n, false);
    }
    try expectEqual(@as(usize, 0), c.count());
    // One wait for a batch, not one for each entry.
    try expect(HostEnv.syncs - before <= 1000 / 16);
    try expect(c.retiredCount() <= names.GROUPS * Cache.RETIRE_BATCH);
}

test "names: lookups on several threads while others put in and take out" {
    var c: Cache = undefined;
    try c.init(256);
    defer c.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    var wrong: std.atomic.Value(usize) = .init(0);
    const Reader = struct {
        fn run(cache: *Cache, s: *std.atomic.Value(bool), bad: *std.atomic.Value(usize)) void {
            var buf: [32]u8 = undefined;
            var name_buf: [16]u8 = undefined;
            var i: usize = 0;
            while (!s.load(.acquire)) : (i +%= 1) {
                const n = std.fmt.bufPrint(&name_buf, "n{d}", .{i % 500}) catch unreachable;
                if (cache.find(3, n, false, &buf)) |info| {
                    // Every entry of these names is a link to its own name.
                    const len = info.target_len orelse {
                        _ = bad.fetchAdd(1, .monotonic);
                        continue;
                    };
                    if (info.kind != .symlink or !std.mem.eql(u8, buf[0..len], n)) _ = bad.fetchAdd(1, .monotonic);
                }
            }
        }
    };
    const Writer = struct {
        fn run(cache: *Cache, seed: usize) void {
            var name_buf: [16]u8 = undefined;
            var r = std.Random.DefaultPrng.init(seed);
            for (0..20000) |_| {
                const n = std.fmt.bufPrint(&name_buf, "n{d}", .{r.random().uintLessThan(usize, 500)}) catch unreachable;
                if (r.random().boolean()) {
                    _ = cache.insert(3, n, false, &.{ .kind = .symlink, .target = n }, &still, 7);
                } else cache.remove(3, n, false);
            }
        }
    };
    var readers: [3]std.Thread = undefined;
    for (&readers) |*t| t.* = try std.Thread.spawn(.{}, Reader.run, .{ &c, &stop, &wrong });
    var writers: [2]std.Thread = undefined;
    for (&writers, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Writer.run, .{ &c, i + 1 });
    for (writers) |t| t.join();
    stop.store(true, .release);
    for (readers) |t| t.join();
    try expectEqual(@as(usize, 0), wrong.load(.acquire));
    try expect(c.count() <= 256 + names.GROUPS);
}

// The VFS walking through the cache (`vfs.zig`, `whatAt`)

const vfs = @import("vfs");
const ramfs = @import("ramfs");

const HostBlocks = struct {
    pub fn alloc() ?*[ramfs.BLOCK]u8 {
        return std.testing.allocator.create([ramfs.BLOCK]u8) catch null;
    }
    pub fn free(block: *[ramfs.BLOCK]u8) void {
        std.testing.allocator.destroy(block);
    }
};

const Ram = ramfs.RamFs(HostBlocks);

/// A filesystem in memory behind a `vfs.Fs` that counts how often it is
/// asked what a path is (`what` and the calls it stands for) and for a
/// node (`lookup`, `node_of`).
pub const CountFs = struct {
    ram: Ram,
    whats: usize = 0,
    lookups: usize = 0,
    node_ofs: usize = 0,
    /// The files given handles: a handle is the index here, plus one.
    handles: [64]?*Ram.File = @splat(null),
    /// A handle's file gone (its name unlinked): never given again.
    gone: [64]bool = @splat(false),
    /// The VFS is told that directories have handles that last
    /// (`vfs.Fs.dirs_last`): set before `fs`. (They do: a directory's is
    /// its entry's number, which a rename keeps, and a change is given
    /// it.)
    lasting: bool = false,
    /// A file's node has its handle as its inode number
    /// (`vfs.Fs.ino_handles`): set before `fs`.
    ino_handles: bool = false,

    fn of(ctx: *anyopaque) *CountFs {
        return @ptrCast(@alignCast(ctx));
    }

    const ops: vfs.Ops = .{ .read = readNode };

    fn readNode(_: *const vfs.Node, _: u64, _: []u8) usize {
        return 0;
    }

    fn nodeOf(f: *Ram.File) vfs.Node {
        return .{ .size = f.size, .ctx = @intFromPtr(f), .ops = &ops };
    }

    fn handleOf(self: *CountFs, f: *Ram.File) u64 {
        for (&self.handles, 1..) |*h, i| {
            if (h.* == f and !self.gone[i - 1]) return i;
            if (h.* == null) {
                h.* = f;
                return i;
            }
        }
        return 0;
    }

    fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
        const self = of(ctx);
        self.whats += 1;
        out.* = .{ .kind = .none };
        const info = self.ram.info(path) orelse return;
        switch (info.kind) {
            .file => out.* = .{ .kind = .file, .handle = self.handleOf(self.ram.fileAt(path).?) },
            // (Its entry's number, which a rename keeps: `lasting`.)
            .directory => out.* = .{ .kind = .directory, .handle = self.ram.handleAt(path) },
            .fifo => out.* = .{ .kind = .fifo, .fifo = self.ram.fifoAt(path).? },
            .symlink => {
                const t = self.ram.readlink(path).?;
                const n = @min(t.len, target.len);
                @memcpy(target[0..n], t[0..n]);
                out.* = .{ .kind = .symlink, .target_len = t.len };
            },
        }
    }

    fn nodeOfHandle(ctx: *anyopaque, handle: u64, _: *const vfs.Name) ?vfs.Node {
        const self = of(ctx);
        self.node_ofs += 1;
        if (handle == 0 or handle > self.handles.len or self.gone[handle - 1]) return null;
        return nodeOf(self.handles[handle - 1] orelse return null);
    }

    fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
        const self = of(ctx);
        self.lookups += 1;
        const info = self.ram.info(path) orelse return null;
        if (info.kind != .file) return null;
        return nodeOf(self.ram.fileAt(path).?);
    }

    fn isDir(ctx: *anyopaque, path: []const u8) bool {
        const self = of(ctx);
        self.whats += 1;
        const info = self.ram.info(path) orelse return false;
        return info.kind == .directory;
    }

    fn readlink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
        const self = of(ctx);
        self.whats += 1;
        const t = self.ram.readlink(path) orelse return null;
        const n = @min(t.len, buf.len);
        @memcpy(buf[0..n], t[0..n]);
        return t.len;
    }

    fn fifoAt(ctx: *anyopaque, path: []const u8) ?u64 {
        const self = of(ctx);
        self.whats += 1;
        return self.ram.fifoAt(path);
    }

    fn toVfs(e: ramfs.Error) vfs.Error {
        return switch (e) {
            error.NotFound => error.NotFound,
            error.NotDirectory => error.NotDirectory,
            error.IsDirectory => error.IsDirectory,
            error.Exists => error.Exists,
            error.NotEmpty => error.NotEmpty,
            error.NoSpace => error.NoSpace,
            error.Invalid => error.Invalid,
            error.TooLarge => error.TooLarge,
            error.Stale => error.NotFound, // (`pathOf` says it)
        };
    }

    /// The handle `what` gives what is at `path` now (0: none).
    fn handleNow(self: *CountFs, path: []const u8) u64 {
        const info = self.ram.info(path) orelse return 0;
        return switch (info.kind) {
            .file => self.handleOf(self.ram.fileAt(path).?),
            .directory => self.ram.handleAt(path),
            else => 0,
        };
    }

    /// The path of `at` (by its directory's handle and the name, as a
    /// filesystem that can be changed is given a name), in memory of its
    /// own (`done`): `error.Stale` if what is there is not what the
    /// caller found (`vfs.Name.was`).
    pub fn pathOf(self: *CountFs, at: *const vfs.Name) vfs.ChangeError![]u8 {
        const gpa = std.testing.allocator;
        if (at.name.len == 0) return gpa.dupe(u8, "/") catch error.NoSpace;
        const path = self.ram.pathIn(at.dir, at.name, 0) catch |e| return toVfs(e);
        if (at.was != 0 and self.handleNow(path) != at.was) {
            gpa.free(path);
            return error.Stale;
        }
        return path;
    }

    pub fn done(path: []u8) void {
        std.testing.allocator.free(path);
    }

    fn create(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!vfs.Node {
        const self = of(ctx);
        const path = try self.pathOf(at);
        defer done(path);
        const f = self.ram.create(path) catch |e| return toVfs(e);
        self.ram.release(f); // (its name holds it)
        var node = nodeOf(f);
        if (self.ino_handles) node.ino = self.handleOf(f);
        return node;
    }

    fn mkdir(ctx: *anyopaque, at: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
        const path = try of(ctx).pathOf(at);
        defer done(path);
        of(ctx).ram.mkdirWith(path, mode, uid, gid) catch |e| return toVfs(e);
    }

    fn unlink(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
        const self = of(ctx);
        const path = try self.pathOf(at);
        defer done(path);
        if (self.ram.fileAt(path)) |f| {
            for (self.handles, 0..) |h, i| if (h == f) {
                self.gone[i] = true;
            };
        }
        self.ram.unlink(path) catch |e| return toVfs(e);
    }

    fn rmdir(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
        const path = try of(ctx).pathOf(at);
        defer done(path);
        of(ctx).ram.rmdir(path) catch |e| return toVfs(e);
    }

    fn rename(ctx: *anyopaque, old_at: *const vfs.Name, new_at: *const vfs.Name) vfs.ChangeError!void {
        const self = of(ctx);
        const old = try self.pathOf(old_at);
        defer done(old);
        const new = try self.pathOf(new_at);
        defer done(new);
        if (self.ram.fileAt(new)) |f| {
            for (self.handles, 0..) |h, i| if (h == f) {
                self.gone[i] = true;
            };
        }
        self.ram.rename(old, new) catch |e| return toVfs(e);
    }

    fn symlink(ctx: *anyopaque, at: *const vfs.Name, target: []const u8, uid: u32, gid: u32) vfs.ChangeError!void {
        const path = try of(ctx).pathOf(at);
        defer done(path);
        of(ctx).ram.symlinkWith(path, target, uid, gid) catch |e| return toVfs(e);
    }

    fn mkfifo(ctx: *anyopaque, at: *const vfs.Name, id: u64, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
        const path = try of(ctx).pathOf(at);
        defer done(path);
        of(ctx).ram.mkfifoWith(path, id, mode, uid, gid) catch |e| return toVfs(e);
    }

    fn link(ctx: *anyopaque, old_at: *const vfs.Name, new_at: *const vfs.Name) vfs.ChangeError!void {
        const old = try of(ctx).pathOf(old_at);
        defer done(old);
        const new = try of(ctx).pathOf(new_at);
        defer done(new);
        _ = of(ctx).ram.link(old, new) catch |e| return toVfs(e);
    }

    pub fn fs(self: *CountFs, with_what: bool) vfs.Fs {
        return .{
            .ctx = self,
            .lookup = lookup,
            .is_dir = isDir,
            .readlink = readlink,
            .fifo_at = fifoAt,
            .create = create,
            .mkdir = mkdir,
            .unlink = unlink,
            .rmdir = rmdir,
            .rename = rename,
            .symlink = symlink,
            .mkfifo = mkfifo,
            .link = link,
            .what = if (with_what) what else null,
            .node_of = if (with_what) nodeOfHandle else null,
            .dirs_last = self.lasting,
            .ino_handles = self.ino_handles,
            // Changed by a directory's handle and a name: so only with
            // `what`, which gives the handles.
            .root = if (with_what) ramfs.ROOT else 0,
        };
    }

    pub fn init() CountFs {
        return .{ .ram = .{ .gpa = std.testing.allocator, .blocks_max = 64 } };
    }

    pub fn deinit(self: *CountFs) void {
        self.ram.deinit();
    }
};

/// A cache for the VFS, for one test: `done` when it ends.
pub const Using = struct {
    cache: Cache,

    pub fn start(u: *Using) !void {
        try u.cache.init(4096);
        vfs.unmountAll();
        vfs.useNames(u.cache.interface());
        vfs.useKeeper(u.cache.keeper());
    }

    pub fn done(u: *Using) void {
        vfs.useNames(null);
        vfs.useKeeper(null);
        vfs.unmountAll();
        u.cache.deinit();
    }
};

fn exists(path: []const u8) bool {
    const node = vfs.lookup(path) orelse return false;
    vfs.release(&node);
    return true;
}

test "names in the VFS: a path asked again is answered from the cache" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/etc");
    try vfs.mkdir("/etc/ssl");
    _ = try vfs.create("/etc/ssl/cert");

    try expect(exists("/etc/ssl/cert"));
    const asked = root.whats;
    try expect(asked > 0);
    // Again: the names are kept, and the node comes by its handle.
    try expect(exists("/etc/ssl/cert"));
    try expect(vfs.isDirectory("/etc/ssl"));
    try expect(!vfs.isLink("/etc/ssl/cert"));
    try expect(vfs.fifoAt("/etc/ssl/cert") == null);
    try expectEqual(asked, root.whats);
    try expectEqual(@as(usize, 0), root.lookups);
    try expect(root.node_ofs >= 1);
    // A name that is not there, asked twice: the filesystem once.
    try expect(!exists("/etc/ssl/missing"));
    const after_missing = root.whats;
    try expect(!exists("/etc/ssl/missing"));
    try expect(!vfs.isDirectory("/etc/ssl/missing"));
    try expectEqual(after_missing, root.whats);
    // Below a name that is not there: nothing, without asking.
    try expect(!exists("/etc/ssl/missing/deeper"));
    try expectEqual(after_missing, root.whats);
}

test "names in the VFS: every change of a name is seen at once" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/d");

    // create over a name cached as missing
    try expect(!exists("/d/f"));
    _ = try vfs.create("/d/f");
    try expect(exists("/d/f"));
    // unlink
    try vfs.unlink("/d/f");
    try expect(!exists("/d/f"));
    // mkdir, symlink, a FIFO, link, each over a name cached as missing
    try expect(!vfs.isDirectory("/d/sub"));
    try vfs.mkdir("/d/sub");
    try expect(vfs.isDirectory("/d/sub"));
    try expect(!vfs.isLink("/d/l"));
    try vfs.symlink("/d/l", "sub");
    var buf: [8]u8 = undefined;
    try expectEqual(@as(?usize, 3), vfs.readLink("/d/l", &buf));
    try std.testing.expectEqualStrings("sub", buf[0..3]);
    try expect(vfs.fifoAt("/d/p") == null);
    try vfs.makeFifo("/d/p", 99);
    try expectEqual(@as(?u64, 99), vfs.fifoAt("/d/p"));
    _ = try vfs.create("/d/a");
    try expect(!exists("/d/b"));
    try vfs.link("/d/a", "/d/b");
    try expect(exists("/d/b"));
    // A link replaced by a file of the same name.
    try vfs.unlink("/d/l");
    try expect(vfs.readLink("/d/l", &buf) == null);
    _ = try vfs.create("/d/l");
    try expect(exists("/d/l"));
    try expect(!vfs.isLink("/d/l"));
    // rename of a file: the old name gone, the new one there; and a
    // file renamed over another replaces it.
    try vfs.rename("/d/a", "/d/c");
    try expect(!exists("/d/a"));
    try expect(exists("/d/c"));
    try vfs.rename("/d/c", "/d/b");
    try expect(!exists("/d/c"));
    try expect(exists("/d/b"));
    // rmdir
    try vfs.rmdir("/d/sub");
    try expect(!vfs.isDirectory("/d/sub"));
    try expect(!vfs.isDirectory("/d/sub/x"));
}

test "names in the VFS: a directory renamed takes what is below it along" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/old");
    _ = try vfs.create("/old/f");
    try expect(exists("/old/f"));
    try expect(!exists("/new/f"));
    try vfs.rename("/old", "/new");
    try expect(exists("/new/f"));
    try expect(!exists("/old/f"));
    try expect(!vfs.isDirectory("/old"));
    // A new directory of the old name has nothing of the old one's.
    try vfs.mkdir("/old");
    try expect(!exists("/old/f"));
    // A directory removed and made again: the same.
    try vfs.unlink("/new/f");
    try vfs.rmdir("/new");
    try vfs.mkdir("/new");
    try expect(!exists("/new/f"));
}

test "names in the VFS: mounts come first, and a new mount has names of its own" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    var other = CountFs.init();
    defer other.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/mnt");
    _ = try vfs.create("/mnt/under");
    try expect(exists("/mnt/under"));
    try expect(!vfs.isDirectory("/mnt/sub"));
    // Something mounted at /mnt: its names, not the root's.
    other.ram.release(try other.ram.create("/x"));
    try other.ram.mkdir("/sub");
    try vfs.mount("/mnt", other.fs(true));
    try expect(!exists("/mnt/under"));
    try expect(exists("/mnt/x"));
    try expect(vfs.isDirectory("/mnt/sub"));
    // The mount point, and what leads to a mount, are directories.
    try vfs.mount("/srv/deep", other.fs(true));
    try expect(vfs.isDirectory("/srv"));
    try expect(vfs.kindOf("/srv").mount_below);
    _ = try vfs.unmount("/srv/deep");
    _ = try vfs.unmount("/mnt");
    try expect(exists("/mnt/under"));
    try expect(!exists("/mnt/x"));
    // Mounted again: nothing kept of the first mount is taken for it.
    try vfs.mount("/mnt", other.fs(true));
    const before = other.whats;
    try expect(exists("/mnt/x"));
    try expect(other.whats > before);
}

test "names in the VFS: a filesystem without `what` is asked by its other calls" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(false));
    // (Made in it as it is: without `what`, no handles, and so nothing
    // the VFS could change it by.)
    try root.ram.mkdir("/a");
    try root.ram.symlink("/a/l", "/target");
    root.ram.release(try root.ram.create("/a/f"));
    try std.testing.expectError(error.ReadOnly, vfs.mkdir("/b"));
    var buf: [16]u8 = undefined;
    try expectEqual(@as(?usize, 7), vfs.readLink("/a/l", &buf));
    try expect(exists("/a/f"));
    const asked = root.whats;
    try expectEqual(@as(?usize, 7), vfs.readLink("/a/l", &buf));
    try std.testing.expectEqualStrings("/target", buf[0..7]);
    try expect(vfs.isDirectory("/a"));
    try expectEqual(asked, root.whats);
    // (No handles: a node is the filesystem's `lookup`'s.)
    const lookups = root.lookups;
    try expect(exists("/a/f"));
    try expectEqual(lookups + 1, root.lookups);
}

test "names in the VFS: links followed through the cache, the view asked of every part" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/open");
    try vfs.mkdir("/hidden");
    _ = try vfs.create("/hidden/secret");
    try vfs.symlink("/open/way", "../hidden");
    const View = struct {
        fn allows(_: *const anyopaque, path: []const u8) bool {
            return !std.mem.startsWith(u8, path, "/hidden");
        }
    };
    const view: vfs.Allowed = .{ .ctx = &u, .allows = View.allows };
    var out: [64]u8 = undefined;
    var scratch: [64]u8 = undefined;
    // Cold, then warm: refused both times; without the view, followed.
    for (0..2) |_| {
        try std.testing.expectError(error.NotFound, vfs.followLinksChecked(&out, &scratch, "/open/way/secret", true, view));
        try std.testing.expectEqualStrings("/hidden/secret", try vfs.followLinksChecked(&out, &scratch, "/open/way/secret", true, null));
    }
}

// What is kept of a directory's permission bits and owner
// (`dirattrs.zig`): with its entry, and in a cell.

const dirattrs = @import("vfs").dirattrs;

test "names: a directory's bits and owner are kept with its entry, in place, and say nothing once a change of any directory's began" {
    var c: Cache = undefined;
    try c.init(1024);
    defer c.deinit();
    const id = c.insert(1, "d", false, &.{ .kind = .directory, .handle = 5 }, &still, 7).?;
    // Nothing kept until a walk asked the filesystem.
    try expectEqual(@as(u64, 0), c.find(1, "d", false, &.{}).?.attrs);
    try expect(dirattrs.current(0, 0) == null);
    const stamp = dirattrs.stampNow();
    try expect(stamp != 0);
    c.setAttrs(1, "d", false, 5, dirattrs.word(0o750, stamp), dirattrs.owners(10, 20), &still, 7);
    var got = c.find(1, "d", false, &.{}).?;
    try expectEqual(id, got.id);
    try expectEqual(@as(u64, 0), got.fifo); // (the owner's word is no special file's)
    var kept = dirattrs.current(got.attrs, got.owners).?;
    try expectEqual(@as(u16, 0o750), kept.mode);
    try expectEqual(@as(u32, 10), kept.uid);
    try expectEqual(@as(u32, 20), kept.gid);

    // Not kept: after a change of a name began in the mount, for another
    // handle than the entry's, and what was read at an older stamp than
    // what is there.
    c.setAttrs(1, "d", false, 5, dirattrs.word(0o777, stamp + 1), dirattrs.owners(1, 1), &still, 6);
    c.setAttrs(1, "d", false, 6, dirattrs.word(0o777, stamp + 1), dirattrs.owners(1, 1), &still, 7);
    c.setAttrs(1, "d", false, 5, dirattrs.word(0o777, stamp - 1), dirattrs.owners(1, 1), &still, 7);
    got = c.find(1, "d", false, &.{}).?;
    try expectEqual(dirattrs.word(0o750, stamp), got.attrs);
    try expectEqual(dirattrs.owners(10, 20), got.owners);
    // The same answer put in again is the same entry, with what it keeps.
    try expectEqual(id, c.insert(1, "d", false, &.{ .kind = .directory, .handle = 5 }, &still, 7).?);
    try expectEqual(dirattrs.word(0o750, stamp), c.find(1, "d", false, &.{}).?.attrs);

    // A change of some directory's bits begins: what is kept says
    // nothing from then on, and nothing asked while it is made is to be
    // kept.
    dirattrs.changeBegin();
    try expect(dirattrs.current(got.attrs, got.owners) == null);
    try expectEqual(@as(u64, 0), dirattrs.stampNow());
    dirattrs.changeEnd();
    try expect(dirattrs.current(got.attrs, got.owners) == null);
    const later = dirattrs.stampNow();
    try expect(later > stamp);
    // Asked again and kept, in the same entry.
    c.setAttrs(1, "d", false, 5, dirattrs.word(0o700, later), dirattrs.owners(10, 20), &still, 7);
    got = c.find(1, "d", false, &.{}).?;
    try expectEqual(id, got.id);
    kept = dirattrs.current(got.attrs, got.owners).?;
    try expectEqual(@as(u16, 0o700), kept.mode);

    // Only a directory's: a FIFO's number is its own, a file has none.
    _ = c.insert(1, "pipe", false, &.{ .kind = .fifo, .fifo = 77, .handle = 8 }, &still, 7).?;
    c.setAttrs(1, "pipe", false, 8, dirattrs.word(0o700, later), dirattrs.owners(3, 3), &still, 7);
    try expectEqual(@as(u64, 77), c.find(1, "pipe", false, &.{}).?.fifo);
    try expectEqual(@as(u64, 0), c.find(1, "pipe", false, &.{}).?.attrs);
    c.setAttrs(1, "nothing", false, 8, dirattrs.word(0o700, later), 0, &still, 7); // no entry: nothing done
    // Another directory put at the name is a new entry, with none kept.
    _ = c.insert(1, "d", false, &.{ .kind = .directory, .handle = 6 }, &still, 7).?;
    try expectEqual(@as(u64, 0), c.find(1, "d", false, &.{}).?.attrs);
}

test "names: lookups read a directory's bits and owner as one writer left them, while others write them" {
    var c: Cache = undefined;
    try c.init(1024);
    defer c.deinit();
    _ = c.insert(1, "d", false, &.{ .kind = .directory, .handle = 5 }, &still, 7).?;
    // Each write keeps bits and an owner that go together: the owner's
    // user is the stamp, its group the bits. A reader that got a word of
    // one write and a word of another would see a pair that does not.
    const Shared = struct {
        cache: *Cache,
        stop: std.atomic.Value(bool) = .init(false),
        torn: std.atomic.Value(usize) = .init(0),
        read: std.atomic.Value(usize) = .init(0),
    };
    const Reader = struct {
        fn run(sh: *Shared) void {
            while (!sh.stop.load(.acquire)) {
                const got = sh.cache.find(1, "d", false, &.{}) orelse continue;
                if (got.attrs == 0) continue;
                _ = sh.read.fetchAdd(1, .monotonic);
                const stamp: u32 = @truncate(dirattrs.stampOf(got.attrs));
                const mode: u32 = @truncate(got.attrs & 0o7777);
                if (got.owners != dirattrs.owners(stamp, mode)) _ = sh.torn.fetchAdd(1, .monotonic);
            }
        }
    };
    var sh: Shared = .{ .cache = &c };
    var readers: [3]std.Thread = undefined;
    for (&readers) |*t| t.* = try std.Thread.spawn(.{}, Reader.run, .{&sh});
    var stamp: u32 = 1;
    while (stamp < 200_000 or sh.read.load(.monotonic) < 1000) : (stamp += 1) {
        if (stamp > 20_000_000) break;
        const mode: u16 = @intCast(stamp % 0o7777);
        c.setAttrs(1, "d", false, 5, dirattrs.word(mode, stamp), dirattrs.owners(stamp, mode), &still, 7);
    }
    sh.stop.store(true, .release);
    for (readers) |t| t.join();
    try expectEqual(@as(usize, 0), sh.torn.load(.monotonic));
    try expect(sh.read.load(.monotonic) >= 1000);
}

test "a cell keeps a directory's bits and owner for the walks that come to it by no name" {
    var cell: dirattrs.Cell = .{};
    try expect(cell.read() == null);
    const stamp = dirattrs.stampNow();
    cell.write(dirattrs.word(0o711, stamp), dirattrs.owners(4, 5));
    const kept = cell.read().?;
    try expectEqual(@as(u16, 0o711), kept.mode);
    try expectEqual(@as(u32, 4), kept.uid);
    try expectEqual(@as(u32, 5), kept.gid);
    // What was read at an older stamp does not replace it.
    cell.write(dirattrs.word(0o777, stamp - 1), dirattrs.owners(0, 0));
    try expectEqual(@as(u16, 0o711), cell.read().?.mode);
    // A change of any directory's bits: nothing is said by it until it
    // is written again.
    dirattrs.changeBegin();
    dirattrs.changeEnd();
    try expect(cell.read() == null);
    cell.write(dirattrs.word(0o700, dirattrs.stampNow()), dirattrs.owners(4, 5));
    try expectEqual(@as(u16, 0o700), cell.read().?.mode);
    // Another directory's from now (a mount's place filled again).
    cell.reset();
    try expect(cell.read() == null);

    // Readers and writers at once: a reader gets one writer's two words.
    const Shared = struct {
        cell: *dirattrs.Cell,
        stop: std.atomic.Value(bool) = .init(false),
        torn: std.atomic.Value(usize) = .init(0),
        read: std.atomic.Value(usize) = .init(0),
        next: std.atomic.Value(u32) = .init(1),
    };
    const Run = struct {
        fn reader(sh: *Shared) void {
            while (!sh.stop.load(.acquire)) {
                const s = sh.cell.seq.load(.acquire);
                const w = sh.cell.w.load(.acquire);
                const o = sh.cell.o.load(.acquire);
                if (s & 1 != 0 or sh.cell.seq.load(.acquire) != s or w == 0) continue;
                _ = sh.read.fetchAdd(1, .monotonic);
                const at: u32 = @truncate(dirattrs.stampOf(w));
                if (o != dirattrs.owners(at, @truncate(w & 0o7777))) _ = sh.torn.fetchAdd(1, .monotonic);
            }
        }
        fn writer(sh: *Shared) void {
            while (!sh.stop.load(.acquire)) {
                const at = sh.next.fetchAdd(1, .monotonic);
                const mode: u16 = @intCast(at % 0o7777);
                sh.cell.write(dirattrs.word(mode, at), dirattrs.owners(at, mode));
            }
        }
    };
    var sh: Shared = .{ .cell = &cell };
    var threads: [4]std.Thread = undefined;
    for (threads[0..2]) |*t| t.* = try std.Thread.spawn(.{}, Run.reader, .{&sh});
    for (threads[2..]) |*t| t.* = try std.Thread.spawn(.{}, Run.writer, .{&sh});
    var spins: usize = 0;
    while (sh.read.load(.monotonic) < 100_000 and spins < 1 << 26) : (spins += 1) std.atomic.spinLoopHint();
    sh.stop.store(true, .release);
    for (threads) |t| t.join();
    try expectEqual(@as(usize, 0), sh.torn.load(.monotonic));
    try expect(sh.read.load(.monotonic) > 0);
}
