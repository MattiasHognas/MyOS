//! Host tests for the VFS's path walk (`src/kernel/vfs.zig`, `walk`) and
//! its mount table: a path walked once, a name after another; what the
//! walk found used by the calls after it; the same paths and errors as
//! following links a part at a time, which it replaced; mounts found by
//! reading, held on a count of the walker's own, and unmounted under
//! walks from several threads.

const std = @import("std");
const vfs = @import("vfs");
const names = vfs.names_core;
const fixtures = @import("names_test.zig");

const CountFs = fixtures.CountFs;
const Using = fixtures.Using;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// The cache a test uses, with its lookups counted.
const Counted = struct {
    var inner: names.Interface = undefined;
    var finds: usize = 0;

    fn find(ctx: *anyopaque, parent: u64, name: []const u8, fold: bool, target: []u8) ?names.Info {
        finds += 1;
        return inner.find(ctx, parent, name, fold, target);
    }

    /// Walk through `u`'s cache from now on, counting.
    fn use(u: *Using) void {
        inner = u.cache.interface();
        finds = 0;
        vfs.useNames(.{ .ctx = inner.ctx, .find = find, .insert = inner.insert, .remove = inner.remove, .dropped = inner.dropped });
    }
};

var out_buf: [256]u8 = undefined;
var scratch_buf: [256]u8 = undefined;

fn walkOf(path: []const u8, follow_last: bool, walked: ?*vfs.Walked) ![]const u8 {
    return vfs.walk(&out_buf, &scratch_buf, path, follow_last, null, walked, false, null);
}

test "path walk: one look in the cache a name, and nothing walked again by what follows" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    Counted.use(&u);
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/a");
    try vfs.mkdir("/a/b");
    try vfs.mkdir("/a/b/c");
    _ = try vfs.create("/a/b/c/f");

    var w: vfs.Walked = undefined;
    _ = try walkOf("/a/b/c/f", true, &w); // cold: the filesystem is asked
    const asked = root.whats;
    Counted.finds = 0;
    const text = try walkOf("/a/b/c/f", true, &w);
    try expectEqualStrings("/a/b/c/f", text);
    // Four names, four looks (a part at a time it was ten), and the
    // filesystem not asked.
    try expectEqual(@as(usize, 4), Counted.finds);
    try expectEqual(asked, root.whats);
    try expect(w.kind == .file and w.handle != 0);

    // What the path names, its node and what `stat` needs: by what the
    // walk found, with no look in the cache and no path given to the
    // filesystem.
    try expect(vfs.kindOfWalked(text, &w).kind == .file);
    const node = vfs.lookupWalked(text, &w) orelse return error.TestUnexpectedResult;
    vfs.release(&node);
    var fm: vfs.FileMeta = undefined;
    switch (vfs.statFile(text, &w, &fm)) {
        .node => |n| vfs.release(&n),
        else => return error.TestUnexpectedResult,
    }
    try expectEqual(@as(usize, 4), Counted.finds);
    try expectEqual(asked, root.whats);
    try expectEqual(@as(usize, 0), root.lookups);
    try expectEqual(@as(usize, 2), root.node_ofs);

    // A directory, nothing, and what is below nothing.
    Counted.finds = 0;
    _ = try walkOf("/a/b", true, &w);
    try expect(w.kind == .directory and vfs.kindOfWalked("/a/b", &w).kind == .directory);
    try expectEqual(@as(usize, 2), Counted.finds);
    _ = try walkOf("/a/none/deeper/still", true, &w);
    try expect(w.kind == .none);
    try expect(vfs.lookupWalked("/a/none/deeper/still", &w) == null);
    // A file on the way: nothing below it.
    _ = try walkOf("/a/b/c/f/x", true, &w);
    try expect(vfs.kindOfWalked("/a/b/c/f/x", &w).kind == .none);
    // The root.
    try expectEqualStrings("/", try walkOf("/", true, &w));
    try expect(w.kind == .directory);
    // Without `walked`, a last part not followed is not looked at.
    Counted.finds = 0;
    _ = try walkOf("/a/b/c/f", false, null);
    try expectEqual(@as(usize, 3), Counted.finds);
}

test "path walk: what a walk found is not used once a name changed or the mount went" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    var first = CountFs.init();
    defer first.deinit();
    var second = CountFs.init();
    defer second.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/d");
    _ = try vfs.create("/d/f");
    try vfs.mkdir("/mnt");

    // The file removed after the walk: its handle is not used.
    var w: vfs.Walked = undefined;
    _ = try walkOf("/d/f", true, &w);
    try expect(w.kind == .file);
    try vfs.unlink("/d/f");
    try expect(vfs.lookupWalked("/d/f", &w) == null);
    // Another file by that name: found by the path, not by the old handle.
    _ = try vfs.create("/d/f");
    const made = vfs.lookup("/d/f").?;
    const found = vfs.lookupWalked("/d/f", &w) orelse return error.TestUnexpectedResult;
    try expectEqual(made.ctx, found.ctx);

    // The mount gone after the walk, and another in its slot: the path is
    // walked, in the mount that is there now.
    first.ram.release(try first.ram.create("/x"));
    second.ram.release(try second.ram.create("/y"));
    try vfs.mount("/mnt", first.fs(true));
    _ = try walkOf("/mnt/x", true, &w);
    try expect(w.kind == .file);
    _ = try vfs.unmount("/mnt");
    try expect(vfs.lookupWalked("/mnt/x", &w) == null); // the root's /mnt has no x
    try vfs.mount("/mnt", second.fs(true));
    try expect(vfs.lookupWalked("/mnt/x", &w) == null);
    var fm: vfs.FileMeta = undefined;
    try expect(vfs.statFile("/mnt/x", &w, &fm) == .none);
    _ = try walkOf("/mnt/y", true, &w);
    const y = vfs.lookupWalked("/mnt/y", &w) orelse return error.TestUnexpectedResult;
    vfs.release(&y);
    // A walk's answer given with another path than the one walked: the
    // path is walked.
    try expect(vfs.lookupWalked("/d/f", &w) != null);
}

/// A tree whose directories are found by their handles (`vfs.Fs.what_in`):
/// `/` is 1, `/a` 2, `/a/b` 3, the file `/a/b/f` 4 and the link
/// `/a/l` to `b`. Calls by path and by handle counted apart.
const ByHandle = struct {
    by_path: usize = 0,
    by_handle: usize = 0,
    /// The directories' handles last (`vfs.Fs.dirs_last`).
    lasting: bool = true,

    const Entry = struct { dir: u64, name: []const u8, path: []const u8, what: vfs.What, target: []const u8 = "" };
    const entries = [_]Entry{
        .{ .dir = 1, .name = "a", .path = "/a", .what = .{ .kind = .directory, .handle = 2 } },
        .{ .dir = 2, .name = "b", .path = "/a/b", .what = .{ .kind = .directory, .handle = 3 } },
        .{ .dir = 3, .name = "f", .path = "/a/b/f", .what = .{ .kind = .file, .handle = 4 } },
        .{ .dir = 2, .name = "l", .path = "/a/l", .what = .{ .kind = .symlink, .target_len = 1 }, .target = "b" },
    };

    const ops: vfs.Ops = .{ .read = readNode };

    fn readNode(_: *const vfs.Node, _: u64, _: []u8) usize {
        return 0;
    }

    fn give(e: *const Entry, out: *vfs.What, target: []u8) void {
        out.* = e.what;
        const n = @min(e.target.len, target.len);
        @memcpy(target[0..n], e.target[0..n]);
    }

    fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
        const self: *ByHandle = @ptrCast(@alignCast(ctx));
        self.by_path += 1;
        out.* = .{ .kind = .none };
        if (std.mem.eql(u8, path, "/")) out.* = .{ .kind = .directory, .handle = 1 };
        for (&entries) |*e| if (std.mem.eql(u8, e.path, path)) give(e, out, target);
    }

    fn whatIn(ctx: *anyopaque, dir: u64, name: []const u8, out: *vfs.What, target: []u8) void {
        const self: *ByHandle = @ptrCast(@alignCast(ctx));
        self.by_handle += 1;
        out.* = .{ .kind = .none };
        for (&entries) |*e| if (e.dir == dir and std.mem.eql(u8, e.name, name)) give(e, out, target);
    }

    fn readlink(_: *anyopaque, path: []const u8, buf: []u8) ?usize {
        if (!std.mem.eql(u8, path, "/a/l")) return null;
        buf[0] = 'b';
        return 1;
    }

    fn statfsOf(_: *anyopaque, out: *vfs.Space) void {
        out.* = .{ .magic = 0x5a4f5a4f, .block_size = 512, .blocks = 100, .free = 60, .available = 60, .files = 10, .free_files = 6, .read_only = false };
    }

    fn lookup(_: *anyopaque, path: []const u8) ?vfs.Node {
        if (!std.mem.eql(u8, path, "/a/b/f")) return null;
        return .{ .size = 0, .ctx = 4, .ops = &ops };
    }

    fn fs(self: *ByHandle) vfs.Fs {
        return .{ .ctx = self, .root = 1, .dirs_last = self.lasting, .lookup = lookup, .what = what, .what_in = whatIn, .readlink = readlink, .statfs = statfsOf };
    }
};

test "path walk: a name asked of its directory by the directory's handle, where the filesystem can" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var t: ByHandle = .{};
    vfs.mountRoot(t.fs());

    // Every name asked of the directory it is in, none by its path.
    var w: vfs.Walked = undefined;
    try expectEqualStrings("/a/b/f", try walkOf("/a/b/f", true, &w));
    try expect(w.kind == .file and w.handle == 4);
    try expectEqual(@as(usize, 3), t.by_handle);
    try expectEqual(@as(usize, 0), t.by_path);
    // A link on the way, and what it leads to, the same way.
    try expectEqualStrings("/a/b/f", try walkOf("/a/l/f", true, &w));
    try expect(w.kind == .file and w.handle == 4);
    try expectEqual(@as(usize, 0), t.by_path);
    // What is not there.
    try expectEqual(vfs.Kind{ .kind = .none }, vfs.kindOf("/a/x"));
    try expectEqual(@as(usize, 0), t.by_path);
    // Below a file, the filesystem is asked by the path (it says what is
    // there: `ENOTDIR` is the caller's).
    try expectEqual(vfs.Kind{ .kind = .none }, vfs.kindOf("/a/b/f/g"));
    try expectEqual(@as(usize, 1), t.by_path);
    // Asked again: from the cache of names, the filesystem not asked.
    const asked = t.by_handle;
    try expect(vfs.kindOf("/a/b/f").kind == .file);
    try expectEqual(asked, t.by_handle);

    // A mount below a name makes it a directory only where the
    // filesystem has nothing: below a file the file is what it is (and
    // the table of mounts is not read for it).
    var below: OneFile = .{ .id = 9 };
    try vfs.mount("/a/x/m", below.fs());
    try vfs.mount("/a/b/f/m", below.fs());
    try expect(vfs.kindOf("/a/x").mount_below and vfs.kindOf("/a/x").kind == .none);
    try expect(!vfs.kindOf("/a/b/f").mount_below and vfs.kindOf("/a/b/f").kind == .file);
    try expect(!vfs.kindOf("/a/b").mount_below and vfs.kindOf("/a/b").kind == .directory);
    var walked: vfs.Walked = undefined;
    _ = try walkOf("/a/b/f", true, &walked);
    try expect(!vfs.kindOfWalked("/a/b/f", &walked).mount_below);
    _ = try walkOf("/a/x", true, &walked);
    try expect(vfs.kindOfWalked("/a/x", &walked).mount_below);

    // Handles that do not last: every name by its path, as before.
    vfs.unmountAll();
    var p: ByHandle = .{ .lasting = false };
    vfs.mountRoot(p.fs());
    try expectEqualStrings("/a/b/f", try walkOf("/a/l/f", true, &w));
    try expect(w.kind == .file and w.handle == 4);
    try expectEqual(@as(usize, 0), p.by_handle);
    try expect(p.by_path != 0);
}

test "path walk: from a held directory, each name asked of its directory by the handle" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    vfs.dirs.use(.{ .gpa = std.testing.allocator });
    defer vfs.dirs.use(null);
    var t: ByHandle = .{};
    vfs.mountRoot(t.fs());

    // The directory `/a/b` held: its place is its handle, and a walk
    // from it starts there, with no name above it looked at.
    const b = try vfs.holdDir("/a/b", null, true);
    defer vfs.dirs.release(b);
    try expect(b.place.id != 0 and b.place.handle == 3);

    var w: vfs.Walked = undefined;
    var from: vfs.From = .of(b, "/a/b".len, vfs.dirs.seen());
    // With no name kept: the one name asked of the directory it is in
    // by the directory's handle, none by its path.
    u.cache.clear();
    var asked = t.by_handle;
    try expectEqualStrings("/a/b/f", try vfs.walk(&out_buf, &scratch_buf, "/a/b/f", true, null, &w, false, &from));
    try expect(w.kind == .file and w.handle == 4);
    try expectEqual(asked + 1, t.by_handle);
    try expectEqual(@as(usize, 0), t.by_path);
    // A name that is not there, asked the same way.
    u.cache.clear();
    asked = t.by_handle;
    try expectEqualStrings("/a/b/x", try vfs.walk(&out_buf, &scratch_buf, "/a/b/x", true, null, &w, false, &from));
    try expect(w.kind == .none);
    try expectEqual(asked + 1, t.by_handle);
    try expectEqual(@as(usize, 0), t.by_path);
    // With the name kept: the filesystem not asked again.
    u.cache.clear();
    _ = try vfs.walk(&out_buf, &scratch_buf, "/a/b/f", true, null, &w, false, &from);
    asked = t.by_handle;
    _ = try vfs.walk(&out_buf, &scratch_buf, "/a/b/f", true, null, &w, false, &from);
    try expectEqual(asked, t.by_handle);
    // With no cache of names at all: still by the handle.
    vfs.useNames(null);
    try expectEqualStrings("/a/b/f", try vfs.walk(&out_buf, &scratch_buf, "/a/b/f", true, null, &w, false, &from));
    try expect(w.kind == .file and w.handle == 4);
    try expectEqual(@as(usize, 0), t.by_path);
}

test "path walk: links through mounts, loops, and a last part left alone" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    Counted.use(&u);
    var root = CountFs.init();
    defer root.deinit();
    var other = CountFs.init();
    defer other.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/etc");
    _ = try vfs.create("/etc/motd");
    try vfs.mkdir("/mnt");
    try vfs.symlink("/l1", "mnt/in");
    try vfs.symlink("/loop", "loop");
    try vfs.symlink("/a", "b");
    try vfs.symlink("/b", "a");
    try other.ram.mkdir("/in");
    try other.ram.symlink("/in/up", "../../etc");
    try other.ram.symlink("/in/abs", "/etc/motd");
    try other.ram.symlink("/in/again", "/l1/abs");
    other.ram.release(try other.ram.create("/in/file"));
    try vfs.mount("/mnt", other.fs(true));

    var w: vfs.Walked = undefined;
    // Cold and warm alike.
    for (0..2) |_| {
        // A link into a mount, and a link there back out of it.
        try expectEqualStrings("/etc/motd", try walkOf("/l1/abs", true, &w));
        try expect(w.kind == .file);
        const node = vfs.lookupWalked("/etc/motd", &w) orelse return error.TestUnexpectedResult;
        vfs.release(&node);
        try expectEqualStrings("/etc/motd", try walkOf("/l1/up/motd", true, &w));
        try expectEqualStrings("/etc/motd", try walkOf("/mnt/in/again", true, &w)); // three links
        try expectEqualStrings("/mnt/in/file", try walkOf("/l1/file", true, &w));
        try expect(w.kind == .file);
        const inside = vfs.lookupWalked("/mnt/in/file", &w) orelse return error.TestUnexpectedResult;
        vfs.release(&inside);
        // The last part left alone: the link itself.
        try expectEqualStrings("/mnt/in/abs", try walkOf("/l1/abs", false, &w));
        try expect(w.kind == .symlink and vfs.kindOfWalked("/mnt/in/abs", &w).kind == .symlink);
        try expectEqualStrings("/l1", try walkOf("/l1", false, &w));
        try expect(w.kind == .symlink);
        // The mount point is its filesystem's root: a directory.
        try expectEqualStrings("/mnt", try walkOf("/mnt", true, &w));
        try expect(w.kind == .directory);
        // Loops end, in the middle too.
        try expectError(error.Loop, walkOf("/loop", true, &w));
        try expectError(error.Loop, walkOf("/a", true, &w));
        try expectError(error.Loop, walkOf("/a/x", false, &w));
        try expectEqualStrings("/a", try walkOf("/a", false, &w));
        // `..` is taken out of a path before it is walked (`normalize`):
        // from inside the mount back to the root's names.
        var plain: [64]u8 = undefined;
        const up = try vfs.normalize(&plain, "/mnt/in", "../../etc/motd");
        try expectEqualStrings("/etc/motd", try walkOf(up, true, &w));
        try expect(w.kind == .file);
        const top = try vfs.normalize(&plain, "/mnt/in", "../../../../mnt/in/file");
        try expectEqualStrings("/mnt/in/file", try walkOf(top, true, &w));
        try expect(w.kind == .file);
    }
    // Warm, a path with a link in it is two walks: the names up to the
    // link, then the names of the path the link made.
    Counted.finds = 0;
    _ = try walkOf("/l1/file", true, &w);
    try expectEqual(@as(usize, 1 + 2), Counted.finds); // l1; in, file (mnt is a mount point)
}

test "path walk: a view is asked of every part, the parts a link leads to included" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    var other = CountFs.init();
    defer other.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/open");
    try vfs.mkdir("/hidden");
    try vfs.mkdir("/mnt");
    _ = try vfs.create("/hidden/secret");
    _ = try vfs.create("/open/file");
    try vfs.symlink("/open/way", "../hidden");
    try vfs.symlink("/open/in", "/mnt/shown/file");
    try vfs.symlink("/open/out", "/mnt/kept/file");
    try other.ram.mkdir("/shown");
    try other.ram.mkdir("/kept");
    other.ram.release(try other.ram.create("/shown/file"));
    other.ram.release(try other.ram.create("/kept/file"));
    try vfs.mount("/mnt", other.fs(true));

    const View = struct {
        var asked: usize = 0;
        fn allows(_: *const anyopaque, path: []const u8) bool {
            asked += 1;
            for ([_][]const u8{ "/open", "/mnt/shown" }) |p| {
                if (std.mem.startsWith(u8, path, p) or std.mem.startsWith(u8, p, path)) return true;
            }
            return false;
        }
    };
    const view: vfs.Allowed = .{ .ctx = &u, .allows = View.allows };
    var w: vfs.Walked = undefined;
    for (0..2) |_| {
        try expectError(error.NotFound, vfs.walk(&out_buf, &scratch_buf, "/open/way/secret", true, view, &w, false, null));
        try expectError(error.NotFound, vfs.walk(&out_buf, &scratch_buf, "/hidden", true, view, &w, false, null));
        try expectError(error.NotFound, vfs.walk(&out_buf, &scratch_buf, "/open/out", true, view, &w, false, null));
        // Nothing is told of what was refused.
        try expectEqual(@as(u64, 0), w.instance);
        try expectEqualStrings("/mnt/shown/file", try vfs.walk(&out_buf, &scratch_buf, "/open/in", true, view, &w, false, null));
        try expect(w.kind == .file);
        try expectEqualStrings("/open/out", try vfs.walk(&out_buf, &scratch_buf, "/open/out", false, view, &w, false, null));
        try expect(w.kind == .symlink);
        // Each part once: two of the path, three of the link's.
        View.asked = 0;
        _ = try vfs.walk(&out_buf, &scratch_buf, "/open/in", true, view, &w, false, null);
        try expectEqual(@as(usize, 2 + 3), View.asked);
    }
}

// The same answers as following links a part at a time

/// What `vfs.followLinksChecked` did before a path was walked once:
/// each part's path asked whether it is a link (`vfs.readLink`, a walk
/// from its mount's root each), and the path gone through again from its
/// start after each link.
fn followByParts(out: []u8, scratch: []u8, path: []const u8, follow_last: bool) ![]const u8 {
    @memcpy(out[0..path.len], path);
    var len = path.len;
    var hops: usize = 0;
    outer: while (true) {
        var end: usize = 1;
        while (end < len) {
            end = std.mem.indexOfScalarPos(u8, out[0..len], end, '/') orelse len;
            if (end == len and !follow_last) break;
            const target_len = vfs.readLink(out[0..end], scratch) orelse {
                end += 1;
                continue;
            };
            hops += 1;
            if (hops > vfs.MAX_LINKS) return error.Loop;
            // The link replaced by its target, the rest after it.
            var joined: [512]u8 = undefined;
            var base_buf: [256]u8 = undefined;
            const dir_end = std.mem.lastIndexOfScalar(u8, out[0..end], '/').?;
            const base = if (dir_end == 0) "/" else out[0..dir_end];
            @memcpy(base_buf[0..base.len], base);
            const rest = out[end..len];
            if (target_len + rest.len > scratch.len) return error.NameTooLong;
            @memcpy(joined[0..target_len], scratch[0..target_len]);
            @memcpy(joined[target_len..][0..rest.len], rest);
            const all = joined[0 .. target_len + rest.len];
            if (all.len + base.len > scratch.len) return error.NameTooLong;
            len = (try vfs.normalize(out, base_buf[0..base.len], if (all.len == 0) "." else all)).len;
            continue :outer;
        }
        return out[0..len];
    }
}

const vocabulary = [_][]const u8{ "a", "b", "c", "l", "m", "f", "k" };

/// A path of up to `most` names of the vocabulary; absolute, or relative
/// with `..` among its names (a link's target).
fn randomPath(r: std.Random, buf: []u8, most: usize, target: bool) []const u8 {
    var len: usize = 0;
    const absolute = !target or r.uintLessThan(u8, 4) == 0;
    const parts = 1 + r.uintLessThan(usize, most);
    for (0..parts) |i| {
        if (i != 0 or absolute) {
            buf[len] = '/';
            len += 1;
        }
        const name = if (target and r.uintLessThan(u8, 4) == 0) ".." else vocabulary[r.uintLessThan(usize, vocabulary.len)];
        @memcpy(buf[len..][0..name.len], name);
        len += name.len;
    }
    return buf[0..len];
}

/// Fill the filesystems mounted with directories, files and links at
/// random paths; what cannot be made (its directory is not there) is
/// left out.
fn populate(r: std.Random) void {
    var path_buf: [64]u8 = undefined;
    var target_buf: [64]u8 = undefined;
    for (0..160) |_| {
        const path = randomPath(r, &path_buf, 4, false);
        switch (r.uintLessThan(u8, 8)) {
            0...3 => vfs.mkdir(path) catch {},
            4, 5 => if (vfs.create(path)) |node| vfs.release(&node) else |_| {},
            else => vfs.symlink(path, randomPath(r, &target_buf, 3, true)) catch {},
        }
    }
}

/// Every random path walked both ways: the same path or the same error,
/// and what the walk says the path names is what the VFS says of it.
fn compareWalks(r: std.Random) !void {
    var path_buf: [64]u8 = undefined;
    var old_out: [256]u8 = undefined;
    var old_scratch: [256]u8 = undefined;
    for (0..1500) |_| {
        const path = randomPath(r, &path_buf, 6, false);
        for ([_]bool{ true, false }) |follow_last| {
            var w: vfs.Walked = undefined;
            const new = walkOf(path, follow_last, &w);
            const old = followByParts(&old_out, &old_scratch, path, follow_last);
            if (old) |old_text| {
                const new_text = new catch |e| {
                    std.debug.print("{s}: {s} by parts, {} walked once\n", .{ path, old_text, e });
                    return error.TestUnexpectedResult;
                };
                try expectEqualStrings(old_text, new_text);
                // Without `walked`: the same path.
                try expectEqualStrings(old_text, try walkOf(path, follow_last, null));
                const by_path = vfs.kindOf(old_text);
                const by_walk = vfs.kindOfWalked(old_text, &w);
                if (by_path.kind != by_walk.kind or by_path.fifo != by_walk.fifo or by_path.mount_below != by_walk.mount_below) {
                    std.debug.print("{s} -> {s}: {} by its path, {} by its walk\n", .{ path, old_text, by_path.kind, by_walk.kind });
                    return error.TestUnexpectedResult;
                }
                const a = vfs.lookup(old_text);
                const b = vfs.lookupWalked(old_text, &w);
                try expectEqual(a == null, b == null);
                if (a) |node| try expectEqual(node.ctx, b.?.ctx);
            } else |old_err| {
                try expectError(old_err, new);
            }
        }
    }
}

test "path walk: the same paths, errors and answers as following links a part at a time" {
    // With a cache and without; filesystems that say what a name is in
    // one call, and ones asked by their other calls.
    for ([_]bool{ true, false }) |cached| {
        for ([_]bool{ true, false }) |with_what| {
            for (0..6) |seed| {
                var u: Using = undefined;
                try u.start();
                defer u.done();
                if (!cached) vfs.useNames(null);
                var root = CountFs.init();
                defer root.deinit();
                var one = CountFs.init();
                defer one.deinit();
                var two = CountFs.init();
                defer two.deinit();
                var prng = std.Random.DefaultPrng.init(seed * 4 + @as(u64, @intFromBool(cached)) * 2 + @intFromBool(with_what));
                const r = prng.random();
                vfs.mountRoot(root.fs(with_what));
                // A mount at a name of the root, one deeper (whose way
                // the root may not have), one inside the first.
                try vfs.mount("/m", one.fs(with_what));
                try vfs.mount("/a/m", two.fs(with_what));
                try vfs.mount("/m/k/m", two.fs(with_what));
                populate(r);
                try compareWalks(r);
                // Again, with every name the first round asked kept.
                try compareWalks(r);
            }
        }
    }
}

// The mount table

/// A filesystem with one file, `/x`, that says which it is.
const OneFile = struct {
    id: usize,

    const ops: vfs.Ops = .{ .read = read };

    fn read(_: *const vfs.Node, _: u64, _: []u8) usize {
        return 0;
    }

    fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
        const self: *OneFile = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, path, "/x")) return null;
        return .{ .size = 0, .ctx = self.id, .ops = &ops };
    }

    fn fs(self: *OneFile) vfs.Fs {
        return .{ .ctx = self, .lookup = lookup };
    }
};

fn fileId(path: []const u8) ?usize {
    const node = vfs.lookup(path) orelse return null;
    return node.ctx;
}

test "mounts: paths longer than a slot keeps are told apart" {
    vfs.unmountAll();
    defer vfs.unmountAll();
    var root: OneFile = .{ .id = 1 };
    var first: OneFile = .{ .id = 2 };
    var second: OneFile = .{ .id = 3 };
    var short: OneFile = .{ .id = 4 };
    // The two differ only after the bytes a slot keeps of a path.
    const stem = "/srv/" ++ &@as([60]u8, @splat('n'));
    vfs.mountRoot(root.fs());
    try vfs.mount(stem ++ "/first", first.fs());
    try vfs.mount(stem ++ "/second", second.fs());
    try vfs.mount("/srv/short", short.fs());

    try expectEqual(@as(?usize, 1), fileId("/x"));
    try expectEqual(@as(?usize, 2), fileId(stem ++ "/first/x"));
    try expectEqual(@as(?usize, 3), fileId(stem ++ "/second/x"));
    try expectEqual(@as(?usize, 4), fileId("/srv/short/x"));
    try expectEqual(@as(?usize, null), fileId(stem ++ "/third/x"));
    try expectEqual(@as(?usize, null), fileId(stem ++ "/firs/x"));
    try expectEqual(@as(?usize, null), fileId(stem ++ "/firstly/x"));
    try expectEqual(@as(?usize, null), fileId(stem ++ "/x"));
    try expect(vfs.isMountPoint(stem ++ "/first") and vfs.isMountPoint(stem ++ "/second"));
    try expect(!vfs.isMountPoint(stem) and !vfs.isMountPoint(stem ++ "/third") and !vfs.isMountPoint(stem ++ "/firs"));
    // The way to them is directories, as far as it is the way.
    try expect(vfs.isDirectory(stem) and vfs.isDirectory("/srv") and vfs.isDirectory(stem ++ "/first"));
    try expect(!vfs.isDirectory(stem ++ "x") and !vfs.isDirectory(stem[0 .. stem.len - 1]));
    try expect(vfs.kindOf(stem).mount_below and !vfs.kindOf(stem ++ "/first").mount_below);
    // The walk goes into them.
    var w: vfs.Walked = undefined;
    try expectEqualStrings(stem ++ "/second/x", try walkOf(stem ++ "/second/x", true, &w));
    const node = vfs.lookupWalked(stem ++ "/second/x", &w) orelse return error.TestUnexpectedResult;
    try expectEqual(@as(usize, 3), node.ctx);
    // Unmounting: each by its own path, none while one is below.
    try expectError(error.Busy, vfs.unmount(stem)); // mounts are below it
    try expectError(error.NotMounted, vfs.unmount(stem ++ "/third"));
    try expectEqual(@as(*anyopaque, &second), (try vfs.unmount(stem ++ "/second")).ctx);
    try expectEqual(@as(?usize, null), fileId(stem ++ "/second/x"));
    try expectEqual(@as(?usize, 2), fileId(stem ++ "/first/x"));
    try expectEqual(@as(*anyopaque, &first), (try vfs.unmount(stem ++ "/first")).ctx);
    try expect(!vfs.isDirectory(stem));
}

