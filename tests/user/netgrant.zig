//! `/test/netgrant`: the network as a grant (`netgrant.zig`). A child
//! narrows what of the network it may use; then what is outside is
//! refused with `EACCES` (not tried and refused by the network), what is
//! inside works, a socket it had goes on working, its own child has the
//! same grant, and it cannot widen it again. Packet sockets and IPv4's
//! raw sockets, whose frames and datagrams name any address, only with a
//! grant that reaches every one: not made under a narrower one, and a
//! raw socket made before does not send under it, nor under a narrower
//! grant of its own.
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

const LOOPBACK = [4]u8{ 127, 0, 0, 1 };

/// An IPv4 datagram of protocol 253 to the loopback address, as a raw
/// socket's program writes it (the kernel fills in the rest).
const RAW_DATAGRAM = [_]u8{ 0x45, 0, 0, 0, 0, 0, 0, 0, 64, 253, 0, 0, 0, 0, 0, 0, 127, 0, 0, 1, 'r', 'a', 'w', '!' };

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn sockaddr(addr: [4]u8, port: u16) abi.SockaddrIn {
    var a: abi.SockaddrIn = .{ .addr = addr };
    std.mem.writeInt(u16, &a.port, port, .big);
    return a;
}

fn socket(kind: u64) u64 {
    return lib.syscall(Sys.socket, abi.AF.INET, kind, 0);
}

fn bind(fd: u64, addr: [4]u8, port: u16) u64 {
    const a = sockaddr(addr, port);
    return lib.syscall(Sys.bind, fd, @intFromPtr(&a), @sizeOf(abi.SockaddrIn));
}

fn connect(fd: u64, addr: [4]u8, port: u16) u64 {
    const a = sockaddr(addr, port);
    return lib.syscall(Sys.connect, fd, @intFromPtr(&a), @sizeOf(abi.SockaddrIn));
}

fn sendTo(fd: u64, data: []const u8, addr: [4]u8, port: u16) u64 {
    const a = sockaddr(addr, port);
    return lib.syscall6(Sys.sendto, fd, @intFromPtr(data.ptr), data.len, 0, @intFromPtr(&a), @sizeOf(abi.SockaddrIn));
}

fn portOf(fd: u64) u16 {
    var a: abi.SockaddrIn = .{};
    var len: u32 = @sizeOf(abi.SockaddrIn);
    _ = lib.syscall(Sys.getsockname, fd, @intFromPtr(&a), @intFromPtr(&len));
    return std.mem.readInt(u16, &a.port, .big);
}

fn grant(rules: []const Rule) u64 {
    return lib.syscall(Sys.myos_net, @intFromPtr(rules.ptr), rules.len, 0);
}

fn rule(actions: u32, addr: [4]u8, prefix: u8, lo: u16, hi: u16) Rule {
    return .{ .actions = actions, .addr = addr, .prefix = prefix, .port_min = lo, .port_max = hi };
}

