//! `/test/timerfd`: timers read as descriptors, as Linux has them
//! (timerfd_create(2)). What `timerfd_create`, `timerfd_settime` and
//! `timerfd_gettime` refuse and with which error; a timer that is not
//! set is never readable; one set once becomes readable when it is due,
//! is read as an 8-byte count of 1 and is then not set; a repeating one
//! counts the expirations between reads (within what the times taken
//! around the calls allow); relative and absolute times on every clock,
//! an absolute time already past is due at once; `poll`, `select` and
//! `epoll` (level and edge triggered) see it when it is due; a blocking
//! read waits for it; setting it again takes the count away and gives
//! the setting it had; a child made by `fork` and a `dup` share it; the
//! alarm clocks ask for `CAP_WAKE_ALARM`. Exits with 0, or with the
//! number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const err = lib.err;
const TFD = abi.TFD;
const CLOCK = abi.CLOCK;

const MS: u64 = 1_000_000;
const SEC: u64 = 1_000_000_000;

var check_no: u64 = 0;

/// Record check number `check_no + 1`; exit with that number if `ok` is false.
fn expect(ok: bool) void {
    check_no += 1;
    if (!ok) lib.exit(check_no);
}

fn create(clock: u64, flags: u64) u64 {
    return lib.syscall(Sys.timerfd_create, clock, flags, 0);
}

fn spec(value_ns: u64, interval_ns: u64) abi.ITimerSpec {
    return .{
        .value = .{ .sec = @intCast(value_ns / SEC), .nsec = @intCast(value_ns % SEC) },
        .interval = .{ .sec = @intCast(interval_ns / SEC), .nsec = @intCast(interval_ns % SEC) },
    };
}

fn nanos(ts: abi.TimeSpec) u64 {
    return @as(u64, @intCast(ts.sec)) * SEC + @as(u64, @intCast(ts.nsec));
}

fn settime(fd: u64, flags: u64, value_ns: u64, interval_ns: u64) u64 {
    const s = spec(value_ns, interval_ns);
    return lib.syscall6(Sys.timerfd_settime, fd, flags, @intFromPtr(&s), 0, 0, 0);
}

fn gettime(fd: u64) abi.ITimerSpec {
    var s: abi.ITimerSpec = .{};
    if (lib.syscall(Sys.timerfd_gettime, fd, @intFromPtr(&s), 0) != 0) lib.exit(200);
    return s;
}

fn now(clock: u64) u64 {
    var ts: abi.TimeSpec = undefined;
    _ = lib.syscall(Sys.clock_gettime, clock, @intFromPtr(&ts), 0);
    return nanos(ts);
}

fn sleepNs(ns: u64) void {
    const req: abi.TimeSpec = .{ .sec = @intCast(ns / SEC), .nsec = @intCast(ns % SEC) };
    _ = lib.syscall(Sys.nanosleep, @intFromPtr(&req), 0, 0);
}

/// A read of the count: what the call returned, and the count.
fn readCount(fd: u64) struct { rc: u64, n: u64 } {
    var n: u64 = 0;
    const rc = lib.syscall(Sys.read, fd, @intFromPtr(&n), 8);
    return .{ .rc = rc, .n = n };
}

/// What `poll` says of `fd` for reading, waiting up to `ms`.
fn pollIn(fd: u64, ms: i64) i16 {
    var p: abi.PollFd = .{ .fd = @intCast(fd), .events = abi.POLL.IN, .revents = 0 };
    const rc = lib.syscall(Sys.poll, @intFromPtr(&p), 1, @bitCast(ms));
    if (lib.isError(rc)) lib.exit(201);
    return p.revents;
}