/// A filesystem that comes and goes under walks: it knows whether it is
/// mounted, and counts the calls that are in it.
const Flicker = struct {
    mounted: std.atomic.Value(bool) = .init(false),
    inside: std.atomic.Value(i32) = .init(0),
    /// Calls that came while it was not mounted.
    wrong: std.atomic.Value(usize) = .init(0),
    calls: std.atomic.Value(usize) = .init(0),

    const ops: vfs.Ops = .{ .read = read };

    fn read(_: *const vfs.Node, _: u64, _: []u8) usize {
        return 0;
    }

    fn enter(self: *Flicker) void {
        _ = self.inside.fetchAdd(1, .seq_cst);
        if (!self.mounted.load(.seq_cst)) _ = self.wrong.fetchAdd(1, .monotonic);
        _ = self.calls.fetchAdd(1, .monotonic);
    }

    fn leave(self: *Flicker) void {
        if (!self.mounted.load(.seq_cst)) _ = self.wrong.fetchAdd(1, .monotonic);
        _ = self.inside.fetchSub(1, .seq_cst);
    }

    fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, _: []u8) void {
        const self: *Flicker = @ptrCast(@alignCast(ctx));
        self.enter();
        defer self.leave();
        out.* = .{ .kind = .none };
        if (std.mem.eql(u8, path, "/d")) out.kind = .directory;
        if (std.mem.eql(u8, path, "/d/f")) out.* = .{ .kind = .file, .handle = 7 };
    }

    fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
        const self: *Flicker = @ptrCast(@alignCast(ctx));
        self.enter();
        defer self.leave();
        if (!std.mem.eql(u8, path, "/d/f")) return null;
        return .{ .size = 0, .ctx = 7, .ops = &ops };
    }

    fn nodeOf(ctx: *anyopaque, handle: u64, _: *const vfs.Name) ?vfs.Node {
        const self: *Flicker = @ptrCast(@alignCast(ctx));
        self.enter();
        defer self.leave();
        if (handle != 7) return null;
        return .{ .size = 0, .ctx = 7, .ops = &ops };
    }

    fn fs(self: *Flicker) vfs.Fs {
        return .{ .ctx = self, .lookup = lookup, .what = what, .node_of = nodeOf };
    }
};

/// A root with the directory `/mnt` and nothing else, for several threads.
const Bare = struct {
    fn what(_: *anyopaque, path: []const u8, out: *vfs.What, _: []u8) void {
        out.* = .{ .kind = if (std.mem.eql(u8, path, "/mnt")) .directory else .none };
    }

    fn lookup(_: *anyopaque, _: []const u8) ?vfs.Node {
        return null;
    }

    var it: u8 = 0;

    fn fs() vfs.Fs {
        return .{ .ctx = &it, .lookup = lookup, .what = what };
    }
};

threadlocal var stripe: usize = 0;

fn stripeOfThread() usize {
    return stripe;
}

test "mounts: a filesystem is never called once it is unmounted, under walks from several threads" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    vfs.useStripes(stripeOfThread);
    defer vfs.useStripes(null);
    var flicker: Flicker = .{};
    vfs.mountRoot(Bare.fs());

    const Walker = struct {
        fn run(id: usize, stop: *std.atomic.Value(bool), found: *std.atomic.Value(usize), bad: *std.atomic.Value(usize)) void {
            stripe = id;
            var out: [64]u8 = undefined;
            var scratch: [64]u8 = undefined;
            var w: vfs.Walked = undefined;
            while (!stop.load(.acquire)) {
                const text = vfs.walk(&out, &scratch, "/mnt/d/f", true, null, &w, false, null) catch {
                    _ = bad.fetchAdd(1, .monotonic);
                    continue;
                };
                // What the walk says is one of the two things the path
                // can be: the mount's file, or nothing (the root's /mnt
                // is empty).
                if (w.kind != .file and w.kind != .none) _ = bad.fetchAdd(1, .monotonic);
                if (vfs.lookupWalked(text, &w)) |node| {
                    if (node.ctx != 7) _ = bad.fetchAdd(1, .monotonic);
                    _ = found.fetchAdd(1, .monotonic);
                }
                // The calls that take a path, too.
                if (vfs.lookup("/mnt/d/f")) |node| {
                    if (node.ctx != 7) _ = bad.fetchAdd(1, .monotonic);
                }
                _ = vfs.isDirectory("/mnt/d");
                _ = vfs.kindOf("/mnt");
            }
        }
    };
    var stop: std.atomic.Value(bool) = .init(false);
    var found: std.atomic.Value(usize) = .init(0);
    var bad: std.atomic.Value(usize) = .init(0);
    var walkers: [4]std.Thread = undefined;
    for (&walkers, 1..) |*t, i| t.* = try std.Thread.spawn(.{}, Walker.run, .{ i, &stop, &found, &bad });

    var unmounted: usize = 0;
    var busy: usize = 0;
    var round: usize = 0;
    // (Bounded well below the 2^22 mounts after which a mount's
    // directories get no lasting ids, `vfs.dirId`: the count is the
    // process's, and later tests count on it.)
    while (round < 2000 or unmounted < 200 or found.load(.monotonic) < 200) : (round += 1) {
        if (round > 200_000) break;
        flicker.mounted.store(true, .seq_cst);
        const seen = found.load(.monotonic);
        try vfs.mount("/mnt", flicker.fs());
        if (round % 8 == 0) std.Thread.yield() catch {};
        // Mostly, a walker finds its file before it goes: `unmount` waits
        // for the calls inside and lets none start, so without this the
        // walkers might never find it mounted. Every eighth round it goes
        // at once, under whatever walks are in it.
        if (round % 8 != 1) {
            var waited: usize = 0;
            while (found.load(.monotonic) == seen and waited < 1 << 20) : (waited += 1) {
                if (waited % 1024 == 1023) std.Thread.yield() catch {};
            }
        }
        while (true) {
            if (vfs.unmount("/mnt")) |_| break else |e| {
                try expectEqual(error.Busy, e);
                busy += 1;
            }
        }
        // Out of the table: no call is in it, and none comes.
        if (flicker.inside.load(.seq_cst) != 0) _ = flicker.wrong.fetchAdd(1, .monotonic);
        flicker.mounted.store(false, .seq_cst);
        unmounted += 1;
    }
    stop.store(true, .release);
    for (walkers) |t| t.join();
    try expectEqual(@as(usize, 0), flicker.wrong.load(.acquire));
    try expectEqual(@as(usize, 0), bad.load(.acquire));
    // The walks did reach the filesystem while it was mounted.
    try expect(flicker.calls.load(.acquire) > 0 and found.load(.acquire) > 0);
    // Every hold was let go: the root can be replaced, which waits for that.
    vfs.mountRoot(Bare.fs());
}

/// The tree of the test of a view that moves, made under `at` ("" for the
/// root): a file, links absolute and relative, out and round, one that
/// loops, and a mount (`other`) with links out of it.
fn movesTree(at: []const u8, other: *CountFs) !void {
    var buf: [64]u8 = undefined;
    const P = struct {
        fn in(b: []u8, prefix: []const u8, rest: []const u8) []const u8 {
            return std.fmt.bufPrint(b, "{s}{s}", .{ prefix, rest }) catch unreachable;
        }
    };
    if (at.len != 0) try vfs.mkdir(at);
    try vfs.mkdir(P.in(&buf, at, "/etc"));
    _ = try vfs.create(P.in(&buf, at, "/etc/motd"));
    try vfs.mkdir(P.in(&buf, at, "/d"));
    try vfs.mkdir(P.in(&buf, at, "/mnt"));
    try vfs.symlink(P.in(&buf, at, "/abs"), "/etc/motd");
    try vfs.symlink(P.in(&buf, at, "/d/rel"), "../etc/motd");
    try vfs.symlink(P.in(&buf, at, "/d/up"), "../../../../outside");
    try vfs.symlink(P.in(&buf, at, "/d/dotdot"), "..");
    try vfs.symlink(P.in(&buf, at, "/loop"), "/loop");
    try other.ram.mkdir("/in");
    other.ram.release(try other.ram.create("/in/file"));
    try other.ram.symlink("/in/back", "/etc/motd");
    try other.ram.symlink("/in/top", "../../..");
    try vfs.mount(P.in(&buf, at, "/mnt"), other.fs(true));
}

/// What a walk came to: its path and what it names, or its error.
const Came = struct {
    text: [64]u8 = undefined,
    len: usize = 0,
    kind: names.Kind = .unknown,
    failed: ?anyerror = null,
};

const moves_paths = [_]struct { []const u8, bool }{
    .{ "/", true },
    .{ "/etc/motd", true },
    .{ "/abs", true },
    .{ "/abs", false },
    .{ "/d/rel", true },
    .{ "/d/up", true },
    .{ "/d/dotdot/etc/motd", true },
    .{ "/loop", true },
    .{ "/mnt/in/file", true },
    .{ "/mnt/in/back", true },
    .{ "/mnt/in/top/etc/motd", true },
    .{ "/outside", true },
    .{ "/nothing/here", true },
};

fn walkCame(path: []const u8, follow_last: bool, allowed: ?vfs.Allowed) Came {
    var c: Came = .{};
    var w: vfs.Walked = undefined;
    const text = vfs.walk(&out_buf, &scratch_buf, path, follow_last, allowed, &w, false, null) catch |e| {
        c.failed = e;
        return c;
    };
    @memcpy(c.text[0..text.len], text);
    c.len = text.len;
    c.kind = w.kind;
    return c;
}

test "path walk in a view with a root of its own: as the same tree mounted at the root" {
    // The model: the tree is the root.
    var model: [moves_paths.len]Came = undefined;
    {
        var u: Using = undefined;
        try u.start();
        defer u.done();
        var root = CountFs.init();
        defer root.deinit();
        var other = CountFs.init();
        defer other.deinit();
        vfs.mountRoot(root.fs(true));
        try movesTree("", &other);
        for (moves_paths, &model) |p, *c| c.* = walkCame(p[0], p[1], null);
    }
    // The same tree at `/j`, shown as `/`, with what lies outside it there
    // to be found if anything led out.
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    var other = CountFs.init();
    defer other.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/etc");
    _ = try vfs.create("/etc/motd");
    _ = try vfs.create("/outside");
    try movesTree("/j", &other);
    const View = struct {
        fn allows(_: *const anyopaque, path: []const u8) bool {
            return under(path, "/j") or under("/j", path);
        }

        fn under(path: []const u8, dir: []const u8) bool {
            return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
        }
    };
    const view: vfs.Allowed = .{ .ctx = &u, .allows = View.allows, .root = "/j" };
    // Cold and warm alike.
    for (0..2) |_| {
        for (moves_paths, model) |p, want| {
            const got = walkCame(p[0], p[1], view);
            if (want.failed) |e| {
                try expectEqual(e, got.failed.?);
                continue;
            }
            try expect(got.failed == null);
            var expected: [80]u8 = undefined;
            const shown = want.text[0..want.len];
            const path = if (shown.len == 1) "/j" else try std.fmt.bufPrint(&expected, "/j{s}", .{shown});
            try expectEqualStrings(path, got.text[0..got.len]);
            try expectEqual(want.kind, got.kind);
        }
    }
    // The model saw the file the links lead to, and nothing outside.
    try expect(model[2].kind == .file and model[11].kind == .none);
    // A link in the root's own path (made after the view was): not
    // followed.
    const linked: vfs.Allowed = .{ .ctx = &u, .allows = View.allows, .root = "/j/d/dotdot" };
    try expectError(error.NotFound, vfs.walk(&out_buf, &scratch_buf, "/etc", true, linked, null, false, null));
    // The root itself, and a path too long once the root is before it.
    try expectEqualStrings("/j", try vfs.walk(&out_buf, &scratch_buf, "/", true, view, null, false, null));
    var small: [8]u8 = undefined;
    try expectError(error.NameTooLong, vfs.walk(&small, &scratch_buf, "/etc/xy", true, view, null, false, null));
}

fn exists(path: []const u8) bool {
    const node = vfs.lookup(path) orelse return false;
    vfs.release(&node);
    return true;
}

test "a change acts on what its walk found: the parent and the last name, and Stale if the name changed" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/d");
    try vfs.mkdir("/e");
    _ = try vfs.create("/d/f");
    _ = try vfs.create("/d/g");
    _ = try vfs.create("/d/a");
    const stale_before = vfs.stale_count.load(.monotonic);

    // The walk hands out the directory the last name is in; none for the
    // root.
    var w: vfs.Walked = undefined;
    _ = try walkOf("/d/f", false, &w);
    try expect(w.kind == .file and w.parent != 0);
    _ = try walkOf("/", false, &w);
    try expectEqual(@as(u64, 0), w.parent);

    // A rename over the name between the walk and the unlink (`rename`
    // racing `unlinkat`): the unlink is refused, and the file that took
    // the name stays.
    _ = try walkOf("/d/f", false, &w);
    try vfs.rename("/d/g", "/d/f");
    try expectError(error.Stale, vfs.unlinkWalked("/d/f", &w));
    try expect(exists("/d/f"));
    try expectEqual(stale_before + 1, vfs.stale_count.load(.monotonic));
    // Walked again, it goes.
    _ = try walkOf("/d/f", false, &w);
    try vfs.unlinkWalked("/d/f", &w);
    try expect(!exists("/d/f"));

    // A change of another name in the mount between: not Stale, and the
    // entry goes by the directory the walk found (the cache says the name
    // is gone at once).
    _ = try walkOf("/d/a", false, &w);
    _ = try vfs.create("/e/x");
    try vfs.unlinkWalked("/d/a", &w);
    try expect(!exists("/d/a"));
    try expectEqual(stale_before + 1, vfs.stale_count.load(.monotonic));

    // Made by the walk's answer: the negative entry goes.
    _ = try walkOf("/d/sub", false, &w);
    try expect(w.kind == .none and w.parent != 0);
    try vfs.mkdirWalked("/d/sub", &w, 0o755, 0, 0);
    try expect(vfs.isDirectory("/d/sub"));
    _ = try walkOf("/d/sub", false, &w);
    try expectError(error.Exists, vfs.mkdirWalked("/d/sub", &w, 0o755, 0, 0));
    _ = try walkOf("/d/l", false, &w);
    try vfs.symlinkWalked("/d/l", &w, "sub", 0, 0);
    var buf: [8]u8 = undefined;
    _ = try walkOf("/d/l", false, &w);
    try expectEqual(@as(?usize, 3), vfs.readLinkWalked("/d/l", &w, &buf));
    try expectEqualStrings("sub", buf[0..3]);

    // A rename: Stale if the old name was taken away and given to
    // another file between, done otherwise.
    _ = try vfs.create("/d/b");
    var nw: vfs.Walked = undefined;
    _ = try walkOf("/d/b", false, &w);
    _ = try walkOf("/e/b", false, &nw);
    try vfs.unlink("/d/b");
    _ = try vfs.create("/d/b");
    try expectError(error.Stale, vfs.renameWalked("/d/b", &w, "/e/b", &nw));
    try expect(exists("/d/b") and !exists("/e/b"));
    _ = try walkOf("/d/b", false, &w);
    _ = try walkOf("/e/b", false, &nw);
    try vfs.renameWalked("/d/b", &w, "/e/b", &nw);
    try expect(!exists("/d/b") and exists("/e/b"));
    // And the new name: what came to be there between is replaced, as
    // Linux's `rename` replaces what it finds there (the filesystem is
    // given the directory and the name, and expects nothing there).
    _ = try walkOf("/e/b", false, &w);
    _ = try walkOf("/e/c", false, &nw);
    _ = try vfs.create("/e/c");
    try vfs.renameWalked("/e/b", &w, "/e/c", &nw);
    try expect(!exists("/e/b") and exists("/e/c"));
    try vfs.rename("/e/c", "/e/b");
    // A link: done by the walks' answers.
    _ = try walkOf("/e/b", false, &w);
    _ = try walkOf("/e/n", false, &nw);
    try vfs.linkWalked("/e/b", &w, "/e/n", &nw);
    try expect(exists("/e/n"));
    // The filesystem's own answers are as they were.
    _ = try walkOf("/d/sub", false, &w);
    try expectError(error.IsDirectory, vfs.unlinkWalked("/d/sub", &w));
    _ = try walkOf("/d/none", false, &w);
    try expectError(error.NotFound, vfs.unlinkWalked("/d/none", &w));
    try expectEqual(stale_before + 2, vfs.stale_count.load(.monotonic));
}

/// The node `path` names now, or null; given back at once (only which
/// file it is matters: `Node.ctx`).
fn fileAt(path: []const u8) ?usize {
    const node = vfs.lookup(path) orelse return null;
    defer vfs.release(&node);
    return node.ctx;
}

test "a file made is kept in the cache of names at once, where no other change came beside it" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    root.ino_handles = true;
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/d");
    try vfs.mkdir("/e");

    // Made by the walk's answer: the next walk to it asks the filesystem
    // nothing, and the node comes by the handle kept.
    var w: vfs.Walked = undefined;
    _ = try walkOf("/d/f", false, &w);
    try expect(w.kind == .none and w.parent != 0);
    const made = try vfs.createWalked("/d/f", &w);
    var asked = root.whats;
    _ = try walkOf("/d/f", false, &w);
    try expect(w.kind == .file and w.handle == made.ino);
    try expectEqual(asked, root.whats);
    try expectEqual(made.ctx, fileAt("/d/f").?);
    try expectEqual(asked, root.whats);
    try expectEqual(@as(usize, 0), root.lookups);

    // Every change of the name after it is seen: unlinked, made again,
    // renamed away, another file renamed over it, a link to it.
    try vfs.unlink("/d/f");
    try expect(fileAt("/d/f") == null);
    _ = try walkOf("/d/f", false, &w);
    const again = try vfs.createWalked("/d/f", &w);
    try expectEqual(again.ctx, fileAt("/d/f").?);
    try vfs.rename("/d/f", "/e/g");
    try expect(fileAt("/d/f") == null);
    try expectEqual(again.ctx, fileAt("/e/g").?);
    _ = try walkOf("/d/k", false, &w);
    const k = try vfs.createWalked("/d/k", &w);
    try expectEqual(k.ctx, fileAt("/d/k").?);
    try vfs.rename("/e/g", "/d/k");
    try expectEqual(again.ctx, fileAt("/d/k").?);
    try vfs.link("/d/k", "/d/n");
    try expectEqual(again.ctx, fileAt("/d/n").?);

    // Another change in the mount between the walk and the making: the
    // name is not kept (the filesystem is asked next time), and is right.
    _ = try walkOf("/d/h", false, &w);
    try vfs.mkdir("/e/sub");
    const h = try vfs.createWalked("/d/h", &w);
    asked = root.whats;
    try expectEqual(h.ctx, fileAt("/d/h").?);
    try expect(root.whats > asked);
    // Made by the path alone: not kept either, and right.
    const p = try vfs.create("/d/p");
    asked = root.whats;
    try expectEqual(p.ctx, fileAt("/d/p").?);
    try expect(root.whats > asked);
    // Where something is: refused, and what is there stays.
    _ = try walkOf("/d/p", false, &w);
    try expectError(error.Exists, vfs.createWalked("/d/p", &w));
    try expectEqual(p.ctx, fileAt("/d/p").?);
}

test "a link's length and target, by a walk that did not follow it: at the root, in a mount's root, below" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    var other = CountFs.init();
    defer other.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/d");
    try vfs.mkdir("/mnt");
    try vfs.symlink("/bin", "usr/bin");
    try vfs.symlink("/d/l", "../etc/motd");
    try other.ram.symlink("/top", "x/y");
    try vfs.mount("/mnt", other.fs(true));

    for ([_]struct { []const u8, []const u8 }{ .{ "/bin", "usr/bin" }, .{ "/d/l", "../etc/motd" }, .{ "/mnt/top", "x/y" } }) |c| {
        const path, const target = c;
        var w: vfs.Walked = undefined;
        var buf: [32]u8 = undefined;
        // `lstat`: the walk leaves the link unfollowed, and the cache
        // keeps it without its target; its length is still right.
        _ = try walkOf(path, false, &w);
        try expect(w.kind == .symlink and w.parent != 0);
        try expectEqual(@as(?usize, target.len), vfs.readLink(path, &.{}));
        // `readlink` by the walk's answer, then `lstat`'s length again,
        // twice: from the cache now.
        _ = try walkOf(path, false, &w);
        const n = vfs.readLinkWalked(path, &w, &buf) orelse return error.TestUnexpectedResult;
        try expectEqualStrings(target, buf[0..n]);
        const asked = root.whats + other.whats;
        try expectEqual(@as(?usize, target.len), vfs.readLink(path, &.{}));
        _ = try walkOf(path, false, &w);
        try expectEqual(@as(?usize, target.len), vfs.readLinkWalked(path, &w, &buf));
        try expectEqual(asked, root.whats + other.whats);
        // A buffer too short: the whole length, the part that fits.
        _ = try walkOf(path, false, &w);
        try expectEqual(@as(?usize, target.len), vfs.readLinkWalked(path, &w, buf[0..2]));
        try expectEqualStrings(target[0..2], buf[0..2]);
    }
}

test "a change by a walk's answer: a directory's entry evicted between is not trusted" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/d");
    _ = try vfs.create("/d/f");
    var w: vfs.Walked = undefined;
    _ = try walkOf("/d/f", false, &w);
    try expect(w.parent != 0);
    // Everything let go of (as eviction does), and the path walked again
    // by another: the directory's entry has another id, and the name an
    // entry under it.
    u.cache.clear();
    try expect(exists("/d/f"));
    try vfs.unlinkWalked("/d/f", &w);
    // The entry walks find went, not only the one under the old id.
    try expect(!exists("/d/f"));
}

/// A filesystem behind a lock: `CountFs`'s calls one at a time, for tests
/// that change names from several threads.
const LockedFs = struct {
    inner: vfs.Fs,
    mu: fixtures.HostEnv.Lock = .{},

    fn of(ctx: *anyopaque) *LockedFs {
        return @ptrCast(@alignCast(ctx));
    }

    fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
        const self = of(ctx);
        const held = self.mu.acquire();
        defer self.mu.release(held);
        return self.inner.lookup(self.inner.ctx, path);
    }

    fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
        const self = of(ctx);
        const held = self.mu.acquire();
        defer self.mu.release(held);
        self.inner.what.?(self.inner.ctx, path, out, target);
    }

    fn nodeOf(ctx: *anyopaque, handle: u64, in: *const vfs.Name) ?vfs.Node {
        const self = of(ctx);
        const held = self.mu.acquire();
        defer self.mu.release(held);
        return self.inner.node_of.?(self.inner.ctx, handle, in);
    }

    fn create(ctx: *anyopaque, path: *const vfs.Name) vfs.ChangeError!vfs.Node {
        const self = of(ctx);
        const held = self.mu.acquire();
        defer self.mu.release(held);
        return self.inner.create.?(self.inner.ctx, path);
    }

    fn mkdir(ctx: *anyopaque, path: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
        const self = of(ctx);
        const held = self.mu.acquire();
        defer self.mu.release(held);
        return self.inner.mkdir.?(self.inner.ctx, path, mode, uid, gid);
    }

    fn unlink(ctx: *anyopaque, path: *const vfs.Name) vfs.ChangeError!void {
        const self = of(ctx);
        const held = self.mu.acquire();
        defer self.mu.release(held);
        return self.inner.unlink.?(self.inner.ctx, path);
    }

    fn fs(self: *LockedFs) vfs.Fs {
        // (By the inner filesystem's directories: its handles.)
        return .{ .ctx = self, .lookup = lookup, .what = what, .node_of = nodeOf, .create = create, .mkdir = mkdir, .unlink = unlink, .root = self.inner.root, .dirs_last = self.inner.dirs_last };
    }
};

test "a change by a walk's answer: changes of other directories of the mount do not make it Stale, from several threads" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    var locked: LockedFs = .{ .inner = root.fs(true) };
    vfs.mountRoot(locked.fs());
    const stale_before = vfs.stale_count.load(.monotonic);

    const Changer = struct {
        fn run(id: usize, rounds: usize, bad: *std.atomic.Value(usize)) void {
            var out: [64]u8 = undefined;
            var scratch: [64]u8 = undefined;
            var name: [32]u8 = undefined;
            var w: vfs.Walked = undefined;
            for (0..rounds) |n| {
                // A file made and taken away in the thread's own
                // directory, each by its walk's answer, as `open` with
                // `O_CREAT` and `unlink` do.
                const path = std.fmt.bufPrint(&name, "/t{d}/f{d}", .{ id, n % 8 }) catch unreachable;
                const made = vfs.walk(&out, &scratch, path, false, null, &w, false, null) catch {
                    _ = bad.fetchAdd(1, .monotonic);
                    continue;
                };
                if (w.kind != .none) _ = bad.fetchAdd(1, .monotonic);
                _ = vfs.createWalked(made, &w) catch {
                    _ = bad.fetchAdd(1, .monotonic);
                    continue;
                };
                const gone = vfs.walk(&out, &scratch, path, false, null, &w, false, null) catch {
                    _ = bad.fetchAdd(1, .monotonic);
                    continue;
                };
                if (w.kind != .file) _ = bad.fetchAdd(1, .monotonic);
                vfs.unlinkWalked(gone, &w) catch {
                    _ = bad.fetchAdd(1, .monotonic);
                };
            }
        }
    };
    const threads = 4;
    for (0..threads) |i| {
        var buf: [8]u8 = undefined;
        try vfs.mkdir(try std.fmt.bufPrint(&buf, "/t{d}", .{i}));
    }
    var bad: std.atomic.Value(usize) = .init(0);
    var changers: [threads]std.Thread = undefined;
    for (&changers, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Changer.run, .{ i, 2000, &bad });
    for (changers) |t| t.join();
    try expectEqual(@as(usize, 0), bad.load(.acquire));
    // 16000 changes, four threads at once in one mount, none refused: a
    // change of another name does not make a walk's answer stale.
    try expectEqual(stale_before, vfs.stale_count.load(.monotonic));
    for (0..threads) |i| for (0..8) |n| {
        var buf: [16]u8 = undefined;
        try expect(!exists(try std.fmt.bufPrint(&buf, "/t{d}/f{d}", .{ i, n })));
    };
}

// A filesystem that goes by directories (`vfs.Fs.root` not 0): a change
// is given the directory's handle and the last name (`vfs.Name`)

const ramfs = @import("ramfs");

