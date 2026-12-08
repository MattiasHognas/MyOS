//! A file fetched over plain HTTP: what `userland` (`app/bin/userland.zig`)
//! brings Debian's packages with. Not `curl`'s (`app/bin/curl.zig`, which
//! the real `curl` replaces): this one streams a body to whatever takes
//! it, follows redirects and gives up on a server that stops sending.
//!
//! It asks with HTTP/1.0, so the answer is never in chunks: its body is
//! as long as its `Content-Length` says, or, without one, ends when the
//! server closes. A redirect (301, 302, 303, 307, 308) is followed to
//! where its `Location` says, five times at the most: snapshot.debian.org
//! answers a path below `pool/` with a 302 to `/file/<sha1>/<name>`. No
//! TLS: an `https://` address is refused, and what is fetched is checked
//! by the caller against a checksum it already has. The request says
//! nothing of who asks: no `User-Agent`.
//!
//! The answer is read from any descriptor (`readAnswer`), so the host's
//! tests feed it one through a pipe (`tests/host/http_get_test.zig`).

const std = @import("std");
const u = @import("util");
const text = @import("net_text");

/// The longest address followed, and the longest head of an answer read.
pub const URL_MAX = 2048;
pub const HEAD_MAX = 16 * 1024;
/// Redirects followed for one fetch.
pub const REDIRECTS_MAX = 5;

pub const Error = error{
    /// Not an `http://` address, or one too long.
    BadUrl,
    /// An `https://` address (or another scheme), here or in a redirect.
    NotHttp,
    /// The name has no address.
    NoSuchName,
    /// No name server answered.
    NoAnswer,
    /// No connection could be made.
    Connect,
    /// The request could not be sent.
    Send,
    /// Nothing came for `timeout_ms`.
    Timeout,
    /// The descriptor could not be read.
    Read,
    /// The connection closed before the head was whole, or before the body
    /// was as long as its `Content-Length`.
    Truncated,
    /// What came is no HTTP answer, or its head is longer than `HEAD_MAX`.
    BadAnswer,
    /// An answer in chunks, which an HTTP/1.0 request is never given.
    Chunked,
    /// An answer that is neither a success nor a redirect (`status` says
    /// which).
    Status,
    /// A redirect without a `Location`, or more than `REDIRECTS_MAX`.
    BadRedirect,
    /// The sink refused what it was given.
    Sink,
};

/// What the head of an answer says.
pub const Head = struct {
    status: u16,
    /// `Content-Length`, if there is one.
    length: ?u64 = null,
    /// `Location`, if there is one: a part of the head.
    location: ?[]const u8 = null,
    /// `Transfer-Encoding` other than `identity`.
    chunked: bool = false,
};

/// The head of an answer (`end` bytes, up to and with its empty line).
/// Header names in any case; a header's value without the spaces around
/// it.
pub fn parseHead(head: []const u8) Error!Head {
    var h: Head = .{ .status = text.status(head) orelse return error.BadAnswer };
    var lines = std.mem.splitScalar(u8, head, '\n');
    _ = lines.next(); // the status line
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            h.length = std.fmt.parseInt(u64, value, 10) catch return error.BadAnswer;
        } else if (std.ascii.eqlIgnoreCase(name, "location")) {
            h.location = value;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (!std.ascii.eqlIgnoreCase(value, "identity")) h.chunked = true;
        }
    }
    return h;
}

/// Whether `status` is a redirect this client follows.
pub fn isRedirect(status: u16) bool {
    return switch (status) {
        301, 302, 303, 307, 308 => true,
        else => false,
    };
}

/// Where a redirect from `from` to `location` goes, written into `out`
/// as a whole `http://` address: `location` itself if it is one, the
/// same server if it begins with `/`, else beside `from`'s path.
pub fn redirectTarget(from: text.Url, location: []const u8, out: []u8) Error![]const u8 {
    if (std.mem.indexOf(u8, location, "://")) |at| {
        if (!std.ascii.eqlIgnoreCase(location[0..at], "http")) return error.NotHttp;
        if (location.len > out.len) return error.BadUrl;
        @memcpy(out[0..location.len], location);
        return out[0..location.len];
    }
    if (location.len == 0) return error.BadRedirect;
    if (location[0] == '/') {
        return std.fmt.bufPrint(out, "http://{s}{s}", .{ from.authority, location }) catch error.BadUrl;
    }
    const dir = from.path[0 .. (std.mem.lastIndexOfScalar(u8, from.path, '/') orelse 0) + 1];
    return std.fmt.bufPrint(out, "http://{s}{s}{s}", .{ from.authority, dir, location }) catch error.BadUrl;
}

/// What came of one answer: its body given to the sink, or a redirect.
pub const Answer = union(enum) {
    /// The body's length.
    body: u64,
    /// Where to: a part of the client's head buffer.
    redirect: []const u8,
};

