//! Host tests for the archive format behind the initrd
//! (`src/kernel/fs/tar.zig`): walking headers, and names that are stored
//! whole or in two parts.

const std = @import("std");
const tar = @import("tar");
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;

/// One member to put in a test archive.
const Member = struct {
    name: []const u8,
    prefix: []const u8 = "",
    typ: u8 = '0',
    data: []const u8 = "",
    ustar: bool = true,
    link: []const u8 = "",
};

var archive_buf: [16 * 512]u8 = undefined;

/// Build an archive of `members` in `archive_buf`.
fn build(members: []const Member) []const u8 {
    @memset(&archive_buf, 0);
    var off: usize = 0;
    for (members) |m| {
        const h = archive_buf[off..][0..512];
        @memcpy(h[0..m.name.len], m.name);
        _ = std.fmt.bufPrint(h[124..136], "{o:0>11}", .{m.data.len}) catch unreachable;
        h[156] = m.typ;
        if (m.ustar) @memcpy(h[257..262], "ustar");
        @memcpy(h[345..][0..m.prefix.len], m.prefix);
        @memcpy(h[157..][0..m.link.len], m.link);
        @memcpy(archive_buf[off + 512 ..][0..m.data.len], m.data);
        off += 512 + std.mem.alignForward(usize, m.data.len, 512);
    }
    return archive_buf[0 .. off + 1024]; // two empty blocks end an archive
}

test "tar: entries in order, with their contents" {
    const archive = build(&.{
        .{ .name = "./etc/motd", .data = "Welcome\n" },
        .{ .name = "./bin/", .typ = '5' },
        .{ .name = "./bin/hello", .data = &@as([600]u8, @splat('x')) }, // two blocks of data
        .{ .name = "last" },
    });
    var off: usize = 0;
    const motd = tar.next(archive, &off).?;
    try testing.expectEqualStrings("etc/motd", motd.name);
    try testing.expectEqualStrings("Welcome\n", motd.data);
    try expect(tar.isFile(motd));
    const dir = tar.next(archive, &off).?;
    try testing.expectEqualStrings("bin", dir.name);
    try expect(!tar.isFile(dir));
    const hello = tar.next(archive, &off).?;
    try expectEqual(600, hello.data.len);
    try testing.expectEqualStrings("last", tar.next(archive, &off).?.name);
    try expectEqual(null, tar.next(archive, &off)); // the end marker
    try expectEqual(null, tar.next(archive, &off));
}

test "tar: a truncated archive ends instead of reading past its end" {
    const archive = build(&.{.{ .name = "big", .data = &@as([1000]u8, @splat('y')) }});
    var off: usize = 0;
    try expectEqual(null, tar.next(archive[0..1024], &off)); // the data is cut short
    off = 0;
    try expectEqual(null, tar.next(archive[0..300], &off)); // so is the header
    off = 0;
    try expectEqual(null, tar.next("", &off));
}

test "tar: names are compared whatever way they are stored" {
    // The same file stored whole, and in every way it can be cut in two.
    const full = "usr/lib/x86_64-linux-gnu/libstdc++.so.6";
    var cut: usize = 0;
    while (cut <= full.len) : (cut += 1) {
        if (cut != 0 and (cut == full.len or full[cut] != '/')) continue; // the parts meet at a slash
        const member: Member = if (cut == 0) .{ .name = full } else .{ .prefix = full[0..cut], .name = full[cut + 1 ..] };
        const archive = build(&.{member});
        var off: usize = 0;
        const e = tar.next(archive, &off).?;

        try expect(e.named(full));
        try expect(!e.named(full[0 .. full.len - 1]) and !e.named(full ++ "x") and !e.named("") and !e.named(full[1..]));
        // It is below exactly the directories its name starts with.
        for (0..full.len + 1) |len| {
            const dir = full[0..len];
            const is_parent = len != 0 and len < full.len and full[len] == '/';
            if (len == 0) continue; // the root is not asked about
            try expectEqual(is_parent, e.below(dir));
        }
        try expect(!e.below("usr/lib/x86_64-linux-gnux") and !e.below("sr") and !e.below(full ++ "/more"));
    }
}

