//! Host tests for the HTTP client of `userland` (`app/http_get.zig`):
//! answers written into a pipe and read back as from a server, and a
//! package's checksum checked as its body comes (`app/deb.zig`'s `Check`);
//! the request it sends, its redirects from `https://`, the CA bundle it
//! reads, and its TLS against servers that fail the handshake, through a
//! socket pair. A whole handshake is the QEMU scenario `userland`'s.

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
    try expectError(error.NotHttp, http.redirectTarget(from, "ftp://snapshot.debian.org/file/abc", &buf));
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

test "where a redirect goes from https, and never back to http" {
    const from = try net_text.parseUrl("https://git.kernel.org/pub/scm/a.git/plain/x/y.bin?id=1");
    var buf: [http.URL_MAX]u8 = undefined;
    try expectEqualStrings("https://git.kernel.org/other", try http.redirectTarget(from, "/other", &buf));
    try expectEqualStrings("https://git.kernel.org/pub/scm/a.git/plain/x/z.bin", try http.redirectTarget(from, "z.bin", &buf));
    try expectEqualStrings("https://mirror.example/y.bin", try http.redirectTarget(from, "https://mirror.example/y.bin", &buf));
    try expectError(error.Downgrade, http.redirectTarget(from, "http://mirror.example/y.bin", &buf));
    try expectError(error.Downgrade, http.redirectTarget(from, "HTTP://git.kernel.org/y.bin", &buf));
    try expectError(error.NotHttp, http.redirectTarget(from, "ftp://mirror.example/y.bin", &buf));
    // From http, to https: followed.
    const plain = try net_text.parseUrl("http://snapshot.debian.org/archive/a.deb");
    try expectEqualStrings("https://snapshot.debian.org/a.deb", try http.redirectTarget(plain, "https://snapshot.debian.org/a.deb", &buf));
    try expectEqualStrings("http://snapshot.debian.org/b.deb", try http.redirectTarget(plain, "/b.deb", &buf));
}

/// A connected pair of sockets: `[0]` the client's, `[1]` the server's.
fn socketPair() ![2]i32 {
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds)) != .SUCCESS) return error.SocketPair;
    return fds;
}

/// The server's side: `answer` sent, then its sending side shut.
fn answerWith(fd: i32, answer: []const u8) void {
    var done: usize = 0;
    while (done < answer.len) done += linux.write(fd, answer[done..].ptr, answer.len - done);
    _ = linux.shutdown(fd, linux.SHUT.WR);
}

test "the request says who asks, MyOS, and nothing more" {
    var m: Memory = .{};
    defer m.deinit();
    const fds = try socketPair();
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    answerWith(fds[1], "HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nok");
    const c = try gpa.create(http.Client);
    defer gpa.destroy(c);
    c.* = .{ .timeout_ms = 1000 };
    const a = try c.exchange(@intCast(fds[0]), try net_text.parseUrl("http://10.0.2.2:8080/file/good.list"), &m);
    try expectEqual(@as(u64, 2), a.body);
    var req: [512]u8 = undefined;
    const n = linux.read(fds[1], &req, req.len);
    try expectEqualStrings("GET /file/good.list HTTP/1.0\r\nHost: 10.0.2.2:8080\r\nUser-Agent: MyOS\r\nAccept: */*\r\n\r\n", req[0..n]);
}

/// Two certificates of the host tests' own, good until 2126, and what
/// lies around them in curl's `cacert.pem`.
const test_pem =
    \\##
    \\## Bundle of CA Root Certificates
    \\##
    \\
    \\MyOS host test a
    \\================
    \\-----BEGIN CERTIFICATE-----
    \\MIIBbDCCARKgAwIBAgIUO9iGXQJkNFgARca+DQJ5vg/BC5UwCgYIKoZIzj0EAwIw
    \\GzEZMBcGA1UEAwwQTXlPUyBob3N0IHRlc3QgYTAgFw0yNjEyMjEwMDM4MjVaGA8y
    \\MTI2MTEyNzAwMzgyNVowGzEZMBcGA1UEAwwQTXlPUyBob3N0IHRlc3QgYTBZMBMG
    \\ByqGSM49AgEGCCqGSM49AwEHA0IABGZed8zEjLtCrClv91S2nXxBxDQqv29yjZno
    \\ftRCdCGDYeSDoVJjvbqU/QQ9EA55LDdftzOa5dzc00AQLX4pznCjMjAwMB0GA1Ud
    \\DgQWBBQdwSmKGy7IdKT1MBXIcX9fFzf/EjAPBgNVHRMBAf8EBTADAQH/MAoGCCqG
    \\SM49BAMCA0gAMEUCICVCIbU1/bvvydnbdvdfsMJKRrgbVpn9WqyzjAbrE+2cAiEA
    \\33BazoVM225pyfsQRMZmPjME8X6tPOqz4lnWZWhUfd8=
    \\-----END CERTIFICATE-----
    \\
    \\MyOS host test b
    \\================
    \\-----BEGIN CERTIFICATE-----
    \\MIIBbTCCARKgAwIBAgIUJl/8pjzqJ0UT0Fev+9tt4QqOcBEwCgYIKoZIzj0EAwIw
    \\GzEZMBcGA1UEAwwQTXlPUyBob3N0IHRlc3QgYjAgFw0yNjEyMjEwMDM4MjVaGA8y
    \\MTI2MTEyNzAwMzgyNVowGzEZMBcGA1UEAwwQTXlPUyBob3N0IHRlc3QgYjBZMBMG
    \\ByqGSM49AgEGCCqGSM49AwEHA0IABLMgeW9WPULSaz0GuUlN+/aodO8W0UqLE4ZV
    \\s7Lvm5eM7m2Kxz3katVl32Qqjfy1T36VeOobrDSz99TDF2VNTI6jMjAwMB0GA1Ud
    \\DgQWBBQ0YsGXgGn8iyCrC+HO9Ddp/mTu/TAPBgNVHRMBAf8EBTADAQH/MAoGCCqG
    \\SM49BAMCA0kAMEYCIQD/D/BIyxOEHA2FULtoh4QUpafPY7kW/0OM1Xp6t87kVQIh
    \\ANdoSjx3/NosAD3bxgnZ7mLhAaOf4hy6FiISVX1PHPJf
    \\-----END CERTIFICATE-----
    \\