/// `CountFs`'s filesystem in memory, its changes by the directory's
/// handle and the name, as `tmpfs.zig` gives them: every entry has a
/// handle of its own that a rename keeps (`ramfs` `handleAt`), and a name
/// that is not the entry its caller found is refused (`error.Stale`).
const DirFs = struct {
    count: CountFs,
    /// `count`'s calls, by the path.
    by_path: vfs.Fs = undefined,
    /// Called once inside the next change, before the filesystem looks at
    /// anything: a change by another that began after this one did and
    /// took the filesystem's turn first.
    first: ?*const fn () void = null,
    /// How often a name was asked by its path (`what`).
    whats: usize = 0,
    /// The directory and name the last change was given.
    last_dir: u64 = 0,
    last_name: [32]u8 = undefined,
    last_len: usize = 0,
    /// A file's node is given by its handle too (`vfs.Fs.node_of`), as
    /// myfs gives it by its inode number: set before `fs`.
    by_handle: bool = false,
    node_ofs: usize = 0,

    fn init(self: *DirFs) void {
        self.* = .{ .count = CountFs.init() };
        self.by_path = self.count.fs(false);
    }

    fn deinit(self: *DirFs) void {
        self.count.deinit();
    }

    fn of(ctx: *anyopaque) *DirFs {
        return @ptrCast(@alignCast(ctx));
    }

    /// The path of `at` now, after whoever was first (`first`); freed by
    /// `done`.
    fn pathOf(self: *DirFs, at: *const vfs.Name) vfs.ChangeError![]u8 {
        if (self.first) |f| {
            self.first = null;
            f();
        }
        self.last_dir = at.dir;
        self.last_len = @min(at.name.len, self.last_name.len);
        @memcpy(self.last_name[0..self.last_len], at.name[0..self.last_len]);
        return self.count.ram.pathIn(at.dir, at.name, at.was) catch |e| switch (e) {
            error.Stale => error.Stale,
            error.NotFound => error.NotFound,
            error.NotDirectory => error.NotDirectory,
            else => error.NoSpace,
        };
    }

    fn done(path: []u8) void {
        std.testing.allocator.free(path);
    }

    /// `at` as the counting filesystem under it is given it: by the same
    /// directory and name, what is there looked at already (`pathOf`).
    fn inner(at: *const vfs.Name) vfs.Name {
        return .{ .dir = at.dir, .name = at.name };
    }

    fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
        const self = of(ctx);
        self.whats += 1;
        out.* = .{ .kind = .none };
        const info = self.count.ram.info(path) orelse return;
        defer out.handle = self.count.ram.handleAt(path);
        switch (info.kind) {
            .file => out.kind = .file,
            .directory => out.kind = .directory,
            .fifo => out.* = .{ .kind = .fifo, .fifo = self.count.ram.fifoAt(path).? },
            .symlink => {
                const t = self.count.ram.readlink(path).?;
                const n = @min(t.len, target.len);
                @memcpy(target[0..n], t[0..n]);
                out.* = .{ .kind = .symlink, .target_len = t.len };
            },
        }
    }

    fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
        const self = of(ctx);
        return self.by_path.lookup(self.by_path.ctx, path);
    }

    fn create(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!vfs.Node {
        const self = of(ctx);
        const path = try self.pathOf(at);
        defer done(path);
        return self.by_path.create.?(self.by_path.ctx, &inner(at));
    }

    fn mkdir(ctx: *anyopaque, at: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
        const self = of(ctx);
        const path = try self.pathOf(at);
        defer done(path);
        return self.by_path.mkdir.?(self.by_path.ctx, &inner(at), mode, uid, gid);
    }

    fn unlink(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
        const self = of(ctx);
        const path = try self.pathOf(at);
        defer done(path);
        return self.by_path.unlink.?(self.by_path.ctx, &inner(at));
    }

    fn rmdir(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
        const self = of(ctx);
        const path = try self.pathOf(at);
        defer done(path);
        return self.by_path.rmdir.?(self.by_path.ctx, &inner(at));
    }

    fn rename(ctx: *anyopaque, old: *const vfs.Name, new: *const vfs.Name) vfs.ChangeError!void {
        const self = of(ctx);
        const from = try self.pathOf(old);
        defer done(from);
        const to = try self.pathOf(new);
        defer done(to);
        return self.by_path.rename.?(self.by_path.ctx, &inner(old), &inner(new));
    }

    fn link(ctx: *anyopaque, old: *const vfs.Name, new: *const vfs.Name) vfs.ChangeError!void {
        const self = of(ctx);
        const from = try self.pathOf(old);
        defer done(from);
        const to = try self.pathOf(new);
        defer done(to);
        return self.by_path.link.?(self.by_path.ctx, &inner(old), &inner(new));
    }

    fn setMode(ctx: *anyopaque, at: *const vfs.Name, mode: u16) vfs.ChangeError!void {
        const self = of(ctx);
        const path = try self.pathOf(at);
        defer done(path);
        self.count.ram.setMode(path, mode) catch return error.Invalid;
    }

    fn modeOf(ctx: *anyopaque, path: []const u8) ?u16 {
        return of(ctx).count.ram.modeOf(path);
    }

    const File = @FieldType(CountFs, "ram").File;

    /// A file's node, which is cut where it is (`truncate`).
    const file_ops: vfs.Ops = .{ .read = readNone, .truncate = cut };

    fn readNone(_: *const vfs.Node, _: u64, _: []u8) usize {
        return 0;
    }

    fn cut(node: *const vfs.Node, size: u64) vfs.Error!void {
        const f: *File = @ptrFromInt(node.ctx);
        f.size = size;
    }

    /// `vfs.Fs.node_of`: the file whose entry's handle is `h`, as long as
    /// it has that name (`by_handle`).
    fn nodeOf(ctx: *anyopaque, h: u64, _: *const vfs.Name) ?vfs.Node {
        const self = of(ctx);
        self.node_ofs += 1;
        for (self.count.ram.entries.items) |e| {
            if (e.seq != h) continue;
            const f = e.file orelse return null;
            return .{ .size = f.size, .ctx = @intFromPtr(f), .ops = &file_ops };
        }
        return null;
    }

    fn fs(self: *DirFs) vfs.Fs {
        return .{
            .ctx = self,
            .root = ramfs.ROOT,
            .lookup = lookup,
            .what = what,
            .node_of = if (self.by_handle) nodeOf else null,
            .create = create,
            .mkdir = mkdir,
            .unlink = unlink,
            .rmdir = rmdir,
            .rename = rename,
            .link = link,
            .set_mode = setMode,
            .mode_of = modeOf,
            .dirs_last = self.count.lasting,
        };
    }

    /// The size of the file at `path`.
    fn sizeAt(self: *DirFs, path: []const u8) ?u64 {
        const f = self.count.ram.fileAt(path) orelse return null;
        return f.size;
    }

    fn handle(self: *DirFs, path: []const u8) u64 {
        return self.count.ram.handleAt(path);
    }

    fn lastName(self: *const DirFs) []const u8 {
        return self.last_name[0..self.last_len];
    }
};

/// What another does in the middle of a test's change (`DirFs.first`).
const Meanwhile = struct {
    fn moveAbove() void {
        vfs.rename("/b", "/c") catch @panic("rename");
    }
    fn renameOver() void {
        vfs.rename("/d/g", "/d/f") catch @panic("rename");
    }
    fn madeAgain() void {
        vfs.unlink("/d/a") catch @panic("unlink");
        _ = vfs.create("/d/a") catch @panic("create");
    }
    fn makeIt() void {
        vfs.mkdir("/d/n") catch @panic("mkdir");
    }
};

test "a filesystem is given the directory and the last name: a directory above renamed between the walk and the change" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    // (Its directories' names kept by their handles, as myfs's.)
    root.count.lasting = true;
    vfs.mountRoot(root.fs());
    try vfs.mkdir("/a");
    try vfs.mkdir("/a/d");
    _ = try vfs.create("/a/d/f");
    const stale_before = vfs.stale_count.load(.monotonic);

    // What the filesystem is given: the handle of the directory the walk
    // found the name in and the name, at any depth; its own root's for a
    // name at the top.
    var w: vfs.Walked = undefined;
    _ = try walkOf("/a/d/f", false, &w);
    try expectEqual(root.handle("/a/d"), w.dir);
    try vfs.setModeWalked("/a/d/f", &w, 0o640);
    try expectEqual(root.handle("/a/d"), root.last_dir);
    try expectEqualStrings("f", root.lastName());
    try vfs.mkdir("/top");
    try expectEqual(ramfs.ROOT, root.last_dir);
    try expectEqualStrings("top", root.lastName());
    try vfs.rmdir("/top");
    // By the path alone (no walk's answer): the directory the path names.
    try vfs.setMode("/a/d/f", 0o600);
    try expectEqual(root.handle("/a/d"), root.last_dir);
    try expectEqual(@as(?u16, 0o600), vfs.modeOf("/a/d/f"));

    // The directory above renamed after the walk, before the change
    // began: the change is made of the file the walk found, in the
    // directory it found, where it is now, as Linux acts in the directory
    // its walk holds; nothing is looked up by the path again. Walked
    // again, there is no such file.
    _ = try walkOf("/a/d/f", false, &w);
    try vfs.rename("/a", "/b");
    try vfs.unlinkWalked("/a/d/f", &w);
    try expect(!exists("/b/d/f"));
    try expectEqual(stale_before, vfs.stale_count.load(.monotonic));
    _ = try walkOf("/a/d/f", false, &w);
    try expectError(error.NotFound, vfs.unlinkWalked("/a/d/f", &w));
    _ = try vfs.create("/b/d/f");

    // Another tree put where the old one was, with a file of the same
    // name: the walk's answer is of the file that moved, and the one the
    // path names now is not taken for it.
    _ = try walkOf("/b/d/f", false, &w);
    try vfs.rename("/b", "/c");
    try vfs.mkdir("/b");
    try vfs.mkdir("/b/d");
    _ = try vfs.create("/b/d/f");
    try vfs.unlinkWalked("/b/d/f", &w);
    try expect(exists("/b/d/f") and !exists("/c/d/f"));
    try vfs.rmdir("/c/d");
    try vfs.rmdir("/c");

    // The directory above renamed once the change began (its filesystem
    // not yet looking): the change is made in the directory the walk
    // found, where it is now, as Linux makes it in the directory it
    // holds; nothing is made or taken away under the old path.
    _ = try walkOf("/b/d/f", false, &w);
    root.first = Meanwhile.moveAbove;
    try vfs.unlinkWalked("/b/d/f", &w);
    try expect(!exists("/c/d/f") and !exists("/b/d/f"));
    try expect(vfs.isDirectory("/c/d") and !vfs.isDirectory("/b"));
    try vfs.rename("/c", "/b");
    _ = try walkOf("/b/d/n", false, &w);
    try expect(w.kind == .none);
    root.first = Meanwhile.moveAbove;
    try vfs.mkdirWalked("/b/d/n", &w, 0o755, 0, 0);
    try expect(vfs.isDirectory("/c/d/n") and !vfs.isDirectory("/b"));
    // A directory that went altogether: nothing is made in it.
    _ = try walkOf("/c/d/n/x", false, &w);
    try vfs.rmdir("/c/d/n");
    try expectError(error.NotFound, vfs.mkdirWalked("/c/d/n/x", &w, 0o755, 0, 0));
    try expect(!exists("/c/d/n") and !vfs.isDirectory("/c/d/n"));

    // Renamed before the change began, the name kept as nothing by the
    // walk under the directory's handle: once made, it is found where the
    // directory is.
    _ = try walkOf("/c/d/y", false, &w);
    try expect(w.kind == .none and !vfs.isDirectory("/c/d/y"));
    try vfs.rename("/c", "/e");
    try vfs.mkdirWalked("/c/d/y", &w, 0o755, 0, 0);
    try expect(vfs.isDirectory("/e/d/y"));
    // And the name's entry goes by the directory's handle alone: nothing
    // is asked of the filesystem by the path for it (the path's
    // directories are not in the cache after the rename).
    _ = try walkOf("/e/d/z", false, &w);
    try expect(w.kind == .none);
    try vfs.rename("/e", "/g");
    const asked = root.whats;
    try vfs.mkdirWalked("/e/d/z", &w, 0o755, 0, 0);
    try expectEqual(asked, root.whats);
    try expect(vfs.isDirectory("/g/d/z"));
}

test "a filesystem is given the directory and the last name: another directory put where the walk's was is never taken for it" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    vfs.mountRoot(root.fs());
    try vfs.mkdir("/a");
    try vfs.mkdir("/a/b");
    _ = try vfs.create("/a/b/g");

    // A name to be made: the directory the walk found its place in is
    // renamed and another made at its path before the change begins.
    // Made in the walk's directory, where it is now (as Linux makes it in
    // the directory its walk holds), and nothing in the other.
    var w: vfs.Walked = undefined;
    _ = try walkOf("/a/b/f", false, &w);
    try expect(w.kind == .none);
    try expectEqual(root.handle("/a/b"), w.dir);
    try vfs.rename("/a/b", "/a/c");
    try vfs.mkdir("/a/b");
    _ = try vfs.createWalked("/a/b/f", &w);
    try expect(!exists("/a/b/f") and exists("/a/c/f"));
    try expectError(error.Exists, vfs.mkdirWalked("/a/b/f", &w, 0o755, 0, 0));
    try vfs.unlink("/a/c/f");
    // Walked again, it is made where the path names now.
    _ = try walkOf("/a/b/f", false, &w);
    _ = try vfs.createWalked("/a/b/f", &w);
    try expect(exists("/a/b/f") and !exists("/a/c/f"));

    // A file asked for by the path after the walk (a change of a name
    // came between): the file of the directory now at the path is not
    // taken for the walk's.
    _ = try walkOf("/a/c/g", false, &w);
    try expect(w.kind == .file);
    try vfs.rename("/a/c", "/a/d");
    try vfs.mkdir("/a/c");
    _ = try vfs.create("/a/c/g");
    try expectError(error.Stale, vfs.lookupStill("/a/c/g", &w));
    try expect(vfs.lookupWalked("/a/c/g", &w) == null);
    var fm: vfs.FileMeta = undefined;
    try expect(vfs.statFile("/a/c/g", &w, &fm) == .stale);
    // Walked again, it is found.
    _ = try walkOf("/a/c/g", false, &w);
    const n = (try vfs.lookupStill("/a/c/g", &w)) orelse return error.TestUnexpectedResult;
    vfs.release(&n);
    // A change of another name since the walk, the directory where it
    // was: found by the path all the same.
    _ = try walkOf("/a/c/g", false, &w);
    _ = try vfs.create("/a/c/other");
    const again = (try vfs.lookupStill("/a/c/g", &w)) orelse return error.TestUnexpectedResult;
    vfs.release(&again);
}

test "a filesystem is given the directory and the last name: two changes of one name, the second refused by the filesystem itself" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    vfs.mountRoot(root.fs());
    try vfs.mkdir("/d");
    _ = try vfs.create("/d/f");
    _ = try vfs.create("/d/g");
    _ = try vfs.create("/d/a");
    const stale_before = vfs.stale_count.load(.monotonic);

    // An unlink whose name is renamed over by another that began after
    // it and reached the filesystem first: nothing in the VFS can see it
    // (no change had begun when the unlink's did), and the filesystem
    // refuses, the name being another file's. The file that took the
    // name stays.
    var w: vfs.Walked = undefined;
    _ = try walkOf("/d/f", false, &w);
    const taken = root.handle("/d/g");
    root.first = Meanwhile.renameOver;
    try expectError(error.Stale, vfs.unlinkWalked("/d/f", &w));
    try expectEqual(taken, root.handle("/d/f"));
    try expect(!exists("/d/g"));
    // Walked again, it goes.
    _ = try walkOf("/d/f", false, &w);
    try vfs.unlinkWalked("/d/f", &w);
    try expect(!exists("/d/f"));

    // A rename whose old name was taken away and made again meanwhile:
    // refused, and nothing moved.
    var nw: vfs.Walked = undefined;
    _ = try walkOf("/d/a", false, &w);
    _ = try walkOf("/d/z", false, &nw);
    root.first = Meanwhile.madeAgain;
    try expectError(error.Stale, vfs.renameWalked("/d/a", &w, "/d/z", &nw));
    try expect(exists("/d/a") and !exists("/d/z"));
    // The same of a change of what a name names (`chmod`).
    _ = try walkOf("/d/a", false, &w);
    root.first = Meanwhile.madeAgain;
    try expectError(error.Stale, vfs.setModeWalked("/d/a", &w, 0o600));
    try expect(vfs.modeOf("/d/a") != @as(?u16, 0o600));
    try expectEqual(stale_before + 3, vfs.stale_count.load(.monotonic));

    // A name made where another made it first: the filesystem's own
    // answer.
    _ = try walkOf("/d/n", false, &w);
    root.first = Meanwhile.makeIt;
    try expectError(error.Exists, vfs.mkdirWalked("/d/n", &w, 0o755, 0, 0));
    try vfs.rmdir("/d/n");

    // A call by the path alone is never refused so: it is made of what
    // the name names when the filesystem looks.
    _ = try vfs.create("/d/f");
    _ = try vfs.create("/d/g");
    root.first = Meanwhile.renameOver;
    try vfs.unlink("/d/f");
    try expect(!exists("/d/f") and !exists("/d/g"));
    try expectEqual(stale_before + 3, vfs.stale_count.load(.monotonic));
}

test "the file the walk found is cut and opened where it is now: a directory above renamed between the walk and the call" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    root.by_handle = true;
    vfs.mountRoot(root.fs());
    try vfs.mkdir("/a");
    try vfs.mkdir("/a/d");
    _ = try vfs.create("/a/d/f");

    // The directory above renamed after the walk: the file the walk
    // found is cut where it is now (by its node: the path's lookup
    // gives a node that cannot be cut), and opened there.
    var w: vfs.Walked = undefined;
    _ = try walkOf("/a/d/f", false, &w);
    try vfs.rename("/a", "/b");
    try vfs.truncateWalked("/a/d/f", &w, 7);
    try expectEqual(@as(?u64, 7), root.sizeAt("/b/d/f"));
    const n = (try vfs.fileWalked("/a/d/f", &w)) orelse return error.TestUnexpectedResult;
    defer vfs.release(&n);
    try expectEqual(@intFromPtr(root.count.ram.fileAt("/b/d/f").?), n.ctx);
    // And another put where the old one was: still the walk's file.
    try vfs.mkdir("/a");
    try vfs.mkdir("/a/d");
    _ = try vfs.create("/a/d/f");
    try vfs.truncateWalked("/a/d/f", &w, 3);
    try expectEqual(@as(?u64, 3), root.sizeAt("/b/d/f"));
    try expectEqual(@as(?u64, 0), root.sizeAt("/a/d/f"));

    // The file the walk found is no more (another renamed over its
    // name): refused, and walked again, the one there now is cut.
    _ = try vfs.create("/b/d/g");
    _ = try walkOf("/b/d/f", false, &w);
    try vfs.rename("/b/d/g", "/b/d/f");
    try expectError(error.Stale, vfs.truncateWalked("/b/d/f", &w, 1));
    try expectError(error.Stale, vfs.fileWalked("/b/d/f", &w));
    try expectEqual(@as(?u64, 0), root.sizeAt("/b/d/f"));
    _ = try walkOf("/b/d/f", false, &w);
    try vfs.truncateWalked("/b/d/f", &w, 1);
    try expectEqual(@as(?u64, 1), root.sizeAt("/b/d/f"));

    // Its filesystem gives no node by a handle: by the path, and only in
    // the directory the walk found (`lookupStill`).
    root.by_handle = false;
    vfs.unmountAll();
    vfs.mountRoot(root.fs());
    _ = try walkOf("/b/d/f", false, &w);
    try vfs.rename("/b", "/c");
    try expectError(error.Stale, vfs.fileWalked("/b/d/f", &w));
}

test "a rename races unlinkat, openat and truncate through a held directory, each by its walk's answer and walked again" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    // The held directories' list and the moves under real locks: the
    // renames and the calls run at once.
    const Locks = struct {
        var list: fixtures.HostEnv.Lock = .{};
        var moves: fixtures.HostEnv.Lock = .{};
        fn lock(ctx: *anyopaque) void {
            const m: *fixtures.HostEnv.Lock = @ptrCast(@alignCast(ctx));
            _ = m.acquire();
        }
        fn unlock(ctx: *anyopaque) void {
            const m: *fixtures.HostEnv.Lock = @ptrCast(@alignCast(ctx));
            m.release({});
        }
    };
    vfs.dirs.use(.{ .gpa = std.testing.allocator, .ctx = &Locks.list, .lock = Locks.lock, .unlock = Locks.unlock, .moves_ctx = &Locks.moves, .moves_lock = Locks.lock, .moves_unlock = Locks.unlock });
    defer vfs.dirs.use(null);
    var inner: DirFs = undefined;
    inner.init();
    defer inner.deinit();
    inner.by_handle = true;
    var shared: SharedFs = .{ .inner = inner.fs() };
    vfs.mountRoot(shared.fs());
    try vfs.mkdir("/a");
    try vfs.mkdir("/a/d");
    const d = try vfs.holdDir("/a/d", null, true);
    defer vfs.dirs.release(d);

    const Race = struct {
        var stop: std.atomic.Value(bool) = .init(false);

        /// The directory above the held one renamed back and forth.
        fn rename() void {
            while (!stop.load(.acquire)) {
                vfs.rename("/a", "/b") catch @panic("rename");
                vfs.rename("/b", "/a") catch @panic("rename");
            }
        }

        /// `name` in the held directory, walked from it as a relative
        /// path is (`syscall.Path`), and `op` made of it by the walk's
        /// answer; walked again while a directory moved beside the walk
        /// or the call refused it (`error.Stale`), or found nothing with
        /// a move beside it, as the system calls make them again; the
        /// last time with the moves held off (`dirs.movesLock`).
        fn tries(held: *vfs.Dir, name: []const u8, comptime op: anytype, refused: *usize) !void {
            for (0..8) |_| {
                if (try once(held, name, op, refused)) return;
                vfs.dirs.awaitMoves();
            }
            vfs.dirs.movesLock();
            defer vfs.dirs.movesUnlock();
            if (!try once(held, name, op, refused)) return error.TestUnexpectedResult;
        }

        /// A try of `tries`: false if it is to be made again.
        fn once(held: *vfs.Dir, name: []const u8, comptime op: anytype, refused: *usize) !bool {
            var out: [128]u8 = undefined;
            var scratch: [128]u8 = undefined;
            var text: [128]u8 = undefined;
            var full: [128]u8 = undefined;
            const c = vfs.dirs.copy(held, &text) orelse return error.TestUnexpectedResult;
            const path = try std.fmt.bufPrint(&full, "{s}/{s}", .{ c.text, name });
            var from: vfs.From = .of(held, c.text.len, c.seen);
            var w: vfs.Walked = undefined;
            const walked = vfs.walk(&out, &scratch, path, false, null, &w, false, &from) catch |e| {
                if (!vfs.dirs.steady(c.seen)) return false;
                return e;
            };
            if (!vfs.dirs.steady(c.seen)) return false;
            op(walked, &w) catch |e| switch (e) {
                error.Stale => {
                    refused.* += 1;
                    return false;
                },
                error.NotFound => if (!vfs.dirs.steady(c.seen)) return false else return e,
                else => return e,
            };
            return true;
        }

        fn create(path: []const u8, w: *const vfs.Walked) vfs.ChangeError!void {
            if (w.kind != .none) return error.Exists;
            const n = try vfs.createWalked(path, w);
            vfs.release(&n);
        }

        fn open(path: []const u8, w: *const vfs.Walked) vfs.ChangeError!void {
            if (w.kind != .file) return error.NotFound;
            const n = (try vfs.fileWalked(path, w)) orelse return error.NotFound;
            vfs.release(&n);
        }

        fn cut(path: []const u8, w: *const vfs.Walked) vfs.ChangeError!void {
            if (w.kind != .file) return error.NotFound;
            try vfs.truncateWalked(path, w, 5);
        }

        fn unlink(path: []const u8, w: *const vfs.Walked) vfs.ChangeError!void {
            if (w.kind != .file) return error.NotFound;
            try vfs.unlinkWalked(path, w);
        }
    };
    const renamer = try std.Thread.spawn(.{}, Race.rename, .{});
    var opens_refused: usize = 0;
    var others_refused: usize = 0;
    const result = run: {
        for (0..300) |_| {
            Race.tries(d, "f", Race.create, &others_refused) catch |e| break :run e;
            Race.tries(d, "f", Race.open, &opens_refused) catch |e| break :run e;
            Race.tries(d, "f", Race.cut, &opens_refused) catch |e| break :run e;
            Race.tries(d, "f", Race.unlink, &others_refused) catch |e| break :run e;
        }
        break :run {};
    };
    Race.stop.store(true, .release);
    renamer.join();
    try result;
    // Every file made was taken away again, and none went elsewhere.
    try expect(!exists("/a/d/f") and !exists("/b/d/f"));
    // A file is opened and cut by what the walk found, wherever the
    // directory above it is by then: never refused for a rename.
    try expectEqual(@as(usize, 0), opens_refused);
}

/// A filesystem's calls one at a time, under a lock (`DirFs` is not made
/// for several threads), for the test above.
const SharedFs = struct {
    inner: vfs.Fs,
    mutex: fixtures.HostEnv.Lock = .{},

    fn of(ctx: *anyopaque) *SharedFs {
        return @ptrCast(@alignCast(ctx));
    }

    fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
        const self = of(ctx);
        const held = self.mutex.acquire();
        defer self.mutex.release(held);
        return self.inner.lookup(self.inner.ctx, path);
    }

    fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
        const self = of(ctx);
        const held = self.mutex.acquire();
        defer self.mutex.release(held);
        self.inner.what.?(self.inner.ctx, path, out, target);
    }

    fn nodeOf(ctx: *anyopaque, handle: u64, in: *const vfs.Name) ?vfs.Node {
        const self = of(ctx);
        const held = self.mutex.acquire();
        defer self.mutex.release(held);
        return self.inner.node_of.?(self.inner.ctx, handle, in);
    }

    fn create(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!vfs.Node {
        const self = of(ctx);
        const held = self.mutex.acquire();
        defer self.mutex.release(held);
        return self.inner.create.?(self.inner.ctx, at);
    }

    fn mkdir(ctx: *anyopaque, at: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
        const self = of(ctx);
        const held = self.mutex.acquire();
        defer self.mutex.release(held);
        return self.inner.mkdir.?(self.inner.ctx, at, mode, uid, gid);
    }

    fn unlink(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
        const self = of(ctx);
        const held = self.mutex.acquire();
        defer self.mutex.release(held);
        return self.inner.unlink.?(self.inner.ctx, at);
    }

    fn rename(ctx: *anyopaque, old: *const vfs.Name, new: *const vfs.Name) vfs.ChangeError!void {
        const self = of(ctx);
        const held = self.mutex.acquire();
        defer self.mutex.release(held);
        return self.inner.rename.?(self.inner.ctx, old, new);
    }

    fn fs(self: *SharedFs) vfs.Fs {
        return .{ .ctx = self, .root = self.inner.root, .lookup = lookup, .what = what, .node_of = nodeOf, .create = create, .mkdir = mkdir, .unlink = unlink, .rename = rename };
    }
};

/// A `chmod`'s decision for the tests below: by the mode the object has,
/// so that which object it was made for shows in the mode set.
const Decided = struct {
    fn byMode(_: *const anyopaque, now: vfs.Attrs) vfs.Error!u16 {
        return if (now.mode == 0o600) 0o700 else 0o744;
    }
    fn refuse(_: *const anyopaque, _: vfs.Attrs) vfs.Error!u16 {
        return error.NotPermitted;
    }
    const by_mode: vfs.ModeDecision = .{ .ctx = undefined, .f = byMode };
    const refused: vfs.ModeDecision = .{ .ctx = undefined, .f = refuse };
};

test "a chmod decided by the object it changes: a rename over the name between the decision and the change" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    vfs.mountRoot(root.fs());
    try vfs.mkdir("/d");
    _ = try vfs.create("/d/f");
    _ = try vfs.create("/d/g");
    try vfs.setMode("/d/f", 0o600);
    try vfs.setMode("/d/g", 0o644);

    // By the path alone: decided for f, then g renamed over its name
    // before the filesystem acts. The change is not made of g by f's
    // decision; made again, it is decided for g.
    root.first = Meanwhile.renameOver;
    try vfs.setModeChecked("/d/f", null, Decided.by_mode);
    try expectEqual(@as(?u16, 0o744), vfs.modeOf("/d/f"));

    // By a walk's answer: refused, to be walked again.
    _ = try vfs.create("/d/g");
    try vfs.setMode("/d/f", 0o600);
    try vfs.setMode("/d/g", 0o644);
    var w: vfs.Walked = undefined;
    _ = try walkOf("/d/f", false, &w);
    root.first = Meanwhile.renameOver;
    try expectError(error.Stale, vfs.setModeChecked("/d/f", &w, Decided.by_mode));
    try expectEqual(@as(?u16, 0o644), vfs.modeOf("/d/f"));

    // Refused by the decision: nothing changes.
    try expectError(error.NotPermitted, vfs.setModeChecked("/d/f", null, Decided.refused));
    try expectEqual(@as(?u16, 0o644), vfs.modeOf("/d/f"));
}

test "path walk: a name that is not a directory is noted, for the error of a path that names nothing below it" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/a");
    _ = try vfs.create("/a/f");

    var w: vfs.Walked = undefined;
    // A file on the way: the error of a path below it is ENOTDIR
    // (`Walked.notdir`, for `syscall.missing`).
    _ = try walkOf("/a/f/g", true, &w);
    try expect(w.kind == .none);
    try expect(w.notdir);
    // A name that is not there, the directories above all directories:
    // ENOENT, and `notdir` not set.
    _ = try walkOf("/a/x", true, &w);
    try expect(w.kind == .none);
    try expect(!w.notdir);
    _ = try walkOf("/a/b/c", true, &w);
    try expect(w.kind == .none);
    try expect(!w.notdir);
}

test "statfs: the space of the filesystem the walk found the path in, by the walk's answer" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var t: ByHandle = .{};
    vfs.mountRoot(t.fs());
    var w: vfs.Walked = undefined;
    _ = try walkOf("/a/b/f", true, &w);
    var sp: vfs.Space = undefined;
    try expect(vfs.spaceWalked("/a/b/f", &w, &sp));
    try expectEqual(@as(i64, 0x5a4f5a4f), sp.magic);
    try expectEqual(@as(u32, 512), sp.block_size);
    try expectEqual(@as(u64, 100), sp.blocks);
    // The same the path resolved again would say.
    var sp2: vfs.Space = undefined;
    try expect(vfs.spaceAt("/a/b/f", &sp2));
    try expectEqual(sp.magic, sp2.magic);
    try expectEqual(sp.blocks, sp2.blocks);
}

// Held directories in the tree (`dirs.zig`): one seen through two mounts,
// and `..` from one.

var held_out: [512]u8 = undefined;
var held_scratch: [512]u8 = undefined;

/// The path of the held directory `d` now, as `getcwd` asks for it
/// (`dirs.pathOf`).
fn heldPath(d: *const vfs.Dir) []const u8 {
    return vfs.dirs.pathOf(d, &held_out).?.text;
}

/// `rest` (relative, perhaps with `..`) walked from the held directory
/// `d` as the system call layer does (`syscall.Path.fromHeld`): from it,
/// or from the directory above it that the path stays in, by the tree.
/// Null where that one was removed (`ENOENT`).
fn walkHeld(d: *const vfs.Dir, rest: []const u8, w: *vfs.Walked) !?[]const u8 {
    var plain_buf: [512]u8 = undefined;
    const s = vfs.dirs.seen();
    const text = vfs.dirs.textOf(d);
    const plain = try vfs.normalize(&plain_buf, text, rest);
    var from: vfs.From = .of(d, text.len, s);
    defer from.keep(d);
    if (vfs.Above.of(d, text, vfs.dirs.handlesOf(d), rest, s)) |up| {
        if (up.gone) return null;
        from = up.from;
    }
    return try vfs.walk(&held_out, &held_scratch, plain, true, null, w, false, &from);
}

