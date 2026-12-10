//! `/test/unix`: Unix-domain sockets (`unix.zig`).
//!
//! - `socketpair`: bytes both ways, looking without taking (`MSG_PEEK`),
//!   not waiting (`EAGAIN`), `poll`, shutting one direction down, who is
//!   at the other end (`SO_PEERCRED`), what a closed peer leaves behind
//!   (the end for reads, `EPIPE` for writes);
//! - a socket bound to a path in `/tmp`: what `stat` and `open` say of it,
//!   a child that connects and sends 200 KiB, checked; names that are
//!   taken, missing, or no socket; a full queue of connections;
//! - a path given without its NUL (its length ending with it, as D-Bus
//!   gives it), and one that fills `sun_path` whole;
//! - an abstract name (one that starts with a NUL), gone with its socket;
//! - datagrams: kept apart, with their senders' names, to a path and to a
//!   peer; one too long; one sent where nobody is;
//! - `epoll`: readable when bytes come, the peer's shutdown as
//!   `EPOLLRDHUP`.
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
const Addr = abi.SockaddrUn;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

/// The address of the socket named `name` (a path, or an abstract name
/// starting with a NUL), and its length as the calls want it.
fn address(name: []const u8, len: *u32) Addr {
    var a: Addr = .{};
    @memcpy(a.path[0..name.len], name);
    // A path with its NUL; an abstract name exactly as long as it is.
    len.* = @intCast(2 + name.len + @intFromBool(name.len != 0 and name[0] != 0));
    return a;
}

fn socket(kind: u64) u64 {
    return lib.syscall(Sys.socket, AF.UNIX, kind, 0);
}

fn bind(fd: u64, name: []const u8) u64 {
    var len: u32 = 0;
    const a = address(name, &len);
    return lib.syscall(Sys.bind, fd, @intFromPtr(&a), len);
}

fn connect(fd: u64, name: []const u8) u64 {
    var len: u32 = 0;
    const a = address(name, &len);
    return lib.syscall(Sys.connect, fd, @intFromPtr(&a), len);
}

fn sendTo(fd: u64, data: []const u8, name: []const u8) u64 {
    var len: u32 = 0;
    const a = address(name, &len);
    return lib.syscall6(Sys.sendto, fd, @intFromPtr(data.ptr), data.len, 0, @intFromPtr(&a), len);
}

fn send(fd: u64, data: []const u8, flags: u64) u64 {
    return lib.syscall6(Sys.sendto, fd, @intFromPtr(data.ptr), data.len, flags, 0, 0);
}

fn recv(fd: u64, buf: []u8, flags: u64) u64 {
    return lib.syscall6(Sys.recvfrom, fd, @intFromPtr(buf.ptr), buf.len, flags, 0, 0);
}

/// `recvfrom`, with the sender's name (what follows the family) in `name`
/// and its length in `name_len`.
fn recvFrom(fd: u64, buf: []u8, name: *[108]u8, name_len: *usize) u64 {
    var a: Addr = .{};
    var len: u32 = @sizeOf(Addr);
    const n = lib.syscall6(Sys.recvfrom, fd, @intFromPtr(buf.ptr), buf.len, 0, @intFromPtr(&a), @intFromPtr(&len));
    name.* = a.path;
    name_len.* = if (len >= 2) len - 2 else 0;
    return n;
}

fn pair(kind: u64, fds: *[2]i32) u64 {
    return lib.syscall6(Sys.socketpair, AF.UNIX, kind, 0, @intFromPtr(fds), 0, 0);
}

fn poll(fd: u64, events: i16, timeout_ms: u64) i16 {
    var entry: abi.PollFd = .{ .fd = @intCast(fd), .events = events, .revents = 0 };
    _ = lib.syscall(Sys.poll, @intFromPtr(&entry), 1, timeout_ms);
    return entry.revents;
}

fn option(fd: u64, name: u64) ?u32 {
    var value: u32 = 0xFFFF_FFFF;
    var len: u32 = 4;
    if (lib.syscall6(Sys.getsockopt, fd, abi.SOL.SOCKET, name, @intFromPtr(&value), @intFromPtr(&len), 0) != 0) return null;
    return value;
}

