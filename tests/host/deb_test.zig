//! Host tests for what `userland` reads Debian's packages with
//! (`app/deb.zig`): its list, `ar`, a `.deb` with each compression Debian
//! uses (made here by the host's `ar`, `tar`, `xz`, `zstd` and `gzip`
//! where it has them), unpacked as `userland` unpacks it, into a tree of
//! merged `/usr`; and the list's generator (`tools/userland-list`).

const std = @import("std");
const deb = @import("deb");
const untar = @import("untar");
const list_gen = @import("userland_list");
const linux = std.os.linux;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const gpa = std.testing.allocator;

const SUM = "fcd42bb5cb63f7bfc4326a92541247872206d60a192fdff65ca14eb83ed408b9";

test "the list: its archive, its packages in order, and lines that are wrong" {
    const text = "# made by tools/userland-list\n\n" ++
        "archive http://snapshot.debian.org/archive/debian/20261120T000000Z/\n" ++
        "base-files 13.8+deb13u7 88296 " ++ SUM ++ " pool/main/b/base-files/base-files_13.8+deb13u7_amd64.deb\n" ++
        "dash 0.5.12-12 98504 " ++ SUM ++ " pool/main/d/dash/dash_0.5.12-12_amd64.deb\r\n";
    var l = deb.List.init(text);
    const a = (try l.next()).?;
    try expectEqualStrings("http://snapshot.debian.org/archive/debian/20261120T000000Z/", l.archive.?);
    try expectEqualStrings("base-files", a.name);
    try expectEqualStrings("13.8+deb13u7", a.version);
    try expectEqual(@as(u64, 88296), a.size);
    try expectEqual(@as(u8, 0xfc), a.sha256[0]);
    try expectEqual(@as(u8, 0xb9), a.sha256[31]);
    try expectEqualStrings("base-files_13.8+deb13u7_amd64.deb", a.fileName());
    const b = (try l.next()).?;
    try expectEqualStrings("dash_0.5.12-12_amd64.deb", b.fileName());
    try expectEqual(@as(?deb.Package, null), try l.next());

    const wrong = [_]struct { []const u8, anyerror }{
        .{ "dash 1 2 " ++ SUM, error.BadLine }, // no path
        .{ "dash 1 big " ++ SUM ++ " pool/d.deb", error.BadLine },
        .{ "dash 1 2 abc pool/d.deb", error.BadLine },
        .{ "dash 1 2 " ++ SUM ++ " ../d.deb", error.BadPath },
        .{ "dash 1 2 " ++ SUM ++ " /pool/d.deb", error.BadPath },
        .{ "dash 1 2 " ++ SUM ++ " pool/d.tar", error.BadPath },
        .{ "dash 1 2 " ++ SUM ++ " pool/../../d.deb", error.BadPath },
        .{ "archive a\narchive b", error.BadArchive },
        .{ "dash 1 2 " ++ SUM ++ " pool/d.deb\narchive b", error.BadArchive },
    };
    for (wrong) |w| {
        var bad = deb.List.init(w[0]);
        const got = while (true) {
            _ = bad.next() catch |e| break e;
        } else unreachable;
        try expectEqual(w[1], got);
    }
}

test "a package checked: right, wrong, short, long" {
    var sum: [32]u8 = undefined;
    var want: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("abc", &want, .{});
    const p: deb.Package = .{ .name = "p", .version = "1", .size = 3, .sha256 = want, .path = "p.deb" };
    var c: deb.Check = .init(p);
    try expect(c.lengthOk(3) and c.lengthOk(null) and !c.lengthOk(4));
    try expect(c.update("ab") and c.update("c"));
    try expectEqual(deb.Check.Verdict.right, c.verdict(&sum));
    c = .init(p);
    try expect(c.update("abd"));
    try expectEqual(deb.Check.Verdict.wrong_sum, c.verdict(&sum));
    c = .init(p);
    try expect(c.update("ab"));
    try expectEqual(deb.Check.Verdict.too_short, c.verdict(&sum));
    c = .init(p);
    try expect(!c.update("abcd"));
    try expectEqual(deb.Check.Verdict.too_long, c.verdict(&sum));
}

