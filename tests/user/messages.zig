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
//! - what is refused: control messages on the network's sockets (not
//!   yet), too many pieces, bad pointers, a descriptor that is no socket.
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
    // A timeout is not kept yet, and says so.
    var ts: abi.TimeSpec = .{ .sec = 1, .nsec = 0 };
    expect(lib.syscall6(Sys.recvmmsg, b, @intFromPtr(&taken), 3, 0, @intFromPtr(&ts), 0) == lib.err(.INVAL), 27);
    // A bad second message: the first still went, and the count says so.
    batch[1].hdr.iov = 8;
    expect(lib.syscall6(Sys.sendmmsg, a, @intFromPtr(&batch), 2, 0, 0, 0) == 1, 28);
    expect(recvmsg(b, &in, 0) == 12, 29);

    // What is refused.
    var control: [16]u8 = @splat(0);
    out = .{ .name = @intFromPtr(&to_b), .name_len = @sizeOf(abi.SockaddrIn), .iov = @intFromPtr(&one), .iov_len = 1, .control = @intFromPtr(&control), .control_len = control.len };
    expect(sendmsg(a, &out, 0) == lib.err(.INVAL), 30); // no control messages for the network's sockets yet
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
        odd.head.type = 2; // SCM_CREDENTIALS: not yet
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

pub fn main() noreturn {
    udp();
    tcp();
    unix();
    passing();
    // What is no socket has no such count (and a terminal has its own).
    var fds: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&fds), 0, 0) == 0, 80);
    expect(readable(@intCast(fds[0])) == null, 81);
    lib.exit(0);
}
