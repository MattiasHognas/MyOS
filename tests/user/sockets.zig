//! Sockets from ring 3: TCP over the loopback address, between this
//! program and a child it forks, so no network is needed.
//!
//! - `socket`, `bind`, `listen`, `accept4`, `connect`, the names of both
//!   ends, data both ways, `shutdown` and the end it shows the peer;
//! - a megabyte through a connection in pieces, checked;
//! - what does not wait: `EAGAIN`, `connect` in progress and `poll` and
//!   `SO_ERROR` for how it ended, `epoll` with `EPOLLRDHUP`;
//! - refusals: nobody listening, an address in use, calls on what is not
//!   a socket or not connected, writing after the peer has gone
//!   (`EPIPE`, with `MSG_NOSIGNAL`);
//! - UDP: datagrams between two sockets with their senders' addresses,
//!   a connected one that hears only its peer, one read into too small a
//!   buffer, one too long to send, `poll`;
//! - with an argument, a port on the host: echoes through the network
//!   card, over TCP and over UDP (the kernel's test passes the port of
//!   the peer there).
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
const POLL = abi.POLL;
const EPOLL = abi.EPOLL;

const LOOPBACK = [4]u8{ 127, 0, 0, 1 };

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn sockaddr(addr: [4]u8, port: u16) abi.SockaddrIn {
    var a: abi.SockaddrIn = .{ .addr = addr };
    std.mem.writeInt(u16, &a.port, port, .big);
    return a;
}

fn socket(flags: u64) u64 {
    return lib.syscall(Sys.socket, AF.INET, SOCK.STREAM | flags, 0);
}

fn bind(fd: u64, addr: [4]u8, port: u16) u64 {
    const a = sockaddr(addr, port);
    return lib.syscall(Sys.bind, fd, @intFromPtr(&a), @sizeOf(abi.SockaddrIn));
}

fn connect(fd: u64, addr: [4]u8, port: u16) u64 {
    const a = sockaddr(addr, port);
    return lib.syscall(Sys.connect, fd, @intFromPtr(&a), @sizeOf(abi.SockaddrIn));
}

/// The port of the address `call` (`getsockname` or `getpeername`) gives.
/// Whether `getsockname` of `fd` says the loopback address and a port of
/// the range connections are made from.
fn nameIsLoopback(fd: u64) bool {
    var a: abi.SockaddrIn = .{};
    var len: u32 = @sizeOf(abi.SockaddrIn);
    if (lib.syscall(Sys.getsockname, fd, @intFromPtr(&a), @intFromPtr(&len)) != 0) return false;
    return std.mem.eql(u8, &a.addr, &LOOPBACK) and inRange(std.mem.readInt(u16, &a.port, .big));
}

/// Whether `port` is one of those given when nobody asked for one
/// (Linux's `ip_local_port_range`).
fn inRange(port: u16) bool {
    return port >= 32768 and port <= 60999;
}

fn portOf(fd: u64, call: u64) ?u16 {
    var a: abi.SockaddrIn = .{};
    var len: u32 = @sizeOf(abi.SockaddrIn);
    if (lib.syscall(call, fd, @intFromPtr(&a), @intFromPtr(&len)) != 0) return null;
    if (len != @sizeOf(abi.SockaddrIn) or a.family != AF.INET) return null;
    return std.mem.readInt(u16, &a.port, .big);
}

fn send(fd: u64, data: []const u8, flags: u64) u64 {
    return lib.syscall6(Sys.sendto, fd, @intFromPtr(data.ptr), data.len, flags, 0, 0);
}

fn recv(fd: u64, buf: []u8, flags: u64) u64 {
    return lib.syscall6(Sys.recvfrom, fd, @intFromPtr(buf.ptr), buf.len, flags, 0, 0);
}

/// Read until `buf` is full or the end comes; how much.
fn readAll(fd: u64, buf: []u8) usize {
    var have: usize = 0;
    while (have < buf.len) {
        const n = lib.read(fd, buf[have..]);
        if (lib.isError(n) or n == 0) break;
        have += n;
    }
    return have;
}

fn writeAll(fd: u64, data: []const u8) bool {
    var done: usize = 0;
    while (done < data.len) {
        const n = lib.syscall(Sys.write, fd, @intFromPtr(data.ptr) + done, data.len - done);
        if (lib.isError(n)) return false;
        done += n;
    }
    return true;
}

