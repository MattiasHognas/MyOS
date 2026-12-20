//! Host tests for what `userland` reads Debian's packages with
//! (`app/deb.zig`): its list, `ar`, a `.deb` with each compression Debian
//! uses (made here by the host's `ar`, `tar`, `xz`, `zstd` and `gzip`
//! where it has them), unpacked as `userland` unpacks it, into a tree of
//! merged `/usr`; and the list's generator (`tools/userland-list`).

const std = @import("std");
const deb = @import("deb");
const untar = @import("untar");
const list_gen = @import("userland_list");
const seed_debs = @import("seed_debs");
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
    const len = try deb.decompress(d.data_compression, d.data, out, &copy_buf, deb.DATA_MAX);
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
    try expectError(error.Corrupt, deb.decompress(.xz, &bytes, fds[1], &copy_buf, deb.DATA_MAX));
    try expectError(error.Corrupt, deb.decompress(.zstd, "not zstd at all", fds[1], &copy_buf, deb.DATA_MAX));
    try expectError(error.Corrupt, deb.decompress(.gzip, "not gzip at all", fds[1], &copy_buf, deb.DATA_MAX));
}

test "a data.tar that decompresses to more than the most it may is refused" {
    var fds: [2]i32 = undefined;
    _ = linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true });
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    // Uncompressed: its length is what it is.
    try expectError(error.TooLarge, deb.decompress(.none, "0123456789", fds[1], &copy_buf, 9));
    // gzip of 3000 bytes in one stored block, which may come to 1000.
    var plain: [3000]u8 = @splat('a');
    var gz: std.ArrayList(u8) = .empty;
    defer gz.deinit(gpa);
    try gz.appendSlice(gpa, &.{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3 });
    try gz.append(gpa, 1); // the last block, stored
    var lens: [4]u8 = undefined;
    std.mem.writeInt(u16, lens[0..2], plain.len, .little);
    std.mem.writeInt(u16, lens[2..4], ~@as(u16, plain.len), .little);
    try gz.appendSlice(gpa, &lens);
    try gz.appendSlice(gpa, &plain);
    var tail: [8]u8 = undefined;
    std.mem.writeInt(u32, tail[0..4], std.hash.Crc32.hash(&plain), .little);
    std.mem.writeInt(u32, tail[4..8], plain.len, .little);
    try gz.appendSlice(gpa, &tail);
    try expectError(error.TooLarge, deb.decompress(.gzip, gz.items, fds[1], &copy_buf, 1000));
    // And taken whole where it may be that long.
    var drained: [4096]u8 = undefined;
    while (linux.errno(linux.read(fds[0], &drained, drained.len)) == .SUCCESS) {}
    try expectEqual(@as(u64, plain.len), try deb.decompress(.gzip, gz.items, fds[1], &copy_buf, plain.len));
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

    // A list held against the index (`userland-list --check`): what it
    // made is the index's; a size, a checksum or a path changed is found;
    // a package the index has not at its version is not covered.
    var wrong: std.ArrayList([]const u8) = .empty;
    defer wrong.deinit(gpa);
    var c = try list_gen.check(gpa, index, out.written(), &wrong);
    try expectEqual(@as(usize, 2), c.packages);
    try expectEqual(@as(usize, 2), c.covered);
    try expectEqual(@as(usize, 0), wrong.items.len);
    const OTHER = "0" ++ SUM[1..];
    const changed = "archive http://a/debian/\n" ++
        "dash 0.5.12-12 98505 " ++ SUM ++ " pool/main/d/dash/dash_0.5.12-12_amd64.deb\n" ++
        "base-files 13.8 88296 " ++ OTHER ++ " pool/main/b/base-files/base-files_13.8_amd64.deb\n" ++
        "dash 0.5.12-11 1 " ++ SUM ++ " pool/main/d/dash/other.deb\n" ++
        "zsh 5.9 1 " ++ SUM ++ " pool/main/z/zsh/zsh_5.9_amd64.deb\n";
    c = try list_gen.check(gpa, index, changed, &wrong);
    try expectEqual(@as(usize, 4), c.packages);
    try expectEqual(@as(usize, 3), c.covered);
    try expectEqual(@as(usize, 3), wrong.items.len);
    try expectEqualStrings("dash", wrong.items[0]);
    try expectEqualStrings("base-files", wrong.items[1]);
    try expectEqualStrings("dash", wrong.items[2]);
}

