//! Listeners that share a port (`SO_REUSEPORT`), and a socket used by
//! several processes at once, from ring 3, over the loopback address:
//!
//! - a second listener on a port is refused unless both asked for
//!   `SO_REUSEPORT`; with it, four listen on one port;
//! - connections to the port are spread over the four by their ends
//!   (none gets them all, every one gets some), and each is accepted
//!   once;
//! - a listener that closes with connections waiting hands them to the
//!   others: none is lost, and new ones go to those left;
//! - two processes that `connect` one socket at the same moment make one
//!   connection, not two;
//! - a connection one process closes while another is blocked in `recv`
//!   on it and a third in `poll` (all three share it, by `fork`) goes on
//!   for the two: closing a descriptor is not the end of the socket.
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

fn portOf(fd: u64, call: u64) ?u16 {
    var a: abi.SockaddrIn = .{};
    var len: u32 = @sizeOf(abi.SockaddrIn);
    if (lib.syscall(call, fd, @intFromPtr(&a), @intFromPtr(&len)) != 0) return null;
    return std.mem.readInt(u16, &a.port, .big);
}

fn setOption(fd: u64, level: u64, name: u64, value: u32) u64 {
    return lib.syscall6(Sys.setsockopt, fd, level, name, @intFromPtr(&value), 4, 0);
}

fn poll(fd: u64, events: i16, timeout_ms: u64) i16 {
    var entry: abi.PollFd = .{ .fd = @intCast(fd), .events = events, .revents = 0 };
    _ = lib.syscall(Sys.poll, @intFromPtr(&entry), 1, timeout_ms);
    return entry.revents;
}

