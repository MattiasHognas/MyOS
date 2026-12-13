//! Host tests for held directories (`src/kernel/dirs.zig`): a directory
//! held is the same one after a `rename` of it or of one above it, knows
//! when it was removed, and is read from several threads while others
//! rename it; and that the VFS tells them of its `rename` and `rmdir`.

const std = @import("std");
const vfs = @import("vfs");
const dirs = vfs.dirs;
const fixtures = @import("names_test.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn start() void {
    dirs.use(.{ .gpa = std.testing.allocator });
}

fn done() void {
    dirs.use(null);
}

/// The path of `d` now, and that it is (not) gone.
fn expectAt(d: *const dirs.Dir, path: []const u8, gone: bool) !void {
    var buf: [512]u8 = undefined;
    const now = dirs.copy(d, &buf).?;
    try expectEqualStrings(path, now.text);
    try expectEqual(gone, now.gone);
}

test "held directories: a rename of it and of one above it moves it" {
    start();
    defer done();
    const a = dirs.hold("/a").?;
    defer dirs.release(a);
    const deep = dirs.hold("/a/b/c").?;
    defer dirs.release(deep);
    const beside = dirs.hold("/ab").?;
    defer dirs.release(beside);
    const root = dirs.hold("/").?;
    defer dirs.release(root);
    try expectEqual(@as(usize, 4), dirs.count());

    const before = dirs.seen();
    dirs.moved("/a", "/x");
    try expect(!dirs.still(before));
    try expectAt(a, "/x", false);
    try expectAt(deep, "/x/b/c", false);
    try expectAt(beside, "/ab", false); // (a name that begins alike is another)
    try expectAt(root, "/", false);

    // One below it, to a longer and to a shorter name, and deeper.
    dirs.moved("/x/b", "/x/a-much-longer-name-than-it-had");
    try expectAt(deep, "/x/a-much-longer-name-than-it-had/c", false);
    dirs.moved("/x/a-much-longer-name-than-it-had", "/x/q");
    try expectAt(deep, "/x/q/c", false);
    dirs.moved("/x/q/c", "/c");
    try expectAt(deep, "/c", false);
    try expectAt(a, "/x", false);

    // A rename of a file, or of a directory nobody holds, moves nothing,
    // and is still counted: a path read before it is read again.
    const at = dirs.seen();
    dirs.moved("/elsewhere/f", "/elsewhere/g");
    try expect(!dirs.still(at));
    try expectAt(deep, "/c", false);
}

test "held directories: a path that outgrows its block, many times over" {
    start();
    defer done();
    const d = dirs.hold("/d/e").?;
    defer dirs.release(d);
    var name_buf: [600]u8 = undefined;
    var expect_buf: [700]u8 = undefined;
    var old: []const u8 = "/d";
    var old_buf: [600]u8 = undefined;
    for ([_]usize{ 40, 90, 200, 520, 7, 300 }) |len| {
        name_buf[0] = '/';
        @memset(name_buf[1..len], 'n');
        dirs.moved(old, name_buf[0..len]);
        const want = try std.fmt.bufPrint(&expect_buf, "{s}/e", .{name_buf[0..len]});
        var buf: [700]u8 = undefined;
        try expectEqualStrings(want, dirs.copy(d, &buf).?.text);
        // (Too short a buffer says so.)
        try expect(dirs.copy(d, buf[0 .. want.len - 1]) == null);
        @memcpy(old_buf[0..len], name_buf[0..len]);
        old = old_buf[0..len];
    }
}

test "held directories: removed, and what was where another was moved to" {
    start();
    defer done();
    const gone = dirs.hold("/a/b").?;
    defer dirs.release(gone);
    const again = dirs.hold("/a/b").?; // (a second holder's own object of it)
    defer dirs.release(again);
    const above = dirs.hold("/a").?;
    defer dirs.release(above);

    const before = dirs.seen();
    dirs.removed("/a/b");
    try expect(!dirs.still(before));
    try expectAt(gone, "/a/b", true);
    try expectAt(again, "/a/b", true);
    try expectAt(above, "/a", false);

    // One made there since is another: held, it is not the removed one,
    // and a rename of it leaves the removed one where it was.
    const new = dirs.hold("/a/b").?;
    defer dirs.release(new);
    try expectAt(new, "/a/b", false);
    dirs.moved("/a/b", "/a/n");
    try expectAt(new, "/a/n", false);
    try expectAt(gone, "/a/b", true);

    // A rename of a directory above it takes the removed one along (its
    // `..` is right after).
    dirs.moved("/a", "/z");
    try expectAt(gone, "/z/b", true);
    try expectAt(new, "/z/n", false);
    try expectAt(above, "/z", false);

    // A directory renamed onto an empty one: the one that was there is no
    // more, the one moved there is.
    const target = dirs.hold("/t").?;
    defer dirs.release(target);
    dirs.moved("/z", "/t");
    try expectAt(target, "/t", true);
    try expectAt(above, "/t", false);
    try expectAt(new, "/t/n", false);
}

