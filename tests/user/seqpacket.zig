//! `/test/seqpacket`: Unix-domain `SOCK_SEQPACKET` sockets (`unix.zig`),
//! as udev's control socket (`/run/udev/control`) uses them: a pair and a
//! connection to a listener, each write a message read whole by one
//! read (never two together), a message longer than the read cut with
//! `MSG_TRUNC` in `recvmsg`'s flags and the rest lost, a message of no
//! bytes, `MSG_PEEK`, `SO_TYPE`, who sent a message with `SO_PASSCRED`,
//! the end when the peer closes, `EMSGSIZE` past the buffer, and a
//! stream socket that does not reach a `SOCK_SEQPACKET` listener.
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
const SOCK = abi.SOCK;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn send(fd: u64, data: []const u8) u64 {
    return lib.syscall6(Sys.sendto, fd, @intFromPtr(data.ptr), data.len, abi.MSG.DONTWAIT, 0, 0);
}

fn recv(fd: u64, buf: []u8, flags: u64) u64 {
    return lib.syscall6(Sys.recvfrom, fd, @intFromPtr(buf.ptr), buf.len, flags | abi.MSG.DONTWAIT, 0, 0);
}

/// `recvmsg` into `buf`: the length and the message's flags, and who sent
/// it if that came.
fn recvMsg(fd: u64, buf: []u8) struct { n: u64, flags: i32, creds: ?abi.Ucred } {
    var iov: abi.IoVec = .{ .base = @intFromPtr(buf.ptr), .len = buf.len };
    var control: [64]u8 align(8) = undefined;
    var msg: abi.MsgHdr = .{ .iov = @intFromPtr(&iov), .iov_len = 1, .control = @intFromPtr(&control), .control_len = control.len };
    const n = lib.syscall(Sys.recvmsg, fd, @intFromPtr(&msg), abi.MSG.DONTWAIT);
    var creds: ?abi.Ucred = null;
    if (!lib.isError(n) and msg.control_len >= @sizeOf(abi.CmsgHdr) + @sizeOf(abi.Ucred)) {
        const h: *const abi.CmsgHdr = @ptrCast(&control);
        if (h.type == abi.SCM.CREDENTIALS) creds = std.mem.bytesToValue(abi.Ucred, control[@sizeOf(abi.CmsgHdr)..][0..@sizeOf(abi.Ucred)]);
    }
    return .{ .n = n, .flags = msg.flags, .creds = creds };
}

const Addr = extern struct { family: u16 = abi.AF.UNIX, path: [108]u8 = @splat(0) };

