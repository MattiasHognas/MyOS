//! `/test/readiness`: what `poll` and `epoll` report, exactly as Linux
//! does (every expectation here was seen on Linux first: the program runs
//! there as it is, `./test-readiness.elf all` to see every check):
//!
//! - hang-up, `POLLRDHUP` and error for pipes, TCP and UDP sockets and
//!   Unix-domain sockets of both kinds: when the peer shuts down writing,
//!   closes, resets; when we shut down; for a listener; for a socket that
//!   is not connected; for a failed non-blocking connect; the error told
//!   once (`SO_ERROR`, or the call that fails), and gone from `POLLERR`
//!   after;
//! - `EPOLLET`: reported again only on a new edge (new data where there
//!   was some is one; reading part of it is none, nor is an
//!   acknowledgment that brings nothing); `EPOLL_CTL_MOD` reports at once
//!   what holds; `EPOLLONESHOT` reports once until re-armed;
//! - `epoll_wait` with fewer events than are ready: the rest stay ready,
//!   taken in turn;
//! - an epoll instance watched by `poll` and by another instance, a wait
//!   on the outer one woken by a change two instances down, and the
//!   loops and depths `EPOLL_CTL_ADD` refuses (`ELOOP`);
//! - where `EPOLLEXCLUSIVE` may be used and where not (`EINVAL`).
//!
//! Exits with 0, or with the number of the first failing check.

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
const IN = POLL.IN;
const OUT = POLL.OUT;
const ERR = POLL.ERR;
const HUP = POLL.HUP;
const RDHUP = POLL.RDHUP;
/// Asked for in the table below: everything a socket may say.
const ASKED: i16 = IN | OUT | RDHUP;

var keep_going = false;
var failures: u64 = 0;

fn expect(ok: bool, check: u64) void {
    if (ok) return;
    if (!keep_going) lib.exit(check);
    lib.print("check {d} failed\n", .{check});
    if (failures == 0) failures = check;
}

/// What `poll` and an epoll instance (level-triggered, asking `ASKED`)
/// both say of `fd` now; expected to be `want`.
fn says(fd: u64, want: i16, check: u64) void {
    var entry: abi.PollFd = .{ .fd = @intCast(fd), .events = ASKED, .revents = 0 };
    _ = lib.syscall(Sys.poll, @intFromPtr(&entry), 1, 0);
    if (entry.revents != want and keep_going) lib.print("  poll said 0x{x}, not 0x{x}\n", .{ entry.revents, want });
    expect(entry.revents == want, check);
    const ep = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    defer _ = lib.close(ep);
    expect(ctl(ep, EPOLL.CTL_ADD, fd, @as(u32, @bitCast(@as(i32, ASKED))), 0) == 0, check);
    var out: [1]abi.EpollEvent = undefined;
    const n = lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&out), 1, 0, 0, 0);
    const got: u32 = if (n == 1) out[0].events else 0;
    if (got != @as(u16, @bitCast(want)) and keep_going) lib.print("  epoll said 0x{x}, not 0x{x}\n", .{ got, want });
    expect(got == @as(u16, @bitCast(want)), check);
}

/// Wait (up to 5 s) until `poll` says `bit` of `fd`: for what the other
/// end of a connection does to arrive.
fn until(fd: u64, bit: i16) void {
    var entry: abi.PollFd = .{ .fd = @intCast(fd), .events = bit, .revents = 0 };
    var tries: usize = 0;
    while (tries < 50) : (tries += 1) {
        _ = lib.syscall(Sys.poll, @intFromPtr(&entry), 1, 100);
        if (entry.revents & bit != 0) return;
    }
}

fn ctl(ep: u64, op: u64, fd: u64, mask: u32, data: u64) u64 {
    const ev: abi.EpollEvent = .{ .events = mask, .data = data };
    return lib.syscall6(Sys.epoll_ctl, ep, op, fd, @intFromPtr(&ev), 0, 0);
}

var events: [8]abi.EpollEvent = undefined;

fn wait(ep: u64, max: u64, timeout_ms: i64) u64 {
    return lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&events), max, @bitCast(timeout_ms), 0, 0);
}

fn pipe() [2]u64 {
    var p: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&p), 0, 0) == 0, 900);
    return .{ @intCast(p[0]), @intCast(p[1]) };
}

fn put(fd: u64, data: []const u8) void {
    expect(lib.syscall(Sys.write, fd, @intFromPtr(data.ptr), data.len) == data.len, 901);
}

