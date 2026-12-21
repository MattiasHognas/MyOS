//! A file fetched over HTTP or HTTPS: what `userland`
//! (`app/bin/userland.zig`) brings Debian's packages and its lists with:
//! it streams a body to whatever takes it, follows redirects and gives up
//! on a server that stops sending.
//!
//! It asks with HTTP/1.0, so the answer is never in chunks: its body is
//! as long as its `Content-Length` says, or, without one, ends when the
//! server closes. A redirect (301, 302, 303, 307, 308) is followed to
//! where its `Location` says, five times at the most: snapshot.debian.org
//! answers a path below `pool/` with a 302 to `/file/<sha1>/<name>`. A
//! redirect may go from `http://` to `https://`, never back. The request
//! says who asks with `User-Agent: MyOS` and nothing more: no version,
//! no program (git.kernel.org refuses a request without one).
//!
//! `https://` is TLS 1.2 or 1.3 (Zig's `std.crypto.tls.Client`): the
//! server's chain must lead to a certificate of the CA bundle
//! (`Client.ca_file`, Linux's `/etc/ssl/certs/ca-certificates.crt`), be
//! valid at the time the clock says, and its first certificate be for
//! the host the address names. The bundle is read once, at the first
//! `https://` fetch. Over TLS a body without a `Content-Length` must end
//! with the server's `close_notify`; one cut off before is `Truncated`.
//!
//! The answer is read from any descriptor (`readAnswer`, `exchange`), so
//! the host's tests feed it one through a pipe or a socket pair
//! (`tests/host/http_get_test.zig`).

const std = @import("std");
const u = @import("util");
const text = @import("net_text");
const tls = std.crypto.tls;
const Bundle = std.crypto.Certificate.Bundle;
const Io = std.Io;

/// The longest address followed, and the longest head of an answer read.
pub const URL_MAX = 2048;
pub const HEAD_MAX = 16 * 1024;
/// Redirects followed for one fetch.
pub const REDIRECTS_MAX = 5;
/// Where Linux's distributions keep the CA bundle, and MyOS's image too.
pub const CA_FILE = "/etc/ssl/certs/ca-certificates.crt";
/// The largest CA bundle read (Mozilla's is under 200 KiB).
pub const CA_FILE_MAX = 4 << 20;
/// What every request says of who asks: the system's name, nothing more.
/// git.kernel.org refuses a request without one.
pub const USER_AGENT = "MyOS";

pub const Error = error{
    /// Not an `http://` or `https://` address, or one too long.
    BadUrl,
    /// Another scheme, here or in a redirect.
    NotHttp,
    /// A redirect from `https://` to `http://`.
    Downgrade,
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
    /// The CA bundle could not be read, or has no certificate in it.
    NoBundle,
    /// The server's certificate is not for the host asked for.
    HostMismatch,
    /// The server's chain leads to no certificate of the bundle, or a
    /// certificate of it is out of its time or wrongly signed
    /// (`tls_error` says which).
    Untrusted,
    /// TLS failed otherwise: the handshake, or a record (`tls_error`).
    Tls,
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
/// as a whole address: `location` itself if it is one (`http://` or
/// `https://`, but never `http://` from `https://`), the same server if
/// it begins with `/`, else beside `from`'s path.
pub fn redirectTarget(from: text.Url, location: []const u8, out: []u8) Error![]const u8 {
    if (std.mem.indexOf(u8, location, "://")) |at| {
        const scheme = location[0..at];
        if (std.ascii.eqlIgnoreCase(scheme, "http")) {
            if (from.tls) return error.Downgrade;
        } else if (!std.ascii.eqlIgnoreCase(scheme, "https")) return error.NotHttp;
        if (location.len > out.len) return error.BadUrl;
        @memcpy(out[0..location.len], location);
        return out[0..location.len];
    }
    if (location.len == 0) return error.BadRedirect;
    if (location[0] == '/') {
        return std.fmt.bufPrint(out, "{s}://{s}{s}", .{ from.scheme(), from.authority, location }) catch error.BadUrl;
    }
    const dir = from.path[0 .. (std.mem.lastIndexOfScalar(u8, from.path, '/') orelse 0) + 1];
    return std.fmt.bufPrint(out, "{s}://{s}{s}{s}", .{ from.scheme(), from.authority, dir, location }) catch error.BadUrl;
}

/// What a TLS failure is to the caller: the host asked for, the chain,
/// or the rest.
pub fn tlsError(e: anyerror) Error {
    return switch (e) {
        error.CertificateHostMismatch => error.HostMismatch,
        error.TlsCertificateNotVerified,
        error.CertificateIssuerMismatch,
        error.CertificateNotYetValid,
        error.CertificateExpired,
        error.CertificateSignatureInvalid,
        error.CertificateSignatureAlgorithmMismatch,
        error.CertificateSignatureAlgorithmUnsupported,
        => error.Untrusted,
        else => error.Tls,
    };
}

/// The certificates of the PEM text `pem` (what lies between them, such
/// as the names and comments of curl's `cacert.pem`, is passed over) put
/// into `bundle`; those out of date at `now_sec` are left out, as
/// `Bundle` leaves them. How many the bundle holds after.
pub fn addPem(bundle: *Bundle, gpa: std.mem.Allocator, pem: []const u8, now_sec: i64) !usize {
    const begin_marker = "-----BEGIN CERTIFICATE-----";
    const end_marker = "-----END CERTIFICATE-----";
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, pem, at, begin_marker)) |begin| {
        const start = begin + begin_marker.len;
        const end = std.mem.indexOfPos(u8, pem, start, end_marker) orelse return error.MissingEndCertificateMarker;
        at = end + end_marker.len;
        // The base64 is broken into lines: taken without them.
        const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
        const encoded = pem[start..end];
        const most = encoded.len / 4 * 3 + 3;
        try bundle.bytes.ensureUnusedCapacity(gpa, most);
        const decoded_start: u32 = @intCast(bundle.bytes.items.len);
        const n = try decoder.decode(bundle.bytes.unusedCapacitySlice(), encoded);
        bundle.bytes.items.len += n;
        try bundle.parseCert(gpa, decoded_start, now_sec);
    }
    return bundle.map.count();
}