test "held directories: a rename through one mount reaches a directory held through another" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    vfs.dirs.use(.{ .gpa = std.testing.allocator });
    defer vfs.dirs.use(null);
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/vol");
    try vfs.mkdir("/tree");
    // A volume whose handles of directories last, mounted whole and as
    // its directory /u (`subtree.zig`), as a userland's tree and the
    // volume it is on.
    var vol: DirFs = undefined;
    vol.init();
    defer vol.deinit();
    vol.count.lasting = true;
    try vfs.mount("/vol", vol.fs());
    try vfs.mkdir("/vol/u");
    try vfs.mkdir("/vol/u/a");
    try vfs.mkdir("/vol/u/a/b");
    try vfs.mkdir("/vol/out");
    var tree: vfs.Fs = undefined;
    const inner = vol.fs();
    try expect(vfs.subtree.make(std.testing.allocator, &inner, "/u", &tree));
    defer vfs.subtree.destroy(tree);
    try vfs.mount("/tree", tree);
    defer _ = vfs.unmount("/tree") catch {};

    const by_tree = try vfs.holdDir("/tree/a/b", null, true);
    defer vfs.dirs.release(by_tree);
    const by_vol = try vfs.holdDir("/vol/u/a", null, true);
    defer vfs.dirs.release(by_vol);
    try expect(by_tree.node != null and by_vol.node != null);

    // Renamed through the volume: the one held through the tree follows,
    // though the path the rename was given is not its; and the other way.
    try vfs.rename("/vol/u/a", "/vol/u/z");
    try expectEqualStrings("/tree/z/b", heldPath(by_tree));
    try expectEqualStrings("/vol/u/z", heldPath(by_vol));
    try vfs.rename("/tree/z", "/tree/y");
    try expectEqualStrings("/tree/y/b", heldPath(by_tree));
    try expectEqualStrings("/vol/u/y", heldPath(by_vol));
    // A walk from it finds what is there now, by its path in its mount.
    _ = try vfs.create("/vol/u/y/b/f");
    var w: vfs.Walked = undefined;
    try expectEqualStrings("/tree/y/b/f", (try walkHeld(by_tree, "f", &w)).?);
    try expect(w.kind == .file);
    // `..` from it: its parent, where the other mount's rename put it.
    _ = try vfs.create("/vol/u/y/g");
    try expectEqualStrings("/tree/y/g", (try walkHeld(by_tree, "../g", &w)).?);
    try expect(w.kind == .file);

    // Moved out of the tree's reach through the volume, and back.
    try vfs.rename("/vol/u/y", "/vol/out/y");
    try expect(vfs.dirs.isOutside(by_tree));
    try expectEqualStrings("/vol/out/y", heldPath(by_vol));
    try vfs.rename("/vol/out/y", "/vol/u/w");
    try expect(!vfs.dirs.isOutside(by_tree));
    try expectEqualStrings("/tree/w/b", heldPath(by_tree));

    // Removed through the volume: gone through the tree too.
    try vfs.unlink("/vol/u/w/b/f");
    try vfs.rmdir("/vol/u/w/b");
    try expect(vfs.dirs.isGone(by_tree));
    try expect(!vfs.dirs.isGone(by_vol));
}

test "held directories: `..` from one is its parent, walked from the parent's object" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    vfs.dirs.use(.{ .gpa = std.testing.allocator });
    defer vfs.dirs.use(null);
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    root.count.lasting = true;
    vfs.mountRoot(root.fs());
    var buf: [512]u8 = undefined;
    var len: usize = 0;
    for (0..12) |i| {
        len += (try std.fmt.bufPrint(buf[len..], "/d{d}", .{i})).len;
        try vfs.mkdir(buf[0..len]);
    }
    const deep_path = buf[0..len];
    const parent_len = std.mem.lastIndexOfScalar(u8, deep_path, '/').?;
    var file_buf: [512]u8 = undefined;
    _ = try vfs.create(try std.fmt.bufPrint(&file_buf, "{s}/f", .{deep_path[0..parent_len]}));
    const deep = try vfs.holdDir(deep_path, null, true);
    defer vfs.dirs.release(deep);

    // `../f`, with no name kept: the filesystem asked for the one name,
    // in the parent, not for each directory above it.
    var w: vfs.Walked = undefined;
    u.cache.clear();
    const asked = root.whats;
    _ = (try walkHeld(deep, "../f", &w)).?;
    try expect(w.kind == .file);
    try expectEqual(@as(usize, 1), root.whats - asked);

    // Removed, and the directory it was in too, with another made at
    // that one's path: `..` is the removed parent, in which nothing is
    // found, not the one at its old path.
    try vfs.mkdir("/d0/p");
    try vfs.mkdir("/d0/p/c");
    const c = try vfs.holdDir("/d0/p/c", null, true);
    defer vfs.dirs.release(c);
    try vfs.rmdir("/d0/p/c");
    try vfs.rmdir("/d0/p");
    try vfs.mkdir("/d0/p");
    _ = try vfs.create("/d0/p/x");
    try expect(try walkHeld(c, "../x", &w) == null);
    // Its grandparent is there: found from it.
    try expectEqualStrings("/d0/p/x", (try walkHeld(c, "../../p/x", &w)).?);
    try expect(w.kind == .file);
}

/// What the walks of a test are checked as (`vfs.useChecks`): a user
/// with the credentials `cred`, and how often a directory was asked.
pub const Searching = struct {
    const cred = @import("cred");
    pub var who: cred.Cred = .{};
    pub var asked: usize = 0;

    fn needed() bool {
        return !cred.allowedAnyway(&who, cred.MAY_EXEC, true);
    }

    fn maySearch(a: vfs.Attrs) bool {
        asked += 1;
        return cred.permission(.{ .cred = &who, .groups = &.{} }, .{ .mode = a.mode, .uid = a.uid, .gid = a.gid }, cred.MAY_EXEC, true);
    }

    /// How often a link's owner was asked (`may_follow`).
    var follows: usize = 0;

    fn mayFollow(dir: vfs.Attrs, link_owner: u32) bool {
        follows += 1;
        return cred.mayFollowLink(&who, .{ .mode = dir.mode, .uid = dir.uid, .gid = dir.gid }, link_owner);
    }

    /// Checked as user `uid` (group `uid` too), with no capabilities.
    pub fn as(uid: u32) void {
        who = .{ .uid = @splat(uid), .gid = @splat(uid), .permitted = 0, .effective = 0, .bounding = 0 };
        asked = 0;
        follows = 0;
        vfs.useChecks(.{ .needed = needed, .may_search = maySearch, .may_follow = mayFollow });
    }

    fn maySearchUncounted(a: vfs.Attrs) bool {
        return cred.permission(.{ .cred = &who, .groups = &.{} }, .{ .mode = a.mode, .uid = a.uid, .gid = a.gid }, cred.MAY_EXEC, true);
    }

    /// `as`, for walks from several threads: nothing counted.
    pub fn asUncounted(uid: u32) void {
        who = .{ .uid = @splat(uid), .gid = @splat(uid), .permitted = 0, .effective = 0, .bounding = 0 };
        vfs.useChecks(.{ .needed = needed, .may_search = maySearchUncounted, .may_follow = mayFollow });
    }

    /// The root of the mount of `ModesFs` whose context is `mounted`: its
    /// bits (the others' are 0o755, user 0's).
    var root_mode: u16 = 0o755;
    var mounted: ?*anyopaque = null;
};

/// A `CountFs` that keeps the bits and owners of its names, and says
/// them by path (`Fs.mode_of`, `Fs.owner_of`).
const ModesFs = struct {
    fn of(ctx: *anyopaque) *CountFs {
        return @ptrCast(@alignCast(ctx));
    }

    fn modeOf(ctx: *anyopaque, path: []const u8) ?u16 {
        if (path.len == 1) return if (ctx == Searching.mounted) Searching.root_mode else 0o755;
        return of(ctx).ram.modeOf(path);
    }

    fn ownerOf(ctx: *anyopaque, path: []const u8) ?[2]u32 {
        if (path.len == 1) return .{ 0, 0 };
        return of(ctx).ram.ownerOf(path);
    }

    /// `chmod`, by the directory's handle and the name: the root's of
    /// the mount `Searching.mounted` too.
    fn setMode(ctx: *anyopaque, at: *const vfs.Name, mode: u16) vfs.ChangeError!void {
        if (at.name.len == 0) {
            if (ctx != Searching.mounted) return error.Invalid;
            Searching.root_mode = mode;
            return;
        }
        const path = try of(ctx).pathOf(at);
        defer CountFs.done(path);
        of(ctx).ram.setMode(path, mode) catch return error.Invalid;
    }

    fn fs(c: *CountFs) vfs.Fs {
        var f = c.fs(true);
        f.mode_of = modeOf;
        f.owner_of = ownerOf;
        f.set_mode = setMode;
        return f;
    }
};

test "path walk: each directory on the way searched by permission, the mounts' roots and where links lead too" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    defer vfs.useChecks(null);
    var root = CountFs.init();
    defer root.deinit();
    var other = CountFs.init();
    defer other.deinit();
    Searching.root_mode = 0o755;
    Searching.mounted = &other;
    vfs.mountRoot(ModesFs.fs(&root));
    try root.ram.mkdir("/open");
    root.ram.release(try root.ram.create("/open/f"));
    try root.ram.mkdir("/closed");
    try root.ram.setMode("/closed", 0o700);
    try root.ram.setOwner("/closed", 1, 1, false);
    try root.ram.mkdir("/closed/sub");
    try root.ram.setMode("/closed/sub", 0o777);
    root.ram.release(try root.ram.create("/closed/sub/g"));
    try root.ram.symlink("/link", "/closed/sub/g");
    try root.ram.mkdir("/mnt");
    try vfs.mount("/mnt", ModesFs.fs(&other));
    other.ram.release(try other.ram.create("/x"));

    var w: vfs.Walked = undefined;
    // Cold and warm alike, with the cache of names and without.
    for (0..2) |_| {
        // User 2: searches / and /open, not /closed (0700, user 1's).
        Searching.as(2);
        try expectEqualStrings("/open/f", try walkOf("/open/f", true, &w));
        try expectEqual(@as(usize, 2), Searching.asked); // "/" and "/open"
        try expectError(error.AccessDenied, walkOf("/closed/sub/g", true, &w));
        // Though what is below it allows anyone: the first refuses.
        try expectError(error.AccessDenied, walkOf("/closed/sub", true, &w));
        // A link in a directory it searches, to one it does not: the
        // link itself is reached, where it leads is not.
        try expectEqualStrings("/link", try walkOf("/link", false, &w));
        try expect(w.kind == .symlink);
        try expectError(error.AccessDenied, walkOf("/link", true, &w));
        // The directory itself is reached (its parent is searched);
        // what is in it is not.
        try expectEqualStrings("/closed", try walkOf("/closed", true, &w));
        try expectError(error.AccessDenied, walkOf("/closed/nothing", true, &w));
        // The mount's root decides what is in the mount.
        try vfs.setMode("/mnt", 0o700);
        try expectError(error.AccessDenied, walkOf("/mnt/x", true, &w));
        try expectEqualStrings("/mnt", try walkOf("/mnt", true, &w));
        try vfs.setMode("/mnt", 0o755);
        try expectEqualStrings("/mnt/x", try walkOf("/mnt/x", true, &w));
        // Its owner: all of it.
        Searching.as(1);
        try expectEqualStrings("/closed/sub/g", try walkOf("/link", true, &w));
        // A caller whose capabilities search everywhere: nothing asked.
        Searching.as(2);
        Searching.who.effective = @import("cred").bit(.dac_read_search);
        try expectEqualStrings("/closed/sub/g", try walkOf("/closed/sub/g", true, &w));
        try expectEqual(@as(usize, 0), Searching.asked);
        // No checks given: nothing checked, as for the kernel's own.
        vfs.useChecks(null);
        Searching.as(2);
        vfs.useChecks(null);
        try expectEqualStrings("/closed/sub/g", try walkOf("/closed/sub/g", true, &w));
        try expectEqual(@as(usize, 0), Searching.asked);
        vfs.useNames(null);
    }
}

// What is kept of directories' permission bits and owners
// (`dirattrs.zig`): a checked walk asks no filesystem for a directory it
// has them of, and every change of them is seen by the next walk.

/// A filesystem of fixed names that goes by directories and may be asked
/// from several threads: its own directory (handle 1), the directory `d`
/// in it (2), and a file `f` in each. The bits and owner of the two
/// directories are a word each, said by the handle (`vfs.Fs.meta_at`)
/// and changed by `chmod` and `chown`; how often they were asked is
/// counted.
const Gate = struct {
    root: std.atomic.Value(u64) = .init(pair(0o755, 0)),
    d: std.atomic.Value(u64) = .init(pair(0o755, 0)),
    asks: std.atomic.Value(usize) = .init(0),
    /// Called inside the next `chmod` or `chown`, before it is made.
    inside: ?*const fn () void = null,

    const ROOT = 1;
    const D = 2;

    fn pair(mode: u16, uid: u32) u64 {
        return @as(u64, mode) << 32 | uid;
    }

    fn of(ctx: *anyopaque) *Gate {
        return @ptrCast(@alignCast(ctx));
    }

    fn what(_: *anyopaque, path: []const u8, out: *vfs.What, _: []u8) void {
        out.* = .{ .kind = .none };
        if (std.mem.eql(u8, path, "/")) out.* = .{ .kind = .directory, .handle = ROOT };
        if (std.mem.eql(u8, path, "/d")) out.* = .{ .kind = .directory, .handle = D };
        if (std.mem.eql(u8, path, "/f")) out.* = .{ .kind = .file, .handle = 3 };
        if (std.mem.eql(u8, path, "/d/f")) out.* = .{ .kind = .file, .handle = 4 };
    }

    fn lookup(_: *anyopaque, _: []const u8) ?vfs.Node {
        return null;
    }

    fn metaAt(ctx: *anyopaque, handle: u64, out: *vfs.Meta) bool {
        const self = of(ctx);
        const word = switch (handle) {
            ROOT => &self.root,
            D => &self.d,
            else => return false,
        };
        _ = self.asks.fetchAdd(1, .monotonic);
        const now = word.load(.seq_cst);
        out.* = .{ .atime = 0, .mtime = 0, .ctime = 0, .nlink = 2, .mode = @intCast(now >> 32), .uid = @truncate(now), .gid = @truncate(now) };
        return true;
    }

    /// By the path, as a walk with no cache of names asks (it has no
    /// handle of the directories it goes through).
    fn metaOf(ctx: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
        if (std.mem.eql(u8, path, "/")) return metaAt(ctx, ROOT, out);
        if (std.mem.eql(u8, path, "/d")) return metaAt(ctx, D, out);
        return false;
    }

    fn wordOf(self: *Gate, at: *const vfs.Name) ?*std.atomic.Value(u64) {
        if (at.name.len == 0) return &self.root;
        if (at.dir == ROOT and std.mem.eql(u8, at.name, "d")) return &self.d;
        return null;
    }

    fn setMode(ctx: *anyopaque, at: *const vfs.Name, mode: u16) vfs.ChangeError!void {
        const self = of(ctx);
        const word = self.wordOf(at) orelse return error.Invalid;
        if (self.inside) |f| {
            self.inside = null;
            f();
        }
        word.store(pair(mode, @truncate(word.load(.seq_cst))), .seq_cst);
    }

    fn setOwner(ctx: *anyopaque, at: *const vfs.Name, uid: ?u32, _: ?u32, _: bool) vfs.ChangeError!void {
        const self = of(ctx);
        const word = self.wordOf(at) orelse return error.Invalid;
        if (self.inside) |f| {
            self.inside = null;
            f();
        }
        if (uid) |id| word.store(pair(@intCast(word.load(.seq_cst) >> 32), id), .seq_cst);
    }

    fn fs(self: *Gate) vfs.Fs {
        return .{ .ctx = self, .root = ROOT, .dirs_last = true, .lookup = lookup, .what = what, .meta_at = metaAt, .meta_of = metaOf, .set_mode = setMode, .set_owner = setOwner };
    }

    /// As `fs`, of a filesystem that says a directory's bits by its
    /// path alone (as one laid over others does).
    fn fsByPath(self: *Gate) vfs.Fs {
        var f = self.fs();
        f.meta_at = null;
        return f;
    }

    fn asked(self: *const Gate) usize {
        return self.asks.load(.monotonic);
    }
};

/// What a filesystem says of a file and a directory by the handle alone
/// (`vfs.Fs.file_meta`, `vfs.Fs.meta_at`), for `DirFs`, which keeps
/// none: numbered by the handle; how often it was asked is counted.
const SaysByHandle = struct {
    var asked: usize = 0;

    fn fileMeta(_: *anyopaque, handle: u64, out: *vfs.FileMeta) bool {
        asked += 1;
        out.* = .{ .size = 7, .meta = .{ .atime = 0, .mtime = 0, .ctime = 0, .nlink = 1, .mode = 0o644, .ino = handle } };
        return true;
    }

    fn metaAt(_: *anyopaque, handle: u64, out: *vfs.Meta) bool {
        asked += 1;
        out.* = .{ .atime = 0, .mtime = 0, .ctime = 0, .nlink = 2, .mode = 0o755, .ino = handle };
        return true;
    }
};

/// `rel` walked from the held directory `d` by its object, as the
/// system call layer does (`syscall.heldWalk`): only where no mount lies
/// below it, as last found out.
fn walkByObject(d: *const vfs.Dir, rel: []const u8, w: *vfs.Walked) bool {
    const s = vfs.dirs.seen();
    if (!vfs.heldClear(d, s)) return false;
    return vfs.walkHeld(rel, &vfs.From.of(d, 0, s), w);
}

/// What the walk by the text does for the next one from `d`: where the
/// mounts lie found out (`syscall.Path.fromHeld`).
fn noteBelow(d: *vfs.Dir) void {
    vfs.noteBelow(d, vfs.dirs.textOf(d), vfs.dirs.seen());
}

test "a held directory walked from by its object: no text made, no filesystem asked, and by the text wherever that cannot say" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    defer vfs.useChecks(null);
    vfs.dirs.use(.{ .gpa = std.testing.allocator });
    defer vfs.dirs.use(null);
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    root.count.lasting = true;
    root.by_handle = true;
    var fs = root.fs();
    fs.file_meta = SaysByHandle.fileMeta;
    fs.meta_at = SaysByHandle.metaAt;
    vfs.mountRoot(fs);
    for ([_][]const u8{ "/a", "/a/b", "/a/b/c", "/a/b/m", "/a/x" }) |dir| try vfs.mkdir(dir);
    for ([_][]const u8{ "/a/b/f", "/a/b/c/g" }) |file| _ = try vfs.create(file);
    const b = try vfs.holdDir("/a/b", null, true);
    defer vfs.dirs.release(b);
    var w: vfs.Walked = undefined;

    // Not before it was found out where the mounts lie, by the text.
    try expect(!vfs.heldClear(b, vfs.dirs.seen()));
    try expect(!walkByObject(b, "f", &w));
    noteBelow(b);
    try expect(vfs.heldClear(b, vfs.dirs.seen()));
    // A name the cache of names has not is left to the walk by the text,
    // which keeps it.
    u.cache.clear();
    try expect(!walkByObject(b, "f", &w));
    for ([_][]const u8{ "f", "c/g", "c", "none" }) |rel| _ = try walkHeld(b, rel, &w);

    // Then by the object: what the names come to, with the directory
    // each was found in, and the filesystem asked nothing.
    const walks = vfs.held_walks.load(.monotonic);
    const whats = root.whats;
    const by_handle = SaysByHandle.asked;
    try expect(walkByObject(b, "f", &w));
    try expect(w.kind == .file and w.handle != 0 and w.dir == b.place.handle);
    const f = w;
    try expect(walkByObject(b, "c", &w));
    try expect(w.kind == .directory and w.dir == b.place.handle);
    const c = w;
    try expect(walkByObject(b, "c/g", &w));
    try expect(w.kind == .file and w.dir == c.handle);
    try expect(walkByObject(b, "none", &w));
    try expect(w.kind == .none);
    try expectEqual(@as(u64, 4), vfs.held_walks.load(.monotonic) - walks);
    try expectEqual(whats, root.whats);
    try expectEqual(by_handle, SaysByHandle.asked);

    // What it found, read by its handle: a file's and a directory's
    // metadata, a file's node, the directory held, with its path from
    // the tree.
    var fm: vfs.FileMeta = undefined;
    try expect(vfs.statHeld(&f, &fm));
    try expect(fm.size == 7 and fm.meta.ino == f.handle and fm.meta.dev != 0);
    try expect(vfs.statHeld(&c, &fm));
    try expect(fm.size == 0 and fm.meta.ino == c.handle and fm.meta.mode == 0o755);
    const node_ofs = root.node_ofs;
    const node = vfs.fileHeld(&f, "f").?;
    vfs.release(&node);
    try expectEqual(node_ofs + 1, root.node_ofs);
    try expect(vfs.fileHeld(&c, "c") == null);
    const held = (try vfs.holdHeld(&c, "/c")).?;
    try expectEqualStrings("/a/b/c", heldPath(held));
    try expect(held.place.handle == c.handle and held.place.id != 0);
    vfs.dirs.release(held);
    try expect(try vfs.holdHeld(&f, "/f") == null);
    try expectEqual(whats, root.whats);

    // A path that is not plain names, and a name on the way that is no
    // directory: by the text.
    for ([_][]const u8{ "", ".", "..", "./f", "../b/f", "c/", "c//g", "c/./g", "c/../f", "f/g", "none/g", "/a/b/f" }) |rel| {
        try expect(!walkByObject(b, rel, &w));
    }
    try expectEqual(@as(u64, 4), vfs.held_walks.load(.monotonic) - walks);

    // A file removed is nothing by the next walk; one made is found once
    // the walk by the text kept it.
    try vfs.unlink("/a/b/f");
    if (walkByObject(b, "f", &w)) try expect(w.kind == .none);
    _ = try vfs.create("/a/b/f");
    if (walkByObject(b, "f", &w)) try expect(w.kind == .file);

    // A mount made anywhere: where the mounts lie is found out again
    // before the next walk by the object. One below the directory: none
    // is made, whatever is asked, and the walk by the text goes into it.
    var other: DirFs = undefined;
    other.init();
    defer other.deinit();
    try vfs.mount("/a/x", other.fs());
    try expect(!vfs.heldClear(b, vfs.dirs.seen()));
    noteBelow(b);
    try expect(vfs.heldClear(b, vfs.dirs.seen()));
    try vfs.mount("/a/b/m", other.fs());
    try expect(!vfs.heldClear(b, vfs.dirs.seen()));
    try expect(!walkByObject(b, "m", &w));
    noteBelow(b);
    try expect(!vfs.heldClear(b, vfs.dirs.seen()));
    try expect(!walkByObject(b, "m", &w) and !walkByObject(b, "c", &w));
    const in_mount = (try walkHeld(b, "m", &w)).?;
    try expectEqualStrings("/a/b/m", in_mount);
    try expect(w.instance != b.place.instance);
    // The directory held from above it is not clear either; one beside
    // the mount is.
    const a = try vfs.holdDir("/a", null, true);
    defer vfs.dirs.release(a);
    noteBelow(a);
    try expect(!vfs.heldClear(a, vfs.dirs.seen()));
    const cd = try vfs.holdDir("/a/b/c", null, true);
    defer vfs.dirs.release(cd);
    noteBelow(cd);
    try expect(vfs.heldClear(cd, vfs.dirs.seen()));
    _ = try walkHeld(cd, "g", &w);
    try expect(walkByObject(cd, "g", &w));
    try expect(w.kind == .file);

    // A directory renamed: its path, and what lies below it, is read
    // again before the next walk by the object.
    _ = try vfs.unmount("/a/b/m");
    try vfs.rename("/a/b/c", "/a/x2");
    try expect(!vfs.heldClear(cd, vfs.dirs.seen()));
    noteBelow(cd);
    noteBelow(b);
    try expect(vfs.heldClear(cd, vfs.dirs.seen()) and vfs.heldClear(b, vfs.dirs.seen()));
    try expectEqualStrings("/a/x2", heldPath(cd));
    _ = try walkHeld(cd, "g", &w);
    try expect(walkByObject(cd, "g", &w));
    try expect(w.kind == .file and w.dir == cd.place.handle);

    // A caller whose search of each directory is checked: by the object
    // once what the walk by the text asked is kept, and by nothing a
    // filesystem is asked then.
    Searching.as(2);
    const fresh = try vfs.holdDir("/a/b", null, true);
    defer vfs.dirs.release(fresh);
    noteBelow(fresh);
    try vfs.mkdir("/a/b/d");
    _ = try vfs.create("/a/b/d/h");
    try expect(!walkByObject(fresh, "d/h", &w));
    for (0..2) |_| _ = try walkHeld(fresh, "d/h", &w);
    const asked = SaysByHandle.asked;
    const whats_checked = root.whats;
    try expect(walkByObject(fresh, "d/h", &w));
    try expect(w.kind == .file);
    try expectEqual(asked, SaysByHandle.asked);
    try expectEqual(whats_checked, root.whats);
}

test "a held directory of a filesystem that does not answer by handles is never walked from by its object" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    vfs.dirs.use(.{ .gpa = std.testing.allocator });
    defer vfs.dirs.use(null);
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    root.count.lasting = true;
    root.by_handle = true;
    // (A file's node by its handle, but nothing of what `stat` says.)
    vfs.mountRoot(root.fs());
    try vfs.mkdir("/a");
    _ = try vfs.create("/a/f");
    const a = try vfs.holdDir("/a", null, true);
    defer vfs.dirs.release(a);
    var w: vfs.Walked = undefined;
    _ = try walkHeld(a, "f", &w);
    noteBelow(a);
    try expect(!vfs.heldClear(a, vfs.dirs.seen()));
    try expect(!walkByObject(a, "f", &w));
}

/// `path` walked from the held directory `d`, whose path is `text`.
fn walkFrom(d: *const vfs.Dir, text: []const u8, path: []const u8, w: *vfs.Walked) ![]const u8 {
    var from: vfs.From = .of(d, text.len, vfs.dirs.seen());
    // (As the system call layer: what the walk asked of `d` is kept
    // with the object once it is over.)
    defer from.keep(d);
    return vfs.walk(&held_out, &held_scratch, path, true, null, w, false, &from);
}

test "directories' bits kept: a checked walk asks no filesystem for a directory it has them of, and a change is asked again once" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    defer vfs.useChecks(null);
    vfs.dirs.use(.{ .gpa = std.testing.allocator });
    defer vfs.dirs.use(null);
    var gate: Gate = .{};
    vfs.mountRoot(gate.fs());
    var w: vfs.Walked = undefined;

    // User 2 walks /d/f: the mount's own directory and `d` are asked of
    // the filesystem, once each.
    Searching.as(2);
    try expectEqualStrings("/d/f", try walkOf("/d/f", true, &w));
    try expectEqual(@as(usize, 2), gate.asked());
    try expectEqual(@as(usize, 2), Searching.asked);
    // Again, and again: each directory searched by permission still
    // (decided twice a walk), and the filesystem not asked.
    for (0..3) |_| try expectEqualStrings("/d/f", try walkOf("/d/f", true, &w));
    try expectEqual(@as(usize, 2), gate.asked());
    try expectEqual(@as(usize, 2 + 3 * 2), Searching.asked);
    // Another user is decided by the same bits, kept: not asked either.
    Searching.as(3);
    try expectEqualStrings("/d/f", try walkOf("/d/f", true, &w));
    try expectEqual(@as(usize, 2), gate.asked());

    // From the held directory `d`, which the walk comes to by no name:
    // asked once for it, then kept with the object.
    const d = try vfs.holdDir("/d", null, true);
    defer vfs.dirs.release(d);
    try expect(d.place.id != 0);
    try expectEqualStrings("/d/f", try walkFrom(d, "/d", "/d/f", &w));
    try expectEqual(@as(usize, 3), gate.asked());
    for (0..3) |_| try expectEqualStrings("/d/f", try walkFrom(d, "/d", "/d/f", &w));
    try expectEqual(@as(usize, 3), gate.asked());

    // `chmod 700 /d`: the next walk is refused, by either way, and has
    // asked again: once for each directory it went through, since a
    // change makes everything kept before it wrong.
    try vfs.setMode("/d", 0o700);
    try expectError(error.AccessDenied, walkOf("/d/f", true, &w));
    try expectEqual(@as(usize, 5), gate.asked());
    try expectError(error.AccessDenied, walkFrom(d, "/d", "/d/f", &w));
    try expectEqual(@as(usize, 6), gate.asked());
    // The refusal is kept as the grant was.
    for (0..3) |_| {
        try expectError(error.AccessDenied, walkOf("/d/f", true, &w));
        try expectError(error.AccessDenied, walkFrom(d, "/d", "/d/f", &w));
    }
    try expectEqual(@as(usize, 6), gate.asked());
    // The directory itself is still reached: its parent is searched.
    try expectEqualStrings("/d", try walkOf("/d", true, &w));

    // The mount's own directory closed: nothing in the mount is reached.
    try vfs.setMode("/", 0o700);
    try expectError(error.AccessDenied, walkOf("/f", true, &w));
    try expectError(error.AccessDenied, walkOf("/f", true, &w));
    try vfs.setMode("/", 0o755);
    try expectEqualStrings("/f", try walkOf("/f", true, &w));

    // A caller whose capabilities search everywhere reads nothing kept
    // and asks nothing.
    const before = gate.asked();
    Searching.as(2);
    Searching.who.effective = @import("cred").bit(.dac_read_search);
    try expectEqualStrings("/d/f", try walkOf("/d/f", true, &w));
    try expectEqual(before, gate.asked());
    try expectEqual(@as(usize, 0), Searching.asked);

    // With no cache of names nothing is kept with an entry: each
    // directory below the mount's own is asked at every walk, by its
    // path (the walk has no handle of it), and decided by its own bits;
    // the mount's own directory's are kept with the mount all the same.
    vfs.useNames(null);
    Searching.as(2);
    try expectError(error.AccessDenied, walkOf("/d/f", true, &w));
    try vfs.setMode("/d", 0o755);
    const cold = gate.asked();
    for (0..2) |_| try expectEqualStrings("/d/f", try walkOf("/d/f", true, &w));
    try expectEqual(cold + 3, gate.asked()); // `/` once, `d` twice
    try vfs.setMode("/", 0o700);
    try expectError(error.AccessDenied, walkOf("/d/f", true, &w));
}