fn poll(fd: u64, events: i16, timeout_ms: u64) i16 {
    var entry: abi.PollFd = .{ .fd = @intCast(fd), .events = events, .revents = 0 };
    _ = lib.syscall(Sys.poll, @intFromPtr(&entry), 1, timeout_ms);
    return entry.revents;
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

fn wait(child: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

fn pattern(i: usize) u8 {
    return @truncate(i *% 37 +% (i >> 9));
}

const MEGABYTE = 1 << 20;
var big: [16 * 1024]u8 = undefined;
/// For the longest datagrams.
var huge: [65536]u8 = undefined;

/// The child: connects to `port` and does what the parent expects of a
/// client. Exits with 0, or 200 and up for what went wrong.
fn client(port: u16) noreturn {
    const fd = socket(0);
    if (lib.isError(fd)) lib.exit(200);
    if (connect(fd, LOOPBACK, port) != 0) lib.exit(201);
    if (portOf(fd, Sys.getpeername) != port) lib.exit(202);
    // A greeting, and the answer to it.
    if (!writeAll(fd, "hello server")) lib.exit(203);
    var buf: [32]u8 = undefined;
    if (readAll(fd, buf[0..12]) != 12 or !std.mem.eql(u8, buf[0..12], "hello client")) lib.exit(204);
    // A megabyte, each byte a function of its place; then our side is
    // closed, and the server's count comes back.
    var sent: usize = 0;
    while (sent < MEGABYTE) {
        const n = @min(big.len, MEGABYTE - sent);
        for (big[0..n], 0..) |*b, i| b.* = pattern(sent + i);
        if (!writeAll(fd, big[0..n])) lib.exit(205);
        sent += n;
    }
    if (lib.syscall(Sys.shutdown, fd, abi.SHUT.WR, 0) != 0) lib.exit(206);
    if (lib.syscall(Sys.write, fd, @intFromPtr("x"), 1) != lib.err(.PIPE)) lib.exit(207); // SIGPIPE is ignored (main)
    var count: [8]u8 = undefined;
    if (readAll(fd, &count) != 8 or std.mem.readInt(u64, &count, .little) != MEGABYTE) lib.exit(208);
    if (lib.read(fd, &buf) != 0) lib.exit(209); // and the server closed
    _ = lib.close(fd);
    lib.exit(0);
}

pub fn main() noreturn {
    // SIGPIPE ignored, as servers do: a write to a closed connection is an error.
    const ignore: abi.SigAction = .{ .handler = 1, .flags = 0, .restorer = 0, .mask = 0 };
    _ = lib.syscall6(Sys.rt_sigaction, 13, @intFromPtr(&ignore), 0, 8, 0, 0);

    const args = lib.argv();
    if (args.len > 1) hostEcho(std.fmt.parseInt(u16, std.mem.span(args[1]), 10) catch lib.exit(99));

    // What is refused.
    expect(lib.syscall(Sys.socket, AF.INET6, SOCK.STREAM, 0) == lib.err(.AFNOSUPPORT), 1);
    expect(lib.syscall(Sys.socket, AF.INET, 5, 0) == lib.err(.PROTONOSUPPORT), 2);
    expect(lib.syscall(Sys.listen, 1, 5, 0) == lib.err(.NOTSOCK), 3); // the terminal
    expect(lib.syscall(Sys.listen, 99, 5, 0) == lib.err(.BADF), 4);

    // A listener on a port the kernel chooses.
    const listener = socket(SOCK.CLOEXEC);
    expect(!lib.isError(listener), 10);
    expect(setOption(listener, abi.SOL.SOCKET, abi.SO.REUSEADDR, 1) == 0 and option(listener, abi.SOL.SOCKET, abi.SO.REUSEADDR) == 1, 11);
    expect(bind(listener, .{ 8, 8, 8, 8 }, 0) == lib.err(.ADDRNOTAVAIL), 12); // not ours
    expect(bind(listener, LOOPBACK, 0) == 0, 13);
    expect(bind(listener, LOOPBACK, 0) == lib.err(.INVAL), 14); // bound already
    expect(option(listener, abi.SOL.SOCKET, abi.SO.ACCEPTCONN) == 0, 15);
    expect(lib.syscall(Sys.listen, listener, 16, 0) == 0, 16);
    expect(option(listener, abi.SOL.SOCKET, abi.SO.ACCEPTCONN) == 1 and option(listener, abi.SOL.SOCKET, abi.SO.TYPE) == SOCK.STREAM, 17);
    const port = portOf(listener, Sys.getsockname) orelse 0;
    expect(inRange(port) and port % 2 == 1, 18); // odd: `listen` takes odd ones first, as Linux
    // The port is taken now.
    const second = socket(0);
    expect(bind(second, LOOPBACK, port) == lib.err(.ADDRINUSE), 19);
    expect(lib.close(second) == 0, 20);
    // Nothing to accept yet, and nothing readable to `poll`.
    expect(lib.syscall6(Sys.fcntl, listener, 4, abi.O.NONBLOCK, 0, 0, 0) == 0, 21);
    expect(lib.syscall6(Sys.accept4, listener, 0, 0, 0, 0, 0) == lib.err(.AGAIN), 22);
    expect(poll(listener, POLL.IN, 0) == 0, 23);
    expect(lib.syscall6(Sys.fcntl, listener, 4, 0, 0, 0, 0) == 0, 24);
    var st: abi.Stat = undefined;
    expect(lib.syscall(Sys.fstat, listener, @intFromPtr(&st), 0) == 0 and st.mode & abi.S.IFMT == abi.S.IFSOCK, 25);
    // `TCP_NODELAY`: off at first, set and read back; a connection accepted
    // has its listener's (as on Linux).
    expect(option(listener, abi.IPPROTO.TCP, abi.TCP.NODELAY) == 0, 26);
    expect(setOption(listener, abi.IPPROTO.TCP, abi.TCP.NODELAY, 1) == 0 and option(listener, abi.IPPROTO.TCP, abi.TCP.NODELAY) == 1, 27);

    // A client in a child; the connection, accepted.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child), 30);
    if (child == 0) client(port);
    expect(poll(listener, POLL.IN, 5000) == POLL.IN, 31);
    var peer: abi.SockaddrIn = .{};
    var peer_len: u32 = @sizeOf(abi.SockaddrIn);
    const conn = lib.syscall6(Sys.accept4, listener, @intFromPtr(&peer), @intFromPtr(&peer_len), SOCK.CLOEXEC, 0, 0);
    expect(!lib.isError(conn), 32);
    expect(peer.family == AF.INET and std.mem.eql(u8, &peer.addr, &LOOPBACK) and peer_len == @sizeOf(abi.SockaddrIn), 33);
    expect(portOf(conn, Sys.getsockname) == port and portOf(conn, Sys.getpeername) == std.mem.readInt(u16, &peer.port, .big), 34);
    var buf: [32]u8 = undefined;
    expect(readAll(conn, buf[0..12]) == 12 and std.mem.eql(u8, buf[0..12], "hello server"), 35);
    expect(send(conn, "hello client", 0) == 12, 36);
    expect(option(conn, abi.IPPROTO.TCP, abi.TCP.NODELAY) == 1, 37);
    expect(setOption(conn, abi.IPPROTO.TCP, abi.TCP.NODELAY, 0) == 0 and option(conn, abi.IPPROTO.TCP, abi.TCP.NODELAY) == 0, 38);
    // `TCP_QUICKACK`: set on, read back on; off, then on again.
    expect(setOption(conn, abi.IPPROTO.TCP, abi.TCP.QUICKACK, 0) == 0 and option(conn, abi.IPPROTO.TCP, abi.TCP.QUICKACK) == 0, 39);
    expect(setOption(conn, abi.IPPROTO.TCP, abi.TCP.QUICKACK, 1) == 0 and option(conn, abi.IPPROTO.TCP, abi.TCP.QUICKACK) == 1, 47);

    // The megabyte, read as it comes and checked; then the end.
    var got: usize = 0;
    while (true) {
        const n = recv(conn, &big, 0);
        expect(!lib.isError(n), 40);
        if (n == 0) break;
        for (big[0..n], 0..) |b, i| expect(b == pattern(got + i), 41);
        got += n;
    }
    expect(got == MEGABYTE, 42);
    // The client has closed its side: readable (the end), and said so.
    expect(poll(conn, POLL.IN | POLL.RDHUP | POLL.OUT, 0) == POLL.IN | POLL.RDHUP | POLL.OUT, 43);
    var count: [8]u8 = undefined;
    std.mem.writeInt(u64, &count, got, .little);
    expect(writeAll(conn, &count), 44);
    expect(lib.close(conn) == 0, 45);
    expect(wait(child) == 0, 46);

    // `sendfile` to a connection: a file's bytes sent by the kernel,
    // as web servers send what they serve. A file of the image, 40 000
    // bytes of it from an offset given (which moves; the file's stays),
    // then some from the file's own offset; read at the other end and
    // compared with what `pread` says the file holds.
    {
        const out = socket(0);
        expect(lib.syscall6(Sys.sendfile, out, 0, 0, 16, 0, 0) == lib.err(.INVAL), 170); // from the console: not a file
        const file = lib.open("/test/data"); // (108 KiB of text; the program itself is 29 KiB when built small)
        expect(!lib.isError(file), 171);
        expect(lib.syscall6(Sys.sendfile, out, file, 0, 16, 0, 0) == lib.err(.NOTCONN), 172); // no connection yet
        expect(connect(out, LOOPBACK, port) == 0, 173);
        const in = lib.syscall6(Sys.accept4, listener, 0, 0, 0, 0, 0);
        expect(!lib.isError(in), 174);
        const SENT = 40_000;
        var off: u64 = 100;
        var sent: usize = 0;
        while (sent < SENT) {
            const n = lib.syscall6(Sys.sendfile, out, file, @intFromPtr(&off), SENT - sent, 0, 0);
            expect(!lib.isError(n) and n != 0, 175);
            sent += n;
        }
        expect(off == 100 + SENT, 176);
        expect(lib.syscall(Sys.lseek, file, 0, 1) == 0, 177); // SEEK_CUR: not moved
        expect(readAll(in, huge[0..SENT]) == SENT, 178);
        var at: usize = 0;
        while (at < SENT) {
            const n = lib.syscall6(Sys.pread64, file, @intFromPtr(&big), @min(big.len, SENT - at), 100 + at, 0, 0);
            expect(!lib.isError(n) and n != 0, 179);
            expect(std.mem.eql(u8, big[0..n], huge[at..][0..n]), 180);
            at += n;
        }
        // From the file's own offset, which moves.
        expect(lib.syscall6(Sys.sendfile, out, file, 0, 300, 0, 0) == 300, 181);
        expect(lib.syscall(Sys.lseek, file, 0, 1) == 300, 182);
        expect(readAll(in, huge[0..300]) == 300, 183);
        expect(lib.syscall6(Sys.pread64, file, @intFromPtr(&big), 300, 0, 0, 0) == 300 and std.mem.eql(u8, big[0..300], huge[0..300]), 184);
        // The peer gone: `EPIPE` (SIGPIPE is ignored, `main`).
        expect(lib.close(in) == 0, 185);
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            // (The first may go into the buffer before the reset comes back.)
            if (lib.isError(lib.syscall6(Sys.sendfile, out, file, 0, 300, 0, 0))) break;
            _ = lib.syscall(Sys.sched_yield, 0, 0, 0);
        }
        const gone = lib.syscall6(Sys.sendfile, out, file, 0, 300, 0, 0);
        expect(gone == lib.err(.PIPE) or gone == lib.err(.CONNRESET), 186);
        expect(lib.close(file) == 0 and lib.close(out) == 0, 187);
    }

    // Without waiting: a connection in progress, then made.
    const c = socket(SOCK.NONBLOCK);
    expect(recv(c, &buf, 0) == lib.err(.NOTCONN), 50);
    expect(lib.syscall(Sys.getpeername, c, @intFromPtr(&peer), @intFromPtr(&peer_len)) == lib.err(.NOTCONN), 51);
    const started = connect(c, LOOPBACK, port);
    expect(started == 0 or started == lib.err(.INPROGRESS), 52);
    expect(poll(c, POLL.OUT, 5000) == POLL.OUT, 53);
    expect(option(c, abi.SOL.SOCKET, abi.SO.ERROR) == 0, 54);
    expect(connect(c, LOOPBACK, port) == lib.err(.ISCONN), 55);
    expect(recv(c, &buf, 0) == lib.err(.AGAIN), 56); // nothing has come
    const s = lib.syscall6(Sys.accept4, listener, 0, 0, SOCK.NONBLOCK, 0, 0);
    expect(!lib.isError(s), 57);

    // epoll on both ends: readable when data comes, edge-triggered;
    // the peer's close as EPOLLRDHUP.
    const ep = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    var ev: abi.EpollEvent = .{ .events = EPOLL.IN | EPOLL.RDHUP | EPOLL.ET, .data = 7 };
    expect(lib.syscall6(Sys.epoll_ctl, ep, 1, s, @intFromPtr(&ev), 0, 0) == 0, 60);
    var events: [4]abi.EpollEvent = undefined;
    expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&events), 4, 0, 0, 0) == 0, 61);
    expect(send(c, "ping", abi.MSG.NOSIGNAL) == 4, 62);
    expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&events), 4, 5000, 0, 0) == 1, 63);
    expect(events[0].data == 7 and events[0].events & EPOLL.IN != 0 and events[0].events & EPOLL.RDHUP == 0, 64);
    expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&events), 4, 0, 0, 0) == 0, 65); // told once
    // Looked at and left there, then read.
    expect(recv(s, buf[0..2], abi.MSG.PEEK) == 2 and std.mem.eql(u8, buf[0..2], "pi"), 66);
    expect(recv(s, &buf, abi.MSG.PEEK) == 4 and recv(s, &buf, 0) == 4 and std.mem.eql(u8, buf[0..4], "ping"), 66);
    expect(recv(s, &buf, abi.MSG.DONTWAIT) == lib.err(.AGAIN), 67);
    expect(lib.syscall(Sys.shutdown, c, abi.SHUT.WR, 0) == 0, 68);
    expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&events), 4, 5000, 0, 0) == 1, 69);
    expect(events[0].events & EPOLL.RDHUP != 0 and events[0].events & EPOLL.IN != 0, 70);
    expect(recv(s, &buf, 0) == 0, 71); // the end
    // The other way still works: half closed.
    expect(send(s, "pong", 0) == 4, 72);
    expect(poll(c, POLL.IN, 5000) == POLL.IN, 73);
    expect(recv(c, &buf, 0) == 4 and std.mem.eql(u8, buf[0..4], "pong"), 74);
    expect(lib.close(s) == 0 and lib.close(ep) == 0, 75);
    // Both sides closed now: the end, and hung up.
    expect(poll(c, POLL.IN, 5000) & POLL.IN != 0, 76);
    expect(recv(c, &buf, 0) == 0, 77);
    expect(lib.close(c) == 0, 78);

    // Nobody listening: refused, at once or by SO_ERROR.
    expect(lib.close(listener) == 0, 80);
    const refused = socket(0);
    expect(connect(refused, LOOPBACK, port) == lib.err(.CONNREFUSED), 81);
    // The end it chose is still its name (as on Linux: a program that
    // asks right after a refusal is not told 0.0.0.0).
    expect(nameIsLoopback(refused), 88);
    expect(lib.close(refused) == 0, 82);
    const late = socket(SOCK.NONBLOCK);
    const begun = connect(late, LOOPBACK, port);
    if (begun != lib.err(.INPROGRESS) and begun != lib.err(.CONNREFUSED)) {
        lib.print("sockets: a connect to the closed port {d} gave {d}, from port {d}\n", .{ port, @as(i64, @bitCast(begun)), portOf(late, Sys.getsockname) orelse 0 });
    }
    expect(begun == lib.err(.INPROGRESS) or begun == lib.err(.CONNREFUSED), 83);
    if (begun == lib.err(.INPROGRESS)) {
        const revents = poll(late, POLL.OUT, 5000);
        expect(revents & POLL.ERR != 0, 84);
        expect(option(late, abi.SOL.SOCKET, abi.SO.ERROR) == @backingInt(abi.E.CONNREFUSED), 85);
        expect(option(late, abi.SOL.SOCKET, abi.SO.ERROR) == 0, 86); // told once
        expect(nameIsLoopback(late), 89);
    }
    expect(lib.close(late) == 0, 87);

    // A peer that goes away with data unread: a reset, then EPIPE.
    const l2 = socket(0);
    expect(bind(l2, .{ 0, 0, 0, 0 }, 0) == 0 and lib.syscall(Sys.listen, l2, 4, 0) == 0, 90);
    const port2 = portOf(l2, Sys.getsockname) orelse 0;
    const a = socket(0);
    expect(connect(a, LOOPBACK, port2) == 0, 91);
    const b = lib.syscall6(Sys.accept4, l2, 0, 0, 0, 0, 0);
    expect(!lib.isError(b), 92);
    expect(send(a, "never read", 0) == 10, 93);
    expect(poll(b, POLL.IN, 5000) == POLL.IN, 94);
    expect(lib.close(b) == 0, 95); // with data unread: the peer is reset
    expect(poll(a, POLL.IN, 5000) & (POLL.ERR | POLL.HUP) != 0, 96);
    const after = recv(a, &buf, 0);
    expect(after == lib.err(.CONNRESET), 97);
    expect(send(a, "x", abi.MSG.NOSIGNAL) == lib.err(.PIPE) or send(a, "x", abi.MSG.NOSIGNAL) == lib.err(.CONNRESET), 98);
    expect(lib.close(a) == 0 and lib.close(l2) == 0, 99);

    datagrams();
    echoes();
    lib.exit(0);
}

