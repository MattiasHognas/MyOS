//! Host tests for the HTTP client of `userland` (`app/http_get.zig`):
//! answers written into a pipe and read back as from a server, and a
//! package's checksum checked as its body comes (`app/deb.zig`'s `Check`).

const std = @import("std");
const http = @import("http_get");
const net_text = @import("net_text");
const deb = @import("deb");
const linux = std.os.linux;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const gpa = std.testing.allocator;

/// What a body was given to: kept in memory.
const Memory = struct {
    length: ?u64 = null,
    began: bool = false,
    /// `begin` refuses a length other than this one.
    want: ?u64 = null,
    bytes: std.ArrayList(u8) = .empty,

    fn deinit(m: *Memory) void {
        m.bytes.deinit(gpa);
    }

    pub fn begin(m: *Memory, length: ?u64) bool {
        m.began = true;
        m.length = length;
        if (m.want) |w| if (length) |l| return l == w;
        return true;
    }

    pub fn write(m: *Memory, bytes: []const u8) bool {
        m.bytes.appendSlice(gpa, bytes) catch return false;
        return true;
    }
};

/// A pipe with `answer` in it and its writing end closed: what a server
/// sends, then its close.
fn served(answer: []const u8) !i32 {
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
    var done: usize = 0;
    while (done < answer.len) done += linux.write(fds[1], answer[done..].ptr, answer.len - done);
    _ = linux.close(fds[1]);
    return fds[0];
}

fn read(answer: []const u8, sink: anytype) !http.Answer {
    const fd = try served(answer);
    defer _ = linux.close(fd);
    client = .{ .timeout_ms = 1000 };
    return client.readAnswer(@intCast(fd), sink);
}

/// The client of `read`: a redirect's `Location` is in its buffer.
var client: http.Client = .{};

test "a body as long as its Content-Length, what comes after it not taken" {
    var m: Memory = .{};
    defer m.deinit();
    const a = try read("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 5\r\n\r\nhelloEXTRA", &m);
    try expectEqual(@as(u64, 5), a.body);
    try expectEqual(@as(?u64, 5), m.length);
    try expectEqualStrings("hello", m.bytes.items);
}

test "a body without a length ends when the server closes" {
    var m: Memory = .{};
    defer m.deinit();
    const a = try read("HTTP/1.0 200 OK\nContent-Type: text/plain\n\nall of it\nuntil the end", &m);
    try expectEqual(@as(u64, 23), a.body);
    try expectEqual(@as(?u64, null), m.length);
    try expectEqualStrings("all of it\nuntil the end", m.bytes.items);
}

test "a body longer than one read" {
    var m: Memory = .{};
    defer m.deinit();
    const body = comptime blk: {
        @setEvalBranchQuota(100_000);
        var b: [32 * 1024]u8 = undefined;
        for (&b, 0..) |*c, i| c.* = "0123456789abcdef"[i % 16];
        break :blk b;
    };
    const a = try read("HTTP/1.1 200 OK\r\nContent-Length: 32768\r\n\r\n" ++ body, &m);
    try expectEqual(@as(u64, 32768), a.body);
    try expectEqualStrings(&body, m.bytes.items);
}

test "a redirect as snapshot.debian.org answers it" {
    var m: Memory = .{};
    defer m.deinit();
    const a = try read("HTTP/1.1 302 FOUND\r\nConnection: close\r\nContent-Length: 12\r\nserver: Apache\r\nlocation: /file/d9ece07d/keyring_2025.1_all.deb\r\ncontent-type: text/html\r\n\r\n<html></html>", &m);
    try expectEqualStrings("/file/d9ece07d/keyring_2025.1_all.deb", a.redirect);
    try expect(!m.began); // a redirect's body is not the file
}

test "where a redirect goes" {
    const from = try net_text.parseUrl("http://snapshot.debian.org/archive/debian/20261120T000000Z/pool/main/d/dash/dash.deb");
    var buf: [http.URL_MAX]u8 = undefined;
    try expectEqualStrings("http://snapshot.debian.org/file/abc/dash.deb", try http.redirectTarget(from, "/file/abc/dash.deb", &buf));
    try expectEqualStrings("http://mirror.example/x.deb", try http.redirectTarget(from, "http://mirror.example/x.deb", &buf));
    try expectEqualStrings("http://snapshot.debian.org/archive/debian/20261120T000000Z/pool/main/d/dash/other.deb", try http.redirectTarget(from, "other.deb", &buf));
    const with_port = try net_text.parseUrl("http://10.0.2.2:8080/debian/pool/a.deb");
    try expectEqualStrings("http://10.0.2.2:8080/file/1", try http.redirectTarget(with_port, "/file/1", &buf));
    try expectError(error.NotHttp, http.redirectTarget(from, "https://snapshot.debian.org/file/abc", &buf));
    try expectError(error.BadRedirect, http.redirectTarget(from, "", &buf));
}

