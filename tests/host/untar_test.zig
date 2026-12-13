//! Host tests for the tar unpacker of `seed` (`app/untar.zig`): archives
//! made here, header by header, and by the host's GNU tar where it has
//! one, unpacked into a directory of the host's.

const std = @import("std");
const untar = @import("untar");
const linux = std.os.linux;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const gpa = std.testing.allocator;

/// An archive being made, in memory.
const Archive = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn deinit(a: *Archive) void {
        a.bytes.deinit(gpa);
    }

    const Header = struct {
        name: []const u8,
        typ: u8 = '0',
        mode: u32 = 0o644,
        uid: u64 = 0,
        gid: u64 = 0,
        mtime: u64 = 1_700_000_000,
        size: ?u64 = null,
        link: []const u8 = "",
        prefix: []const u8 = "",
        /// GNU's old magic ("ustar  "), whose prefix bytes are times.
        gnu: bool = false,
    };

    fn header(a: *Archive, h: Header, data: []const u8) !void {
        var b: [512]u8 = @splat(0);
        @memcpy(b[0..h.name.len], h.name);
        _ = try std.fmt.bufPrint(b[100..108], "{o:0>7}", .{h.mode});
        _ = try std.fmt.bufPrint(b[108..116], "{o:0>7}", .{h.uid});
        _ = try std.fmt.bufPrint(b[116..124], "{o:0>7}", .{h.gid});
        _ = try std.fmt.bufPrint(b[124..136], "{o:0>11}", .{h.size orelse data.len});
        _ = try std.fmt.bufPrint(b[136..148], "{o:0>11}", .{h.mtime});
        b[156] = h.typ;
        @memcpy(b[157..][0..h.link.len], h.link);
        if (h.gnu) @memcpy(b[257..265], "ustar  \x00") else @memcpy(b[257..265], "ustar\x0000");
        @memcpy(b[345..][0..h.prefix.len], h.prefix);
        @memset(b[148..156], ' ');
        var sum: u32 = 0;
        for (b) |c| sum += c;
        _ = try std.fmt.bufPrint(b[148..156], "{o:0>6}\x00 ", .{sum});
        try a.bytes.appendSlice(gpa, &b);
        try a.bytes.appendSlice(gpa, data);
        try a.bytes.appendNTimes(gpa, 0, std.mem.alignForward(usize, data.len, 512) - data.len);
    }

    /// A pax extended header (`x`) with `records` ("key", "value").
    fn pax(a: *Archive, records: []const [2][]const u8) !void {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (records) |r| {
            const body = r[0].len + 1 + r[1].len + 1;
            var len = body + 2;
            while (std.fmt.count("{d}", .{len}) + 1 + body != len) len = std.fmt.count("{d}", .{len}) + 1 + body;
            try text.print(gpa, "{d} {s}={s}\n", .{ len, r[0], r[1] });
        }
        try a.header(.{ .name = "./PaxHeaders/x", .typ = 'x' }, text.items);
    }

    fn end(a: *Archive) !void {
        try a.bytes.appendNTimes(gpa, 0, 1024);
    }
};

/// A directory of the test's, as a descriptor for the calls.
fn fd(dir: std.Io.Dir) i32 {
    return dir.handle;
}