/// ICMP echo from a program (`ping`'s socket), over the loopback address.
fn echoes() void {
    const e = lib.syscall(Sys.socket, AF.INET, SOCK.DGRAM, abi.IPPROTO.ICMP);
    expect(!lib.isError(e), 300);
    // Its identifier is there from the start, where a port would be.
    const id = portOf(e, Sys.getsockname) orelse 0;
    expect(id != 0, 301);
    // An echo request: type 8, code 0; whatever the program writes for
    // the checksum and the identifier, the kernel puts in its own.
    var request = [_]u8{ 8, 0, 0xAA, 0xAA, 0xBB, 0xBB, 0x12, 0x34 } ++ "are you there".*;
    expect(sendTo(e, &request, LOOPBACK, 0) == request.len, 302);
    expect(poll(e, POLL.IN, 2000) == POLL.IN, 303);
    var reply: [64]u8 = undefined;
    var from: u16 = 0xFFFF;
    const n = recvFrom(e, &reply, 0, &from);
    // The reply whole, header first: type 0, our identifier, the
    // sequence number and the data as they were sent.
    expect(n == request.len and reply[0] == 0 and reply[1] == 0 and from == 0, 304);
    expect(std.mem.readInt(u16, reply[4..6], .big) == id and std.mem.readInt(u16, reply[6..8], .big) == 0x1234, 305);
    expect(std.mem.eql(u8, reply[8..n], "are you there"), 306);
    expect(recv(e, &reply, abi.MSG.DONTWAIT) == lib.err(.AGAIN), 307); // one request, one reply
    // Another socket's replies are its own: each has its identifier.
    const other = lib.syscall(Sys.socket, AF.INET, SOCK.DGRAM | SOCK.NONBLOCK, abi.IPPROTO.ICMP);
    expect(!lib.isError(other) and (portOf(other, Sys.getsockname) orelse id) != id, 308);
    request[7] = 0x35;
    expect(sendTo(other, &request, LOOPBACK, 0) == request.len, 309);
    expect(poll(other, POLL.IN, 2000) == POLL.IN and poll(e, POLL.IN, 0) == 0, 310);
    expect(recvFrom(other, &reply, 0, &from) == request.len and reply[7] == 0x35, 311);
    // A UDP datagram to the number that is its identifier is not for it.
    const u = datagramSocket(0);
    expect(sendTo(u, "not an echo", LOOPBACK, id) == 11, 312);
    expect(poll(e, POLL.IN, 50) == 0, 313);
    // Only echo requests are sent for a program; and they need an address.
    request[0] = 0; // an echo reply
    expect(sendTo(e, &request, LOOPBACK, 0) == lib.err(.INVAL), 314);
    request[0] = 8;
    expect(sendTo(e, request[0..7], LOOPBACK, 0) == lib.err(.INVAL), 315); // no whole header
    expect(send(e, &request, 0) == lib.err(.DESTADDRREQ), 316);
    expect(lib.syscall(Sys.socket, AF.INET, SOCK.STREAM, abi.IPPROTO.ICMP) == lib.err(.PROTONOSUPPORT), 317);
    expect(lib.close(u) == 0 and lib.close(other) == 0 and lib.close(e) == 0, 318);
}