test "held directories: a removed one does not follow a rename of another made where the one it was in was" {
    start();
    defer done();
    const c = dirs.hold("/a/b/c").?;
    defer dirs.release(c);
    // Removed, then the directory it was in: a new one made at that path
    // and renamed is not the one it was in.
    dirs.removed("/a/b/c");
    dirs.removed("/a/b");
    const b2 = dirs.hold("/a/b").?;
    defer dirs.release(b2);
    dirs.moved("/a/b", "/a/q");
    try expectAt(b2, "/a/q", false);
    try expectAt(c, "/a/b/c", true);
    // Nor does a rename above it take it along any more.
    dirs.moved("/a", "/z");
    try expectAt(c, "/a/b/c", true);
    try expectAt(b2, "/z/q", false);

    // The same where the one it was in had another renamed onto it.
    const d = dirs.hold("/m/n/d").?;
    defer dirs.release(d);
    dirs.removed("/m/n/d");
    dirs.moved("/m/other", "/m/n");
    const n2 = dirs.hold("/m/n").?;
    defer dirs.release(n2);
    dirs.moved("/m/n", "/m/r");
    try expectAt(n2, "/m/r", false);
    try expectAt(d, "/m/n/d", true);

    // While the one it was in is there, it follows a rename of it.
    const e = dirs.hold("/k/l/e").?;
    defer dirs.release(e);
    dirs.removed("/k/l/e");
    dirs.moved("/k/l", "/k/m");
    try expectAt(e, "/k/m/e", true);
}

test "held directories: what stat said of one is asked for with the list's lock let go" {
    const Env = struct {
        var held: bool = false;
        var asked_under: bool = false;
        fn lock(_: *anyopaque) void {
            held = true;
        }
        fn unlock(_: *anyopaque) void {
            held = false;
        }
        fn fill(_: []const u8, out: *[dirs.LAST]u8) bool {
            if (held) asked_under = true;
            @memset(out, 7);
            return true;
        }
    };
    dirs.use(.{ .gpa = std.testing.allocator, .lock = Env.lock, .unlock = Env.unlock });
    defer done();
    const a = dirs.hold("/x").?;
    defer dirs.release(a);
    const again = dirs.hold("/x").?;
    defer dirs.release(again);
    dirs.noteLast("/x", false, null, Env.fill);
    try expect(!Env.asked_under);
    dirs.removed("/x");
    var out: [dirs.LAST]u8 = undefined;
    try expect(dirs.lastOf(a, &out) and out[0] == 7);
    try expect(dirs.lastOf(again, &out) and out[dirs.LAST - 1] == 7);
}

/// A change of a removed directory's kept `stat` for the tests below
/// (`dirs.changeLast`): its first byte set to `to`, if it is `by`.
const Change = struct {
    by: u8,
    to: u8,
    /// What `noted` said.
    noted: ?bool = null,

    fn apply(ctx: *anyopaque, last: *[dirs.LAST]u8, noted: bool) bool {
        const c: *Change = @ptrCast(@alignCast(ctx));
        c.noted = noted;
        if (!noted) @memset(last, c.by);
        if (last[0] != c.by) return false;
        last[0] = c.to;
        return true;
    }

    fn fill(_: []const u8, out: *[dirs.LAST]u8) bool {
        @memset(out, 1);
        return true;
    }
};

test "held directories: a removed one is changed where it is kept, in every object of it" {
    start();
    defer done();
    const a = dirs.hold("/x").?;
    defer dirs.release(a);
    const again = dirs.hold("/x").?;
    defer dirs.release(again);
    const other = dirs.hold("/y").?;
    defer dirs.release(other);

    // Not removed: changed in its filesystem, not here.
    var c: Change = .{ .by = 1, .to = 2 };
    try expectEqual(@as(?bool, null), dirs.changeLast(a, &c, Change.apply));
    try expectEqual(@as(?bool, null), c.noted);

    dirs.noteLast("/x", false, null, Change.fill);
    dirs.removed("/x");
    // A change of one object is a change of the directory: the other
    // object of it says it too; another directory's does not.
    try expectEqual(@as(?bool, true), dirs.changeLast(a, &c, Change.apply));
    try expectEqual(@as(?bool, true), c.noted);
    var out: [dirs.LAST]u8 = undefined;
    try expect(dirs.lastOf(a, &out) and out[0] == 2 and out[1] == 1);
    try expect(dirs.lastOf(again, &out) and out[0] == 2);
    // Decided by what it no longer is: refused, nothing changed.
    c = .{ .by = 1, .to = 3 };
    try expectEqual(@as(?bool, false), dirs.changeLast(again, &c, Change.apply));
    try expect(dirs.lastOf(a, &out) and out[0] == 2);

    // One nobody noted: made up by the change, and kept from then on.
    dirs.removed("/y");
    try expect(!dirs.lastOf(other, &out));
    c = .{ .by = 9, .to = 8 };
    try expectEqual(@as(?bool, true), dirs.changeLast(other, &c, Change.apply));
    try expectEqual(@as(?bool, false), c.noted);
    try expect(dirs.lastOf(other, &out) and out[0] == 8 and out[1] == 9);
    try expect(dirs.lastOf(a, &out) and out[0] == 2);
}