fn wait(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

/// The expirations a repeating timer, set between `set0` and `set1` to
/// expire after `value` and every `interval`, can have had when read
/// between `read0` and `read1`: what it says must be within these.
fn countBounds(set0: u64, set1: u64, read0: u64, read1: u64, value: u64, interval: u64) [2]u64 {
    const low = if (read0 >= set1 + value) (read0 - set1 - value) / interval + 1 else 0;
    const high = if (read1 >= set0 + value) (read1 - set0 - value) / interval + 1 else 0;
    return .{ low, high };
}

pub fn main() noreturn {
    // What timerfd_create refuses.
    expect(create(CLOCK.PROCESS_CPUTIME_ID, 0) == err(.INVAL));
    expect(create(CLOCK.MONOTONIC_RAW, 0) == err(.INVAL));
    expect(create(99, 0) == err(.INVAL));
    expect(create(CLOCK.MONOTONIC, 1) == err(.INVAL)); // TFD_TIMER_ABSTIME is no flag of it
    for ([_]u64{ CLOCK.REALTIME, CLOCK.MONOTONIC, CLOCK.BOOTTIME, TFD.CLOCK_REALTIME_ALARM, TFD.CLOCK_BOOTTIME_ALARM }) |c| {
        const fd = create(c, 0);
        expect(!lib.isError(fd)); // user 0 has CAP_WAKE_ALARM
        expect(lib.close(fd) == 0);
    }

    // Its flags, its kind.
    const fd = create(CLOCK.MONOTONIC, TFD.NONBLOCK | TFD.CLOEXEC);
    expect(!lib.isError(fd));
    expect(lib.syscall(Sys.fcntl, fd, 1, 0) == 1); // FD_CLOEXEC
    expect(lib.syscall(Sys.fcntl, fd, 3, 0) == abi.O.RDWR | abi.O.NONBLOCK);
    {
        var st: abi.Stat = .{};
        expect(lib.syscall(Sys.fstat, fd, @intFromPtr(&st), 0) == 0 and st.mode == 0o600);
        var path: [32]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&path, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable;
        var text: [64]u8 = undefined;
        const n = lib.syscall(Sys.readlink, @intFromPtr(p.ptr), @intFromPtr(&text), text.len);
        expect(!lib.isError(n) and std.mem.eql(u8, text[0..n], "anon_inode:[timerfd]"));
    }

    // Not set: nothing to read, nothing left, and a write is no call of it.
    expect(readCount(fd).rc == err(.AGAIN));
    {
        var small: u32 = 0;
        expect(lib.syscall(Sys.read, fd, @intFromPtr(&small), 4) == err(.INVAL));
        var one: u64 = 1;
        expect(lib.syscall(Sys.write, fd, @intFromPtr(&one), 8) == err(.INVAL));
    }
    var s = gettime(fd);
    expect(nanos(s.value) == 0 and nanos(s.interval) == 0);
    expect(pollIn(fd, 0) == 0);

    // What timerfd_settime and timerfd_gettime refuse.
    expect(settime(fd, 4, 1 * SEC, 0) == err(.INVAL)); // an unknown flag
    {
        var bad = spec(0, 0);
        bad.value.nsec = 1_000_000_000;
        expect(lib.syscall6(Sys.timerfd_settime, fd, 0, @intFromPtr(&bad), 0, 0, 0) == err(.INVAL));
        bad = spec(0, 0);
        bad.interval.sec = -1;
        expect(lib.syscall6(Sys.timerfd_settime, fd, 0, @intFromPtr(&bad), 0, 0, 0) == err(.INVAL));
        expect(lib.syscall6(Sys.timerfd_settime, fd, 0, 0, 0, 0, 0) == err(.FAULT));
        expect(lib.syscall6(Sys.timerfd_settime, 999, 0, @intFromPtr(&bad), 0, 0, 0) == err(.INVAL)); // the time first
        const good = spec(SEC, 0);
        expect(lib.syscall6(Sys.timerfd_settime, 999, 0, @intFromPtr(&good), 0, 0, 0) == err(.BADF));
        const ev = lib.syscall(Sys.eventfd2, 0, 0, 0);
        expect(lib.syscall6(Sys.timerfd_settime, ev, 0, @intFromPtr(&good), 0, 0, 0) == err(.INVAL)); // not a timer
        expect(lib.syscall(Sys.timerfd_gettime, ev, @intFromPtr(&s), 0) == err(.INVAL));
        _ = lib.close(ev);
        expect(lib.syscall(Sys.timerfd_gettime, 999, @intFromPtr(&s), 0) == err(.BADF));
        expect(lib.syscall(Sys.timerfd_gettime, fd, 8, 0) == err(.FAULT));
    }

    // Once, relative: readable when due, a count of 1, then not set.
    {
        const t0 = now(CLOCK.MONOTONIC);
        expect(settime(fd, 0, 60 * MS, 0) == 0);
        s = gettime(fd);
        expect(nanos(s.value) > 0 and nanos(s.value) <= 60 * MS and nanos(s.interval) == 0);
        expect(pollIn(fd, 0) == 0); // not yet
        expect(pollIn(fd, 5000) == abi.POLL.IN);
        expect(now(CLOCK.MONOTONIC) - t0 >= 60 * MS); // never early
        const r = readCount(fd);
        expect(r.rc == 8 and r.n == 1);
        expect(readCount(fd).rc == err(.AGAIN));
        s = gettime(fd);
        expect(nanos(s.value) == 0 and nanos(s.interval) == 0);
        expect(pollIn(fd, 0) == 0);
    }

    // Repeating: the expirations between reads are counted.
    {
        const set0 = now(CLOCK.MONOTONIC);
        expect(settime(fd, 0, 30 * MS, 20 * MS) == 0);
        const set1 = now(CLOCK.MONOTONIC);
        sleepNs(150 * MS);
        expect(pollIn(fd, 5000) == abi.POLL.IN);
        const read0 = now(CLOCK.MONOTONIC);
        const r = readCount(fd);
        const read1 = now(CLOCK.MONOTONIC);
        const b = countBounds(set0, set1, read0, read1, 30 * MS, 20 * MS);
        expect(r.rc == 8 and r.n >= @max(b[0], 1) and r.n <= b[1]);
        expect(r.n >= 5); // 150 ms of a timer of 30 ms and 20 ms after
        // The next comes an interval after the last, and gettime says so.
        s = gettime(fd);
        expect(nanos(s.value) > 0 and nanos(s.value) <= 20 * MS and nanos(s.interval) == 20 * MS);
        // A blocking read on: waits for the next.
        const blocking = create(CLOCK.MONOTONIC, 0);
        expect(settime(blocking, 0, 20 * MS, 20 * MS) == 0);
        const r2 = readCount(blocking);
        expect(r2.rc == 8 and r2.n >= 1);
        const r3 = readCount(blocking);
        expect(r3.rc == 8 and r3.n >= 1);
        _ = lib.close(blocking);
        // Set again: the count goes, and the setting it had is given.
        var old: abi.ITimerSpec = .{};
        const ten = spec(10 * SEC, 0);
        sleepNs(30 * MS); // (an expiration not yet read)
        expect(lib.syscall6(Sys.timerfd_settime, fd, 0, @intFromPtr(&ten), @intFromPtr(&old), 0, 0) == 0);
        expect(nanos(old.interval) == 20 * MS and nanos(old.value) <= 20 * MS);
        expect(readCount(fd).rc == err(.AGAIN));
        expect(pollIn(fd, 0) == 0);
        s = gettime(fd);
        expect(nanos(s.value) > 9 * SEC and nanos(s.value) <= 10 * SEC);
        // Stopped: 0 takes it away, and what was set is given.
        const zero = spec(0, 0);
        expect(lib.syscall6(Sys.timerfd_settime, fd, 0, @intFromPtr(&zero), @intFromPtr(&old), 0, 0) == 0);
        expect(nanos(old.value) > 9 * SEC and nanos(old.interval) == 0);
        s = gettime(fd);
        expect(nanos(s.value) == 0);
        // An `EFAULT` for the old setting leaves the new one made.
        const short = spec(40 * MS, 0);
        expect(lib.syscall6(Sys.timerfd_settime, fd, 0, @intFromPtr(&short), 8, 0, 0) == err(.FAULT));
        expect(nanos(gettime(fd).value) > 0);
        expect(settime(fd, 0, 0, 0) == 0);
        sleepNs(80 * MS);
        expect(pollIn(fd, 0) == 0); // stopped before it was due
    }

    // Absolute times, on each clock; one already past is due at once.
    for ([_]u64{ CLOCK.REALTIME, CLOCK.MONOTONIC, CLOCK.BOOTTIME }) |c| {
        const t = create(c, TFD.NONBLOCK);
        expect(!lib.isError(t));
        const start = now(c);
        expect(settime(t, TFD.TIMER_ABSTIME, start + 50 * MS, 0) == 0);
        s = gettime(t);
        expect(nanos(s.value) > 0 and nanos(s.value) <= 50 * MS); // gettime is relative
        expect(pollIn(t, 5000) == abi.POLL.IN);
        expect(now(c) >= start + 50 * MS);
        expect(readCount(t).n == 1);
        // Past: due at once.
        expect(settime(t, TFD.TIMER_ABSTIME, start -| SEC, 0) == 0);
        expect(pollIn(t, 0) == abi.POLL.IN);
        expect(readCount(t).n == 1);
        // Past and repeating: every interval since it counts.
        const set0 = now(c);
        expect(settime(t, TFD.TIMER_ABSTIME, set0 - SEC, 100 * MS) == 0);
        const set1 = now(c);
        const read0 = now(c);
        const r = readCount(t);
        const read1 = now(c);
        // (Each bound with the second the timer was set back.)
        const b = countBounds(set0 - SEC, set1 - SEC, read0, read1, 0, 100 * MS);
        expect(r.rc == 8 and r.n >= b[0] and r.n <= b[1] and r.n >= 10);
        // Relative on the clock.
        expect(settime(t, 0, 20 * MS, 0) == 0);
        expect(pollIn(t, 5000) == abi.POLL.IN);
        expect(readCount(t).n == 1);
        expect(lib.close(t) == 0);
    }
    // Cancel-on-set is taken (the real-time clock is never set here).
    {
        const t = create(CLOCK.REALTIME, TFD.NONBLOCK);
        expect(settime(t, TFD.TIMER_ABSTIME | TFD.TIMER_CANCEL_ON_SET, now(CLOCK.REALTIME) + 20 * MS, 0) == 0);
        expect(pollIn(t, 5000) == abi.POLL.IN);
        expect(readCount(t).n == 1);
        _ = lib.close(t);
    }

    // epoll: level triggered, then edge triggered; select too.
    {
        const ep = lib.syscall(Sys.epoll_create1, 0, 0, 0);
        expect(!lib.isError(ep));
        var ev: abi.EpollEvent = .{ .events = abi.EPOLL.IN, .data = 0x1234 };
        expect(lib.syscall6(Sys.epoll_ctl, ep, abi.EPOLL.CTL_ADD, fd, @intFromPtr(&ev), 0, 0) == 0);
        var out: [4]abi.EpollEvent = undefined;
        expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&out), 4, 0, 0, 0) == 0);
        expect(settime(fd, 0, 40 * MS, 0) == 0);
        expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&out), 4, 5000, 0, 0) == 1);
        expect(out[0].events == abi.EPOLL.IN and out[0].data == 0x1234);
        // Level triggered: still there until read.
        expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&out), 4, 0, 0, 0) == 1);
        expect(readCount(fd).n == 1);
        expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&out), 4, 0, 0, 0) == 0);
        // Edge triggered and repeating: each expiration an edge.
        ev = .{ .events = abi.EPOLL.IN | abi.EPOLL.ET, .data = 7 };
        expect(lib.syscall6(Sys.epoll_ctl, ep, abi.EPOLL.CTL_MOD, fd, @intFromPtr(&ev), 0, 0) == 0);
        expect(settime(fd, 0, 30 * MS, 30 * MS) == 0);
        expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&out), 4, 5000, 0, 0) == 1);
        expect(out[0].data == 7);
        expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&out), 4, 0, 0, 0) == 0); // reported once
        expect(readCount(fd).n >= 1);
        expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&out), 4, 5000, 0, 0) == 1); // the next
        expect(readCount(fd).n >= 1);
        expect(settime(fd, 0, 0, 0) == 0);
        _ = lib.close(ep);
        // select.
        expect(settime(fd, 0, 30 * MS, 0) == 0);
        var set: [16]u64 = @splat(0);
        set[fd / 64] |= @as(u64, 1) << @intCast(fd % 64);
        const tv = abi.TimeVal{ .sec = 5, .usec = 0 };
        expect(lib.syscall6(Sys.select, fd + 1, @intFromPtr(&set), 0, 0, @intFromPtr(&tv), 0) == 1);
        expect(set[fd / 64] & (@as(u64, 1) << @intCast(fd % 64)) != 0);
        expect(readCount(fd).n == 1);
    }

    // fork and dup share the timer: what one reads, the other does not.
    {
        const blocking = create(CLOCK.MONOTONIC, 0);
        const copy = lib.syscall(Sys.dup, blocking, 0, 0);
        expect(!lib.isError(copy));
        expect(settime(blocking, 0, 30 * MS, 0) == 0);
        const child = lib.syscall(Sys.fork, 0, 0, 0);
        if (child == 0) {
            // The child's read waits for it and takes it.
            const r = readCount(copy);
            lib.exit(if (r.rc == 8 and r.n == 1) 0 else 1);
        }
        expect(wait(child) == 0);
        expect(lib.syscall(Sys.fcntl, copy, 4, abi.O.NONBLOCK) == 0); // the open file's flag, for both
        expect(readCount(blocking).rc == err(.AGAIN)); // taken by the child
        // Set through one, read through the other.
        expect(settime(copy, 0, 20 * MS, 0) == 0);
        expect(pollIn(blocking, 5000) == abi.POLL.IN);
        expect(readCount(blocking).n == 1);
        _ = lib.close(copy);
        _ = lib.close(blocking);
    }

    // The alarm clocks ask for CAP_WAKE_ALARM.
    {
        const child = lib.syscall(Sys.fork, 0, 0, 0);
        if (child == 0) {
            if (lib.syscall(Sys.setresuid, 1000, 1000, 1000) != 0) lib.exit(1);
            if (create(TFD.CLOCK_REALTIME_ALARM, 0) != err(.PERM)) lib.exit(2);
            if (create(TFD.CLOCK_BOOTTIME_ALARM, 0) != err(.PERM)) lib.exit(3);
            const t = create(CLOCK.REALTIME, 0);
            lib.exit(if (lib.isError(t)) 4 else 0);
        }
        expect(wait(child) == 0);
    }

    // A timer closed while set: gone, with nothing left behind (the
    // kernel case counts the memory).
    {
        const t = create(CLOCK.MONOTONIC, 0);
        expect(settime(t, 0, 10 * MS, 10 * MS) == 0);
        expect(lib.close(t) == 0);
        const u = create(CLOCK.MONOTONIC, 0);
        expect(settime(u, 0, 5 * SEC, 0) == 0);
        expect(lib.close(u) == 0);
    }

    expect(lib.close(fd) == 0);
    lib.exit(0);
}