/// Write `bytes` to `name` in `dir` and open it to read.
fn archiveFile(dir: std.Io.Dir, name: [:0]const u8, bytes: []const u8) !i32 {
    try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = bytes });
    const rc = linux.openat(fd(dir), name, .{ .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Open;
    return @intCast(rc);
}

var copy_buf: [4096]u8 = undefined;

/// Unpack `src` onto the directory `root` in two passes, as `seed` does.
fn unpack(src: i32, root: i32) !untar.Counts {
    const reader = try gpa.create(untar.Reader);
    defer gpa.destroy(reader);
    var u: untar.Unpacker = .{ .root = root, .src = src, .buf = &copy_buf, .options = .{ .owners = false, .log_fd = -1 } };
    for ([_]bool{ false, true }) |second| {
        reader.* = .{ .fd = src };
        while (try reader.next()) |m| {
            if (second) u.finishDirectory(m) else u.member(m);
        }
    }
    return u.counts;
}

/// Every member of `src`, read to the end; the error, if one ends it.
fn readAll(src: i32) !usize {
    const reader = try gpa.create(untar.Reader);
    defer gpa.destroy(reader);
    reader.* = .{ .fd = src };
    var n: usize = 0;
    while (try reader.next()) |_| n += 1;
    return n;
}

fn statOf(dir: i32, path: [*:0]const u8) !linux.Statx {
    var st: linux.Statx = undefined;
    const rc = linux.statx(dir, path, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .INO = true, .NLINK = true, .MTIME = true, .SIZE = true }, &st);
    if (linux.errno(rc) != .SUCCESS) return error.NotThere;
    return st;
}

fn exists(dir: i32, path: [*:0]const u8) bool {
    _ = statOf(dir, path) catch return false;
    return true;
}

fn contents(dir: std.Io.Dir, path: []const u8, buf: []u8) ![]const u8 {
    return dir.readFile(std.testing.io, path, buf);
}

/// The directories `names` below `dir` given write and search permission
/// back (0755), where they are, for the test's directory to be removed
/// when it ends, by `tmp.cleanup` and by anything else. Deferred before
/// the unpacking, so a check that fails does not leave them behind.
fn searchable(dir: i32, names: []const [*:0]const u8) void {
    for (names) |name| _ = linux.fchmodat(dir, name, 0o755);
}

fn linkTarget(dir: i32, path: [*:0]const u8, buf: []u8) ![]const u8 {
    const rc = linux.readlinkat(dir, path, buf.ptr, buf.len);
    if (linux.errno(rc) != .SUCCESS) return error.NotALink;
    return buf[0..rc];
}