fn take(fd: u64, n: usize) u64 {
    var buf: [64]u8 = undefined;
    return lib.read(fd, buf[0..n]);
}

fn closeAll(fds: []const u64) void {
    for (fds) |fd| _ = lib.close(fd);
}

fn sockaddr(port: u16) abi.SockaddrIn {
    var a: abi.SockaddrIn = .{ .addr = LOOPBACK };
    std.mem.writeInt(u16, &a.port, port, .big);
    return a;
}

fn socket(kind: u64) u64 {
    const fd = lib.syscall(Sys.socket, AF.INET, kind, 0);
    expect(!lib.isError(fd), 902);
    return fd;
}

fn bind(fd: u64, port: u16) u64 {
    const a = sockaddr(port);
    return lib.syscall(Sys.bind, fd, @intFromPtr(&a), @sizeOf(abi.SockaddrIn));
}

fn connect(fd: u64, port: u16) u64 {
    const a = sockaddr(port);
    return lib.syscall(Sys.connect, fd, @intFromPtr(&a), @sizeOf(abi.SockaddrIn));
}

fn portOf(fd: u64) u16 {
    var a: abi.SockaddrIn = .{};
    var len: u32 = @sizeOf(abi.SockaddrIn);
    _ = lib.syscall(Sys.getsockname, fd, @intFromPtr(&a), @intFromPtr(&len));
    return std.mem.readInt(u16, &a.port, .big);
}

fn listener() u64 {
    const l = socket(SOCK.STREAM);
    expect(bind(l, 0) == 0 and lib.syscall(Sys.listen, l, 8, 0) == 0, 903);
    return l;
}

fn accept(l: u64) u64 {
    return lib.syscall6(Sys.accept4, l, 0, 0, 0, 0, 0);
}

/// Two ends of a TCP connection over loopback.
fn tcpPair() [2]u64 {
    const l = listener();
    defer _ = lib.close(l);
    const c = socket(SOCK.STREAM);
    expect(connect(c, portOf(l)) == 0, 904);
    const s = accept(l);
    expect(!lib.isError(s), 905);
    return .{ c, s };
}

fn unixPair(kind: u64) [2]u64 {
    var p: [2]i32 = undefined;
    expect(lib.syscall6(Sys.socketpair, AF.UNIX, kind, 0, @intFromPtr(&p), 0, 0) == 0, 906);
    return .{ @intCast(p[0]), @intCast(p[1]) };
}

fn shutdown(fd: u64, how: u64) u64 {
    return lib.syscall(Sys.shutdown, fd, how, 0);
}

fn soError(fd: u64) u32 {
    var v: u32 = 0xFFFF;
    var len: u32 = 4;
    _ = lib.syscall6(Sys.getsockopt, fd, abi.SOL.SOCKET, abi.SO.ERROR, @intFromPtr(&v), @intFromPtr(&len), 0);
    return v;
}

fn send(fd: u64, data: []const u8) u64 {
    return lib.syscall6(Sys.sendto, fd, @intFromPtr(data.ptr), data.len, abi.MSG.NOSIGNAL, 0, 0);
}

fn sleepMs(ms: u64) void {
    const ts: abi.TimeSpec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
}

pub fn main() noreturn {
    const args = lib.argv();
    keep_going = args.len > 1 and std.mem.eql(u8, std.mem.span(args[1]), "all");
    pipes();
    tcp();
    udp();
    unixStream();
    unixDatagram();
    edges();
    oneShot();
    fairness();
    nesting();
    exclusiveRules();
    if (keep_going and failures != 0) lib.exit(failures);
    lib.exit(0);
}

/// Pipes: the reader hangs up when the last writer goes (after what is
/// left); the writer has an error when the last reader goes, and is
/// writable all the same (the write fails at once).
fn pipes() void {
    const p = pipe();
    says(p[0], 0, 1);
    says(p[1], OUT, 2);
    put(p[1], "x");
    _ = lib.close(p[1]);
    says(p[0], IN | HUP, 3);
    expect(take(p[0], 4) == 1, 4);
    says(p[0], HUP, 5);
    _ = lib.close(p[0]);
    const q = pipe();
    _ = lib.close(q[0]);
    says(q[1], OUT | ERR, 6);
    _ = lib.close(q[1]);
    // `POLLRDNORM` and `POLLWRNORM` when asked for.
    const r = pipe();
    put(r[1], "y");
    var two = [2]abi.PollFd{ .{ .fd = @intCast(r[0]), .events = IN | POLL.RDNORM, .revents = 0 }, .{ .fd = @intCast(r[1]), .events = POLL.WRNORM, .revents = 0 } };
    expect(lib.syscall(Sys.poll, @intFromPtr(&two), 2, 0) == 2 and two[0].revents == IN | POLL.RDNORM and two[1].revents == POLL.WRNORM, 7);
    closeAll(&r);
}

