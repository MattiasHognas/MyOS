//! `/test/packet`: packet sockets (`AF_PACKET`) and an interface beside
//! the stack's, against the test kernel's `test0`
//! (`tests/kernel/link_cases.zig`), which answers every frame sent
//! through it with the same frame, its addresses swapped. The interface
//! through `ioctl` (its number, address, flags; brought up) and in route
//! netlink's dump; a raw socket for every protocol and one for a single
//! EtherType, a frame sent and its answer taken with where it came from;
//! a datagram socket, whose header the kernel makes and takes off;
//! readiness; what a socket of one protocol does not get; errors. And
//! IPv4's raw socket of protocol 255 (`IPPROTO_RAW`), as a DHCP client
//! such as `udhcpc` opens one for the interface's `ioctl`s: a datagram whose header
//! the program wrote sent over the loopback to a UDP socket, with what
//! the kernel fills in; the options and names it has. And a raw ICMP
//! socket, as a `ping` run as user 0 opens one: an echo request over
//! the loopback, its reply taken with the IP header first.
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

/// `test0`'s interface number, as `SIOCGIFINDEX` tells it.
var test0_index: i32 = 0;
const MAC = [6]u8{ 0x02, 0x00, 0x00, 0x00, 0x00, 0x40 };
const PEER = [6]u8{ 0x02, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE };
const PROTO: u16 = 0x88B5; // IEEE's local experimental EtherType
const OTHER: u16 = 0x88B6;
const NONE: u64 = 0xFFFF_FFFF;

const SIOCGIFFLAGS = 0x8913;
const SIOCSIFFLAGS = 0x8914;
const SIOCGIFHWADDR = 0x8927;
const SIOCGIFINDEX = 0x8933;
const IFF_UP = 0x1;
const IFF_RUNNING = 0x40;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn htons(v: u16) u16 {
    return std.mem.nativeToBig(u16, v);
}

fn ifreq(fd: u64, request: u64, r: *[40]u8) u64 {
    return lib.syscall(Sys.ioctl, fd, request, @intFromPtr(r));
}

fn named(name: []const u8) [40]u8 {
    var r: [40]u8 = @splat(0);
    @memcpy(r[0..name.len], name);
    return r;
}

fn packetSocket(kind: u64, proto: u16) u64 {
    return lib.syscall(Sys.socket, abi.AF.PACKET, kind | abi.SOCK.CLOEXEC, htons(proto));
}

fn bindTo(fd: u64, proto: u16, index: i32) u64 {
    const a: abi.SockaddrLl = .{ .protocol = htons(proto), .ifindex = index };
    return lib.syscall(Sys.bind, fd, @intFromPtr(&a), @sizeOf(abi.SockaddrLl));
}

/// A frame from `PEER`'s side to `test0` of `proto`, its payload `tag`.
fn frame(buf: []u8, proto: u16, tag: []const u8) []u8 {
    @memcpy(buf[0..6], &MAC);
    @memcpy(buf[6..12], &PEER);
    std.mem.writeInt(u16, buf[12..14], proto, .big);
    @memcpy(buf[14..][0..tag.len], tag);
    return buf[0 .. 14 + tag.len];
}

fn readable(fd: u64, ms: i64) bool {
    var p: abi.PollFd = .{ .fd = @intCast(fd), .events = abi.POLL.IN, .revents = 0 };
    const n = lib.syscall(Sys.poll, @intFromPtr(&p), 1, @bitCast(ms));
    return n == 1 and p.revents & abi.POLL.IN != 0;
}

pub fn main() noreturn {
    run();
    _ = lib.syscall(Sys.exit_group, 0, 0, 0);
    unreachable;
}

