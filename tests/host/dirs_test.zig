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
