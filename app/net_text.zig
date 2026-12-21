//! What the network programs (`nc`, `userland`) read as text: an IPv4
//! address, a port, an `http://` or `https://` address, and the head of
//! an HTTP answer. No system calls: tested on the host
//! (`tests/host/net_text_test.zig`).

const std = @import("std");

/// `a.b.c.d` as four bytes; null if it is anything else (a name: names
/// are not looked up yet).
pub fn parseIp4(text: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    for (&out) |*byte| {
        const part = parts.next() orelse return null;
        if (part.len == 0 or part.len > 3) return null;
        for (part) |c| if (c < '0' or c > '9') return null;
        byte.* = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    if (parts.next() != null) return null;
    return out;
}

/// A port, 1 to 65535.
pub fn parsePort(text: []const u8) ?u16 {
    if (text.len == 0 or text.len > 5) return null;
    for (text) |c| if (c < '0' or c > '9') return null;
    const port = std.fmt.parseInt(u16, text, 10) catch return null;
    return if (port == 0) null else port;
}

/// An `http://` or `https://` URL taken apart.
pub const Url = struct {
    /// `https://`: the connection is TLS.
    tls: bool = false,
    /// The host as written (an address, or a name).
    host: []const u8,
    /// The host with its port if one was written: what the `Host:` line says.
    authority: []const u8,
    port: u16,
    /// From the first `/` on; `/` if there is none.
    path: []const u8,

    /// The scheme as written back: `http` or `https`.
    pub fn scheme(url: Url) []const u8 {
        return if (url.tls) "https" else "http";
    }
};

pub const UrlError = error{ NotHttp, NoHost, BadPort };

/// `http://host[:port][/path]` or `https://...`, whose port is 443 if
/// none is written. The scheme may be left out (then it is `http`).
/// Another scheme is `NotHttp`.
pub fn parseUrl(text: []const u8) UrlError!Url {
    var rest = text;
    var tls = false;
    if (std.mem.indexOf(u8, rest, "://")) |at| {
        if (std.ascii.eqlIgnoreCase(rest[0..at], "https")) {
            tls = true;
        } else if (!std.ascii.eqlIgnoreCase(rest[0..at], "http")) return error.NotHttp;
        rest = rest[at + 3 ..];
    }
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash];
    var host = authority;
    var port: u16 = if (tls) 443 else 80;
    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        host = authority[0..colon];
        port = parsePort(authority[colon + 1 ..]) orelse return error.BadPort;
    }
    if (host.len == 0) return error.NoHost;
    return .{ .tls = tls, .host = host, .authority = authority, .port = port, .path = if (slash == rest.len) "/" else rest[slash..] };
}

/// Where the head of an HTTP message ends in `data` (the index after the
/// empty line), or null if it is not all there yet. Lines may end in
/// CR LF or in LF alone, as servers written by hand send them.
pub fn headEnd(data: []const u8) ?usize {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, data, i, '\n')) |nl| {
        const next = nl + 1;
        if (next < data.len and data[next] == '\n') return next + 1;
        if (next + 1 < data.len and data[next] == '\r' and data[next + 1] == '\n') return next + 2;
        i = next;
    }
    return null;
}

/// The status of an HTTP answer whose head is `head` (`HTTP/1.x NNN ...`);
/// null if that is not how it begins.
pub fn status(head: []const u8) ?u16 {
    if (head.len < 12 or !std.mem.startsWith(u8, head, "HTTP/1.") or head[8] != ' ') return null;
    for (head[9..12]) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(u16, head[9..12], 10) catch null;
}
