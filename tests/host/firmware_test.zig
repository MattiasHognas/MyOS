//! Host tests for `firmware`'s table and fetches (`app/firmware.zig`):
//! the table built into the program and its pins, the lines a table
//! refuses, which devices a package is for, the addresses of its sources,
//! and files fetched into a directory of the test's by a fetcher that
//! answers as the test says: a file kept where it is right, the next
//! source tried where one fails, a wrong SHA-256 refused with nothing
//! left, and a file in place only once it is whole and right. A fetch
//! over TLS from a server is the QEMU scenario `userland`'s.

const std = @import("std");
const fw = @import("firmware");
const http = @import("http_get");
const linux = std.os.linux;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const BUILT_IN = @embedFile("firmware_list");

fn sha(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

fn hex(bytes: []const u8) [64]u8 {
    return std.fmt.bytesToHex(sha(bytes), .lower);
}

test "the built-in table: NVIDIA's GSP firmware for the RTX 5070 Ti, pinned, with its licence" {
    var t: fw.Table = .{};
    try fw.parse(BUILT_IN, &t);
    try expectEqualStrings("c46910a4cbd8332ac45205424c5383dfbcb99ac5", t.commit);
    try expectEqual(@as(usize, 2), t.n_sources);
    try expect(std.mem.startsWith(u8, t.sources[0], "https://git.kernel.org/"));
    try expect(std.mem.startsWith(u8, t.sources[1], "https://gitlab.com/kernel-firmware/linux-firmware/"));
    try expectEqual(@as(usize, 1), t.n_packages);
    const p = t.packages[0];
    try expect(t.wanted(p, &.{.{ .vendor = 0x10de, .device = 0x2c05, .class = 3 }}));
    try expect(!t.wanted(p, &.{ .{ .vendor = 0x10de, .device = 0x22e9 }, .{ .vendor = 0x8086, .device = 0x2c05 } }));
    const files = t.filesOf(p);
    try expectEqual(@as(usize, 4), files.len);
    const want = [_]struct { []const u8, []const u8, []const u8, bool }{
        .{ "nvidia/gb202/gsp/fmc-570.144.bin", "nvidia/gb202/gsp/fmc-570.144.bin", "cb59a35c1d4bd1274d7267fd10243c29f843ff41c851b9cbd59f5af2ddd7fece", false },
        .{ "nvidia/gb202/gsp/bootloader-570.144.bin", "nvidia/gb202/gsp/bootloader-570.144.bin", "d40b48e431d1707dc77af3605db358ed7a32ebfc2830eb74de2eddb4d3025071", false },
        .{ "nvidia/ga102/gsp/gsp-570.144.bin", "nvidia/gb202/gsp/gsp-570.144.bin", "a8c3ebeed280323aedb51c061f321e73379cce7a9ae643a33dd03915df027f7f", false },
        .{ "LICENSES/LICENCE.nvidia", "nvidia/LICENCE.nvidia", "bc5225a57f49c5249dcf238e4ae6437811677a2a8a7f579c3d839e058653ee44", true },
    };
    for (files, want) |f, w| {
        try expectEqualStrings(w[0], f.path);
        try expectEqualStrings(w[1], f.dest);
        try expectEqualStrings(w[2], &std.fmt.bytesToHex(f.sha256, .lower));
        try expectEqual(w[3], f.licence);
    }
    // The addresses, as git.kernel.org and GitLab serve a file at a commit.
    var buf: [http.URL_MAX]u8 = undefined;
    try expectEqualStrings("https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/nvidia/ga102/gsp/gsp-570.144.bin?id=c46910a4cbd8332ac45205424c5383dfbcb99ac5", try fw.urlOf(&buf, t.sources[0], t.commit, files[2].path));
    try expectEqualStrings("https://gitlab.com/kernel-firmware/linux-firmware/-/raw/c46910a4cbd8332ac45205424c5383dfbcb99ac5/LICENSES/LICENCE.nvidia", try fw.urlOf(&buf, t.sources[1], t.commit, files[3].path));
}

const HEAD = "commit 0123456789abcdef\nsource https://example.test/{commit}/{path}\n";
const SUM = "0000000000000000000000000000000000000000000000000000000000000000";

fn refused(text: []const u8) !usize {
    var t: fw.Table = .{};
    if (fw.parse(text, &t)) |_| return error.TestUnexpectedResult else |_| {}
    return t.bad_line;
}

test "lines a table refuses, and the line said" {
    // A destination or path that leaves the directory, or is absolute.
    try expectEqual(@as(usize, 4), try refused(HEAD ++ "package p\nfile a ../etc/passwd " ++ SUM ++ "\nmatch 10de:*\n"));
    try expectEqual(@as(usize, 4), try refused(HEAD ++ "package p\nfile a /etc/passwd " ++ SUM ++ "\n"));
    try expectEqual(@as(usize, 4), try refused(HEAD ++ "package p\nfile a/./b c " ++ SUM ++ "\n"));
    try expectEqual(@as(usize, 4), try refused(HEAD ++ "package p\nfile a b//c " ++ SUM ++ "\n"));
    // A SHA-256 that is not one, a match that is not one, a word too many.
    try expectEqual(@as(usize, 4), try refused(HEAD ++ "package p\nfile a b 1234\n"));
    try expectEqual(@as(usize, 4), try refused(HEAD ++ "package p\nmatch 10de2c05\n"));
    try expectEqual(@as(usize, 4), try refused(HEAD ++ "package p\nmatch 10de:2c05 klass 03\n"));
    try expectEqual(@as(usize, 4), try refused(HEAD ++ "package p\nmatch 10de:2c05 extra\n"));
    // A file before any package, a source without `{path}`.
    try expectEqual(@as(usize, 3), try refused(HEAD ++ "file a b " ++ SUM ++ "\n"));
    try expectEqual(@as(usize, 2), try refused("commit 0123456789abcdef\nsource https://example.test/x\n"));
    // A package with no match, or no file; no commit or no source.
    var t: fw.Table = .{};
    try expectError(error.Incomplete, fw.parse(HEAD ++ "package p\nfile a b " ++ SUM ++ "\n", &t));
    try expectError(error.Incomplete, fw.parse(HEAD ++ "package p\nmatch 10de:*\npackage q\n", &t));
    try expectError(error.Incomplete, fw.parse("source https://example.test/{path}\n", &t));
    try expectError(error.Incomplete, fw.parse("commit 0123456789abcdef\n", &t));
}

test "which devices a package is for: ids, any device of a vendor, a class" {
    var t: fw.Table = .{};
    try fw.parse(HEAD ++
        "package exact\nmatch 10de:2c05\nfile a a " ++ SUM ++ "\n" ++
        "package vendor   # every device of the vendor\nmatch 8086:*\nfile b b " ++ SUM ++ "\n" ++
        "package display\nmatch 1002:* class 0300\nmatch 10ec:8922 class 02\nfile c c " ++ SUM ++ "\n", &t);
    const p = t.packageList();
    try expect(t.wanted(p[0], &.{.{ .vendor = 0x10de, .device = 0x2c05 }}));
    try expect(!t.wanted(p[0], &.{.{ .vendor = 0x10de, .device = 0x2c06 }}));
    try expect(t.wanted(p[1], &.{.{ .vendor = 0x8086, .device = 0x1234 }}));
    try expect(!t.wanted(p[1], &.{}));
    try expect(t.wanted(p[2], &.{.{ .vendor = 0x1002, .device = 0x7480, .class = 3, .subclass = 0 }}));
    try expect(!t.wanted(p[2], &.{.{ .vendor = 0x1002, .device = 0x7480, .class = 3, .subclass = 0x80 }}));
    try expect(t.wanted(p[2], &.{.{ .vendor = 0x10ec, .device = 0x8922, .class = 2, .subclass = 0x80 }}));
    try expect(!t.wanted(p[2], &.{.{ .vendor = 0x10ec, .device = 0x8922, .class = 3 }}));
}

test "a device from /sys and from the command line" {
    const d = fw.deviceOf("0x10de\n", "0x2c05\n", "0x030000\n").?;
    try expectEqual(@as(u16, 0x10de), d.vendor);
    try expectEqual(@as(u16, 0x2c05), d.device);
    try expectEqual(@as(u8, 3), d.class);
    try expectEqual(@as(u8, 0), d.subclass);
    try expect(fw.deviceOf("0x10de\n", "garbage", "0x030000") == null);
    const g = fw.parseDevice("10ec:8922:0280").?;
    try expectEqual(@as(u16, 0x10ec), g.vendor);
    try expectEqual(@as(u8, 2), g.class);
    try expectEqual(@as(u8, 0x80), g.subclass);
    try expect(fw.parseDevice("10de:2c05") != null);
    try expect(fw.parseDevice("10de2c05") == null);
    try expect(fw.parseDevice("10de:2c05:03") == null);
}

/// A fetcher that answers as the test says: by the address, a body, or
/// a failure of `http_get`'s.
const Served = struct {
    status: u16 = 0,
    answers: []const struct { url: []const u8, body: ?[]const u8 = null, err: http.Error = error.Connect, status: u16 = 0 },
    asked: [8][]const u8 = undefined,
    n_asked: usize = 0,
    /// The body is cut off after this many bytes, the connection failing.
    cut_at: ?usize = null,

    pub fn get(s: *Served, url: []const u8, sink: anytype) http.Error!u64 {
        s.asked[s.n_asked] = url;
        s.n_asked += 1;
        for (s.answers) |a| {
            if (!std.mem.eql(u8, a.url, url)) continue;
            s.status = a.status;
            const body = a.body orelse return a.err;
            if (!sink.begin(body.len)) return error.Sink;
            const cut = @min(body.len, s.cut_at orelse body.len);
            if (!sink.write(body[0..cut])) return error.Sink;
            if (cut < body.len) return error.Truncated;
            return body.len;
        }
        s.status = 404;
        return error.Status;
    }
};

const TABLE_TEXT = "commit abcdef0\nsource https://first.test/{path}?id={commit}\nsource https://second.test/{commit}/{path}\n";

fn tableWith(t: *fw.Table, buf: []u8, body: []const u8) !void {
    const head = TABLE_TEXT ++ "package p\nmatch 10de:2c05\nfile up/gsp.bin vendor/gsp/gsp.bin ";
    @memcpy(buf[0..head.len], head);
    @memcpy(buf[head.len..][0..64], &hex(body));
    const text = buf[0 .. head.len + 64];
    try fw.parse(text, t);
}

fn statOf(dir: i32, path: [*:0]const u8) ?linux.Statx {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(dir, path, 0x100, .{ .TYPE = true, .MODE = true }, &st)) != .SUCCESS) return null;
    return st;
}

