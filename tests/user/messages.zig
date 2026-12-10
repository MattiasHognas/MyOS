//! `/test/messages`: `sendmsg`, `recvmsg`, `sendmmsg`, `recvmmsg` and
//! `FIONREAD`, on the three kinds of socket there are.
//!
//! - UDP over the loopback address: a datagram gathered from three pieces
//!   to an address, taken apart into two with its sender's address; one
//!   piece, and none; several datagrams in one call each way, waiting for
//!   the first only; how much there is to read;
//! - TCP over the loopback address: a stream written from pieces and read
//!   into pieces, looked at without taking, what there is to read;
//! - the Unix domain: datagrams with their senders' names, and a stream;
//! - descriptors passed along with messages over the Unix domain
//!   (`SCM_RIGHTS`): to this process and to a child, one message's kept
//!   from the next one's, those nobody takes let go of;
//! - what is refused: a control message that is none, too many pieces,
//!   bad pointers, a descriptor that is no socket;
//! - `recvmmsg`'s timeout; `MSG_TRUNC` (UDP, the Unix domain, TCP);
//!   `IP_PKTINFO` both ways, with `MSG_CTRUNC`.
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
const MsgHdr = abi.MsgHdr;
const MMsgHdr = abi.MMsgHdr;
const IoVec = abi.IoVec;

const LOOPBACK = [4]u8{ 127, 0, 0, 1 };

