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
//! - what is refused: control messages (not yet), too many pieces, bad
//!   pointers, a descriptor that is no socket.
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
    expect(sendmsg(a, &out, 0) == lib.err(.INVAL), 30); // control messages: not yet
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
    // Descriptors passed along: not yet, and it says so.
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

pub fn main() noreturn {
    udp();
    tcp();
    unix();
    // What is no socket has no such count (and a terminal has its own).
    var fds: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&fds), 0, 0) == 0, 80);
    expect(readable(@intCast(fds[0])) == null, 81);
    lib.exit(0);
}