pub fn main() noreturn {
    var buf: [256]u8 = undefined;

    // A pair: messages kept apart.
    var fds: [2]i32 = .{ -1, -1 };
    expect(lib.syscall6(Sys.socketpair, abi.AF.UNIX, SOCK.SEQPACKET | SOCK.CLOEXEC, 0, @intFromPtr(&fds), 0, 0) == 0, 1);
    const a: u64 = @intCast(fds[0]);
    const b: u64 = @intCast(fds[1]);
    {
        var v: u32 = 0;
        var len: u32 = 4;
        expect(lib.syscall6(Sys.getsockopt, a, abi.SOL.SOCKET, abi.SO.TYPE, @intFromPtr(&v), @intFromPtr(&len), 0) == 0 and v == SOCK.SEQPACKET, 2);
    }
    expect(send(a, "first") == 5, 3);
    expect(send(a, "second!") == 7, 4);
    expect(send(a, "") == 0, 5);
    expect(send(a, "a long message that does not fit") == 32, 6);
    // Looked at, then read: one message each time.
    expect(recv(b, &buf, abi.MSG.PEEK) == 5, 7);
    expect(recv(b, &buf, 0) == 5 and std.mem.eql(u8, buf[0..5], "first"), 8);
    expect(recv(b, &buf, 0) == 7 and std.mem.eql(u8, buf[0..7], "second!"), 9);
    // The message of no bytes.
    expect(recv(b, &buf, 0) == 0, 10);
    // Cut: the rest is lost, and `recvmsg` says so.
    const cut = recvMsg(b, buf[0..6]);
    expect(cut.n == 6 and std.mem.eql(u8, buf[0..6], "a long") and cut.flags & abi.MSG.TRUNC != 0, 11);
    expect(recv(b, &buf, 0) == lib.err(.AGAIN), 12);
    // `MSG_TRUNC` asked: the whole length.
    expect(send(a, "0123456789") == 10, 13);
    expect(recv(b, buf[0..4], abi.MSG.TRUNC) == 10, 14);
    // Longer than the peer's buffer.
    {
        const big: [64 * 1024 + 1]u8 = @splat(0);
        expect(send(a, &big) == lib.err(.MSGSIZE), 15);
    }
    // The end, once the peer is closed.
    expect(lib.syscall(Sys.close, a, 0, 0) == 0, 16);
    expect(recv(b, &buf, 0) == 0, 17);
    _ = lib.syscall(Sys.close, b, 0, 0);

    // A listener on an abstract name, as udevd's control socket.
    var name: Addr = .{};
    const text = "myos-seqpacket-test";
    @memcpy(name.path[1..][0..text.len], text);
    const name_len: u64 = 2 + 1 + text.len;
    const l = lib.syscall(Sys.socket, abi.AF.UNIX, SOCK.SEQPACKET | SOCK.CLOEXEC, 0);
    expect(!lib.isError(l), 20);
    expect(lib.syscall(Sys.bind, l, @intFromPtr(&name), name_len) == 0, 21);
    expect(lib.syscall(Sys.listen, l, 0, 0) == 0, 22);
    // A stream socket finds nobody there.
    const s = lib.syscall(Sys.socket, abi.AF.UNIX, SOCK.STREAM | SOCK.CLOEXEC, 0);
    expect(lib.syscall(Sys.connect, s, @intFromPtr(&name), name_len) == lib.err(.CONNREFUSED), 23);
    _ = lib.syscall(Sys.close, s, 0, 0);
    const c = lib.syscall(Sys.socket, abi.AF.UNIX, SOCK.SEQPACKET | SOCK.CLOEXEC, 0);
    expect(lib.syscall(Sys.connect, c, @intFromPtr(&name), name_len) == 0, 24);
    const e = lib.syscall6(Sys.accept4, l, 0, 0, abi.SOCK.CLOEXEC, 0, 0);
    expect(!lib.isError(e), 25);
    const one: u32 = 1;
    expect(lib.syscall6(Sys.setsockopt, e, abi.SOL.SOCKET, abi.SO.PASSCRED, @intFromPtr(&one), 4, 0) == 0, 26);
    expect(send(c, "ping") == 4, 27);
    expect(send(c, "pong") == 4, 28);
    const g = recvMsg(e, &buf);
    expect(g.n == 4 and std.mem.eql(u8, buf[0..4], "ping"), 29);
    expect(g.creds != null and g.creds.?.pid == @as(i32, @intCast(lib.syscall(Sys.getpid, 0, 0, 0))), 30);
    expect(recv(e, &buf, 0) == 4 and std.mem.eql(u8, buf[0..4], "pong"), 31);
    // Both ways.
    expect(send(e, "back") == 4, 32);
    expect(recv(c, &buf, 0) == 4, 33);
    _ = lib.syscall(Sys.close, c, 0, 0);
    expect(recv(e, &buf, 0) == 0, 34);
    _ = lib.syscall(Sys.close, e, 0, 0);

    // What udevadm does: sends before udevd accepts, and udevd asks who
    // sent it only once it has the connection. Neither end had
    // `SO_PASSCRED` when it was sent; it still comes with its sender, as
    // on Linux for a connection not yet accepted.
    const c2 = lib.syscall(Sys.socket, abi.AF.UNIX, SOCK.SEQPACKET | SOCK.CLOEXEC, 0);
    expect(lib.syscall(Sys.connect, c2, @intFromPtr(&name), name_len) == 0, 35);
    expect(send(c2, "early") == 5, 36);
    const e2 = lib.syscall6(Sys.accept4, l, 0, 0, abi.SOCK.CLOEXEC, 0, 0);
    expect(!lib.isError(e2), 37);
    expect(lib.syscall6(Sys.setsockopt, e2, abi.SOL.SOCKET, abi.SO.PASSCRED, @intFromPtr(&one), 4, 0) == 0, 38);
    const early = recvMsg(e2, &buf);
    expect(early.n == 5 and early.creds != null and early.creds.?.uid == lib.syscall(Sys.getuid, 0, 0, 0), 39);
    _ = lib.syscall(Sys.close, c2, 0, 0);
    _ = lib.syscall(Sys.close, e2, 0, 0);
    _ = lib.syscall(Sys.close, l, 0, 0);
    lib.exit(0);
}