var scratch: [16 * 1024]u8 = @splat('x');

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn nowMs() u64 {
    var ts: abi.TimeSpec = .{ .sec = 0, .nsec = 0 };
    _ = lib.syscall(Sys.clock_gettime, 1, @intFromPtr(&ts), 0); // CLOCK_MONOTONIC
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

fn sockaddr(port: u16) abi.SockaddrIn {
    var a: abi.SockaddrIn = .{};
    std.mem.writeInt(u16, &a.port, port, .big);
    a.addr = @bitCast(LOOPBACK);
    return a;
}

fn piece(data: []const u8) IoVec {
    return .{ .base = @intFromPtr(data.ptr), .len = data.len };
}

fn sendmsg(fd: u64, msg: *const MsgHdr, flags: u64) u64 {
    return lib.syscall(Sys.sendmsg, fd, @intFromPtr(msg), flags);
}

fn recvmsg(fd: u64, msg: *MsgHdr, flags: u64) u64 {
    return lib.syscall(Sys.recvmsg, fd, @intFromPtr(msg), flags);
}

fn readable(fd: u64) ?i32 {
    var n: i32 = -1;
    if (lib.syscall(Sys.ioctl, fd, abi.TIOC.FIONREAD, @intFromPtr(&n)) != 0) return null;
    return n;
}

/// The port `fd` is bound to.
fn portOf(fd: u64) u16 {
    var a: abi.SockaddrIn = .{};
    var len: u32 = @sizeOf(abi.SockaddrIn);
    expect(lib.syscall(Sys.getsockname, fd, @intFromPtr(&a), @intFromPtr(&len)) == 0, 900);
    return std.mem.readInt(u16, &a.port, .big);
}

fn udpSocket() u64 {
    const fd = lib.syscall(Sys.socket, AF.INET, SOCK.DGRAM, 0);
    expect(!lib.isError(fd), 901);
    const a = sockaddr(0);
    expect(lib.syscall(Sys.bind, fd, @intFromPtr(&a), @sizeOf(abi.SockaddrIn)) == 0, 902);
    return fd;
}

fn udp() void {
    const a = udpSocket();
    const b = udpSocket();
    const to_b = sockaddr(portOf(b));

    // Three pieces to an address: one datagram.
    const pieces = [_]IoVec{ piece("gathered "), piece(""), piece("from "), piece("pieces") };
    var out: MsgHdr = .{ .name = @intFromPtr(&to_b), .name_len = @sizeOf(abi.SockaddrIn), .iov = @intFromPtr(&pieces), .iov_len = pieces.len };
    expect(sendmsg(a, &out, 0) == 20, 1);
    expect(readable(b) == 20, 2); // the next datagram's length
    // Taken apart into two, the second larger than what is left; and who
    // sent it.
    var first: [9]u8 = undefined;
    var second: [32]u8 = undefined;
    var into = [_]IoVec{ piece(&first), piece(&second) };
    var from: abi.SockaddrIn = .{};
    var in: MsgHdr = .{ .name = @intFromPtr(&from), .name_len = @sizeOf(abi.SockaddrIn), .iov = @intFromPtr(&into), .iov_len = into.len, .control_len = 77, .flags = -1 };
    expect(recvmsg(b, &in, 0) == 20, 3);
    expect(std.mem.eql(u8, &first, "gathered ") and std.mem.eql(u8, second[0..11], "from pieces"), 4);
    expect(in.name_len == @sizeOf(abi.SockaddrIn) and std.mem.readInt(u16, &from.port, .big) == portOf(a), 5);
    expect(in.control_len == 0 and in.flags == 0, 6); // no control messages, no flags
    expect(readable(b) == 0, 7);

    // One piece (the usual way), with and without wanting the sender.
    const one = [_]IoVec{piece("single")};
    out.iov = @intFromPtr(&one);
    out.iov_len = 1;
    expect(sendmsg(a, &out, 0) == 6 and sendmsg(a, &out, 0) == 6, 8);
    var whole: [16]u8 = undefined;
    var into_one = [_]IoVec{piece(&whole)};
    in = .{ .name = @intFromPtr(&from), .name_len = @sizeOf(abi.SockaddrIn), .iov = @intFromPtr(&into_one), .iov_len = 1 };
    expect(recvmsg(b, &in, abi.MSG.PEEK) == 6 and recvmsg(b, &in, 0) == 6 and std.mem.eql(u8, whole[0..6], "single"), 9);
    in = .{ .iov = @intFromPtr(&into_one), .iov_len = 1 };
    expect(recvmsg(b, &in, 0) == 6, 10);
    // No piece at all: an empty datagram is one.
    out.iov_len = 0;
    expect(sendmsg(a, &out, 0) == 0, 11);
    in = .{ .iov = @intFromPtr(&into), .iov_len = into.len };
    expect(recvmsg(b, &in, 0) == 0, 12);
    // Nothing there, and not waiting.
    expect(recvmsg(b, &in, abi.MSG.DONTWAIT) == lib.err(.AGAIN), 13);

    // Several datagrams in one call (as glibc sends the two questions of
    // a lookup), and several taken in one.
    const q1 = [_]IoVec{ piece("question "), piece("one") };
    const q2 = [_]IoVec{piece("the second question")};
    var batch = [_]MMsgHdr{
        .{ .hdr = .{ .name = @intFromPtr(&to_b), .name_len = @sizeOf(abi.SockaddrIn), .iov = @intFromPtr(&q1), .iov_len = q1.len } },
        .{ .hdr = .{ .name = @intFromPtr(&to_b), .name_len = @sizeOf(abi.SockaddrIn), .iov = @intFromPtr(&q2), .iov_len = q2.len } },
    };
    expect(lib.syscall6(Sys.sendmmsg, a, @intFromPtr(&batch), 2, 0, 0, 0) == 2, 20);
    expect(batch[0].len == 12 and batch[1].len == 19, 21);
    var bufs: [3][24]u8 = undefined;
    var vecs: [3]IoVec = undefined;
    var froms: [3]abi.SockaddrIn = undefined;
    var taken: [3]MMsgHdr = undefined;
    for (&taken, 0..) |*t, i| {
        vecs[i] = piece(&bufs[i]);
        t.* = .{ .hdr = .{ .name = @intFromPtr(&froms[i]), .name_len = @sizeOf(abi.SockaddrIn), .iov = @intFromPtr(&vecs[i]), .iov_len = 1 } };
    }
    // Three asked for, two there: with MSG_WAITFORONE it does not wait
    // for the third.
    expect(lib.syscall6(Sys.recvmmsg, b, @intFromPtr(&taken), 3, abi.MSG.WAITFORONE, 0, 0) == 2, 22);
    expect(taken[0].len == 12 and std.mem.eql(u8, bufs[0][0..12], "question one"), 23);
    expect(taken[1].len == 19 and std.mem.eql(u8, bufs[1][0..19], "the second question"), 24);
    expect(std.mem.readInt(u16, &froms[1].port, .big) == portOf(a), 25);
    // None there: the first one's error.
    expect(lib.syscall6(Sys.recvmmsg, b, @intFromPtr(&taken), 3, abi.MSG.DONTWAIT, 0, 0) == lib.err(.AGAIN), 26);
    // A timeout: what is no time is refused.
    var ts: abi.TimeSpec = .{ .sec = 0, .nsec = 1_000_000_000 };
    expect(lib.syscall6(Sys.recvmmsg, b, @intFromPtr(&taken), 3, 0, @intFromPtr(&ts), 0) == lib.err(.INVAL), 27);
    ts = .{ .sec = -1, .nsec = 0 };
    expect(lib.syscall6(Sys.recvmmsg, b, @intFromPtr(&taken), 3, 0, @intFromPtr(&ts), 0) == lib.err(.INVAL), 27);
    // Nothing comes: it gives up when the time is up (Linux would wait
    // for ever here: its timeout is looked at only after a message).
    ts = .{ .sec = 0, .nsec = 100_000_000 };
    var started = nowMs();
    expect(lib.syscall6(Sys.recvmmsg, b, @intFromPtr(&taken), 3, 0, @intFromPtr(&ts), 0) == lib.err(.AGAIN), 210);
    var took = nowMs() - started;
    expect(took + 5 >= 100 and took < 3100, 211);
    expect(ts.sec == 0 and ts.nsec == 100_000_000, 212); // not written back without a message
    // Two there, three asked for: the two, when the time is up, and
    // what is left of it written back (nothing).
    expect(lib.syscall6(Sys.sendmmsg, a, @intFromPtr(&batch), 2, 0, 0, 0) == 2, 213);
    ts = .{ .sec = 0, .nsec = 150_000_000 };
    started = nowMs();
    expect(lib.syscall6(Sys.recvmmsg, b, @intFromPtr(&taken), 3, 0, @intFromPtr(&ts), 0) == 2, 214);
    took = nowMs() - started;
    expect(took + 5 >= 150 and took < 3150, 215);
    expect(taken[0].len == 12 and taken[1].len == 19 and ts.sec == 0 and ts.nsec == 0, 216);
    // Three there with a long time: no waiting, and most of it is left.
    expect(lib.syscall6(Sys.sendmmsg, a, @intFromPtr(&batch), 2, 0, 0, 0) == 2 and lib.syscall6(Sys.sendmmsg, a, @intFromPtr(&batch), 1, 0, 0, 0) == 1, 217);
    ts = .{ .sec = 10, .nsec = 0 };
    started = nowMs();
    expect(lib.syscall6(Sys.recvmmsg, b, @intFromPtr(&taken), 3, 0, @intFromPtr(&ts), 0) == 3 and nowMs() - started < 2000, 218);
    expect(ts.sec >= 7 and ts.sec <= 9, 219);
    // A time of zero: one message, then it is up (as on Linux).
    expect(lib.syscall6(Sys.sendmmsg, a, @intFromPtr(&batch), 2, 0, 0, 0) == 2, 220);
    ts = .{ .sec = 0, .nsec = 0 };
    expect(lib.syscall6(Sys.recvmmsg, b, @intFromPtr(&taken), 3, 0, @intFromPtr(&ts), 0) == 1 and taken[0].len == 12, 221);
    expect(lib.syscall6(Sys.recvmmsg, b, @intFromPtr(&taken), 3, abi.MSG.DONTWAIT, 0, 0) == 1 and taken[0].len == 19, 222);
    // A bad second message: the first still went, and the count says so.
    batch[1].hdr.iov = 8;
    expect(lib.syscall6(Sys.sendmmsg, a, @intFromPtr(&batch), 2, 0, 0, 0) == 1, 28);
    expect(recvmsg(b, &in, 0) == 12, 29);

    // What is refused.
    var control: [16]u8 = @splat(0);
    out = .{ .name = @intFromPtr(&to_b), .name_len = @sizeOf(abi.SockaddrIn), .iov = @intFromPtr(&one), .iov_len = 1, .control = @intFromPtr(&control), .control_len = control.len };
    expect(sendmsg(a, &out, 0) == lib.err(.INVAL), 30); // a control message that is none (all zeros)
    out = .{ .name = @intFromPtr(&to_b), .name_len = @sizeOf(abi.SockaddrIn), .iov = @intFromPtr(&one), .iov_len = 1025 };
    expect(sendmsg(a, &out, 0) == lib.err(.MSGSIZE), 31); // too many pieces
    out.iov_len = 2;
    out.iov = 8;
    expect(sendmsg(a, &out, 0) == lib.err(.FAULT), 32);
    expect(lib.syscall(Sys.sendmsg, a, 8, 0) == lib.err(.FAULT) and lib.syscall(Sys.recvmsg, a, 8, 0) == lib.err(.FAULT), 33);
    expect(lib.syscall(Sys.sendmsg, 1, @intFromPtr(&out), 0) == lib.err(.NOTSOCK), 34);
    expect(lib.syscall(Sys.sendmsg, 99, @intFromPtr(&out), 0) == lib.err(.BADF), 35);
    // Pieces that are too much for one datagram together.
    const big = [_]IoVec{ .{ .base = @intFromPtr(&first), .len = 40000 }, .{ .base = @intFromPtr(&first), .len = 40000 } };
    out = .{ .name = @intFromPtr(&to_b), .name_len = @sizeOf(abi.SockaddrIn), .iov = @intFromPtr(&big), .iov_len = 2 };
    expect(sendmsg(a, &out, 0) == lib.err(.MSGSIZE), 36);
    expect(lib.close(a) == 0 and lib.close(b) == 0, 37);
}

fn tcp() void {
    const listener = lib.syscall(Sys.socket, AF.INET, SOCK.STREAM, 0);
    const any = sockaddr(0);
    expect(lib.syscall(Sys.bind, listener, @intFromPtr(&any), @sizeOf(abi.SockaddrIn)) == 0 and lib.syscall(Sys.listen, listener, 4, 0) == 0, 40);
    const to = sockaddr(portOf(listener));
    const c = lib.syscall(Sys.socket, AF.INET, SOCK.STREAM, 0);
    expect(lib.syscall(Sys.connect, c, @intFromPtr(&to), @sizeOf(abi.SockaddrIn)) == 0, 41);
    const s = lib.syscall6(Sys.accept4, listener, 0, 0, 0, 0, 0);
    expect(!lib.isError(s), 42);

    // A stream from pieces, some of them empty.
    const pieces = [_]IoVec{ piece("GET / HTTP/1.1\r\n"), piece(""), piece("Host: myos\r\n"), piece("\r\n") };
    const out: MsgHdr = .{ .iov = @intFromPtr(&pieces), .iov_len = pieces.len };
    expect(sendmsg(c, &out, abi.MSG.NOSIGNAL) == 30, 43);
    var polled: abi.PollFd = .{ .fd = @intCast(s), .events = abi.POLL.IN, .revents = 0 };
    expect(lib.syscall(Sys.poll, @intFromPtr(&polled), 1, 5000) == 1, 44);
    expect(readable(s) == 30, 45);
    // Looked at through two pieces, then taken through three.
    var a: [4]u8 = undefined;
    var b: [12]u8 = undefined;
    var rest: [64]u8 = undefined;
    var two = [_]IoVec{ piece(&a), piece(&b) };
    var in: MsgHdr = .{ .iov = @intFromPtr(&two), .iov_len = 2 };
    expect(recvmsg(s, &in, abi.MSG.PEEK) == 16 and std.mem.eql(u8, &a, "GET ") and std.mem.eql(u8, &b, "/ HTTP/1.1\r\n"), 46);
    expect(readable(s) == 30, 47); // still there
    var three = [_]IoVec{ piece(&a), piece(&b), piece(&rest) };
    var name: abi.SockaddrIn = .{};
    in = .{ .name = @intFromPtr(&name), .name_len = @sizeOf(abi.SockaddrIn), .iov = @intFromPtr(&three), .iov_len = 3 };
    expect(recvmsg(s, &in, 0) == 30 and std.mem.eql(u8, rest[0..14], "Host: myos\r\n\r\n"), 48);
    expect(in.name_len == 0, 49); // a stream's messages have no sender's address
    expect(readable(s) == 0, 50);
    // The end, through pieces too.
    expect(lib.close(c) == 0, 51);
    expect(lib.syscall(Sys.poll, @intFromPtr(&polled), 1, 5000) == 1 and recvmsg(s, &in, 0) == 0, 52);
    expect(readable(listener) == 0, 53);
    expect(lib.close(s) == 0 and lib.close(listener) == 0, 54);
}

fn unix() void {
    // Datagrams, with the sender's name.
    const path = "/tmp/messages-test.sock";
    _ = lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0);
    const d = lib.syscall(Sys.socket, AF.UNIX, SOCK.DGRAM, 0);
    const s = lib.syscall(Sys.socket, AF.UNIX, SOCK.DGRAM, 0);
    var addr: abi.SockaddrUn = .{};
    @memcpy(addr.path[0..path.len], path);
    const addr_len: u32 = 2 + path.len + 1;
    expect(lib.syscall(Sys.bind, d, @intFromPtr(&addr), addr_len) == 0, 60);
    var sender: abi.SockaddrUn = .{};
    const abstract = "\x00messages-test";
    @memcpy(sender.path[0..abstract.len], abstract);
    expect(lib.syscall(Sys.bind, s, @intFromPtr(&sender), 2 + abstract.len) == 0, 61);
    const pieces = [_]IoVec{ piece("to "), piece("a "), piece("path") };
    var out: MsgHdr = .{ .name = @intFromPtr(&addr), .name_len = addr_len, .iov = @intFromPtr(&pieces), .iov_len = pieces.len };
    expect(sendmsg(s, &out, 0) == 9, 62);
    expect(readable(d) == 9, 63);
    var a: [3]u8 = undefined;
    var b: [16]u8 = undefined;
    var into = [_]IoVec{ piece(&a), piece(&b) };
    var from: abi.SockaddrUn = .{};
    var in: MsgHdr = .{ .name = @intFromPtr(&from), .name_len = @sizeOf(abi.SockaddrUn), .iov = @intFromPtr(&into), .iov_len = 2 };
    expect(recvmsg(d, &in, 0) == 9 and std.mem.eql(u8, &a, "to ") and std.mem.eql(u8, b[0..6], "a path"), 64);
    expect(in.name_len == 2 + abstract.len and std.mem.eql(u8, from.path[0..abstract.len], abstract), 65);
    expect(readable(d) == 0, 66);
    // Too long for one, from pieces.
    const big = [_]IoVec{ piece(scratch[0..10000]), piece(scratch[0..10000]) };
    out.iov = @intFromPtr(&big);
    out.iov_len = 2;
    expect(sendmsg(s, &out, 0) == lib.err(.MSGSIZE), 67);
    // A control message that is none (all zeros) is refused.
    var control: [24]u8 = @splat(0);
    out = .{ .name = @intFromPtr(&addr), .name_len = addr_len, .iov = @intFromPtr(&pieces), .iov_len = 1, .control = @intFromPtr(&control), .control_len = control.len };
    expect(sendmsg(s, &out, 0) == lib.err(.INVAL), 68);
    expect(lib.close(d) == 0 and lib.close(s) == 0 and lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0) == 0, 69);

    // A stream.
    var fds: [2]i32 = undefined;
    expect(lib.syscall6(Sys.socketpair, AF.UNIX, SOCK.STREAM, 0, @intFromPtr(&fds), 0, 0) == 0, 70);
    out = .{ .iov = @intFromPtr(&pieces), .iov_len = pieces.len };
    expect(sendmsg(@intCast(fds[0]), &out, 0) == 9, 71);
    expect(readable(@intCast(fds[1])) == 9, 72);
    in = .{ .name = @intFromPtr(&from), .name_len = @sizeOf(abi.SockaddrUn), .iov = @intFromPtr(&into), .iov_len = 2 };
    expect(recvmsg(@intCast(fds[1]), &in, abi.MSG.PEEK) == 9 and recvmsg(@intCast(fds[1]), &in, 0) == 9, 73);
    expect(std.mem.eql(u8, b[0..6], "a path") and in.name_len == 0, 74);
    expect(lib.close(@intCast(fds[0])) == 0 and recvmsg(@intCast(fds[1]), &in, 0) == 0, 75);
    expect(lib.close(@intCast(fds[1])) == 0, 76);
}

