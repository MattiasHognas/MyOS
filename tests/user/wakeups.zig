//! `/test/wakeups`: who is woken, counted from ring 3.
//!
//! - `EPOLLEXCLUSIVE`: four worker processes, each blocked in
//!   `epoll_wait` on an instance of its own that watches one TCP listener
//!   exclusively. A connection wakes one of them (the woken one counts
//!   itself; the others stay asleep, and are not counted). The woken one
//!   is slow (it holds the connection and does not wait again): the next
//!   connection wakes another, which accepts both. A woken worker that
//!   ends without accepting: its connection is not lost (MyOS passes the
//!   wake on at once; Linux leaves it for the next connection, which the
//!   program then makes: `./test-wakeups.elf linux` there).
//! - The wait lists: processes blocked in `poll` and in `epoll_wait`, each
//!   on a pipe of its own; one pipe is written to; only its waiter runs.
//!   That the others did not is read from the kernel: the times each was
//!   given a CPU (`/proc/<pid>/schedstat`, Linux's too) do not move.
//!
//! "Not woken" is never decided by a short sleep alone: a correct kernel
//! never counts more, however long it is waited; the waits (300 ms) are
//! only how long a wrong one is given to show itself. Every wait for
//! something that is to happen ends as soon as it has.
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
const EPOLL = abi.EPOLL;

const WORKERS = 4;

/// The children made so far: ended with the program, which they would
/// outlive when a check fails (waiting for ever, holding the listener).
var children: [16]u64 = undefined;
var child_count: usize = 0;

fn expect(ok: bool, check: u64) void {
    if (ok) return;
    for (children[0..child_count]) |pid| {
        _ = lib.syscall(Sys.kill, pid, abi.SIGKILL, 0);
        _ = reap(pid);
    }
    lib.exit(check);
}

fn made(pid: u64) void {
    children[child_count] = pid;
    child_count += 1;
}

/// What the parent and the workers share (a shared mapping).
const Shared = extern struct {
    /// Returns from `epoll_wait`, all workers together and each.
    returns: u32,
    per: [WORKERS]u32,
    /// Connections the workers accepted.
    accepted: u32,
    /// Workers set up and about to wait.
    started: u32,
    /// 0: a woken worker holds what woke it; 1: it accepts all there is.
    mode: u32,
    /// Per worker, while it holds: 0 hold on, 1 wait again, 2 end.
    hold: [WORKERS]u32,
};

var shared: *Shared = undefined;

fn atomic(p: *u32) *std.atomic.Value(u32) {
    return @ptrCast(p);
}

fn futexWait(word: *u32, seen: u32, ms: u64) void {
    const ts: abi.TimeSpec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    _ = lib.syscall6(Sys.futex, @intFromPtr(word), abi.FUTEX.WAIT, seen, @intFromPtr(&ts), 0, 0);
}

fn futexWake(word: *u32) void {
    _ = lib.syscall6(Sys.futex, @intFromPtr(word), abi.FUTEX.WAKE, 1000, 0, 0, 0);
}

/// Until `word` is at least `want`, for up to `ms`; what it is then.
fn until(word: *u32, want: u32, ms: u64) u32 {
    const began = nowMs();
    while (true) {
        const v = atomic(word).load(.acquire);
        if (v >= want or nowMs() - began >= ms) return v;
        futexWait(word, v, 50);
    }
}

fn nowMs() u64 {
    var ts: abi.TimeSpec = undefined;
    _ = lib.syscall(Sys.clock_gettime, abi.CLOCK.MONOTONIC, @intFromPtr(&ts), 0);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

/// How long nothing more must happen for "nobody else was woken": many
/// times what a wake-up takes (microseconds), and a few ticks of the
/// emulated scenarios. (300 ms, five times a run and four runs a case,
/// were six seconds of every scenario.)
const QUIET_MS = 60;

fn sleepMs(ms: u64) void {
    const ts: abi.TimeSpec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
}

fn ctl(ep: u64, op: u64, fd: u64, mask: u32, data: u64) u64 {
    const ev: abi.EpollEvent = .{ .events = mask, .data = data };
    return lib.syscall6(Sys.epoll_ctl, ep, op, fd, @intFromPtr(&ev), 0, 0);
}

/// The state letter of `/proc/<pid>/stat` (after the name in brackets).
fn state(pid: u64) u8 {
    var buf: [256]u8 = undefined;
    const text = procFile(pid, "stat", &buf) orelse return '?';
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return '?';
    return if (close + 2 < text.len) text[close + 2] else '?';
}

/// How many times `pid` was given a CPU: the third number of
/// `/proc/<pid>/schedstat`.
fn slices(pid: u64) ?u64 {
    var buf: [128]u8 = undefined;
    const text = procFile(pid, "schedstat", &buf) orelse return null;
    var it = std.mem.tokenizeAny(u8, text, " \n");
    _ = it.next();
    _ = it.next();
    return std.fmt.parseInt(u64, it.next() orelse return null, 10) catch null;
}

fn procFile(pid: u64, name: []const u8, buf: []u8) ?[]const u8 {
    var path_buf: [64]u8 = undefined;
    const text = std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "/proc/{d}/{s}", .{ pid, name }) catch return null;
    path_buf[text.len] = 0;
    const fd = lib.open(@ptrCast(&path_buf));
    if (lib.isError(fd)) return null;
    defer _ = lib.close(fd);
    const n = lib.read(fd, buf);
    if (lib.isError(n)) return null;
    return buf[0..n];
}