test "every kind of member, with modes, links, long names and times" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var a: Archive = .{};
    defer a.deinit();
    const long_dir = "usr/share/a-directory-whose-name-is-long-enough/to-need-the-prefix-field-of-ustar";
    const long_file = "with-a-file-whose-name-is-long-as-well-but-not-over-one-hundred-bytes.txt";
    const very_long = "usr/lib/" ++ rep('x', 120) ++ "/" ++ rep('y', 150) ++ ".so";
    try a.header(.{ .name = "./", .typ = '5', .mode = 0o755 }, "");
    try a.header(.{ .name = "./etc/", .typ = '5', .mode = 0o750, .mtime = 1_600_000_000 }, "");
    try a.header(.{ .name = "./etc/hello", .mode = 0o640, .mtime = 1_650_000_000 }, "hello, Debian\n");
    try a.header(.{ .name = "./usr/bin/su", .mode = 0o4755 }, "setuid\n");
    try a.header(.{ .name = "./usr/bin/wall", .mode = 0o2755 }, "setgid\n");
    try a.header(.{ .name = "./tmp/", .typ = '5', .mode = 0o1777 }, "");
    try a.header(.{ .name = "./usr/bin/su-again", .typ = '1', .link = "./usr/bin/su" }, "");
    try a.header(.{ .name = "./bin", .typ = '2', .link = "usr/bin", .mtime = 1_500_000_000 }, "");
    try a.header(.{ .name = long_file, .prefix = long_dir }, "prefixed\n");
    // GNU's long name: an `L` member holding it.
    try a.header(.{ .name = "././@LongLink", .typ = 'L' }, very_long ++ "\x00");
    try a.header(.{ .name = "usr/lib/cut-short", .mode = 0o755 }, "gnu long name\n");
    // Pax's: a path, a link's target, a time with a fraction, attributes.
    try a.pax(&.{ .{ "path", "./usr/share/" ++ rep('p', 200) }, .{ "linkpath", "/" ++ very_long }, .{ "mtime", "1700000000.25" }, .{ "SCHILY.xattr.user.x", "1" } });
    try a.header(.{ .name = "pax-cut-short", .typ = '2', .link = "short" }, "");
    try a.pax(&.{.{ "mtime", "1234567890.5" }});
    try a.header(.{ .name = "./etc/timed" }, "t\n");
    // What is not made: a FIFO, a device, and anything below /dev.
    try a.header(.{ .name = "./run/initctl", .typ = '6' }, "");
    try a.header(.{ .name = "./lib/a-device", .typ = '3' }, "");
    try a.header(.{ .name = "./dev/", .typ = '5' }, "");
    try a.header(.{ .name = "./dev/null", .typ = '3' }, "");
    try a.header(.{ .name = "./odd", .typ = 'Z' }, "");
    // A member of an old archive marks its directory with the slash alone.
    try a.header(.{ .name = "./old-dir/", .typ = 0, .gnu = true }, "");
    try a.end();

    const src = try archiveFile(tmp.dir, "seed.tar", a.bytes.items);
    defer _ = linux.close(src);
    try tmp.dir.createDir(std.testing.io, "root", .default_dir);
    const root_rc = linux.openat(fd(tmp.dir), "root", .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    const root: i32 = @intCast(root_rc);
    defer _ = linux.close(root);
    defer searchable(root, &.{"old-dir"}); // 0644, as its header has it
    const c = try unpack(src, root);

    try expectEqual(@as(u64, 0), c.problems);
    try expectEqual(@as(u64, 6), c.files);
    try expectEqual(@as(u64, 1), c.hard_links);
    try expectEqual(@as(u64, 2), c.symlinks);
    try expectEqual(@as(u64, 2), c.devices);
    try expectEqual(@as(u64, 1), c.unknown);
    try expectEqual(@as(u64, 2), c.kernel_dirs);
    try expectEqual(@as(u64, 1), c.xattrs);

    var buf: [512]u8 = undefined;
    const rdir = try tmp.dir.openDir(std.testing.io, "root", .{});
    defer rdir.close(std.testing.io);
    try expectEqualStrings("hello, Debian\n", try contents(rdir, "etc/hello", &buf));
    // Modes, the special bits too.
    try expectEqual(@as(u32, 0o640), (try statOf(root, "etc/hello")).mode & 0o7777);
    try expectEqual(@as(u32, 0o4755), (try statOf(root, "usr/bin/su")).mode & 0o7777);
    try expectEqual(@as(u32, 0o2755), (try statOf(root, "usr/bin/wall")).mode & 0o7777);
    try expectEqual(@as(u32, 0o1777), (try statOf(root, "tmp")).mode & 0o7777);
    try expectEqual(@as(u32, 0o750), (try statOf(root, "etc")).mode & 0o7777);
    // A directory's time is the archive's, though files were made in it after.
    try expectEqual(@as(i64, 1_600_000_000), (try statOf(root, "etc")).mtime.sec);
    try expectEqual(@as(i64, 1_650_000_000), (try statOf(root, "etc/hello")).mtime.sec);
    const timed = try statOf(root, "etc/timed");
    try expectEqual(@as(i64, 1_234_567_890), timed.mtime.sec);
    try expectEqual(@as(u32, 500_000_000), timed.mtime.nsec);
    // A hard link is the same file.
    const su = try statOf(root, "usr/bin/su");
    try expectEqual(su.ino, (try statOf(root, "usr/bin/su-again")).ino);
    try expectEqual(@as(u32, 2), su.nlink);
    // Links, with their own times.
    try expectEqualStrings("usr/bin", try linkTarget(root, "bin", &buf));
    try expectEqual(@as(i64, 1_500_000_000), (try statOf(root, "bin")).mtime.sec);
    // The long names, each way.
    try expectEqualStrings("prefixed\n", try contents(rdir, long_dir ++ "/" ++ long_file, &buf));
    try expectEqualStrings("gnu long name\n", try contents(rdir, very_long, &buf));
    try expectEqualStrings("/" ++ very_long, try linkTarget(root, "usr/share/" ++ rep('p', 200), &buf));
    try expect(!exists(root, "pax-cut-short"));
    try expect(!exists(root, "usr/lib/cut-short"));
    // Not made.
    try expect(!exists(root, "run/initctl"));
    try expect(!exists(root, "lib/a-device"));
    try expect(!exists(root, "dev"));
    try expect(!exists(root, "odd"));
    try expectEqual(linux.S.IFDIR, (try statOf(root, "old-dir")).mode & linux.S.IFMT);
}