/// The memory of the held directories' objects, for a test that looks
/// at what becomes of one after its last holder let go: the object
/// watched is not handed back when it is freed but kept as it then is,
/// filled with what other memory could be (a byte that is no part of
/// it), and its cell of permission bits (`dirs.Dir.attrs`) made to look
/// like one nobody is writing: empty, or, with `says`, as if it kept
/// those bits for everyone, read just now. What is read of it from then
/// on is so what the object never said, and what is written to it is
/// seen (`untouched`).
const Freed = struct {
    under: std.mem.Allocator,
    watched: ?*vfs.Dir = null,
    says: ?u16 = null,
    block: ?[]u8 = null,
    alignment: std.mem.Alignment = .@"1",
    as_freed: [@sizeOf(vfs.Dir)]u8 = undefined,

    fn allocator(self: *Freed) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn of(ctx: *anyopaque) *Freed {
        return @ptrCast(@alignCast(ctx));
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        return of(ctx).under.rawAlloc(len, alignment, ret);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        return of(ctx).under.rawResize(memory, alignment, new_len, ret);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        return of(ctx).under.rawRemap(memory, alignment, new_len, ret);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self = of(ctx);
        const d = self.watched orelse return self.under.rawFree(memory, alignment, ret);
        if (@intFromPtr(memory.ptr) != @intFromPtr(d) or self.block != null) return self.under.rawFree(memory, alignment, ret);
        @memset(memory, 0xa4);
        d.attrs = .{};
        if (self.says) |mode| {
            d.attrs.w.store(vfs.dirattrs.word(mode, vfs.dirattrs.genNow()), .seq_cst);
            d.attrs.o.store(vfs.dirattrs.owners(0, 0), .seq_cst);
        }
        self.block = memory;
        self.alignment = alignment;
        @memcpy(&self.as_freed, memory);
    }

    fn freed(self: *const Freed) bool {
        return self.block != null;
    }

    /// Nothing was written to the object since it was freed.
    fn untouched(self: *const Freed) bool {
        return std.mem.eql(u8, self.block.?, &self.as_freed);
    }

    fn done(self: *Freed) void {
        if (self.block) |b| self.under.rawFree(b, self.alignment, @returnAddress());
        self.block = null;
        self.watched = null;
    }
};

test "held directories: a walk by the text reads and writes nothing of the object it started from, which its last holder may let go of beside it" {
    // `d` closed to user 2, with the freed object's cell saying it open
    // (a read of it would let the walk through); then `d` open, with the
    // freed cell empty (a walk that kept there what it asked would write
    // to it).
    for ([_]?u16{ 0o777, null }) |says| {
        var u: Using = undefined;
        try u.start();
        defer u.done();
        defer vfs.useChecks(null);
        var mem: Freed = .{ .under = std.testing.allocator, .says = says };
        defer mem.done();
        vfs.dirs.use(.{ .gpa = mem.allocator() });
        defer vfs.dirs.use(null);
        var gate: Gate = .{};
        vfs.mountRoot(gate.fs());
        if (says != null) try vfs.setMode("/d", 0o700);
        var w: vfs.Walked = undefined;
        Searching.as(2);

        const d = try vfs.holdDir("/d", null, true);
        try expect(d.place.id != 0);
        mem.watched = d;
        // The path is made, as a system call makes one from the working
        // directory or a descriptor's, while the caller has the object:
        // where the walk starts, with what the object keeps of the
        // directory's bits (nothing yet).
        var from: vfs.From = .of(d, "/d".len, vfs.dirs.seen());
        try expect(from.cell and from.w == 0);
        // Its last holder lets go before the walk (another thread
        // changes the working directory, or closes the descriptor): the
        // object is freed.
        vfs.dirs.release(d);
        try expect(mem.freed());

        const asked = gate.asked();
        const found = vfs.walk(&held_out, &held_scratch, "/d/f", true, null, &w, false, &from);
        if (says != null) {
            try expectError(error.AccessDenied, found);
        } else try expectEqualStrings("/d/f", try found);
        // The filesystem was asked of `d`: what the freed memory says
        // was not read. What it said is with the start, and nothing was
        // written to the freed object.
        try expectEqual(asked + 1, gate.asked());
        try expect(from.fresh);
        try expect(mem.untouched());

        // The caller has the directory again, by another object of it:
        // what the walk asked is kept there, and the next walk from it
        // asks nothing.
        const again = try vfs.holdDir("/d", null, true);
        defer vfs.dirs.release(again);
        try expect(again.attrs.read() == null);
        from.keep(again);
        try expect(!from.fresh);
        try expect(again.attrs.read() != null);
        var next: vfs.From = .of(again, "/d".len, vfs.dirs.seen());
        try expect(next.w != 0);
        const second = vfs.walk(&held_out, &held_scratch, "/d/f", true, null, &w, false, &next);
        if (says != null) {
            try expectError(error.AccessDenied, second);
        } else try expectEqualStrings("/d/f", try second);
        try expectEqual(asked + 1, gate.asked());
        try expect(!next.fresh);
        try expect(mem.untouched());
    }
}

test "held directories: what a walk asked of the directory it started at is kept only in an object of that directory, as it is now" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    defer vfs.useChecks(null);
    vfs.dirs.use(.{ .gpa = std.testing.allocator });
    defer vfs.dirs.use(null);
    var gate: Gate = .{};
    vfs.mountRoot(gate.fs());
    var w: vfs.Walked = undefined;
    Searching.as(2);

    const d = try vfs.holdDir("/d", null, true);
    defer vfs.dirs.release(d);
    const top = try vfs.holdDir("/", null, true);
    defer vfs.dirs.release(top);

    // A walk from `d` that asked, and the working directory another by
    // the time it is over: nothing is kept there, nor anywhere.
    var from: vfs.From = .of(d, "/d".len, vfs.dirs.seen());
    try expectEqualStrings("/d/f", try vfs.walk(&held_out, &held_scratch, "/d/f", true, null, &w, false, &from));
    try expect(from.fresh);
    from.keep(top);
    try expect(!from.fresh);
    try expect(top.attrs.read() == null and d.attrs.read() == null);
    // (Once: a second keeping has nothing to keep.)
    from.keep(d);
    try expect(d.attrs.read() == null);

    // A directory was removed since the start was made: the handle the
    // walk asked by may be another directory's by now, and nothing is
    // kept, though the object is at the place the start was made of.
    from = .of(d, "/d".len, vfs.dirs.seen());
    try expectEqualStrings("/d/f", try vfs.walk(&held_out, &held_scratch, "/d/f", true, null, &w, false, &from));
    try expect(from.fresh);
    vfs.dirs.removed("/elsewhere");
    from.keep(d);
    try expect(d.attrs.read() == null);

    // With nothing beside it, it is kept; and a walk from the object
    // takes it along, and asks nothing.
    from = .of(d, "/d".len, vfs.dirs.seen());
    try expectEqualStrings("/d/f", try vfs.walk(&held_out, &held_scratch, "/d/f", true, null, &w, false, &from));
    from.keep(d);
    try expect(d.attrs.read() != null);
    const asked = gate.asked();
    from = .of(d, "/d".len, vfs.dirs.seen());
    try expectEqualStrings("/d/f", try vfs.walk(&held_out, &held_scratch, "/d/f", true, null, &w, false, &from));
    try expectEqual(asked, gate.asked());
    try expect(!from.fresh);

    // A `chmod` between the start and the walk: the words the start
    // took along are not right any more, the filesystem is asked, and
    // the walk is decided by what the directory has.
    from = .of(d, "/d".len, vfs.dirs.seen());
    try vfs.setMode("/d", 0o700);
    try expectError(error.AccessDenied, vfs.walk(&held_out, &held_scratch, "/d/f", true, null, &w, false, &from));
    try expectEqual(asked + 1, gate.asked());
    from.keep(d);
    try expectEqual(@as(u16, 0o700), d.attrs.read().?.mode);

    // The object of a directory that was removed keeps nothing more,
    // whatever is at its place by now.
    try vfs.setMode("/d", 0o755);
    try expect(d.attrs.read() == null);
    d.gone.store(true, .seq_cst);
    var late: vfs.From = .of(d, "/d".len, vfs.dirs.seen());
    late.w = vfs.dirattrs.word(0o755, vfs.dirattrs.genNow());
    late.under = vfs.dirattrs.owners(0, 0);
    late.fresh = true;
    late.keep(d);
    try expect(d.attrs.read() == null);
}

test "directories' bits kept: a filesystem that says them by the path alone is asked once too, for a held directory while no directory moved" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    defer vfs.useChecks(null);
    vfs.dirs.use(.{ .gpa = std.testing.allocator });
    defer vfs.dirs.use(null);
    var gate: Gate = .{};
    vfs.mountRoot(gate.fsByPath());
    var w: vfs.Walked = undefined;

    Searching.as(2);
    for (0..3) |_| try expectEqualStrings("/d/f", try walkOf("/d/f", true, &w));
    try expectEqual(@as(usize, 2), gate.asked());
    // From the held directory: asked by its path, which is its path
    // (no directory was renamed or removed since it was read), and kept.
    const d = try vfs.holdDir("/d", null, true);
    defer vfs.dirs.release(d);
    try expect(d.place.id != 0);
    for (0..3) |_| try expectEqualStrings("/d/f", try walkFrom(d, "/d", "/d/f", &w));
    try expectEqual(@as(usize, 3), gate.asked());
    try vfs.setMode("/d", 0o700);
    for (0..3) |_| try expectError(error.AccessDenied, walkFrom(d, "/d", "/d/f", &w));
    try expectEqual(@as(usize, 4), gate.asked());
    try vfs.setMode("/d", 0o755);
    try expectEqualStrings("/d/f", try walkFrom(d, "/d", "/d/f", &w));
    try expectEqual(@as(usize, 5), gate.asked());

    // While a directory is being renamed or removed somewhere, the path
    // may be another directory's by the time it is asked: what it says
    // decides this walk (as it did before anything was kept), and is
    // not kept as the held directory's.
    try vfs.setMode("/d", 0o711);
    vfs.dirs.moveBegin();
    for (0..2) |_| try expectEqualStrings("/d/f", try walkFrom(d, "/d", "/d/f", &w));
    vfs.dirs.moveEnd();
    try expectEqual(@as(usize, 7), gate.asked());
    try expectEqualStrings("/d/f", try walkFrom(d, "/d", "/d/f", &w));
    try expectEqualStrings("/d/f", try walkFrom(d, "/d", "/d/f", &w));
    try expectEqual(@as(usize, 8), gate.asked());
}

/// A `DirFs` that says the bits and owner of what it has by the handle
/// (`vfs.Fs.meta_at`) and by the path (`vfs.Fs.meta_of`), each asking
/// counted.
const BitsFs = struct {
    var asks: usize = 0;

    fn metaAt(ctx: *anyopaque, handle: u64, out: *vfs.Meta) bool {
        const path = DirFs.of(ctx).count.ram.pathIn(handle, "", 0) catch return false;
        defer std.testing.allocator.free(path);
        return metaOf(ctx, path, out);
    }

    fn metaOf(ctx: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
        const ram = &DirFs.of(ctx).count.ram;
        asks += 1;
        const owner = ram.ownerOf(path) orelse [2]u32{ 0, 0 };
        out.* = .{ .atime = 0, .mtime = 0, .ctime = 0, .nlink = 2, .mode = ram.modeOf(path) orelse 0o755, .uid = owner[0], .gid = owner[1] };
        return true;
    }

    /// `d`'s filesystem, saying them; `by_path`: by the path alone.
    fn fs(d: *DirFs, by_path: bool) vfs.Fs {
        var f = d.fs();
        f.meta_of = metaOf;
        if (!by_path) f.meta_at = metaAt;
        asks = 0;
        return f;
    }
};

/// `rest`, which begins with `..`, walked as given from the held
/// directory `d` as the system call layer does (`syscall.Path.heldGiven`):
/// from the directory above it that the `..` lead to (`vfs.Above`), whose
/// path is copied before what comes after them (`after`).
fn givenAbove(d: *const vfs.Dir, ups: []const u8, after: []const u8, w: *vfs.Walked) ![]const u8 {
    const s = vfs.dirs.seen();
    const text = vfs.dirs.textOf(d);
    var up = vfs.Above.of(d, text, vfs.dirs.handlesOf(d), ups, s).?;
    return givenAt(text[0..up.from.len], &up.from, after, true, null, w);
}

test "directories' bits kept: the directory a `..` from a held one leads to is searched by what its entry keeps, and a change of it is seen" {
    for ([_]bool{ false, true }) |by_path| {
        var u: Using = undefined;
        try u.start();
        defer u.done();
        defer vfs.useChecks(null);
        vfs.dirs.use(.{ .gpa = std.testing.allocator });
        defer vfs.dirs.use(null);
        var root: DirFs = undefined;
        root.init();
        defer root.deinit();
        root.count.lasting = true;
        vfs.mountRoot(BitsFs.fs(&root, by_path));
        try vfs.mkdir("/a");
        try vfs.mkdir("/a/b");
        try vfs.mkdir("/a/b/c");
        _ = try vfs.create("/a/b/x");
        var w: vfs.Walked = undefined;
        // The working directory of a process, come to by its names: by a
        // caller that is not checked, so nothing is kept of any bits yet.
        try expectEqualStrings("/a/b/c", try walkOf("/a/b/c", true, &w));
        const c = try vfs.holdDir("/a/b/c", &w, true);
        defer vfs.dirs.release(c);
        try expect(c.place.id != 0);
        try expectEqual(@as(usize, 0), BitsFs.asks);

        // User 2's `stat("../x")`: the walk starts at `b`, which it comes
        // to by no name, and searches it alone. Asked of the filesystem
        // once, and kept with the entry `b` has in the cache of names.
        Searching.as(2);
        try expectEqualStrings("/a/b/x", (try walkHeld(c, "../x", &w)).?);
        try expect(w.kind == .file);
        try expectEqual(@as(usize, 1), BitsFs.asks);
        try expectEqual(@as(usize, 1), Searching.asked);
        // The second, and each after it, the path walked as given too:
        // decided by the user's rights still, and no filesystem asked.
        for (0..3) |_| {
            try expectEqualStrings("/a/b/x", (try walkHeld(c, "../x", &w)).?);
            try expectEqualStrings("/a/b/x", try givenAbove(c, "..", "x", &w));
        }
        try expectEqual(@as(usize, 1), BitsFs.asks);
        try expectEqual(@as(usize, 1 + 3 * 2), Searching.asked);
        // The directory a name is made in is checked by the same words:
        // they go out with the walk's answer.
        try expectEqualStrings("/a/b/new", (try walkHeld(c, "../new", &w)).?);
        try expect(w.kind == .none);
        try expect(vfs.parentAttrs("/a/b/new", &w).?.mode == 0o755);
        try expectEqual(@as(usize, 1), BitsFs.asks);
        // A walk that comes to `b` by its name finds them there: it asks
        // for the mount's own directory and for `a` alone.
        try expectEqualStrings("/a/b/x", try walkOf("/a/b/x", true, &w));
        try expectEqual(@as(usize, 3), BitsFs.asks);
        // As one does that goes up from `b` and comes down to it again.
        try expectEqualStrings("/a/b/x", try givenAbove(c, "..", "../b/x", &w));
        try expectEqual(@as(usize, 3), BitsFs.asks);

        // `chmod 700 /a/b`: the next such walk is refused, having asked
        // again, once; the refusal is kept as the grant was.
        try vfs.setMode("/a/b", 0o700);
        try expectError(error.AccessDenied, walkHeld(c, "../x", &w));
        try expectEqual(@as(usize, 4), BitsFs.asks);
        for (0..3) |_| {
            try expectError(error.AccessDenied, walkHeld(c, "../x", &w));
            try expectError(error.AccessDenied, givenAbove(c, "..", "x", &w));
        }
        try expectEqual(@as(usize, 4), BitsFs.asks);
        // `..` alone names the directory, which is not searched for it
        // (the held one is, and the walk does not go through that).
        try expectEqualStrings("/a/b", (try walkHeld(c, "..", &w)).?);
        // Open again: seen by the next walk, asked once.
        try vfs.setMode("/a/b", 0o711);
        for (0..3) |_| try expectEqualStrings("/a/b/x", (try walkHeld(c, "../x", &w)).?);
        try expectEqual(@as(usize, 5), BitsFs.asks);

        // Two levels up: `a`, whose entry is under the mount's own
        // directory, and whose words a walk by its name kept already.
        _ = try vfs.create("/a/y");
        try expectEqualStrings("/a/y", try walkOf("/a/y", true, &w));
        const before = BitsFs.asks;
        try expectEqualStrings("/a/y", (try walkHeld(c, "../../y", &w)).?);
        try expectEqualStrings("/a/y", try givenAbove(c, "../..", "y", &w));
        try expectEqual(before, BitsFs.asks);
        try vfs.setMode("/a", 0o700);
        try expectError(error.AccessDenied, walkHeld(c, "../../y", &w));
        try expectError(error.AccessDenied, givenAbove(c, "../..", "y", &w));
        // (`b` is not gone through on the way to `x` from `c`: `a`'s
        // bits do not close it.)
        try expectEqualStrings("/a/b/x", (try walkHeld(c, "../x", &w)).?);
        try vfs.setMode("/a", 0o755);

        // The directory renamed: `..` is that directory still, under its
        // new name, with the bits it has, whatever is made at its old
        // path.
        try vfs.rename("/a/b", "/a/q");
        try vfs.mkdir("/a/b");
        try vfs.setMode("/a/b", 0o700);
        for (0..2) |_| try expectEqualStrings("/a/q/x", (try walkHeld(c, "../x", &w)).?);
        try vfs.setMode("/a/q", 0o700);
        for (0..2) |_| try expectError(error.AccessDenied, walkHeld(c, "../x", &w));
        try vfs.setMode("/a/q", 0o755);
        try expectEqualStrings("/a/q/x", (try walkHeld(c, "../x", &w)).?);

        // With no entry in the cache (it was dropped), the filesystem
        // decides, as before anything was kept.
        u.cache.clear();
        try expectEqualStrings("/a/q/x", (try walkHeld(c, "../x", &w)).?);
        try vfs.setMode("/a/q", 0o700);
        try expectError(error.AccessDenied, walkHeld(c, "../x", &w));
        try expectError(error.AccessDenied, givenAbove(c, "..", "x", &w));
    }
}

test "directories' bits kept: each call that changes them is seen by the next walk, through every mount of the filesystem" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    defer vfs.useChecks(null);
    vfs.dirs.use(.{ .gpa = std.testing.allocator });
    defer vfs.dirs.use(null);
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/vol");
    try vfs.mkdir("/tree");
    // A volume mounted whole, and its own directory a second time as a
    // tree of it (`subtree.zig`): `d` is one directory, seen at /vol/d
    // and at /tree/d.
    var gate: Gate = .{};
    try vfs.mount("/vol", gate.fs());
    var tree: vfs.Fs = undefined;
    const inner = gate.fs();
    try expect(vfs.subtree.make(std.testing.allocator, &inner, "/", &tree));
    defer vfs.subtree.destroy(tree);
    try vfs.mount("/tree", tree);
    defer _ = vfs.unmount("/tree") catch {};
    const held = try vfs.holdDir("/tree/d", null, true);
    defer vfs.dirs.release(held);

    const Decide = struct {
        var mode: u16 = 0;
        var owner: u32 = 0;
        fn bits(_: *const anyopaque, _: vfs.Attrs) vfs.Error!u16 {
            return mode;
        }
        fn who(_: *const anyopaque, _: vfs.Attrs) vfs.Error![2]?u32 {
            return .{ owner, null };
        }
    };
    const Call = enum { mode, mode_checked, owner, owner_checked };
    var w: vfs.Walked = undefined;
    Searching.as(2);
    // `d` is 0700 throughout: its owner alone searches it. Each call
    // changes who that is, or the bits, through one mount; the walks
    // through both, and from the held directory, are decided by it at
    // once, with what they kept before each change.
    try vfs.setMode("/vol/d", 0o700);
    var round: usize = 0;
    for ([_][]const u8{ "/vol/d", "/tree/d" }) |by| {
        for ([_]Call{ .mode, .mode_checked, .owner, .owner_checked }) |call| {
            for ([_]bool{ true, false }) |open| {
                round += 1;
                // (A walk's answer for the calls that take one.)
                var found: vfs.Walked = undefined;
                Searching.who.effective = @import("cred").bit(.dac_read_search);
                _ = try walkOf(by, true, &found);
                Searching.who.effective = 0;
                switch (call) {
                    .mode => try vfs.setModeWalked(by, &found, if (open) 0o755 else 0o700),
                    .mode_checked => {
                        Decide.mode = if (open) 0o755 else 0o700;
                        try vfs.setModeChecked(by, &found, .{ .ctx = &Decide.mode, .f = Decide.bits });
                    },
                    .owner => try vfs.setOwnerWalked(by, &found, if (open) 2 else 0, null, false),
                    .owner_checked => {
                        Decide.owner = if (open) 2 else 0;
                        try vfs.setOwnerChecked(by, null, false, .{ .ctx = &Decide.owner, .f = Decide.who });
                    },
                }
                for ([_][]const u8{ "/vol/d/f", "/tree/d/f" }) |path| {
                    // Twice: what the first walk kept says the same.
                    for (0..2) |_| {
                        if (open) {
                            try expectEqualStrings(path, try walkOf(path, true, &w));
                        } else try expectError(error.AccessDenied, walkOf(path, true, &w));
                    }
                }
                for (0..2) |_| {
                    if (open) {
                        try expectEqualStrings("/tree/d/f", try walkFrom(held, "/tree/d", "/tree/d/f", &w));
                    } else try expectError(error.AccessDenied, walkFrom(held, "/tree/d", "/tree/d/f", &w));
                }
            }
        }
    }
    try expectEqual(@as(usize, 16), round);

    // A file's bits are not kept, and a change of them (as a write makes
    // when it clears a set-ID bit) leaves what is kept of the
    // directories' alone: nothing is asked again.
    try vfs.setMode("/vol/d", 0o755);
    try expectEqualStrings("/vol/d/f", try walkOf("/vol/d/f", true, &w));
    try expectEqualStrings("/tree/d/f", try walkOf("/tree/d/f", true, &w));
    var file: vfs.Walked = undefined;
    _ = try walkOf("/vol/d/f", true, &file);
    try expect(file.kind == .file and file.handle != 0);
    const asked = gate.asked();
    const count = vfs.dirattrs.genNow();
    try expectError(error.Invalid, vfs.setModeWalked("/vol/d/f", &file, 0o644));
    try expectEqual(count, vfs.dirattrs.genNow());
    try expectEqualStrings("/vol/d/f", try walkOf("/vol/d/f", true, &w));
    try expectEqual(asked, gate.asked());
}

test "directories' bits kept: what a walk asked before a change began is not kept after it" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    defer vfs.useChecks(null);
    var gate: Gate = .{};
    vfs.mountRoot(gate.fs());
    var w: vfs.Walked = undefined;
    Searching.as(2);

    // A walk beside a `chmod` that has begun and is not made yet: it is
    // decided by the bits as they are (the old ones), and keeps nothing,
    // since the change may be made before or after what it asked.
    const Beside = struct {
        var refused: bool = false;
        fn walkNow() void {
            var found: vfs.Walked = undefined;
            var out: [64]u8 = undefined;
            var scratch: [64]u8 = undefined;
            _ = vfs.walk(&out, &scratch, "/d/f", true, null, &found, false, null) catch {
                refused = true;
            };
        }
    };
    gate.inside = Beside.walkNow;
    try vfs.setMode("/d", 0o700);
    try expect(!Beside.refused);
    // The walk after it asks, and is refused.
    const asked = gate.asked();
    try expectError(error.AccessDenied, walkOf("/d/f", true, &w));
    try expectEqual(asked + 2, gate.asked());
    // Now kept.
    try expectError(error.AccessDenied, walkOf("/d/f", true, &w));
    try expectEqual(asked + 2, gate.asked());
}

// The directory a name is made or removed in (`vfs.parentAttrs`): the
// calls that make and remove a name are checked by what the walk of
// their path read of that directory where it searched it
// (`vfs.Walked.dir_attrs`), and ask no filesystem for it again.

/// What `parentAttrs` says by the walk's answer `w` is what the
/// filesystem says of the directory `path` is in, asked by the path.
fn expectParentRight(path: []const u8, w: *const vfs.Walked) !void {
    const by_walk = vfs.parentAttrs(path, w) orelse return error.TestUnexpectedResult;
    const by_path = vfs.parentAttrs(path, null) orelse return error.TestUnexpectedResult;
    try expectEqual(by_path.mode, by_walk.mode);
    try expectEqual(by_path.uid, by_walk.uid);
    try expectEqual(by_path.gid, by_walk.gid);
}

test "the directory a name is made or removed in: checked by what the walk read of it, with no filesystem asked" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    defer vfs.useChecks(null);
    var gate: Gate = .{};
    // `d` is another user's and closed to its group: not what the
    // mount's own directory says.
    gate.d.store(Gate.pair(0o751, 5), .seq_cst);
    vfs.mountRoot(gate.fs());
    var w: vfs.Walked = undefined;

    // User 2 (as user 1000 of a system: checked). Each path as `open`
    // with `O_CREAT` and `unlink` walk it, by both walks: a name that is
    // not there and one that is, in `d` and in the mount's own directory.
    Searching.as(2);
    const Case = struct { path: []const u8, mode: u16, uid: u32 };
    const cases = [_]Case{
        .{ .path = "/d/new", .mode = 0o751, .uid = 5 },
        .{ .path = "/d/f", .mode = 0o751, .uid = 5 },
        .{ .path = "/new", .mode = 0o755, .uid = 0 },
        .{ .path = "/f", .mode = 0o755, .uid = 0 },
    };
    for (0..3) |round| {
        for (cases) |c| {
            for ([_]bool{ false, true }) |as_given| {
                const text = if (as_given) try given(c.path, true, &w) else try walkOf(c.path, true, &w);
                try expectEqualStrings(c.path, text);
                // The walk asked each directory once, the first time it
                // went through it, and nothing since.
                if (round != 0) try expectEqual(@as(usize, 2), gate.asked());
                const before = gate.asked();
                // Who may make a name there and what a new file's group
                // is (`open` with `O_CREAT` asks twice), or who may
                // remove one (`unlink`, once): by what the walk read.
                for (0..3) |_| {
                    const a = vfs.parentAttrs(text, &w) orelse return error.TestUnexpectedResult;
                    try expectEqual(c.mode, a.mode);
                    try expectEqual(c.uid, a.uid);
                }
                try expectEqual(before, gate.asked());
            }
        }
    }
    try expectEqual(@as(usize, 2), gate.asked());

    // The same directory by other texts of its path.
    for ([_][]const u8{ "/d/./new", "//d//new", "/d/../d/new", "/d/new/." }) |path| {
        const text = given(path, true, &w) catch |e| {
            // (`new` is not there: `.` in it is nothing.)
            try expectEqual(error.NotFound, e);
            continue;
        };
        try expectEqualStrings("/d/new", text);
        try expectEqual(@as(u16, 0o751), vfs.parentAttrs(text, &w).?.mode);
    }
    try expectEqual(@as(usize, 2), gate.asked());

    // A caller that is not checked (user 0 with its capabilities) reads
    // nothing kept on its walk: what it wants of the directory (a new
    // file's group) is asked of the filesystem, by the directory's
    // handle, as before.
    Searching.as(2);
    Searching.who.effective = @import("cred").bit(.dac_read_search);
    _ = try given("/d/new", true, &w);
    try expectEqual(@as(u64, 0), w.dir_attrs);
    try expectEqual(@as(u16, 0o751), vfs.parentAttrs("/d/new", &w).?.mode);
    try expectEqual(@as(usize, 3), gate.asked());

    // With no cache of names the walk knows no directory by a handle
    // below the mount's own, and hands out nothing for one: asked.
    vfs.useNames(null);
    Searching.as(2);
    _ = try given("/d/new", true, &w);
    const cold = gate.asked();
    try expectEqual(@as(u16, 0o751), vfs.parentAttrs("/d/new", &w).?.mode);
    try expectEqual(cold + 1, gate.asked());
}