test "held directories: a move by the holder of the lock of the moves is announced under it" {
    const Env = struct {
        var held: bool = false;
        var takes: usize = 0;
        fn lock(_: *anyopaque) void {
            if (held) @panic("taken twice");
            held = true;
            takes += 1;
        }
        fn unlock(_: *anyopaque) void {
            if (!held) @panic("let go of twice");
            held = false;
        }
        fn mine(_: *anyopaque) bool {
            return held;
        }
    };
    dirs.use(.{ .gpa = std.testing.allocator, .moves_lock = Env.lock, .moves_unlock = Env.unlock, .moves_mine = Env.mine });
    defer done();
    // By another: the lock taken for it and let go after.
    dirs.moveBegin();
    try expect(Env.held and dirs.isMoving());
    dirs.moveEnd();
    try expect(!Env.held and !dirs.isMoving());
    try expectEqual(@as(usize, 1), Env.takes);
    // By the holder: not taken again, and still held after.
    dirs.movesLock();
    dirs.moveBegin();
    try expect(dirs.isMoving());
    dirs.moveEnd();
    try expect(Env.held and !dirs.isMoving());
    dirs.movesUnlock();
    try expect(!Env.held);
    try expectEqual(@as(usize, 2), Env.takes);
}

test "held directories: every holder lets go, and the last frees it" {
    start();
    defer done();
    const d = dirs.hold("/held").?;
    _ = dirs.retain(d);
    dirs.release(d);
    try expectEqual(@as(usize, 1), dirs.count());
    try expectAt(d, "/held", false);
    dirs.release(d);
    try expectEqual(@as(usize, 0), dirs.count());
    // (None can be held with nothing to hold them with.)
    dirs.use(null);
    try expect(dirs.hold("/none") == null);
}

test "held directories: the VFS tells them of its rename and rmdir" {
    var u: fixtures.Using = undefined;
    try u.start();
    defer u.done();
    start();
    defer done();
    var root = fixtures.CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/a");
    try vfs.mkdir("/a/b");
    try vfs.mkdir("/a/b/c");
    _ = try vfs.create("/a/f");

    const b = dirs.hold("/a/b").?;
    defer dirs.release(b);
    const c = dirs.hold("/a/b/c").?;
    defer dirs.release(c);

    // A file renamed in the directory above: nothing is held below a
    // file, and nothing moves.
    try vfs.rename("/a/f", "/a/g");
    try expectAt(b, "/a/b", false);
    // The directory itself, then the one above it.
    try vfs.rename("/a/b", "/a/moved");
    try expectAt(b, "/a/moved", false);
    try expectAt(c, "/a/moved/c", false);
    try vfs.rename("/a", "/top");
    try expectAt(b, "/top/moved", false);
    try expectAt(c, "/top/moved/c", false);
    // A rename that fails moves nothing.
    try std.testing.expectError(error.NotFound, vfs.rename("/nothing", "/else"));
    try expectAt(c, "/top/moved/c", false);
    // What the object says is what the filesystem has.
    try expect(vfs.isDirectory("/top/moved/c") and !vfs.isDirectory("/a/b/c"));

    // Removed: the held one says so; one that is not empty is not removed.
    try std.testing.expectError(error.NotEmpty, vfs.rmdir("/top/moved"));
    try expectAt(b, "/top/moved", false);
    try vfs.rmdir("/top/moved/c");
    try expectAt(c, "/top/moved/c", true);
    try expectAt(b, "/top/moved", false);
}

test "held directories: read from several threads while others rename" {
    start();
    defer done();
    // The lock the kernel gives is a mutex; here, a spinning one.
    const Env = struct {
        var flag: std.atomic.Value(bool) = .init(false);
        fn lock(_: *anyopaque) void {
            while (flag.swap(true, .acquire)) std.atomic.spinLoopHint();
        }
        fn unlock(_: *anyopaque) void {
            flag.store(false, .release);
        }
    };
    dirs.use(.{ .gpa = std.testing.allocator, .lock = Env.lock, .unlock = Env.unlock });

    const short = "/s";
    const long = "/a/much/longer/path/than/the/block/it/began/with/has/room/for/so/that/it/grows";
    const d = dirs.hold("/s/leaf").?;
    defer dirs.release(d);

    const Reader = struct {
        fn run(dir: *const dirs.Dir, stop: *std.atomic.Value(bool), reads: *std.atomic.Value(usize), bad: *std.atomic.Value(usize)) void {
            var buf: [256]u8 = undefined;
            while (!stop.load(.acquire)) {
                // As a relative path's base is read: noted, read, used
                // only if still.
                const s = dirs.seen();
                const text = dirs.textOf(dir);
                @memcpy(buf[0..text.len], text);
                const len = text.len;
                if (!dirs.still(s)) continue;
                const got = buf[0..len];
                if (!std.mem.eql(u8, got, short ++ "/leaf") and !std.mem.eql(u8, got, long ++ "/leaf")) _ = bad.fetchAdd(1, .monotonic);
                _ = reads.fetchAdd(1, .monotonic);
            }
        }
    };
    var stop: std.atomic.Value(bool) = .init(false);
    var reads: std.atomic.Value(usize) = .init(0);
    var bad: std.atomic.Value(usize) = .init(0);
    var readers: [3]std.Thread = undefined;
    for (&readers) |*t| t.* = try std.Thread.spawn(.{}, Reader.run, .{ d, &stop, &reads, &bad });
    for (0..20000) |round| {
        if (round % 2 == 0) dirs.moved(short, long) else dirs.moved(long, short);
        // (Others hold and let go meanwhile: the list changes too.)
        if (round % 64 == 0) dirs.release(dirs.hold("/other").?);
    }
    stop.store(true, .release);
    for (readers) |t| t.join();
    try expectEqual(@as(usize, 0), bad.load(.monotonic));
    try expect(reads.load(.monotonic) > 0);
    try expectAt(d, short ++ "/leaf", false);
}