test "tar: the prefix field counts in ustar archives only" {
    // An old-format header may have anything where ustar has the prefix.
    const archive = build(&.{.{ .name = "file", .prefix = "junk", .ustar = false }});
    var off: usize = 0;
    const e = tar.next(archive, &off).?;
    try expect(e.named("file") and !e.named("junk/file"));
}

test "tar: names are normalized" {
    try testing.expectEqualStrings("bin/hello", tar.normalize("./bin/hello"));
    try testing.expectEqualStrings("bin/hello", tar.normalize("/bin/hello"));
    try testing.expectEqualStrings("bin", tar.normalize("/bin/"));
    try testing.expectEqualStrings("", tar.normalize("/"));
    try testing.expectEqualStrings("", tar.normalize("./"));
}

/// Every name `nextInDirectory` gives for `dir`, with a slash after the
/// directories, joined with spaces.
fn listing(archive: []const u8, dir: []const u8, out: []u8) []const u8 {
    var off: usize = 0;
    var len: usize = 0;
    var name_buf: [256]u8 = undefined;
    while (tar.nextInDirectory(archive, dir, &off, &name_buf)) |e| {
        if (len != 0) {
            out[len] = ' ';
            len += 1;
        }
        @memcpy(out[len..][0..e.name.len], e.name);
        len += e.name.len;
        if (e.directory) {
            out[len] = '/';
            len += 1;
        }
    }
    return out[0..len];
}

test "tar: what a directory holds, each name once" {
    // As `tar` writes a tree: directories have entries of their own, the
    // root's is "./".
    const archive = build(&.{
        .{ .name = "./", .typ = '5' },
        .{ .name = "./etc/", .typ = '5' },
        .{ .name = "./etc/motd", .data = "hi" },
        .{ .name = "./bin/", .typ = '5' },
        .{ .name = "./bin/sh" },
        .{ .name = "./bin/hello" },
        .{ .name = "./lib/x86_64/libc.so", .prefix = "" }, // "lib" and "x86_64" have no entries
        .{ .name = "libm.so", .prefix = "lib/x86_64" }, // a name in two parts
        .{ .name = "./empty/", .typ = '5' },
        .{ .name = "./top" },
    });
    var out: [256]u8 = undefined;
    try testing.expectEqualStrings("etc/ bin/ lib/ empty/ top", listing(archive, "", &out));
    try testing.expectEqualStrings("motd", listing(archive, "etc", &out));
    try testing.expectEqualStrings("sh hello", listing(archive, "bin", &out));
    try testing.expectEqualStrings("x86_64/", listing(archive, "lib", &out));
    try testing.expectEqualStrings("libc.so libm.so", listing(archive, "lib/x86_64", &out));
    try testing.expectEqualStrings("", listing(archive, "empty", &out));
    try testing.expectEqualStrings("", listing(archive, "nothing", &out));
    try testing.expectEqualStrings("", listing(archive, "etc/motd", &out)); // a file holds nothing
    try testing.expectEqualStrings("", listing(archive, "et", &out)); // a prefix of a name is not the name
}

test "tar: a listing goes on where it stopped" {
    const archive = build(&.{ .{ .name = "a" }, .{ .name = "b/c" }, .{ .name = "b/d" }, .{ .name = "e" } });
    var off: usize = 0;
    var name_buf: [16]u8 = undefined;
    try testing.expectEqualStrings("a", tar.nextInDirectory(archive, "", &off, &name_buf).?.name);
    const resume_at = off; // what a directory descriptor keeps between two calls
    try testing.expectEqualStrings("b", tar.nextInDirectory(archive, "", &off, &name_buf).?.name);
    try testing.expectEqualStrings("e", tar.nextInDirectory(archive, "", &off, &name_buf).?.name);
    try expectEqual(null, tar.nextInDirectory(archive, "", &off, &name_buf));
    try expectEqual(null, tar.nextInDirectory(archive, "", &off, &name_buf)); // and stays at the end
    off = resume_at;
    try testing.expectEqualStrings("b", tar.nextInDirectory(archive, "", &off, &name_buf).?.name);
    // A name longer than the caller's buffer is left out, not cut.
    var tiny: [1]u8 = undefined;
    const long = build(&.{ .{ .name = "long-name" }, .{ .name = "x" } });
    off = 0;
    try testing.expectEqualStrings("x", tar.nextInDirectory(long, "", &off, &tiny).?.name);
}