fn run() void {
    const udp = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.DGRAM | abi.SOCK.CLOEXEC, 0);
    expect(!lib.isError(udp), 1);

    // The interface through ioctl: its number, address and flags, down.
    var r = named("test0");
    expect(ifreq(udp, SIOCGIFINDEX, &r) == 0, 2);
    // A number after the stack's own (`lo` 1, `eth0` 2).
    test0_index = std.mem.readInt(i32, r[16..20], .little);
    expect(test0_index > 2, 2);
    r = named("test0");
    expect(ifreq(udp, SIOCGIFHWADDR, &r) == 0 and std.mem.readInt(u16, r[16..18], .little) == 1 and std.mem.eql(u8, r[18..24], &MAC), 3);
    r = named("test0");
    expect(ifreq(udp, SIOCGIFFLAGS, &r) == 0 and std.mem.readInt(u16, r[16..18], .little) & IFF_UP == 0, 4);

    // A socket while it is down: sending is ENETDOWN.
    const raw = packetSocket(abi.SOCK.RAW, abi.ETH_P_ALL);
    expect(!lib.isError(raw), 10);
    expect(bindTo(raw, abi.ETH_P_ALL, test0_index) == 0, 11);
    var buf: [256]u8 = undefined;
    const f1 = frame(&buf, PROTO, "first");
    expect(lib.syscall6(Sys.sendto, raw, @intFromPtr(f1.ptr), f1.len, 0, 0, 0) == lib.err(.NETDOWN), 12);

    // Brought up: up and running.
    r = named("test0");
    std.mem.writeInt(u16, r[16..18], IFF_UP, .little);
    expect(ifreq(udp, SIOCSIFFLAGS, &r) == 0, 13);
    r = named("test0");
    expect(ifreq(udp, SIOCGIFFLAGS, &r) == 0 and std.mem.readInt(u16, r[16..18], .little) & (IFF_UP | IFF_RUNNING) == IFF_UP | IFF_RUNNING, 14);
    // An interface there is none of.
    r = named("nosuch0");
    std.mem.writeInt(u16, r[16..18], IFF_UP, .little);
    expect(ifreq(udp, SIOCSIFFLAGS, &r) == lib.err(.NODEV), 15);

    // Route netlink lists it after the others.
    expect(listed(), 20);

    // A raw socket for every protocol: the frame sent comes back as an
    // answer, whole, with where it came from.
    const sock2 = packetSocket(abi.SOCK.RAW, PROTO);
    expect(!lib.isError(sock2), 30);
    expect(bindTo(sock2, 0, test0_index) == 0, 31); // (the socket's protocol kept)
    const other = packetSocket(abi.SOCK.RAW, OTHER);
    expect(!lib.isError(other), 32);
    expect(!readable(raw, 0), 33);
    expect(lib.syscall6(Sys.sendto, raw, @intFromPtr(f1.ptr), f1.len, 0, 0, 0) == f1.len, 34);
    expect(readable(raw, 1000), 35);
    var got: [256]u8 = undefined;
    var from: abi.SockaddrLl = .{};
    var from_len: u32 = @sizeOf(abi.SockaddrLl);
    const n = lib.syscall6(Sys.recvfrom, raw, @intFromPtr(&got), got.len, 0, @intFromPtr(&from), @intFromPtr(&from_len));
    expect(n == f1.len, 36);
    expect(std.mem.eql(u8, got[0..6], &PEER) and std.mem.eql(u8, got[6..12], &MAC) and std.mem.eql(u8, got[14..19], "first"), 37);
    expect(from_len == 18 and from.family == abi.AF.PACKET and from.protocol == htons(PROTO) and from.ifindex == test0_index, 38);
    expect(from.hatype == abi.ARPHRD_ETHER and from.halen == 6 and std.mem.eql(u8, from.addr[0..6], &MAC), 39);
    // To PEER's address, not test0's: another host's.
    expect(from.pkttype == abi.PACKET.OTHERHOST, 40);
    // The socket of that one EtherType got it too; the other's did not.
    expect(lib.syscall6(Sys.recvfrom, sock2, @intFromPtr(&got), got.len, abi.MSG.DONTWAIT, 0, 0) == f1.len, 41);
    expect(lib.syscall6(Sys.recvfrom, other, @intFromPtr(&got), got.len, abi.MSG.DONTWAIT, 0, 0) == lib.err(.AGAIN), 42);
    // Nothing more: EAGAIN.
    expect(lib.syscall6(Sys.recvfrom, raw, @intFromPtr(&got), got.len, abi.MSG.DONTWAIT, 0, 0) == lib.err(.AGAIN), 43);

    // Peeking leaves it, a short buffer is cut (MSG_TRUNC: the whole length).
    expect(lib.syscall6(Sys.sendto, raw, @intFromPtr(f1.ptr), f1.len, 0, 0, 0) == f1.len, 50);
    expect(readable(raw, 1000), 51);
    expect(lib.syscall6(Sys.recvfrom, raw, @intFromPtr(&got), 4, abi.MSG.PEEK | abi.MSG.TRUNC, 0, 0) == f1.len, 52);
    expect(lib.syscall6(Sys.recvfrom, raw, @intFromPtr(&got), 4, 0, 0, 0) == 4, 53);
    expect(lib.syscall6(Sys.recvfrom, raw, @intFromPtr(&got), got.len, abi.MSG.DONTWAIT, 0, 0) == lib.err(.AGAIN), 54);
    _ = lib.syscall6(Sys.recvfrom, sock2, @intFromPtr(&got), got.len, abi.MSG.DONTWAIT, 0, 0);

    // A datagram socket: the kernel makes the header from the address and
    // takes it off what comes.
    const dgram = packetSocket(abi.SOCK.DGRAM, PROTO);
    expect(!lib.isError(dgram), 60);
    expect(bindTo(dgram, PROTO, test0_index) == 0, 61);
    var to: abi.SockaddrLl = .{ .protocol = htons(PROTO), .ifindex = test0_index, .halen = 6 };
    @memcpy(to.addr[0..6], &PEER);
    expect(lib.syscall6(Sys.sendto, dgram, @intFromPtr("second"), 6, 0, @intFromPtr(&to), @sizeOf(abi.SockaddrLl)) == 6, 62);
    expect(readable(dgram, 1000), 63);
    from_len = @sizeOf(abi.SockaddrLl);
    expect(lib.syscall6(Sys.recvfrom, dgram, @intFromPtr(&got), got.len, 0, @intFromPtr(&from), @intFromPtr(&from_len)) == 6, 64);
    expect(std.mem.eql(u8, got[0..6], "second") and std.mem.eql(u8, from.addr[0..6], &PEER), 65);
    // The answer went to test0's own address.
    expect(from.pkttype == abi.PACKET.HOST, 66);
    // The raw one saw it whole.
    expect(lib.syscall6(Sys.recvfrom, raw, @intFromPtr(&got), got.len, abi.MSG.DONTWAIT, 0, 0) == 20, 67);
    _ = lib.syscall6(Sys.recvfrom, sock2, @intFromPtr(&got), got.len, abi.MSG.DONTWAIT, 0, 0);
    // Its name: the protocol, the interface and its address.
    var name: abi.SockaddrLl = .{};
    var name_len: u32 = @sizeOf(abi.SockaddrLl);
    expect(lib.syscall(Sys.getsockname, dgram, @intFromPtr(&name), @intFromPtr(&name_len)) == 0, 68);
    expect(name.protocol == htons(PROTO) and name.ifindex == test0_index and std.mem.eql(u8, name.addr[0..6], &MAC), 69);
    var opt: u32 = 0;
    var opt_len: u32 = 4;
    expect(lib.syscall6(Sys.getsockopt, dgram, abi.SOL.SOCKET, abi.SO.TYPE, @intFromPtr(&opt), @intFromPtr(&opt_len), 0) == 0 and opt == abi.SOCK.DGRAM, 70);
    expect(lib.syscall6(Sys.getsockopt, dgram, abi.SOL.SOCKET, abi.SO.DOMAIN, @intFromPtr(&opt), @intFromPtr(&opt_len), 0) == 0 and opt == abi.AF.PACKET, 71);

    // Errors: an interface there is none of; a raw frame shorter than its
    // header; no interface named and none bound.
    expect(bindTo(dgram, PROTO, 77) == lib.err(.NODEV), 80);
    expect(lib.syscall6(Sys.sendto, raw, @intFromPtr(f1.ptr), 10, 0, 0, 0) == lib.err(.INVAL), 81);
    const loose = packetSocket(abi.SOCK.RAW, PROTO);
    expect(lib.syscall6(Sys.sendto, loose, @intFromPtr(f1.ptr), f1.len, 0, 0, 0) == lib.err(.NXIO), 82);
    expect(lib.syscall(Sys.listen, loose, 1, 0) == lib.err(.OPNOTSUPP), 83);
    _ = lib.syscall(Sys.close, loose, 0, 0);

    rawIp(udp);
    rawIcmp();

    // Who may not open one: no CAP_NET_RAW; nor bring an interface up.
    expect(lib.syscall(Sys.setresuid, NONE, 1000, NONE) == 0, 90);
    expect(packetSocket(abi.SOCK.RAW, abi.ETH_P_ALL) == lib.err(.PERM), 91);
    expect(lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.RAW, abi.IPPROTO.RAW) == lib.err(.PERM), 94);
    expect(lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.RAW, abi.IPPROTO.ICMP) == lib.err(.PERM), 95);
    r = named("test0");
    expect(ifreq(udp, SIOCSIFFLAGS, &r) == lib.err(.PERM), 92);
    expect(lib.syscall(Sys.setresuid, NONE, 0, NONE) == 0, 93);

    for ([_]u64{ raw, sock2, other, dgram, udp }) |fd| expect(lib.syscall(Sys.close, fd, 0, 0) == 0, 99);
}

