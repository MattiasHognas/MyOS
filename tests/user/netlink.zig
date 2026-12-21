//! `/test/netlink`: route netlink sockets (`netlink.zig`) from ring 3.
//! The dumps of links, addresses and routes as `getifaddrs` and `ip` read
//! them (the machine as the kernel test set it: 10.0.2.15/24 through
//! 10.0.2.2); one link and the route to one address; ports; errors for
//! what is not there, malformed requests, a short receive buffer and
//! `MSG_TRUNC`, `MSG_PEEK`, waiting and `poll`; the address and the
//! default route taken away and set again, with sockets following them;
//! and who may not: another user (`EPERM`), a socket opened by one, a
//! network grant without the right (`EACCES`) and one with it, within
//! its addresses only. The machine is left as it was found.
//!
//! Exits with 0, or the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const Rule = abi.NetRule;

const RTM_NEWLINK = 16;
const RTM_GETLINK = 18;
const RTM_NEWADDR = 20;
const RTM_DELADDR = 21;
const RTM_GETADDR = 22;
const RTM_NEWROUTE = 24;
const RTM_DELROUTE = 25;
const RTM_GETROUTE = 26;
const NLMSG_ERROR = 2;
const NLMSG_DONE = 3;
const F_REQUEST = 1;
const F_MULTI = 2;
const F_ACK = 4;
const F_DUMP = 0x300;
const F_REPLACE = 0x100;
const F_EXCL = 0x200;
const F_CREATE = 0x400;
const IFLA_IFNAME = 3;
const IFLA_MTU = 4;
const IFA_LOCAL = 2;
const RTA_DST = 1;
const RTA_GATEWAY = 5;
const RTA_OIF = 4;
const RT_TABLE_MAIN = 254;
/// `setresuid`'s "leave it".
const NONE: u64 = 0xFFFF_FFFF;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn ip(a: u8, b: u8, c: u8, d: u8) u32 {
    return @as(u32, a) << 24 | @as(u32, b) << 16 | @as(u32, c) << 8 | d;
}

fn netlinkSocket() u64 {
    return lib.syscall(Sys.socket, abi.AF.NETLINK, abi.SOCK.RAW | abi.SOCK.CLOEXEC, abi.NETLINK.ROUTE);
}

/// A request of `kind` with `body` (and attributes in it), sent to the kernel.
fn ask(fd: u64, kind: u16, flags: u16, seq: u32, body: []const u8) u64 {
    var buf: [256]u8 = @splat(0);
    std.mem.writeInt(u32, buf[0..4], @intCast(16 + body.len), .little);
    std.mem.writeInt(u16, buf[4..6], kind, .little);
    std.mem.writeInt(u16, buf[6..8], flags | F_REQUEST, .little);
    std.mem.writeInt(u32, buf[8..12], seq, .little);
    @memcpy(buf[16..][0..body.len], body);
    const kernel: abi.SockaddrNl = .{};
    return lib.syscall6(Sys.sendto, fd, @intFromPtr(&buf), 16 + body.len, 0, @intFromPtr(&kernel), @sizeOf(abi.SockaddrNl));
}

fn recv(fd: u64, buf: []u8, flags: u64) u64 {
    return lib.syscall6(Sys.recvfrom, fd, @intFromPtr(buf.ptr), buf.len, flags | abi.MSG.DONTWAIT, 0, 0);
}

/// The error an answer says (0: an acknowledgement); -1 if the next
/// datagram is not one, or for `seq` and `port`.
fn answerError(fd: u64, seq: u32, port: u32) i32 {
    var buf: [512]u8 = undefined;
    const n = recv(fd, &buf, 0);
    if (lib.isError(n) or n < 36) return -1;
    if (std.mem.readInt(u16, buf[4..6], .little) != NLMSG_ERROR) return -1;
    if (std.mem.readInt(u32, buf[8..12], .little) != seq or std.mem.readInt(u32, buf[12..16], .little) != port) return -1;
    return -std.mem.readInt(i32, buf[16..20], .little);
}

/// What a dump said: the messages of `kind` counted, and the attribute
/// `want` of the one whose index (at `index_at` in its body) is `which`.
const Seen = struct { count: usize = 0, done: bool = false, bad: bool = false, found: [64]u8 = undefined, found_len: usize = 0, flags_of: u32 = 0 };

