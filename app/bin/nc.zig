//! `nc address port`: connect to a TCP port and pass bytes both ways:
//! standard input to the connection, the connection to standard output.
//! `nc -l port`: wait for one connection on a port instead, then the same.
//!
//! When standard input ends, the connection is told so (its sending side
//! is shut) and what still comes is passed on. A listening `nc` ends when
//! the peer closes; one that connected ends when the peer has closed and
//! its own standard input has ended. The address is an IPv4 address or a
//! name (`util.resolve`).
//!
//! Exits with 0, or 1 after saying what went wrong.

const std = @import("std");
const u = @import("util");
const text = @import("net_text");

var buf: [8192]u8 = undefined;

fn usage() u8 {
    u.print(2, "usage: nc address port\n       nc -l port\n", .{});
    return 1;
}

fn fail(what: []const u8, rc: usize) u8 {
    u.complain("nc", what, rc);
    return 1;
}

/// Bytes both ways until both are done. False (after saying why) if the
/// connection broke.
///
/// A listening `nc` ends when the peer has closed, whatever is left of
/// its own input. One that connected goes on after the peer's end: what
/// still comes on standard input is sent (the peer may have shut only
/// its sending side, as a listening `nc` does once its own input has
/// ended, and still reads), and it ends when standard input has ended
/// too, or when nothing can be sent any more. As OpenBSD's `nc`.
fn relay(sock: usize, listening: bool) bool {
    var input_open = true;
    var peer_open = true;
    while (true) {
        if (!peer_open and (listening or !input_open)) return true;
        var fds = [_]u.PollFd{
            // (A descriptor of -1 is passed over: the peer once it has
            // closed, standard input once it has ended.)
            .{ .fd = if (peer_open) @intCast(sock) else -1, .events = u.POLLIN, .revents = 0 },
            .{ .fd = if (input_open) 0 else -1, .events = u.POLLIN, .revents = 0 },
        };
        const ready = u.poll(&fds, -1);
        if (u.isErr(ready)) {
            if (u.errnoOf(ready) == 4) continue; // EINTR
            _ = fail("poll", ready);
            return false;
        }
        if (peer_open and fds[0].revents != 0) {
            const n = u.read(sock, &buf);
            if (u.isErr(n)) {
                if (u.errnoOf(n) == 4) continue;
                _ = fail("read", n);
                return false;
            }
            if (n == 0) {
                peer_open = false; // the peer sends no more
                continue;
            }
            if (!u.writeAll(1, buf[0..n])) return false;
        }
        if (input_open and fds[1].revents != 0) {
            const n = u.read(0, &buf);
            if (u.isErr(n)) {
                if (u.errnoOf(n) == 4) continue;
                _ = fail("standard input", n);
                return false;
            }
            if (n == 0) {
                input_open = false;
                _ = u.shutdown(sock, u.SHUT_WR); // nothing more from here
            } else if (!u.sendAll(sock, buf[0..n])) {
                // A peer that has closed altogether takes no more: the end.
                if (!peer_open) return true;
                u.print(2, "nc: the connection is closed\n", .{});
                return false;
            }
        }
    }
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const args = init.args.vector;
    if (args.len != 3) return usage();
    const first = u.span(args[1]);
    const port = text.parsePort(u.span(args[2])) orelse {
        u.print(2, "nc: invalid port: '{s}'\n", .{u.span(args[2])});
        return 1;
    };
    var sock: usize = undefined;
    const listening = u.eql(first, "-l");
    if (listening) {
        const listener = u.tcpSocket();
        if (u.isErr(listener)) return fail("socket", listener);
        defer u.close(listener);
        var rc = u.bindTcp(listener, .{ 0, 0, 0, 0 }, port);
        if (u.isErr(rc)) return fail("bind", rc);
        rc = u.listen(listener, 1);
        if (u.isErr(rc)) return fail("listen", rc);
        while (true) {
            sock = u.accept(listener);
            if (!u.isErr(sock)) break;
            if (u.errnoOf(sock) != 4) return fail("accept", sock);
        }
    } else {
        const addr = switch (u.resolve(first)) {
            .address => |a| a,
            .no_such_name => {
                u.print(2, "nc: {s}: Name or service not known\n", .{first});
                return 1;
            },
            .no_answer => {
                u.print(2, "nc: {s}: Temporary failure in name resolution\n", .{first});
                return 1;
            },
        };
        sock = u.tcpSocket();
        if (u.isErr(sock)) return fail("socket", sock);
        const rc = u.connectTcp(sock, addr, port);
        if (u.isErr(rc)) {
            u.close(sock);
            return fail(first, rc);
        }
    }
    defer u.close(sock);
    return if (relay(sock, listening)) 0 else 1;
}