test "held directories: held only if nothing changed in its mount since the walk" {
    start();
    defer done();
    var gen: std.atomic.Value(u64) = .init(4);
    var changing: std.atomic.Value(u32) = .init(0);
    const place: dirs.Place = .{ .slot = 1, .instance = 7, .id = 9, .handle = 3 };

    const d = try dirs.holdAt("/a/b", place, false, &.{ .gen = &gen, .changing = &changing, .seen = 4 });
    try expectEqual(@as(u64, 9), d.place.id);
    try expectEqual(@as(u64, 3), d.place.handle);
    dirs.release(d);
    // A change began since the walk, or is in progress: not held, and
    // nothing is left on the list.
    gen.store(5, .seq_cst);
    try std.testing.expectError(error.Stale, dirs.holdAt("/a/b", place, false, &.{ .gen = &gen, .changing = &changing, .seen = 4 }));
    changing.store(1, .seq_cst);
    try std.testing.expectError(error.Stale, dirs.holdAt("/a/b", place, false, &.{ .gen = &gen, .changing = &changing, .seen = 5 }));
    try expectEqual(@as(usize, 0), dirs.count());
    // With nothing to look at it is held.
    dirs.release(try dirs.holdAt("/a/b", place, false, null));
}

test "held directories: a move in progress is seen by who reads a path" {
    start();
    defer done();
    const d = dirs.hold("/a").?;
    defer dirs.release(d);

    const s = dirs.seen();
    try expect(dirs.steady(s) and !dirs.isMoving());
    dirs.moveBegin();
    // The filesystem may have renamed already: the text is whole
    // (`still`), but not to be asked by (`steady`).
    try expect(dirs.isMoving() and dirs.still(s) and !dirs.steady(s));
    dirs.moved("/a", "/b");
    dirs.moveEnd();
    try expect(!dirs.isMoving() and !dirs.steady(s));
    try expect(dirs.steady(dirs.seen()));
    // A move that was refused changed nothing: what was read is good.
    const t = dirs.seen();
    dirs.moveBegin();
    dirs.moveEnd();
    try expect(dirs.steady(t));
    dirs.awaitMoves();
}

/// A whole move of `/a` to `/b`, begun and ended.
fn wholeMove() void {
    dirs.moveBegin();
    dirs.moved("/a", "/b");
    dirs.moveEnd();
}

test "held directories: a whole move while a reader looks whether all was steady is seen" {
    start();
    defer done();
    const d = dirs.hold("/a").?;
    defer dirs.release(d);

    // A reader read `/a` at `s` and asked its filesystem by it after the
    // move's change; the move ends between the two looks `steady` makes.
    // Its count was read before the texts were rewritten if it came
    // first, and the flag after the move was over: all seemed steady,
    // and the reader went by a path the directory no longer had.
    const s = dirs.seen();
    try expect(!dirs.steadyAround(s, wholeMove));
    try expectAt(d, "/b", false);
    try expect(dirs.steady(dirs.seen()));

    // A move that begins between the two looks, with the flag seen down:
    // its filesystem changes after the flag went up, so after what the
    // reader asked, which was asked by the path the directory had then.
    // Steady, as long as the texts are as they were.
    const t = dirs.seen();
    try expect(dirs.steadyAround(t, beginMove));
    dirs.moveEnd();
    // Once the texts are rewritten too (the filesystem changed
    // meanwhile), the count says so, the move not over yet.
    try expect(!dirs.steadyAround(t, beginAndRewrite));
    try expect(dirs.isMoving());
    dirs.moveEnd();
    try expectAt(d, "/c", false);
    try expect(!dirs.steady(t) and dirs.steady(dirs.seen()));
}

fn beginMove() void {
    dirs.moveBegin();
}

fn beginAndRewrite() void {
    dirs.moveBegin();
    dirs.moved("/b", "/c");
}