fn exists(dir: i32, path: [*:0]const u8) bool {
    return statOf(dir, path) != null;
}

fn readAll(dir: i32, path: [*:0]const u8, buf: []u8) ![]const u8 {
    const rc = linux.openat(dir, path, .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Open;
    defer _ = linux.close(@intCast(rc));
    const n = linux.read(@intCast(rc), buf.ptr, buf.len);
    return buf[0..n];
}

test "a file from the first source, written whole and then renamed into place" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir.handle;
    var t: fw.Table = .{};
    var tb: [512]u8 = undefined;
    try tableWith(&t, &tb, "the firmware");
    var s: Served = .{ .answers = &.{.{ .url = "https://first.test/up/gsp.bin?id=abcdef0", .body = "the firmware" }} };
    var f: fw.Fetcher(Served) = .{ .getter = &s, .dir = dir, .table = &t };
    const out = f.fetch(t.files[0]);
    try expectEqual(fw.Outcome{ .fetched = 0 }, out);
    var buf: [64]u8 = undefined;
    try expectEqualStrings("the firmware", try readAll(dir, "vendor/gsp/gsp.bin", &buf));
    try expect(!exists(dir, fw.TEMP));
    try expectEqual(@as(u16, 0o644), statOf(dir, "vendor/gsp/gsp.bin").?.mode & 0o777);
    // A second time it is kept: nothing is asked for.
    s.n_asked = 0;
    try expectEqual(fw.Outcome.kept, f.fetch(t.files[0]));
    try expectEqual(@as(usize, 0), s.n_asked);
}