test "the directory a name is made or removed in: a chmod or chown of it between the walk and the check is seen" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    defer vfs.useChecks(null);
    var gate: Gate = .{};
    vfs.mountRoot(gate.fs());
    var w: vfs.Walked = undefined;
    Searching.as(2);

    for ([_]bool{ false, true }) |as_given| {
        try vfs.setMode("/d", 0o777);
        try vfs.setOwner("/d", 0, null);
        // The walk goes through `d` while anyone may write it, and what
        // it read says so.
        for (0..2) |_| _ = if (as_given) try given("/d/new", true, &w) else try walkOf("/d/new", true, &w);
        var asked = gate.asked();
        try expectEqual(@as(u16, 0o777), vfs.parentAttrs("/d/new", &w).?.mode);
        try expectEqual(asked, gate.asked());

        // `chmod 755 d` before the check is made: the check is by the
        // bits the directory has now, asked of the filesystem, and
        // user 2 may make no name there.
        try vfs.setMode("/d", 0o755);
        asked = gate.asked();
        var a = vfs.parentAttrs("/d/new", &w).?;
        try expectEqual(@as(u16, 0o755), a.mode);
        try expectEqual(@as(u32, 0), a.uid);
        try expectEqual(asked + 1, gate.asked());
        // (Nothing the walk read is right again: asked each time.)
        try expectEqual(@as(u16, 0o755), vfs.parentAttrs("/d/new", &w).?.mode);
        try expectEqual(asked + 2, gate.asked());

        // And a `chown` between the two: the owner it has now.
        for (0..2) |_| _ = if (as_given) try given("/d/new", true, &w) else try walkOf("/d/new", true, &w);
        asked = gate.asked();
        try expectEqual(@as(u32, 0), vfs.parentAttrs("/d/new", &w).?.uid);
        try expectEqual(asked, gate.asked());
        try vfs.setOwner("/d", 2, null);
        a = vfs.parentAttrs("/d/new", &w).?;
        try expectEqual(@as(u32, 2), a.uid);
        try expectEqual(asked + 1, gate.asked());

        // A change of another directory's bits (one count for all): what
        // the walk read of `d` is not gone by either, and the answer is
        // the same.
        for (0..2) |_| _ = if (as_given) try given("/d/new", true, &w) else try walkOf("/d/new", true, &w);
        try vfs.setMode("/", 0o755);
        asked = gate.asked();
        a = vfs.parentAttrs("/d/new", &w).?;
        try expectEqual(@as(u16, 0o755), a.mode);
        try expectEqual(@as(u32, 2), a.uid);
        try expectEqual(asked + 1, gate.asked());
    }

    // A walk beside a change that has begun and is not made yet hands
    // out nothing (the change may be made before or after what it
    // asked): the check after the change asks, and sees it.
    try vfs.setMode("/d", 0o777);
    const Beside = struct {
        var found: vfs.Walked = undefined;
        var failed: bool = false;
        fn walkNow() void {
            var out: [64]u8 = undefined;
            var scratch: [64]u8 = undefined;
            _ = vfs.walk(&out, &scratch, "/d/new", true, null, &found, false, null) catch {
                failed = true;
            };
        }
    };
    gate.inside = Beside.walkNow;
    try vfs.setMode("/d", 0o700);
    try expect(!Beside.failed);
    try expectEqual(@as(u64, 0), Beside.found.dir_attrs);
    try expectEqual(@as(u16, 0o700), vfs.parentAttrs("/d/new", &Beside.found).?.mode);
}

test "the directory a name is made or removed in: through links, dots and mounts it is the directory the path walked names it in" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    defer vfs.useChecks(null);
    var root = CountFs.init();
    defer root.deinit();
    var other = CountFs.init();
    defer other.deinit();
    Searching.root_mode = 0o751;
    Searching.mounted = &other;
    defer Searching.root_mode = 0o755;
    defer Searching.mounted = null;
    vfs.mountRoot(ModesFs.fs(&root));
    // Each directory with bits of its own, so that one taken for
    // another shows.
    try root.ram.mkdir("/a");
    try root.ram.setMode("/a", 0o711);
    try root.ram.mkdir("/a/b");
    try root.ram.setMode("/a/b", 0o733);
    root.ram.release(try root.ram.create("/a/b/f"));
    try root.ram.symlink("/a/here", ".");
    try root.ram.symlink("/a/down", "b");
    try root.ram.symlink("/a/file", "b/f");
    try root.ram.symlink("/a/b/up", "..");
    try root.ram.symlink("/a/away", "/mnt/x");
    try root.ram.mkdir("/mnt");
    try vfs.mount("/mnt", ModesFs.fs(&other));
    try other.ram.mkdir("/sub");
    try other.ram.setMode("/sub", 0o777);
    other.ram.release(try other.ram.create("/x"));

    const Case = struct { path: []const u8, to: []const u8, mode: u16, plain: bool = true };
    const cases = [_]Case{
        .{ .path = "/a/b/f", .to = "/a/b/f", .mode = 0o733 },
        .{ .path = "/a/b/new", .to = "/a/b/new", .mode = 0o733 },
        .{ .path = "/a/b", .to = "/a/b", .mode = 0o711 },
        .{ .path = "/a", .to = "/a", .mode = 0o755 },
        // A link that is the last name, to the directory it is in, to
        // one below and above: the directory the name it
        // leads to is in, not the link's.
        .{ .path = "/a/here", .to = "/a", .mode = 0o755 },
        .{ .path = "/a/down", .to = "/a/b", .mode = 0o711 },
        .{ .path = "/a/file", .to = "/a/b/f", .mode = 0o733 },
        .{ .path = "/a/b/up", .to = "/a", .mode = 0o755 },
        .{ .path = "/a/down/new", .to = "/a/b/new", .mode = 0o733 },
        .{ .path = "/a/b/up/b/new", .to = "/a/b/new", .mode = 0o733 },
        // A mount point is in the directory of the mount above it; a
        // name in the mount's own directory, in that one.
        .{ .path = "/mnt", .to = "/mnt", .mode = 0o755 },
        .{ .path = "/mnt/x", .to = "/mnt/x", .mode = 0o751 },
        .{ .path = "/mnt/new", .to = "/mnt/new", .mode = 0o751 },
        .{ .path = "/mnt/sub/new", .to = "/mnt/sub/new", .mode = 0o777 },
        .{ .path = "/a/away", .to = "/mnt/x", .mode = 0o751 },
        // Dots, which only the walk of a path as given takes.
        .{ .path = "/a/b/.", .to = "/a/b", .mode = 0o711, .plain = false },
        .{ .path = "/a/b/..", .to = "/a", .mode = 0o755, .plain = false },
        .{ .path = "/a/b/../b/f", .to = "/a/b/f", .mode = 0o733, .plain = false },
        .{ .path = "/a/b/../..", .to = "/", .mode = 0o755, .plain = false },
        .{ .path = "/a/down/.", .to = "/a/b", .mode = 0o711, .plain = false },
        .{ .path = "/a/down/..", .to = "/a", .mode = 0o755, .plain = false },
        .{ .path = "/a/here/b/up/here", .to = "/a", .mode = 0o755, .plain = false },
        .{ .path = "/mnt/sub/..", .to = "/mnt", .mode = 0o755, .plain = false },
        .{ .path = "/mnt/sub/../x", .to = "/mnt/x", .mode = 0o751, .plain = false },
    };
    var w: vfs.Walked = undefined;
    // User 0, whose walks read nothing, and user 2 (its group and the
    // others search every one of these); cold, then by what the walks
    // before kept, then with no cache of names.
    for (0..3) |round| {
        if (round == 2) vfs.useNames(null);
        for ([_]u32{ 0, 2 }) |user| {
            Searching.as(user);
            if (user == 0) Searching.who.effective = @import("cred").bit(.dac_read_search);
            for (cases) |c| {
                for ([_]bool{ false, true }) |as_given| {
                    if (!as_given and !c.plain) continue;
                    const text = if (as_given) try given(c.path, true, &w) else try walkOf(c.path, true, &w);
                    try expectEqualStrings(c.to, text);
                    if (text.len == 1) continue; // (the root is in nothing)
                    try expectEqual(c.mode, vfs.parentAttrs(text, &w).?.mode);
                    try expectParentRight(text, &w);
                }
            }
        }
    }
}

test "directories' bits kept: walks beside chmod and chown from several threads, each decided by the bits and owner before or after" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    defer vfs.useChecks(null);
    vfs.useStripes(stripeOfThread);
    defer vfs.useStripes(null);
    vfs.dirs.use(.{ .gpa = std.testing.allocator });
    defer vfs.dirs.use(null);
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/g");
    var gate: Gate = .{};
    try vfs.mount("/g", gate.fs());
    const held = try vfs.holdDir("/g/d", null, true);
    defer vfs.dirs.release(held);
    Searching.asUncounted(2);

    // What a directory is given in turn, one thing changed a step: bits,
    // owner, bits, owner, bits. User 2 searches it in every other state,
    // and a mix of one state's bits with another's owner would let it in
    // (0700 with user 2, 0077 with user 0) where neither state does.
    const State = struct { mode: u16, uid: u32, open: bool };
    const states = [_]State{
        .{ .mode = 0o755, .uid = 0, .open = true },
        .{ .mode = 0o700, .uid = 0, .open = false },
        .{ .mode = 0o700, .uid = 2, .open = true },
        .{ .mode = 0o077, .uid = 2, .open = false },
        .{ .mode = 0o077, .uid = 0, .open = true },
    };
    const Shared = struct {
        /// Changes begun and ended: odd while one is made.
        phase: std.atomic.Value(u64) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),
        wrong: std.atomic.Value(usize) = .init(0),
        decided: std.atomic.Value(usize) = .init(0),
        grants: std.atomic.Value(usize) = .init(0),
        refusals: std.atomic.Value(usize) = .init(0),
    };
    const Way = enum { entry, root, held };
    const Walker = struct {
        fn run(id: usize, way: Way, dir: *const vfs.Dir, sh: *Shared) void {
            stripe = id;
            var out: [64]u8 = undefined;
            var scratch: [64]u8 = undefined;
            var w: vfs.Walked = undefined;
            while (!sh.stop.load(.acquire)) {
                const before = sh.phase.load(.seq_cst);
                var from: vfs.From = .of(dir, "/g/d".len, vfs.dirs.seen());
                const got = switch (way) {
                    .entry => vfs.walk(&out, &scratch, "/g/d/f", true, null, &w, false, null),
                    .root => vfs.walk(&out, &scratch, "/g/f", true, null, &w, false, null),
                    .held => vfs.walk(&out, &scratch, "/g/d/f", true, null, &w, false, &from),
                };
                // (What a walk from the held directory asked is kept with
                // its object, as the system call layer keeps it.)
                from.keep(dir);
                const after = sh.phase.load(.seq_cst);
                const open = if (got) |_| true else |e| if (e == error.AccessDenied) false else {
                    _ = sh.wrong.fetchAdd(1, .monotonic);
                    continue;
                };
                // With no change beside the walk, the state it met is
                // known, and it must have been decided by that one.
                if (before != after or before & 1 != 0) continue;
                _ = sh.decided.fetchAdd(1, .monotonic);
                _ = (if (open) &sh.grants else &sh.refusals).fetchAdd(1, .monotonic);
                if (open != states[(before / 2) % states.len].open) _ = sh.wrong.fetchAdd(1, .monotonic);
            }
        }
    };
    for ([_]Way{ .entry, .root, .held }) |way| {
        // The directory changed: `d`, or the mount's own.
        const path: []const u8 = if (way == .root) "/g" else "/g/d";
        var sh: Shared = .{};
        var walkers: [3]std.Thread = undefined;
        for (&walkers, 1..) |*t, i| t.* = try std.Thread.spawn(.{}, Walker.run, .{ i, way, held, &sh });
        var step: usize = 0;
        while (step < 4000 or sh.grants.load(.monotonic) < 200 or sh.refusals.load(.monotonic) < 200) : (step += 1) {
            if (step > 400_000) break;
            const to = states[(step + 1) % states.len];
            const now = states[step % states.len];
            _ = sh.phase.fetchAdd(1, .seq_cst);
            if (to.mode != now.mode) try vfs.setMode(path, to.mode) else try vfs.setOwner(path, to.uid, null);
            _ = sh.phase.fetchAdd(1, .seq_cst);
            // Walks with nothing beside them, between the changes.
            const seen = sh.decided.load(.monotonic);
            var waited: usize = 0;
            while (sh.decided.load(.monotonic) == seen and waited < 1 << 16) : (waited += 1) {
                if (waited % 64 == 63) std.Thread.yield() catch {};
            }
        }
        sh.stop.store(true, .release);
        for (walkers) |t| t.join();
        // Back to the first state for the next way.
        while (step % states.len != 0) : (step += 1) {
            const to = states[(step + 1) % states.len];
            const now = states[step % states.len];
            if (to.mode != now.mode) try vfs.setMode(path, to.mode) else try vfs.setOwner(path, to.uid, null);
        }
        try expectEqual(@as(usize, 0), sh.wrong.load(.monotonic));
        try expect(sh.grants.load(.monotonic) >= 200 and sh.refusals.load(.monotonic) >= 200);
    }
}

// The filesystems the kernel makes up (`fs/proc.zig`, `fs/sysfs.zig`,
// `fs/devpts.zig`): nothing of them is kept in the cache of names, and
// their handles say what a directory is (a process's by its ID), so they
// last, and a name is found by the handle.

/// A filesystem shaped as `/proc`: `/<pid>` for each process alive, with
/// a file `stat` and a directory `task` holding a file `comm`. A
/// directory's handle is made of its kind and the process's ID, above
/// 2^40 for the IDs used here (as `/proc`'s handles of a thread's
/// directory and of `/sys`'s are), and a name is found by it.
const ProcLike = struct {
    alive: [128]bool = @splat(false),
    by_path: usize = 0,
    by_handle: usize = 0,

    const ROOT: u64 = 1;
    const PID_DIR: u64 = 2;
    const TASK_DIR: u64 = 3;
    const STAT: u64 = 4;
    const COMM: u64 = 5;

    fn handleOf(kind: u64, pid: u64) u64 {
        return kind | pid << 34;
    }

    fn of(ctx: *anyopaque) *ProcLike {
        return @ptrCast(@alignCast(ctx));
    }

    /// What `kind` named `name` is in the directory `dir`: its kind and
    /// handle, or none.
    fn child(self: *const ProcLike, dir: u64, name: []const u8, out: *vfs.What) void {
        out.* = .{ .kind = .none };
        const kind = dir & 0xff;
        const pid = dir >> 34;
        switch (kind) {
            ROOT => {
                const n = std.fmt.parseInt(u64, name, 10) catch return;
                if (n >= self.alive.len or !self.alive[n]) return;
                out.* = .{ .kind = .directory, .handle = handleOf(PID_DIR, n) };
            },
            PID_DIR, TASK_DIR => {
                // (A process that has ended has nothing, whatever names
                // its directory: not another's.)
                if (pid >= self.alive.len or !self.alive[pid]) return;
                if (kind == PID_DIR and std.mem.eql(u8, name, "stat")) out.* = .{ .kind = .file, .handle = handleOf(STAT, pid) };
                if (kind == PID_DIR and std.mem.eql(u8, name, "task")) out.* = .{ .kind = .directory, .handle = handleOf(TASK_DIR, pid) };
                if (kind == TASK_DIR and std.mem.eql(u8, name, "comm")) out.* = .{ .kind = .file, .handle = handleOf(COMM, pid) };
            },
            else => {},
        }
    }

    fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, _: []u8) void {
        const self = of(ctx);
        self.by_path += 1;
        out.* = .{ .kind = .directory, .handle = ROOT };
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |name| {
            if (out.kind != .directory) {
                out.* = .{ .kind = .none };
                return;
            }
            self.child(out.handle, name, out);
        }
    }

    fn whatIn(ctx: *anyopaque, dir: u64, name: []const u8, out: *vfs.What, _: []u8) void {
        const self = of(ctx);
        self.by_handle += 1;
        self.child(dir, name, out);
    }

    fn metaAt(ctx: *anyopaque, handle: u64, out: *vfs.Meta) bool {
        const self = of(ctx);
        const pid = handle >> 34;
        if (handle != ROOT and (pid >= self.alive.len or !self.alive[pid])) return false;
        out.* = .{ .atime = 0, .mtime = 0, .ctime = 0, .nlink = 2, .mode = 0o555, .ino = handle };
        return true;
    }

    fn lookup(_: *anyopaque, _: []const u8) ?vfs.Node {
        return null;
    }

    fn fs(self: *ProcLike) vfs.Fs {
        return .{ .ctx = self, .root = ROOT, .dirs_last = true, .uncached = true, .lookup = lookup, .what = what, .what_in = whatIn, .meta_at = metaAt };
    }
};

/// A `ModesFs` whose files take a mode and an owner through their nodes
/// and by their paths, and that makes a file with neither
/// (no `vfs.Fs.create_as`): as FAT32 and `/dev` are, and as a `tmpfs`
/// and a filesystem laid over others were.
const OwnedFs = struct {
    const File = @FieldType(CountFs, "ram").File;
    /// How often an owner was given by a path, and through a node.
    var by_path: usize = 0;
    var by_node: usize = 0;

    fn fileOf(node: *const vfs.Node) *File {
        return @ptrFromInt(node.ctx);
    }

    fn readNone(_: *const vfs.Node, _: u64, _: []u8) usize {
        return 0;
    }

    fn meta(node: *const vfs.Node) vfs.Meta {
        const f = fileOf(node);
        return .{ .atime = 0, .mtime = 0, .ctime = 0, .nlink = f.nlink, .mode = f.mode, .uid = f.uid, .gid = f.gid };
    }

    fn setNodeMode(node: *const vfs.Node, mode: u16) vfs.Error!void {
        fileOf(node).mode = mode & 0o7777;
    }

    fn setNodeOwner(node: *const vfs.Node, uid: ?u32, gid: ?u32, _: bool) vfs.Error!void {
        by_node += 1;
        const f = fileOf(node);
        if (uid) |u| f.uid = u;
        if (gid) |g| f.gid = g;
    }

    const ops: vfs.Ops = .{ .read = readNone, .meta = meta, .set_mode = setNodeMode, .set_owner = setNodeOwner };
    /// A file whose node takes a mode alone.
    const ops_no_owner: vfs.Ops = .{ .read = readNone, .meta = meta, .set_mode = setNodeMode };
    var owners: bool = true;

    fn create(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!vfs.Node {
        const c = ModesFs.of(ctx);
        const path = try c.pathOf(at);
        defer CountFs.done(path);
        const f = c.ram.create(path) catch |e| return switch (e) {
            error.Exists => error.Exists,
            error.NotFound => error.NotFound,
            error.NotDirectory => error.NotDirectory,
            else => error.NoSpace,
        };
        c.ram.release(f); // (its name holds it)
        return .{ .size = 0, .ctx = @intFromPtr(f), .ops = if (owners) &ops else &ops_no_owner };
    }

    fn setOwner(ctx: *anyopaque, at: *const vfs.Name, uid: ?u32, gid: ?u32, clear_setid: bool) vfs.ChangeError!void {
        by_path += 1;
        const c = ModesFs.of(ctx);
        const path = try c.pathOf(at);
        defer CountFs.done(path);
        c.ram.setOwner(path, uid, gid, clear_setid) catch return error.Invalid;
    }

    fn fs(c: *CountFs) vfs.Fs {
        var f = ModesFs.fs(c);
        f.create = create;
        f.set_owner = setOwner;
        by_path = 0;
        by_node = 0;
        owners = true;
        return f;
    }
};

test "a file made with its mode and owner, on a filesystem that makes a file with neither: given through its node, with no second walk and no change of a directory's bits counted" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    defer vfs.useChecks(null);
    var root = CountFs.init();
    defer root.deinit();
    root.lasting = true;
    vfs.mountRoot(OwnedFs.fs(&root));
    Searching.mounted = &root;
    defer Searching.mounted = null;
    Searching.root_mode = 0o755;
    try vfs.mkdirWalked("/d", null, 0o777, 0, 0);
    try vfs.mkdirWalked("/d/e", null, 0o1777, 0, 0);
    var w: vfs.Walked = undefined;

    Searching.as(1000);
    const Case = struct { path: []const u8, mode: u16, uid: u32, gid: u32, walked: bool };
    const cases = [_]Case{
        .{ .path = "/d/mine", .mode = 0o640, .uid = 1000, .gid = 1000, .walked = true },
        .{ .path = "/d/e/by-path", .mode = 0o600, .uid = 1000, .gid = 1000, .walked = false },
        .{ .path = "/d/e/group", .mode = 0o2664, .uid = 0, .gid = 7, .walked = true },
        .{ .path = "/d/roots", .mode = 0o400, .uid = 0, .gid = 0, .walked = true },
    };
    for (cases) |c| {
        // The walk `open` with `O_CREAT` makes, twice: every directory
        // of the path asked for its bits by the first, and kept.
        for (0..2) |_| try expectEqualStrings(c.path, try walkOf(c.path, true, &w));
        try expect(w.kind == .none);
        const count = vfs.dirattrs.genNow();
        const whats = root.whats;
        const node = try vfs.createAs(c.path, if (c.walked) &w else null, .{ .mode = c.mode, .uid = c.uid, .gid = c.gid });
        defer vfs.release(&node);
        try expectEqual(count, vfs.dirattrs.genNow());
        // With the walk's answer the filesystem is asked for no name: the
        // file is made in the directory the walk found, and its owner
        // given to the file made.
        if (c.walked) try expectEqual(whats, root.whats);
        const m = vfs.metaOf(&node).?;
        try expectEqual(c.mode, m.mode);
        try expectEqual(c.uid, m.uid);
        try expectEqual(c.gid, m.gid);
        try expectEqual(c.mode, root.ram.modeOf(c.path).?);
        try expectEqual([2]u32{ c.uid, c.gid }, root.ram.ownerOf(c.path).?);
        // The walks after it read what was kept of each directory.
        try expectEqualStrings(c.path, try walkOf(c.path, true, &w));
        try expect(w.kind == .file);
    }
    // User 0's file with user 0's group is given no owner (it has that
    // one), the others one each, and none by a path.
    try expectEqual(@as(usize, 3), OwnedFs.by_node);
    try expectEqual(@as(usize, 0), OwnedFs.by_path);

    // A `chown` of the file by its path, with no walk's answer that says
    // it is a file, is counted, as one that may be a directory's: what
    // making the file did before its owner went through the node.
    const count = vfs.dirattrs.genNow();
    try vfs.setOwner("/d/mine", 1000, 5);
    try expect(vfs.dirattrs.genNow() != count);
    try expectEqual(@as(usize, 1), OwnedFs.by_path);

    // A file whose node takes no owner is made all the same, with its
    // mode, and nothing is asked by its path.
    OwnedFs.owners = false;
    const again = vfs.dirattrs.genNow();
    try expectEqualStrings("/d/plain", try walkOf("/d/plain", true, &w));
    const node = try vfs.createAs("/d/plain", &w, .{ .mode = 0o604, .uid = 1000, .gid = 1000 });
    defer vfs.release(&node);
    try expectEqual(again, vfs.dirattrs.genNow());
    try expectEqual(@as(u16, 0o604), vfs.metaOf(&node).?.mode);
    try expectEqual(@as(usize, 1), OwnedFs.by_path);
}

test "held directories of a filesystem the kernel makes up: walked from by the handle, `..` its parent, a process's held past its end" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    vfs.dirs.use(.{ .gpa = std.testing.allocator });
    defer vfs.dirs.use(null);
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    root.count.lasting = true;
    vfs.mountRoot(root.fs());
    try vfs.mkdir("/p");
    var proc: ProcLike = .{};
    proc.alive[70] = true;
    proc.alive[71] = true;
    try vfs.mount("/p/proc", proc.fs());

    // A thread's directory, as `/proc/<pid>/task` is held: in the tree,
    // with a place a walk starts at, though its handle is larger than
    // the cache of names makes ids of.
    const task = try vfs.holdDir("/p/proc/70/task", null, true);
    defer vfs.dirs.release(task);
    try expect(task.node != null and task.place.id != 0);
    try expect(task.place.handle > 1 << 40);
    try expectEqualStrings("/p/proc/70/task", heldPath(task));

    // A name in it: asked of it by its handle, nothing by a path.
    var w: vfs.Walked = undefined;
    const by_path = proc.by_path;
    var by_handle = proc.by_handle;
    try expectEqualStrings("/p/proc/70/task/comm", (try walkHeld(task, "comm", &w)).?);
    try expect(w.kind == .file);
    try expectEqual(by_handle + 1, proc.by_handle);
    // `..` from it: its parent, by the parent's handle, the one name.
    by_handle = proc.by_handle;
    try expectEqualStrings("/p/proc/70/stat", (try walkHeld(task, "../stat", &w)).?);
    try expect(w.kind == .file);
    try expectEqual(by_handle + 1, proc.by_handle);
    try expectEqual(by_path, proc.by_path);
    // Up to the mount's own directory, and into another process's.
    try expectEqualStrings("/p/proc/71/stat", (try walkHeld(task, "../../71/stat", &w)).?);
    try expect(w.kind == .file);
    try expectEqual(by_path, proc.by_path);
    try expect(!vfs.heldLost(task));

    // The process ends: nothing is found in its directories held, by a
    // name or by `..`, and a listing of one is refused (`ENOENT`, as
    // Linux's); the other process's are as they were, and so is `/proc`.
    const other = try vfs.holdDir("/p/proc/71", null, true);
    defer vfs.dirs.release(other);
    const top = try vfs.holdDir("/p/proc", null, true);
    defer vfs.dirs.release(top);
    const asked = proc.by_path;
    proc.alive[70] = false;
    _ = try walkHeld(task, "comm", &w);
    try expect(w.kind == .none);
    _ = try walkHeld(task, "../stat", &w);
    try expect(w.kind == .none);
    try expect(vfs.heldLost(task));
    try expect(!vfs.heldLost(other) and !vfs.heldLost(top));
    _ = try walkHeld(other, "stat", &w);
    try expect(w.kind == .file);
    _ = try walkHeld(top, "71/task/comm", &w);
    try expect(w.kind == .file);
    try expectEqual(asked, proc.by_path);
}

test "held directories of a filesystem the kernel makes up: followed through a move of the directory its mount point is in" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    vfs.dirs.use(.{ .gpa = std.testing.allocator });
    defer vfs.dirs.use(null);
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/vol");
    try vfs.mkdir("/tree");
    // A volume mounted whole and as its directory /u, with `/proc`
    // mounted in it: a rename through the other mount is not refused
    // for the mount below (its path there holds none).
    var vol: DirFs = undefined;
    vol.init();
    defer vol.deinit();
    vol.count.lasting = true;
    try vfs.mount("/vol", vol.fs());
    try vfs.mkdir("/vol/u");
    try vfs.mkdir("/vol/u/a");
    try vfs.mkdir("/vol/u/a/proc");
    var tree: vfs.Fs = undefined;
    const inner = vol.fs();
    try expect(vfs.subtree.make(std.testing.allocator, &inner, "/u", &tree));
    defer vfs.subtree.destroy(tree);
    try vfs.mount("/tree", tree);
    defer _ = vfs.unmount("/tree") catch {};
    var proc: ProcLike = .{};
    proc.alive[70] = true;
    try vfs.mount("/vol/u/a/proc", proc.fs());
    defer _ = vfs.unmount("/vol/u/a/proc") catch {};

    const pid_dir = try vfs.holdDir("/vol/u/a/proc/70", null, true);
    defer vfs.dirs.release(pid_dir);
    const cwd = try vfs.holdDir("/vol/u/a/proc/70/task", null, true);
    defer vfs.dirs.release(cwd);
    try vfs.rename("/tree/a", "/tree/z");
    try expect(vfs.kindOf("/vol/u/z").kind == .directory and vfs.kindOf("/tree/a").kind == .none);
    // The held ones are the same directories: names in them, and `..`,
    // by their handles, with nothing asked by a path.
    var w: vfs.Walked = undefined;
    const by_path = proc.by_path;
    _ = try walkHeld(pid_dir, "stat", &w);
    try expect(w.kind == .file);
    _ = try walkHeld(cwd, "../stat", &w);
    try expect(w.kind == .file);
    _ = try walkHeld(cwd, "comm", &w);
    try expect(w.kind == .file);
    try expectEqual(by_path, proc.by_path);
    try expectEqualStrings("/vol/u/a/proc/70/task", heldPath(cwd));
    try expect(!vfs.dirs.isGone(cwd) and !vfs.dirs.isGone(pid_dir));
}