/// An `ar` member's header and data, padded to an even length.
fn arMember(out: *std.ArrayList(u8), name: []const u8, data: []const u8) !void {
    var h: [60]u8 = @splat(' ');
    @memcpy(h[0..name.len], name);
    _ = try std.fmt.bufPrint(h[16..28], "0", .{});
    _ = try std.fmt.bufPrint(h[48..58], "{d}", .{data.len});
    h[58] = '`';
    h[59] = '\n';
    try out.appendSlice(gpa, &h);
    try out.appendSlice(gpa, data);
    if (data.len % 2 == 1) try out.append(gpa, '\n');
}

test "ar: members, odd lengths padded, GNU's slash, and damage" {
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    try a.appendSlice(gpa, "!<arch>\n");
    try arMember(&a, "debian-binary", "2.0\n");
    try arMember(&a, "control.tar.xz/", "odd");
    try arMember(&a, "data.tar", "even");
    var ar = try deb.Ar.init(a.items);
    const m1 = (try ar.next()).?;
    try expectEqualStrings("debian-binary", m1.name);
    try expectEqualStrings("2.0\n", m1.data);
    const m2 = (try ar.next()).?;
    try expectEqualStrings("control.tar.xz", m2.name);
    try expectEqualStrings("odd", m2.data);
    const m3 = (try ar.next()).?;
    try expectEqualStrings("data.tar", m3.name);
    try expectEqualStrings("even", m3.data);
    try expectEqual(@as(?deb.ArMember, null), try ar.next());

    const d = try deb.openDeb(a.items);
    try expectEqual(deb.Compression.xz, d.control_compression);
    try expectEqual(deb.Compression.none, d.data_compression);
    try expectEqualStrings("even", d.data);

    try expectError(error.NotAr, deb.Ar.init("!<arch\n"));
    var cut = try deb.Ar.init(a.items[0 .. a.items.len - 2]);
    _ = try cut.next();
    _ = try cut.next();
    try expectError(error.Truncated, cut.next());
    try expectError(error.NotDeb, deb.openDeb("!<arch>\n"));
    try expectEqual(deb.Compression.zstd, deb.compressionOf("data.tar.zst", "data").?);
    try expectEqual(deb.Compression.gzip, deb.compressionOf("data.tar.gz", "data").?);
    try expectEqual(@as(?deb.Compression, null), deb.compressionOf("data.tar.bz2", "data"));
}

test "names in a tree of merged /usr" {
    var buf: [untar.PATH_MAX + 8]u8 = undefined;
    try expectEqualStrings("usr/bin/dash", (deb.mergedName("bin/dash", &buf)).name);
    try expectEqualStrings("usr/lib64/ld-linux-x86-64.so.2", (deb.mergedName("lib64/ld-linux-x86-64.so.2", &buf)).name);
    try expectEqualStrings("usr/lib/x86_64-linux-gnu", (deb.mergedName("lib/x86_64-linux-gnu", &buf)).name);
    try expectEqualStrings("usr/bin/dash", (deb.mergedName("usr/bin/dash", &buf)).name);
    try expectEqualStrings("library/x", (deb.mergedName("library/x", &buf)).name);
    try expectEqualStrings("binary", (deb.mergedName("binary", &buf)).name);
    try expect(deb.mergedName("bin", &buf) == .skip);
    try expect(deb.mergedName("lib64", &buf) == .skip);
}

/// Run a host program in `dir`; false if the host has no such program
/// or it failed.
fn run(dir: std.Io.Dir, argv: []const []const u8) !bool {
    const r = std.process.run(gpa, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir } }) catch |e| switch (e) {
        error.FileNotFound => return false,
        else => return e,
    };
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    return r.term.success();
}

var copy_buf: [64 * 1024]u8 = undefined;