fn datagramSocket(flags: u64) u64 {
    return lib.syscall(Sys.socket, AF.INET, SOCK.DGRAM | flags, 0);
}

fn sendTo(fd: u64, data: []const u8, addr: [4]u8, port: u16) u64 {
    const a = sockaddr(addr, port);
    return lib.syscall6(Sys.sendto, fd, @intFromPtr(data.ptr), data.len, 0, @intFromPtr(&a), @sizeOf(abi.SockaddrIn));
}

/// `recvfrom` with the sender's port stored in `from`.
fn recvFrom(fd: u64, buf: []u8, flags: u64, from: *u16) u64 {
    var a: abi.SockaddrIn = .{};
    var len: u32 = @sizeOf(abi.SockaddrIn);
    const n = lib.syscall6(Sys.recvfrom, fd, @intFromPtr(buf.ptr), buf.len, flags, @intFromPtr(&a), @intFromPtr(&len));
    from.* = std.mem.readInt(u16, &a.port, .big);
    return n;
}

/// UDP over the loopback address.
fn datagrams() void {
    var buf: [64]u8 = undefined;
    var from: u16 = 0;
    const a = datagramSocket(0);
    const b = datagramSocket(SOCK.NONBLOCK);
    expect(!lib.isError(a) and !lib.isError(b), 100);
    expect(option(a, abi.SOL.SOCKET, abi.SO.TYPE) == SOCK.DGRAM, 101);
    expect(lib.syscall(Sys.listen, a, 1, 0) == lib.err(.OPNOTSUPP), 102);
    expect(bind(a, LOOPBACK, 0) == 0, 103);
    const port_a = portOf(a, Sys.getsockname) orelse 0;
    expect(inRange(port_a), 104);
    const taken = datagramSocket(0);
    expect(bind(taken, LOOPBACK, port_a) == lib.err(.ADDRINUSE), 105);
    expect(lib.close(taken) == 0, 106);
    // Nothing there yet; no peer to send to.
    expect(recvFrom(b, &buf, 0, &from) == lib.err(.AGAIN), 107);
    expect(send(b, "nowhere", 0) == lib.err(.DESTADDRREQ), 108);
    expect(poll(a, POLL.IN | POLL.OUT, 0) == POLL.OUT, 109);
    // Sending gives a socket a port; the receiver sees it.
    expect(sendTo(b, "one", LOOPBACK, port_a) == 3, 110);
    expect(sendTo(b, "second datagram", LOOPBACK, port_a) == 15, 111);
    const port_b = portOf(b, Sys.getsockname) orelse 0;
    expect(inRange(port_b) and port_b != port_a, 112);
    expect(poll(a, POLL.IN, 5000) == POLL.IN, 113);
    expect(recvFrom(a, &buf, abi.MSG.PEEK, &from) == 3 and from == port_b, 114); // looked at: still there
    expect(recvFrom(a, &buf, 0, &from) == 3 and std.mem.eql(u8, buf[0..3], "one") and from == port_b, 114);
    // Datagrams stay apart, and one read into too small a buffer loses its rest.
    expect(recvFrom(a, buf[0..6], 0, &from) == 6 and std.mem.eql(u8, buf[0..6], "second"), 115);
    expect(recvFrom(a, &buf, abi.MSG.DONTWAIT, &from) == lib.err(.AGAIN), 116);
    // The answer, to where it came from; an empty datagram is one too.
    expect(sendTo(a, "back", LOOPBACK, port_b) == 4 and sendTo(a, "", LOOPBACK, port_b) == 0, 117);
    expect(poll(b, POLL.IN, 5000) == POLL.IN, 118);
    expect(recvFrom(b, &buf, 0, &from) == 4 and from == port_a, 119);
    expect(poll(b, POLL.IN, 5000) == POLL.IN and recvFrom(b, &buf, 0, &from) == 0 and from == port_a, 120);
    // Connected: `send` and `write` go to the peer, and only the peer is heard.
    expect(connect(b, LOOPBACK, port_a) == 0 and portOf(b, Sys.getpeername) == port_a, 121);
    expect(send(b, "via send", 0) == 8 and lib.syscall(Sys.write, b, @intFromPtr("via write"), 9) == 9, 122);
    expect(recvFrom(a, &buf, 0, &from) == 8 and recvFrom(a, &buf, 0, &from) == 9, 123);
    const stranger = datagramSocket(0);
    expect(sendTo(stranger, "not the peer", LOOPBACK, port_b) == 12, 124);
    expect(sendTo(a, "the peer", LOOPBACK, port_b) == 8, 125);
    expect(poll(b, POLL.IN, 5000) == POLL.IN, 126);
    expect(lib.read(b, &buf) == 8 and std.mem.eql(u8, buf[0..8], "the peer"), 127);
    expect(lib.read(b, &buf) == lib.err(.AGAIN), 128); // the stranger's never came
    // Longer than a frame, up to the longest there is (65507 bytes: an
    // IPv4 datagram of 65535 with its headers); one more is too long.
    const far = sockaddr(LOOPBACK, port_b);
    for ([_]usize{ 2000, 65507 }) |size| {
        for (huge[0..size], 0..) |*x, i| x.* = pattern(i + size);
        expect(lib.syscall6(Sys.sendto, a, @intFromPtr(&huge), size, 0, @intFromPtr(&far), @sizeOf(abi.SockaddrIn)) == size, 129);
        @memset(&huge, 0);
        expect(poll(b, POLL.IN, 5000) == POLL.IN and recvFrom(b, &huge, 0, &from) == size and from == port_a, 129);
        for (huge[0..size], 0..) |x, i| expect(x == pattern(i + size), 129);
    }
    expect(lib.syscall6(Sys.sendto, a, @intFromPtr(&huge), 65508, 0, @intFromPtr(&far), @sizeOf(abi.SockaddrIn)) == lib.err(.MSGSIZE), 130);
    // A reader that waits is woken by a datagram from a child.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child), 131);
    if (child == 0) {
        const ts: abi.TimeSpec = .{ .sec = 0, .nsec = 30_000_000 };
        _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
        lib.exit(if (sendTo(stranger, "from the child", LOOPBACK, port_a) == 14) 0 else 1);
    }
    expect(recvFrom(a, &buf, 0, &from) == 14 and std.mem.eql(u8, buf[0..14], "from the child"), 132);
    expect(wait(child) == 0, 133);
    expect(lib.close(a) == 0 and lib.close(b) == 0 and lib.close(stranger) == 0, 134);
    refusedDatagrams();
}