test "tar: a file's inode number is where its data is in the archive, not in memory" {
    const motd: [600]u8 = @splat('x');
    const archive = build(&.{
        .{ .name = "./etc/", .typ = '5' },
        .{ .name = "./etc/motd", .data = &motd }, // two blocks of data
        .{ .name = "./etc/empty" },
        .{ .name = "./etc/link", .typ = '2', .link = "motd" },
        .{ .name = "./etc/issue", .data = "hi" },
    });
    // Headers at blocks 0, 1, 4, 5, 6: the data after each.
    var off: usize = 0;
    var want = [_]u64{ 0, 0, 0, 0 };
    var i: usize = 0;
    while (tar.next(archive, &off)) |e| : (i += 1) {
        if (!tar.isFile(e)) continue;
        want[i - 1] = tar.inoOf(archive, e);
    }
    try expectEqual(@as(u64, 2), want[0]);
    try expectEqual(@as(u64, 5), want[1]);
    try expectEqual(@as(u64, 7), want[3]);
    // A listing gives each file the number of the member it was found by;
    // a link and a directory none (theirs are made of their paths).
    var name_buf: [16]u8 = undefined;
    off = 0;
    const got = [_]u64{ want[0], want[1], 0, want[3] };
    for (got) |ino| {
        const e = tar.nextInDirectory(archive, "etc", &off, &name_buf) orelse return error.TestUnexpectedResult;
        try expectEqual(ino, e.ino);
    }
    off = 0;
    try expectEqual(@as(u64, 0), tar.nextInDirectory(archive, "", &off, &name_buf).?.ino);
    // The same archive elsewhere in memory: the same numbers.
    var moved: [archive_buf.len]u8 = undefined;
    @memcpy(moved[0..archive.len], archive);
    off = 0;
    for (got) |ino| try expectEqual(ino, tar.nextInDirectory(moved[0..archive.len], "etc", &off, &name_buf).?.ino);
}

test "tar: the entry of a directory a name belongs to" {
    try testing.expectEqualStrings("bin", tar.childOf("bin/hello", "").?.name);
    try expect(!tar.childOf("bin/hello", "").?.exact and tar.childOf("bin", "").?.exact);
    try testing.expectEqualStrings("hello", tar.childOf("bin/hello", "bin").?.name);
    try expect(tar.childOf("bin/hello", "bin").?.exact);
    try testing.expectEqualStrings("x", tar.childOf("a/b/x/y/z", "a/b").?.name);
    try expectEqual(null, tar.childOf("bin", "bin")); // not below itself
    try expectEqual(null, tar.childOf("binary/x", "bin"));
    try expectEqual(null, tar.childOf("etc/motd", "bin"));
    try expectEqual(null, tar.childOf("", ""));
}