/// A `.deb` made by the host's tools with `data.tar` compressed by
/// `tool` (null: not at all), unpacked as `userland` unpacks one.
fn debWith(comptime suffix: []const u8, tool: ?[]const []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const dir = tmp.dir;
    try dir.createDirPath(io, "src/bin");
    try dir.createDirPath(io, "src/usr/share/doc/p");
    try dir.writeFile(io, .{ .sub_path = "src/bin/hello", .data = "#!/bin/sh\necho hello\n" });
    try dir.writeFile(io, .{ .sub_path = "src/usr/share/doc/p/copyright", .data = "free\n" });
    try dir.symLink(io, "hello", "src/bin/hi", .{});
    const s: i32 = @intCast(linux.openat(dir.handle, "src", .{ .DIRECTORY = true, .CLOEXEC = true }, 0));
    _ = linux.fchmodat(s, "bin/hello", 0o755);
    _ = linux.linkat(s, "bin/hello", s, "bin/hello-again", 0);
    _ = linux.close(s);
    try dir.createDirPath(io, "control");
    try dir.writeFile(io, .{ .sub_path = "control/control", .data = "Package: p\nVersion: 1\n" });
    try dir.writeFile(io, .{ .sub_path = "debian-binary", .data = "2.0\n" });
    if (!try run(dir, &.{ "tar", "--format=gnu", "--numeric-owner", "-cf", "data.tar", "-C", "src", "." })) return error.SkipZigTest;
    if (!try run(dir, &.{ "tar", "-cf", "control.tar", "-C", "control", "." })) return error.SkipZigTest;
    if (tool) |argv| {
        if (!try run(dir, argv)) return error.SkipZigTest; // the host has no such tool
    }
    if (!try run(dir, &.{ "ar", "rc", "p.deb", "debian-binary", "control.tar", "data.tar" ++ suffix })) return error.SkipZigTest;

    const bytes = try dir.readFileAlloc(io, "p.deb", gpa, .unlimited);
    defer gpa.free(bytes);
    const d = try deb.openDeb(bytes);
    try expectEqual(deb.compressionOf("data.tar" ++ suffix, "data").?, d.data_compression);

    // Decompressed into a file, and that unpacked onto a tree whose /bin
    // is a link into /usr, as `userland` does it.
    try dir.createDirPath(io, "root/usr/bin");
    try dir.symLink(io, "usr/bin", "root/bin", .{});
    const out: i32 = @intCast(linux.openat(dir.handle, "out.tar", .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600));
    defer _ = linux.close(out);
    const len = try deb.decompress(d.data_compression, d.data, out, &copy_buf);
    const plain = try dir.readFileAlloc(io, "data.tar", gpa, .unlimited);
    defer gpa.free(plain);
    try expectEqual(@as(u64, plain.len), len);

    const root: i32 = @intCast(linux.openat(dir.handle, "root", .{ .DIRECTORY = true, .CLOEXEC = true }, 0));
    defer _ = linux.close(root);
    const reader = try gpa.create(untar.Reader);
    defer gpa.destroy(reader);
    var u: untar.Unpacker = .{ .root = root, .src = out, .buf = &copy_buf, .options = .{ .owners = false, .log_fd = -1 } };
    var name_buf: [untar.PATH_MAX + 8]u8 = undefined;
    var link_buf: [untar.PATH_MAX + 8]u8 = undefined;
    for ([_]bool{ false, true }) |second| {
        reader.* = .{ .fd = out };
        while (try reader.next()) |m| {
            var r = m;
            switch (deb.mergedName(m.name, &name_buf)) {
                .skip => continue,
                .name => |n| r.name = n,
            }
            if (m.kind == .hard_link) r.link = deb.mergedName(m.link, &link_buf).name;
            if (second) u.finishDirectory(r) else u.member(r);
        }
    }
    try expectEqual(@as(u64, 0), u.counts.problems);
    var buf: [64]u8 = undefined;
    try expectEqualStrings("#!/bin/sh\necho hello\n", try dir.readFile(io, "root/usr/bin/hello", &buf));
    try expectEqualStrings("free\n", try dir.readFile(io, "root/usr/share/doc/p/copyright", &buf));
    const n = linux.readlinkat(root, "usr/bin/hi", &buf, buf.len);
    try expectEqualStrings("hello", buf[0..n]);
    // The link of merged /usr is still the link.
    const l = linux.readlinkat(root, "bin", &buf, buf.len);
    try expectEqualStrings("usr/bin", buf[0..l]);
    var st: linux.Statx = undefined;
    _ = linux.statx(root, "usr/bin/hello-again", linux.AT.SYMLINK_NOFOLLOW, .{ .NLINK = true, .MODE = true }, &st);
    try expectEqual(@as(u32, 2), st.nlink);
    try expectEqual(@as(u16, 0o755), st.mode & 0o7777);
}

test ".deb with data.tar.xz" {
    try debWith(".xz", &.{ "xz", "-6", "-k", "data.tar" });
}

test ".deb with data.tar.zst" {
    try debWith(".zst", &.{ "zstd", "-q", "-19", "data.tar" });
}