test "the next source where the first fails, and each failure told" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir.handle;
    var t: fw.Table = .{};
    var tb: [512]u8 = undefined;
    try tableWith(&t, &tb, "from the mirror");
    var s: Served = .{ .answers = &.{
        .{ .url = "https://first.test/up/gsp.bin?id=abcdef0", .err = error.Connect },
        .{ .url = "https://second.test/abcdef0/up/gsp.bin", .body = "from the mirror" },
    } };
    const Told = struct {
        var n: usize = 0;
        var last: fw.Failure = .none;
        fn tell(_: ?*anyopaque, _: []const u8, failure: fw.Failure) void {
            n += 1;
            last = failure;
        }
    };
    var f: fw.Fetcher(Served) = .{ .getter = &s, .dir = dir, .table = &t, .on_failure = Told.tell };
    try expectEqual(fw.Outcome{ .fetched = 1 }, f.fetch(t.files[0]));
    try expectEqual(@as(usize, 2), s.n_asked);
    try expectEqual(@as(usize, 1), Told.n);
    try expectEqual(error.Connect, Told.last.fetch.err);
    var buf: [64]u8 = undefined;
    try expectEqualStrings("from the mirror", try readAll(dir, "vendor/gsp/gsp.bin", &buf));
}

test "a wrong SHA-256 from every source is refused, and nothing is left" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir.handle;
    var t: fw.Table = .{};
    var tb: [512]u8 = undefined;
    try tableWith(&t, &tb, "the right bytes");
    var s: Served = .{ .answers = &.{
        .{ .url = "https://first.test/up/gsp.bin?id=abcdef0", .body = "other bytes" },
        .{ .url = "https://second.test/abcdef0/up/gsp.bin", .status = 404, .err = error.Status },
    } };
    var f: fw.Fetcher(Served) = .{ .getter = &s, .dir = dir, .table = &t };
    try expectEqual(fw.Outcome.failed, f.fetch(t.files[0]));
    try expect(!exists(dir, fw.TEMP));
    try expect(!exists(dir, "vendor/gsp/gsp.bin"));
    // Not even the directories it would have gone into.
    try expect(!exists(dir, "vendor"));
    try expectEqual(@as(u16, 404), f.last.fetch.status);
    // With the first source's alone: the SHA-256 that came is told.
    t.n_sources = 1;
    try expectEqual(fw.Outcome.failed, f.fetch(t.files[0]));
    try expectEqualSlices(&sha("other bytes"), &f.last.wrong);
}