/// A control buffer for `count` descriptors: the head, then the numbers.
fn Rights(comptime count: usize) type {
    return extern struct {
        head: abi.CmsgHdr = .{ .len = @sizeOf(abi.CmsgHdr) + 4 * count, .level = abi.SOL.SOCKET, .type = abi.SCM.RIGHTS },
        fds: [count]i32 = @splat(-1),
        // (Room for the padding a receiver may write after an odd count.)
        pad: [4]u8 = @splat(0),
    };
}

/// Send `data` on `fd` with the descriptors `fds` passed along.
fn sendFds(fd: u64, data: []const u8, comptime count: usize, fds: [count]i32) u64 {
    var control: Rights(count) = .{ .fds = fds };
    const one = [_]IoVec{piece(data)};
    const out: MsgHdr = .{ .iov = @intFromPtr(&one), .iov_len = 1, .control = @intFromPtr(&control), .control_len = @sizeOf(abi.CmsgHdr) + 4 * count };
    return sendmsg(fd, &out, 0);
}

fn pipe() [2]u64 {
    var fds: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&fds), 0, 0) == 0, 903);
    return .{ @intCast(fds[0]), @intCast(fds[1]) };
}

fn pair(kind: u64) [2]u64 {
    var fds: [2]i32 = undefined;
    expect(lib.syscall6(Sys.socketpair, AF.UNIX, kind, 0, @intFromPtr(&fds), 0, 0) == 0, 904);
    return .{ @intCast(fds[0]), @intCast(fds[1]) };
}

