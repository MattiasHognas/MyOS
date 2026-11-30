//! `curl [-i] [-f] http://address[:port][/path]`: fetch a page over HTTP
//! and write it to standard output. A small part of what the real `curl`
//! does, with its name and its way of being called for that part.
//!
//! - `-i`: the answer's head (status line and headers) too.
//! - `-f`: an answer of 400 or more is a failure (exit 22), nothing shown.
//!
//! It asks with HTTP/1.0, so the answer ends when the server closes: no
//! chunks to take apart. No TLS (`https://` is refused), no redirects
//! followed. The host is an IPv4 address or a name (`util.resolve`).
//!
//! Exits with 0; 1 for a wrong command line, 3 for an address it cannot
//! read, 6 for a name, 7 if it cannot connect, 22 with `-f` for an error
//! answer, 52 if nothing came, 56 if the connection broke (the real
//! one's numbers).

const std = @import("std");
const u = @import("util");
const text = @import("net_text");

/// The head of an answer has to fit here; a body is passed on as it comes.
var buf: [16 * 1024]u8 = undefined;

pub fn main(init: std.process.Init.Minimal) u8 {
    const args = init.args.vector;
    var show_head = false;
    var fail_on_error = false;
    var address: ?[]const u8 = null;
    for (args[1..]) |a| {
        const arg = u.span(a);
        if (u.eql(arg, "-i")) {
            show_head = true;
        } else if (u.eql(arg, "-f")) {
            fail_on_error = true;
        } else if (arg.len != 0 and arg[0] == '-') {
            u.print(2, "curl: option {s}: is unknown\n", .{arg});
            return 1;
        } else if (address == null) {
            address = arg;
        } else {
            u.print(2, "curl: one address at a time\n", .{});
            return 1;
        }
    }
    const given = address orelse {
        u.print(2, "usage: curl [-i] [-f] http://address[:port][/path]\n", .{});
        return 1;
    };
    const url = text.parseUrl(given) catch |e| {
        switch (e) {
            error.NotHttp => u.print(2, "curl: only http:// is spoken here (no TLS): '{s}'\n", .{given}),
            error.NoHost => u.print(2, "curl: no host in '{s}'\n", .{given}),
            error.BadPort => u.print(2, "curl: bad port in '{s}'\n", .{given}),
        }
        return 3;
    };
    const addr = switch (u.resolve(url.host)) {
        .address => |a| a,
        .no_such_name, .no_answer => {
            u.print(2, "curl: could not resolve host: {s}\n", .{url.host});
            return 6;
        },
    };

    const sock = u.tcpSocket();
    if (u.isErr(sock)) {
        u.complain("curl", "socket", sock);
        return 7;
    }
    defer u.close(sock);
    const rc = u.connectTcp(sock, addr, url.port);
    if (u.isErr(rc)) {
        u.print(2, "curl: failed to connect to {s} port {d}: {s}\n", .{ url.host, url.port, u.message(u.errnoOf(rc)) });
        return 7;
    }

    var request: [2048]u8 = undefined;
    const asked = std.fmt.bufPrint(&request, "GET {s} HTTP/1.0\r\nHost: {s}\r\nUser-Agent: curl (MyOS)\r\nAccept: */*\r\n\r\n", .{ url.path, url.authority }) catch {
        u.print(2, "curl: the address is too long\n", .{});
        return 3;
    };
    if (!u.sendAll(sock, asked)) {
        u.print(2, "curl: the connection was closed before the request went\n", .{});
        return 56;
    }

    // The head first, whole; then the body as it comes.
    var have: usize = 0;
    var head_end: ?usize = null;
    while (head_end == null) {
        if (have == buf.len) {
            u.print(2, "curl: the answer's head is longer than {d} bytes\n", .{buf.len});
            return 56;
        }
        const n = u.read(sock, buf[have..]);
        if (u.isErr(n)) {
            if (u.errnoOf(n) == 4) continue; // EINTR
            u.complain("curl", "read", n);
            return 56;
        }
        if (n == 0) break;
        have += n;
        head_end = text.headEnd(buf[0..have]);
    }
    if (have == 0) {
        u.print(2, "curl: empty reply from server\n", .{});
        return 52;
    }
    const end = head_end orelse {
        u.print(2, "curl: the connection closed in the middle of the answer's head\n", .{});
        return 56;
    };
    const status = text.status(buf[0..end]) orelse {
        u.print(2, "curl: that is no HTTP answer\n", .{});
        return 56;
    };
    if (fail_on_error and status >= 400) {
        u.print(2, "curl: the requested URL returned error: {d}\n", .{status});
        return 22;
    }
    if (!u.writeAll(1, buf[if (show_head) 0 else end..have])) return 23;
    while (true) {
        const n = u.read(sock, &buf);
        if (u.isErr(n)) {
            if (u.errnoOf(n) == 4) continue;
            u.complain("curl", "read", n);
            return 56;
        }
        if (n == 0) return 0;
        if (!u.writeAll(1, buf[0..n])) return 23; // (the real one's "write error")
    }
}