fn tcp() void {
    // Not connected: hung up (Linux's TCP_CLOSE), and writable.
    const f = socket(SOCK.STREAM);
    says(f, OUT | HUP, 10);
    expect(bind(f, 0) == 0, 11);
    says(f, OUT | HUP, 12);
    // A listener: readable while a connection waits, nothing else.
    expect(lib.syscall(Sys.listen, f, 4, 0) == 0, 13);
    says(f, 0, 14);
    const c = socket(SOCK.STREAM);
    expect(connect(c, portOf(f)) == 0, 15);
    until(f, IN);
    says(f, IN, 16);
    says(c, OUT, 17);
    closeAll(&.{ c, f });

    // The peer shuts down writing: readable and RDHUP; our own SHUT_WR
    // changes nothing we are told; both: a hang-up.
    {
        const p = tcpPair();
        expect(shutdown(p[1], abi.SHUT.WR) == 0, 20);
        until(p[0], RDHUP);
        says(p[0], IN | OUT | RDHUP, 21);
        says(p[1], OUT, 22);
        expect(shutdown(p[0], abi.SHUT.WR) == 0, 23);
        until(p[0], HUP);
        says(p[0], IN | OUT | HUP | RDHUP, 24);
        until(p[1], HUP);
        says(p[1], IN | OUT | HUP | RDHUP, 25);
        closeAll(&p);
    }
    // Our SHUT_RD: readable (the end) and RDHUP; then SHUT_WR: a
    // hang-up, whatever the peer does; the peer sees our FIN.
    {
        const p = tcpPair();
        expect(shutdown(p[0], abi.SHUT.RD) == 0, 26);
        says(p[0], IN | OUT | RDHUP, 27);
        expect(shutdown(p[0], abi.SHUT.WR) == 0, 28);
        says(p[0], IN | OUT | HUP | RDHUP, 29);
        until(p[1], RDHUP);
        says(p[1], IN | OUT | RDHUP, 30);
        closeAll(&p);
        const q = tcpPair();
        expect(shutdown(q[0], abi.SHUT.RDWR) == 0, 31);
        says(q[0], IN | OUT | HUP | RDHUP, 32);
        closeAll(&q);
    }
    // The peer closes: as its SHUT_WR.
    {
        const p = tcpPair();
        _ = lib.close(p[1]);
        until(p[0], RDHUP);
        says(p[0], IN | OUT | RDHUP, 33);
        _ = lib.close(p[0]);
    }
    // The peer closes with bytes it has not read: a reset. Everything,
    // with the error; told once (the read), then the end, and EPIPE.
    {
        const p = tcpPair();
        expect(send(p[0], "unread") == 6, 34);
        until(p[1], IN);
        _ = lib.close(p[1]);
        until(p[0], ERR);
        says(p[0], IN | OUT | ERR | HUP | RDHUP, 35);
        expect(take(p[0], 8) == lib.err(.CONNRESET), 36);
        says(p[0], IN | OUT | HUP | RDHUP, 37);
        expect(take(p[0], 8) == 0, 38);
        expect(send(p[0], "x") == lib.err(.PIPE), 39);
        expect(soError(p[0]) == 0, 40);
        _ = lib.close(p[0]);
    }
    // The same, told by SO_ERROR instead.
    {
        const p = tcpPair();
        expect(send(p[0], "unread") == 6, 41);
        until(p[1], IN);
        _ = lib.close(p[1]);
        until(p[0], ERR);
        expect(soError(p[0]) == @intFromEnum(abi.E.CONNRESET), 42);
        says(p[0], IN | OUT | HUP | RDHUP, 43);
        _ = lib.close(p[0]);
    }
    // A non-blocking connect that fails: shut down both ways, with the
    // error until SO_ERROR takes it.
    {
        const l = listener();
        const port = portOf(l);
        _ = lib.close(l);
        const s = socket(SOCK.STREAM | SOCK.NONBLOCK);
        const begun = connect(s, port);
        expect(begun == lib.err(.INPROGRESS) or begun == lib.err(.CONNREFUSED), 44);
        if (begun == lib.err(.INPROGRESS)) {
            until(s, ERR);
            says(s, IN | OUT | ERR | HUP | RDHUP, 45);
            expect(soError(s) == @intFromEnum(abi.E.CONNREFUSED), 46);
        }
        says(s, IN | OUT | HUP | RDHUP, 47);
        _ = lib.close(s);
    }
}