/// IPv4's raw socket of protocol 255: what it is, the interface's number
/// through it, and a datagram written whole sent to `udp` (a UDP socket,
/// bound here to the loopback) and taken there.
fn rawIp(udp: u64) void {
    const raw = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.RAW | abi.SOCK.CLOEXEC, abi.IPPROTO.RAW);
    expect(!lib.isError(raw), 100);
    // Only protocol 255's.
    expect(lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.RAW, abi.IPPROTO.UDP) == lib.err(.PROTONOSUPPORT), 101);
    var opt: u32 = 0;
    var opt_len: u32 = 4;
    expect(lib.syscall6(Sys.getsockopt, raw, abi.SOL.SOCKET, abi.SO.TYPE, @intFromPtr(&opt), @intFromPtr(&opt_len), 0) == 0 and opt == abi.SOCK.RAW, 102);
    expect(lib.syscall6(Sys.getsockopt, raw, abi.SOL.SOCKET, abi.SO.PROTOCOL, @intFromPtr(&opt), @intFromPtr(&opt_len), 0) == 0 and opt == abi.IPPROTO.RAW, 103);
    expect(lib.syscall6(Sys.getsockopt, raw, abi.IPPROTO.IP, abi.IP.HDRINCL, @intFromPtr(&opt), @intFromPtr(&opt_len), 0) == 0 and opt == 1, 104);
    expect(lib.syscall6(Sys.getsockopt, udp, abi.IPPROTO.IP, abi.IP.HDRINCL, @intFromPtr(&opt), @intFromPtr(&opt_len), 0) == lib.err(.NOPROTOOPT), 105);
    // What a DHCP client such as `udhcpc` asks of it.
    var r = named("test0");
    expect(ifreq(raw, SIOCGIFINDEX, &r) == 0 and std.mem.readInt(i32, r[16..20], .little) == test0_index, 106);
    var name: abi.SockaddrIn = undefined;
    var name_len: u32 = @sizeOf(abi.SockaddrIn);
    expect(lib.syscall(Sys.getsockname, raw, @intFromPtr(&name), @intFromPtr(&name_len)) == 0 and std.mem.eql(u8, &name.port, &[2]u8{ 0, 255 }), 107);

    // The UDP socket on the loopback, at a port of its own.
    const lo = [4]u8{ 127, 0, 0, 1 };
    var at: abi.SockaddrIn = .{ .addr = lo };
    expect(lib.syscall(Sys.bind, udp, @intFromPtr(&at), @sizeOf(abi.SockaddrIn)) == 0, 108);
    var at_len: u32 = @sizeOf(abi.SockaddrIn);
    expect(lib.syscall(Sys.getsockname, udp, @intFromPtr(&at), @intFromPtr(&at_len)) == 0 and !std.mem.eql(u8, &at.port, &[2]u8{ 0, 0 }), 109);

    // A datagram as the program writes it: source, identification,
    // length and checksum 0 for the kernel; UDP from port 4242, no UDP
    // checksum.
    var d: [33]u8 = .{ 0x45, 0, 0, 0, 0, 0, 0x40, 0, 64, 17, 0, 0, 0, 0, 0, 0, 127, 0, 0, 1, 0x10, 0x92, 0, 0, 0, 13, 0, 0 } ++ "hello".*;
    @memcpy(d[22..24], &at.port);
    const to: abi.SockaddrIn = .{ .addr = lo };
    expect(lib.syscall6(Sys.sendto, raw, @intFromPtr(&d), d.len, 0, @intFromPtr(&to), @sizeOf(abi.SockaddrIn)) == d.len, 110);
    expect(readable(udp, 1000), 111);
    var got: [16]u8 = undefined;
    var from: abi.SockaddrIn = undefined;
    var from_len: u32 = @sizeOf(abi.SockaddrIn);
    expect(lib.syscall6(Sys.recvfrom, udp, @intFromPtr(&got), got.len, 0, @intFromPtr(&from), @intFromPtr(&from_len)) == 5, 112);
    expect(std.mem.eql(u8, got[0..5], "hello") and std.mem.eql(u8, &from.addr, &lo) and std.mem.eql(u8, &from.port, &[2]u8{ 0x10, 0x92 }), 113);

    // Nothing comes to it; no address, not connected; a header longer
    // than the datagram; then connected, sent without an address.
    expect(lib.syscall6(Sys.recvfrom, raw, @intFromPtr(&got), got.len, abi.MSG.DONTWAIT, 0, 0) == lib.err(.AGAIN), 114);
    expect(lib.syscall6(Sys.sendto, raw, @intFromPtr(&d), d.len, 0, 0, 0) == lib.err(.DESTADDRREQ), 115);
    var long = d;
    long[0] = 0x4F; // 60 bytes of header in 33
    expect(lib.syscall6(Sys.sendto, raw, @intFromPtr(&long), long.len, 0, @intFromPtr(&to), @sizeOf(abi.SockaddrIn)) == lib.err(.INVAL), 116);
    expect(lib.syscall(Sys.connect, raw, @intFromPtr(&to), @sizeOf(abi.SockaddrIn)) == 0, 117);
    expect(lib.syscall6(Sys.sendto, raw, @intFromPtr(&d), d.len, 0, 0, 0) == d.len, 118);
    expect(readable(udp, 1000) and lib.syscall6(Sys.recvfrom, udp, @intFromPtr(&got), got.len, 0, 0, 0) == 5, 119);

    // `IP_HDRINCL` off: the kernel's header, protocol 255, which nobody
    // here takes.
    opt = 0;
    expect(lib.syscall6(Sys.setsockopt, raw, abi.IPPROTO.IP, abi.IP.HDRINCL, @intFromPtr(&opt), 4, 0) == 0, 120);
    expect(lib.syscall6(Sys.getsockopt, raw, abi.IPPROTO.IP, abi.IP.HDRINCL, @intFromPtr(&opt), @intFromPtr(&opt_len), 0) == 0 and opt == 0, 121);
    expect(lib.syscall6(Sys.sendto, raw, @intFromPtr("x"), 1, 0, 0, 0) == 1, 122);
    expect(!readable(udp, 50), 123);
    expect(lib.syscall(Sys.close, raw, 0, 0) == 0, 124);
}