;

const Bundle = std.crypto.Certificate.Bundle;
/// 2026-12-21, and the year 2127, after both certificates end.
const today: i64 = 1797811200;
const in_2127: i64 = 4954521600;

test "a CA bundle: the certificates of the PEM text, what is around them passed over" {
    var b: Bundle = .empty;
    defer b.deinit(gpa);
    try expectEqual(@as(usize, 2), try http.addPem(&b, gpa, test_pem, today));
    // The same again: nothing more.
    try expectEqual(@as(usize, 2), try http.addPem(&b, gpa, test_pem, today));
    // Out of date: left out.
    var old: Bundle = .empty;
    defer old.deinit(gpa);
    try expectEqual(@as(usize, 0), try http.addPem(&old, gpa, test_pem, in_2127));
    // One without its end, and no certificate at all.
    var cut: Bundle = .empty;
    defer cut.deinit(gpa);
    try expectError(error.MissingEndCertificateMarker, http.addPem(&cut, gpa, test_pem[0 .. test_pem.len - 30], today));
    var none: Bundle = .empty;
    defer none.deinit(gpa);
    try expectEqual(@as(usize, 0), try http.addPem(&none, gpa, "## nothing here\n", today));
}

test "what a TLS failure is to the caller" {
    try expectEqual(error.HostMismatch, http.tlsError(error.CertificateHostMismatch));
    try expectEqual(error.Untrusted, http.tlsError(error.TlsCertificateNotVerified));
    try expectEqual(error.Untrusted, http.tlsError(error.CertificateExpired));
    try expectEqual(error.Untrusted, http.tlsError(error.CertificateSignatureInvalid));
    try expectEqual(error.Tls, http.tlsError(error.TlsAlert));
    try expectEqual(error.Tls, http.tlsError(error.TlsDecryptError));
}

/// `test_pem` in a file of its own for the client to read, at `path`.
fn writeBundle(path: [*:0]const u8, pem: []const u8) !void {
    const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) return error.Open;
    defer _ = linux.close(@intCast(rc));
    var done: usize = 0;
    while (done < pem.len) done += linux.write(@intCast(rc), pem[done..].ptr, pem.len - done);
}

/// An `https://` exchange with a server that answers `answer` to the
/// client's hello and closes: the error it ends in.
fn httpsAgainst(c: *http.Client, answer: []const u8) http.Error {
    var m: Memory = .{};
    defer m.deinit();
    const fds = socketPair() catch return error.Connect;
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    answerWith(fds[1], answer);
    _ = c.exchange(@intCast(fds[0]), net_text.parseUrl("https://10.0.2.2/firmware.bin") catch unreachable, &m) catch |e| {
        // Nothing of a body is given before the handshake is done.
        if (m.began) return error.Sink;
        return e;
    };
    return error.Status; // (not an error the tests expect)
}

test "https: the bundle read first, a server that is not TLS or refuses the handshake" {
    const c = try gpa.create(http.Client);
    defer {
        if (c.bundle) |*b| b.deinit(std.heap.page_allocator);
        gpa.destroy(c);
    }
    c.* = .{ .timeout_ms = 1000, .ca_file = "/nonexistent/ca-certificates.crt" };
    try expectEqual(error.NoBundle, httpsAgainst(c, ""));
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/myos-http-get-test-{d}.pem", .{linux.getpid()}, 0);
    defer _ = linux.unlink(path);
    try writeBundle(path, "## no certificate in it\n");
    c.ca_file = path;
    try expectEqual(error.NoBundle, httpsAgainst(c, ""));
    try writeBundle(path, test_pem);
    // A fatal alert, handshake_failure (40), as a server with no cipher
    // in common sends it.
    try expectEqual(error.Tls, httpsAgainst(c, "\x15\x03\x03\x00\x02\x02\x28"));
    try expectEqualStrings("TlsAlert", c.tls_error);
    try expect(c.bundle != null);
    // A plain HTTP server on the port.
    try expectEqual(error.Tls, httpsAgainst(c, "HTTP/1.0 400 Bad Request\r\n\r\n"));
    // One that closes without a word.
    try expectEqual(error.Truncated, httpsAgainst(c, ""));
}