test "held directories: what stat said of one is kept when it is removed" {
    start();
    defer done();
    const Fill = struct {
        var calls: usize = 0;
        fn fill(path: []const u8, out: *[dirs.LAST]u8) bool {
            calls += 1;
            @memset(out, @intCast(path.len));
            return true;
        }
        fn none(_: []const u8, _: *[dirs.LAST]u8) bool {
            return false;
        }
    };
    const a = dirs.hold("/dir/a").?;
    defer dirs.release(a);
    const again = dirs.hold("/dir/a").?;
    defer dirs.release(again);
    const other = dirs.hold("/dir/b").?;
    defer dirs.release(other);
    const folded = try dirs.holdAt("/DIR/Name", .{}, true, null);
    defer dirs.release(folded);

    var out: [dirs.LAST]u8 = undefined;
    try expect(!dirs.lastOf(a, &out));
    // Nobody holds it: the filesystem is not asked.
    dirs.noteLast("/dir/c", false, null, Fill.fill);
    try expectEqual(@as(usize, 0), Fill.calls);
    // Asked once for every object of it; others are left alone.
    dirs.noteLast("/dir/a", false, null, Fill.fill);
    dirs.removed("/dir/a");
    try expectEqual(@as(usize, 1), Fill.calls);
    try expect(dirs.lastOf(a, &out) and out[0] == 6 and out[dirs.LAST - 1] == 6);
    try expect(dirs.lastOf(again, &out) and out[0] == 6);
    try expect(!dirs.lastOf(other, &out));
    // One that could not be asked has none.
    dirs.noteLast("/dir/b", false, null, Fill.none);
    dirs.removed("/dir/b");
    try expect(!dirs.lastOf(other, &out));
    try expectAt(other, "/dir/b", true);
    // In a filesystem that finds names in either case, by any spelling;
    // only there.
    dirs.noteLast("/dir/name", false, null, Fill.fill);
    try expect(!dirs.lastOf(folded, &out));
    dirs.noteLast("/dir/name", true, null, Fill.fill);
    dirs.removedAs("/dir/name", true);
    try expect(dirs.lastOf(folded, &out));
    try expectAt(folded, "/DIR/Name", true);
    // And a rename there moves it by any spelling.
    const up = try dirs.holdAt("/Top/In", .{}, true, null);
    defer dirs.release(up);
    dirs.movedAs("/top", "/t", true);
    try expectAt(up, "/t/In", false);
}

/// The path of a directory `depth` deep below `/deep`, into `buf`.
fn deepPath(buf: []u8, depth: usize) []const u8 {
    var len: usize = 0;
    @memcpy(buf[0..5], "/deep");
    len = 5;
    for (0..depth) |i| len += (std.fmt.bufPrint(buf[len..], "/d{d}", .{i}) catch unreachable).len;
    return buf[0..len];
}

var walk_out: [1024]u8 = undefined;
var walk_scratch: [2048]u8 = undefined;

/// `rest` walked from the held directory `d`, which is at `base` now.
fn walkFrom(d: *const dirs.Dir, base: []const u8, rest: []const u8, w: *vfs.Walked) ![]const u8 {
    return walkRead(d, base, dirs.seen(), rest, w);
}

/// `walkFrom` by the path `base` of `d` as it was read at the count `seen`
/// (`dirs.seen`): a reader that read it before a rename.
fn walkRead(d: *const dirs.Dir, base: []const u8, seen: u64, rest: []const u8, w: *vfs.Walked) ![]const u8 {
    var buf: [1024]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ if (base.len == 1) "" else base, rest });
    const from: vfs.From = .of(d, base.len, seen);
    return vfs.walk(&walk_out, &walk_scratch, path, true, null, w, false, &from);
}

test "held directories: a walk from one 30 deep asks the filesystem what one from the root does" {
    var u: fixtures.Using = undefined;
    try u.start();
    defer u.done();
    start();
    defer done();
    var root = fixtures.CountFs.init();
    defer root.deinit();
    root.lasting = true;
    vfs.mountRoot(root.fs(true));
    var buf: [512]u8 = undefined;
    try vfs.mkdir("/deep");
    for (1..31) |depth| try vfs.mkdir(deepPath(&buf, depth));
    const deep_path = deepPath(&buf, 30);
    var file_buf: [512]u8 = undefined;
    _ = try vfs.create(try std.fmt.bufPrint(&file_buf, "{s}/f", .{deep_path}));
    _ = try vfs.create("/f");

    const top = try vfs.holdDir("/", null, true);
    defer dirs.release(top);
    const deep = try vfs.holdDir(deep_path, null, true);
    defer dirs.release(deep);
    try expect(deep.place.id != 0 and deep.place.handle != 0);
    try expectEqual(@as(usize, 2), vfs.heldIn("/"));

    var w: vfs.Walked = undefined;
    // With no name kept: one question for the one name, from either.
    u.cache.clear();
    var asked = root.whats;
    try expectEqualStrings("/f", try walkFrom(top, "/", "f", &w));
    const from_root = root.whats - asked;
    try expect(w.kind == .file);
    asked = root.whats;
    _ = try walkFrom(deep, deep_path, "f", &w);
    try expect(w.kind == .file);
    try expectEqual(from_root, root.whats - asked);
    try expectEqual(@as(usize, 1), from_root);
    // The same path from the root, with no name kept, asks for each.
    u.cache.clear();
    asked = root.whats;
    _ = try vfs.walk(&walk_out, &walk_scratch, file_buf[0 .. deep_path.len + 2], true, null, &w, false, null);
    try expect(root.whats - asked >= 31);
    // With the names kept, neither asks.
    _ = try walkFrom(deep, deep_path, "f", &w);
    _ = try walkFrom(top, "/", "f", &w);
    asked = root.whats;
    _ = try walkFrom(deep, deep_path, "f", &w);
    _ = try walkFrom(top, "/", "f", &w);
    try expectEqual(asked, root.whats);
    // A name that is not there, and one below a file.
    _ = try walkFrom(deep, deep_path, "none/x", &w);
    try expect(w.kind == .none);
    _ = try walkFrom(deep, deep_path, "f/x", &w);
    try expect(w.kind == .none);
}