/// A raw ICMP socket: its options, an echo request to the loopback
/// written whole by the program (checksum too), and the datagrams that
/// come of ICMP, each with its IP header: the request itself and the
/// kernel's reply.
fn rawIcmp() void {
    const icmp = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.RAW | abi.SOCK.CLOEXEC, abi.IPPROTO.ICMP);
    expect(!lib.isError(icmp), 130);
    var opt: u32 = 9;
    var opt_len: u32 = 4;
    expect(lib.syscall6(Sys.getsockopt, icmp, abi.SOL.SOCKET, abi.SO.PROTOCOL, @intFromPtr(&opt), @intFromPtr(&opt_len), 0) == 0 and opt == abi.IPPROTO.ICMP, 131);
    expect(lib.syscall6(Sys.getsockopt, icmp, abi.IPPROTO.IP, abi.IP.HDRINCL, @intFromPtr(&opt), @intFromPtr(&opt_len), 0) == 0 and opt == 0, 132);
    var req: [12]u8 = .{ 8, 0, 0, 0, 0x4d, 0x59, 0, 1 } ++ "ping".*;
    const sum = checksum(&req);
    req[2] = @truncate(sum >> 8);
    req[3] = @truncate(sum);
    const to: abi.SockaddrIn = .{ .addr = .{ 127, 0, 0, 1 } };
    expect(lib.syscall6(Sys.sendto, icmp, @intFromPtr(&req), req.len, 0, @intFromPtr(&to), @sizeOf(abi.SockaddrIn)) == req.len, 133);
    // The request and the reply, in either order; each with its header.
    var seen_request = false;
    var seen_reply = false;
    for (0..2) |_| {
        expect(readable(icmp, 1000), 134);
        var got: [64]u8 = undefined;
        var from: abi.SockaddrIn = undefined;
        var from_len: u32 = @sizeOf(abi.SockaddrIn);
        const n = lib.syscall6(Sys.recvfrom, icmp, @intFromPtr(&got), got.len, 0, @intFromPtr(&from), @intFromPtr(&from_len));
        expect(n == 20 + req.len, 135);
        expect(got[0] == 0x45 and got[9] == abi.IPPROTO.ICMP and std.mem.eql(u8, &from.addr, &.{ 127, 0, 0, 1 }), 136);
        expect(std.mem.eql(u8, got[24..32], req[4..12]), 137);
        if (got[20] == 8) seen_request = true;
        if (got[20] == 0) seen_reply = true;
    }
    expect(seen_request and seen_reply, 138);
    // A copy, not the datagram: an ICMP echo socket's request, sent while
    // the raw one is open, has its reply all the same (and the raw one
    // its copies).
    const echo = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.DGRAM | abi.SOCK.CLOEXEC, abi.IPPROTO.ICMP);
    expect(!lib.isError(echo), 140);
    var echo_req: [12]u8 = .{ 8, 0, 0, 0, 0, 0, 0, 2 } ++ "echo".*;
    expect(lib.syscall6(Sys.sendto, echo, @intFromPtr(&echo_req), echo_req.len, 0, @intFromPtr(&to), @sizeOf(abi.SockaddrIn)) == echo_req.len, 141);
    expect(readable(echo, 1000), 142);
    var reply: [32]u8 = undefined;
    expect(lib.syscall6(Sys.recvfrom, echo, @intFromPtr(&reply), reply.len, 0, 0, 0) == echo_req.len and reply[0] == 0 and std.mem.eql(u8, reply[8..12], "echo"), 143);
    var copies: usize = 0;
    while (readable(icmp, 200)) {
        var got: [64]u8 = undefined;
        if (lib.syscall6(Sys.recvfrom, icmp, @intFromPtr(&got), got.len, 0, 0, 0) == 20 + echo_req.len and std.mem.eql(u8, got[28..32], "echo")) copies += 1;
    }
    expect(copies == 2, 144);
    expect(lib.syscall(Sys.close, echo, 0, 0) == 0, 145);
    expect(lib.syscall(Sys.close, icmp, 0, 0) == 0, 139);
}