/// Until `pid` sleeps (in the kernel, waiting), for up to 10 s.
fn asleep(pid: u64) bool {
    var tries: usize = 0;
    while (tries < 1000) : (tries += 1) {
        if (state(pid) == 'S') return true;
        sleepMs(10);
    }
    return false;
}

fn reap(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

pub fn main() noreturn {
    const args = lib.argv();
    const on_linux = args.len > 1 and std.mem.eql(u8, std.mem.span(args[1]), "linux");
    const map = lib.syscall6(Sys.mmap, 0, 4096, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.SHARED | abi.MAP.ANONYMOUS, ~@as(u64, 0), 0);
    expect(!lib.isError(map), 1);
    shared = @ptrFromInt(map);
    exclusive(on_linux);
    waitLists();
    lib.exit(0);
}

// ---------------------------------------------------------------------------
// EPOLLEXCLUSIVE

fn sockaddr(port: u16) abi.SockaddrIn {
    var a: abi.SockaddrIn = .{ .addr = .{ 127, 0, 0, 1 } };
    std.mem.writeInt(u16, &a.port, port, .big);
    return a;
}

/// A connection to `port`, made (the handshake done) when this returns.
fn connectTo(port: u16) u64 {
    const fd = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.STREAM, 0);
    const a = sockaddr(port);
    expect(lib.syscall(Sys.connect, fd, @intFromPtr(&a), @sizeOf(abi.SockaddrIn)) == 0, 2);
    return fd;
}

/// A worker: its own instance, the listener in it exclusively; counts
/// each return, then holds or accepts as `mode` says.
fn worker(i: usize, listener: u64) noreturn {
    const ep = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    if (ctl(ep, EPOLL.CTL_ADD, listener, EPOLL.IN | EPOLL.EXCLUSIVE, i) != 0) lib.exit(100);
    _ = atomic(&shared.started).fetchAdd(1, .acq_rel);
    futexWake(&shared.started);
    var events: [1]abi.EpollEvent = undefined;
    while (true) {
        if (lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&events), 1, @bitCast(@as(i64, -1)), 0, 0) != 1) continue;
        _ = atomic(&shared.per[i]).fetchAdd(1, .acq_rel);
        _ = atomic(&shared.returns).fetchAdd(1, .acq_rel);
        futexWake(&shared.returns);
        if (atomic(&shared.mode).load(.acquire) == 0) {
            // Slow: holds what woke it, not waiting again, until told.
            while (true) {
                const h = atomic(&shared.hold[i]).load(.acquire);
                if (h == 2) lib.exit(0); // ends without accepting
                if (h == 1) break;
                futexWait(&shared.hold[i], h, 1000);
            }
            atomic(&shared.hold[i]).store(0, .release);
            continue;
        }
        while (true) {
            const c = lib.syscall6(Sys.accept4, listener, 0, 0, abi.SOCK.NONBLOCK, 0, 0);
            if (lib.isError(c)) break;
            _ = lib.close(c);
            _ = atomic(&shared.accepted).fetchAdd(1, .acq_rel);
            futexWake(&shared.accepted);
        }
    }
}

/// The one worker that has returned since the counts `before`; null if
/// none did, or more than one.
fn lastWoken(before: [WORKERS]u32) ?usize {
    var found: ?usize = null;
    for (0..WORKERS) |i| {
        if (atomic(&shared.per[i]).load(.acquire) != before[i]) {
            if (found != null) return null; // two: not one
            found = i;
        }
    }
    return found;
}

fn counts() [WORKERS]u32 {
    var c: [WORKERS]u32 = undefined;
    for (&c, 0..) |*one, i| one.* = atomic(&shared.per[i]).load(.acquire);
    return c;
}