/// A fetch, with its buffers: one at a time.
pub const Client = struct {
    /// How long a read waits for something to come.
    timeout_ms: i32 = 30_000,
    /// The status of the last answer read.
    status: u16 = 0,
    /// How much of the last body came before it ended.
    received: u64 = 0,
    head: [HEAD_MAX]u8 = undefined,
    urls: [2][URL_MAX]u8 = undefined,
    body_buf: [64 * 1024]u8 = undefined,

    /// GET `url`, following redirects, and give its body to `sink`: an
    /// object with `begin(length: ?u64) bool` (told the body's length,
    /// if the answer says it, before any of it; false refuses it) and
    /// `write(bytes: []const u8) bool`. Only the last answer's body is
    /// given. The body's length.
    pub fn get(c: *Client, url: []const u8, sink: anytype) Error!u64 {
        var current = url;
        var which: usize = 0;
        var hops: usize = 0;
        while (true) {
            const parsed = text.parseUrl(current) catch |e| return switch (e) {
                error.NotHttp => error.NotHttp,
                else => error.BadUrl,
            };
            const addr = switch (u.resolve(parsed.host)) {
                .address => |a| a,
                .no_such_name => return error.NoSuchName,
                .no_answer => return error.NoAnswer,
            };
            const sock = u.tcpSocket();
            if (u.isErr(sock)) return error.Connect;
            defer u.close(sock);
            if (u.isErr(u.connectTcp(sock, addr, parsed.port))) return error.Connect;
            var request: [URL_MAX + 256]u8 = undefined;
            const asked = std.fmt.bufPrint(&request, "GET {s} HTTP/1.0\r\nHost: {s}\r\nAccept: */*\r\n\r\n", .{ parsed.path, parsed.authority }) catch return error.BadUrl;
            if (!u.sendAll(sock, asked)) return error.Send;
            switch (try c.readAnswer(sock, sink)) {
                .body => |n| return n,
                .redirect => |location| {
                    hops += 1;
                    if (hops > REDIRECTS_MAX) return error.BadRedirect;
                    which ^= 1;
                    current = try redirectTarget(parsed, location, &c.urls[which]);
                },
            }
        }
    }

    /// Read one answer from `fd`: its head, then, for a success, its body
    /// into `sink` (see `get`).
    pub fn readAnswer(c: *Client, fd: usize, sink: anytype) Error!Answer {
        c.status = 0;
        c.received = 0;
        var have: usize = 0;
        var end: usize = 0;
        while (true) {
            if (have == c.head.len) return error.BadAnswer;
            const n = try c.readSome(fd, c.head[have..]);
            if (n == 0) return error.Truncated;
            have += n;
            if (text.headEnd(c.head[0..have])) |e| {
                end = e;
                break;
            }
        }
        const h = try parseHead(c.head[0..end]);
        c.status = h.status;
        if (isRedirect(h.status)) {
            return .{ .redirect = h.location orelse return error.BadRedirect };
        }
        if (h.status < 200 or h.status > 299) return error.Status;
        if (h.chunked) return error.Chunked;
        if (!sink.begin(h.length)) return error.Sink;
        // What came with the head, then the rest.
        var first = c.head[end..have];
        if (h.length) |len| {
            if (first.len > len) first = first[0..@intCast(len)];
        }
        if (first.len != 0) {
            if (!sink.write(first)) return error.Sink;
            c.received = first.len;
        }
        while (h.length == null or c.received < h.length.?) {
            var room: []u8 = &c.body_buf;
            if (h.length) |len| room = room[0..@intCast(@min(room.len, len - c.received))];
            const n = try c.readSome(fd, room);
            if (n == 0) {
                if (h.length != null) return error.Truncated;
                break;
            }
            if (!sink.write(room[0..n])) return error.Sink;
            c.received += n;
        }
        return .{ .body = c.received };
    }

    /// What `fd` has, once something comes within `timeout_ms`; 0 at its end.
    fn readSome(c: *Client, fd: usize, buf: []u8) Error!usize {
        while (true) {
            var fds = [_]u.PollFd{.{ .fd = @intCast(fd), .events = u.POLLIN, .revents = 0 }};
            const ready = u.poll(&fds, c.timeout_ms);
            if (u.isErr(ready)) {
                if (u.errnoOf(ready) == 4) continue; // EINTR
                return error.Read;
            }
            if (ready == 0) return error.Timeout;
            const n = u.read(fd, buf);
            if (u.isErr(n)) {
                if (u.errnoOf(n) == 4) continue;
                // A reset connection is a body cut short.
                if (u.errnoOf(n) == 104) return error.Truncated; // ECONNRESET
                return error.Read;
            }
            return n;
        }
    }
};
