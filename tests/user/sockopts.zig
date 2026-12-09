//! `/test/sockopts`: the keepalive times and `listen`'s backlog.
//!
//! - `TCP_KEEPIDLE`, `TCP_KEEPINTVL`, `TCP_KEEPCNT`: Linux's defaults, set
//!   and read back, what is refused, and a connection accepted has its
//!   listener's (with `SO_KEEPALIVE`);
//! - `listen(fd, n)`: `n` connections wait to be accepted and no more;
//!   one more comes through once one is accepted; asked for again, the
//!   queue is longer;
//! - local ports: `ip_local_port_range`, odd ones for `listen`, even ones
//!   for `connect`, none twice to one peer, and `EADDRNOTAVAIL` for a
//!   bound port whose four ends are taken.
//!
//! (That a quiet connection is probed and a dead one given up is the
//! kernel's own test, which can make a peer fall silent.)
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
const AF = abi.AF;
const SOCK = abi.SOCK;
const TCP = abi.TCP;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn option(fd: u64, level: u64, name: u64) ?u32 {
    var value: u32 = 0xFFFF_FFFF;
    var len: u32 = 4;
    if (lib.syscall6(Sys.getsockopt, fd, level, name, @intFromPtr(&value), @intFromPtr(&len), 0) != 0) return null;
    return value;
}

fn setOption(fd: u64, level: u64, name: u64, value: u32) u64 {
    return lib.syscall6(Sys.setsockopt, fd, level, name, @intFromPtr(&value), 4, 0);
}

fn sockaddr(port: u16) abi.SockaddrIn {
    var a: abi.SockaddrIn = .{ .addr = .{ 127, 0, 0, 1 } };
    std.mem.writeInt(u16, &a.port, port, .big);
    return a;
}

fn portOf(fd: u64) u16 {
    var a: abi.SockaddrIn = .{};
    var len: u32 = @sizeOf(abi.SockaddrIn);
    expect(lib.syscall(Sys.getsockname, fd, @intFromPtr(&a), @intFromPtr(&len)) == 0, 900);
    return std.mem.readInt(u16, &a.port, .big);
}

fn listener(backlog: u64) u64 {
    const fd = lib.syscall(Sys.socket, AF.INET, SOCK.STREAM, 0);
    const any = sockaddr(0);
    expect(lib.syscall(Sys.bind, fd, @intFromPtr(&any), @sizeOf(abi.SockaddrIn)) == 0 and lib.syscall(Sys.listen, fd, backlog, 0) == 0, 901);
    return fd;
}

/// A connection to `port` that does not wait: the socket, to be asked
/// later whether it opened.
fn connecting(port: u16) u64 {
    const fd = lib.syscall(Sys.socket, AF.INET, SOCK.STREAM | SOCK.NONBLOCK, 0);
    const to = sockaddr(port);
    const rc = lib.syscall(Sys.connect, fd, @intFromPtr(&to), @sizeOf(abi.SockaddrIn));
    expect(rc == 0 or rc == lib.err(.INPROGRESS), 902);
    return fd;
}

/// Whether the connection `fd` is open within `ms` milliseconds.
fn opened(fd: u64, ms: u64) bool {
    var polled: abi.PollFd = .{ .fd = @intCast(fd), .events = abi.POLL.OUT, .revents = 0 };
    if (lib.syscall(Sys.poll, @intFromPtr(&polled), 1, ms) != 1) return false;
    return polled.revents & abi.POLL.OUT != 0 and option(fd, abi.SOL.SOCKET, abi.SO.ERROR) == 0;
}