test "tar: fuzz with damaged archives" {
    // Whatever is in the headers, walking and listing must end and must
    // stay inside the archive (the bounds checks of a test build would
    // stop it otherwise).
    var prng: std.Random.DefaultPrng = .init(0x7461722d66757a7a);
    const random = prng.random();
    var name_buf: [64]u8 = undefined;
    var copy: [16 * 512]u8 = undefined;
    for (0..3000) |round| {
        const good = build(&.{
            .{ .name = "./etc/", .typ = '5' },
            .{ .name = "./etc/motd", .data = "Welcome\n" },
            .{ .name = "hello", .prefix = "bin" },
            .{ .name = "./lib/a/b/c", .data = &@as([700]u8, @splat('z')) },
        });
        @memcpy(copy[0..good.len], good);
        var image = copy[0..good.len];
        // Damage: some bytes anywhere, or in a header field that matters.
        for (0..random.uintLessThan(usize, 12) + 1) |_| {
            const header = random.uintLessThan(usize, image.len / 512) * 512;
            const at = switch (random.uintLessThan(u8, 4)) {
                0 => random.uintLessThan(usize, image.len),
                1 => header + 124 + random.uintLessThan(usize, 12), // the size
                2 => header + random.uintLessThan(usize, 100), // the name
                else => header + 345 + random.uintLessThan(usize, 155), // the prefix
            };
            if (at < image.len) image[at] = random.int(u8);
        }
        if (round % 3 == 0) image = image[0..random.uintLessThan(usize, image.len + 1)]; // cut short

        var off: usize = 0;
        var members: usize = 0;
        while (tar.next(image, &off)) |e| {
            members += 1;
            try expect(off <= image.len + 512 and members <= image.len / 512);
            // The contents are inside the archive.
            try expect(@intFromPtr(e.data.ptr) >= @intFromPtr(image.ptr) and @intFromPtr(e.data.ptr) + e.data.len <= @intFromPtr(image.ptr) + image.len);
            _ = e.named("etc/motd");
            _ = e.below("lib/a");
        }
        for ([_][]const u8{ "", "etc", "lib/a", "bin" }) |dir| {
            var at: usize = 0;
            var entries: usize = 0;
            while (tar.nextInDirectory(image, dir, &at, &name_buf)) |entry| {
                entries += 1;
                try expect(entry.name.len != 0 and entry.name.len <= name_buf.len);
                try expect(std.mem.indexOfScalar(u8, entry.name, '/') == null);
                try expect(entries <= image.len / 512);
            }
        }
    }
}

test "tar: symbolic links, and where they show" {
    const archive = build(&.{
        .{ .name = "./usr/bin/sh", .data = "x" },
        .{ .name = "./bin", .typ = '2', .link = "usr/bin" },
        .{ .name = "./usr/lib64/ld.so", .typ = '2', .link = "../lib/x86_64-linux-gnu/ld.so" },
        .{ .name = "./usr/lib/x86_64-linux-gnu/ld.so", .data = "elf" },
    });
    try testing.expectEqualStrings("usr/bin", tar.linkTarget(archive, "bin").?);
    try testing.expectEqualStrings("../lib/x86_64-linux-gnu/ld.so", tar.linkTarget(archive, "usr/lib64/ld.so").?);
    try expectEqual(null, tar.linkTarget(archive, "usr/bin/sh")); // a file is no link
    try expectEqual(null, tar.linkTarget(archive, "nothing"));
    // A link is neither a file nor a directory in a listing, even one that
    // points to a directory.
    var out: [128]u8 = undefined;
    try testing.expectEqualStrings("usr/ bin", listing(archive, "", &out));
    var off: usize = 0;
    var name_buf: [32]u8 = undefined;
    while (tar.nextInDirectory(archive, "", &off, &name_buf)) |e| {
        if (std.mem.eql(u8, e.name, "bin")) try expect(e.link and !e.directory);
        if (std.mem.eql(u8, e.name, "usr")) try expect(!e.link and e.directory);
    }
    var off2: usize = 0;
    try expect(tar.nextInDirectory(archive, "usr/lib64", &off2, &name_buf).?.link);
}

// ---------------------------------------------------------------------
// The index of an archive's names (`tar.Index`): what a walk of the
// headers says, kept

/// Every path the members of `archive` name, and each directory above.
fn pathsOf(a: std.mem.Allocator, archive: []const u8, out: *std.ArrayList([]const u8)) !void {
    var off: usize = 0;
    var buf: [tar.MAX_NAME]u8 = undefined;
    while (tar.next(archive, &off)) |e| {
        const full = tar.fullName(e, &buf) orelse continue;
        for (0..full.len + 1) |i| {
            if (i < full.len and full[i] != '/') continue;
            try out.append(a, try a.dupe(u8, full[0..i]));
        }
    }
}