/// True if the pipe whose reading end is `r` has no writer left: every
/// descriptor on its writing end, and every one on its way somewhere,
/// is closed.
fn atEnd(r: u64) bool {
    var polled: abi.PollFd = .{ .fd = @intCast(r), .events = abi.POLL.IN, .revents = 0 };
    _ = lib.syscall(Sys.poll, @intFromPtr(&polled), 1, 0);
    return polled.revents & abi.POLL.HUP != 0;
}

/// Descriptors passed along with messages over Unix-domain sockets
/// (`SCM_RIGHTS`).
fn passing() void {
    var buf: [32]u8 = undefined;
    var into = [_]IoVec{piece(&buf)};

    // --- A stream: two descriptors with one message; they are the
    // receiver's own, and work when the sender's are closed.
    const s = pair(SOCK.STREAM);
    const p = pipe();
    expect(sendFds(s[0], "take these", 2, .{ @intCast(p[1]), @intCast(p[0]) }) == 10, 100);
    expect(lib.close(p[1]) == 0, 101);
    expect(!atEnd(p[0]), 102); // the one on its way keeps the pipe open
    var got: Rights(4) = .{};
    var in: MsgHdr = .{ .iov = @intFromPtr(&into), .iov_len = 1, .control = @intFromPtr(&got), .control_len = @sizeOf(Rights(4)) };
    expect(recvmsg(s[1], &in, 0) == 10 and std.mem.eql(u8, buf[0..10], "take these"), 103);
    expect(in.flags == 0 and got.head.len == @sizeOf(abi.CmsgHdr) + 8 and in.control_len == 24, 104);
    expect(got.head.level == abi.SOL.SOCKET and got.head.type == abi.SCM.RIGHTS, 105);
    const w: u64 = @intCast(got.fds[0]);
    const r: u64 = @intCast(got.fds[1]);
    expect(got.fds[0] > 2 and got.fds[1] > 2 and w != r and w != p[0] and r != p[0], 106);
    expect(lib.syscall(Sys.write, w, @intFromPtr("through"), 7) == 7 and lib.read(r, &buf) == 7 and std.mem.eql(u8, buf[0..7], "through"), 107);
    expect(lib.syscall(Sys.fcntl, w, 1, 0) == 0, 108); // F_GETFD: not closed on execve unless asked
    expect(lib.close(w) == 0 and atEnd(p[0]), 109); // that was the last writer
    expect(lib.close(r) == 0, 110);

    // --- Two messages, each with its own: a read ends where the next
    // message with descriptors begins.
    const q = pipe();
    expect(sendFds(s[0], "ab", 1, .{@intCast(q[0])}) == 2 and sendFds(s[0], "cd", 1, .{@intCast(q[1])}) == 2, 111);
    expect(lib.syscall(Sys.write, s[0], @intFromPtr("ef"), 2) == 2, 112);
    got = .{};
    in = .{ .iov = @intFromPtr(&into), .iov_len = 1, .control = @intFromPtr(&got), .control_len = @sizeOf(Rights(4)) };
    expect(recvmsg(s[1], &in, abi.MSG.CMSG_CLOEXEC) == 2 and std.mem.eql(u8, buf[0..2], "ab") and got.head.len == @sizeOf(abi.CmsgHdr) + 4, 113);
    const first: u64 = @intCast(got.fds[0]);
    expect(lib.syscall(Sys.fcntl, first, 1, 0) == 1, 114); // FD_CLOEXEC, as asked
    got = .{};
    in = .{ .iov = @intFromPtr(&into), .iov_len = 1, .control = @intFromPtr(&got), .control_len = @sizeOf(Rights(4)) };
    // (What follows without descriptors comes with it: nothing ends there.)
    expect(recvmsg(s[1], &in, 0) == 4 and std.mem.eql(u8, buf[0..4], "cdef") and got.head.len == @sizeOf(abi.CmsgHdr) + 4, 115);
    const second: u64 = @intCast(got.fds[0]);
    // They are the pipe's two ends, in the order they were sent.
    expect(lib.syscall(Sys.write, second, @intFromPtr("!"), 1) == 1 and lib.read(first, &buf) == 1 and buf[0] == '!', 116);
    expect(lib.close(first) == 0 and lib.close(second) == 0 and lib.close(q[0]) == 0 and lib.close(q[1]) == 0, 117);

    // --- Descriptors nobody takes are let go of: read without a control
    // buffer, with one too small, and left behind when the socket closes.
    for (0..3) |how| {
        const t = pipe();
        expect(sendFds(s[0], "lost", 1, .{@intCast(t[1])}) == 4 and lib.close(t[1]) == 0 and !atEnd(t[0]), 120);
        switch (how) {
            0 => expect(lib.read(s[1], &buf) == 4, 121),
            1 => {
                var small: [12]u8 = undefined; // not even a head
                in = .{ .iov = @intFromPtr(&into), .iov_len = 1, .control = @intFromPtr(&small), .control_len = small.len };
                expect(recvmsg(s[1], &in, 0) == 4 and in.flags == abi.MSG.CTRUNC and in.control_len == 0, 122);
            },
            else => {
                const again = pair(SOCK.STREAM);
                expect(sendFds(again[0], "never read", 1, .{@intCast(t[0])}) == 10, 123);
                expect(lib.read(s[1], &buf) == 4, 124); // (the one in `s`, as in the first case)
                expect(lib.close(again[1]) == 0 and lib.close(again[0]) == 0, 125);
            },
        }
        expect(atEnd(t[0]), 126);
        expect(lib.close(t[0]) == 0, 127);
    }
    // Room for one of two: one given, one let go of, and the message says so.
    {
        const t = pipe();
        const o = pipe();
        expect(sendFds(s[0], "two", 2, .{ @intCast(t[1]), @intCast(o[1]) }) == 3, 130);
        expect(lib.close(t[1]) == 0 and lib.close(o[1]) == 0, 131);
        var one_only: Rights(1) = .{};
        in = .{ .iov = @intFromPtr(&into), .iov_len = 1, .control = @intFromPtr(&one_only), .control_len = @sizeOf(abi.CmsgHdr) + 4 };
        expect(recvmsg(s[1], &in, 0) == 3 and in.flags == abi.MSG.CTRUNC and one_only.head.len == @sizeOf(abi.CmsgHdr) + 4, 132);
        expect(!atEnd(t[0]) and atEnd(o[0]), 133); // the first is held, the second gone
        expect(lib.close(@intCast(one_only.fds[0])) == 0 and atEnd(t[0]), 134);
        expect(lib.close(t[0]) == 0 and lib.close(o[0]) == 0, 135);
    }
    // Looking without taking leaves them for the read that takes.
    {
        const t = pipe();
        expect(sendFds(s[0], "peek", 1, .{@intCast(t[1])}) == 4 and lib.close(t[1]) == 0, 136);
        got = .{};
        in = .{ .iov = @intFromPtr(&into), .iov_len = 1, .control = @intFromPtr(&got), .control_len = @sizeOf(Rights(4)) };
        expect(recvmsg(s[1], &in, abi.MSG.PEEK) == 4 and in.control_len == 0 and !atEnd(t[0]), 137);
        in = .{ .iov = @intFromPtr(&into), .iov_len = 1, .control = @intFromPtr(&got), .control_len = @sizeOf(Rights(4)) };
        expect(recvmsg(s[1], &in, 0) == 4 and got.head.len == @sizeOf(abi.CmsgHdr) + 4, 138);
        expect(lib.close(@intCast(got.fds[0])) == 0 and atEnd(t[0]) and lib.close(t[0]) == 0, 139);
    }

    // --- What is refused; the descriptors stay the sender's.
    {
        const t = pipe();
        expect(sendFds(s[0], "", 1, .{@intCast(t[1])}) == lib.err(.INVAL), 140); // a stream needs a byte to carry them
        expect(sendFds(s[0], "x", 2, .{ @intCast(t[1]), 99 }) == lib.err(.BADF), 141);
        expect(sendFds(s[0], "x", 1, .{-1}) == lib.err(.BADF), 142);
        var odd: Rights(1) = .{ .fds = .{@intCast(t[1])} };
        odd.head.type = abi.SCM.CREDENTIALS; // with no `struct ucred` after it
        const one = [_]IoVec{piece("x")};
        var out: MsgHdr = .{ .iov = @intFromPtr(&one), .iov_len = 1, .control = @intFromPtr(&odd), .control_len = @sizeOf(abi.CmsgHdr) + 4 };
        expect(sendmsg(s[0], &out, 0) == lib.err(.INVAL), 143);
        odd.head.type = abi.SCM.RIGHTS;
        odd.head.len = @sizeOf(abi.CmsgHdr) + 4 * 33; // more than it has room for, and than may be passed
        expect(sendmsg(s[0], &out, 0) == lib.err(.INVAL), 144);
        odd.head.len = 8; // shorter than a head
        expect(sendmsg(s[0], &out, 0) == lib.err(.INVAL), 145);
        out.control = 8;
        expect(sendmsg(s[0], &out, 0) == lib.err(.FAULT), 146);
        // Nothing of that was sent, and the pipe has its one writer.
        expect(lib.syscall6(Sys.recvfrom, s[1], @intFromPtr(&buf), buf.len, abi.MSG.DONTWAIT, 0, 0) == lib.err(.AGAIN), 147);
        expect(!atEnd(t[0]) and lib.close(t[1]) == 0 and atEnd(t[0]) and lib.close(t[0]) == 0, 148);
    }
    expect(lib.close(s[0]) == 0 and lib.close(s[1]) == 0, 149);

    // --- Datagrams: each carries its own; an empty one can too.
    {
        const d = pair(SOCK.DGRAM);
        const t = pipe();
        expect(sendFds(d[0], "", 1, .{@intCast(t[1])}) == 0 and sendFds(d[0], "plain", 0, .{}) == 5 and sendFds(d[0], "last", 1, .{@intCast(t[0])}) == 4, 150);
        got = .{};
        in = .{ .iov = @intFromPtr(&into), .iov_len = 1, .control = @intFromPtr(&got), .control_len = @sizeOf(Rights(4)) };
        expect(recvmsg(d[1], &in, 0) == 0 and got.head.len == @sizeOf(abi.CmsgHdr) + 4, 151);
        const dw: u64 = @intCast(got.fds[0]);
        in = .{ .iov = @intFromPtr(&into), .iov_len = 1, .control = @intFromPtr(&got), .control_len = @sizeOf(Rights(4)) };
        expect(recvmsg(d[1], &in, 0) == 5 and in.control_len == 0, 152); // none with this one
        got = .{};
        in = .{ .iov = @intFromPtr(&into), .iov_len = 1, .control = @intFromPtr(&got), .control_len = @sizeOf(Rights(4)) };
        expect(recvmsg(d[1], &in, 0) == 4 and got.head.len == @sizeOf(abi.CmsgHdr) + 4, 153);
        const dr: u64 = @intCast(got.fds[0]);
        expect(lib.syscall(Sys.write, dw, @intFromPtr("d"), 1) == 1 and lib.read(dr, &buf) == 1 and buf[0] == 'd', 154);
        expect(lib.close(dw) == 0 and lib.close(dr) == 0 and lib.close(t[0]) == 0 and lib.close(t[1]) == 0, 155);
        expect(lib.close(d[0]) == 0 and lib.close(d[1]) == 0, 156);
    }

    // --- A socket passed over a socket, to another process: the child
    // answers on what it was handed.
    {
        const link = pair(SOCK.STREAM);
        const talk = pair(SOCK.STREAM);
        const child = lib.syscall(Sys.fork, 0, 0, 0);
        expect(!lib.isError(child), 160);
        if (child == 0) {
            _ = lib.close(link[0]);
            _ = lib.close(talk[0]);
            _ = lib.close(talk[1]);
            var theirs: Rights(1) = .{};
            var child_buf: [8]u8 = undefined;
            var child_into = [_]IoVec{piece(&child_buf)};
            var child_in: MsgHdr = .{ .iov = @intFromPtr(&child_into), .iov_len = 1, .control = @intFromPtr(&theirs), .control_len = @sizeOf(Rights(1)) };
            if (recvmsg(link[1], &child_in, 0) != 4 or theirs.fds[0] < 0) lib.exit(1);
            if (lib.syscall(Sys.write, @intCast(theirs.fds[0]), @intFromPtr("hello from the child"), 20) != 20) lib.exit(2);
            lib.exit(0);
        }
        expect(sendFds(link[0], "here", 1, .{@intCast(talk[1])}) == 4 and lib.close(talk[1]) == 0, 161);
        expect(lib.read(talk[0], &buf) == 20 and std.mem.eql(u8, buf[0..20], "hello from the child"), 162);
        var status: i32 = -1;
        _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
        expect(status == 0 and lib.read(talk[0], &buf) == 0, 163); // and with the child the other end is gone
        expect(lib.close(talk[0]) == 0 and lib.close(link[0]) == 0 and lib.close(link[1]) == 0, 164);
    }
}