fn udp() void {
    // No peer: shutdown says ENOTCONN, and shuts down all the same.
    const u = socket(SOCK.DGRAM);
    says(u, OUT, 50);
    expect(shutdown(u, abi.SHUT.RD) == lib.err(.NOTCONN), 51);
    says(u, IN | OUT | RDHUP, 52);
    expect(shutdown(u, abi.SHUT.WR) == lib.err(.NOTCONN), 53);
    says(u, IN | OUT | HUP | RDHUP, 54);
    _ = lib.close(u);
    // With a peer: SHUT_WR changes nothing poll says; sending is EPIPE.
    const v = socket(SOCK.DGRAM);
    expect(connect(v, 9) == 0, 55);
    says(v, OUT, 56);
    expect(shutdown(v, abi.SHUT.WR) == 0, 57);
    says(v, OUT, 58);
    expect(send(v, "x") == lib.err(.PIPE), 59);
    _ = lib.close(v);
    // A peer that is not there: an error, told once.
    const gone = socket(SOCK.DGRAM);
    expect(bind(gone, 0) == 0, 60);
    const port = portOf(gone);
    _ = lib.close(gone);
    const w = socket(SOCK.DGRAM);
    expect(connect(w, port) == 0 and send(w, "x") == 1, 61);
    until(w, ERR);
    says(w, OUT | ERR, 62);
    expect(soError(w) == @intFromEnum(abi.E.CONNREFUSED), 63);
    says(w, OUT, 64);
    _ = lib.close(w);
}

fn unixStream() void {
    {
        const p = unixPair(SOCK.STREAM);
        says(p[0], OUT, 70);
        expect(shutdown(p[1], abi.SHUT.WR) == 0, 71);
        says(p[0], IN | OUT | RDHUP, 72);
        says(p[1], OUT, 73);
        expect(shutdown(p[0], abi.SHUT.WR) == 0, 74);
        says(p[0], IN | OUT | HUP | RDHUP, 75);
        closeAll(&p);
    }
    {
        const p = unixPair(SOCK.STREAM);
        expect(shutdown(p[0], abi.SHUT.RD) == 0, 76);
        says(p[0], IN | OUT | RDHUP, 77);
        says(p[1], OUT, 78); // it can write no more, and is told nothing
        _ = lib.close(p[1]);
        says(p[0], IN | OUT | HUP | RDHUP, 79);
        _ = lib.close(p[0]);
    }
    {
        const p = unixPair(SOCK.STREAM);
        _ = lib.close(p[1]);
        says(p[0], IN | OUT | HUP | RDHUP, 80);
        _ = lib.close(p[0]);
    }
    // The peer closes with bytes it has not read: ECONNRESET, told once
    // (by SO_ERROR here, by a read there).
    {
        const p = unixPair(SOCK.STREAM);
        put(p[0], "x");
        _ = lib.close(p[1]);
        says(p[0], IN | OUT | ERR | HUP | RDHUP, 81);
        expect(soError(p[0]) == @intFromEnum(abi.E.CONNRESET), 82);
        says(p[0], IN | OUT | HUP | RDHUP, 83);
        _ = lib.close(p[0]);
        const q = unixPair(SOCK.STREAM);
        put(q[0], "x");
        _ = lib.close(q[1]);
        expect(take(q[0], 4) == lib.err(.CONNRESET), 84);
        expect(take(q[0], 4) == 0, 85);
        _ = lib.close(q[0]);
    }
    // Closed after writing, with nothing of ours unread: no error.
    {
        const p = unixPair(SOCK.STREAM);
        put(p[1], "x");
        _ = lib.close(p[1]);
        says(p[0], IN | OUT | HUP | RDHUP, 86);
        _ = lib.close(p[0]);
    }
    // Not connected: hung up and writable. A listener: readable while a
    // connection waits, never writable.
    const f = lib.syscall(Sys.socket, AF.UNIX, SOCK.STREAM, 0);
    says(f, OUT | HUP, 87);
    var addr: abi.SockaddrUn = .{};
    const name = std.fmt.bufPrint(addr.path[1..], "readiness-{d}", .{lib.syscall(Sys.getpid, 0, 0, 0)}) catch unreachable;
    const len = 2 + 1 + name.len;
    expect(lib.syscall(Sys.bind, f, @intFromPtr(&addr), len) == 0 and lib.syscall(Sys.listen, f, 4, 0) == 0, 88);
    says(f, 0, 89);
    const c = lib.syscall(Sys.socket, AF.UNIX, SOCK.STREAM, 0);
    expect(lib.syscall(Sys.connect, c, @intFromPtr(&addr), len) == 0, 90);
    says(f, IN, 91);
    closeAll(&.{ c, f });
}