test "what packages need beyond those installed: dependencies, alternatives, what is provided" {
    const index =
        \\Package: curl
        \\Version: 8.14
        \\Depends: libc6 (>= 2.34), libcurl4t64 (= 8.14), zlib1g (>= 1:1.1.4)
        \\Recommends: bash-completion
        \\
        \\Package: libcurl4t64
        \\Version: 8.14
        \\Provides: libcurl4 (= 8.14)
        \\Depends: libc6 (>= 2.38), libnghttp2-14
        \\Description: a library
        \\ Depends: not-a-field
        \\
        \\Package: libnghttp2-14
        \\Version: 1.64
        \\
        \\Package: bash-completion
        \\Version: 2
        \\
        \\Package: libc6
        \\Version: 2.41
        \\
        \\Package: zlib1g
        \\Version: 1.3
        \\
        \\Package: debconf
        \\Version: 1.5
        \\Provides: debconf-2.0
        \\
        \\Package: cdebconf
        \\Version: 0.2
        \\Provides: debconf-2.0
        \\
        \\Package: ca-certificates
        \\Version: 2025
        \\Depends: openssl (>= 1.1.1), debconf (>= 0.5) | debconf-2.0
        \\
        \\Package: openssl
        \\Version: 3.5
        \\Pre-Depends: openssl-provider-legacy
        \\
        \\Package: openssl-provider-legacy
        \\Version: 3.5
        \\
        \\Package: man-db
        \\Version: 2.13
        \\Depends: bsdextrautils | bsdmainutils (<< 12.1.1~), pager-or-so, python3:any
        \\
        \\Package: bsdmainutils
        \\Version: 12
        \\
        \\Package: bsdextrautils
        \\Version: 2.41
        \\
        \\Package: less
        \\Version: 668
        \\Provides: pager-or-so
        \\
        \\Package: more
        \\Version: 1
        \\Provides: pager-or-so
        \\
        \\Package: python3
        \\Version: 3.13
        \\
        \\Package: broken
        \\Version: 1
        \\Depends: nowhere (>= 2)
    ;
    var missing: std.ArrayList([]const u8) = .empty;
    defer missing.deinit(gpa);
    // Recommends is not followed; what is installed is not listed, nor
    // asked for again through another package.
    const a = try list_gen.needed(gpa, index, "# installed\nlibc6 2.41\nzlib1g 1.3\n", "curl", &missing);
    defer gpa.free(a);
    try expectEqualStrings("curl 8.14\nlibcurl4t64 8.14\nlibnghttp2-14 1.64\n", a);
    // An alternative provided by what is installed settles it (debconf
    // stands for debconf-2.0 here); Pre-Depends is followed.
    const b = try list_gen.needed(gpa, index, "cdebconf 0.2\n", "ca-certificates", &missing);
    defer gpa.free(b);
    try expectEqualStrings("ca-certificates 2025\nopenssl 3.5\nopenssl-provider-legacy 3.5\n", b);
    // With nothing there: the first alternative the index has by name;
    // a name only provided, by the first package that provides it; an
    // architecture after the name (`:any`) is not part of it. Several
    // wanted, on lines or after blanks, each once.
    const c = try list_gen.needed(gpa, index, "", "man-db\nca-certificates man-db", &missing);
    defer gpa.free(c);
    try expectEqualStrings("bsdextrautils 2.41\nca-certificates 2025\ndebconf 1.5\nless 668\nman-db 2.13\nopenssl 3.5\nopenssl-provider-legacy 3.5\npython3 3.13\n", c);
    // A package wanted that is installed: nothing.
    const d = try list_gen.needed(gpa, index, "curl 8.14\n", "curl", &missing);
    defer gpa.free(d);
    try expectEqualStrings("", d);
    try expectEqual(@as(usize, 0), missing.items.len);
    // What nothing has or provides is named, and nothing is returned.
    try expectError(error.Missing, list_gen.needed(gpa, index, "", "broken unknown", &missing));
    try expectEqual(@as(usize, 2), missing.items.len);
    try expectEqualStrings("unknown", missing.items[0]);
    try expectEqualStrings("nowhere", missing.items[1]);

    // And the lines are what the list is written from.
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    missing.clearRetainingCapacity();
    try expectError(error.BadStanza, list_gen.write(&out.writer, "http://a/", &.{}, index, a, &missing, gpa));
}