test "nothing is made through a symbolic link, the archive's or the tree's" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/kept", .data = "outside\n" });
    try tmp.dir.createDirPath(io, "root");
    // The tree has a link out of it before anything is unpacked.
    try tmp.dir.symLink(io, "../outside", "root/b", .{});
    try tmp.dir.symLink(io, "../outside/kept", "root/c", .{});

    var a: Archive = .{};
    defer a.deinit();
    try a.header(.{ .name = "a", .typ = '2', .link = "../outside" }, "");
    try a.header(.{ .name = "a/x" }, "through the archive's link\n");
    try a.header(.{ .name = "b/y" }, "through the tree's link\n");
    try a.header(.{ .name = "a/deeper/z", .typ = '5' }, "");
    try a.header(.{ .name = "hard", .typ = '1', .link = "a/kept" }, "");
    // A name that is a link already is replaced, not written through.
    try a.header(.{ .name = "c" }, "replaced\n");
    // A file, then something below it.
    try a.header(.{ .name = "f" }, "a file\n");
    try a.header(.{ .name = "f/under" }, "no\n");
    // A directory, used, then replaced by a link out, then used again.
    try a.header(.{ .name = "d/", .typ = '5' }, "");
    try a.header(.{ .name = "d/first" }, "in d\n");
    try a.header(.{ .name = "d/first", .typ = '2', .link = "x" }, "");
    try a.header(.{ .name = "e/", .typ = '5' }, "");
    try a.header(.{ .name = "e/one" }, "in e\n");
    try a.header(.{ .name = "g/", .typ = '5' }, "");
    try a.header(.{ .name = "g", .typ = '2', .link = "../outside" }, "");
    try a.header(.{ .name = "g/w" }, "through a replaced directory\n");
    try a.end();

    const src = try archiveFile(tmp.dir, "seed.tar", a.bytes.items);
    defer _ = linux.close(src);
    const root: i32 = @intCast(linux.openat(fd(tmp.dir), "root", .{ .DIRECTORY = true, .CLOEXEC = true }, 0));
    defer _ = linux.close(root);
    // `d` and `e` are made with the archive's mode, 0644: no search
    // permission, so nothing in them could be removed after.
    defer searchable(root, &.{ "d", "e" });
    const c = try unpack(src, root);

    try expectEqual(@as(u64, 7), c.problems); // (g twice: in the second pass it is no directory)
    const out: i32 = @intCast(linux.openat(fd(tmp.dir), "outside", .{ .DIRECTORY = true, .CLOEXEC = true }, 0));
    defer _ = linux.close(out);
    try expect(!exists(out, "x"));
    try expect(!exists(out, "y"));
    try expect(!exists(out, "deeper"));
    try expect(!exists(out, "w"));
    try expectEqual(linux.S.IFLNK, (try statOf(root, "g")).mode & linux.S.IFMT);
    try expect(!exists(root, "hard"));
    var buf: [64]u8 = undefined;
    try expectEqualStrings("outside\n", try contents(tmp.dir, "outside/kept", &buf));
    try expectEqualStrings("replaced\n", try contents(tmp.dir, "root/c", &buf));
    try expectEqual(linux.S.IFREG, (try statOf(root, "c")).mode & linux.S.IFMT);
}

