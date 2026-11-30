//! `/test/timeouts`: `SO_RCVTIMEO` and `SO_SNDTIMEO`, on the three kinds
//! of socket there are.
//!
//! - set and read back; what is no time (`EDOM`); zero is "for ever";
//! - a receive with nothing to receive gives up after its time with
//!   `EAGAIN` (UDP, TCP, the Unix domain; `recv`, `read`, `recvmsg`), and
//!   not before; with something there it does not wait at all;
//! - what comes while it waits ends the wait;
//! - `accept` with no connection gives up the same way, and a connection
//!   accepted has its listener's times;
//! - a send into a full buffer gives up after its time with what went;
//! - a descriptor that does not wait is not made to.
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
const SO = abi.SO;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn nowMs() u64 {
    var ts: abi.TimeSpec = .{ .sec = 0, .nsec = 0 };
    _ = lib.syscall(Sys.clock_gettime, 1, @intFromPtr(&ts), 0); // CLOCK_MONOTONIC
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

fn setTime(fd: u64, name: u64, ms: u64) u64 {
    const tv: abi.TimeVal = .{ .sec = @intCast(ms / 1000), .usec = @intCast(ms % 1000 * 1000) };
    return lib.syscall6(Sys.setsockopt, fd, abi.SOL.SOCKET, name, @intFromPtr(&tv), @sizeOf(abi.TimeVal), 0);
}

fn getTime(fd: u64, name: u64) ?u64 {
    var tv: abi.TimeVal = .{ .sec = -1, .usec = -1 };
    var len: u32 = @sizeOf(abi.TimeVal);
    if (lib.syscall6(Sys.getsockopt, fd, abi.SOL.SOCKET, name, @intFromPtr(&tv), @intFromPtr(&len), 0) != 0) return null;
    if (len != @sizeOf(abi.TimeVal)) return null;
    return @as(u64, @intCast(tv.sec)) * 1000 + @as(u64, @intCast(tv.usec)) / 1000;
}

fn recv(fd: u64, buf: []u8, flags: u64) u64 {
    return lib.syscall6(Sys.recvfrom, fd, @intFromPtr(buf.ptr), buf.len, flags, 0, 0);
}

/// `call` gave up with `EAGAIN` after about `ms` milliseconds: not
/// before, and not long after (the machine may be slow: three seconds
/// are allowed).
fn gaveUp(result: u64, started: u64, ms: u64) bool {
    const took = nowMs() - started;
    return result == lib.err(.AGAIN) and took + 5 >= ms and took < ms + 3000;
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

var big: [200 * 1024]u8 = @splat('t');

pub fn main() noreturn {
    var buf: [64]u8 = undefined;

    // --- Set, read back, and what is refused.
    const udp = lib.syscall(Sys.socket, AF.INET, SOCK.DGRAM, 0);
    const any = sockaddr(0);
    expect(lib.syscall(Sys.bind, udp, @intFromPtr(&any), @sizeOf(abi.SockaddrIn)) == 0, 1);
    expect(getTime(udp, SO.RCVTIMEO) == 0 and getTime(udp, SO.SNDTIMEO) == 0, 2); // for ever, at first
    expect(setTime(udp, SO.RCVTIMEO, 150) == 0 and getTime(udp, SO.RCVTIMEO) == 150 and getTime(udp, SO.SNDTIMEO) == 0, 3);
    expect(setTime(udp, SO.SNDTIMEO_NEW, 2500) == 0 and getTime(udp, SO.SNDTIMEO) == 2500 and getTime(udp, SO.RCVTIMEO_NEW) == 150, 4);
    var bad: abi.TimeVal = .{ .sec = 0, .usec = 1_000_000 };
    expect(lib.syscall6(Sys.setsockopt, udp, abi.SOL.SOCKET, SO.RCVTIMEO, @intFromPtr(&bad), 16, 0) == lib.err(.DOM), 5);
    bad = .{ .sec = -1, .usec = 0 };
    expect(lib.syscall6(Sys.setsockopt, udp, abi.SOL.SOCKET, SO.RCVTIMEO, @intFromPtr(&bad), 16, 0) == lib.err(.DOM), 6);
    expect(lib.syscall6(Sys.setsockopt, udp, abi.SOL.SOCKET, SO.RCVTIMEO, @intFromPtr(&bad), 8, 0) == lib.err(.INVAL), 7);
    expect(getTime(udp, SO.RCVTIMEO) == 150, 8); // none of that changed it
    // A time shorter than a millisecond is still a time.
    const tiny: abi.TimeVal = .{ .sec = 0, .usec = 1 };
    expect(lib.syscall6(Sys.setsockopt, udp, abi.SOL.SOCKET, SO.RCVTIMEO, @intFromPtr(&tiny), 16, 0) == 0 and getTime(udp, SO.RCVTIMEO) == 1, 9);
    expect(setTime(udp, SO.RCVTIMEO, 150) == 0, 10);

    // --- UDP: nothing comes; then something is there already.
    var started = nowMs();
    expect(gaveUp(recv(udp, &buf, 0), started, 150), 11);
    started = nowMs();
    expect(gaveUp(lib.read(udp, &buf), started, 150), 12); // `read` too
    var into = [_]abi.IoVec{.{ .base = @intFromPtr(&buf), .len = buf.len }};
    var msg: abi.MsgHdr = .{ .iov = @intFromPtr(&into), .iov_len = 1 };
    started = nowMs();
    expect(gaveUp(lib.syscall(Sys.recvmsg, udp, @intFromPtr(&msg), 0), started, 150), 13); // and `recvmsg`
    const to_udp = sockaddr(portOf(udp));
    // (From here a long time, so that "did not wait" can be told from
    // "waited it out" on a slow machine too.)
    expect(setTime(udp, SO.RCVTIMEO, 5000) == 0, 14);
    expect(lib.syscall6(Sys.sendto, udp, @intFromPtr("to myself"), 9, 0, @intFromPtr(&to_udp), @sizeOf(abi.SockaddrIn)) == 9, 14);
    started = nowMs();
    expect(recv(udp, &buf, 0) == 9 and nowMs() - started < 2000, 15);
    // A descriptor that does not wait is not made to.
    expect(lib.syscall(Sys.fcntl, udp, 4, abi.O.NONBLOCK) == 0, 16);
    started = nowMs();
    expect(recv(udp, &buf, 0) == lib.err(.AGAIN) and nowMs() - started < 2000, 17);
    expect(lib.syscall(Sys.fcntl, udp, 4, 0) == 0, 18);
    started = nowMs();
    expect(recv(udp, &buf, abi.MSG.DONTWAIT) == lib.err(.AGAIN) and nowMs() - started < 2000, 19);
    // What comes while it waits ends the wait.
    expect(setTime(udp, SO.RCVTIMEO, 5000) == 0, 20);
    const sender = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(sender), 21);
    if (sender == 0) {
        const ts: abi.TimeSpec = .{ .sec = 0, .nsec = 60_000_000 };
        _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
        const s = lib.syscall(Sys.socket, AF.INET, SOCK.DGRAM, 0);
        lib.exit(if (lib.syscall6(Sys.sendto, s, @intFromPtr("in time"), 7, 0, @intFromPtr(&to_udp), @sizeOf(abi.SockaddrIn)) == 7) 0 else 1);
    }
    started = nowMs();
    expect(recv(udp, &buf, 0) == 7 and nowMs() - started < 4000, 22);
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, sender, @intFromPtr(&status), 0, 0, 0, 0);
    expect(status == 0 and lib.close(udp) == 0, 23);

    // --- TCP: `accept` with nobody connecting; a connection has its
    // listener's times; a receive with nothing to receive.
    const listener = lib.syscall(Sys.socket, AF.INET, SOCK.STREAM, 0);
    expect(lib.syscall(Sys.bind, listener, @intFromPtr(&any), @sizeOf(abi.SockaddrIn)) == 0 and lib.syscall(Sys.listen, listener, 4, 0) == 0, 30);
    expect(setTime(listener, SO.RCVTIMEO, 120) == 0, 31);
    started = nowMs();
    expect(gaveUp(lib.syscall6(Sys.accept4, listener, 0, 0, 0, 0, 0), started, 120), 32);
    const to = sockaddr(portOf(listener));
    const c = lib.syscall(Sys.socket, AF.INET, SOCK.STREAM, 0);
    expect(lib.syscall(Sys.connect, c, @intFromPtr(&to), @sizeOf(abi.SockaddrIn)) == 0, 33);
    expect(setTime(listener, SO.RCVTIMEO, 5000) == 0, 33);
    started = nowMs();
    const s = lib.syscall6(Sys.accept4, listener, 0, 0, 0, 0, 0);
    expect(!lib.isError(s) and nowMs() - started < 2000, 34); // one is there: no waiting
    expect(getTime(s, SO.RCVTIMEO) == 5000 and getTime(c, SO.RCVTIMEO) == 0, 35);
    expect(setTime(s, SO.RCVTIMEO, 120) == 0, 35);
    started = nowMs();
    expect(gaveUp(recv(s, &buf, 0), started, 120), 36);
    expect(lib.syscall(Sys.write, c, @intFromPtr("tcp"), 3) == 3, 37);
    expect(recv(s, &buf, 0) == 3, 38);
    // The end is the end at once, not a time-out.
    expect(lib.close(c) == 0 and setTime(s, SO.RCVTIMEO, 5000) == 0, 39);
    started = nowMs();
    expect(recv(s, &buf, 0) == 0 and nowMs() - started < 2000, 40);
    expect(lib.close(s) == 0 and lib.close(listener) == 0, 41);

    // --- The Unix domain: a receive; and a send into a buffer nobody
    // empties goes as far as there is room, then gives up with that.
    var fds: [2]i32 = undefined;
    expect(lib.syscall6(Sys.socketpair, AF.UNIX, SOCK.STREAM, 0, @intFromPtr(&fds), 0, 0) == 0, 50);
    const a: u64 = @intCast(fds[0]);
    const b: u64 = @intCast(fds[1]);
    expect(setTime(a, SO.RCVTIMEO, 100) == 0 and setTime(a, SO.SNDTIMEO, 150) == 0, 51);
    started = nowMs();
    expect(gaveUp(lib.read(a, &buf), started, 100), 52);
    started = nowMs();
    const went = lib.syscall(Sys.write, a, @intFromPtr(&big), big.len);
    const took = nowMs() - started;
    expect(!lib.isError(went) and went > 0 and went < big.len and took + 5 >= 150 and took < 3150, 53);
    // Nothing more fits: nothing went, and it says so after its time.
    started = nowMs();
    expect(gaveUp(lib.syscall(Sys.write, a, @intFromPtr(&big), 1), started, 150), 54);
    // With a reader it all goes, within the time.
    const reader = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(reader), 55);
    if (reader == 0) {
        _ = lib.close(a);
        var left: usize = went + big.len;
        while (left != 0) {
            const n = lib.read(b, &big);
            if (lib.isError(n) or n == 0) lib.exit(1);
            left -= n;
        }
        lib.exit(0);
    }
    expect(setTime(a, SO.SNDTIMEO, 5000) == 0, 56);
    expect(lib.syscall(Sys.write, a, @intFromPtr(&big), big.len) == big.len, 57);
    _ = lib.syscall6(Sys.wait4, reader, @intFromPtr(&status), 0, 0, 0, 0);
    expect(status == 0, 58);
    expect(lib.close(a) == 0 and lib.close(b) == 0, 59);

    lib.exit(0);
}