test "the archive apt is served in CI: its list holds what its names need beyond the seed" {
    // tools/archive/packages.list is made from the snapshot's index by
    // `userland-list --needed-by tools/archive/names.txt`; the index is
    // not here to make it again, so this holds it to what can be seen:
    // every name asked for is in it, nothing of the seed's is, it is in
    // name order, and it comes from the seed's own snapshot.
    var l = deb.List.init(@embedFile("archive_list"));
    var listed: std.StringHashMapUnmanaged(void) = .empty;
    defer listed.deinit(gpa);
    var last: []const u8 = "";
    var bytes: u64 = 0;
    while (try l.next()) |p| {
        try expect(std.mem.order(u8, last, p.name) == .lt);
        last = p.name;
        try listed.put(gpa, p.name, {});
        try expect(std.mem.startsWith(u8, p.path, "pool/main/"));
        bytes += p.size;
    }
    var image = deb.List.init(@embedFile("debian_list"));
    while (try image.next()) |p| try expect(!listed.contains(p.name));
    try expectEqualStrings(image.archive.?, l.archive.?);
    var names = std.mem.splitScalar(u8, @embedFile("archive_names"), '\n');
    var asked: usize = 0;
    while (names.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        try expect(listed.contains(line));
        asked += 1;
    }
    try expect(asked != 0 and listed.count() >= asked);
    // (126 MiB with the first desktop's packages and Mesa's CPU renderers
    // for clients: CI keeps and restores it.)
    try expect(bytes < 160 << 20);
}

test "the archive's newer versions: each a package of the seed's, at another version, of a later snapshot" {
    // tools/archive/updates.list, made from the index of a later
    // snapshot of trixie by `userland-list` with the names and versions
    // of tools/archive/updates.txt: the same packages in the same
    // order, each one the seed has at another version, from a snapshot
    // of the same archive later than the seed's, and none of them
    // also in the packages the archive has for apt to install.
    var l = deb.List.init(@embedFile("archive_updates"));
    var names = std.mem.splitScalar(u8, @embedFile("archive_updates_names"), '\n');
    const image = @embedFile("debian_list");
    const archive = @embedFile("archive_list");
    var n: usize = 0;
    while (names.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const name = words.next().?;
        const version = words.next().?;
        const p = (try l.next()) orelse return error.TestExpectedEqual;
        try expectEqualStrings(name, p.name);
        try expectEqualStrings(version, p.version);
        try expect(std.mem.startsWith(u8, p.path, "pool/main/"));
        try expect(std.mem.endsWith(u8, p.fileName(), "_amd64.deb") or std.mem.endsWith(u8, p.fileName(), "_all.deb"));
        const seed_one = deb.find(image, name) orelse return error.TestExpectedEqual;
        try expect(!std.mem.eql(u8, seed_one.version, p.version));
        try expectEqual(@as(?deb.Package, null), deb.find(archive, name));
        n += 1;
    }
    try expectEqual(@as(?deb.Package, null), try l.next());
    try expect(n != 0);
    var seed_list = deb.List.init(image);
    _ = try seed_list.next();
    const seed_at = seed_list.archive.?;
    const later_at = l.archive.?;
    const snapshots = "http://snapshot.debian.org/archive/debian/";
    try expect(std.mem.startsWith(u8, seed_at, snapshots));
    try expect(std.mem.startsWith(u8, later_at, snapshots));
    try expectEqual(seed_at.len, later_at.len);
    try expect(std.mem.order(u8, later_at, seed_at) == .gt);
}