/// A filesystem shaped as `/dev/pts`: its root, with a handle that lasts,
/// and a node for each terminal, with none (its number is given again).
const PtsLike = struct {
    by_path: usize = 0,
    by_handle: usize = 0,

    fn of(ctx: *anyopaque) *PtsLike {
        return @ptrCast(@alignCast(ctx));
    }

    fn node(name: []const u8, out: *vfs.What) void {
        out.* = .{ .kind = .none };
        if (std.mem.eql(u8, name, "0") or std.mem.eql(u8, name, "1")) out.* = .{ .kind = .fifo, .fifo = 7 };
    }

    fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, _: []u8) void {
        of(ctx).by_path += 1;
        if (path.len == 1) {
            out.* = .{ .kind = .directory, .handle = 1 };
            return;
        }
        node(path[1..], out);
    }

    fn whatIn(ctx: *anyopaque, dir: u64, name: []const u8, out: *vfs.What, _: []u8) void {
        of(ctx).by_handle += 1;
        out.* = .{ .kind = .none };
        if (dir == 1) node(name, out);
    }

    fn lookup(_: *anyopaque, _: []const u8) ?vfs.Node {
        return null;
    }

    fn fs(self: *PtsLike) vfs.Fs {
        return .{ .ctx = self, .root = 1, .dirs_last = true, .lookup = lookup, .what = what, .what_in = whatIn };
    }
};

test "held directories of a filesystem the kernel makes up: `/dev/pts`, its root held and walked from by its handle" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    vfs.dirs.use(.{ .gpa = std.testing.allocator });
    defer vfs.dirs.use(null);
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    root.count.lasting = true;
    vfs.mountRoot(root.fs());
    try vfs.mkdir("/dev");
    try vfs.mkdir("/dev/pts");
    _ = try vfs.create("/dev/null");
    var pts: PtsLike = .{};
    try vfs.mount("/dev/pts", pts.fs());

    const d = try vfs.holdDir("/dev/pts", null, true);
    defer vfs.dirs.release(d);
    try expect(d.node != null and d.place.handle == 1);
    u.cache.clear();
    var w: vfs.Walked = undefined;
    const by_path = pts.by_path;
    try expectEqualStrings("/dev/pts/1", (try walkHeld(d, "1", &w)).?);
    try expect(w.kind == .fifo);
    _ = try walkHeld(d, "5", &w);
    try expect(w.kind == .none);
    try expectEqual(by_path, pts.by_path);
    try expect(pts.by_handle >= 2);
    // `..`: the directory its mount point is in.
    try expectEqualStrings("/dev/null", (try walkHeld(d, "../null", &w)).?);
    try expect(w.kind == .file);
}

test "path walk: a link at the end of a path in a sticky directory others write is followed by its owner or the directory's, as fs.protected_symlinks (proc(5))" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    defer vfs.useChecks(null);
    var root = CountFs.init();
    defer root.deinit();
    Searching.root_mode = 0o755;
    Searching.mounted = null;
    vfs.mountRoot(ModesFs.fs(&root));
    try root.ram.mkdir("/open");
    root.ram.release(try root.ram.create("/open/f"));
    // As `/tmp`: user 0's, sticky, anyone writes it.
    try root.ram.mkdir("/tmp");
    try root.ram.setMode("/tmp", 0o1777);
    try root.ram.symlinkWith("/tmp/mine", "/open/f", 1, 1); // user 1's
    try root.ram.symlinkWith("/tmp/roots", "/open/f", 0, 0); // the directory's owner's
    try root.ram.symlinkWith("/tmp/dir", "/open", 1, 1);
    // Sticky but not written by others, and written by others but not
    // sticky: any link followed.
    try root.ram.mkdir("/sticky");
    try root.ram.setMode("/sticky", 0o1775);
    try root.ram.symlinkWith("/sticky/l", "/open/f", 1, 1);
    try root.ram.mkdir("/shared");
    try root.ram.setMode("/shared", 0o777);
    try root.ram.symlinkWith("/shared/l", "/open/f", 1, 1);

    var w: vfs.Walked = undefined;
    for (0..2) |_| {
        // Another user: not followed; the link itself still reached.
        Searching.as(2);
        try expectError(error.AccessDenied, walkOf("/tmp/mine", true, &w));
        try expectEqual(@as(usize, 1), Searching.follows);
        try expectEqualStrings("/tmp/mine", try walkOf("/tmp/mine", false, &w));
        try expect(w.kind == .symlink);
        // The directory's owner's link: anyone's to follow.
        try expectEqualStrings("/open/f", try walkOf("/tmp/roots", true, &w));
        // Only the last name: a link on the way is followed.
        try expectEqualStrings("/open/f", try walkOf("/tmp/dir/f", true, &w));
        try expectError(error.AccessDenied, walkOf("/tmp/dir", true, &w));
        // Elsewhere, any link, and no owner asked.
        Searching.follows = 0;
        try expectEqualStrings("/open/f", try walkOf("/sticky/l", true, &w));
        try expectEqualStrings("/open/f", try walkOf("/shared/l", true, &w));
        try expectEqual(@as(usize, 0), Searching.follows);
        // Its owner follows it.
        Searching.as(1);
        try expectEqualStrings("/open/f", try walkOf("/tmp/mine", true, &w));
        // User 0 with every capability, whose walks are not checked
        // otherwise, is refused another's link as well (Linux asks no
        // capability here).
        Searching.as(0);
        Searching.who = .{};
        try expectError(error.AccessDenied, walkOf("/tmp/mine", true, &w));
        try expectEqual(@as(usize, 0), Searching.asked);
        // No checks given: the kernel's own walks follow any.
        vfs.useChecks(null);
        try expectEqualStrings("/open/f", try walkOf("/tmp/mine", true, &w));
        vfs.useNames(null);
    }
}

/// The table the binds' tests call from (`vfs.useTables`).
var binds_table: *vfs.mounttable.Table = undefined;

fn bindsTable() *vfs.mounttable.Table {
    return binds_table;
}

/// How many mounts the VFS took apart itself (`vfs.Release.free`).
var binds_freed: usize = 0;

fn bindsFree(_: []const u8, _: *const vfs.Fs) void {
    binds_freed += 1;
}

const binds_release: vfs.Release = .{ .free = bindsFree };

/// What `path` names now, by a walk (through the cache of names).
fn kindAt(path: []const u8) names.Kind {
    var w: vfs.Walked = .{};
    _ = walkOf(path, true, &w) catch return .none;
    return w.kind;
}

/// The own directory of each mount of `table`, as `mountinfo` says it.
const Roots = struct {
    text: std.ArrayList(u8) = .empty,

    fn add(l: *Roots, m: *const vfs.MountLine) error{OutOfMemory}!void {
        try l.text.print(std.testing.allocator, "{s}={s}{s};", .{ m.path, m.root, if (m.flags.read_only) " ro" else "" });
    }
};

fn rootsOf(table: *const vfs.mounttable.Table) ![]u8 {
    var l: Roots = .{};
    errdefer l.text.deinit(std.testing.allocator);
    try vfs.eachMountIn(table, &l, Roots.add);
    return l.text.toOwnedSlice(std.testing.allocator);
}

test "binds: a directory at another place too, in the caller's table alone, with names that follow a change through either mount, flags of its own, and a source renamed and removed" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    const gpa = std.testing.allocator;
    vfs.dirs.use(.{ .gpa = gpa });
    defer vfs.dirs.use(null);
    binds_table = vfs.machineTable();
    vfs.useTables(bindsTable);
    defer vfs.useTables(null);
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    root.count.lasting = true;
    vfs.mountRoot(root.fs());
    for ([_][]const u8{ "/src", "/src/d", "/src/e", "/mnt", "/mnt2", "/mnt3" }) |p| try vfs.mkdir(p);
    _ = try vfs.create("/src/d/f");
    const before = vfs.slotsInUse();

    // Two tables, each a copy of the machine's; the bind is made in one.
    var a: vfs.mounttable.Table = .{};
    var b: vfs.mounttable.Table = .{};
    try expect(vfs.copyTable(vfs.machineTable(), &a));
    try expect(vfs.copyTable(vfs.machineTable(), &b));
    binds_table = &a;
    try vfs.bind(gpa, "/src", "/mnt", false);
    try expect(vfs.isBind("/mnt") and !vfs.isBind("/src"));
    try expect(kindAt("/mnt/d/f") == .file);
    try expectError(error.Busy, vfs.bind(gpa, "/src", "/mnt", false));
    binds_table = &b;
    try expect(kindAt("/mnt/d/f") == .none and !vfs.isBind("/mnt"));
    binds_table = vfs.machineTable();
    try expect(kindAt("/mnt/d/f") == .none);
    binds_table = &a;

    // One device to `stat`, through either mount.
    try expectEqual(vfs.devAt("/src/d/f"), vfs.devAt("/mnt/d/f"));

    // A name found through one mount and changed through the other: what
    // each kept of it is gone, the name that was found and the one that
    // was found missing.
    try expect(kindAt("/mnt/d/f") == .file and kindAt("/mnt/d/g") == .none);
    try vfs.unlink("/src/d/f");
    _ = try vfs.create("/src/d/g");
    try expect(kindAt("/mnt/d/f") == .none and kindAt("/mnt/d/g") == .file);
    try expect(kindAt("/src/d/h") == .none and kindAt("/src/d/g") == .file);
    _ = try vfs.create("/mnt/d/h");
    try vfs.rename("/mnt/d/g", "/mnt/d/k");
    try expect(kindAt("/src/d/h") == .file and kindAt("/src/d/g") == .none and kindAt("/src/d/k") == .file);
    // Renamed across the two: another mount, as on Linux.
    try expectError(error.CrossDevice, vfs.rename("/mnt/d/k", "/src/k"));

    // A second bind of the same directory, made read-only: its flags are
    // its own, and a file found through it before says so at once.
    try vfs.bind(gpa, "/src", "/mnt2", false);
    var w: vfs.Walked = .{};
    const text = try walkOf("/mnt2/d/k", true, &w);
    const ref = vfs.mountRefWalked(text, &w);
    try expect(!vfs.mountFlagsOf(ref).read_only);
    try vfs.remountFlags(gpa, "/mnt2", .{ .read_only = true, .nosuid = true });
    try expect(vfs.mountFlagsOf(ref).read_only and vfs.mountFlagsOf(ref).nosuid);
    try expect(vfs.mountFlagsAt("/mnt2/d/k").read_only);
    try expect(!vfs.mountFlagsAt("/mnt/d/k").read_only and !vfs.mountFlagsAt("/src/d/k").read_only);
    try expectError(error.NotMounted, vfs.remountFlags(gpa, "/mnt2/d", .{}));

    // A directory of the bind bound in its turn, and the source renamed:
    // each shows its directory where it is now, and says where.
    try vfs.bind(gpa, "/mnt/e", "/mnt3", false);
    _ = try vfs.create("/src/e/x");
    try expect(kindAt("/mnt3/x") == .file);
    try vfs.rename("/src", "/moved");
    try expect(kindAt("/mnt/d/k") == .file and kindAt("/mnt2/d/h") == .file and kindAt("/mnt3/x") == .file);
    _ = try vfs.create("/mnt3/y");
    try expect(kindAt("/moved/e/y") == .file);
    {
        const roots = try rootsOf(&a);
        defer gpa.free(roots);
        try expectEqualStrings("/=/;/mnt=/moved;/mnt2=/moved ro;/mnt3=/moved/e;", roots);
    }
    // The source removed: nothing is in the bind, and nothing is made.
    try vfs.unlink("/moved/e/x");
    try vfs.unlink("/moved/e/y");
    try vfs.rmdir("/moved/e");
    try expect(kindAt("/mnt3/x") == .none);
    try expectError(error.NotFound, vfs.create("/mnt3/z"));

    // Unmounted in any order: the bind a bind was made of leaves the
    // table and waits for that one; nothing is left.
    try expectError(error.NotMounted, vfs.unbind("/moved", false));
    try vfs.unbind("/mnt", false);
    try expect(kindAt("/mnt/d/k") == .none and kindAt("/mnt2/d/k") == .file);
    try expectEqual(before + 3, vfs.slotsInUse());
    try vfs.unbind("/mnt3", false);
    _ = vfs.reapGone();
    try expectEqual(before + 1, vfs.slotsInUse());
    try vfs.unbind("/mnt2", false);
    try expectEqual(before, vfs.slotsInUse());
    try expectEqual(@as(usize, 0), vfs.heldIn("/moved"));
    binds_table = vfs.machineTable();
    vfs.dropTable(&a);
    vfs.dropTable(&b);
}

test "binds: a volume unmounted under its bind is kept until the bind goes; a bind with the mounts below its source, or without" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    const gpa = std.testing.allocator;
    vfs.dirs.use(.{ .gpa = gpa });
    defer vfs.dirs.use(null);
    binds_table = vfs.machineTable();
    vfs.useTables(bindsTable);
    defer vfs.useTables(null);
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    root.count.lasting = true;
    vfs.mountRoot(root.fs());
    for ([_][]const u8{ "/src", "/src/vol", "/dst", "/flat" }) |p| try vfs.mkdir(p);
    _ = try vfs.create("/src/under");
    var vol: DirFs = undefined;
    vol.init();
    defer vol.deinit();
    vol.count.lasting = true;
    const before = vfs.slotsInUse();
    try vfs.mountOwned("/src/vol", vol.fs(), .{ .nodev = true }, &binds_release);
    try vfs.mkdir("/src/vol/u");
    _ = try vfs.create("/src/vol/u/f");

    // With the mounts below (`MS_REC`), and without: the directory the
    // volume is mounted on shows the volume, or what is under it.
    try vfs.bind(gpa, "/src", "/dst", true);
    try vfs.bind(gpa, "/src", "/flat", false);
    try expect(kindAt("/dst/vol/u/f") == .file and kindAt("/dst/under") == .file);
    try expect(kindAt("/flat/vol/u") == .none and kindAt("/flat/under") == .file);
    // The volume's bind has the volume's flags.
    try expect(vfs.mountFlagsAt("/dst/vol/u/f").nodev and !vfs.mountFlagsAt("/dst/under").nodev);

    // The volume out of the table: its bind still shows it, and it is
    // not taken apart.
    binds_freed = 0;
    const out = try vfs.unmountFrom("/src/vol");
    try expect(!out.last);
    _ = vfs.reapGone();
    try expectEqual(@as(usize, 0), binds_freed);
    try expect(kindAt("/src/vol/u") == .none and kindAt("/dst/vol/u/f") == .file);
    _ = try vfs.create("/dst/vol/u/g");
    try expect(kindAt("/dst/vol/u/g") == .file);

    // A mount below a bind keeps it (`Busy`), unless it is detached with
    // them; the volume goes once its bind has.
    try expectError(error.Busy, vfs.unbind("/dst", false));
    try vfs.unbind("/dst", true);
    try expect(kindAt("/dst/under") == .none and kindAt("/dst/vol/u/f") == .none);
    while (vfs.reapGone() != 0) {}
    try expectEqual(@as(usize, 1), binds_freed);
    try vfs.unbind("/flat", false);
    try expectEqual(before, vfs.slotsInUse());
}

test "binds: a mount moved takes the directories held in it and the mounts below it along; one another table holds too stays there" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    const gpa = std.testing.allocator;
    vfs.dirs.use(.{ .gpa = gpa });
    defer vfs.dirs.use(null);
    binds_table = vfs.machineTable();
    vfs.useTables(bindsTable);
    defer vfs.useTables(null);
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    root.count.lasting = true;
    vfs.mountRoot(root.fs());
    for ([_][]const u8{ "/a", "/b", "/c" }) |p| try vfs.mkdir(p);
    var vol: DirFs = undefined;
    vol.init();
    defer vol.deinit();
    vol.count.lasting = true;
    var inner: DirFs = undefined;
    inner.init();
    defer inner.deinit();
    inner.count.lasting = true;
    const before = vfs.slotsInUse();
    try vfs.mountOwned("/a", vol.fs(), .{ .noexec = true }, &binds_release);
    try vfs.mkdir("/a/x");
    try vfs.mkdir("/a/x/y");
    try vfs.mkdir("/a/in");
    _ = try vfs.create("/a/x/y/f");
    try vfs.mountOwned("/a/in", inner.fs(), .{}, &binds_release);
    try vfs.mkdir("/a/in/deep");

    // A working directory in it, one in the mount below it, and a file
    // found through it.
    const cwd = vfs.holdDirAt("/a/x/y") orelse return error.TestUnexpectedResult;
    const low = vfs.holdDirAt("/a/in/deep") orelse return error.TestUnexpectedResult;
    var w: vfs.Walked = .{};
    const ref = vfs.mountRefWalked(try walkOf("/a/x/y/f", true, &w), &w);

    try expectError(error.NotMounted, vfs.moveMount(gpa, "/a/x", "/b"));
    try expectError(error.NotMounted, vfs.moveMount(gpa, "/", "/b"));
    try expectError(error.Loop, vfs.moveMount(gpa, "/a", "/a/x"));
    try vfs.moveMount(gpa, "/a", "/b");

    // At the new place, with its flags; nothing at the old, whose
    // directory can go.
    try expect(kindAt("/b/x/y/f") == .file and kindAt("/a/x") == .none);
    try expect(kindAt("/b/in/deep") == .directory);
    try expect(vfs.mountFlagsAt("/b/x").noexec);
    try vfs.rmdir("/a");
    try vfs.mkdir("/a");
    // The directories held are there, and walks from them find what is.
    try expectEqualStrings("/b/x/y", heldPath(cwd));
    try expectEqualStrings("/b/in/deep", heldPath(low));
    try expectEqualStrings("/b/x/y/f", (try walkHeld(cwd, "f", &w)).?);
    try expect(w.kind == .file);
    try expectEqualStrings("/b/x", (try walkHeld(cwd, "..", &w)).?);
    // A rename in the moved mount still reaches the one held.
    try vfs.rename("/b/x", "/b/z");
    try expectEqualStrings("/b/z/y", heldPath(cwd));
    // They hold the mount where it is now.
    try expectEqual(@as(usize, 1), vfs.heldIn("/b/z"));
    try expectError(error.Busy, vfs.unbind("/b/in", false));
    // A remount there is read by the file found before the move.
    try vfs.remountFlags(gpa, "/b", .{ .read_only = true });
    try expect(vfs.mountFlagsOf(ref).read_only and !vfs.mountFlagsOf(ref).noexec);

    // Let go of, and unmounted: the volumes are taken apart then.
    vfs.dirs.release(cwd);
    vfs.dirs.release(low);
    binds_freed = 0;
    try vfs.unbind("/b/in", false);
    try vfs.unbind("/b", false);
    while (vfs.reapGone() != 0) {}
    try expectEqual(@as(usize, 2), binds_freed);
    try expectEqual(before, vfs.slotsInUse());

    // A mount two tables hold, moved in one: the other keeps it where
    // it was, and a remount in one is not the other's.
    try vfs.mountOwned("/a", vol.fs(), .{}, &binds_release);
    var t: vfs.mounttable.Table = .{};
    try expect(vfs.copyTable(vfs.machineTable(), &t));
    binds_table = &t;
    try vfs.moveMount(gpa, "/a", "/c");
    try vfs.remountFlags(gpa, "/c", .{ .read_only = true });
    try expect(kindAt("/c/z/y/f") == .file and kindAt("/a/z") == .none);
    binds_table = vfs.machineTable();
    try expect(kindAt("/a/z/y/f") == .file and kindAt("/c/z") == .none);
    try expect(!vfs.mountFlagsAt("/a/z").read_only);
    // The root, which both hold, remounted in one: a mount of that
    // table's own, at the same place.
    binds_table = &t;
    try vfs.remountFlags(gpa, "/", .{ .nosuid = true });
    try expect(vfs.mountFlagsAt("/b").nosuid and kindAt("/c/z/y/f") == .file);
    binds_table = vfs.machineTable();
    try expect(!vfs.mountFlagsAt("/b").nosuid);
    // The table goes: its own mounts with it, the shared ones stay.
    binds_freed = 0;
    vfs.dropTable(&t);
    while (vfs.reapGone() != 0) {}
    try expectEqual(@as(usize, 0), binds_freed);
    try expectEqual(before + 1, vfs.slotsInUse());
    _ = try vfs.unmountFrom("/a");
    try expectEqual(before, vfs.slotsInUse());
}

test "pivot_root: Linux's rules; the old root and its mounts at put_old until detached, then the new root alone; on itself, only the new root from the start" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    const gpa = std.testing.allocator;
    vfs.dirs.use(.{ .gpa = gpa });
    defer vfs.dirs.use(null);
    binds_table = vfs.machineTable();
    vfs.useTables(bindsTable);
    defer vfs.useTables(null);
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    root.count.lasting = true;
    vfs.mountRoot(root.fs());
    for ([_][]const u8{ "/new", "/new/old", "/new/sub", "/plain", "/plain/old", "/other", "/vol", "/tmpvol" }) |p| try vfs.mkdir(p);
    _ = try vfs.create("/new/in");
    _ = try vfs.create("/outside");
    var vol: DirFs = undefined;
    vol.init();
    defer vol.deinit();
    vol.count.lasting = true;
    try vfs.mountOwned("/vol", vol.fs(), .{}, &binds_release);
    _ = try vfs.create("/vol/f");
    const before = vfs.slotsInUse();

    var a: vfs.mounttable.Table = .{};
    try expect(vfs.copyTable(vfs.machineTable(), &a));
    binds_table = &a;

    // A new root in the mount the root is in: busy, mount point or not.
    try expectError(error.Busy, vfs.pivot(gpa, "/", "/plain", "/plain/old", false));
    try vfs.bind(gpa, "/new", "/new", false);
    // `put_old` in the root's mount; a new root that is no mount point; a
    // root now that is none; a `put_old` that is not below the new root.
    try expectError(error.Busy, vfs.pivot(gpa, "/", "/new", "/other", false));
    try expectError(error.Invalid, vfs.pivot(gpa, "/", "/new/sub", "/new/sub", false));
    try expectError(error.Invalid, vfs.pivot(gpa, "/plain", "/new", "/new/old", false));
    try expectError(error.Invalid, vfs.pivot(gpa, "/", "/new", "/vol", false));
    // (None of them changed anything.)
    {
        const roots = try rootsOf(&a);
        defer gpa.free(roots);
        try expectEqualStrings("/=/;/vol=/;/new=/new;", roots);
    }

    // The old root, with the volume mounted in it, is at `put_old`; the
    // root's own mount and the volume's are out of the table.
    try vfs.pivot(gpa, "/", "/new", "/new/old", false);
    try expect(kindAt("/new/in") == .file and kindAt("/new/old/outside") == .file and kindAt("/new/old/vol/f") == .file);
    try expect(kindAt("/new/old/new/in") == .file); // what is under the new root's mount, through the old root
    try expect(kindAt("/outside") != .file and kindAt("/vol/f") != .file and vfs.lookup("/outside") == null);
    {
        const roots = try rootsOf(&a);
        defer gpa.free(roots);
        try expectEqualStrings("/new=/new;/new/old=/;/new/old/vol=/;", roots);
    }
    // A change through the old root is the same file's.
    _ = try vfs.create("/new/old/made");
    binds_table = vfs.machineTable();
    try expect(kindAt("/made") == .file and kindAt("/new/old/outside") == .none and kindAt("/outside") == .file);
    binds_table = &a;

    // Taken away: busy while a mount is below it, gone with them when
    // detached; the new root is alone in the table.
    try expectError(error.Busy, vfs.unbind("/new/old", false));
    try vfs.unbind("/new/old", true);
    try expect(kindAt("/new/old/outside") == .none and kindAt("/new/old") == .directory and kindAt("/new/in") == .file);
    {
        const roots = try rootsOf(&a);
        defer gpa.free(roots);
        try expectEqualStrings("/new=/new;", roots);
    }
    while (vfs.reapGone() != 0) {}
    try expectEqual(before + 1, vfs.slotsInUse());

    // A mount with a way to be taken apart is detached as a bind is.
    var tmp: DirFs = undefined;
    tmp.init();
    defer tmp.deinit();
    tmp.count.lasting = true;
    try vfs.mkdir("/new/sub/t");
    try vfs.mountOwned("/new/sub", tmp.fs(), .{}, &binds_release);
    try expectError(error.NotMounted, vfs.unbind("/new/sub", false));
    binds_freed = 0;
    try vfs.unbind("/new/sub", true);
    while (vfs.reapGone() != 0) {}
    try expectEqual(@as(usize, 1), binds_freed);
    try expect(kindAt("/new/sub/t") == .directory);

    // On itself (`pivot_root(".", ".")`): nothing is made, and the table
    // holds the new root alone at once.
    var b: vfs.mounttable.Table = .{};
    try expect(vfs.copyTable(vfs.machineTable(), &b));
    binds_table = &b;
    try vfs.bind(gpa, "/new", "/new", false);
    try vfs.pivot(gpa, "/", "/new", "/new", false);
    {
        const roots = try rootsOf(&b);
        defer gpa.free(roots);
        try expectEqualStrings("/new=/new;", roots);
    }
    try expectEqual(before + 2, vfs.slotsInUse());

    // A root that is a directory below another process's root (a mount
    // at `/new`, pivoted to one at `/new/sub`): with a process of the
    // table outside it, the mounts that are not the old root's stay; with
    // none, they leave as the old root's do.
    var c: vfs.mounttable.Table = .{};
    try expect(vfs.copyTable(vfs.machineTable(), &c));
    var d: vfs.mounttable.Table = .{};
    try expect(vfs.copyTable(vfs.machineTable(), &d));
    for ([_]*vfs.mounttable.Table{ &c, &d }) |t| {
        binds_table = t;
        try vfs.bind(gpa, "/new", "/new", false);
        try vfs.bind(gpa, "/new/sub", "/new/sub", false);
        try vfs.pivot(gpa, "/new", "/new/sub", "/new/sub/t", t == &c);
        try expect(kindAt("/new/sub/t/in") == .file);
        try expect((kindAt("/outside") == .file) == (t == &c));
        try expect((kindAt("/vol/f") == .file) == (t == &c));
        const roots = try rootsOf(t);
        defer gpa.free(roots);
        try expectEqualStrings(if (t == &c) "/=/;/vol=/;/new/sub=/new/sub;/new/sub/t=/new;" else "/new/sub=/new/sub;/new/sub/t=/new;", roots);
    }

    // The tables gone: nothing of theirs is left, and the machine's is
    // as it was.
    binds_table = vfs.machineTable();
    vfs.dropTable(&a);
    vfs.dropTable(&b);
    vfs.dropTable(&c);
    vfs.dropTable(&d);
    while (vfs.reapGone() != 0) {}
    try expectEqual(before, vfs.slotsInUse());
    try expect(kindAt("/vol/f") == .file and kindAt("/new/in") == .file);
    try expectEqual(@as(usize, 0), vfs.heldIn("/new"));
}

// A path walked as it was given (`vfs.walkGiven`): each name taken from
// the program's text as the walk comes to it

/// Where a link's target is read, and after it the area a path is walked
/// in (`vfs.Given`).
var given_buf: [GIVEN_MOST + 1 + 1024]u8 = undefined;
const given_area = given_buf[GIVEN_MOST + 1 ..];
var given_linked: bool = false;
/// Where the text is copied to in `given_area`, a directory's path
/// before it.
const GIVEN_AT = 512;
const GIVEN_MOST = 255;

/// `path` as a program gave it walked from the directory at `base` (its
/// path, which a path that begins with a slash does not look at), as the
/// system call layer does: the text copied once, the directory's path
/// before it.
fn givenAt(base: []const u8, from: ?*vfs.From, path: []const u8, follow_last: bool, allowed: ?vfs.Allowed, walked: ?*vfs.Walked) ![]const u8 {
    @memcpy(given_area[GIVEN_AT..][0..path.len], path);
    var g: vfs.Given = .{ .buf = &given_buf, .split = GIVEN_MOST + 1, .base = GIVEN_AT, .len = 0, .pos = GIVEN_AT, .end = @intCast(GIVEN_AT + path.len) };
    if (path.len == 0 or path[0] != '/') {
        g.len = if (base.len == 1) 0 else @intCast(base.len);
        g.base = GIVEN_AT - 1 - g.len;
        @memcpy(given_area[g.base..][0..g.len], base[0..g.len]);
    }
    given_linked = false;
    const text = try vfs.walkGiven(&g, follow_last, allowed, walked, false, from);
    given_linked = g.linked;
    return text;
}

fn given(path: []const u8, follow_last: bool, walked: ?*vfs.Walked) ![]const u8 {
    return givenAt("/", null, path, follow_last, null, walked);
}