test "a second unpacking over the first replaces what is there" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var a: Archive = .{};
    defer a.deinit();
    try a.header(.{ .name = "usr/bin/dash", .mode = 0o755 }, "dash\n");
    try a.header(.{ .name = "usr/bin/sh", .typ = '2', .link = "dash" }, "");
    try a.header(.{ .name = "usr/bin/sh2", .typ = '1', .link = "usr/bin/dash" }, "");
    try a.header(.{ .name = "etc/", .typ = '5', .mode = 0o755 }, "");
    try a.end();
    const src = try archiveFile(tmp.dir, "seed.tar", a.bytes.items);
    defer _ = linux.close(src);
    try tmp.dir.createDirPath(std.testing.io, "root/usr/bin");
    // Something of the image's where the archive has a link.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "root/usr/bin/sh", .data = "MyOS's shell\n" });
    const root: i32 = @intCast(linux.openat(fd(tmp.dir), "root", .{ .DIRECTORY = true, .CLOEXEC = true }, 0));
    defer _ = linux.close(root);
    for (0..2) |_| {
        const c = try unpack(src, root);
        try expectEqual(@as(u64, 0), c.problems);
        var buf: [64]u8 = undefined;
        try expectEqualStrings("dash", try linkTarget(root, "usr/bin/sh", &buf));
        try expectEqual((try statOf(root, "usr/bin/dash")).ino, (try statOf(root, "usr/bin/sh2")).ino);
    }
}

test "an archive that is not one, or ends early, or climbs out, is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var a: Archive = .{};
        defer a.deinit();
        try a.header(.{ .name = "ok" }, "fine\n");
        try a.header(.{ .name = "../escape" }, "no\n");
        try a.end();
        const src = try archiveFile(tmp.dir, "climb.tar", a.bytes.items);
        defer _ = linux.close(src);
        try std.testing.expectError(error.BadName, readAll(src));
    }
    {
        var a: Archive = .{};
        defer a.deinit();
        try a.header(.{ .name = "usr/../../escape", .typ = '1', .link = "ok" }, "");
        try a.end();
        const src = try archiveFile(tmp.dir, "climb2.tar", a.bytes.items);
        defer _ = linux.close(src);
        try std.testing.expectError(error.BadName, readAll(src));
    }
    {
        var a: Archive = .{};
        defer a.deinit();
        try a.header(.{ .name = "ok", .typ = '1', .link = "a/../../x" }, "");
        try a.end();
        const src = try archiveFile(tmp.dir, "climb3.tar", a.bytes.items);
        defer _ = linux.close(src);
        try std.testing.expectError(error.BadName, readAll(src));
    }
    {
        var a: Archive = .{};
        defer a.deinit();
        try a.header(.{ .name = "damaged" }, "x\n");
        a.bytes.items[10] ^= 1;
        try a.end();
        const src = try archiveFile(tmp.dir, "damaged.tar", a.bytes.items);
        defer _ = linux.close(src);
        try std.testing.expectError(error.BadHeader, readAll(src));
    }
    {
        var a: Archive = .{};
        defer a.deinit();
        try a.header(.{ .name = "short", .size = 4096 }, "only a little\n");
        const src = try archiveFile(tmp.dir, "short.tar", a.bytes.items);
        defer _ = linux.close(src);
        // The member's data goes past the end of the archive.
        try std.testing.expectError(error.Truncated, readAll(src));
    }
}

/// The header at `at` of `bytes` with its checksum made right again,
/// after a field of it was changed.
fn resum(bytes: []u8, at: usize) void {
    const b = bytes[at..][0..512];
    @memset(b[148..156], ' ');
    var sum: u32 = 0;
    for (b) |c| sum += c;
    _ = std.fmt.bufPrint(b[148..156], "{o:0>6}\x00 ", .{sum}) catch unreachable;
}