fn wait(child: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

pub fn main() noreturn {
    // Two listeners on the loopback address, made while everything is
    // allowed: one the child will be allowed to reach, one not.
    const open_l = socket(abi.SOCK.STREAM);
    const closed_l = socket(abi.SOCK.STREAM);
    expect(bind(open_l, LOOPBACK, 0) == 0 and lib.syscall(Sys.listen, open_l, 4, 0) == 0, 1);
    expect(bind(closed_l, LOOPBACK, 0) == 0 and lib.syscall(Sys.listen, closed_l, 4, 0) == 0, 2);
    const open_port = portOf(open_l);
    const closed_port = portOf(closed_l);
    // A connection made before: it stays the child's to use.
    const before = socket(abi.SOCK.STREAM);
    expect(connect(before, LOOPBACK, closed_port) == 0, 3);
    const before_peer = lib.syscall6(Sys.accept4, closed_l, 0, 0, 0, 0, 0);
    expect(!lib.isError(before_peer), 4);

    // What is no grant is refused, and changes nothing.
    expect(grant(&.{rule(0, LOOPBACK, 32, 1, 1)}) == lib.err(.INVAL), 5);
    expect(lib.syscall(Sys.myos_net, 8, 1, 0) == lib.err(.FAULT), 6);
    expect(lib.syscall(Sys.myos_net, 0, 17, 0) == lib.err(.INVAL), 7);

    // A raw socket made while everything is allowed, connected to the
    // loopback address, and what it sends: a datagram of protocol 253
    // (for experiments), which nobody here takes.
    const raw_before = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.RAW, abi.IPPROTO.RAW);
    expect(!lib.isError(raw_before) and connect(raw_before, LOOPBACK, 0) == 0, 8);
    expect(lib.syscall(Sys.write, raw_before, @intFromPtr(&RAW_DATAGRAM), RAW_DATAGRAM.len) == RAW_DATAGRAM.len, 9);

    const child = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child), 10);
    if (child == 0) {
        // Connecting to the one port on the loopback address, binding
        // there on ports 20000 to 20009; nothing else.
        expect(grant(&.{
            rule(Rule.CONNECT, LOOPBACK, 32, open_port, open_port),
            rule(Rule.BIND, LOOPBACK, 32, 20000, 20009),
        }) == 0, 11);
        const ok = socket(abi.SOCK.STREAM);
        expect(connect(ok, LOOPBACK, open_port) == 0, 12);
        // Frames as they are would reach any address: no packet socket.
        expect(lib.syscall(Sys.socket, abi.AF.PACKET, abi.SOCK.RAW, 0) == lib.err(.ACCES), 32);
        expect(lib.syscall(Sys.socket, abi.AF.PACKET, abi.SOCK.DGRAM, 0) == lib.err(.ACCES), 33);
        // Nor a raw IPv4 socket, and the one from before sends nothing.
        expect(lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.RAW, abi.IPPROTO.RAW) == lib.err(.ACCES), 34);
        expect(lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.RAW, abi.IPPROTO.ICMP) == lib.err(.ACCES), 35);
        expect(lib.syscall(Sys.write, raw_before, @intFromPtr(&RAW_DATAGRAM), RAW_DATAGRAM.len) == lib.err(.ACCES), 36);
        expect(lib.syscall6(Sys.sendto, raw_before, @intFromPtr(&RAW_DATAGRAM), RAW_DATAGRAM.len, 0, 0, 0) == lib.err(.ACCES), 37);
        // Not allowed: said at once, and not by the network (there is a
        // listener there, and elsewhere there is nobody to refuse).
        const no = socket(abi.SOCK.STREAM);
        expect(connect(no, LOOPBACK, closed_port) == lib.err(.ACCES), 13);
        expect(connect(no, .{ 10, 0, 2, 2 }, open_port) == lib.err(.ACCES), 14);
        expect(connect(no, .{ 0, 0, 0, 0 }, open_port) == 0, 15); // "any" is the loopback address
        // Binding: inside the ports, outside them, another address, a
        // port of the kernel's choosing (not granted: port 0 is not in it).
        const b1 = socket(abi.SOCK.STREAM);
        expect(bind(b1, LOOPBACK, 20003) == 0 and lib.syscall(Sys.listen, b1, 4, 0) == 0, 16);
        const b2 = socket(abi.SOCK.STREAM);
        expect(bind(b2, LOOPBACK, 20010) == lib.err(.ACCES), 17);
        expect(bind(b2, .{ 0, 0, 0, 0 }, 20004) == lib.err(.ACCES), 18);
        expect(bind(b2, LOOPBACK, 0) == lib.err(.ACCES), 19);
        expect(lib.syscall(Sys.listen, b2, 4, 0) == lib.err(.ACCES), 20); // unbound: no address it may have
        // Datagrams: sending to an address is connecting to it.
        const u = socket(abi.SOCK.DGRAM);
        expect(sendTo(u, "x", LOOPBACK, closed_port) == lib.err(.ACCES), 21);
        expect(sendTo(u, "x", LOOPBACK, open_port) == 1, 22);
        expect(connect(u, LOOPBACK, closed_port) == lib.err(.ACCES), 23);
        // The connection from before the grant still carries data.
        expect(lib.syscall(Sys.write, before, @intFromPtr("still"), 5) == 5, 24);
        // Only narrower from here: the same again, less, never more.
        expect(grant(&.{rule(Rule.CONNECT, LOOPBACK, 32, open_port, open_port)}) == 0, 25);
        expect(grant(&.{rule(Rule.CONNECT, LOOPBACK, 32, closed_port, closed_port)}) == lib.err(.PERM), 26);
        expect(grant(&.{rule(Rule.BIND, LOOPBACK, 32, 20000, 20000)}) == lib.err(.PERM), 27); // given up a moment ago
        expect(grant(&.{rule(Rule.CONNECT, .{ 127, 0, 0, 0 }, 8, open_port, open_port)}) == lib.err(.PERM), 28);
        const b3 = socket(abi.SOCK.STREAM);
        expect(bind(b3, LOOPBACK, 20005) == lib.err(.ACCES), 29);
        // Its own child has the same grant.
        const grandchild = lib.syscall(Sys.fork, 0, 0, 0);
        expect(!lib.isError(grandchild), 30);
        if (grandchild == 0) {
            const s = socket(abi.SOCK.STREAM);
            if (connect(s, LOOPBACK, closed_port) != lib.err(.ACCES)) lib.exit(1);
            if (connect(s, LOOPBACK, open_port) != 0) lib.exit(2);
            if (grant(&.{rule(Rule.CONNECT, LOOPBACK, 32, closed_port, closed_port)}) != lib.err(.PERM)) lib.exit(3);
            // And with nothing granted, nothing: not even a socket's first step.
            if (grant(&.{}) != 0) lib.exit(4);
            const t = socket(abi.SOCK.STREAM);
            if (connect(t, LOOPBACK, open_port) != lib.err(.ACCES)) lib.exit(5);
            lib.exit(0);
        }
        expect(wait(grandchild) == 0, 31);
        lib.exit(0);
    }
    expect(wait(child) == 0, 40);
    // The parent was never narrowed.
    var buf: [8]u8 = undefined;
    expect(lib.read(before_peer, &buf) == 5 and std.mem.eql(u8, buf[0..5], "still"), 41);
    const s = socket(abi.SOCK.STREAM);
    expect(connect(s, LOOPBACK, closed_port) == 0, 42);
    const pk = lib.syscall(Sys.socket, abi.AF.PACKET, abi.SOCK.RAW, 0);
    expect(!lib.isError(pk), 43);
    _ = lib.close(pk);
    // The raw socket sends here still; narrowed by a grant of its own
    // that does not reach every address, no more, here either.
    expect(lib.syscall(Sys.write, raw_before, @intFromPtr(&RAW_DATAGRAM), RAW_DATAGRAM.len) == RAW_DATAGRAM.len, 44);
    expect(socketNet(raw_before, &.{rule(Rule.CONNECT | Rule.BIND, LOOPBACK, 32, 0, 0xffff)}) == 0, 45);
    expect(lib.syscall(Sys.write, raw_before, @intFromPtr(&RAW_DATAGRAM), RAW_DATAGRAM.len) == lib.err(.ACCES), 46);
    _ = lib.close(raw_before);

    // Sockets that carry what may be done with them (`myos_socket_net`):
    // made here, where everything is allowed, narrowed to the one port,
    // and held by a child that may do nothing with the network at all (a
    // socket passed with SCM_RIGHTS is the same socket, as one inherited).
    const carried = socket(abi.SOCK.STREAM);
    expect(socketNet(carried, &.{rule(Rule.CONNECT, LOOPBACK, 32, open_port, open_port)}) == 0, 50);
    // It holds for this process too, which may itself do more.
    expect(connect(carried, LOOPBACK, closed_port) == lib.err(.ACCES), 51);
    expect(socketNet(carried, &.{rule(Rule.CONNECT, LOOPBACK, 32, closed_port, closed_port)}) == lib.err(.PERM), 52); // never wider
    const carried_dg = socket(abi.SOCK.DGRAM);
    expect(socketNet(carried_dg, &.{rule(Rule.CONNECT, LOOPBACK, 32, open_port, open_port)}) == 0, 53);
    const plain = socket(abi.SOCK.STREAM);
    expect(socketNet(1, &.{}) == lib.err(.NOTSOCK) and socketNet(999, &.{}) == lib.err(.BADF), 54);
    expect(socketNet(plain, &.{rule(0, LOOPBACK, 32, 1, 1)}) == lib.err(.INVAL), 55);
    const holder = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(holder), 56);
    if (holder == 0) {
        if (grant(&.{}) != 0) lib.exit(1);
        // A socket that carries nothing: the process's own grant decides.
        if (connect(plain, LOOPBACK, open_port) != lib.err(.ACCES)) lib.exit(2);
        // One that carries a grant: that decides, both ways.
        if (connect(carried, LOOPBACK, closed_port) != lib.err(.ACCES)) lib.exit(3);
        if (connect(carried, LOOPBACK, open_port) != 0) lib.exit(4);
        if (sendTo(carried_dg, "x", LOOPBACK, closed_port) != lib.err(.ACCES)) lib.exit(5);
        if (sendTo(carried_dg, "x", LOOPBACK, open_port) != 1) lib.exit(6);
        // Narrower still, by whoever holds it; never wider again.
        if (socketNet(carried_dg, &.{}) != 0) lib.exit(7);
        if (sendTo(carried_dg, "x", LOOPBACK, open_port) != lib.err(.ACCES)) lib.exit(8);
        if (socketNet(carried_dg, &.{rule(Rule.CONNECT, LOOPBACK, 32, open_port, open_port)}) != lib.err(.PERM)) lib.exit(9);
        // A socket of its own it cannot give more than it has: nothing.
        const own = socket(abi.SOCK.STREAM);
        if (socketNet(own, &.{rule(Rule.CONNECT, LOOPBACK, 32, open_port, open_port)}) != lib.err(.PERM)) lib.exit(10);
        lib.exit(0);
    }
    const holder_status = wait(holder);
    expect(holder_status == 0, 60 + @as(u64, @intCast((holder_status >> 8) & 0xFF)));
    // The connection the child made with the carried socket is there.
    const carried_peer = lib.syscall6(Sys.accept4, open_l, 0, 0, abi.SOCK.NONBLOCK, 0, 0);
    expect(!lib.isError(carried_peer), 57);
    lib.exit(0);
}

/// `myos_socket_net` on `fd` with these rules.
fn socketNet(fd: u64, rules: []const Rule) u64 {
    return lib.syscall(Sys.myos_socket_net, fd, @intFromPtr(rules.ptr), rules.len);
}