fn peerPid(fd: u64) ?i32 {
    var cred: abi.Ucred = .{ .pid = -1, .uid = 99, .gid = 99 };
    var len: u32 = @sizeOf(abi.Ucred);
    if (lib.syscall6(Sys.getsockopt, fd, abi.SOL.SOCKET, abi.SO.PEERCRED, @intFromPtr(&cred), @intFromPtr(&len), 0) != 0) return null;
    if (len != @sizeOf(abi.Ucred) or cred.uid != 0 or cred.gid != 0) return null;
    return cred.pid;
}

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

fn wait(child: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

fn pattern(i: usize) u8 {
    return @truncate(i *% 41 +% (i >> 7));
}

fn fileKind(path: [*:0]const u8) u32 {
    var st: abi.Stat = undefined;
    if (lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0) != 0) return 0;
    return st.mode & abi.S.IFMT;
}

const TOTAL = 200 * 1024;
var big: [8192]u8 = undefined;

pub fn main() noreturn {
    // SIGPIPE ignored, as servers do: a write to a closed peer is an error.
    const ignore: abi.SigAction = .{ .handler = 1, .flags = 0, .restorer = 0, .mask = 0 };
    _ = lib.syscall6(Sys.rt_sigaction, 13, @intFromPtr(&ignore), 0, 8, 0, 0);
    const me: i32 = @intCast(lib.syscall(Sys.getpid, 0, 0, 0));
    var buf: [64]u8 = undefined;

    // --- What is refused.
    expect(lib.syscall(Sys.socket, AF.UNIX, 5, 0) == lib.err(.PROTONOSUPPORT), 1); // SOCK_SEQPACKET: not yet
    expect(lib.syscall(Sys.socket, AF.UNIX, SOCK.STREAM, 6) == lib.err(.PROTONOSUPPORT), 2);
    var fds: [2]i32 = undefined;
    expect(lib.syscall6(Sys.socketpair, AF.INET, SOCK.STREAM, 0, @intFromPtr(&fds), 0, 0) == lib.err(.OPNOTSUPP), 3);
    expect(lib.syscall6(Sys.socketpair, AF.UNIX, SOCK.STREAM, 0, 8, 0, 0) == lib.err(.FAULT), 4);

    // --- A pair: bytes both ways.
    expect(pair(SOCK.STREAM | SOCK.CLOEXEC, &fds) == 0, 10);
    const a: u64 = @intCast(fds[0]);
    const b: u64 = @intCast(fds[1]);
    var st: abi.Stat = undefined;
    expect(lib.syscall(Sys.fstat, a, @intFromPtr(&st), 0) == 0 and st.mode & abi.S.IFMT == abi.S.IFSOCK, 11);
    expect(option(a, abi.SO.TYPE) == SOCK.STREAM and option(a, abi.SO.DOMAIN) == AF.UNIX, 12);
    expect(peerPid(a) == me and peerPid(b) == me, 13);
    expect(poll(a, POLL.IN | POLL.OUT, 0) == POLL.OUT, 14);
    expect(recv(a, &buf, abi.MSG.DONTWAIT) == lib.err(.AGAIN), 15);
    expect(send(a, "ping", 0) == 4, 16);
    expect(poll(b, POLL.IN, 0) == POLL.IN, 17);
    expect(recv(b, buf[0..2], abi.MSG.PEEK) == 2 and std.mem.eql(u8, buf[0..2], "pi"), 18);
    expect(recv(b, &buf, 0) == 4 and std.mem.eql(u8, buf[0..4], "ping"), 19);
    expect(lib.syscall(Sys.write, b, @intFromPtr("pong!"), 5) == 5 and lib.read(a, &buf) == 5, 20);
    // No name on either end.
    var name: Addr = .{};
    var name_len: u32 = @sizeOf(Addr);
    expect(lib.syscall(Sys.getsockname, a, @intFromPtr(&name), @intFromPtr(&name_len)) == 0 and name_len == 2 and name.family == AF.UNIX, 21);
    // One direction shut down: the peer reads the end, and can still write.
    expect(lib.syscall(Sys.shutdown, a, abi.SHUT.WR, 0) == 0, 22);
    expect(send(a, "x", abi.MSG.NOSIGNAL) == lib.err(.PIPE), 23);
    expect(poll(b, POLL.IN | POLL.RDHUP, 0) == POLL.IN | POLL.RDHUP, 24);
    expect(lib.read(b, &buf) == 0, 25);
    expect(send(b, "still", 0) == 5 and lib.read(a, &buf) == 5, 26);
    // A peer that is gone: the end for reads, an error for writes.
    expect(lib.close(b) == 0, 27);
    expect(lib.read(a, &buf) == 0, 28);
    expect(poll(a, POLL.IN, 0) & POLL.HUP != 0, 29);
    expect(lib.close(a) == 0, 30);
    expect(pair(SOCK.STREAM, &fds) == 0 and lib.close(@intCast(fds[1])) == 0, 31);
    expect(lib.syscall(Sys.write, @intCast(fds[0]), @intFromPtr("x"), 1) == lib.err(.PIPE), 32);
    expect(lib.close(@intCast(fds[0])) == 0, 33);
    // What was written before the peer closed can still be read.
    expect(pair(SOCK.STREAM, &fds) == 0, 34);
    expect(send(@intCast(fds[0]), "last words", 0) == 10 and lib.close(@intCast(fds[0])) == 0, 35);
    expect(lib.read(@intCast(fds[1]), &buf) == 10 and lib.read(@intCast(fds[1]), &buf) == 0, 36);
    expect(lib.close(@intCast(fds[1])) == 0, 37);

    // --- A listener at a path.
    const path = "/tmp/unix-test.sock";
    _ = lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0);
    const listener = socket(SOCK.STREAM);
    expect(!lib.isError(listener), 40);
    expect(lib.syscall(Sys.listen, listener, 4, 0) == lib.err(.INVAL), 41); // not bound
    expect(bind(listener, "/nonexistent/dir/sock") == lib.err(.NOENT), 42);
    expect(bind(listener, "/etc/unix.sock") == lib.err(.ROFS), 43); // the image cannot be written
    expect(bind(listener, "/tmp") == lib.err(.ADDRINUSE), 44); // something is there
    expect(lib.syscall(Sys.fchmod, listener, 0o700, 0) == 0, 39); // as the .NET runtime does before it binds
    expect(bind(listener, path) == 0, 45);
    expect(bind(listener, "/tmp/unix-other.sock") == lib.err(.INVAL), 46); // bound already
    expect(fileKind(path) == abi.S.IFSOCK, 47);
    expect(lib.syscall(Sys.open, @intFromPtr(path), abi.O.RDWR, 0) == lib.err(.NXIO), 48); // connected to, not opened
    const second = socket(SOCK.STREAM);
    expect(bind(second, path) == lib.err(.ADDRINUSE), 49);
    expect(connect(second, path) == lib.err(.CONNREFUSED), 50); // bound, but not listening yet
    expect(lib.syscall(Sys.listen, listener, 4, 0) == 0 and option(listener, abi.SO.ACCEPTCONN) == 1, 51);
    name_len = @sizeOf(Addr);
    expect(lib.syscall(Sys.getsockname, listener, @intFromPtr(&name), @intFromPtr(&name_len)) == 0, 52);
    expect(name_len == 2 + path.len + 1 and std.mem.eql(u8, name.path[0..path.len], path), 53);
    expect(poll(listener, POLL.IN, 0) == 0, 54);
    // Names that are not there, or are no socket.
    expect(connect(second, "/tmp/unix-missing.sock") == lib.err(.NOENT), 55);
    expect(connect(second, "/etc/motd") == lib.err(.CONNREFUSED), 56);
    expect(lib.close(second) == 0, 57);

    // --- A child connects and sends 200 KiB; it gets the count back.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child), 60);
    if (child == 0) {
        const c = socket(SOCK.STREAM);
        if (connect(c, path) != 0) lib.exit(1);
        if (connect(c, path) != lib.err(.ISCONN)) lib.exit(2);
        var sent: usize = 0;
        while (sent < TOTAL) {
            const n = @min(big.len, TOTAL - sent);
            for (big[0..n], 0..) |*x, i| x.* = pattern(sent + i);
            if (!writeAll(c, big[0..n])) lib.exit(3);
            sent += n;
        }
        if (lib.syscall(Sys.shutdown, c, abi.SHUT.WR, 0) != 0) lib.exit(4);
        var count: [8]u8 = undefined;
        if (readAll(c, &count) != 8 or std.mem.readInt(u64, &count, .little) != TOTAL) lib.exit(5);
        if (lib.read(c, &count) != 0) lib.exit(6); // and the server closed
        lib.exit(0);
    }
    expect(poll(listener, POLL.IN, 5000) == POLL.IN, 61);
    var peer: Addr = .{};
    var peer_len: u32 = @sizeOf(Addr);
    const conn = lib.syscall6(Sys.accept4, listener, @intFromPtr(&peer), @intFromPtr(&peer_len), SOCK.CLOEXEC, 0, 0);
    expect(!lib.isError(conn), 62);
    expect(peer_len == 2 and peer.family == AF.UNIX, 63); // the client has no name
    expect(peerPid(conn) == @as(i32, @intCast(child)), 64);
    var got: usize = 0;
    while (true) {
        const n = lib.read(conn, &big);
        expect(!lib.isError(n), 65);
        if (n == 0) break;
        for (big[0..n], 0..) |x, i| expect(x == pattern(got + i), 66);
        got += n;
    }
    expect(got == TOTAL, 67);
    var count: [8]u8 = undefined;
    std.mem.writeInt(u64, &count, got, .little);
    expect(writeAll(conn, &count) and lib.close(conn) == 0, 68);
    expect(wait(child) == 0, 69);

    // --- The queue of connections fills; one accepted makes room.
    var waiting: [20]u64 = undefined;
    var made: usize = 0;
    while (made < waiting.len) : (made += 1) {
        waiting[made] = socket(SOCK.STREAM | SOCK.NONBLOCK);
        const rc = connect(waiting[made], path);
        if (rc == lib.err(.AGAIN)) break;
        expect(rc == 0, 70);
    }
    expect(made == 16, 71); // the queue's length
    const first = lib.syscall6(Sys.accept4, listener, 0, 0, 0, 0, 0);
    expect(!lib.isError(first) and connect(waiting[made], path) == 0, 72);
    // The listener goes with connections nobody accepted: they are reset
    // (`ECONNRESET`, told once), then see the end, as on Linux.
    expect(lib.close(listener) == 0, 73);
    expect(poll(waiting[3], POLL.IN | POLL.OUT | POLL.RDHUP, 0) == POLL.IN | POLL.OUT | POLL.ERR | POLL.HUP | POLL.RDHUP, 74);
    expect(recv(waiting[3], &buf, 0) == lib.err(.CONNRESET) and recv(waiting[3], &buf, 0) == 0, 79);
    expect(connect(waiting[made], path) == lib.err(.ISCONN), 75);
    const late = socket(SOCK.STREAM);
    expect(connect(late, path) == lib.err(.CONNREFUSED), 76); // the name is there, its socket is not
    for (waiting[0 .. made + 1]) |fd| _ = lib.close(fd);
    expect(lib.close(first) == 0 and lib.close(late) == 0, 77);
    expect(lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0) == 0 and fileKind(path) == 0, 78);

    // --- An abstract name: no file, gone with its socket.
    const abstract = "\x00myos-unix-test";
    const al = socket(SOCK.STREAM);
    expect(bind(al, abstract) == 0 and lib.syscall(Sys.listen, al, 4, 0) == 0, 80);
    const other = socket(SOCK.STREAM);
    expect(bind(other, abstract) == lib.err(.ADDRINUSE), 81);
    expect(connect(other, abstract) == 0, 82);
    const served = lib.syscall6(Sys.accept4, al, 0, 0, 0, 0, 0);
    expect(!lib.isError(served) and send(other, "abstract", 0) == 8 and lib.read(served, &buf) == 8, 83);
    name_len = @sizeOf(Addr);
    expect(lib.syscall(Sys.getpeername, other, @intFromPtr(&name), @intFromPtr(&name_len)) == 0, 84);
    expect(name_len == 2 + abstract.len and std.mem.eql(u8, name.path[0..abstract.len], abstract), 85);
    expect(lib.close(served) == 0 and lib.close(other) == 0 and lib.close(al) == 0, 86);
    const gone = socket(SOCK.STREAM);
    expect(connect(gone, abstract) == lib.err(.CONNREFUSED), 87);
    expect(lib.close(gone) == 0, 88);

    // --- Datagrams.
    const dpath = "/tmp/unix-test.dgram";
    const spath = "/tmp/unix-test.sender";
    _ = lib.syscall(Sys.unlink, @intFromPtr(dpath), 0, 0);
    _ = lib.syscall(Sys.unlink, @intFromPtr(spath), 0, 0);
    const d = socket(SOCK.DGRAM);
    const s = socket(SOCK.DGRAM | SOCK.NONBLOCK);
    expect(option(d, abi.SO.TYPE) == SOCK.DGRAM and lib.syscall(Sys.listen, d, 1, 0) == lib.err(.OPNOTSUPP), 90);
    expect(bind(d, dpath) == 0 and fileKind(dpath) == abi.S.IFSOCK, 91);
    expect(send(s, "nowhere", 0) == lib.err(.NOTCONN), 92);
    expect(sendTo(s, "x", "/tmp/unix-missing.dgram") == lib.err(.NOENT), 93);
    // From a socket with no name, then from one with a name.
    var from: [108]u8 = undefined;
    var from_len: usize = 0;
    expect(sendTo(s, "one", dpath) == 3 and sendTo(s, "second datagram", dpath) == 15, 94);
    expect(recvFrom(d, &buf, &from, &from_len) == 3 and from_len == 0 and std.mem.eql(u8, buf[0..3], "one"), 95);
    expect(recv(d, buf[0..6], abi.MSG.PEEK) == 6 and recv(d, buf[0..6], 0) == 6 and std.mem.eql(u8, buf[0..6], "second"), 96); // cut, the rest lost
    expect(recv(d, &buf, abi.MSG.DONTWAIT) == lib.err(.AGAIN), 97);
    expect(bind(s, spath) == 0 and sendTo(s, "named", dpath) == 5, 98);
    expect(recvFrom(d, &buf, &from, &from_len) == 5 and from_len == spath.len + 1 and std.mem.eql(u8, from[0..spath.len], spath), 99);
    // Answered to the name it came from; a peer for `send`.
    expect(sendTo(d, "back", spath) == 4 and poll(s, POLL.IN, 0) == POLL.IN and recv(s, &buf, 0) == 4, 100);
    expect(connect(s, dpath) == 0 and send(s, "via peer", 0) == 8 and recv(d, &buf, 0) == 8, 101);
    // Too long for one; and an empty one is one.
    expect(lib.syscall6(Sys.sendto, s, @intFromPtr(&big), 20000, 0, 0, 0) == lib.err(.MSGSIZE) or big.len < 20000, 102);
    expect(send(s, "", 0) == 0 and recvFrom(d, &buf, &from, &from_len) == 0 and from_len == spath.len + 1, 103);
    // A pair of them.
    expect(pair(SOCK.DGRAM, &fds) == 0, 104);
    expect(send(@intCast(fds[0]), "a", 0) == 1 and send(@intCast(fds[0]), "bc", 0) == 2, 105);
    expect(recv(@intCast(fds[1]), &buf, 0) == 1 and recv(@intCast(fds[1]), &buf, 0) == 2, 106);
    expect(lib.close(@intCast(fds[0])) == 0 and lib.close(@intCast(fds[1])) == 0, 107);
    // The receiver goes: nobody there.
    expect(lib.close(d) == 0, 108);
    expect(send(s, "late", 0) == lib.err(.CONNREFUSED), 109);
    expect(lib.close(s) == 0, 110);
    expect(lib.syscall(Sys.unlink, @intFromPtr(dpath), 0, 0) == 0 and lib.syscall(Sys.unlink, @intFromPtr(spath), 0, 0) == 0, 111);

    // --- epoll: edge-triggered, with the peer's shutdown.
    expect(pair(SOCK.STREAM | SOCK.NONBLOCK, &fds) == 0, 120);
    const ep = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    var ev: abi.EpollEvent = .{ .events = EPOLL.IN | EPOLL.RDHUP | EPOLL.ET, .data = 9 };
    expect(lib.syscall6(Sys.epoll_ctl, ep, 1, @intCast(fds[1]), @intFromPtr(&ev), 0, 0) == 0, 121);
    var events: [4]abi.EpollEvent = undefined;
    expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&events), 4, 0, 0, 0) == 0, 122);
    expect(send(@intCast(fds[0]), "wake", 0) == 4, 123);
    expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&events), 4, 1000, 0, 0) == 1 and events[0].data == 9, 124);
    expect(events[0].events & EPOLL.IN != 0 and events[0].events & EPOLL.RDHUP == 0, 125);
    expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&events), 4, 0, 0, 0) == 0, 126); // told once
    expect(lib.syscall(Sys.shutdown, @intCast(fds[0]), abi.SHUT.WR, 0) == 0, 127);
    expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&events), 4, 1000, 0, 0) == 1 and events[0].events & EPOLL.RDHUP != 0, 128);
    // A reader that waits is woken by a child's write.
    const waker = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(waker), 129);
    if (waker == 0) {
        const ts: abi.TimeSpec = .{ .sec = 0, .nsec = 30_000_000 };
        _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
        lib.exit(if (send(@intCast(fds[1]), "from the child", 0) == 14) 0 else 1);
    }
    expect(lib.syscall6(Sys.fcntl, @intCast(fds[0]), 4, 0, 0, 0, 0) == 0, 130); // waiting again
    expect(lib.read(@intCast(fds[0]), &buf) == 14 and std.mem.eql(u8, buf[0..14], "from the child"), 131);
    expect(wait(waker) == 0, 132);
    expect(lib.close(@intCast(fds[0])) == 0 and lib.close(@intCast(fds[1])) == 0 and lib.close(ep) == 0, 133);

    // --- A path given without its NUL, its length ending where the path
    // does, as D-Bus binds and connects (Linux's `unix_mkname_bsd` ends
    // it there): what follows in the structure is not part of it.
    {
        const bare = "/tmp/unix-bare.sock";
        _ = lib.syscall(Sys.unlink, @intFromPtr(bare), 0, 0);
        var bare_addr: Addr = .{};
        @memset(&bare_addr.path, 'x');
        @memcpy(bare_addr.path[0..bare.len], bare);
        const a_len: u64 = 2 + bare.len;
        const l = socket(SOCK.STREAM);
        expect(lib.syscall(Sys.bind, l, @intFromPtr(&bare_addr), a_len) == 0 and fileKind(bare) == abi.S.IFSOCK, 134);
        expect(lib.syscall(Sys.listen, l, 4, 0) == 0, 135);
        var bound_name: Addr = .{};
        var bound_len: u32 = @sizeOf(Addr);
        expect(lib.syscall(Sys.getsockname, l, @intFromPtr(&bound_name), @intFromPtr(&bound_len)) == 0, 136);
        expect(bound_len == 2 + bare.len + 1 and std.mem.eql(u8, bound_name.path[0 .. bare.len + 1], bare ++ "\x00"), 137);
        const cl = socket(SOCK.STREAM);
        expect(lib.syscall(Sys.connect, cl, @intFromPtr(&bare_addr), a_len) == 0, 138);
        expect(lib.close(cl) == 0 and lib.close(l) == 0, 139);
        expect(lib.syscall(Sys.unlink, @intFromPtr(bare), 0, 0) == 0, 140);
        // The whole of `sun_path` a path, with no NUL at all.
        var full: Addr = .{};
        @memset(&full.path, 'f');
        @memcpy(full.path[0..5], "/tmp/");
        const fs = socket(SOCK.STREAM);
        expect(lib.syscall(Sys.bind, fs, @intFromPtr(&full), @sizeOf(Addr)) == 0, 141);
        var full_name: [108 + 1]u8 = undefined;
        @memcpy(full_name[0..108], &full.path);
        full_name[108] = 0;
        expect(fileKind(full_name[0..108 :0]) == abi.S.IFSOCK, 142);
        expect(lib.close(fs) == 0 and lib.syscall(Sys.unlink, @intFromPtr(&full_name), 0, 0) == 0, 143);
    }

    lib.exit(0);
}