/// The listing of `dir` by `next`, one name after another, from the
/// headers and from the index, the same; and from each position the rest.
fn expectSameListing(archive: []const u8, x: *const tar.Index, dir: []const u8, buf_len: usize) !void {
    var buf_a: [256]u8 = undefined;
    var buf_b: [256]u8 = undefined;
    var off: usize = 0;
    var cookie: u64 = 0;
    var n: usize = 0;
    while (true) : (n += 1) {
        const a = tar.nextInDirectory(archive, dir, &off, buf_a[0..buf_len]);
        const saved = cookie;
        const b = x.nextIn(dir, &cookie, buf_b[0..buf_len]);
        if (a == null or b == null) {
            try expect(a == null and b == null);
            // And stays at the end.
            try expect(x.nextIn(dir, &cookie, buf_b[0..buf_len]) == null);
            break;
        }
        try testing.expectEqualStrings(a.?.name, b.?.name);
        try expectEqual(a.?.directory, b.?.directory);
        try expectEqual(a.?.link, b.?.link);
        try expectEqual(a.?.ino, b.?.ino);
        // From the position before it, the same name again.
        var again = saved;
        try testing.expectEqualStrings(a.?.name, x.nextIn(dir, &again, buf_b[0..buf_len]).?.name);
        try expect(n <= archive.len / 512 + 1);
    }
}

/// The index of `archive` (built with `seed`) answers every path its
/// members name, the directories above them and some that are not there
/// as a walk of the headers does.
fn expectIndexAgrees(archive: []const u8, seed: u64) !void {
    var x = try tar.Index.build(testing.allocator, archive, seed);
    defer x.deinit(testing.allocator);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var paths: std.ArrayList([]const u8) = .empty;
    try pathsOf(a, archive, &paths);
    for ([_][]const u8{ "", "nothing", "et", "etc/motd/x", "bin/hel", "usr/bin/sh/", "lib/x86_64/libc.so" }) |p| try paths.append(a, p);
    for (paths.items) |p| {
        const want = tar.normalize(p);
        const sf = tar.scanFile(archive, want);
        const xf = x.file(want);
        try expectEqual(sf == null, xf == null);
        if (sf) |f| try expectEqual(f.data.ptr, xf.?.data.ptr);
        try expectEqual(tar.scanIsDir(archive, want), x.isDir(want));
        const sl = tar.linkTarget(archive, want);
        const xl = x.linkTarget(want);
        try expectEqual(sl == null, xl == null);
        if (sl) |l| try testing.expectEqualStrings(l, xl.?);
        try expectSameListing(archive, &x, want, 256);
        try expectSameListing(archive, &x, want, 3); // longer names left out
    }
}

test "tar: the index says what a walk of the headers says, of names there and not, links and listings" {
    const archives = [_][]const Member{
        &.{
            .{ .name = "./", .typ = '5' },
            .{ .name = "./etc/", .typ = '5' },
            .{ .name = "./etc/motd", .data = "hi" },
            .{ .name = "./bin/", .typ = '5' },
            .{ .name = "./bin/sh" },
            .{ .name = "./bin/hello" },
            .{ .name = "./lib/x86_64/libc.so" },
            .{ .name = "libm.so", .prefix = "lib/x86_64" },
            .{ .name = "./empty/", .typ = '5' },
            .{ .name = "./top" },
        },
        &.{
            .{ .name = "./usr/bin/sh", .data = "x" },
            .{ .name = "./bin", .typ = '2', .link = "usr/bin" },
            .{ .name = "./usr/lib64/ld.so", .typ = '2', .link = "../lib/x86_64-linux-gnu/ld.so" },
            .{ .name = "./usr/lib/x86_64-linux-gnu/ld.so", .data = "elf" },
        },
        // Names twice (the first word stands), a file with something
        // below it, a hard link and a device (no files), old archives
        // without "ustar" (the prefix not counted), a name in two parts.
        &.{
            .{ .name = "a", .data = "first" },
            .{ .name = "a", .data = "second" },
            .{ .name = "f" },
            .{ .name = "f/inside" },
            .{ .name = "h", .typ = '1', .link = "a" },
            .{ .name = "dev/null", .typ = '3' },
            .{ .name = "old", .prefix = "ignored", .ustar = false },
            .{ .name = "x", .typ = '2', .link = "a" },
            .{ .name = "x", .data = "file after link" },
            .{ .name = "long/name/of/several/parts", .prefix = "p/q" },
            .{ .name = "a//b" },
        },
    };
    for (archives) |members| {
        try expectIndexAgrees(build(members), 0);
        try expectIndexAgrees(build(members), 0x9e3779b97f4a7c15);
    }
}