test "the archive's backports: every Mesa package it has, once more at one newer version from trixie-backports" {
    // tools/archive/backports.list, made from the index of
    // trixie-backports at a snapshot later than the seed's by
    // `userland-list` with the names and versions of
    // tools/archive/backports.txt: the same packages in the same order,
    // all of one version, a backport to trixie (`~bpo13+`), each one
    // the archive has for apt at another version and none of them the
    // seed's. And every package of Mesa's in the archive is among them:
    // Mesa's packages depend on each other at exactly their own
    // version, so one left at trixie's could not be installed beside
    // the others.
    var l = deb.List.init(@embedFile("archive_backports"));
    var names = std.mem.splitScalar(u8, @embedFile("archive_backports_names"), '\n');
    const image = @embedFile("debian_list");
    const archive = @embedFile("archive_list");
    var n: usize = 0;
    var mesa_version: []const u8 = "";
    while (names.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const name = words.next().?;
        const version = words.next().?;
        const p = (try l.next()) orelse return error.TestExpectedEqual;
        try expectEqualStrings(name, p.name);
        try expectEqualStrings(version, p.version);
        try expect(std.mem.startsWith(u8, p.path, "pool/main/m/mesa/"));
        try expect(std.mem.endsWith(u8, p.fileName(), "_amd64.deb"));
        try expect(std.mem.indexOf(u8, p.version, "~bpo13+") != null);
        if (n == 0) mesa_version = p.version;
        try expectEqualStrings(mesa_version, p.version);
        const in_archive = deb.find(archive, name) orelse return error.TestExpectedEqual;
        try expect(!std.mem.eql(u8, in_archive.version, p.version));
        try expectEqual(@as(?deb.Package, null), deb.find(image, name));
        n += 1;
    }
    try expectEqual(@as(?deb.Package, null), try l.next());
    try expect(n != 0);
    var all = deb.List.init(archive);
    while (try all.next()) |p| {
        if (!std.mem.startsWith(u8, p.path, "pool/main/m/mesa/")) continue;
        try expect(deb.find(@embedFile("archive_backports"), p.name) != null);
    }
    const snapshots = "http://snapshot.debian.org/archive/debian/";
    const backports_at = l.archive.?;
    try expect(std.mem.startsWith(u8, backports_at, snapshots));
    try expectEqual(all.archive.?.len, backports_at.len);
    try expect(std.mem.order(u8, backports_at, all.archive.?) == .gt);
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

test "what dpkg is given in the tree: the first packages, its own entry, apt's sources" {
    // debootstrap's order, and every one of them in the image's list.
    try expectEqualStrings("base-passwd", deb.CORE[0]);
    try expectEqualStrings("base-files", deb.CORE[1]);
    try expectEqualStrings("dpkg", deb.CORE[2]);
    try expectEqualStrings("libc6", deb.CORE[3]);
    const list = @embedFile("debian_list");
    for (deb.CORE) |name| try expectEqualStrings(name, deb.find(list, name).?.name);
    try expectEqual(@as(?deb.Package, null), deb.find(list, "dpk"));
    try expectEqual(@as(?deb.Package, null), deb.find(list, "archive"));

    var buf: [1024]u8 = undefined;
    try expectEqualStrings(
        "Package: dpkg\nVersion: 1.22.22\nMaintainer: unknown\nStatus: install ok installed\n\n",
        try deb.feignedStatus(&buf, "1.22.22"),
    );
    try expectError(error.NoSpaceLeft, deb.feignedStatus(buf[0..16], "1.22.22"));

    // The archive of the list first and alone in force, with or without
    // its last slash; Debian's own as comments.
    for ([_][]const u8{ "http://snapshot.debian.org/archive/debian/20261120T000000Z/", "http://snapshot.debian.org/archive/debian/20261120T000000Z" }) |archive| {
        const text = try deb.sourcesList(&buf, archive);
        var lines = std.mem.splitScalar(u8, text, '\n');
        var in_force: usize = 0;
        var offered: usize = 0;
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "deb ")) {
                in_force += 1;
                try expectEqualStrings("deb http://snapshot.debian.org/archive/debian/20261120T000000Z trixie main", line);
            } else if (std.mem.startsWith(u8, line, "# deb http://deb.debian.org/")) {
                offered += 1;
            } else try expect(line.len == 0 or line[0] == '#');
        }
        try expectEqual(@as(usize, 1), in_force);
        try expectEqual(@as(usize, 3), offered);
        try expect(text[text.len - 1] == '\n');
    }
    try expectError(error.NoSpaceLeft, deb.sourcesList(buf[0..64], "http://a/"));
}