/// What a path as given comes to by the rules of path_resolution(7),
/// from what the VFS says of each path on the way (`vfs.kindOf`,
/// `vfs.readLink`: no walk of the kind tested): a name looked for in
/// the directory the path so far names, `.` and `..` of a directory
/// only (`..` its parent, the root its own), a link's target walked
/// from the directory the link is in. As the walk, it goes on through
/// names below what is not there (the caller's error), but not through
/// `.` and `..` there.
fn modelWalk(out: []u8, start: []const u8, path: []const u8, follow_last: bool) ![]const u8 {
    var text: [1024]u8 = undefined;
    var from: usize = text.len - path.len;
    @memcpy(text[from..], path);
    var len: usize = 0;
    if (path.len == 0 or path[0] != '/') {
        if (start.len > 1) {
            @memcpy(out[0..start.len], start);
            len = start.len;
        }
    }
    var state: enum { directory, nothing, not_directory } = .directory;
    var hops: usize = 0;
    var target: [256]u8 = undefined;
    while (true) {
        while (from < text.len and text[from] == '/') from += 1;
        if (from == text.len) break;
        const end = std.mem.indexOfScalarPos(u8, &text, from, '/') orelse text.len;
        const name = text[from..end];
        from = end;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
            switch (state) {
                .directory => {},
                .nothing => return error.NotFound,
                .not_directory => return error.NotDirectory,
            }
            if (name.len == 2 and len != 0) {
                len = std.mem.lastIndexOfScalar(u8, out[0..len], '/') orelse 0;
                // (The tests mount at paths their root does not have.)
                state = if (len == 0) .directory else switch (vfs.kindOf(out[0..len]).kind) {
                    .directory => .directory,
                    .none => .nothing,
                    else => .not_directory,
                };
            }
            continue;
        }
        if (name.len > vfs.NAME_MAX) return switch (state) {
            .directory => error.NameTooLong,
            .nothing => error.NotFound,
            .not_directory => error.NotDirectory,
        };
        if (len + 1 + name.len > GIVEN_MOST) return error.NameTooLong;
        const before = len;
        out[len] = '/';
        @memcpy(out[len + 1 ..][0..name.len], name);
        len += 1 + name.len;
        if (state != .directory) {
            // (But for a mount point.)
            if (vfs.kindOf(out[0..len]).kind == .directory) state = .directory;
            continue;
        }
        var last = true;
        for (text[from..]) |c| {
            if (c != '/') last = false;
        }
        switch (vfs.kindOf(out[0..len]).kind) {
            .directory => {},
            .none => state = .nothing,
            .symlink => {
                if (last and !follow_last) break;
                hops += 1;
                if (hops > vfs.MAX_LINKS) return error.Loop;
                const n = vfs.readLink(out[0..len], &target).?;
                if (n == 0) return error.NotFound;
                if (n > text.len - (text.len - from) or n > target.len) return error.NameTooLong;
                from -= n;
                @memcpy(text[from..][0..n], target[0..n]);
                len = if (target[0] == '/') 0 else before;
            },
            else => state = .not_directory,
        }
    }
    if (len == 0) {
        out[0] = '/';
        len = 1;
    }
    return out[0..len];
}

const given_parts = [_][]const u8{ "a", "b", "c", "l", "m", "f", "k", "a", "b", "l", ".", "..", "" };

/// A path as a program might give it: names of the vocabulary, `.`,
/// `..`, doubled slashes, and a slash at its end at times.
fn randomGiven(r: std.Random, buf: []u8, most: usize, dots: bool) []const u8 {
    var len: usize = 0;
    const parts = 1 + r.uintLessThan(usize, most);
    for (0..parts) |_| {
        buf[len] = '/';
        len += 1;
        const name = given_parts[r.uintLessThan(usize, if (dots) given_parts.len else given_parts.len - 3)];
        @memcpy(buf[len..][0..name.len], name);
        len += name.len;
    }
    if (r.uintLessThan(u8, 6) == 0) {
        buf[len] = '/';
        len += 1;
    }
    return buf[0..len];
}

fn populateGiven(r: std.Random, dots: bool) void {
    var path_buf: [64]u8 = undefined;
    var target_buf: [64]u8 = undefined;
    for (0..160) |_| {
        const path = randomPath(r, &path_buf, 4, false);
        switch (r.uintLessThan(u8, 8)) {
            0...3 => vfs.mkdir(path) catch {},
            4, 5 => if (vfs.create(path)) |node| vfs.release(&node) else |_| {},
            else => {
                // A link's target: relative or from the root, with `.`
                // and `..` in it where the tree has them.
                const whole = randomGiven(r, &target_buf, 3, dots);
                const target = if (r.boolean()) whole else whole[1..];
                if (target.len != 0) vfs.symlink(path, target) catch {};
            },
        }
    }
}

/// Every random path walked as given and by the model: the same path or
/// the same error (`sure`: the walk knows what every name on the way is;
/// else one it did not ask about may have been a file, where it says
/// that nothing is there), what the walk says the path names is what the
/// VFS says of it, and a path with no `..` anywhere comes to what it
/// came to made plain first and walked from the root after each link.
fn compareGiven(r: std.Random, dots: bool, sure: bool) !void {
    var path_buf: [96]u8 = undefined;
    var model_out: [512]u8 = undefined;
    var plain_buf: [256]u8 = undefined;
    for (0..1500) |_| {
        const path = randomGiven(r, &path_buf, 7, dots);
        for ([_]bool{ true, false }) |follow_last| {
            var w: vfs.Walked = undefined;
            const follow = follow_last or path[path.len - 1] == '/';
            const model = modelWalk(&model_out, "/", path, follow);
            const new = given(path, follow, &w);
            if (model) |model_text| {
                const new_text = new catch |e| {
                    std.debug.print("{s}: {s} by the model, {} walked\n", .{ path, model_text, e });
                    return error.TestUnexpectedResult;
                };
                try expectEqualStrings(model_text, new_text);
                try expectEqualStrings(model_text, try given(path, follow, null));
                const by_path = vfs.kindOf(model_text);
                const by_walk = vfs.kindOfWalked(model_text, &w);
                if (by_path.kind != by_walk.kind or by_path.fifo != by_walk.fifo or by_path.mount_below != by_walk.mount_below) {
                    std.debug.print("{s} -> {s}: {} by its path, {} by its walk\n", .{ path, model_text, by_path.kind, by_walk.kind });
                    return error.TestUnexpectedResult;
                }
                const a = vfs.lookup(model_text);
                const b = vfs.lookupWalked(model_text, &w);
                try expectEqual(a == null, b == null);
                if (a) |node| try expectEqual(node.ctx, b.?.ctx);
                // The walk it replaced, where the two mean the same: no
                // `..` anywhere, and no `.` at the end of a path whose
                // last link is left alone.
                if (!dots) {
                    const plain = try vfs.normalize(&plain_buf, "/", path);
                    try expectEqualStrings(model_text, try walkOf(plain, follow, null));
                }
            } else |model_err| {
                if (new) |new_text| {
                    std.debug.print("{s}: {} by the model, {s} walked\n", .{ path, model_err, new_text });
                    return error.TestUnexpectedResult;
                } else |e| {
                    if (e != model_err and (sure or model_err != error.NotDirectory or e != error.NotFound)) {
                        std.debug.print("{s}: {} by the model, {} walked\n", .{ path, model_err, e });
                        return error.TestUnexpectedResult;
                    }
                }
            }
        }
    }
}

test "a path walked as given: the same paths and errors as path_resolution(7) says, and as the walk of a path made plain where they mean the same" {
    for ([_]bool{ true, false }) |dots| {
        for ([_]bool{ true, false }) |cached| {
            for ([_]bool{ true, false }) |with_what| {
                for (0..6) |seed| {
                    var u: Using = undefined;
                    try u.start();
                    defer u.done();
                    if (!cached) vfs.useNames(null);
                    var root = CountFs.init();
                    defer root.deinit();
                    var one = CountFs.init();
                    defer one.deinit();
                    var two = CountFs.init();
                    defer two.deinit();
                    var prng = std.Random.DefaultPrng.init(1000 + seed * 8 + @as(u64, @intFromBool(cached)) * 4 + @as(u64, @intFromBool(with_what)) * 2 + @intFromBool(dots));
                    const r = prng.random();
                    vfs.mountRoot(root.fs(with_what));
                    try vfs.mount("/m", one.fs(with_what));
                    try vfs.mount("/a/m", two.fs(with_what));
                    try vfs.mount("/m/k/m", two.fs(with_what));
                    populateGiven(r, dots);
                    try compareGiven(r, dots, cached and with_what);
                    try compareGiven(r, dots, cached and with_what);
                }
            }
        }
    }
}

test "a path walked as given: `.`, `..`, doubled slashes and links, each rule of path_resolution(7)" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    Counted.use(&u);
    var root = CountFs.init();
    defer root.deinit();
    var other = CountFs.init();
    defer other.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/a");
    try vfs.mkdir("/a/b");
    _ = try vfs.create("/a/f");
    _ = try vfs.create("/a/b/f");
    try vfs.symlink("/a/l", "b");
    try vfs.symlink("/abs", "/a/b");
    try vfs.symlink("/dots", "a/./b/..//b");
    try vfs.symlink("/loop", "loop");
    try vfs.symlink("/slash", "/");
    try vfs.mkdir("/mnt");
    try other.ram.mkdir("/in");
    try other.ram.symlink("/in/up", "../../a");
    other.ram.release(try other.ram.create("/in/file"));
    try vfs.mount("/mnt", other.fs(true));
    // Forty links one after another, and forty-one.
    var name_buf: [32]u8 = undefined;
    var target_buf: [32]u8 = undefined;
    for (0..41) |i| {
        const link = try std.fmt.bufPrint(&name_buf, "/c{d}", .{i});
        try vfs.symlink(link, if (i == 0) "a" else try std.fmt.bufPrint(&target_buf, "c{d}", .{i - 1}));
    }

    var w: vfs.Walked = undefined;
    // Cold and warm, with the cache of names and without.
    for (0..3) |round| {
        if (round == 2) vfs.useNames(null);
        // `.` and empty names are passed over.
        try expectEqualStrings("/a/b/f", try given("/a//b/./f", true, &w));
        try expect(w.kind == .file and !given_linked);
        try expectEqualStrings("/a/b", try given("//a/./b/.//", true, &w));
        try expect(w.kind == .directory);
        try expectEqualStrings("/", try given("/", true, &w));
        try expect(w.kind == .directory);
        try expectEqualStrings("/", try given("//./", true, &w));
        // `..` is the directory above; the root's is the root.
        try expectEqualStrings("/a/f", try given("/a/b/../f", true, &w));
        try expect(w.kind == .file);
        try expectEqualStrings("/", try given("/..", true, &w));
        try expectEqualStrings("/", try given("/../..", true, &w));
        try expectEqualStrings("/a", try given("/../a/b/..", true, &w));
        try expect(w.kind == .directory);
        try expectEqualStrings("/a/b/f", try given("/a/b/../../a/b/f", true, &w));
        // After a link, the directory above what the link leads to (made
        // plain first, `/abs/..` was the root).
        try expectEqualStrings("/a", try given("/abs/..", true, &w));
        try expect(w.kind == .directory and given_linked);
        try expectEqualStrings("/a/f", try given("/abs/../f", true, &w));
        try expect(w.kind == .file);
        // A link's target is walked from the directory the link is in,
        // its own `.` and `..` as any.
        try expectEqualStrings("/a/b/f", try given("/a/l/f", true, &w));
        try expectEqualStrings("/a/b/f", try given("/dots/f", true, &w));
        try expectEqualStrings("/a/b", try given("/mnt/in/up/b", true, &w));
        try expectEqualStrings("/a", try given("/slash/a", true, &w));
        try expectEqualStrings("/", try given("/slash", true, &w));
        try expect(w.kind == .directory);
        // The last name's link is left alone when asked; but a path that
        // ends in `/.` names the directory the link leads to.
        try expectEqualStrings("/abs", try given("/abs", false, &w));
        try expect(w.kind == .symlink and !given_linked);
        try expectEqualStrings("/a/b", try given("/abs/.", false, &w));
        try expect(w.kind == .directory);
        try expectEqualStrings("/a/b", try given("/a/l/./", false, &w));
        try expect(w.kind == .directory);
        try expectEqualStrings("/a", try given("/abs/..", false, &w));
        // What the walk found is of the path it came to: the calls after
        // it find the same.
        _ = try given("/abs/.", false, &w);
        try expect(vfs.kindOfWalked("/a/b", &w).kind == .directory);
        // `.` and `..` are of a directory.
        try expectError(error.NotDirectory, given("/a/f/.", true, &w));
        try expectError(error.NotDirectory, given("/a/f/..", true, &w));
        try expectError(error.NotDirectory, given("/a/f/../f", true, &w));
        try expectError(error.NotFound, given("/a/none/.", true, &w));
        try expectError(error.NotFound, given("/a/none/..", true, &w));
        try expectError(error.NotFound, given("/a/none/../f", true, &w));
        // A name below what is not there is the caller's to say.
        try expectEqualStrings("/a/none/x", try given("/a/none/x", true, &w));
        try expect(w.kind == .none and !w.notdir);
        try expectEqualStrings("/a/f/x", try given("/a/f/x", true, &w));
        try expect(w.kind == .none and (w.notdir or round == 2));
        // Across a mount point, either way.
        try expectEqualStrings("/mnt/in/file", try given("/mnt/./in//file", true, &w));
        try expect(w.kind == .file);
        try expectEqualStrings("/", try given("/mnt/..", true, &w));
        try expectEqualStrings("/a/f", try given("/mnt/in/../../a/f", true, &w));
        try expect(w.kind == .file);
        try expectEqualStrings("/mnt/in", try given("/a/../mnt/in/.", true, &w));
        try expect(w.kind == .directory);
        // Forty links; one more is a loop, as one that leads to itself.
        try expectEqualStrings("/a/b/f", try given("/c39/b/f", true, &w));
        try expectError(error.Loop, given("/c40", true, &w));
        try expectError(error.Loop, given("/loop", true, &w));
        try expectError(error.Loop, given("/loop/x", false, &w));
        try expectEqualStrings("/loop", try given("/loop", false, &w));
    }
}

test "a path walked as given: names and paths too long, where Linux says so" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/a");
    _ = try vfs.create("/a/f");
    var w: vfs.Walked = undefined;
    var buf: [600]u8 = undefined;
    // A name of 255 bytes is one; one of 256 is too long, in a directory
    // that is there. (The test's walks come to 255 bytes at most, so the
    // name is given by the directory `a`, and the path walked is the
    // root's.)
    @memset(&buf, 'n');
    @memcpy(buf[0..3], "/a/");
    @memcpy(buf[3..7], "../.");
    buf[7] = '/';
    const from_root = buf[7..];
    try expectError(error.NameTooLong, given(buf[0 .. 8 + vfs.NAME_MAX + 1], true, &w));
    try expectError(error.NameTooLong, given(from_root[0 .. 1 + vfs.NAME_MAX + 1], true, &w));
    // Below what is not there, nothing is; below a file, no directory.
    @memcpy(buf[0..6], "/none/");
    try expectError(error.NotFound, given(buf[0 .. 6 + vfs.NAME_MAX + 1], true, &w));
    @memcpy(buf[0..5], "/a/f/");
    try expectError(error.NotDirectory, given(buf[0 .. 5 + vfs.NAME_MAX + 1], true, &w));
    // The path walked may be as long as the caller says, and no longer;
    // the text it is given by may be longer than that.
    @memset(&buf, 'n');
    buf[0] = '/';
    buf[100] = '/';
    buf[200] = '/';
    try expectEqual(@as(usize, GIVEN_MOST), (try given(buf[0..GIVEN_MOST], true, &w)).len);
    try expect(w.kind == .none);
    try expectError(error.NameTooLong, given(buf[0 .. GIVEN_MOST + 1], true, &w));
    var len: usize = 0;
    while (len + 2 < 400) : (len += 2) @memcpy(buf[len..][0..2], "/.");
    @memcpy(buf[len..][0..4], "/a/f");
    try expectEqualStrings("/a/f", try given(buf[0 .. len + 4], true, &w));
    try expect(w.kind == .file);
}

test "a path walked as given: no byte of a plain path moves, a link is walked on from its directory, `..` goes through the names again" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    Counted.use(&u);
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/a");
    try vfs.mkdir("/a/b");
    try vfs.mkdir("/a/b/c");
    _ = try vfs.create("/a/b/c/f");
    try vfs.symlink("/a/b/l", "c");
    var w: vfs.Walked = undefined;

    // A plain path is walked where it was copied to: what the walk
    // gives back is the text it was given.
    const text = try given("/a/b/c/f", true, &w);
    try expect(text.ptr == given_area[GIVEN_AT..].ptr);
    try expectEqualStrings("/a/b/c/f", given_area[GIVEN_AT..][0..8]);
    // One look a name.
    Counted.finds = 0;
    _ = try given("/a/b/c/f", true, &w);
    try expectEqual(@as(usize, 4), Counted.finds);
    // Through a link: the link and what it leads to, and no name before
    // it again (the walk of a path made plain starts again at the root:
    // seven looks).
    Counted.finds = 0;
    try expectEqualStrings("/a/b/c/f", try given("/a/b/l/f", true, &w));
    try expectEqual(@as(usize, 5), Counted.finds);
    try expect(given_linked);
    Counted.finds = 0;
    _ = try walkOf("/a/b/l/f", true, &w);
    try expectEqual(@as(usize, 7), Counted.finds);
    // `..`: the names up to the directory above, again.
    Counted.finds = 0;
    try expectEqualStrings("/a/b/c/f", try given("/a/b/c/../c/f", true, &w));
    try expectEqual(@as(usize, 3 + 2 + 2), Counted.finds);
    // What the walk says of the last name's directory is right after
    // each: a change by it acts on the name.
    _ = try given("/a/b/c/../c/f", true, &w);
    try vfs.unlinkWalked("/a/b/c/f", &w);
    try expect(vfs.kindOf("/a/b/c/f").kind == .none);
    _ = try vfs.create("/a/b/c/f");
    _ = try given("/a/b/l/./f", true, &w);
    try vfs.unlinkWalked("/a/b/c/f", &w);
    try expect(vfs.kindOf("/a/b/c/f").kind == .none);
    // A directory named with `.` or `..` at its end, removed by what the
    // walk found.
    try vfs.mkdir("/a/b/c/d");
    try expectEqualStrings("/a/b/c/d", try given("/a/b/c/d/.", true, &w));
    try vfs.rmdirWalked("/a/b/c/d", &w);
    try expect(vfs.kindOf("/a/b/c/d").kind == .none);
    // After `..`, the directory above, with what it is: a file made in
    // it by what the walk found of the name.
    try vfs.mkdir("/a/b/c/d");
    try vfs.mkdir("/a/b/c/d/e");
    try expectEqualStrings("/a/b/c/d", try given("/a/b/c/d/e/..", true, &w));
    try expect(w.kind == .directory and vfs.kindOfWalked("/a/b/c/d", &w).kind == .directory);
    try expectEqualStrings("/a/b/c/d/new", try given("/a/b/c/d/e/../new", true, &w));
    try expect(w.kind == .none);
    _ = try vfs.createWalked("/a/b/c/d/new", &w);
    try expect(vfs.kindOf("/a/b/c/d/new").kind == .file);
}

test "a path walked as given: a view is asked of every directory the walk stands in, the one `..` leads to as well" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    var root = CountFs.init();
    defer root.deinit();
    vfs.mountRoot(root.fs(true));
    try vfs.mkdir("/open");
    try vfs.mkdir("/open/sub");
    try vfs.mkdir("/hidden");
    _ = try vfs.create("/hidden/secret");
    _ = try vfs.create("/open/file");
    try vfs.symlink("/open/way", "../hidden");
    try vfs.symlink("/open/back", "sub/../file");

    const View = struct {
        var asked: usize = 0;
        fn allows(_: *const anyopaque, path: []const u8) bool {
            asked += 1;
            return std.mem.startsWith(u8, path, "/open") or std.mem.eql(u8, path, "/");
        }
    };
    const view: vfs.Allowed = .{ .ctx = &u, .allows = View.allows };
    var w: vfs.Walked = undefined;
    for (0..2) |_| {
        try expectEqualStrings("/open/file", try givenAt("/", null, "/open/sub/../file", true, view, &w));
        try expect(w.kind == .file);
        try expectEqualStrings("/open/file", try givenAt("/", null, "/open/back", true, view, &w));
        // Out of what the view shows, by `..`, by a link, and on the way
        // to what it shows.
        try expectError(error.NotFound, givenAt("/", null, "/open/../hidden/secret", true, view, &w));
        try expectEqual(@as(u64, 0), w.instance);
        try expectError(error.NotFound, givenAt("/", null, "/open/way/secret", true, view, &w));
        try expectError(error.NotFound, givenAt("/", null, "/hidden/../open/file", true, view, &w));
        try expectError(error.NotFound, givenAt("/", null, "/hidden", true, view, &w));
        // The root is the view's: `..` there stays.
        try expectEqualStrings("/open/file", try givenAt("/", null, "/../open/file", true, view, &w));
    }
}

test "a path walked as given: `.` and `..` are looked for in a directory the caller may search" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    defer vfs.useChecks(null);
    var root = CountFs.init();
    defer root.deinit();
    Searching.root_mode = 0o755;
    Searching.mounted = null;
    vfs.mountRoot(ModesFs.fs(&root));
    try root.ram.mkdir("/open");
    root.ram.release(try root.ram.create("/open/f"));
    try root.ram.mkdir("/closed");
    try root.ram.setMode("/closed", 0o700);
    try root.ram.setOwner("/closed", 1, 1, false);
    try root.ram.mkdir("/closed/sub");
    try root.ram.setMode("/closed/sub", 0o777);
    try root.ram.mkdir("/tmp");
    try root.ram.setMode("/tmp", 0o1777);
    try root.ram.symlinkWith("/tmp/mine", "/open/f", 1, 1);
    try root.ram.symlinkWith("/tmp/dir", "/open", 1, 1);

    var w: vfs.Walked = undefined;
    for (0..2) |_| {
        Searching.as(2);
        try expectEqualStrings("/open/f", try given("/open/./f", true, &w));
        try expectEqualStrings("/open/f", try given("/open/../open/f", true, &w));
        // The directory itself is reached; `.` and `..` in it are names
        // looked for in it, as Linux's `may_lookup` has it.
        try expectEqualStrings("/closed", try given("/closed", true, &w));
        try expectEqualStrings("/closed", try given("/closed/", true, &w));
        try expectError(error.AccessDenied, given("/closed/.", true, &w));
        try expectError(error.AccessDenied, given("/closed/..", true, &w));
        try expectError(error.AccessDenied, given("/closed/sub", true, &w));
        try expectError(error.AccessDenied, given("/closed/../open/f", true, &w));
        // Its owner's.
        Searching.as(1);
        try expectEqualStrings("/closed", try given("/closed/.", true, &w));
        try expectEqualStrings("/open/f", try given("/closed/sub/../../open/f", true, &w));
        // A link at the end of a path, in a sticky directory others
        // write: followed by its owner only; on the way, by anyone.
        Searching.as(2);
        try expectError(error.AccessDenied, given("/tmp/mine", true, &w));
        try expectEqual(@as(usize, 1), Searching.follows);
        try expectEqualStrings("/tmp/mine", try given("/tmp/mine", false, &w));
        try expect(w.kind == .symlink);
        try expectEqualStrings("/open/f", try given("/tmp/dir/f", true, &w));
        try expectEqualStrings("/open", try given("/tmp/dir/.", true, &w));
        try expectError(error.AccessDenied, given("/tmp/./dir", true, &w));
        Searching.as(1);
        try expectEqualStrings("/open/f", try given("/tmp/mine", true, &w));
        vfs.useChecks(null);
        vfs.useNames(null);
    }
}

test "a path walked as given: from a held directory, and `..` to where the walk began and above it" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    vfs.dirs.use(.{ .gpa = std.testing.allocator });
    defer vfs.dirs.use(null);
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    root.count.lasting = true;
    vfs.mountRoot(root.fs());
    var buf: [512]u8 = undefined;
    var len: usize = 0;
    for (0..8) |i| {
        len += (try std.fmt.bufPrint(buf[len..], "/d{d}", .{i})).len;
        try vfs.mkdir(buf[0..len]);
    }
    const deep_path = buf[0..len];
    var name_buf: [512]u8 = undefined;
    _ = try vfs.create(try std.fmt.bufPrint(&name_buf, "{s}/f", .{deep_path}));
    try vfs.mkdir(try std.fmt.bufPrint(&name_buf, "{s}/sub", .{deep_path}));
    const parent = deep_path[0..std.mem.lastIndexOfScalar(u8, deep_path, '/').?];
    _ = try vfs.create(try std.fmt.bufPrint(&name_buf, "{s}/g", .{parent}));
    const deep = try vfs.holdDir(deep_path, null, true);
    defer vfs.dirs.release(deep);
    var from: vfs.From = .of(deep, deep_path.len, vfs.dirs.seen());

    var w: vfs.Walked = undefined;
    // With no name kept: one name asked of the filesystem, the
    // directories above the held one not looked at.
    u.cache.clear();
    var asked = root.whats;
    var expected = try std.fmt.bufPrint(&name_buf, "{s}/f", .{deep_path});
    try expectEqualStrings(expected, try givenAt(deep_path, &from, "f", true, null, &w));
    try expect(w.kind == .file);
    try expectEqual(@as(usize, 1), root.whats - asked);
    try expectEqualStrings(expected, try givenAt(deep_path, &from, ".//f", true, null, &w));
    // The directory itself.
    try expectEqualStrings(deep_path, try givenAt(deep_path, &from, ".", true, null, &w));
    try expect(w.kind == .directory and w.handle == deep.place.handle);
    // Down and up again: the walk stands at the held directory again,
    // and asks for the names below it alone.
    u.cache.clear();
    asked = root.whats;
    try expectEqualStrings(expected, try givenAt(deep_path, &from, "sub/../f", true, null, &w));
    try expect(w.kind == .file);
    try expectEqual(@as(usize, 2), root.whats - asked);
    // Above where it began: by the path, from the root.
    expected = try std.fmt.bufPrint(&name_buf, "{s}/g", .{parent});
    try expectEqualStrings(expected, try givenAt(deep_path, &from, "../g", true, null, &w));
    try expect(w.kind == .file);
    try expectEqualStrings(expected, try givenAt(deep_path, &from, "sub/../../g", true, null, &w));
    try expect(w.kind == .file);
    // And down into it again by its name: not taken for the held one's
    // place unless it is that path.
    expected = try std.fmt.bufPrint(&name_buf, "{s}/f", .{deep_path});
    try expectEqualStrings(expected, try givenAt(deep_path, &from, "../d7/f", true, null, &w));
    try expect(w.kind == .file);
    try expectEqualStrings("/d0", try givenAt(deep_path, &from, "../../../../../../..", true, null, &w));
    try expectEqualStrings("/", try givenAt(deep_path, &from, "../../../../../../../../../..", true, null, &w));
    // A path from the root does not look at the directory.
    try expectEqualStrings("/d0/d1", try givenAt(deep_path, &from, "/d0/./d1", true, null, &w));
    try expect(w.kind == .directory);
}

test "a path walked as given: `..` at a bind and at a mount point leads to the directory the mount is in, not to the one bound" {
    var u: Using = undefined;
    try u.start();
    defer u.done();
    const gpa = std.testing.allocator;
    vfs.dirs.use(.{ .gpa = gpa });
    defer vfs.dirs.use(null);
    binds_table = vfs.machineTable();
    vfs.useTables(bindsTable);
    defer vfs.useTables(null);
    var root: DirFs = undefined;
    root.init();
    defer root.deinit();
    root.count.lasting = true;
    vfs.mountRoot(root.fs());
    for ([_][]const u8{ "/src", "/src/d", "/src/d/e", "/at", "/at/mnt", "/at/other" }) |p| try vfs.mkdir(p);
    _ = try vfs.create("/src/d/f");
    _ = try vfs.create("/src/up");
    _ = try vfs.create("/at/here");

    var a: vfs.mounttable.Table = .{};
    try expect(vfs.copyTable(vfs.machineTable(), &a));
    binds_table = &a;
    defer {
        binds_table = vfs.machineTable();
        vfs.dropTable(&a);
        while (vfs.reapGone() != 0) {}
    }
    try vfs.bind(gpa, "/src/d", "/at/mnt", false);

    var w: vfs.Walked = .{};
    // Inside the bind, `..` is the bind's own directory, by either path.
    try expectEqualStrings("/at/mnt", try given("/at/mnt/e/..", true, &w));
    try expect(w.kind == .directory);
    try expectEqualStrings("/at/mnt/f", try given("/at/mnt/e/../f", true, &w));
    try expect(w.kind == .file);
    // At the bind, `..` is where the mount is: `/at`, not `/src`.
    try expectEqualStrings("/at", try given("/at/mnt/..", true, &w));
    try expectEqualStrings("/at/here", try given("/at/mnt/../here", true, &w));
    try expect(w.kind == .file);
    try expectEqualStrings("/at/up", try given("/at/mnt/../up", true, &w));
    try expect(w.kind == .none);
    try expectEqualStrings("/at/here", try given("/at/mnt/e/../../here", true, &w));
    try expectEqualStrings("/at/mnt/e", try given("/at/other/../mnt/./e/", true, &w));
    try expect(w.kind == .directory);
    // From the bind as the directory a relative path starts at.
    try expectEqualStrings("/at/here", try givenAt("/at/mnt", null, "../here", true, null, &w));
    try expectEqualStrings("/at/mnt/f", try givenAt("/at/mnt/e", null, "../f", true, null, &w));
    try expect(w.kind == .file);
    // The same in a table without the bind: an empty directory there.
    binds_table = vfs.machineTable();
    try expectError(error.NotFound, given("/at/mnt/e/..", true, &w));
    try expectEqualStrings("/at", try given("/at/mnt/..", true, &w));
}