test "a redirect without a Location" {
    var m: Memory = .{};
    defer m.deinit();
    try expectError(error.BadRedirect, read("HTTP/1.1 301 Moved\r\n\r\n", &m));
}

test "a body cut off before its Content-Length" {
    var m: Memory = .{};
    defer m.deinit();
    try expectError(error.Truncated, read("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhalf", &m));
    try expectEqualStrings("half", m.bytes.items);
}

test "a head cut off, and nothing at all" {
    var m: Memory = .{};
    defer m.deinit();
    try expectError(error.Truncated, read("HTTP/1.1 200 OK\r\nContent-Le", &m));
    try expectError(error.Truncated, read("", &m));
}

test "an error answer, an answer in chunks, and no HTTP" {
    var m: Memory = .{};
    defer m.deinit();
    const fd = try served("HTTP/1.1 404 NOT FOUND\r\nContent-Length: 0\r\n\r\n");
    defer _ = linux.close(fd);
    const c = try gpa.create(http.Client);
    defer gpa.destroy(c);
    c.* = .{ .timeout_ms = 1000 };
    try expectError(error.Status, c.readAnswer(@intCast(fd), &m));
    try expectEqual(@as(u16, 404), c.status);
    try expectError(error.Chunked, read("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n", &m));
    try expectError(error.BadAnswer, read("SSH-2.0-OpenSSH\r\n\r\n", &m));
    try expectError(error.BadAnswer, read("HTTP/1.1 200 OK\r\nContent-Length: many\r\n\r\n", &m));
}

test "a sink that refuses the length" {
    var m: Memory = .{ .want = 4 };
    defer m.deinit();
    try expectError(error.Sink, read("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello", &m));
    try expectEqual(@as(usize, 0), m.bytes.items.len);
}

test "the head's headers, in any case, with LF or CR LF" {
    const h = try http.parseHead("HTTP/1.1 302 Found\nLOCATION:   /there  \r\ncontent-LENGTH: 7\r\n\r\n");
    try expectEqual(@as(u16, 302), h.status);
    try expectEqualStrings("/there", h.location.?);
    try expectEqual(@as(?u64, 7), h.length);
    try expect(!h.chunked);
    try expect(http.isRedirect(307) and !http.isRedirect(304));
    try expect(!(try http.parseHead("HTTP/1.1 200 OK\r\nTransfer-Encoding: identity\r\n\r\n")).chunked);
}

/// A sink as `userland`'s, checking a package as it comes.
const Checked = struct {
    check: deb.Check,
    pub fn begin(s: *Checked, length: ?u64) bool {
        return s.check.lengthOk(length);
    }
    pub fn write(s: *Checked, bytes: []const u8) bool {
        return s.check.update(bytes);
    }
};

fn package(body: []const u8) deb.Package {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &sum, .{});
    return .{ .name = "p", .version = "1", .size = body.len, .sha256 = sum, .path = "pool/p.deb" };
}

test "a package whose checksum differs is refused; the right one is not" {
    var sum: [32]u8 = undefined;
    var right: Checked = .{ .check = .init(package("the package")) };
    _ = try read("HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\nthe package", &right);
    try expectEqual(deb.Check.Verdict.right, right.check.verdict(&sum));

    var wrong: Checked = .{ .check = .init(package("the package")) };
    _ = try read("HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\nthe pockage", &wrong);
    try expectEqual(deb.Check.Verdict.wrong_sum, wrong.check.verdict(&sum));

    // Longer than the list says: refused when it comes, by its length or
    // by its bytes.
    var long: Checked = .{ .check = .init(package("the package")) };
    try expectError(error.Sink, read("HTTP/1.1 200 OK\r\nContent-Length: 12\r\n\r\nthe package!", &long));
    var long_unsaid: Checked = .{ .check = .init(package("the package")) };
    try expectError(error.Sink, read("HTTP/1.0 200 OK\r\n\r\nthe package!", &long_unsaid));
    try expectEqual(deb.Check.Verdict.too_long, long_unsaid.check.verdict(&sum));

    // Shorter, with no length said: the server closed early.
    var short: Checked = .{ .check = .init(package("the package")) };
    _ = try read("HTTP/1.0 200 OK\r\n\r\nthe pack", &short);
    try expectEqual(deb.Check.Verdict.too_short, short.check.verdict(&sum));
}