test "sizes and times an archive gives that no archive can hold are refused, not overflowed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A pax size of 2^64 - 1: the next header would be past what a u64
    // holds.
    {
        var a: Archive = .{};
        defer a.deinit();
        try a.pax(&.{.{ "size", "18446744073709551615" }});
        try a.header(.{ .name = "huge" }, "x\n");
        try a.end();
        const src = try archiveFile(tmp.dir, "pax-size.tar", a.bytes.items);
        defer _ = linux.close(src);
        try std.testing.expectError(error.Truncated, readAll(src));
    }
    // GNU's base-256 size, all ones: the same.
    {
        var a: Archive = .{};
        defer a.deinit();
        try a.header(.{ .name = "huge" }, "x\n");
        try a.end();
        const b = a.bytes.items;
        b[124] = 0xFF;
        @memset(b[125..136], 0xFF);
        resum(b, 0);
        const src = try archiveFile(tmp.dir, "gnu-size.tar", b);
        defer _ = linux.close(src);
        try std.testing.expectError(error.Truncated, readAll(src));
    }
    // A size that fits a u64 but not the archive: refused at the member.
    {
        var a: Archive = .{};
        defer a.deinit();
        try a.pax(&.{.{ "size", "9223372036854775000" }});
        try a.header(.{ .name = "big" }, "x\n");
        try a.end();
        const src = try archiveFile(tmp.dir, "pax-big.tar", a.bytes.items);
        defer _ = linux.close(src);
        try std.testing.expectError(error.Truncated, readAll(src));
    }
    // A base-256 time past what an i64 holds.
    {
        var a: Archive = .{};
        defer a.deinit();
        try a.header(.{ .name = "late" }, "x\n");
        try a.end();
        const b = a.bytes.items;
        b[136] = 0xBF;
        @memset(b[137..148], 0xFF);
        resum(b, 0);
        const src = try archiveFile(tmp.dir, "gnu-time.tar", b);
        defer _ = linux.close(src);
        try std.testing.expectError(error.BadHeader, readAll(src));
    }
    // A pax time a second and a half before the earliest an i64 holds.
    try std.testing.expectError(error.BadExtended, untar.paxTime("-9223372036854775808.5"));
    try expectEqual(@as(i64, std.math.minInt(i64)), (try untar.paxTime("-9223372036854775808")).sec);
    // Where the next header goes: padded, held to the end, never past a u64.
    try expectEqual(@as(u64, 1536), try untar.after(512, 513, 4096));
    try expectEqual(@as(u64, 1024), try untar.after(512, 512, 1024));
    try std.testing.expectError(error.Truncated, untar.after(512, 513, 1024));
    try std.testing.expectError(error.Truncated, untar.after(512, std.math.maxInt(u64), std.math.maxInt(u64)));
    try std.testing.expectError(error.Truncated, untar.after(std.math.maxInt(u64) - 100, 512, std.math.maxInt(u64)));
}

test "numbers, pax times and names" {
    try expectEqual(@as(u64, 0o755), untar.number("0000755\x00"));
    try expectEqual(@as(u64, 0o755), untar.number("    755 "));
    try expectEqual(@as(u64, 0), untar.number("\x00\x00\x00"));
    // GNU's binary: what octal cannot hold.
    try expectEqual(@as(u64, 0x1_0000_0000), untar.number("\x80\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00"));
    var t = try untar.paxTime("1700000000.123456789123");
    try expectEqual(@as(i64, 1_700_000_000), t.sec);
    try expectEqual(@as(u32, 123_456_789), t.ns);
    t = try untar.paxTime("-1.5");
    try expectEqual(@as(i64, -2), t.sec);
    try expectEqual(@as(u32, 500_000_000), t.ns);
    try std.testing.expectError(error.BadExtended, untar.paxTime("12x"));
    var a = "./usr//bin/./dash/".*;
    try expectEqualStrings("usr/bin/dash", try untar.normalize(&a));
    try expectEqualStrings("etc", try untar.normalize("/etc/"));
    try expectEqualStrings("", try untar.normalize("./"));
    try std.testing.expectError(error.BadName, untar.normalize("a/.."));
    try expect(untar.underKernel("dev"));
    try expect(untar.underKernel("proc/1"));
    try expect(!untar.underKernel("devices"));
}