/// `MSG_TRUNC`: a datagram that did not fit says so (`msg_flags`), and
/// with the flag its whole length is the answer (UDP, the Unix domain);
/// a TCP stream's bytes are taken and not stored.
fn truncation() void {
    var small: [4]u8 = undefined;
    // --- UDP.
    {
        const a = udpSocket();
        const b = udpSocket();
        const to_b = sockaddr(portOf(b));
        const to = @intFromPtr(&to_b);
        for (0..5) |_| expect(lib.syscall6(Sys.sendto, a, @intFromPtr("a long datagram"), 15, 0, to, @sizeOf(abi.SockaddrIn)) == 15, 170);
        var into = [_]IoVec{piece(&small)};
        var in: MsgHdr = .{ .iov = @intFromPtr(&into), .iov_len = 1 };
        // Cut: four bytes stored and said, and the flag.
        expect(recvmsg(b, &in, 0) == 4 and in.flags == abi.MSG.TRUNC and std.mem.eql(u8, &small, "a lo"), 171);
        // With MSG_TRUNC: the whole length, looked at, then taken.
        in = .{ .iov = @intFromPtr(&into), .iov_len = 1 };
        expect(recvmsg(b, &in, abi.MSG.TRUNC | abi.MSG.PEEK) == 15 and in.flags == abi.MSG.TRUNC, 172);
        expect(lib.syscall6(Sys.recvfrom, b, @intFromPtr(&small), small.len, abi.MSG.TRUNC, 0, 0) == 15, 173);
        // Into nothing at all (as a program asks how long the next is).
        expect(lib.syscall6(Sys.recvfrom, b, 0, 0, abi.MSG.TRUNC, 0, 0) == 15, 174);
        // Without the flag, `recv` says what it stored; one that fits has
        // no flag.
        expect(lib.syscall6(Sys.recvfrom, b, @intFromPtr(&small), small.len, 0, 0, 0) == 4, 175);
        var whole: [32]u8 = undefined;
        var into_whole = [_]IoVec{piece(&whole)};
        in = .{ .iov = @intFromPtr(&into_whole), .iov_len = 1, .flags = -1 };
        expect(recvmsg(b, &in, abi.MSG.TRUNC) == 15 and in.flags == 0, 176);
        expect(lib.close(a) == 0 and lib.close(b) == 0, 177);
    }
    // --- The Unix domain, datagrams.
    {
        var fds: [2]i32 = undefined;
        expect(lib.syscall6(Sys.socketpair, AF.UNIX, SOCK.DGRAM, 0, @intFromPtr(&fds), 0, 0) == 0, 180);
        const a: u64 = @intCast(fds[0]);
        const b: u64 = @intCast(fds[1]);
        for (0..3) |_| expect(lib.syscall(Sys.write, a, @intFromPtr("twelve bytes"), 12) == 12, 181);
        var into = [_]IoVec{piece(&small)};
        var in: MsgHdr = .{ .iov = @intFromPtr(&into), .iov_len = 1 };
        expect(recvmsg(b, &in, 0) == 4 and in.flags == abi.MSG.TRUNC, 182);
        expect(lib.syscall6(Sys.recvfrom, b, @intFromPtr(&small), small.len, abi.MSG.TRUNC, 0, 0) == 12, 183);
        expect(lib.syscall6(Sys.recvfrom, b, @intFromPtr(&small), small.len, 0, 0, 0) == 4, 184);
        expect(lib.close(a) == 0 and lib.close(b) == 0, 185);
    }
    // --- TCP: taken, not stored (the buffer is not even looked at).
    {
        const listener = lib.syscall(Sys.socket, AF.INET, SOCK.STREAM, 0);
        const any = sockaddr(0);
        expect(lib.syscall(Sys.bind, listener, @intFromPtr(&any), @sizeOf(abi.SockaddrIn)) == 0 and lib.syscall(Sys.listen, listener, 4, 0) == 0, 190);
        const to = sockaddr(portOf(listener));
        const c = lib.syscall(Sys.socket, AF.INET, SOCK.STREAM, 0);
        expect(lib.syscall(Sys.connect, c, @intFromPtr(&to), @sizeOf(abi.SockaddrIn)) == 0, 191);
        const s = lib.syscall6(Sys.accept4, listener, 0, 0, 0, 0, 0);
        expect(!lib.isError(s), 192);
        expect(lib.syscall(Sys.write, c, @intFromPtr("skip these, keep this"), 21) == 21, 193);
        var polled: abi.PollFd = .{ .fd = @intCast(s), .events = abi.POLL.IN, .revents = 0 };
        expect(lib.syscall(Sys.poll, @intFromPtr(&polled), 1, 5000) == 1 and readable(s) == 21, 194);
        expect(lib.syscall6(Sys.recvfrom, s, 0, 5, abi.MSG.TRUNC | abi.MSG.PEEK, 0, 0) == 5 and readable(s) == 21, 195);
        expect(lib.syscall6(Sys.recvfrom, s, 0, 12, abi.MSG.TRUNC, 0, 0) == 12 and readable(s) == 9, 196);
        var rest: [16]u8 = undefined;
        expect(lib.syscall6(Sys.recvfrom, s, @intFromPtr(&rest), rest.len, 0, 0, 0) == 9 and std.mem.eql(u8, rest[0..9], "keep this"), 197);
        expect(lib.close(c) == 0 and lib.close(s) == 0 and lib.close(listener) == 0, 198);
    }
}