test "held directories: the names in one stay found by it when one above is renamed" {
    var u: fixtures.Using = undefined;
    try u.start();
    defer u.done();
    start();
    defer done();
    var root = fixtures.CountFs.init();
    defer root.deinit();
    root.lasting = true;
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/a");
    try vfs.mkdir("/a/b");
    _ = try vfs.create("/a/b/f");

    const b = try vfs.holdDir("/a/b", null, true);
    defer dirs.release(b);
    var w: vfs.Walked = undefined;
    // Found from it with no name kept above it; then removed and made
    // again: each change is seen by the next walk from it.
    u.cache.clear();
    try expectEqualStrings("/a/b/f", try walkFrom(b, "/a/b", "f", &w));
    try expect(w.kind == .file);
    // (A last name that is not there is walked to, and is nothing.)
    _ = try walkFrom(b, "/a/b", "g", &w);
    try expect(w.kind == .none);
    try vfs.unlink("/a/b/f");
    _ = try vfs.create("/a/b/g");
    _ = try walkFrom(b, "/a/b", "f", &w);
    try expect(w.kind == .none);
    try expectEqualStrings("/a/b/g", try walkFrom(b, "/a/b", "g", &w));
    try expect(w.kind == .file);

    // The directory above renamed: the object has the new path, and the
    // walk from it finds its names there.
    try vfs.rename("/a", "/moved");
    try expectAt(b, "/moved/b", false);
    try expectEqualStrings("/moved/b/g", try walkFrom(b, "/moved/b", "g", &w));
    try expect(w.kind == .file);
    _ = try walkFrom(b, "/moved/b", "f", &w);
    try expect(w.kind == .none);
    // And what the path from the root says is the same.
    try expect(vfs.isDirectory("/moved/b") and !vfs.isDirectory("/a/b"));
    _ = try vfs.create("/moved/b/h");
    try expectEqualStrings("/moved/b/h", try walkFrom(b, "/moved/b", "h", &w));
    try expect(w.kind == .file);
}

test "held directories: a walk by a path read before a rename keeps nothing of that path as the directory's names" {
    var u: fixtures.Using = undefined;
    try u.start();
    defer u.done();
    start();
    defer done();
    var root = fixtures.CountFs.init();
    defer root.deinit();
    root.lasting = true;
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/a");
    try vfs.mkdir("/a/b");
    _ = try vfs.create("/a/b/f");
    const b = try vfs.holdDir("/a/b", null, true);
    defer dirs.release(b);
    var w: vfs.Walked = undefined;

    // A reader reads the object's path (`still` holds); the directory
    // above is renamed, the change over, before its walk starts; the
    // cache does not have the name (evicted), so the filesystem is asked
    // by the old path, where there is nothing now. The reader's own
    // answer is dropped (`dirs.steady` fails), but nothing of it is kept
    // as a name of the directory: a walk from it finds the file.
    var s = dirs.seen();
    try vfs.rename("/a", "/moved");
    u.cache.clear();
    _ = try walkRead(b, "/a/b", s, "f", &w);
    try expect(!dirs.steady(s));
    try expect(w.kind == .none);
    _ = try walkFrom(b, "/moved/b", "f", &w);
    try expect(w.kind == .file);

    // The mirror: another tree made where it was, with a name the
    // directory does not have. What the old path names is not kept as
    // the directory's.
    s = dirs.seen();
    try vfs.rename("/moved", "/a");
    try vfs.mkdir("/moved");
    try vfs.mkdir("/moved/b");
    _ = try vfs.create("/moved/b/g");
    u.cache.clear();
    _ = try walkRead(b, "/moved/b", s, "g", &w);
    try expect(w.kind == .file);
    _ = try walkFrom(b, "/a/b", "g", &w);
    try expect(w.kind == .none);
    try expect(vfs.kindOf("/moved/b/g").kind == .file and vfs.kindOf("/a/b/g").kind == .none);

    // With no rename since the path was read, the walk starts at the
    // object and keeps what it found: asked once, then from the cache.
    u.cache.clear();
    s = dirs.seen();
    _ = try walkRead(b, "/a/b", s, "f", &w);
    try expect(w.kind == .file);
    const asked = root.whats;
    _ = try walkRead(b, "/a/b", s, "f", &w);
    try expect(w.kind == .file);
    try expectEqual(asked, root.whats);
}