fn unixDatagram() void {
    // Only its own shutdown counts.
    const f = lib.syscall(Sys.socket, AF.UNIX, SOCK.DGRAM, 0);
    says(f, OUT, 95);
    expect(shutdown(f, abi.SHUT.RD) == 0, 96);
    says(f, IN | OUT | RDHUP, 97);
    expect(shutdown(f, abi.SHUT.WR) == 0, 98);
    says(f, IN | OUT | HUP | RDHUP, 99);
    _ = lib.close(f);
    const p = unixPair(SOCK.DGRAM);
    says(p[0], OUT, 100);
    expect(shutdown(p[1], abi.SHUT.WR) == 0, 101);
    says(p[0], OUT, 102);
    _ = lib.close(p[1]);
    says(p[0], OUT, 103);
    _ = lib.close(p[0]);
}

/// Edge-triggered: once per edge.
fn edges() void {
    const ep = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    // A pipe: new bytes where there were some already are a new edge;
    // reading some of them is none.
    const p = pipe();
    expect(ctl(ep, EPOLL.CTL_ADD, p[0], EPOLL.IN | EPOLL.ET, 1) == 0, 110);
    expect(wait(ep, 8, 0) == 0, 111);
    put(p[1], "abc");
    expect(wait(ep, 8, 0) == 1 and events[0].data == 1 and events[0].events == EPOLL.IN, 112);
    expect(wait(ep, 8, 0) == 0, 113); // nothing new
    expect(take(p[0], 1) == 1, 114);
    expect(wait(ep, 8, 0) == 0, 115); // a read is no edge for the reader
    put(p[1], "d");
    expect(wait(ep, 8, 0) == 1 and events[0].data == 1, 116); // more data: an edge
    expect(wait(ep, 8, 0) == 0, 117);
    // Re-armed with EPOLL_CTL_MOD: reported at once while it holds.
    expect(ctl(ep, EPOLL.CTL_MOD, p[0], EPOLL.IN | EPOLL.ET, 2) == 0, 118);
    expect(wait(ep, 8, 0) == 1 and events[0].data == 2, 119);
    expect(wait(ep, 8, 0) == 0, 120);
    // The last writer goes: an edge (a hang-up).
    _ = lib.close(p[1]);
    expect(wait(ep, 8, 0) == 1 and events[0].events == EPOLL.IN | EPOLL.HUP, 121);
    expect(wait(ep, 8, 0) == 0, 122);
    _ = lib.close(p[0]);

    // An eventfd: each write is an edge for reading, each read is none.
    const e = lib.syscall(Sys.eventfd2, 0, abi.EFD.NONBLOCK, 0);
    expect(ctl(ep, EPOLL.CTL_ADD, e, EPOLL.IN | EPOLL.ET, 3) == 0, 123);
    var one: u64 = 1;
    _ = lib.syscall(Sys.write, e, @intFromPtr(&one), 8);
    expect(wait(ep, 8, 0) == 1 and events[0].data == 3, 124);
    _ = lib.syscall(Sys.write, e, @intFromPtr(&one), 8);
    expect(wait(ep, 8, 0) == 1 and events[0].data == 3, 125);
    expect(wait(ep, 8, 0) == 0, 126);
    var got: u64 = 0;
    _ = lib.syscall(Sys.read, e, @intFromPtr(&got), 8);
    expect(got == 2 and wait(ep, 8, 0) == 0, 127);
    _ = lib.close(e);

    // A Unix-domain stream: the same.
    const u = unixPair(SOCK.STREAM);
    expect(ctl(ep, EPOLL.CTL_ADD, u[0], EPOLL.IN | EPOLL.RDHUP | EPOLL.ET, 4) == 0, 128);
    expect(wait(ep, 8, 0) == 0, 129);
    put(u[1], "ab");
    expect(wait(ep, 8, 0) == 1 and events[0].events == EPOLL.IN, 130);
    expect(take(u[0], 1) == 1 and wait(ep, 8, 0) == 0, 131);
    put(u[0], "to the other end");
    expect(wait(ep, 8, 0) == 0, 132); // what we write is no edge for our reading
    put(u[1], "c");
    expect(wait(ep, 8, 0) == 1, 133);
    expect(shutdown(u[1], abi.SHUT.WR) == 0, 134);
    expect(wait(ep, 8, 0) == 1 and events[0].events == EPOLL.IN | EPOLL.RDHUP, 135);
    expect(wait(ep, 8, 0) == 0, 136);
    closeAll(&u);

    // TCP: new data an edge, our read and an acknowledgment of what we
    // sent none (given time to come).
    const t = tcpPair();
    expect(ctl(ep, EPOLL.CTL_ADD, t[0], EPOLL.IN | EPOLL.RDHUP | EPOLL.ET, 5) == 0, 137);
    expect(wait(ep, 8, 0) == 0, 138);
    expect(send(t[1], "ab") == 2, 139);
    expect(wait(ep, 8, 5000) == 1 and events[0].events == EPOLL.IN, 140);
    expect(take(t[0], 1) == 1, 141);
    expect(send(t[0], "to the other end") == 16, 142);
    until(t[1], IN);
    expect(take(t[1], 64) == 16, 143);
    expect(wait(ep, 8, 200) == 0, 144);
    expect(send(t[1], "c") == 1, 145);
    expect(wait(ep, 8, 5000) == 1 and events[0].data == 5, 146);
    expect(shutdown(t[1], abi.SHUT.WR) == 0, 147);
    expect(wait(ep, 8, 5000) == 1 and events[0].events == EPOLL.IN | EPOLL.RDHUP, 148);
    expect(wait(ep, 8, 100) == 0, 149);
    closeAll(&t);
    _ = lib.close(ep);
}