test "what dpkg says: a line for each package unpacked and set up, the rest not" {
    const unpacked = deb.progress("Unpacking libc6:amd64 (2.41-12+deb13u4) ...").?;
    try expect(unpacked.kind == .unpacking);
    try expectEqualStrings("libc6:amd64 (2.41-12+deb13u4)", unpacked.what);
    // Over an older one: the new version is the one named.
    const over = deb.progress("Unpacking libc6:amd64 (2.41-12+deb13u5) over (2.41-12+deb13u4) ...").?;
    try expect(over.kind == .unpacking);
    try expectEqualStrings("libc6:amd64 (2.41-12+deb13u5)", over.what);
    const set_up = deb.progress("Setting up base-files (13.8+deb13u7) ...").?;
    try expect(set_up.kind == .setting_up);
    try expectEqualStrings("base-files (13.8+deb13u7)", set_up.what);
    // No version: up to dpkg's dots.
    try expectEqualStrings("odd", deb.progress("Setting up odd ...").?.what);
    // dpkg's other lines, its warnings and a script's own are not.
    for ([_][]const u8{
        "Preparing to unpack .../libc6_2.41-12+deb13u4_amd64.deb ...",
        "Selecting previously unselected package base-files.",
        "dpkg: warning: 'ldconfig' not found in PATH or not executable",
        "(Reading database ... 1234 files and directories currently installed.)",
        "Processing triggers for libc-bin (2.41-12+deb13u4) ...",
        "  Setting up an indented line of a script's",
        "Setting up ",
        "",
    }) |line| try expect(deb.progress(line) == null);
}

test "what a failure shows of what a program said: its last lines" {
    try expectEqualStrings("c\nd", deb.lastLines("a\nb\nc\nd\n", 2, false));
    try expectEqualStrings("a\nb\nc\nd", deb.lastLines("a\nb\nc\nd", 10, false));
    try expectEqualStrings("d", deb.lastLines("a\nb\nc\nd\n\n", 1, false));
    try expectEqualStrings("", deb.lastLines("", 5, false));
    try expectEqualStrings("", deb.lastLines("\n\n", 5, false));
    // The end of something longer: its first line may be the end of a
    // line, and is left out when it would be shown...
    try expectEqualStrings("b\nc", deb.lastLines("of-a-line\nb\nc\n", 5, true));
    // ...but not when the rest has fewer lines than asked for.
    try expectEqualStrings("b\nc", deb.lastLines("a\nb\nc\n", 2, true));
    try expectEqualStrings("only", deb.lastLines("only\n", 3, true));
}

/// The names of a tar archive's members (`bytes`, decompressed into a
/// file of `dir`), each followed by a newline.
fn memberNames(dir: std.Io.Dir, c: deb.Compression, bytes: []const u8, out: *std.ArrayList(u8)) !void {
    const fd: i32 = @intCast(linux.openat(dir.handle, "members.tar", .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600));
    defer _ = linux.close(fd);
    _ = try deb.decompress(c, bytes, fd, &copy_buf, deb.DATA_MAX);
    const reader = try gpa.create(untar.Reader);
    defer gpa.destroy(reader);
    reader.* = .{ .fd = fd };
    while (try reader.next()) |m| {
        try out.print(gpa, "{s}{s} {o}\n", .{ m.name, if (m.kind == .directory) "/" else "", m.mode });
    }
}