/// UDP to a port nobody has, over loopback: the machine answers with
/// ICMP "port unreachable", and a connected socket's next call fails
/// with `ECONNREFUSED`, once (as on Linux); an unconnected one is not
/// told.
fn refusedDatagrams() void {
    var buf: [16]u8 = undefined;
    var from: u16 = 0;
    // The discard port, which nothing here binds, and below the range
    // ports are chosen from: never a sender's own. (A port freed a moment
    // before could be the one chosen for the sender, once in some tens of
    // thousands of runs; what it sent then came to itself.)
    const closed: u16 = 9;
    const c = datagramSocket(SOCK.NONBLOCK);
    expect(connect(c, LOOPBACK, closed) == 0, 136);
    expect(portOf(c, Sys.getsockname) != closed, 136);
    expect(send(c, "anyone?", 0) == 7, 137); // sent: the answer comes after
    // The answer is there when the call returns (loopback is taken in
    // before it does): poll says so, `recv` tells it, then nothing more.
    expect(poll(c, POLL.IN, 0) == POLL.ERR, 138);
    expect(recvFrom(c, &buf, 0, &from) == lib.err(.CONNREFUSED), 139);
    expect(recvFrom(c, &buf, 0, &from) == lib.err(.AGAIN), 140);
    expect(poll(c, POLL.IN | POLL.OUT, 0) == POLL.OUT, 141);
    // Again: now `send` is the call that tells it (and sends nothing),
    // and `SO_ERROR` has nothing left; once more, and `SO_ERROR` takes it.
    expect(send(c, "anyone?", 0) == 7, 142);
    expect(send(c, "anyone?", 0) == lib.err(.CONNREFUSED), 143);
    expect(option(c, abi.SOL.SOCKET, abi.SO.ERROR) == 0, 144);
    expect(send(c, "anyone?", 0) == 7, 145);
    expect(option(c, abi.SOL.SOCKET, abi.SO.ERROR) == @backingInt(abi.E.CONNREFUSED), 146);
    expect(option(c, abi.SOL.SOCKET, abi.SO.ERROR) == 0, 146);
    // Not connected: nobody is told (it could not say which peer it was).
    const u = datagramSocket(SOCK.NONBLOCK);
    expect(sendTo(u, "anyone?", LOOPBACK, closed) == 7, 147);
    expect(sendTo(u, "anyone?", LOOPBACK, closed) == 7, 148);
    expect(recvFrom(u, &buf, 0, &from) == lib.err(.AGAIN), 149);
    expect(lib.close(c) == 0 and lib.close(u) == 0, 149);
}