fn readDump(fd: u64, kind: u16, seq: u32, port: u32, fixed: usize, index_at: usize, which: u32, want: u16) Seen {
    var s: Seen = .{};
    var buf: [4096]u8 = undefined;
    while (!s.done) {
        const n = recv(fd, &buf, 0);
        if (lib.isError(n)) {
            s.bad = true;
            return s;
        }
        var at: usize = 0;
        while (at + 16 <= n) {
            const len = std.mem.readInt(u32, buf[at..][0..4], .little);
            const t = std.mem.readInt(u16, buf[at + 4 ..][0..2], .little);
            const flags = std.mem.readInt(u16, buf[at + 6 ..][0..2], .little);
            if (len < 16 or at + len > n or std.mem.readInt(u32, buf[at + 8 ..][0..4], .little) != seq or
                std.mem.readInt(u32, buf[at + 12 ..][0..4], .little) != port or flags & F_MULTI == 0)
            {
                s.bad = true;
                return s;
            }
            if (t == NLMSG_DONE) {
                s.done = true;
                break;
            }
            if (t != kind) {
                s.bad = true;
                return s;
            }
            s.count += 1;
            const body = buf[at + 16 .. at + len];
            if (body.len >= fixed and std.mem.readInt(u32, body[index_at..][0..4], .little) == which) {
                if (kind == RTM_NEWLINK) s.flags_of = std.mem.readInt(u32, body[8..12], .little);
                if (kind == RTM_NEWADDR) s.flags_of = body[1]; // the prefix
                var a: usize = (fixed + 3) & ~@as(usize, 3);
                while (a + 4 <= body.len) {
                    const alen = std.mem.readInt(u16, body[a..][0..2], .little);
                    if (alen < 4 or a + alen > body.len) break;
                    if (std.mem.readInt(u16, body[a + 2 ..][0..2], .little) == want) {
                        s.found_len = alen - 4;
                        @memcpy(s.found[0..s.found_len], body[a + 4 .. a + alen]);
                    }
                    a += (alen + 3) & ~@as(u16, 3);
                }
            }
            at += (len + 3) & ~@as(u32, 3);
        }
    }
    return s;
}

fn addrBody(buf: []u8, index: u32, addr: u32, prefix: u8) []u8 {
    @memcpy(buf[0..8], &[_]u8{ abi.AF.INET, prefix, 0, 0, 0, 0, 0, 0 });
    std.mem.writeInt(u32, buf[4..8], index, .little);
    @memcpy(buf[8..12], &[_]u8{ 8, 0, IFA_LOCAL, 0 });
    std.mem.writeInt(u32, buf[12..16], addr, .big);
    return buf[0..16];
}

fn defaultRouteBody(buf: []u8, gw: u32) []u8 {
    @memcpy(buf[0..12], &[_]u8{ abi.AF.INET, 0, 0, 0, RT_TABLE_MAIN, 4, 0, 1, 0, 0, 0, 0 });
    if (gw == 0) return buf[0..12];
    @memcpy(buf[12..16], &[_]u8{ 8, 0, RTA_GATEWAY, 0 });
    std.mem.writeInt(u32, buf[16..20], gw, .big);
    return buf[0..20];
}

/// Set (or with `kind` RTM_DEL*, take away) and say what the answer was.
fn change(fd: u64, kind: u16, flags: u16, body: []const u8, port: u32) i32 {
    const seq: u32 = 1000 + kind;
    if (lib.isError(ask(fd, kind, flags | F_ACK, seq, body))) return -2;
    return answerError(fd, seq, port);
}

const RTMGRP_LINK = 0x1;
const RTMGRP_IPV4_IFADDR = 0x10;
const RTMGRP_IPV4_ROUTE = 0x40;

/// The next datagram of the listening socket `fd` is one message of
/// `kind` that nobody asked for (sequence and port 0), as long as the
/// datagram, with `attr` in it.
fn told(fd: u64, kind: u16, attr: []const u8) bool {
    var buf: [256]u8 = undefined;
    const n = recv(fd, &buf, 0);
    if (lib.isError(n) or n < 16) return false;
    if (std.mem.readInt(u32, buf[0..4], .little) != n or std.mem.readInt(u16, buf[4..6], .little) != kind) return false;
    if (std.mem.readInt(u32, buf[8..12], .little) != 0 or std.mem.readInt(u32, buf[12..16], .little) != 0) return false;
    return std.mem.indexOf(u8, buf[0..n], attr) != null;
}

fn portOf(fd: u64) u32 {
    var a: abi.SockaddrNl = .{ .family = 0 };
    var len: u32 = @sizeOf(abi.SockaddrNl);
    if (lib.syscall(Sys.getsockname, fd, @intFromPtr(&a), @intFromPtr(&len)) != 0) return 0;
    if (a.family != abi.AF.NETLINK or len != @sizeOf(abi.SockaddrNl)) return 0;
    return a.pid;
}

fn sockaddr(addr: u32, port: u16) abi.SockaddrIn {
    var a: abi.SockaddrIn = .{};
    std.mem.writeInt(u32, &a.addr, addr, .big);
    std.mem.writeInt(u16, &a.port, port, .big);
    return a;
}