/// A control buffer with room for one `IP_PKTINFO` message.
const Pktinfo = extern struct {
    head: abi.CmsgHdr = .{ .len = @sizeOf(abi.CmsgHdr) + @sizeOf(abi.InPktinfo), .level = abi.IPPROTO.IP, .type = abi.IP.PKTINFO },
    info: abi.InPktinfo = .{},
    pad: [4]u8 = @splat(0),
};

fn setInt(fd: u64, level: u64, name: u64, value: u32) u64 {
    return lib.syscall6(Sys.setsockopt, fd, level, name, @intFromPtr(&value), 4, 0);
}

fn getInt(fd: u64, level: u64, name: u64) ?u32 {
    var value: u32 = 0xFFFF_FFFF;
    var len: u32 = 4;
    if (lib.syscall6(Sys.getsockopt, fd, level, name, @intFromPtr(&value), @intFromPtr(&len), 0) != 0 or len != 4) return null;
    return value;
}

/// `IP_PKTINFO`: where each datagram came to, as a control message of
/// `recvmsg` (cut to the room there is, `MSG_CTRUNC`); and a datagram's
/// source chosen with one to `sendmsg`, and what is refused.
fn pktinfo() void {
    const a = udpSocket();
    // (Bound to any address of ours: datagrams to 127.0.0.2 are its too.)
    const b = lib.syscall(Sys.socket, AF.INET, SOCK.DGRAM, 0);
    var any_addr = sockaddr(0);
    any_addr.addr = .{ 0, 0, 0, 0 };
    expect(lib.syscall(Sys.bind, b, @intFromPtr(&any_addr), @sizeOf(abi.SockaddrIn)) == 0, 229);
    const to_b = sockaddr(portOf(b));
    expect(getInt(b, abi.IPPROTO.IP, abi.IP.PKTINFO) == 0, 230);
    expect(setInt(b, abi.IPPROTO.IP, abi.IP.PKTINFO, 1) == 0 and getInt(b, abi.IPPROTO.IP, abi.IP.PKTINFO) == 1, 231);
    var buf: [16]u8 = undefined;
    var into = [_]IoVec{piece(&buf)};
    var from: abi.SockaddrIn = .{};

    // To 127.0.0.1, and to 127.0.0.2 (also this machine's).
    expect(lib.syscall6(Sys.sendto, a, @intFromPtr("first"), 5, 0, @intFromPtr(&to_b), @sizeOf(abi.SockaddrIn)) == 5, 232);
    var other = to_b;
    other.addr = .{ 127, 0, 0, 2 };
    expect(lib.syscall6(Sys.sendto, a, @intFromPtr("second"), 6, 0, @intFromPtr(&other), @sizeOf(abi.SockaddrIn)) == 6, 233);
    var got: Pktinfo = .{ .head = .{}, .pad = @splat(0xAA) };
    var in: MsgHdr = .{ .name = @intFromPtr(&from), .name_len = @sizeOf(abi.SockaddrIn), .iov = @intFromPtr(&into), .iov_len = 1, .control = @intFromPtr(&got), .control_len = @sizeOf(Pktinfo), .flags = -1 };
    expect(recvmsg(b, &in, 0) == 5 and in.flags == 0 and in.control_len == 32, 234);
    expect(got.head.len == 28 and got.head.level == abi.IPPROTO.IP and got.head.type == abi.IP.PKTINFO, 235);
    expect(got.info.ifindex == 1 and std.mem.eql(u8, &got.info.addr, &LOOPBACK) and std.mem.eql(u8, &got.info.spec_dst, &LOOPBACK), 236);
    got = .{ .head = .{} };
    in = .{ .iov = @intFromPtr(&into), .iov_len = 1, .control = @intFromPtr(&got), .control_len = @sizeOf(Pktinfo) };
    expect(recvmsg(b, &in, 0) == 6 and in.flags == 0 and in.control_len == 32, 237);
    expect(got.info.ifindex == 1 and std.mem.eql(u8, &got.info.addr, &.{ 127, 0, 0, 2 }) and std.mem.eql(u8, &got.info.spec_dst, &.{ 127, 0, 0, 2 }), 238);

    // Too little room: cut (the header and what fits), or none at all;
    // no buffer is no room.
    for (0..3) |_| expect(lib.syscall6(Sys.sendto, a, @intFromPtr("x"), 1, 0, @intFromPtr(&to_b), @sizeOf(abi.SockaddrIn)) == 1, 239);
    got = .{ .head = .{} };
    in = .{ .iov = @intFromPtr(&into), .iov_len = 1, .control = @intFromPtr(&got), .control_len = 20 };
    expect(recvmsg(b, &in, 0) == 1 and in.flags == abi.MSG.CTRUNC and in.control_len == 20 and got.head.len == 20 and got.info.ifindex == 1, 240);
    in = .{ .iov = @intFromPtr(&into), .iov_len = 1, .control = @intFromPtr(&got), .control_len = 8 };
    expect(recvmsg(b, &in, 0) == 1 and in.flags == abi.MSG.CTRUNC and in.control_len == 0, 241);
    in = .{ .iov = @intFromPtr(&into), .iov_len = 1 };
    expect(recvmsg(b, &in, 0) == 1 and in.flags == abi.MSG.CTRUNC and in.control_len == 0, 242);
    // Off again: nothing.
    expect(setInt(b, abi.IPPROTO.IP, abi.IP.PKTINFO, 0) == 0, 243);
    expect(lib.syscall6(Sys.sendto, a, @intFromPtr("x"), 1, 0, @intFromPtr(&to_b), @sizeOf(abi.SockaddrIn)) == 1, 244);
    in = .{ .iov = @intFromPtr(&into), .iov_len = 1, .control = @intFromPtr(&got), .control_len = @sizeOf(Pktinfo), .flags = -1 };
    expect(recvmsg(b, &in, 0) == 1 and in.flags == 0 and in.control_len == 0, 245);

    // Sent from an address chosen: one of ours.
    const one = [_]IoVec{piece("chosen")};
    var choose: Pktinfo = .{};
    choose.info.spec_dst = .{ 127, 0, 0, 3 };
    var out: MsgHdr = .{ .name = @intFromPtr(&to_b), .name_len = @sizeOf(abi.SockaddrIn), .iov = @intFromPtr(&one), .iov_len = 1, .control = @intFromPtr(&choose), .control_len = @sizeOf(Pktinfo) };
    expect(sendmsg(a, &out, 0) == 6, 246);
    in = .{ .name = @intFromPtr(&from), .name_len = @sizeOf(abi.SockaddrIn), .iov = @intFromPtr(&into), .iov_len = 1 };
    expect(recvmsg(b, &in, 0) == 6 and std.mem.eql(u8, &from.addr, &.{ 127, 0, 0, 3 }) and std.mem.readInt(u16, &from.port, .big) == portOf(a), 247);
    // None chosen (0) and the interface named: as without it.
    choose.info = .{ .ifindex = 1 };
    expect(sendmsg(a, &out, 0) == 6, 248);
    expect(recvmsg(b, &in, 0) == 6 and std.mem.eql(u8, &from.addr, &LOOPBACK), 249);
    // A level nobody here knows is passed over, as on Linux.
    choose = .{};
    choose.head.level = 255;
    expect(sendmsg(a, &out, 0) == 6 and recvmsg(b, &in, 0) == 6, 250);
    // Refused: an address not ours, an interface there is not, a wrong
    // length, the socket level, and too much.
    choose = .{};
    choose.info.spec_dst = .{ 192, 0, 2, 1 };
    expect(sendmsg(a, &out, 0) == lib.err(.INVAL), 251);
    choose = .{};
    choose.info.ifindex = 7;
    expect(sendmsg(a, &out, 0) == lib.err(.NODEV), 252);
    choose = .{};
    choose.head.len = 24;
    expect(sendmsg(a, &out, 0) == lib.err(.INVAL), 253);
    choose = .{};
    choose.head.level = abi.SOL.SOCKET;
    expect(sendmsg(a, &out, 0) == lib.err(.INVAL), 254);
    out.control_len = 30000;
    expect(sendmsg(a, &out, 0) == lib.err(.NOBUFS), 255);
    expect(readable(b) == 0, 256); // none of those went
    expect(lib.close(a) == 0 and lib.close(b) == 0, 257);

    // TCP: taken (and set and read back), and a control message of the
    // IP level with a stream is passed over, as on Linux.
    const listener = lib.syscall(Sys.socket, AF.INET, SOCK.STREAM, 0);
    const any = sockaddr(0);
    expect(lib.syscall(Sys.bind, listener, @intFromPtr(&any), @sizeOf(abi.SockaddrIn)) == 0 and lib.syscall(Sys.listen, listener, 4, 0) == 0, 260);
    const to = sockaddr(portOf(listener));
    const c = lib.syscall(Sys.socket, AF.INET, SOCK.STREAM, 0);
    expect(setInt(c, abi.IPPROTO.IP, abi.IP.PKTINFO, 1) == 0 and getInt(c, abi.IPPROTO.IP, abi.IP.PKTINFO) == 1, 261);
    expect(lib.syscall(Sys.connect, c, @intFromPtr(&to), @sizeOf(abi.SockaddrIn)) == 0, 262);
    const s = lib.syscall6(Sys.accept4, listener, 0, 0, 0, 0, 0);
    expect(!lib.isError(s), 263);
    choose = .{};
    out = .{ .iov = @intFromPtr(&one), .iov_len = 1, .control = @intFromPtr(&choose), .control_len = @sizeOf(Pktinfo) };
    expect(sendmsg(c, &out, 0) == 6, 264);
    expect(lib.read(s, &buf) == 6, 265);
    expect(lib.close(c) == 0 and lib.close(s) == 0 and lib.close(listener) == 0, 266);
}

pub fn main() noreturn {
    udp();
    tcp();
    unix();
    passing();
    truncation();
    pktinfo();
    // What is no socket has no such count (and a terminal has its own).
    var fds: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&fds), 0, 0) == 0, 80);
    expect(readable(@intCast(fds[0])) == null, 81);
    lib.exit(0);
}