test "the seed's packages made into .deb files again" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const dir = tmp.dir;
    // A tree as a seed is one: installed, with dpkg's database. `p` has
    // a script, a configuration file, a file below /bin by its list (the
    // tree has it below /usr) and a manual page the tree was made
    // without; `p-more` is another package whose name begins the same;
    // `gone` was removed.
    try dir.createDirPath(io, "src/usr/bin");
    try dir.createDirPath(io, "src/usr/share/p");
    try dir.createDirPath(io, "src/etc");
    try dir.createDirPath(io, "src/var/lib/dpkg/info");
    try dir.symLink(io, "usr/bin", "src/bin", .{});
    try dir.writeFile(io, .{ .sub_path = "src/usr/bin/p", .data = "#!/bin/sh\necho p\n" });
    try dir.writeFile(io, .{ .sub_path = "src/usr/share/p/data", .data = "data\n" });
    try dir.writeFile(io, .{ .sub_path = "src/usr/share/p/more", .data = "more\n" });
    try dir.writeFile(io, .{ .sub_path = "src/etc/p.conf", .data = "changed=yes\n" });
    try dir.writeFile(io, .{ .sub_path = "src/etc/passwd", .data = "root:x:0:0::/root:/bin/sh\n" });
    try dir.writeFile(io, .{ .sub_path = "src/var/lib/dpkg/status", .data = "Package: gone\nStatus: deinstall ok config-files\nArchitecture: all\nVersion: 3\n\n" ++
        "Package: p\nStatus: install ok installed\nPriority: required\nArchitecture: amd64\nVersion: 1:2.0-1\n" ++
        "Depends: libc6 (>= 2.38)\nConffiles:\n /etc/p.conf 0123456789abcdef0123456789abcdef\nDescription: a package\n of two lines\n\n" ++
        "Package: p-more\nStatus: install ok installed\nArchitecture: all\nVersion: 2.0\nConfig-Version: 2.0\nDescription: more\n" });
    try dir.writeFile(io, .{ .sub_path = "src/var/lib/dpkg/info/p:amd64.list", .data = "/.\n/usr\n/usr/bin\n/bin/p\n/usr/share\n/usr/share/p\n/usr/share/p/data\n/usr/share/man/man1/p.1.gz\n/etc\n/etc/p.conf\n" });
    try dir.writeFile(io, .{ .sub_path = "src/var/lib/dpkg/info/p:amd64.postinst", .data = "#!/bin/sh\nexit 0\n" });
    try dir.writeFile(io, .{ .sub_path = "src/var/lib/dpkg/info/p:amd64.conffiles", .data = "/etc/p.conf\n" });
    try dir.writeFile(io, .{ .sub_path = "src/var/lib/dpkg/info/p-more.list", .data = "/.\n/usr\n/usr/share\n/usr/share/p\n/usr/share/p/more\n" });
    try dir.writeFile(io, .{ .sub_path = "src/var/lib/dpkg/info/p-more.md5sums", .data = "0  usr/share/p/more\n" });
    const s: i32 = @intCast(linux.openat(dir.handle, "src", .{ .DIRECTORY = true, .CLOEXEC = true }, 0));
    _ = linux.fchmodat(s, "usr/bin/p", 0o755);
    _ = linux.fchmodat(s, "var/lib/dpkg/info/p:amd64.postinst", 0o755);
    _ = linux.fchmodat(s, "etc/p.conf", 0o600);
    _ = linux.close(s);
    if (!try run(dir, &.{ "tar", "--format=pax", "--numeric-owner", "-cf", "seed.tar", "-C", "src", "." })) return error.SkipZigTest;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tar = try dir.readFileAlloc(io, "seed.tar", arena, .unlimited);
    const seed = try seed_debs.readSeed(arena, tar);
    try expect(seed.find("usr/bin/p") != null);
    try expect(seed.find("") != null);
    const packages = try seed_debs.packages(arena, try seed_debs.statusOf(&seed));
    try expectEqual(@as(usize, 2), packages.len);
    try expectEqualStrings("p", packages[0].name);
    try expectEqualStrings("p_2.0-1_amd64.deb", try packages[0].fileName(arena));
    try expectEqualStrings("p-more_2.0_all.deb", try packages[1].fileName(arena));
    try expectEqualStrings(
        "Package: p\nPriority: required\nArchitecture: amd64\nVersion: 1:2.0-1\nDepends: libc6 (>= 2.38)\nDescription: a package\n of two lines\n",
        try seed_debs.control(arena, packages[0].paragraph),
    );
    try expectEqualStrings("Package: p-more\nArchitecture: all\nVersion: 2.0\nDescription: more\n", try seed_debs.control(arena, packages[1].paragraph));

    // Each is a .deb `userland` reads, with the package's own files as
    // the tree has them and nothing of another's.
    var left_out: usize = 0;
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    const p = try deb.openDeb(try seed_debs.makeDeb(arena, &seed, packages[0], &left_out));
    try expectEqual(@as(usize, 1), left_out); // the manual page
    try expectEqual(deb.Compression.gzip, p.data_compression);
    try memberNames(dir, p.control_compression, p.control, &names);
    // (the files of info/ in the order the tree's archive has them)
    try expect(std.mem.startsWith(u8, names.items, "/ 755\ncontrol 644\n"));
    try expect(std.mem.indexOf(u8, names.items, "\nconffiles 644\n") != null);
    try expect(std.mem.indexOf(u8, names.items, "\npostinst 755\n") != null);
    try expectEqual(@as(usize, 4), std.mem.count(u8, names.items, "\n"));
    names.clearRetainingCapacity();
    try memberNames(dir, p.data_compression, p.data, &names);
    try expect(std.mem.indexOf(u8, names.items, "usr/bin/p 755\n") != null);
    try expect(std.mem.indexOf(u8, names.items, "etc/p.conf 600\n") != null);
    try expect(std.mem.indexOf(u8, names.items, "usr/share/p/data 644\n") != null);
    try expect(std.mem.indexOf(u8, names.items, "usr/share/p/ ") != null);
    try expect(std.mem.indexOf(u8, names.items, "more") == null);
    try expect(std.mem.indexOf(u8, names.items, "passwd") == null);
    try expect(std.mem.indexOf(u8, names.items, "dpkg") == null);
    try expect(std.mem.indexOf(u8, names.items, "bin 7") == null); // the link of merged /usr

    names.clearRetainingCapacity();
    const more = try deb.openDeb(try seed_debs.makeDeb(arena, &seed, packages[1], &left_out));
    try memberNames(dir, more.control_compression, more.control, &names);
    try expectEqualStrings("/ 755\ncontrol 644\nmd5sums 644\n", names.items);
    names.clearRetainingCapacity();
    try memberNames(dir, more.data_compression, more.data, &names);
    try expect(std.mem.indexOf(u8, names.items, "usr/share/p/more 644\n") != null);
    try expect(std.mem.indexOf(u8, names.items, "data") == null);

    // A tree without dpkg's database is no seed.
    try dir.deleteFile(io, "src/var/lib/dpkg/status");
    if (!try run(dir, &.{ "tar", "-cf", "plain.tar", "-C", "src", "." })) return error.SkipZigTest;
    const plain = try seed_debs.readSeed(arena, try dir.readFileAlloc(io, "plain.tar", arena, .unlimited));
    try expectError(error.NoStatus, seed_debs.statusOf(&plain));
    try expectError(error.BadTar, seed_debs.readSeed(arena, tar[0 .. tar.len / 2 + 100]));
}