/// One-shot: one report, then nothing until EPOLL_CTL_MOD arms it again;
/// armed, it reports at once what holds.
fn oneShot() void {
    const ep = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    const p = pipe();
    expect(ctl(ep, EPOLL.CTL_ADD, p[0], EPOLL.IN | EPOLL.ONESHOT, 1) == 0, 150);
    put(p[1], "a");
    expect(wait(ep, 8, 0) == 1 and events[0].data == 1, 151);
    expect(wait(ep, 8, 0) == 0, 152); // still readable: disabled
    put(p[1], "b");
    expect(wait(ep, 8, 0) == 0, 153); // a new edge: still disabled
    expect(ctl(ep, EPOLL.CTL_MOD, p[0], EPOLL.IN | EPOLL.ONESHOT, 2) == 0, 154);
    expect(wait(ep, 8, 0) == 1 and events[0].data == 2, 155);
    expect(wait(ep, 8, 0) == 0, 156);
    // With EPOLLET as well: the same, once per arming.
    expect(ctl(ep, EPOLL.CTL_MOD, p[0], EPOLL.IN | EPOLL.ONESHOT | EPOLL.ET, 3) == 0, 157);
    expect(wait(ep, 8, 0) == 1 and events[0].data == 3, 158);
    put(p[1], "c");
    expect(wait(ep, 8, 0) == 0, 159);
    // A watch for nothing (events 0) still says a hang-up, as Linux does.
    expect(ctl(ep, EPOLL.CTL_MOD, p[0], 0, 4) == 0, 160);
    expect(wait(ep, 8, 0) == 0, 161);
    _ = lib.close(p[1]);
    expect(wait(ep, 8, 0) == 1 and events[0].events == EPOLL.HUP and events[0].data == 4, 162);
    _ = lib.close(p[0]);
    _ = lib.close(ep);
}

/// Fewer events asked for than are ready: the rest stay ready, and are
/// taken in turn.
fn fairness() void {
    const ep = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    var ps: [3][2]u64 = undefined;
    for (&ps, 0..) |*p, i| {
        p.* = pipe();
        expect(ctl(ep, EPOLL.CTL_ADD, p[0], EPOLL.IN, 10 + i) == 0, 170);
    }
    for (ps) |p| put(p[1], "x");
    var seen: [6]u64 = undefined;
    for (&seen) |*s| {
        expect(wait(ep, 1, 0) == 1, 171);
        s.* = events[0].data;
    }
    expect(seen[0] != seen[1] and seen[1] != seen[2] and seen[0] != seen[2], 172); // all three, one each
    expect(seen[3] == seen[0] and seen[4] == seen[1] and seen[5] == seen[2], 173); // and again, in turn
    expect(wait(ep, 8, 0) == 3, 174);
    for (ps) |p| closeAll(&p);
    _ = lib.close(ep);
}