test "held directories: a mount with one held is not unmounted" {
    var u: fixtures.Using = undefined;
    try u.start();
    defer u.done();
    start();
    defer done();
    var root = fixtures.CountFs.init();
    defer root.deinit();
    var other = fixtures.CountFs.init();
    defer other.deinit();
    other.lasting = true;
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/mnt");
    try other.ram.mkdir("/sub");
    try vfs.mount("/mnt", other.fs(true));

    const sub = try vfs.holdDir("/mnt/sub", null, true);
    const top = try vfs.holdDir("/mnt", null, true);
    try expectEqual(@as(usize, 2), vfs.heldIn("/mnt"));
    try expectEqual(@as(usize, 0), vfs.heldIn("/"));
    try std.testing.expectError(error.Busy, vfs.unmount("/mnt"));
    dirs.release(sub);
    try std.testing.expectError(error.Busy, vfs.unmount("/mnt"));
    // One more holder of the same object is the same hold.
    dirs.release(dirs.retain(top));
    try expectEqual(@as(usize, 1), vfs.heldIn("/mnt"));
    dirs.release(top);
    try expectEqual(@as(usize, 0), vfs.heldIn("/mnt"));
    _ = try vfs.unmount("/mnt");
    try expect(vfs.isDirectory("/mnt") and !vfs.isDirectory("/mnt/sub"));
}

// The tree: directories of filesystems whose handles of directories last,
// told of a move by the object, whichever mount the move was made
// through.

/// The way to a directory through a mount at `base`, whose own directory
/// has the handle `handles[0]`.
fn way(base: []const u8, names: []const u8, handles: []const u64) dirs.Chain {
    return .{ .ident = 1, .base = base, .root = handles[0], .names = names, .handles = handles };
}

/// The path of `d` as the tree makes it when asked (`pathOf`), which is
/// the text a walk from it reads (`copy`) too.
fn expectTree(d: *const dirs.Dir, path: []const u8, gone: bool) !void {
    var buf: [256]u8 = undefined;
    const made = dirs.pathOf(d, &buf).?;
    try expectEqualStrings(path, made.text);
    try expectEqual(gone, made.gone);
    try expectAt(d, path, gone);
}

test "held directories: one seen through two mounts is told of a rename through either" {
    start();
    defer done();
    // A volume at /vol (its own directory 1), and its directory /u (2) at
    // /tree as a filesystem of its own: /u/a (3), /u/a/b (4).
    const by_vol = way("/vol", "/u/a/b", &.{ 1, 2, 3, 4 });
    const vol_b = try dirs.holdNode(.{}, &by_vol, null, null);
    defer dirs.release(vol_b);
    const by_tree = way("/tree", "/a/b", &.{ 2, 3, 4 });
    const tree_b = try dirs.holdNode(.{}, &by_tree, null, null);
    defer dirs.release(tree_b);
    try expectTree(vol_b, "/vol/u/a/b", false);
    try expectTree(tree_b, "/tree/a/b", false);
    try std.testing.expectEqualSlices(u64, &.{ 2, 3, 4 }, dirs.handlesOf(tree_b));
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 3, 4 }, dirs.handlesOf(vol_b));

    // `a` renamed through the volume: both follow, the one held through
    // the tree too, though the path the rename was given is not its.
    const before = dirs.seen();
    dirs.movedNode(3, &way("/vol", "/u", &.{ 1, 2 }), "z", 0);
    try expect(!dirs.still(before));
    try expectTree(vol_b, "/vol/u/z/b", false);
    try expectTree(tree_b, "/tree/z/b", false);
    // And through the tree, to a longer name, by a mount it was not
    // held through first.
    dirs.movedNode(3, &way("/tree", "/", &.{2}), "a-name-longer-than-the-block-it-began-in-had-room-for", 0);
    try expectTree(vol_b, "/vol/u/a-name-longer-than-the-block-it-began-in-had-room-for/b", false);
    try expectTree(tree_b, "/tree/a-name-longer-than-the-block-it-began-in-had-room-for/b", false);

    // Out of the tree's reach, through the volume: what is held through
    // the tree says so (and is no path a walk goes by), and comes back.
    dirs.movedNode(3, &way("/vol", "/", &.{1}), "out", 0);
    try expectTree(vol_b, "/vol/out/b", false);
    var buf: [256]u8 = undefined;
    try expect(dirs.pathOf(tree_b, &buf).?.outside);
    try expect(dirs.copy(tree_b, &buf).?.gone);
    try expect(dirs.isOutside(tree_b));
    dirs.movedNode(3, &way("/vol", "/u", &.{ 1, 2 }), "back", 0);
    try expect(!dirs.isOutside(tree_b));
    try expectTree(tree_b, "/tree/back/b", false);

    // Removed: every object of it, through either mount.
    dirs.removedNode(.{ .ident = 1, .handle = 4 });
    try expectTree(vol_b, "/vol/u/back/b", true);
    try expectTree(tree_b, "/tree/back/b", true);
    try expectEqual(dirs.GONE, dirs.handlesOf(tree_b)[2]);
}

test "held directories: in the tree, what a rename puts a directory over is gone, and `..` is the parent" {
    start();
    defer done();
    const by_vol = way("/", "/p/d", &.{ 1, 2, 3 });
    const d = try dirs.holdNode(.{}, &by_vol, null, null);
    defer dirs.release(d);
    const t = try dirs.holdNode(.{}, &way("/", "/t", &.{ 1, 9 }), null, null);
    defer dirs.release(t);
    try expectTree(d, "/p/d", false);
    try expectTree(t, "/t", false);
    // `p` renamed onto the empty `t`: `t` is gone, `d` follows its
    // parent.
    dirs.movedNode(2, &way("/", "/", &.{1}), "t", 9);
    try expectTree(t, "/t", true);
    try expectTree(d, "/t/d", false);
    // `d` removed, then its parent: the handles say which of the two
    // is no more, whatever is made at their paths since.
    dirs.removedNode(.{ .ident = 1, .handle = 3 });
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, dirs.GONE }, dirs.handlesOf(d));
    dirs.removedNode(.{ .ident = 1, .handle = 2 });
    try std.testing.expectEqualSlices(u64, &.{ 1, dirs.GONE, dirs.GONE }, dirs.handlesOf(d));
    try expectTree(d, "/t/d", true);
}