/// Through the network card: the echo server on the host (10.0.2.2 with
/// QEMU's user networking) at `port` gets 100 KiB and sends it back.
fn hostEcho(port: u16) noreturn {
    const fd = socket(0);
    expect(!lib.isError(fd), 150);
    expect(setOption(fd, abi.IPPROTO.TCP, abi.TCP.NODELAY, 1) == 0, 151);
    expect(connect(fd, .{ 10, 0, 2, 2 }, port) == 0, 152);
    const total = 100 * 1024;
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child), 153);
    if (child == 0) {
        // The writer: a process of its own, so reading and writing go on
        // side by side on one connection (the descriptor is shared).
        var sent: usize = 0;
        while (sent < total) {
            const n = @min(big.len, total - sent);
            for (big[0..n], 0..) |*b, i| b.* = pattern(sent + i);
            if (!writeAll(fd, big[0..n])) lib.exit(1);
            sent += n;
        }
        lib.exit(0);
    }
    var got: usize = 0;
    while (got < total) {
        const n = lib.read(fd, big[0..@min(big.len, total - got)]);
        expect(!lib.isError(n) and n != 0, 154);
        for (big[0..n], 0..) |b, i| expect(b == pattern(got + i), 155);
        got += n;
    }
    expect(wait(child) == 0, 156);
    expect(lib.close(fd) == 0, 157);

    // The same over UDP: datagrams of different sizes, each back from the
    // host's port; the last longer than a frame, in fragments both ways.
    const udp = datagramSocket(0);
    expect(connect(udp, .{ 10, 0, 2, 2 }, port) == 0, 160);
    for ([_]usize{ 1, 512, 1472, 20000 }) |size| {
        for (huge[0..size], 0..) |*b, i| b.* = pattern(i + size);
        expect(send(udp, huge[0..size], 0) == size, 161);
        expect(poll(udp, POLL.IN, 5000) == POLL.IN, 162);
        @memset(&huge, 0);
        var from: u16 = 0;
        expect(recvFrom(udp, &huge, 0, &from) == size and from == port, 163);
        for (huge[0..size], 0..) |b, i| expect(b == pattern(i + size), 164);
    }
    expect(lib.close(udp) == 0, 165);
    lib.exit(0);
}