test ".deb with data.tar.gz" {
    try debWith(".gz", &.{ "gzip", "-9", "-k", "data.tar" });
}

test ".deb with data.tar uncompressed" {
    try debWith("", null);
}

test "a damaged data.tar.xz is refused" {
    var bytes: [64]u8 = @splat(0);
    @memcpy(bytes[0..6], "\xFD7zXZ\x00");
    var fds: [2]i32 = undefined;
    _ = linux.pipe2(&fds, .{ .CLOEXEC = true });
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    try expectError(error.Corrupt, deb.decompress(.xz, &bytes, fds[1], &copy_buf));
    try expectError(error.Corrupt, deb.decompress(.zstd, "not zstd at all", fds[1], &copy_buf));
    try expectError(error.Corrupt, deb.decompress(.gzip, "not gzip at all", fds[1], &copy_buf));
}

test "the list made from a Packages index, in the order of the names" {
    const index =
        \\Package: dash
        \\Version: 0.5.12-11
        \\Filename: pool/main/d/dash/dash_0.5.12-11_amd64.deb
        \\Size: 1
        \\SHA256:
    ++ SUM ++ "\n" ++
        \\
        \\Package: dash
        \\Version: 0.5.12-12
        \\Description: POSIX shell
        \\ with a second line: Size: 999
        \\Filename: pool/main/d/dash/dash_0.5.12-12_amd64.deb
        \\Size: 98504
        \\SHA256:
    ++ SUM ++ "\n" ++
        \\
        \\Package: base-files
        \\Version: 13.8
        \\Filename: pool/main/b/base-files/base-files_13.8_amd64.deb
        \\Size: 88296
        \\SHA256:
    ++ SUM ++ "\n";
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var missing: std.ArrayList([]const u8) = .empty;
    defer missing.deinit(gpa);
    try list_gen.write(&out.writer, "http://a/debian", &.{"a stand-in"}, index, "# names\ndash 0.5.12-12\nbase-files 13.8\n", &missing, gpa);
    const want = "# a stand-in\narchive http://a/debian/\n" ++
        "dash 0.5.12-12 98504 " ++ SUM ++ " pool/main/d/dash/dash_0.5.12-12_amd64.deb\n" ++
        "base-files 13.8 88296 " ++ SUM ++ " pool/main/b/base-files/base-files_13.8_amd64.deb\n";
    try expectEqualStrings(want, out.written());
    // And what is made reads back.
    var l = deb.List.init(out.written());
    try expectEqualStrings("dash", (try l.next()).?.name);

    var out2: std.Io.Writer.Allocating = .init(gpa);
    defer out2.deinit();
    try expectError(error.Missing, list_gen.write(&out2.writer, "http://a/", &.{}, index, "dash 9\nbase-files 13.8\nnone 1\n", &missing, gpa));
    try expectEqual(@as(usize, 2), missing.items.len);
    try expectEqualStrings("none", missing.items[1]);
    try expectEqual(@as(usize, 0), out2.written().len);
}

test "the list in the image: the pinned seed's packages, each at its version, in its order" {
    var names = std.mem.splitScalar(u8, @embedFile("seed_packages"), '\n');
    var l = deb.List.init(@embedFile("debian_list"));
    var packages: usize = 0;
    var bytes: u64 = 0;
    while (names.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const name = words.next().?;
        const version = words.next().?;
        const p = (try l.next()) orelse return error.TestExpectedEqual;
        try expectEqualStrings(name, p.name);
        try expectEqualStrings(version, p.version);
        // The file is the package's own: `<name>_<version without its
        // epoch>_<architecture>.deb`, in the archive's `main`.
        try expect(std.mem.startsWith(u8, p.fileName(), name));
        try expectEqual(@as(u8, '_'), p.fileName()[name.len]);
        try expect(std.mem.startsWith(u8, p.path, "pool/main/"));
        try expect(p.size != 0);
        packages += 1;
        bytes += p.size;
    }
    try expectEqual(@as(?deb.Package, null), try l.next());
    try expect(std.mem.startsWith(u8, l.archive.?, "http://snapshot.debian.org/archive/debian/"));
    // A seed is pinned (apt and what it needs: 69 packages, 29 MiB of
    // them, 2026-12-09), and the whole is what a prompt can be asked
    // to fetch.
    try expect(packages >= 60);
    try expect(bytes < 64 << 20);
}