fn expectEqualSlices(a: []const u8, b: []const u8) !void {
    try std.testing.expectEqualSlices(u8, a, b);
}

test "a download cut off leaves nothing, and a wrong file in place is replaced whole" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir.handle;
    var t: fw.Table = .{};
    var tb: [512]u8 = undefined;
    try tableWith(&t, &tb, "the whole firmware");
    t.n_sources = 1;
    // What a run before left: a file in place that is not the table's.
    try tmp.dir.createDirPath(std.testing.io, "vendor/gsp");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "vendor/gsp/gsp.bin", .data = "an old one" });
    var s: Served = .{ .answers = &.{.{ .url = "https://first.test/up/gsp.bin?id=abcdef0", .body = "the whole firmware" }}, .cut_at = 5 };
    var f: fw.Fetcher(Served) = .{ .getter = &s, .dir = dir, .table = &t };
    try expectEqual(fw.Outcome.failed, f.fetch(t.files[0]));
    try expectEqual(error.Truncated, f.last.fetch.err);
    try expect(!exists(dir, fw.TEMP));
    var buf: [64]u8 = undefined;
    try expectEqualStrings("an old one", try readAll(dir, "vendor/gsp/gsp.bin", &buf));
    s.cut_at = null;
    try expectEqual(fw.Outcome{ .fetched = 0 }, f.fetch(t.files[0]));
    try expectEqualStrings("the whole firmware", try readAll(dir, "vendor/gsp/gsp.bin", &buf));
}

test "a link where a file goes is not followed, and is replaced" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir.handle;
    var t: fw.Table = .{};
    var tb: [512]u8 = undefined;
    try tableWith(&t, &tb, "fw");
    t.n_sources = 1;
    try tmp.dir.createDirPath(std.testing.io, "vendor/gsp");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "elsewhere", .data = "fw" });
    _ = linux.symlinkat("../../elsewhere", dir, "vendor/gsp/gsp.bin");
    try expect(!fw.isRight(dir, t.files[0]));
    var s: Served = .{ .answers = &.{.{ .url = "https://first.test/up/gsp.bin?id=abcdef0", .body = "fw" }} };
    var f: fw.Fetcher(Served) = .{ .getter = &s, .dir = dir, .table = &t };
    try expectEqual(fw.Outcome{ .fetched = 0 }, f.fetch(t.files[0]));
    try expect(fw.isRight(dir, t.files[0]));
}

test "a body longer than any firmware is refused before it is written" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sink: fw.Sink = .{ .fd = -1 };
    try expect(!sink.begin(fw.FILE_MAX + 1));
    try expect(sink.over);
    var ok: fw.Sink = .{ .fd = -1 };
    try expect(ok.begin(null));
}