fn wait(child: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

fn recv(fd: u64, buf: []u8) u64 {
    return lib.syscall6(Sys.recvfrom, fd, @intFromPtr(buf.ptr), buf.len, 0, 0, 0);
}

/// A listener with `SO_REUSEPORT` (or without) on `port` (0: one is chosen).
fn listener(port: u16, reuse: bool) u64 {
    const fd = socket(SOCK.NONBLOCK);
    expect(!lib.isError(fd), 1);
    if (reuse) expect(setOption(fd, abi.SOL.SOCKET, abi.SO.REUSEPORT, 1) == 0, 2);
    if (bind(fd, LOOPBACK, port) != 0) {
        _ = lib.close(fd);
        return lib.err(.ADDRINUSE);
    }
    if (lib.syscall(Sys.listen, fd, 64, 0) != 0) {
        _ = lib.close(fd);
        return lib.err(.ADDRINUSE);
    }
    return fd;
}

const LISTENERS = 4;
/// (Few enough that no listener's queue (64, as `listener` asks) fills, even
/// by chance: a SYN to a full queue is dropped, as on Linux, and its `connect` waits.)
const CONNECTIONS = 24;

/// Accept from each of `fds` without waiting, until none has more and
/// `want` have come, or a second has gone by with none; counts per
/// listener into `taken`, the accepted descriptors closed.
fn acceptAll(fds: []const u64, taken: []usize, want: usize) usize {
    var total: usize = 0;
    var idle: usize = 0;
    while (total < want and idle < 20) {
        var got = false;
        for (fds, 0..) |fd, i| {
            while (true) {
                const c = lib.syscall6(Sys.accept4, fd, 0, 0, 0, 0, 0);
                if (lib.isError(c)) break;
                taken[i] += 1;
                total += 1;
                got = true;
                _ = lib.close(c);
            }
        }
        if (got) {
            idle = 0;
        } else {
            // (The last handshake's end may be taken in on another CPU
            // a moment after its `connect` returned.)
            idle += 1;
            const pause: abi.TimeSpec = .{ .sec = 0, .nsec = 50_000_000 };
            _ = lib.syscall(Sys.nanosleep, @intFromPtr(&pause), 0, 0);
        }
    }
    return total;
}

/// `CONNECTIONS` connections to `port`, kept open in `into`.
fn connectMany(port: u16, into: *[CONNECTIONS]u64) void {
    for (into) |*fd| {
        fd.* = socket(0);
        expect(!lib.isError(fd.*), 30);
        expect(connect(fd.*, LOOPBACK, port) == 0, 31);
    }
}

fn closeAll(fds: []const u64) void {
    for (fds) |fd| _ = lib.close(fd);
}

pub fn main() noreturn {
    // One port, several listeners: only if all of them ask.
    const plain = listener(0, false);
    expect(!lib.isError(plain), 10);
    const plain_port = portOf(plain, Sys.getsockname) orelse 0;
    expect(lib.isError(listener(plain_port, true)), 11); // the first did not ask
    _ = lib.close(plain);

    var group: [LISTENERS]u64 = undefined;
    group[0] = listener(0, true);
    expect(!lib.isError(group[0]), 12);
    const port = portOf(group[0], Sys.getsockname) orelse 0;
    for (group[1..]) |*fd| {
        fd.* = listener(port, true);
        expect(!lib.isError(fd.*), 13);
    }
    expect(lib.isError(listener(port, false)), 14); // one that does not ask may not join

    // Connections spread over them, by their ends: each accepted once.
    var clients: [CONNECTIONS]u64 = undefined;
    connectMany(port, &clients);
    var taken: [LISTENERS]usize = @splat(0);
    expect(acceptAll(&group, &taken, CONNECTIONS) == CONNECTIONS, 20);
    // (How they are spread is not looked at here: which listener a
    // connection goes to is a keyed hash of its ends, the key and the
    // clients' ports new in every boot, and "every listener got some of
    // 24" then fails one run in 250 by chance, as it did in CI. The spread
    // is tested where the key and the ends can be the same every time:
    // `tests/host/tcp_test.zig` and the kernel case "listeners that share
    // a port: which one a connection goes to".)
    closeAll(&clients);

    // A listener that closes with connections waiting: they go to
    // the others, none is lost, and new ones go to those left.
    // Some must be waiting for the one that closes: with a key new in
    // every boot none of 24 goes to it about one run in 1000, so new
    // ones are made until some do.
    var tries: usize = 0;
    while (true) : (tries += 1) {
        connectMany(port, &clients);
        if (poll(group[0], POLL.IN, 0) & POLL.IN != 0) break;
        expect(tries < 8, 22);
        taken = @splat(0);
        expect(acceptAll(&group, &taken, CONNECTIONS) == CONNECTIONS, 26);
        closeAll(&clients);
    }
    _ = lib.close(group[0]);
    taken = @splat(0);
    expect(acceptAll(group[1..], taken[1..], CONNECTIONS) == CONNECTIONS, 23);
    // Each is still a connection: its peer answers (the accepted ends
    // were closed, so each reads its end).
    var buf: [8]u8 = undefined;
    for (clients) |fd| expect(lib.read(fd, &buf) == 0, 24);
    closeAll(&clients);
    connectMany(port, &clients);
    taken = @splat(0);
    expect(acceptAll(group[1..], taken[1..], CONNECTIONS) == CONNECTIONS, 25);
    // (Nor here: see above.)
    closeAll(&clients);
    closeAll(group[1..]);

    sharedSocket();
    simultaneousConnects();
    lib.exit(0);
}

/// Two processes `connect` one socket (theirs by `fork`) at the same
/// moment, many times: one makes the connection, the other is told it is
/// being made or made (`EALREADY`, `EISCONN`), and there is one
/// connection, never two.
fn simultaneousConnects() void {
    const l = listener(0, false);
    expect(!lib.isError(l), 50);
    const port = portOf(l, Sys.getsockname) orelse 0;
    for (0..20) |_| {
        const s = socket(0);
        expect(!lib.isError(s), 51);
        var go: [2]i32 = undefined;
        expect(lib.syscall(Sys.pipe2, @intFromPtr(&go), 0, 0) == 0, 52);
        var children: [2]u64 = undefined;
        for (&children) |*child| {
            child.* = lib.syscall(Sys.fork, 0, 0, 0);
            if (child.* == 0) {
                var b: [1]u8 = undefined;
                _ = lib.read(@intCast(go[0]), &b);
                const rc = connect(s, LOOPBACK, port);
                lib.exit(if (rc == 0) 0 else if (rc == lib.err(.ALREADY)) 1 else if (rc == lib.err(.ISCONN)) 2 else 3);
            }
        }
        expect(lib.syscall(Sys.write, @intCast(go[1]), @intFromPtr("ab"), 2) == 2, 53);
        var made: usize = 0;
        for (children) |child| {
            const status = wait(child);
            expect(status == 0 or status == 1 << 8 or status == 2 << 8, 54);
            made += @intFromBool(status == 0);
        }
        expect(made == 1, 55);
        // One connection came, and no second.
        expect(poll(l, POLL.IN, 5000) & POLL.IN != 0, 56);
        const c = lib.syscall6(Sys.accept4, l, 0, 0, abi.SOCK.NONBLOCK, 0, 0);
        expect(!lib.isError(c), 57);
        expect(poll(l, POLL.IN, 50) & POLL.IN == 0, 58);
        _ = lib.close(c);
        _ = lib.close(s);
        _ = lib.close(@intCast(go[0]));
        _ = lib.close(@intCast(go[1]));
    }
    _ = lib.close(l);
}

/// A connection shared by three processes: one blocks in `recv`, one in
/// `poll`, the third closes its descriptor; then the peer sends, and
/// both see it; then the peer closes, and the reader sees the end.
fn sharedSocket() void {
    const l = listener(0, false);
    expect(!lib.isError(l), 40);
    const port = portOf(l, Sys.getsockname) orelse 0;
    const peer = socket(0);
    expect(connect(peer, LOOPBACK, port) == 0, 41);
    expect(poll(l, POLL.IN, 5000) & POLL.IN != 0, 42);
    const conn = lib.syscall6(Sys.accept4, l, 0, 0, 0, 0, 0);
    expect(!lib.isError(conn), 43);
    _ = lib.close(l);

    // The reader: two bytes come, one at a time; then the end.
    const reader = lib.syscall(Sys.fork, 0, 0, 0);
    if (reader == 0) {
        _ = lib.close(peer); // (else the peer's end would stay open here, and its end never come)
        var b: [1]u8 = undefined;
        if (recv(conn, &b) != 1 or b[0] != 'a') lib.exit(1);
        // (The second stays a while, for the poller to see whenever it
        // looks after it is woken.)
        const linger: abi.TimeSpec = .{ .sec = 0, .nsec = 300_000_000 };
        _ = lib.syscall(Sys.nanosleep, @intFromPtr(&linger), 0, 0);
        if (recv(conn, &b) != 1 or b[0] != 'b') lib.exit(2);
        if (recv(conn, &b) != 0) lib.exit(3);
        lib.exit(0);
    }
    // The poller: woken when something comes (the second byte is still
    // there once the reader has taken the first).
    const poller = lib.syscall(Sys.fork, 0, 0, 0);
    if (poller == 0) {
        _ = lib.close(peer);
        const r = poll(conn, POLL.IN, 10_000);
        lib.exit(if (r & POLL.IN != 0) 0 else 4);
    }
    // Both have it; this one lets go of it while they wait in it.
    _ = lib.close(conn);
    const pause: abi.TimeSpec = .{ .sec = 0, .nsec = 50_000_000 };
    _ = lib.syscall(Sys.nanosleep, @intFromPtr(&pause), 0, 0);
    expect(lib.syscall(Sys.write, peer, @intFromPtr("ab"), 2) == 2, 44);
    expect(wait(poller) == 0, 45);
    _ = lib.close(peer);
    expect(wait(reader) == 0, 46);
}