/// The Internet checksum of `b`, to be stored big-endian.
fn checksum(b: []const u8) u16 {
    var s: u32 = 0;
    var i: usize = 0;
    while (i + 1 < b.len) : (i += 2) s += @as(u32, b[i]) << 8 | b[i + 1];
    if (i < b.len) s += @as(u32, b[i]) << 8;
    while (s >> 16 != 0) s = (s & 0xffff) + (s >> 16);
    return ~@as(u16, @truncate(s));
}

/// Whether route netlink's dump of the links has `test0`, with its number,
/// last.
fn listed() bool {
    const fd = lib.syscall(Sys.socket, abi.AF.NETLINK, abi.SOCK.RAW | abi.SOCK.CLOEXEC, abi.NETLINK.ROUTE);
    if (lib.isError(fd)) return false;
    defer _ = lib.syscall(Sys.close, fd, 0, 0);
    var req: [32]u8 = @splat(0);
    std.mem.writeInt(u32, req[0..4], 32, .little);
    std.mem.writeInt(u16, req[4..6], 18, .little); // RTM_GETLINK
    std.mem.writeInt(u16, req[6..8], 0x301, .little); // a request, a dump
    std.mem.writeInt(u32, req[8..12], 1, .little);
    if (lib.syscall(Sys.write, fd, @intFromPtr(&req), req.len) != req.len) return false;
    var last: u32 = 0;
    var name_ok = false;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = lib.syscall(Sys.read, fd, @intFromPtr(&buf), buf.len);
        if (lib.isError(n)) return false;
        var at: usize = 0;
        while (n - at >= 16) {
            const len = std.mem.readInt(u32, buf[at..][0..4], .little);
            const kind = std.mem.readInt(u16, buf[at..][4..6], .little);
            if (len < 16 or len > n - at) return false;
            if (kind == 3) return last == @as(u32, @intCast(test0_index)) and name_ok; // NLMSG_DONE
            if (kind == 16 and len >= 32) {
                last = std.mem.readInt(u32, buf[at + 20 ..][0..4], .little);
                name_ok = std.mem.indexOf(u8, buf[at..][0..len], "test0\x00") != null;
            }
            at += (len + 3) & ~@as(usize, 3);
        }
    }
}