pub fn main() noreturn {
    // --- The keepalive times.
    const l = listener(4);
    expect(option(l, abi.IPPROTO.TCP, TCP.KEEPIDLE) == 7200 and option(l, abi.IPPROTO.TCP, TCP.KEEPINTVL) == 75 and option(l, abi.IPPROTO.TCP, TCP.KEEPCNT) == 9, 1);
    expect(setOption(l, abi.IPPROTO.TCP, TCP.KEEPIDLE, 60) == 0 and setOption(l, abi.IPPROTO.TCP, TCP.KEEPINTVL, 10) == 0 and setOption(l, abi.IPPROTO.TCP, TCP.KEEPCNT, 3) == 0, 2);
    expect(option(l, abi.IPPROTO.TCP, TCP.KEEPIDLE) == 60 and option(l, abi.IPPROTO.TCP, TCP.KEEPINTVL) == 10 and option(l, abi.IPPROTO.TCP, TCP.KEEPCNT) == 3, 3);
    // What Linux refuses too: no time at all, more than 32767 seconds,
    // no probe, more than 127.
    expect(setOption(l, abi.IPPROTO.TCP, TCP.KEEPIDLE, 0) == lib.err(.INVAL) and setOption(l, abi.IPPROTO.TCP, TCP.KEEPIDLE, 32768) == lib.err(.INVAL), 4);
    expect(setOption(l, abi.IPPROTO.TCP, TCP.KEEPINTVL, 0) == lib.err(.INVAL) and setOption(l, abi.IPPROTO.TCP, TCP.KEEPINTVL, 40000) == lib.err(.INVAL), 5);
    expect(setOption(l, abi.IPPROTO.TCP, TCP.KEEPCNT, 0) == lib.err(.INVAL) and setOption(l, abi.IPPROTO.TCP, TCP.KEEPCNT, 128) == lib.err(.INVAL), 6);
    expect(setOption(l, abi.IPPROTO.TCP, TCP.KEEPIDLE, 32767) == 0 and setOption(l, abi.IPPROTO.TCP, TCP.KEEPCNT, 127) == 0, 7);
    expect(setOption(l, abi.IPPROTO.TCP, TCP.KEEPIDLE, 60) == 0 and setOption(l, abi.IPPROTO.TCP, TCP.KEEPCNT, 3) == 0, 8);
    expect(setOption(l, abi.SOL.SOCKET, abi.SO.KEEPALIVE, 1) == 0, 9);
    // A connection accepted has its listener's; the one that connected its own.
    const port = portOf(l);
    const c = connecting(port);
    expect(opened(c, 5000), 10);
    const s = lib.syscall6(Sys.accept4, l, 0, 0, 0, 0, 0);
    expect(!lib.isError(s), 11);
    expect(option(s, abi.SOL.SOCKET, abi.SO.KEEPALIVE) == 1 and option(s, abi.IPPROTO.TCP, TCP.KEEPIDLE) == 60, 12);
    expect(option(s, abi.IPPROTO.TCP, TCP.KEEPINTVL) == 10 and option(s, abi.IPPROTO.TCP, TCP.KEEPCNT) == 3, 13);
    expect(option(c, abi.SOL.SOCKET, abi.SO.KEEPALIVE) == 0 and option(c, abi.IPPROTO.TCP, TCP.KEEPIDLE) == 7200, 14);
    // On a connection, too, and it goes on working.
    expect(setOption(c, abi.SOL.SOCKET, abi.SO.KEEPALIVE, 1) == 0 and setOption(c, abi.IPPROTO.TCP, TCP.KEEPIDLE, 5) == 0, 15);
    var buf: [8]u8 = undefined;
    expect(lib.syscall(Sys.write, c, @intFromPtr("alive"), 5) == 5 and lib.read(s, &buf) == 5, 16);
    expect(lib.close(c) == 0 and lib.close(s) == 0 and lib.close(l) == 0, 17);

    // --- The backlog: two wait to be accepted, a third does not get in.
    const small = listener(2);
    const small_port = portOf(small);
    const first = connecting(small_port);
    const second = connecting(small_port);
    expect(opened(first, 5000) and opened(second, 5000), 20);
    const third = connecting(small_port);
    expect(!opened(third, 300), 21); // nobody answers it: the queue is full
    // One accepted makes room: its next try gets in (a SYN is sent again
    // after a second).
    const a1 = lib.syscall6(Sys.accept4, small, 0, 0, 0, 0, 0);
    expect(!lib.isError(a1), 22);
    expect(opened(third, 10_000), 23);
    // Asked for again, longer: more wait at once.
    expect(lib.syscall(Sys.listen, small, 16, 0) == 0, 24);
    var more: [10]u64 = undefined;
    for (&more) |*fd| fd.* = connecting(small_port);
    for (more) |fd| expect(opened(fd, 5000), 25);
    // A queue no longer than Linux's own limit, however much is asked for.
    expect(lib.syscall(Sys.listen, small, 1_000_000, 0) == 0, 26);
    for (more) |fd| expect(lib.close(fd) == 0, 27);
    expect(lib.close(first) == 0 and lib.close(second) == 0 and lib.close(third) == 0 and lib.close(a1) == 0, 28);
    expect(lib.close(small) == 0, 29);

    // --- Local ports (as Linux's `__inet_hash_connect`): the range
    // `ip_local_port_range` tells; connections to one peer take even
    // ports, each on from the last, none twice; a port bound to that
    // already has a connection to the peer is `EADDRNOTAVAIL`.
    var range: [32]u8 = undefined;
    const rf = lib.open("/proc/sys/net/ipv4/ip_local_port_range");
    expect(!lib.isError(rf), 30);
    const rn = lib.read(rf, &range);
    expect(rn == 12 and std.mem.eql(u8, range[0..12], "32768\t60999\n"), 31);
    expect(lib.close(rf) == 0, 32);
    const peer = listener(64);
    const peer_port = portOf(peer);
    expect(peer_port % 2 == 1 and peer_port >= 32768 and peer_port <= 60999, 33); // `listen`: odd
    var conns: [32]u64 = undefined;
    var ports: [32]u16 = undefined;
    for (&conns, &ports, 0..) |*fd, *p, i| {
        fd.* = connecting(peer_port);
        expect(opened(fd.*, 5000), 34);
        p.* = portOf(fd.*);
        expect(p.* % 2 == 0 and p.* >= 32768 and p.* <= 60999, 35);
        for (ports[0..i]) |q| expect(q != p.*, 36);
        const accepted = lib.syscall6(Sys.accept4, peer, 0, 0, 0, 0, 0);
        expect(!lib.isError(accepted) and lib.close(accepted) == 0, 37);
    }
    // Two sockets bound to one port, to the same peer: the second
    // connection would have the first's four ends.
    const one = lib.syscall(Sys.socket, AF.INET, SOCK.STREAM, 0);
    const two = lib.syscall(Sys.socket, AF.INET, SOCK.STREAM, 0);
    expect(setOption(one, abi.SOL.SOCKET, abi.SO.REUSEADDR, 1) == 0 and setOption(two, abi.SOL.SOCKET, abi.SO.REUSEADDR, 1) == 0, 38);
    const from = sockaddr(61234); // (outside the range: nobody else has it)
    expect(lib.syscall(Sys.bind, one, @intFromPtr(&from), @sizeOf(abi.SockaddrIn)) == 0 and lib.syscall(Sys.bind, two, @intFromPtr(&from), @sizeOf(abi.SockaddrIn)) == 0, 39);
    const to = sockaddr(peer_port);
    expect(lib.syscall(Sys.connect, one, @intFromPtr(&to), @sizeOf(abi.SockaddrIn)) == 0, 40);
    expect(lib.syscall(Sys.connect, two, @intFromPtr(&to), @sizeOf(abi.SockaddrIn)) == lib.err(.ADDRNOTAVAIL), 41);
    for (conns) |fd| expect(lib.close(fd) == 0, 42);
    expect(lib.close(one) == 0 and lib.close(two) == 0 and lib.close(peer) == 0, 43);

    lib.exit(0);
}
