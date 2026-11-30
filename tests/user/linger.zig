//! `/test/linger`: `SO_LINGER`.
//!
//! - set and read back on every kind of socket (a `struct linger`; the
//!   time kept while it is off; as much as there is room for); a short
//!   value is refused;
//! - on, with no time: `close` resets the connection (the peer reads
//!   `ECONNRESET`, not the end);
//! - on, with a time: `close` waits until the peer has taken everything
//!   (here a reader that starts late), also on a descriptor that does not
//!   wait, as on Linux;
//! - when the time is up first, `close` returns then, and the connection
//!   goes on being closed in order: the peer still reads all of it and
//!   then the end;
//! - a process that ends never lingers (as on Linux).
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

fn sleepMs(ms: u64) void {
    const ts: abi.TimeSpec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(ms % 1000 * 1_000_000) };
    _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
}

fn setLinger(fd: u64, on: bool, seconds: i32) u64 {
    const l: abi.Linger = .{ .onoff = @intFromBool(on), .linger = seconds };
    return lib.syscall6(Sys.setsockopt, fd, abi.SOL.SOCKET, SO.LINGER, @intFromPtr(&l), @sizeOf(abi.Linger), 0);
}

fn getLinger(fd: u64) ?abi.Linger {
    var l: abi.Linger = .{ .onoff = -1, .linger = -1 };
    var len: u32 = @sizeOf(abi.Linger);
    if (lib.syscall6(Sys.getsockopt, fd, abi.SOL.SOCKET, SO.LINGER, @intFromPtr(&l), @intFromPtr(&len), 0) != 0) return null;
    if (len != @sizeOf(abi.Linger)) return null;
    return l;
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

fn listener() u64 {
    const fd = lib.syscall(Sys.socket, AF.INET, SOCK.STREAM, 0);
    const any = sockaddr(0);
    expect(lib.syscall(Sys.bind, fd, @intFromPtr(&any), @sizeOf(abi.SockaddrIn)) == 0 and lib.syscall(Sys.listen, fd, 4, 0) == 0, 901);
    return fd;
}

fn connectTo(l: u64) u64 {
    const to = sockaddr(portOf(l));
    const c = lib.syscall(Sys.socket, AF.INET, SOCK.STREAM, 0);
    expect(lib.syscall(Sys.connect, c, @intFromPtr(&to), @sizeOf(abi.SockaddrIn)) == 0, 902);
    return c;
}

var chunk: [16 * 1024]u8 = @splat('l');

/// Write to `fd` until nothing more fits (the peer does not read): what
/// went. The descriptor is left not waiting.
fn fill(fd: u64) u64 {
    expect(lib.syscall(Sys.fcntl, fd, 4, abi.O.NONBLOCK) == 0, 903);
    var total: u64 = 0;
    while (true) {
        const n = lib.syscall(Sys.write, fd, @intFromPtr(&chunk), chunk.len);
        if (n == lib.err(.AGAIN)) break;
        expect(!lib.isError(n) and n != 0, 904);
        total += n;
        expect(total < 64 * 1024 * 1024, 905);
    }
    return total;
}

/// Read `fd` to its end; how much came, or null for an error.
fn drain(fd: u64) ?u64 {
    var buf: [16 * 1024]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const n = lib.read(fd, &buf);
        if (lib.isError(n)) return null;
        if (n == 0) return total;
        total += n;
    }
}

