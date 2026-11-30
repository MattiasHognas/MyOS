//! `ping [-c count] address`: ask a machine whether it is there (ICMP
//! echo), `count` times (4 unless told), a second apart, and say how long
//! each answer took.
//!
//! It needs no privilege: the kernel has a socket for just this
//! (`socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)`, as Linux), which sends
//! echo requests and gets their replies and nothing else. The address is
//! an IPv4 address or a name (`util.resolve`).
//!
//! Exits with 0 if any answer came, 1 if none did, 2 after saying what
//! went wrong (the real one's statuses).

const std = @import("std");
const u = @import("util");
const text = @import("net_text");

/// The data of a request, as the real one sends: 56 bytes, which with
/// the ICMP header makes the "64 bytes" of its lines.
const DATA = 56;
const TIMEOUT_MS = 1000;

pub fn main(init: std.process.Init.Minimal) u8 {
    const args = init.args.vector;
    var count: u32 = 4;
    var first: usize = 1;
    if (args.len > 2 and u.eql(u.span(args[1]), "-c")) {
        count = std.fmt.parseInt(u32, u.span(args[2]), 10) catch 0;
        if (count == 0) {
            u.print(2, "ping: invalid count: '{s}'\n", .{u.span(args[2])});
            return 2;
        }
        first = 3;
    }
    if (args.len != first + 1) {
        u.print(2, "usage: ping [-c count] address\n", .{});
        return 2;
    }
    const name = u.span(args[first]);
    const addr = switch (u.resolve(name)) {
        .address => |a| a,
        .no_such_name => {
            u.print(2, "ping: {s}: Name or service not known\n", .{name});
            return 2;
        },
        .no_answer => {
            u.print(2, "ping: {s}: Temporary failure in name resolution\n", .{name});
            return 2;
        },
    };
    const sock = u.icmpSocket();
    if (u.isErr(sock)) {
        u.complain("ping", "socket", sock);
        return 2;
    }
    defer u.close(sock);

    u.print(1, "PING {s} ({d}.{d}.{d}.{d}) {d} bytes of data.\n", .{ name, addr[0], addr[1], addr[2], addr[3], DATA });
    var received: u32 = 0;
    const started = u.nowNs();
    var seq: u16 = 1;
    while (seq <= count) : (seq += 1) {
        // An echo request: type 8, code 0; the kernel puts in the
        // identifier and the checksum. The data begins with when it left.
        var request: [8 + DATA]u8 = @splat(0);
        request[0] = 8;
        std.mem.writeInt(u16, request[6..8], seq, .big);
        const sent_at = u.nowNs();
        std.mem.writeInt(u64, request[8..16], sent_at, .little);
        for (request[16..], 16..) |*b, i| b.* = @truncate(i);
        const rc = u.sendToIp4(sock, &request, addr);
        if (u.isErr(rc)) {
            u.print(2, "ping: sendto: {s}\n", .{u.message(u.errnoOf(rc))});
            if (seq == 1) return 2; // nothing is going to go
        } else {
            // Its answer, among whatever else comes (a late one of before).
            const deadline = sent_at + TIMEOUT_MS * std.time.ns_per_ms;
            while (true) {
                const now = u.nowNs();
                if (now >= deadline) break;
                var fds = [_]u.PollFd{.{ .fd = @intCast(sock), .events = u.POLLIN, .revents = 0 }};
                const ready = u.poll(&fds, @intCast((deadline - now) / std.time.ns_per_ms + 1));
                if (u.isErr(ready) or ready == 0) continue;
                var reply: [8 + DATA + 64]u8 = undefined;
                var from: [4]u8 = undefined;
                const n = u.recvFromIp4(sock, &reply, &from);
                if (u.isErr(n) or n < 8) continue;
                if (reply[0] != 0 or std.mem.readInt(u16, reply[6..8], .big) != seq) continue; // not this one's echo reply
                const took = u.nowNs() - sent_at;
                received += 1;
                u.print(1, "{d} bytes from {d}.{d}.{d}.{d}: icmp_seq={d} time={d}.{d:0>3} ms\n", .{
                    n,                         from[0],                                        from[1], from[2], from[3], seq,
                    took / std.time.ns_per_ms, took % std.time.ns_per_ms / std.time.ns_per_us,
                });
                break;
            }
        }
        // A second between requests, as the real one.
        if (seq < count) {
            const next = sent_at + std.time.ns_per_s;
            const now = u.nowNs();
            if (now < next) u.sleepNs(next - now);
        }
    }
    const lost = count - received;
    u.print(1, "\n--- {s} ping statistics ---\n{d} packets transmitted, {d} received, {d}% packet loss, time {d}ms\n", .{
        name, count, received, lost * 100 / count, (u.nowNs() - started) / std.time.ns_per_ms,
    });
    return if (received != 0) 0 else 1;
}
