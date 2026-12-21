//! Host tests for what the network programs read as text (`app/net_text.zig`).

const std = @import("std");
const t = @import("net_text");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "net text: IPv4 addresses" {
    try expectEqual([4]u8{ 127, 0, 0, 1 }, t.parseIp4("127.0.0.1").?);
    try expectEqual([4]u8{ 255, 255, 255, 255 }, t.parseIp4("255.255.255.255").?);
    try expectEqual([4]u8{ 0, 0, 0, 0 }, t.parseIp4("0.0.0.0").?);
    for ([_][]const u8{ "", "1.2.3", "1.2.3.4.5", "1.2.3.", ".1.2.3", "1..2.3", "256.1.1.1", "1.2.3.4 ", "a.b.c.d", "example.org", "+1.2.3.4", "1.2.3.0004", "-1.2.3.4" }) |bad| {
        try expect(t.parseIp4(bad) == null);
    }
}

test "net text: ports" {
    try expectEqual(@as(u16, 80), t.parsePort("80").?);
    try expectEqual(@as(u16, 65535), t.parsePort("65535").?);
    for ([_][]const u8{ "", "0", "65536", "-1", "+80", "80 ", "http", "123456" }) |bad| try expect(t.parsePort(bad) == null);
}

test "net text: http and https addresses" {
    var u = try t.parseUrl("http://10.0.2.2:8080/api/hello?x=1");
    try expectEqualStrings("10.0.2.2", u.host);
    try expectEqualStrings("10.0.2.2:8080", u.authority);
    try expectEqual(@as(u16, 8080), u.port);
    try expectEqualStrings("/api/hello?x=1", u.path);
    u = try t.parseUrl("HTTP://example.org");
    try expectEqualStrings("example.org", u.host);
    try expectEqual(@as(u16, 80), u.port);
    try expectEqualStrings("/", u.path);
    u = try t.parseUrl("127.0.0.1:7071/"); // the scheme left out
    try expectEqualStrings("127.0.0.1", u.host);
    try expectEqual(@as(u16, 7071), u.port);
    try expect(!u.tls);
    u = try t.parseUrl("https://git.kernel.org/pub/scm/x.git/plain/a?id=1");
    try expect(u.tls);
    try expectEqualStrings("git.kernel.org", u.host);
    try expectEqual(@as(u16, 443), u.port);
    try expectEqualStrings("/pub/scm/x.git/plain/a?id=1", u.path);
    try expectEqualStrings("https", u.scheme());
    u = try t.parseUrl("HTTPS://10.0.2.2:8443");
    try expect(u.tls);
    try expectEqualStrings("10.0.2.2:8443", u.authority);
    try expectEqual(@as(u16, 8443), u.port);
    try expectEqualStrings("/", u.path);
    try std.testing.expectError(error.NotHttp, t.parseUrl("ftp://example.org/"));
    try std.testing.expectError(error.NoHost, t.parseUrl("http:///path"));
    try std.testing.expectError(error.NoHost, t.parseUrl("http://:80/"));
    try std.testing.expectError(error.BadPort, t.parseUrl("http://host:/"));
    try std.testing.expectError(error.BadPort, t.parseUrl("http://host:99999/"));
    try std.testing.expectError(error.BadPort, t.parseUrl("http://host:8o/"));
}

test "net text: the head of an answer" {
    try expectEqual(@as(?usize, 19), t.headEnd("HTTP/1.0 200 OK\r\n\r\nbody"));
    try expectEqual(@as(?usize, 17), t.headEnd("HTTP/1.0 200 OK\n\nbody")); // by hand, LF alone
    try expectEqual(@as(?usize, 30), t.headEnd("HTTP/1.1 404 Not Found\r\nA: b\n\nx"));
    try expect(t.headEnd("HTTP/1.0 200 OK\r\nA: b\r\n") == null); // not all there yet
    try expect(t.headEnd("HTTP/1.0 200 OK\r\n\r") == null);
    try expect(t.headEnd("") == null);
    try expectEqual(@as(?u16, 200), t.status("HTTP/1.0 200 OK\r\n"));
    try expectEqual(@as(?u16, 404), t.status("HTTP/1.1 404 Not Found"));
    try expect(t.status("HTTP/2 200") == null);
    try expect(t.status("HTTP/1.1 2x0 OK") == null);
    try expect(t.status("SSH-2.0-OpenSSH") == null);
    try expect(t.status("HTTP/1.1") == null);
}