var nest_fd: u64 = 0;

/// Epoll instances watched by `poll` and by each other.
fn nesting() void {
    const inner = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    const outer = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    const top = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    const p = pipe();
    expect(ctl(inner, EPOLL.CTL_ADD, p[0], EPOLL.IN, 1) == 0, 180);
    expect(ctl(outer, EPOLL.CTL_ADD, inner, EPOLL.IN, 2) == 0, 181);
    expect(ctl(top, EPOLL.CTL_ADD, outer, EPOLL.IN, 3) == 0, 182);
    var pf: abi.PollFd = .{ .fd = @intCast(inner), .events = IN | OUT, .revents = 0 };
    expect(lib.syscall(Sys.poll, @intFromPtr(&pf), 1, 0) == 0, 183);
    expect(wait(outer, 8, 0) == 0 and wait(top, 8, 0) == 0, 184);
    put(p[1], "x");
    // Readable (never writable), all the way up.
    expect(lib.syscall(Sys.poll, @intFromPtr(&pf), 1, 0) == 1 and pf.revents == IN, 185);
    expect(wait(top, 8, 0) == 1 and events[0].data == 3 and events[0].events == EPOLL.IN, 186);
    expect(wait(outer, 8, 0) == 1 and events[0].data == 2 and events[0].events == EPOLL.IN, 187);
    expect(wait(inner, 8, 0) == 1 and events[0].data == 1, 188);
    // Read: not readable any more, at any level.
    expect(take(p[0], 4) == 1, 189);
    pf.revents = 0;
    expect(lib.syscall(Sys.poll, @intFromPtr(&pf), 1, 0) == 0, 190);
    expect(wait(top, 8, 0) == 0 and wait(outer, 8, 0) == 0, 191);
    // A wait on the top one for ever, woken by a write two levels down.
    nest_fd = p[1];
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        sleepMs(50);
        put(nest_fd, "y");
        lib.exit(0);
    }
    expect(wait(top, 8, 10_000) == 1 and events[0].data == 3, 192);
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    expect(status == 0, 193);
    // And `poll` on it, for ever, woken the same way.
    expect(take(p[0], 4) == 1, 194);
    const child2 = lib.syscall(Sys.fork, 0, 0, 0);
    if (child2 == 0) {
        sleepMs(50);
        put(nest_fd, "z");
        lib.exit(0);
    }
    var tp: abi.PollFd = .{ .fd = @intCast(top), .events = IN, .revents = 0 };
    expect(lib.syscall(Sys.poll, @intFromPtr(&tp), 1, 10_000) == 1 and tp.revents == IN, 195);
    _ = lib.syscall6(Sys.wait4, child2, @intFromPtr(&status), 0, 0, 0, 0);
    // Edge-triggered on an instance: once, and again when something
    // below becomes ready. (Linux also says nothing for a change of what
    // is ready already below a level-triggered watch; MyOS says it again.)
    expect(ctl(top, EPOLL.CTL_MOD, outer, EPOLL.IN | EPOLL.ET, 4) == 0, 196);
    expect(wait(top, 8, 0) == 1 and wait(top, 8, 0) == 0, 197);
    expect(take(p[0], 4) == 1 and wait(inner, 8, 0) == 0, 198);
    put(p[1], "w");
    expect(wait(top, 8, 0) == 1 and events[0].data == 4, 199);
    expect(wait(top, 8, 0) == 0, 212);

    // Loops: refused, with ELOOP; itself (under another number too): EINVAL.
    expect(ctl(inner, EPOLL.CTL_ADD, top, EPOLL.IN, 0) == lib.err(.LOOP), 200);
    expect(ctl(inner, EPOLL.CTL_ADD, outer, EPOLL.IN, 0) == lib.err(.LOOP), 201);
    const again = lib.syscall(Sys.dup, inner, 0, 0);
    expect(ctl(inner, EPOLL.CTL_ADD, again, EPOLL.IN, 0) == lib.err(.INVAL), 202);
    _ = lib.close(again);
    closeAll(&.{ top, outer, inner });
    closeAll(&p);

    // Depth: a chain of five instances (four watches) is the most. e[i+1]
    // watches e[i]; one more above, or below the bottom, is refused.
    var e: [6]u64 = undefined;
    for (&e) |*one| one.* = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    for (0..4) |i| expect(ctl(e[i + 1], EPOLL.CTL_ADD, e[i], EPOLL.IN, i) == 0, 203);
    expect(ctl(e[5], EPOLL.CTL_ADD, e[4], EPOLL.IN, 0) == lib.err(.LOOP), 204);
    expect(ctl(e[0], EPOLL.CTL_ADD, e[5], EPOLL.IN, 0) == lib.err(.LOOP), 205);
    // Cut in the middle (e0 < e1 < e2, e3 < e4), the halves join
    // otherwise: e5 above e4, e2 above e5 (e3 < e4 < e5 < e2 and
    // e0 < e1 < e2), then x above... below e3 is fine (four watches up
    // from x), and y below x is one too many.
    expect(ctl(e[3], EPOLL.CTL_DEL, e[2], 0, 0) == 0, 206);
    expect(ctl(e[5], EPOLL.CTL_ADD, e[4], EPOLL.IN, 0) == 0, 207);
    expect(ctl(e[2], EPOLL.CTL_ADD, e[5], EPOLL.IN, 0) == 0, 208);
    const x = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    const y = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    expect(ctl(e[3], EPOLL.CTL_ADD, x, EPOLL.IN, 0) == 0, 209);
    expect(ctl(x, EPOLL.CTL_ADD, y, EPOLL.IN, 0) == lib.err(.LOOP), 210);
    expect(ctl(e[0], EPOLL.CTL_ADD, y, EPOLL.IN, 0) == 0, 211); // e0 has two above it
    closeAll(&e);
    closeAll(&.{ x, y });
}