/// The address a TCP connection to `addr` is made from; 0 if none can be
/// (`ENETUNREACH`). Given up at once, with a reset.
fn sourceFor(addr: u32) u32 {
    const fd = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.STREAM | abi.SOCK.NONBLOCK, 0);
    defer _ = lib.close(fd);
    const lin: abi.Linger = .{ .onoff = 1, .linger = 0 };
    _ = lib.syscall6(Sys.setsockopt, fd, abi.SOL.SOCKET, abi.SO.LINGER, @intFromPtr(&lin), @sizeOf(abi.Linger), 0);
    var a = sockaddr(addr, 9);
    const r = lib.syscall(Sys.connect, fd, @intFromPtr(&a), @sizeOf(abi.SockaddrIn));
    last_result = r;
    if (r != 0 and r != lib.err(.INPROGRESS)) return 0;
    var len: u32 = @sizeOf(abi.SockaddrIn);
    _ = lib.syscall(Sys.getsockname, fd, @intFromPtr(&a), @intFromPtr(&len));
    return std.mem.readInt(u32, &a.addr, .big);
}

/// What the last `connect` of `sourceFor` or `sendto` of `reaches`
/// returned: for the report of a failure.
var last_result: u64 = 0;

/// Whether a datagram to `addr` can be sent (not `ENETUNREACH`).
fn reaches(addr: u32) bool {
    const fd = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.DGRAM, 0);
    defer _ = lib.close(fd);
    const a = sockaddr(addr, 9);
    last_result = lib.syscall6(Sys.sendto, fd, @intFromPtr("x"), 1, 0, @intFromPtr(&a), @sizeOf(abi.SockaddrIn));
    return last_result == 1;
}

/// Somewhere off the subnet nobody answers for (TEST-NET-1).
const AWAY = ip(192, 0, 2, 1);