fn waitFor(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

pub fn main() noreturn {
    // --- Set and read back.
    const kinds = [_]u64{
        lib.syscall(Sys.socket, AF.INET, SOCK.STREAM, 0),
        lib.syscall(Sys.socket, AF.INET, SOCK.DGRAM, 0),
        lib.syscall(Sys.socket, AF.UNIX, SOCK.STREAM, 0),
    };
    for (kinds) |fd| {
        var l = getLinger(fd) orelse lib.exit(1);
        expect(l.onoff == 0 and l.linger == 0, 2); // off, at first
        expect(setLinger(fd, true, 7) == 0, 3);
        l = getLinger(fd) orelse lib.exit(4);
        expect(l.onoff == 1 and l.linger == 7, 5);
        // Off: the time stays what it was, as Linux keeps it.
        expect(setLinger(fd, false, 3) == 0, 6);
        l = getLinger(fd) orelse lib.exit(7);
        expect(l.onoff == 0 and l.linger == 7, 8);
        // A negative time is read back as it was set.
        expect(setLinger(fd, true, -1) == 0, 9);
        l = getLinger(fd) orelse lib.exit(10);
        expect(l.onoff == 1 and l.linger == -1, 11);
        // Too short to set; read into four bytes: `l_onoff` alone.
        const short: abi.Linger = .{ .onoff = 0, .linger = 0 };
        expect(lib.syscall6(Sys.setsockopt, fd, abi.SOL.SOCKET, SO.LINGER, @intFromPtr(&short), 4, 0) == lib.err(.INVAL), 12);
        var four: [2]i32 = .{ -5, -5 };
        var len: u32 = 4;
        expect(lib.syscall6(Sys.getsockopt, fd, abi.SOL.SOCKET, SO.LINGER, @intFromPtr(&four), @intFromPtr(&len), 0) == 0, 13);
        expect(len == 4 and four[0] == 1 and four[1] == -5, 14);
        expect(lib.close(fd) == 0, 15);
    }

    // --- No time: `close` resets.
    {
        const l = listener();
        const c = connectTo(l);
        const s = lib.syscall6(Sys.accept4, l, 0, 0, 0, 0, 0);
        expect(!lib.isError(s), 20);
        expect(lib.syscall(Sys.write, c, @intFromPtr("lost"), 4) == 4, 21);
        expect(setLinger(c, true, 0) == 0, 22);
        expect(lib.close(c) == 0, 23);
        var polled: abi.PollFd = .{ .fd = @intCast(s), .events = abi.POLL.IN, .revents = 0 };
        expect(lib.syscall(Sys.poll, @intFromPtr(&polled), 1, 5000) == 1, 24);
        // What came before the reset may be read; then the reset.
        var buf: [16]u8 = undefined;
        var n = lib.read(s, &buf);
        if (n == 4) n = lib.read(s, &buf);
        expect(n == lib.err(.CONNRESET), 25);
        expect(lib.close(s) == 0 and lib.close(l) == 0, 26);
    }

    // --- A time, and a reader that starts late: `close` waits for it to
    // take everything. (The descriptor does not wait: Linux lingers all
    // the same.)
    {
        const l = listener();
        var counted: [2]i32 = undefined;
        expect(lib.syscall(Sys.pipe2, @intFromPtr(&counted), 0, 0) == 0, 30);
        const reader = lib.syscall(Sys.fork, 0, 0, 0);
        expect(!lib.isError(reader), 31);
        if (reader == 0) {
            const s = lib.syscall6(Sys.accept4, l, 0, 0, 0, 0, 0);
            if (lib.isError(s)) lib.exit(1);
            sleepMs(300);
            const got = drain(s) orelse lib.exit(2);
            if (lib.syscall(Sys.write, @intCast(counted[1]), @intFromPtr(&got), 8) != 8) lib.exit(3);
            lib.exit(0);
        }
        const c = connectTo(l);
        const sent = fill(c);
        expect(setLinger(c, true, 20) == 0, 32);
        const started = nowMs();
        expect(lib.close(c) == 0, 33);
        const took = nowMs() - started;
        expect(took >= 200 and took < 15_000, 34);
        expect(waitFor(reader) == 0, 35);
        var got: u64 = 0;
        expect(lib.read(@intCast(counted[0]), std.mem.asBytes(&got)) == 8 and got == sent, 36);
        expect(lib.close(@intCast(counted[0])) == 0 and lib.close(@intCast(counted[1])) == 0 and lib.close(l) == 0, 37);
    }

    // --- The time is up first (a second: what `l_linger` counts in):
    // `close` returns then, and the connection goes on, in order.
    {
        const l = listener();
        var go: [2]i32 = undefined;
        var counted: [2]i32 = undefined;
        expect(lib.syscall(Sys.pipe2, @intFromPtr(&go), 0, 0) == 0 and lib.syscall(Sys.pipe2, @intFromPtr(&counted), 0, 0) == 0, 40);
        const reader = lib.syscall(Sys.fork, 0, 0, 0);
        expect(!lib.isError(reader), 41);
        if (reader == 0) {
            const s = lib.syscall6(Sys.accept4, l, 0, 0, 0, 0, 0);
            if (lib.isError(s)) lib.exit(1);
            var byte: [1]u8 = undefined;
            if (lib.read(@intCast(go[0]), &byte) != 1) lib.exit(2);
            const got = drain(s) orelse lib.exit(3);
            if (lib.syscall(Sys.write, @intCast(counted[1]), @intFromPtr(&got), 8) != 8) lib.exit(4);
            lib.exit(0);
        }
        const c = connectTo(l);
        const sent = fill(c);
        expect(setLinger(c, true, 1) == 0, 42);
        const started = nowMs();
        expect(lib.close(c) == 0, 43);
        const took = nowMs() - started;
        expect(took + 20 >= 1000 and took < 6000, 44);
        expect(lib.syscall(Sys.write, @intCast(go[1]), @intFromPtr("g"), 1) == 1, 45);
        expect(waitFor(reader) == 0, 46);
        var got: u64 = 0;
        expect(lib.read(@intCast(counted[0]), std.mem.asBytes(&got)) == 8 and got == sent, 47);
        for ([_]i32{ go[0], go[1], counted[0], counted[1] }) |fd| _ = lib.close(@intCast(fd));
        expect(lib.close(l) == 0, 48);
    }

    // --- A process that ends does not linger: its connection is closed
    // in order behind it.
    {
        const l = listener();
        var counted: [2]i32 = undefined;
        expect(lib.syscall(Sys.pipe2, @intFromPtr(&counted), 0, 0) == 0, 50);
        const started = nowMs();
        const writer = lib.syscall(Sys.fork, 0, 0, 0);
        expect(!lib.isError(writer), 51);
        if (writer == 0) {
            const c = connectTo(l);
            const sent = fill(c);
            if (setLinger(c, true, 30) != 0) lib.exit(1);
            if (lib.syscall(Sys.write, @intCast(counted[1]), @intFromPtr(&sent), 8) != 8) lib.exit(2);
            lib.exit(0); // with the descriptor open
        }
        const s = lib.syscall6(Sys.accept4, l, 0, 0, 0, 0, 0);
        expect(!lib.isError(s), 52);
        expect(waitFor(writer) == 0 and nowMs() - started < 10_000, 53);
        var sent: u64 = 0;
        expect(lib.read(@intCast(counted[0]), std.mem.asBytes(&sent)) == 8, 54);
        expect(drain(s) == sent, 55);
        expect(lib.close(s) == 0 and lib.close(l) == 0, 56);
        expect(lib.close(@intCast(counted[0])) == 0 and lib.close(@intCast(counted[1])) == 0, 57);
    }

    lib.exit(0);
}