/// Where EPOLLEXCLUSIVE may be given.
fn exclusiveRules() void {
    const ep = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    const other = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    const p = pipe();
    const q = pipe();
    expect(ctl(ep, EPOLL.CTL_ADD, p[0], EPOLL.IN | EPOLL.EXCLUSIVE, 1) == 0, 220);
    expect(ctl(ep, EPOLL.CTL_ADD, p[1], EPOLL.OUT | EPOLL.ET | EPOLL.EXCLUSIVE | EPOLL.HUP | EPOLL.ERR, 2) == 0, 221);
    // Not changed afterwards, nor asked for with EPOLL_CTL_MOD.
    expect(ctl(ep, EPOLL.CTL_MOD, p[0], EPOLL.IN, 1) == lib.err(.INVAL), 222);
    expect(ctl(ep, EPOLL.CTL_ADD, q[0], EPOLL.IN, 3) == 0, 223);
    expect(ctl(ep, EPOLL.CTL_MOD, q[0], EPOLL.IN | EPOLL.EXCLUSIVE, 3) == lib.err(.INVAL), 224);
    expect(ctl(ep, EPOLL.CTL_MOD, q[1], EPOLL.IN | EPOLL.EXCLUSIVE, 3) == lib.err(.INVAL), 225); // before ENOENT
    // Only with IN, OUT, WAKEUP, ET (and HUP, ERR).
    expect(ctl(ep, EPOLL.CTL_ADD, q[1], EPOLL.OUT | EPOLL.EXCLUSIVE | EPOLL.RDHUP, 4) == lib.err(.INVAL), 226);
    expect(ctl(ep, EPOLL.CTL_ADD, q[1], EPOLL.OUT | EPOLL.EXCLUSIVE | EPOLL.ONESHOT, 4) == lib.err(.INVAL), 227);
    expect(ctl(ep, EPOLL.CTL_ADD, q[1], EPOLL.OUT | EPOLL.EXCLUSIVE | EPOLL.PRI, 4) == lib.err(.INVAL), 228);
    // Not on an epoll instance.
    expect(ctl(ep, EPOLL.CTL_ADD, other, EPOLL.IN | EPOLL.EXCLUSIVE, 5) == lib.err(.INVAL), 229);
    expect(ctl(ep, EPOLL.CTL_ADD, other, EPOLL.IN, 5) == 0, 230);
    // Reported as any other; taken off as any other.
    put(p[1], "x");
    expect(wait(ep, 8, 0) == 2, 231);
    expect(ctl(ep, EPOLL.CTL_DEL, p[0], 0, 0) == 0 and ctl(ep, EPOLL.CTL_DEL, p[1], 0, 0) == 0, 232);
    closeAll(&.{ ep, other, p[0], p[1], q[0], q[1] });
}