fn wait(child: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

fn grant(rules: []const Rule) u64 {
    return lib.syscall(Sys.myos_net, @intFromPtr(rules.ptr), rules.len, 0);
}

const HERE = ip(10, 0, 2, 15);
const GATEWAY = ip(10, 0, 2, 2);

pub fn main() noreturn {
    const pid: u32 = @intCast(lib.syscall(Sys.getpid, 0, 0, 0));
    // Sockets: of the two types, of no other, for route netlink and
    // device events only (`NETLINK_AUDIT`, 9, is none).
    expect(lib.syscall(Sys.socket, abi.AF.NETLINK, abi.SOCK.STREAM, 0) == lib.err(.SOCKTNOSUPPORT), 1);
    expect(lib.syscall(Sys.socket, abi.AF.NETLINK, abi.SOCK.RAW, 9) == lib.err(.PROTONOSUPPORT), 2);
    const dgram = lib.syscall(Sys.socket, abi.AF.NETLINK, abi.SOCK.DGRAM, 0);
    expect(!lib.isError(dgram), 3);
    _ = lib.close(dgram);
    const fd = netlinkSocket();
    expect(!lib.isError(fd), 4);
    // Ports: none until the first send or bind, then the process's; a
    // second socket gets one Linux would choose; one in use is refused.
    expect(portOf(fd) == 0, 5);
    const nl0: abi.SockaddrNl = .{};
    expect(lib.syscall(Sys.bind, fd, @intFromPtr(&nl0), @sizeOf(abi.SockaddrNl)) == 0, 6);
    const port = portOf(fd);
    expect(port == pid, 7);
    const other = netlinkSocket();
    expect(ask(other, RTM_GETLINK, F_DUMP, 1, &.{0}) == 17, 8);
    const other_port = portOf(other);
    expect(other_port >= 0x8000_0000 and other_port != port, 9);
    const taken: abi.SockaddrNl = .{ .pid = port };
    expect(lib.syscall(Sys.bind, other, @intFromPtr(&taken), @sizeOf(abi.SockaddrNl)) == lib.err(.INVAL), 10); // has one
    const third = netlinkSocket();
    expect(lib.syscall(Sys.bind, third, @intFromPtr(&taken), @sizeOf(abi.SockaddrNl)) == lib.err(.ADDRINUSE), 11);
    expect(lib.syscall(Sys.bind, third, @intFromPtr(&taken), 8) == lib.err(.INVAL), 12); // short
    _ = lib.close(third);
    _ = lib.close(other);

    // Nothing to read yet: EAGAIN, and poll says only writable.
    var buf: [4096]u8 = undefined;
    expect(recv(fd, &buf, 0) == lib.err(.AGAIN), 13);
    var pfd = [1]abi.PollFd{.{ .fd = @intCast(fd), .events = abi.POLL.IN | abi.POLL.OUT, .revents = 0 }};
    expect(lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, 0) == 1 and pfd[0].revents == abi.POLL.OUT, 14);

    // The links: lo (1) and eth0 (2), musl's way of asking.
    expect(ask(fd, RTM_GETLINK, F_DUMP, 2, &.{0}) == 17, 15);
    pfd[0].revents = 0;
    expect(lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, 0) == 1 and pfd[0].revents == abi.POLL.IN | abi.POLL.OUT, 16);
    var s = readDump(fd, RTM_NEWLINK, 2, port, 16, 4, 1, IFLA_IFNAME);
    expect(!s.bad and s.done and s.count == 2, 17);
    expect(std.mem.eql(u8, s.found[0..s.found_len], "lo\x00") and s.flags_of & 0x8 != 0, 18); // IFF_LOOPBACK
    expect(ask(fd, RTM_GETLINK, F_DUMP, 3, &.{0}) == 17, 19);
    s = readDump(fd, RTM_NEWLINK, 3, port, 16, 4, 2, IFLA_MTU);
    expect(s.found_len == 4 and std.mem.readInt(u32, s.found[0..4], .little) == 1500 and s.flags_of & 1 != 0, 20);
    // The addresses: 127.0.0.1/8 and 10.0.2.15/24 (glibc's way: padded).
    expect(ask(fd, RTM_GETADDR, F_DUMP, 4, &.{ abi.AF.INET, 0, 0, 0 }) == 20, 21);
    s = readDump(fd, RTM_NEWADDR, 4, port, 8, 4, 2, IFA_LOCAL);
    expect(!s.bad and s.count == 2 and s.found_len == 4 and std.mem.readInt(u32, s.found[0..4], .big) == HERE and s.flags_of == 24, 22);
    // IPv6: none.
    expect(ask(fd, RTM_GETADDR, F_DUMP, 5, &.{abi.AF.INET6}) == 17, 23);
    s = readDump(fd, RTM_NEWADDR, 5, port, 8, 4, 2, IFA_LOCAL);
    expect(s.done and s.count == 0, 24);
    // The routes: the default one through 10.0.2.2 among them.
    var rbody: [32]u8 = @splat(0);
    rbody[0] = abi.AF.INET;
    expect(ask(fd, RTM_GETROUTE, F_DUMP, 6, rbody[0..12]) == 28, 25);
    s = readDump(fd, 24, 6, port, 12, 8, 0, RTA_GATEWAY); // (index_at 8: the flags, 0 for a table's route)
    expect(!s.bad and s.count == 5, 26);
    // One link by name, and the route to one address.
    var lbody: [24]u8 = @splat(0);
    @memcpy(lbody[16..24], &[_]u8{ 9, 0, IFLA_IFNAME, 0, 'e', 't', 'h', '0' });
    var named: [28]u8 = @splat(0);
    @memcpy(named[0..24], &lbody);
    named[16] = 9;
    expect(ask(fd, RTM_GETLINK, 0, 7, named[0..25]) == 41, 27);
    var n = recv(fd, &buf, 0);
    expect(n == 108 and std.mem.readInt(u16, buf[4..6], .little) == RTM_NEWLINK and std.mem.readInt(u32, buf[20..24], .little) == 2, 28);
    @memcpy(rbody[0..2], &[_]u8{ abi.AF.INET, 32 });
    @memcpy(rbody[12..16], &[_]u8{ 8, 0, RTA_DST, 0 });
    std.mem.writeInt(u32, rbody[16..20], ip(8, 8, 8, 8), .big);
    expect(ask(fd, RTM_GETROUTE, 0, 8, rbody[0..20]) == 36, 29);
    n = recv(fd, &buf, 0);
    expect(!lib.isError(n) and std.mem.readInt(u16, buf[4..6], .little) == 24, 30);
    expect(std.mem.indexOf(u8, buf[0..n], &[_]u8{ 8, 0, RTA_GATEWAY, 0, 10, 0, 2, 2 }) != null, 31);
    expect(std.mem.indexOf(u8, buf[0..n], &[_]u8{ 8, 0, RTA_OIF, 0, 2, 0, 0, 0 }) != null, 32);

    // Errors: no single address to ask for, a type past the last, a link
    // that is not there; the request repeated after the error.
    expect(ask(fd, RTM_GETADDR, 0, 9, &.{ abi.AF.INET, 0, 0, 0, 0, 0, 0, 0 }) == 24, 33);
    n = recv(fd, &buf, 0);
    expect(n == 16 + 4 + 24 and -std.mem.readInt(i32, buf[16..20], .little) == @backingInt(abi.E.OPNOTSUPP), 34);
    expect(std.mem.readInt(u16, buf[24..26], .little) == RTM_GETADDR and std.mem.readInt(u32, buf[28..32], .little) == 9, 35);
    expect(ask(fd, 200, 0, 10, &.{0}) == 17 and answerError(fd, 10, port) == @backingInt(abi.E.OPNOTSUPP), 36);
    var nobody: [16]u8 = @splat(0);
    nobody[4] = 9;
    expect(ask(fd, RTM_GETLINK, 0, 11, &nobody) == 32 and answerError(fd, 11, port) == @backingInt(abi.E.NODEV), 37);
    // Malformed: a short body; an attribute longer than its message; no
    // answer at all for a message whose length is past what was sent.
    expect(change(fd, RTM_NEWADDR, F_CREATE, &.{ abi.AF.INET, 24, 0 }, port) == @backingInt(abi.E.INVAL), 38);
    var bad: [16]u8 = undefined;
    _ = addrBody(&bad, 2, HERE, 24);
    bad[8] = 60;
    expect(change(fd, RTM_NEWADDR, F_CREATE, &bad, port) == @backingInt(abi.E.INVAL), 39);
    var cut: [20]u8 = @splat(0);
    std.mem.writeInt(u32, cut[0..4], 64, .little);
    std.mem.writeInt(u16, cut[4..6], RTM_GETLINK, .little);
    std.mem.writeInt(u16, cut[6..8], F_REQUEST | F_DUMP, .little);
    const kernel: abi.SockaddrNl = .{};
    expect(lib.syscall6(Sys.sendto, fd, @intFromPtr(&cut), cut.len, 0, @intFromPtr(&kernel), @sizeOf(abi.SockaddrNl)) == 20, 40);
    expect(recv(fd, &buf, 0) == lib.err(.AGAIN), 41);
    // To another port: only the kernel answers.
    const elsewhere: abi.SockaddrNl = .{ .pid = 12345 };
    expect(lib.syscall6(Sys.sendto, fd, @intFromPtr(&cut), cut.len, 0, @intFromPtr(&elsewhere), @sizeOf(abi.SockaddrNl)) == lib.err(.CONNREFUSED), 42);

    // A short buffer: what fits, MSG_TRUNC said, the rest lost; with the
    // flag MSG_TRUNC the whole length; a look leaves it.
    expect(ask(fd, RTM_GETLINK, F_DUMP, 12, &.{0}) == 17, 43);
    const whole = recv(fd, buf[0..0], abi.MSG.PEEK | abi.MSG.TRUNC);
    expect(whole == 104 + 108 + 20, 44);
    var small: [16]u8 = undefined;
    var iov = abi.IoVec{ .base = @intFromPtr(&small), .len = small.len };
    var from: abi.SockaddrNl = .{ .family = 0, .pid = 99 };
    var msg: abi.MsgHdr = .{ .name = @intFromPtr(&from), .name_len = @sizeOf(abi.SockaddrNl), .iov = @intFromPtr(&iov), .iov_len = 1 };
    expect(lib.syscall(Sys.recvmsg, fd, @intFromPtr(&msg), abi.MSG.DONTWAIT) == 16, 45);
    expect(msg.flags & abi.MSG.TRUNC != 0 and from.family == abi.AF.NETLINK and from.pid == 0 and msg.name_len == 12, 46);
    expect(std.mem.readInt(u32, small[8..12], .little) == 12, 47);
    expect(recv(fd, &buf, 0) == lib.err(.AGAIN), 48);

    // Waiting: a thread that waits is answered by the send it waits for
    // (here: the answer is there before the call, so it does not wait);
    // a blocking receive with a timeout gives up with EAGAIN.
    const tv: abi.TimeVal = .{ .sec = 0, .usec = 20_000 };
    expect(lib.syscall6(Sys.setsockopt, fd, abi.SOL.SOCKET, abi.SO.RCVTIMEO, @intFromPtr(&tv), @sizeOf(abi.TimeVal), 0) == 0, 49);
    expect(lib.syscall6(Sys.recvfrom, fd, @intFromPtr(&buf), buf.len, 0, 0, 0) == lib.err(.AGAIN), 50);
    var value: u32 = 1;
    expect(lib.syscall6(Sys.setsockopt, fd, abi.SOL.NETLINK, abi.NETLINK.EXT_ACK, @intFromPtr(&value), 4, 0) == 0, 51);
    var got: u32 = 0;
    var got_len: u32 = 4;
    expect(lib.syscall6(Sys.getsockopt, fd, abi.SOL.SOCKET, abi.SO.PROTOCOL, @intFromPtr(&got), @intFromPtr(&got_len), 0) == 0 and got == 0, 52);
    expect(lib.syscall6(Sys.getsockopt, fd, abi.SOL.SOCKET, abi.SO.DOMAIN, @intFromPtr(&got), @intFromPtr(&got_len), 0) == 0 and got == abi.AF.NETLINK, 53);
    expect(lib.syscall(Sys.listen, fd, 1, 0) == lib.err(.OPNOTSUPP), 54);

    // Changes: the default route taken away (sockets cannot leave the
    // subnet), set again (they can); the address replaced (they send from
    // it), taken away (nothing but loopback), set again.
    var body: [32]u8 = undefined;
    // (Each said apart, with what the call returned: this check failed
    // once in CI right after the card's link went down and up, with
    // nothing to say which.)
    const away = reaches(AWAY);
    if (!away) lib.print("netlink: a datagram to 192.0.2.1 not sent: {d}\n", .{@as(i64, @bitCast(last_result))});
    expect(away, 55);
    const src = sourceFor(GATEWAY);
    if (src != HERE) lib.print("netlink: a connection to the gateway from 0x{x}: {d}\n", .{ src, @as(i64, @bitCast(last_result)) });
    expect(src == HERE, 106);
    // Two sockets that listen for changes, as .NET's NetworkChange and
    // network daemons do: one bound to the groups of addresses and routes
    // (and links), one that joined the addresses' group alone and has no
    // port. Each change below is told to those that listen for it, once,
    // as a message nobody asked for (sequence and port 0); a change
    // refused is not told.
    const mon = netlinkSocket();
    const groups: abi.SockaddrNl = .{ .groups = RTMGRP_LINK | RTMGRP_IPV4_IFADDR | RTMGRP_IPV4_ROUTE };
    expect(lib.syscall(Sys.bind, mon, @intFromPtr(&groups), @sizeOf(abi.SockaddrNl)) == 0, 110);
    const mon_addr = netlinkSocket();
    var group: u32 = 5; // RTNLGRP_IPV4_IFADDR
    expect(lib.syscall6(Sys.setsockopt, mon_addr, abi.SOL.NETLINK, abi.NETLINK.ADD_MEMBERSHIP, @intFromPtr(&group), 4, 0) == 0, 111);
    expect(recv(mon, &buf, 0) == lib.err(.AGAIN) and recv(mon_addr, &buf, 0) == lib.err(.AGAIN), 112);

    expect(change(fd, RTM_DELROUTE, 0, defaultRouteBody(&body, ip(10, 0, 2, 3)), port) == @backingInt(abi.E.SRCH), 56);
    expect(recv(mon, &buf, 0) == lib.err(.AGAIN), 113); // refused: nothing changed
    expect(change(fd, RTM_DELROUTE, 0, defaultRouteBody(&body, 0), port) == 0, 57);
    expect(told(mon, RTM_DELROUTE, &[_]u8{ 8, 0, RTA_GATEWAY, 0, 10, 0, 2, 2 }), 114);
    expect(recv(mon, &buf, 0) == lib.err(.AGAIN) and recv(mon_addr, &buf, 0) == lib.err(.AGAIN), 115); // once; not an address
    expect(!reaches(AWAY) and sourceFor(GATEWAY) == HERE, 58);
    expect(change(fd, RTM_DELROUTE, 0, defaultRouteBody(&body, 0), port) == @backingInt(abi.E.SRCH), 59);
    expect(change(fd, RTM_NEWROUTE, F_CREATE | F_EXCL, defaultRouteBody(&body, ip(10, 0, 3, 1)), port) == @backingInt(abi.E.NETUNREACH), 60);
    expect(change(fd, RTM_NEWROUTE, F_CREATE | F_EXCL, defaultRouteBody(&body, GATEWAY), port) == 0, 61);
    expect(told(mon, RTM_NEWROUTE, &[_]u8{ 8, 0, RTA_GATEWAY, 0, 10, 0, 2, 2 }), 116);
    expect(reaches(AWAY), 62);
    expect(change(fd, RTM_NEWROUTE, F_CREATE | F_EXCL, defaultRouteBody(&body, GATEWAY), port) == @backingInt(abi.E.EXIST), 63);
    expect(change(fd, RTM_NEWADDR, F_CREATE | F_EXCL, addrBody(&body, 2, ip(10, 0, 2, 77), 24), port) == @backingInt(abi.E.BUSY), 64);
    expect(recv(mon, &buf, 0) == lib.err(.AGAIN), 117);
    expect(change(fd, RTM_NEWADDR, F_CREATE | F_REPLACE, addrBody(&body, 2, ip(10, 0, 2, 77), 24), port) == 0, 65);
    // The old address gone and the new one come, to both; then the routes
    // that go with each (the subnet's and the local one), to the first.
    for ([_]u64{ mon, mon_addr }) |m| {
        expect(told(m, RTM_DELADDR, &[_]u8{ 8, 0, IFA_LOCAL, 0, 10, 0, 2, 15 }), 118);
        expect(told(m, RTM_NEWADDR, &[_]u8{ 8, 0, IFA_LOCAL, 0, 10, 0, 2, 77 }), 119);
    }
    expect(recv(mon_addr, &buf, 0) == lib.err(.AGAIN), 120);
    expect(told(mon, RTM_DELROUTE, &[_]u8{ 8, 0, RTA_DST, 0, 10, 0, 2, 0 }) and told(mon, RTM_DELROUTE, &[_]u8{ 8, 0, RTA_DST, 0, 10, 0, 2, 15 }), 121);
    expect(told(mon, RTM_NEWROUTE, &[_]u8{ 8, 0, RTA_DST, 0, 10, 0, 2, 0 }) and told(mon, RTM_NEWROUTE, &[_]u8{ 8, 0, RTA_DST, 0, 10, 0, 2, 77 }), 122);
    expect(recv(mon, &buf, 0) == lib.err(.AGAIN), 123);
    // Not listening any more: nothing comes.
    expect(lib.close(mon_addr) == 0, 124);
    expect(sourceFor(GATEWAY) == ip(10, 0, 2, 77) and reaches(AWAY), 66); // (the gateway stayed: on the subnet)
    expect(ask(fd, RTM_GETADDR, F_DUMP, 13, &.{abi.AF.INET}) == 17, 67);
    s = readDump(fd, RTM_NEWADDR, 13, port, 8, 4, 2, IFA_LOCAL);
    expect(s.count == 2 and std.mem.readInt(u32, s.found[0..4], .big) == ip(10, 0, 2, 77), 68);
    expect(change(fd, RTM_DELADDR, 0, addrBody(&body, 2, HERE, 24), port) == @backingInt(abi.E.ADDRNOTAVAIL), 69);
    expect(change(fd, RTM_DELADDR, 0, addrBody(&body, 2, ip(10, 0, 2, 77), 24), port) == 0, 70);
    // The address gone, and its routes with it, the default one too.
    expect(told(mon, RTM_DELADDR, &[_]u8{ 8, 0, IFA_LOCAL, 0, 10, 0, 2, 77 }), 125);
    expect(told(mon, RTM_DELROUTE, &[_]u8{ 8, 0, RTA_GATEWAY, 0, 10, 0, 2, 2 }), 126);
    expect(told(mon, RTM_DELROUTE, &[_]u8{ 8, 0, RTA_DST, 0, 10, 0, 2, 0 }) and told(mon, RTM_DELROUTE, &[_]u8{ 8, 0, RTA_DST, 0, 10, 0, 2, 77 }), 127);
    expect(recv(mon, &buf, 0) == lib.err(.AGAIN), 128);
    expect(lib.close(mon) == 0, 129);
    expect(sourceFor(GATEWAY) == 0 and !reaches(AWAY) and reaches(ip(127, 0, 0, 1)), 71);
    expect(ask(fd, RTM_GETADDR, F_DUMP, 14, &.{abi.AF.INET}) == 17, 72);
    s = readDump(fd, RTM_NEWADDR, 14, port, 8, 4, 2, IFA_LOCAL);
    expect(s.done and s.count == 1, 73);
    expect(change(fd, RTM_DELADDR, 0, addrBody(&body, 1, ip(127, 0, 0, 1), 8), port) == @backingInt(abi.E.OPNOTSUPP), 74);
    expect(change(fd, RTM_NEWADDR, F_CREATE | F_EXCL, addrBody(&body, 2, HERE, 24), port) == 0, 75);
    expect(change(fd, RTM_NEWROUTE, F_CREATE | F_EXCL, defaultRouteBody(&body, GATEWAY), port) == 0, 76);
    expect(reaches(AWAY) and sourceFor(GATEWAY) == HERE, 77);
    // Changing a link: not here.
    expect(change(fd, RTM_NEWLINK, 0, &@as([16]u8, @splat(0)), port) == @backingInt(abi.E.OPNOTSUPP), 78);
    // A batch: an acknowledgement and a dump, answered in order.
    var batch: [64]u8 = @splat(0);
    std.mem.writeInt(u32, batch[0..4], 36, .little);
    std.mem.writeInt(u16, batch[4..6], RTM_NEWROUTE, .little);
    std.mem.writeInt(u16, batch[6..8], F_REQUEST | F_ACK | F_CREATE | F_REPLACE, .little);
    std.mem.writeInt(u32, batch[8..12], 20, .little);
    @memcpy(batch[16..36], defaultRouteBody(&body, GATEWAY));
    std.mem.writeInt(u32, batch[36..40], 17, .little);
    std.mem.writeInt(u16, batch[40..42], RTM_GETLINK, .little);
    std.mem.writeInt(u16, batch[42..44], F_REQUEST | F_DUMP, .little);
    std.mem.writeInt(u32, batch[44..48], 21, .little);
    expect(lib.syscall6(Sys.sendto, fd, @intFromPtr(&batch), 53, 0, @intFromPtr(&kernel), @sizeOf(abi.SockaddrNl)) == 53, 79);
    expect(answerError(fd, 20, port) == 0, 80);
    s = readDump(fd, RTM_NEWLINK, 21, port, 16, 4, 1, IFLA_IFNAME);
    expect(s.done and s.count == 2, 81);

    // Who may not: another user (EPERM), also on a socket root opened; a
    // socket another user opened, even when root sends on it; a network
    // grant without the right (EACCES), and one with it, within its
    // addresses only. Reading needs nothing.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        expect(lib.syscall(Sys.setresuid, NONE, 1000, 0) == 0, 82);
        const mine = netlinkSocket();
        const mine_port = blk: {
            _ = lib.syscall(Sys.bind, mine, @intFromPtr(&nl0), @sizeOf(abi.SockaddrNl));
            break :blk portOf(mine);
        };
        expect(ask(mine, RTM_GETLINK, F_DUMP, 30, &.{0}) == 17, 83);
        expect(readDump(mine, RTM_NEWLINK, 30, mine_port, 16, 4, 1, IFLA_IFNAME).count == 2, 84);
        expect(change(mine, RTM_DELROUTE, 0, defaultRouteBody(&body, 0), mine_port) == @backingInt(abi.E.PERM), 85);
        expect(change(fd, RTM_DELROUTE, 0, defaultRouteBody(&body, 0), port) == @backingInt(abi.E.PERM), 86);
        expect(change(mine, RTM_NEWLINK, 0, &@as([16]u8, @splat(0)), mine_port) == @backingInt(abi.E.PERM), 87);
        expect(lib.syscall(Sys.setresuid, NONE, 0, NONE) == 0, 88);
        expect(change(mine, RTM_DELROUTE, 0, defaultRouteBody(&body, 0), mine_port) == @backingInt(abi.E.PERM), 89);
        lib.exit(0);
    }
    expect(wait(child) == 0, 90);
    const confined = lib.syscall(Sys.fork, 0, 0, 0);
    if (confined == 0) {
        // A grant that reaches neither of the machine's addresses: one
        // remote subnet, one port.
        const remote = Rule{ .actions = Rule.CONNECT, .addr = .{ 192, 168, 7, 0 }, .prefix = 24, .port_min = 80, .port_max = 80 };
        expect(grant(&.{remote}) == 0, 91);
        // Reading needs nothing, even with a grant: the dumps show every
        // interface and every address, those the grant does not reach
        // too, the grant confining its actions, not its view.
        expect(ask(fd, RTM_GETLINK, F_DUMP, 31, &.{0}) == 17, 107);
        expect(readDump(fd, RTM_NEWLINK, 31, port, 16, 4, 1, IFLA_IFNAME).count == 2, 108);
        expect(ask(fd, RTM_GETADDR, F_DUMP, 32, &.{abi.AF.INET}) == 17, 130);
        const seen = readDump(fd, RTM_NEWADDR, 32, port, 8, 4, 2, IFA_LOCAL);
        expect(!seen.bad and seen.count == 2 and seen.found_len == 4 and std.mem.readInt(u32, seen.found[0..4], .big) == HERE, 131);
        expect(change(fd, RTM_DELROUTE, 0, defaultRouteBody(&body, 0), port) == @backingInt(abi.E.ACCES), 92);
        expect(change(fd, RTM_NEWADDR, F_CREATE | F_REPLACE, addrBody(&body, 2, HERE, 24), port) == @backingInt(abi.E.ACCES), 93);
        lib.exit(0);
    }
    expect(wait(confined) == 0, 94);
    const lan = lib.syscall(Sys.fork, 0, 0, 0);
    if (lan == 0) {
        const subnet = Rule{ .actions = Rule.CONFIGURE, .addr = .{ 10, 0, 2, 0 }, .prefix = 24, .port_min = 0, .port_max = 0 };
        expect(grant(&.{subnet}) == 0, 95);
        // Its own address again: allowed (and EEXIST); the default route
        // (all addresses): not.
        expect(change(fd, RTM_NEWADDR, F_CREATE | F_EXCL, addrBody(&body, 2, HERE, 24), port) == @backingInt(abi.E.EXIST), 96);
        expect(change(fd, RTM_NEWADDR, F_CREATE | F_EXCL, addrBody(&body, 2, ip(192, 168, 0, 1), 24), port) == @backingInt(abi.E.ACCES), 97);
        expect(change(fd, RTM_DELROUTE, 0, defaultRouteBody(&body, 0), port) == @backingInt(abi.E.ACCES), 98);
        lib.exit(0);
    }
    expect(wait(lan) == 0, 99);
    // The same through ioctl on any socket (if_nametoindex, if_indextoname).
    var ifr: [40]u8 = @splat(0);
    @memcpy(ifr[0..4], "eth0");
    expect(lib.syscall(Sys.ioctl, fd, 0x8933, @intFromPtr(&ifr)) == 0 and std.mem.readInt(u32, ifr[16..20], .little) == 2, 102); // SIOCGIFINDEX
    expect(lib.syscall(Sys.ioctl, fd, 0x8915, @intFromPtr(&ifr)) == 0 and std.mem.readInt(u32, ifr[20..24], .big) == HERE, 103); // SIOCGIFADDR
    @memset(ifr[0..16], 0);
    std.mem.writeInt(u32, ifr[16..20], 1, .little);
    expect(lib.syscall(Sys.ioctl, fd, 0x8910, @intFromPtr(&ifr)) == 0 and std.mem.eql(u8, ifr[0..3], "lo\x00"), 104); // SIOCGIFNAME
    std.mem.writeInt(u32, ifr[16..20], 7, .little);
    expect(lib.syscall(Sys.ioctl, fd, 0x8910, @intFromPtr(&ifr)) == lib.err(.NODEV), 105);
    // As it was.
    expect(reaches(AWAY) and sourceFor(GATEWAY) == HERE, 100);
    expect(lib.close(fd) == 0, 101);
    lib.exit(0);
}