test "GNU tar's pax archive, as mmdebstrap writes it, unpacked whole" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const deep = "src/usr/share/" ++ rep('d', 90) ++ "/" ++ rep('e', 90) ++ "/" ++ rep('f', 90);
    try tmp.dir.createDirPath(io, deep);
    try tmp.dir.writeFile(io, .{ .sub_path = deep ++ "/" ++ rep('n', 200), .data = "deep and long\n" });
    try tmp.dir.createDirPath(io, "src/usr/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/usr/bin/su", .data = "su\n" });
    try tmp.dir.symLink(io, "usr/bin", "src/bin", .{});
    try tmp.dir.symLink(io, "/" ++ rep('t', 150), "src/usr/bin/long-link", .{});
    const s: i32 = @intCast(linux.openat(fd(tmp.dir), "src", .{ .DIRECTORY = true, .CLOEXEC = true }, 0));
    defer _ = linux.close(s);
    _ = linux.fchmodat(s, "usr/bin/su", 0o4755);
    _ = linux.linkat(s, "usr/bin/su", s, "usr/bin/su-link", 0);
    // mmdebstrap's options to GNU tar, without what needs root.
    const made = std.process.run(gpa, io, .{
        .argv = &.{ "tar", "--sort=name", "--mtime=@1700000000", "--clamp-mtime", "--numeric-owner", "--one-file-system", "--xattrs", "--format=pax", "--pax-option=exthdr.name=%d/PaxHeaders/%f,delete=atime,delete=ctime", "-cf", "seed.tar", "-C", "src", "." },
        .cwd = .{ .dir = tmp.dir },
    }) catch |e| switch (e) {
        error.FileNotFound => return error.SkipZigTest,
        else => return e,
    };
    defer gpa.free(made.stdout);
    defer gpa.free(made.stderr);
    if (!made.term.success()) return error.SkipZigTest; // not GNU tar
    const src: i32 = @intCast(linux.openat(fd(tmp.dir), "seed.tar", .{ .CLOEXEC = true }, 0));
    defer _ = linux.close(src);
    try tmp.dir.createDir(io, "root", .default_dir);
    const root: i32 = @intCast(linux.openat(fd(tmp.dir), "root", .{ .DIRECTORY = true, .CLOEXEC = true }, 0));
    defer _ = linux.close(root);
    const c = try unpack(src, root);
    try expectEqual(@as(u64, 0), c.problems);
    var buf: [256]u8 = undefined;
    try expectEqualStrings("deep and long\n", try contents(tmp.dir, "root/" ++ deep["src/".len..] ++ "/" ++ rep('n', 200), &buf));
    try expectEqual(@as(u32, 0o4755), (try statOf(root, "usr/bin/su")).mode & 0o7777);
    try expectEqual((try statOf(root, "usr/bin/su")).ino, (try statOf(root, "usr/bin/su-link")).ino);
    try expectEqualStrings("usr/bin", try linkTarget(root, "bin", &buf));
    try expectEqualStrings("/" ++ rep('t', 150), try linkTarget(root, "usr/bin/long-link", &buf));
    try expectEqual(@as(i64, 1_700_000_000), (try statOf(root, "usr/bin/su")).mtime.sec);
}

/// `n` times the byte `c`, for long names.
fn rep(comptime c: u8, comptime n: usize) [n]u8 {
    return @splat(c);
}