/// What came of one answer: its body given to the sink, or a redirect.
pub const Answer = union(enum) {
    /// The body's length.
    body: u64,
    /// Where to: a part of the client's head buffer.
    redirect: []const u8,
};

/// The nanoseconds since 1970 by the machine's clock (`CLOCK_REALTIME`).
fn realtimeNs() i96 {
    var ts: extern struct { sec: i64, nsec: i64 } = .{ .sec = 0, .nsec = 0 };
    _ = u.sys2(.clock_gettime, 0, @intFromPtr(&ts));
    return @as(i96, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// A fetch, with its buffers: one at a time.
pub const Client = struct {
    /// How long a read waits for something to come.
    timeout_ms: i32 = 30_000,
    /// The CA bundle `https://` is checked against.
    ca_file: [*:0]const u8 = CA_FILE,
    /// The status of the last answer read.
    status: u16 = 0,
    /// How much of the last body came before it ended.
    received: u64 = 0,
    /// What TLS said when it failed (`Untrusted`, `Tls`): its error's name.
    tls_error: []const u8 = "",
    /// The bundle, once read.
    bundle: ?Bundle = null,
    head: [HEAD_MAX]u8 = undefined,
    urls: [2][URL_MAX]u8 = undefined,
    body_buf: [64 * 1024]u8 = undefined,
    /// TLS's buffers: what comes and goes on the connection, and what
    /// it decrypts and encrypts.
    tls_in: [tls.Client.min_buffer_len]u8 = undefined,
    tls_out: [tls.Client.min_buffer_len]u8 = undefined,
    tls_read: [tls.Client.min_buffer_len + 8192]u8 = undefined,
    tls_write: [1024]u8 = undefined,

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
            switch (try c.exchange(sock, parsed, sink)) {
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

    /// The request for `url` on the connection `fd`, over TLS for an
    /// `https://` one, and its answer (see `readAnswer`).
    pub fn exchange(c: *Client, fd: usize, url: text.Url, sink: anytype) Error!Answer {
        var request: [URL_MAX + 256]u8 = undefined;
        const asked = std.fmt.bufPrint(&request, "GET {s} HTTP/1.0\r\nHost: {s}\r\nUser-Agent: " ++ USER_AGENT ++ "\r\nAccept: */*\r\n\r\n", .{ url.path, url.authority }) catch return error.BadUrl;
        if (!url.tls) {
            if (!u.sendAll(fd, asked)) return error.Send;
            return c.readAnswer(fd, sink);
        }
        const bundle = try c.loadBundle();
        var lock: Io.RwLock = .init;
        var input: FdReader = .{ .c = c, .fd = fd, .interface = .{ .vtable = &.{ .stream = FdReader.stream }, .buffer = &c.tls_in, .seek = 0, .end = 0 } };
        var output: FdWriter = .{ .fd = fd, .interface = .{ .vtable = &.{ .drain = FdWriter.drain }, .buffer = &c.tls_out } };
        var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
        u.random(&entropy);
        c.tls_error = "";
        var session = tls.Client.init(&input.interface, &output.interface, .{
            .host = .{ .explicit = url.host },
            // One fetch at a time: the lock is never contended, and so
            // never waits on `io`.
            .ca = .{ .bundle = .{ .gpa = std.heap.page_allocator, .io = Io.failing, .lock = &lock, .bundle = bundle } },
            .read_buffer = &c.tls_read,
            .write_buffer = &c.tls_write,
            .entropy = &entropy,
            .realtime_now = .{ .nanoseconds = realtimeNs() },
        }) catch |e| {
            if (e == error.ReadFailed) return input.err orelse error.Read;
            if (e == error.WriteFailed) return error.Send;
            if (e == error.EndOfStream or e == error.TlsConnectionTruncated) return error.Truncated;
            c.tls_error = @errorName(e);
            return tlsError(e);
        };
        session.writer.writeAll(asked) catch return error.Send;
        session.writer.flush() catch return error.Send;
        output.interface.flush() catch return error.Send;
        var src: TlsSource = .{ .session = &session, .input = &input };
        return c.readFrom(&src, sink) catch |e| {
            if (session.read_err) |te| c.tls_error = @errorName(te);
            return e;
        };
    }

    /// The bundle of `ca_file`, read the first time.
    fn loadBundle(c: *Client) Error!*Bundle {
        if (c.bundle) |*b| return b;
        const fd = u.open(c.ca_file, u.O.RDONLY | u.O.CLOEXEC, 0);
        if (u.isErr(fd)) return error.NoBundle;
        defer u.close(fd);
        const gpa = std.heap.page_allocator;
        var pem: std.ArrayList(u8) = .empty;
        defer pem.deinit(gpa);
        while (true) {
            pem.ensureUnusedCapacity(gpa, 64 * 1024) catch return error.NoBundle;
            const n = u.read(fd, pem.unusedCapacitySlice());
            if (u.isErr(n)) {
                if (u.errnoOf(n) == 4) continue;
                return error.NoBundle;
            }
            if (n == 0) break;
            pem.items.len += n;
            if (pem.items.len > CA_FILE_MAX) return error.NoBundle;
        }
        var b: Bundle = .empty;
        const count = addPem(&b, gpa, pem.items, @intCast(@divFloor(realtimeNs(), std.time.ns_per_s))) catch 0;
        if (count == 0) {
            b.deinit(gpa);
            return error.NoBundle;
        }
        c.bundle = b;
        return &c.bundle.?;
    }

    /// Read one answer from `fd`: its head, then, for a success, its body
    /// into `sink` (see `get`).
    pub fn readAnswer(c: *Client, fd: usize, sink: anytype) Error!Answer {
        var src: FdSource = .{ .c = c, .fd = fd };
        return c.readFrom(&src, sink);
    }

    /// One answer from `src`, which has `readSome(buf) Error!usize`
    /// (0 at its end).
    fn readFrom(c: *Client, src: anytype, sink: anytype) Error!Answer {
        c.status = 0;
        c.received = 0;
        var have: usize = 0;
        var end: usize = 0;
        while (true) {
            if (have == c.head.len) return error.BadAnswer;
            const n = try src.readSome(c.head[have..]);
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
            const n = try src.readSome(room);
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

/// The connection read as it is.
const FdSource = struct {
    c: *Client,
    fd: usize,

    fn readSome(s: *FdSource, buf: []u8) Error!usize {
        return s.c.readSome(s.fd, buf);
    }
};

/// The connection as TLS reads it: what failed kept in `err`.
const FdReader = struct {
    c: *Client,
    fd: usize,
    err: ?Error = null,
    interface: Io.Reader,

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *FdReader = @alignCast(@fieldParentPtr("interface", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = self.c.readSome(self.fd, dest) catch |e| {
            self.err = e;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        w.advance(n);
        return n;
    }
};

/// The connection as TLS writes it.
const FdWriter = struct {
    fd: usize,
    interface: Io.Writer,

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *FdWriter = @alignCast(@fieldParentPtr("interface", w));
        if (!u.sendAll(self.fd, w.buffered())) return error.WriteFailed;
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            if (!u.sendAll(self.fd, d)) return error.WriteFailed;
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            if (!u.sendAll(self.fd, last)) return error.WriteFailed;
            n += last.len;
        }
        return n;
    }
};

/// What TLS has decrypted, read as the connection is.
const TlsSource = struct {
    session: *tls.Client,
    input: *FdReader,

    fn readSome(s: *TlsSource, buf: []u8) Error!usize {
        const r = &s.session.reader;
        while (r.bufferedLen() == 0) {
            r.fillMore() catch |e| switch (e) {
                error.EndOfStream => return 0,
                error.ReadFailed => {
                    if (s.session.read_err) |te| {
                        if (te == error.TlsConnectionTruncated) return error.Truncated;
                        return error.Tls;
                    }
                    return s.input.err orelse error.Read;
                },
            };
        }
        const n = @min(buf.len, r.bufferedLen());
        @memcpy(buf[0..n], r.buffered()[0..n]);
        r.toss(n);
        return n;
    }
};