test "tar: the index of damaged archives says what a walk of their headers says" {
    var prng: std.Random.DefaultPrng = .init(0x696e6465782d667a);
    const random = prng.random();
    var copy: [16 * 512]u8 = undefined;
    for (0..1500) |round| {
        const good = build(&.{
            .{ .name = "./etc/", .typ = '5' },
            .{ .name = "./etc/motd", .data = "Welcome\n" },
            .{ .name = "hello", .prefix = "bin" },
            .{ .name = "./bin/sh", .typ = '2', .link = "hello" },
            .{ .name = "./lib/a/b/c", .data = &@as([700]u8, @splat('z')) },
        });
        @memcpy(copy[0..good.len], good);
        var image = copy[0..good.len];
        for (0..random.uintLessThan(usize, 12) + 1) |_| {
            const header = random.uintLessThan(usize, image.len / 512) * 512;
            const at = switch (random.uintLessThan(u8, 5)) {
                0 => random.uintLessThan(usize, image.len),
                1 => header + 124 + random.uintLessThan(usize, 12),
                2 => header + random.uintLessThan(usize, 100),
                3 => header + 156, // the type
                else => header + 345 + random.uintLessThan(usize, 155),
            };
            if (at < image.len) image[at] = if (random.boolean()) '/' else random.int(u8);
        }
        if (round % 3 == 0) image = image[0..random.uintLessThan(usize, image.len + 1)];
        try expectIndexAgrees(image, random.int(u64));
    }
}

test "tar: an index of many names: found, not found, and what it costs" {
    const count = 3000;
    const buf = try testing.allocator.alloc(u8, (count + 2) * 512);
    defer testing.allocator.free(buf);
    @memset(buf, 0);
    var off: usize = 0;
    for (0..count) |i| {
        const h = buf[off..][0..512];
        _ = std.fmt.bufPrint(h[0..100], "usr/share/d{d}/file-{d}", .{ i % 40, i }) catch unreachable;
        _ = std.fmt.bufPrint(h[124..136], "{o:0>11}", .{0}) catch unreachable;
        h[156] = '0';
        @memcpy(h[257..262], "ustar");
        off += 512;
    }
    const archive = buf[0 .. off + 1024];
    var x = try tar.Index.build(testing.allocator, archive, 12345);
    defer x.deinit(testing.allocator);
    // The files, their 40 directories, "usr" and "usr/share".
    try expectEqual(count + 40 + 2, x.names.len);
    var name: [64]u8 = undefined;
    for (0..count) |i| {
        try expect(x.file(std.fmt.bufPrint(&name, "usr/share/d{d}/file-{d}", .{ i % 40, i }) catch unreachable) != null);
        try expect(x.file(std.fmt.bufPrint(&name, "usr/share/d{d}/file-{d}", .{ (i + 1) % 40, i }) catch unreachable) == null);
    }
    try expect(x.isDir("usr/share/d7") and !x.isDir("usr/share/d40"));
    var cookie: u64 = 0;
    var n: usize = 0;
    while (x.nextIn("usr/share/d3", &cookie, &name)) |_| n += 1;
    try expectEqual(count / 40, n);
    // At most 32 bytes a name, and a table of at most 16 bytes a name
    // (half full at least, a power of two).
    try expect(@sizeOf(tar.Index.Name) <= 32);
    try expect(x.slots.len * 4 <= 16 * x.names.len);
}