fn exclusive(on_linux: bool) void {
    const listener = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.STREAM | abi.SOCK.NONBLOCK, 0);
    const any = sockaddr(0);
    expect(lib.syscall(Sys.bind, listener, @intFromPtr(&any), @sizeOf(abi.SockaddrIn)) == 0, 3);
    expect(lib.syscall(Sys.listen, listener, 16, 0) == 0, 4);
    var a: abi.SockaddrIn = .{};
    var len: u32 = @sizeOf(abi.SockaddrIn);
    _ = lib.syscall(Sys.getsockname, listener, @intFromPtr(&a), @intFromPtr(&len));
    const port = std.mem.readInt(u16, &a.port, .big);

    var pids: [WORKERS]u64 = undefined;
    for (&pids, 0..) |*pid, i| {
        pid.* = lib.syscall(Sys.fork, 0, 0, 0);
        if (pid.* == 0) worker(i, listener);
        expect(!lib.isError(pid.*), 5);
        made(pid.*);
    }
    // All set up, and all asleep in `epoll_wait`: from here on only a
    // wake brings one back.
    expect(until(&shared.started, WORKERS, 10_000) == WORKERS, 6);
    for (pids) |pid| expect(asleep(pid), 7);

    // One connection: one woken, the others not.
    var clients: [4]u64 = undefined;
    var before = counts();
    clients[0] = connectTo(port);
    expect(until(&shared.returns, 1, 10_000) >= 1, 10);
    sleepMs(QUIET_MS);
    expect(atomic(&shared.returns).load(.acquire) == 1, 11);
    const first = lastWoken(before) orelse return expect(false, 12);

    // It is slow (holds it, waits no more): the next connection wakes
    // another, which accepts both.
    atomic(&shared.mode).store(1, .release);
    before = counts();
    clients[1] = connectTo(port);
    expect(until(&shared.accepted, 2, 10_000) == 2, 13);
    sleepMs(QUIET_MS);
    expect(atomic(&shared.returns).load(.acquire) == 2 and atomic(&shared.accepted).load(.acquire) == 2, 14);
    const second = lastWoken(before) orelse return expect(false, 15);
    expect(second != first, 16);

    // One woken that ends without accepting: the connection is still
    // taken by another.
    atomic(&shared.mode).store(0, .release);
    before = counts();
    clients[2] = connectTo(port);
    expect(until(&shared.returns, 3, 10_000) == 3, 17);
    sleepMs(QUIET_MS);
    expect(atomic(&shared.returns).load(.acquire) == 3, 18);
    const third = lastWoken(before) orelse return expect(false, 19);
    expect(third != first, 20); // (`first` holds still)
    atomic(&shared.mode).store(1, .release);
    atomic(&shared.hold[third]).store(2, .release);
    futexWake(&shared.hold[third]);
    expect(reap(pids[third]) == 0, 21);
    if (!on_linux) {
        // Passed on as it went: taken at once.
        expect(until(&shared.accepted, 3, 10_000) == 3, 22);
    }
    clients[3] = connectTo(port);
    expect(until(&shared.accepted, 4, 10_000) == 4, 23);

    // The one that held all this time waits again: nothing for it.
    atomic(&shared.hold[first]).store(1, .release);
    futexWake(&shared.hold[first]);
    sleepMs(QUIET_MS);
    expect(atomic(&shared.accepted).load(.acquire) == 4, 24);
    for (pids, 0..) |pid, i| {
        if (i == third) continue;
        _ = lib.syscall(Sys.kill, pid, abi.SIGKILL, 0);
        _ = reap(pid);
    }
    child_count = 0;
    for (clients) |c| _ = lib.close(c);
    _ = lib.close(listener);
}

// ---------------------------------------------------------------------------
// The wait lists

/// Wait on `fd` for ever: with `poll` (`how` 0) or an epoll instance (1);
/// then read what came and end.
fn waiter(fd: u64, how: usize) noreturn {
    if (how == 0) {
        var pf: abi.PollFd = .{ .fd = @intCast(fd), .events = abi.POLL.IN, .revents = 0 };
        if (lib.syscall(Sys.poll, @intFromPtr(&pf), 1, @bitCast(@as(i64, -1))) != 1) lib.exit(101);
    } else {
        const ep = lib.syscall(Sys.epoll_create1, 0, 0, 0);
        if (ctl(ep, EPOLL.CTL_ADD, fd, EPOLL.IN, 0) != 0) lib.exit(102);
        var events: [1]abi.EpollEvent = undefined;
        if (lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&events), 1, @bitCast(@as(i64, -1)), 0, 0) != 1) lib.exit(103);
    }
    var buf: [8]u8 = undefined;
    lib.exit(if (lib.read(fd, &buf) == 1) 0 else 104);
}

fn waitLists() void {
    const N = 4;
    var pipes: [N][2]i32 = undefined;
    var pids: [N]u64 = undefined;
    for (&pipes, &pids, 0..) |*p, *pid, i| {
        expect(lib.syscall(Sys.pipe2, @intFromPtr(p), 0, 0) == 0, 40);
        pid.* = lib.syscall(Sys.fork, 0, 0, 0);
        if (pid.* == 0) waiter(@intCast(p[0]), i % 2);
        expect(!lib.isError(pid.*), 39);
        made(pid.*);
    }
    for (pids) |pid| expect(asleep(pid), 41);
    // Each pipe in turn: its waiter runs and ends; the others, still
    // waiting, were given no CPU.
    for (0..N) |k| {
        var seen: [N]u64 = undefined;
        for (pids[k..], k..) |pid, i| seen[i] = slices(pid) orelse return expect(false, 42);
        expect(lib.syscall(Sys.write, @intCast(pipes[k][1]), @intFromPtr("x"), 1) == 1, 43);
        expect(reap(pids[k]) == 0, 44);
        sleepMs(QUIET_MS);
        for (pids[k + 1 ..], k + 1..) |pid, i| {
            expect(state(pid) == 'S', 45);
            expect((slices(pid) orelse 0) == seen[i], 46);
        }
    }
    for (pipes) |p| {
        _ = lib.close(@intCast(p[0]));
        _ = lib.close(@intCast(p[1]));
    }
}