test "held directories: put in the tree only by a walk with no move since, and where the tree has it" {
    start();
    defer done();
    // A move of a directory since the walk began: a directory the tree
    // does not have is not put in it (the walk may be of another's).
    const s = dirs.noteMoves();
    dirs.moved("/elsewhere", "/else");
    try std.testing.expectError(error.Stale, dirs.holdNode(.{}, &way("/", "/a", &.{ 1, 2 }), null, s));
    try expectEqual(@as(usize, 0), dirs.count());
    try expect(!dirs.anyNodes());
    const a = try dirs.holdNode(.{}, &way("/", "/a", &.{ 1, 2 }), null, dirs.noteMoves());
    defer dirs.release(a);
    // What the tree has needs no such look; a walk that found it
    // elsewhere than the tree has it is walked again.
    dirs.moved("/x", "/y");
    const again = try dirs.holdNode(.{}, &way("/", "/a", &.{ 1, 2 }), null, s);
    dirs.release(again);
    try std.testing.expectError(error.Stale, dirs.holdNode(.{}, &way("/", "/b", &.{ 1, 2 }), null, null));
    // From the directory the walk found it in: only if the tree has that
    // one, as far up as the mount's own.
    var near = way("/", "/c", &.{ 2, 5 });
    near.root = 1;
    near.from_parent = true;
    const c = try dirs.holdNode(.{}, &near, null, null);
    defer dirs.release(c);
    try expectTree(c, "/a/c", false);
    near.handles = &.{ 7, 8 };
    try std.testing.expectError(error.Partial, dirs.holdNode(.{}, &near, null, null));
}

test "held directories: the tree keeps what is held and nothing more" {
    start();
    defer done();
    const deep = try dirs.holdNode(.{}, &way("/", "/a/b/c", &.{ 1, 2, 3, 4 }), null, null);
    const mid = try dirs.holdNode(.{}, &way("/", "/a/b", &.{ 1, 2, 3 }), null, null);
    try expect(dirs.anyNodes());
    dirs.release(deep);
    try expect(dirs.hasNode(.{ .ident = 1, .handle = 3 }));
    try expect(!dirs.hasNode(.{ .ident = 1, .handle = 4 }));
    // Moved under a directory the tree did not have: the way there is
    // put in, and goes with the last object below it.
    dirs.movedNode(3, &way("/", "/n/m", &.{ 1, 6, 7 }), "b", 0);
    try expectTree(mid, "/n/m/b", false);
    try expect(dirs.hasNode(.{ .ident = 1, .handle = 7 }));
    try expect(!dirs.hasNode(.{ .ident = 1, .handle = 2 }));
    dirs.release(mid);
    try expect(!dirs.anyNodes());
}

/// The table the VFS takes for the caller's in the tests of mount
/// tables (`vfs.useTables`).
var caller_table: *vfs.mounttable.Table = undefined;

fn callerTable() *vfs.mounttable.Table {
    return caller_table;
}

test "held directories: a mount a view's table unmounts is not, while a directory of it is held" {
    var u: fixtures.Using = undefined;
    try u.start();
    defer u.done();
    start();
    defer done();
    caller_table = vfs.machineTable();
    vfs.useTables(callerTable);
    defer vfs.useTables(null);
    var root = fixtures.CountFs.init();
    defer root.deinit();
    var other = fixtures.CountFs.init();
    defer other.deinit();
    other.lasting = true;
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/mnt");
    try other.ram.mkdir("/sub");
    try vfs.mount("/mnt", other.fs(true));

    // A view's own table, a copy of the machine's: `/mnt` is in both.
    var view: vfs.mounttable.Table = .{};
    try expect(vfs.copyTable(vfs.machineTable(), &view));
    caller_table = &view;
    // A directory of it held (a working directory in the view): the
    // view's unmount is refused, as Linux's `umount` of a busy mount.
    const sub = try vfs.holdDir("/mnt/sub", null, true);
    try std.testing.expectError(error.Busy, vfs.unmountFrom("/mnt"));
    try expect(vfs.isDirectory("/mnt/sub"));
    dirs.release(sub);
    // Let go of: out of the view's table, still in the machine's.
    const gone = try vfs.unmountFrom("/mnt");
    try expect(!gone.last);
    try expect(!vfs.isDirectory("/mnt/sub") and vfs.isDirectory("/mnt"));
    caller_table = vfs.machineTable();
    try expect(vfs.isDirectory("/mnt/sub"));
    vfs.dropTable(&view);
    try expectEqual(@as(usize, 0), vfs.reapGone());
    _ = try vfs.unmount("/mnt");
}
