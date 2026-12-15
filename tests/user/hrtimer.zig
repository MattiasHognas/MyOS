//! `/test/hrtimer`: timers that end at their time, not at the next tick,
//! as a program sees them: the timer slack (`PR_SET_TIMERSLACK`, 50 µs
//! by default, as Linux's); sleeps of 200 µs, 1 ms, 3 ms and 15 ms, which
//! are never shorter than asked, end within a bound of it, and give the
//! CPU away meanwhile (a sleep that spun would use it); a `poll` and an
//! `epoll_wait` of 1 ms and a futex wait of 1 ms that time out; a timerfd
//! every 2 ms read for 100 ms, each read waiting for about one expiration,
//! with the right number counted in all; `setitimer(ITIMER_REAL)` at 1 ms,
//! once and repeating, and `alarm`'s seconds left rounded as Linux rounds
//! them; sleeps of many processes on several CPUs, each due 2 ms after the
//! one before, ending in order; and a timer cancelled before its time
//! costing its CPU no interrupt (`/proc/interrupts`, the CPU's timer
//! interrupts).
//!
//! The figures (the median and the worst lateness of each sleep, in
//! microseconds) are printed. The bounds on lateness are generous, and
//! checked under KVM only: under the emulator (TCG) a virtual CPU is
//! held up for any time, so there only what the kernel did is checked
//! (never early, the count of expirations, no interrupt for a timer
//! cancelled).
//!
//! Exits with 0 if every check passes, otherwise with the number of the
//! first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const err = lib.err;

const US: u64 = 1_000;
const MS: u64 = 1_000_000;
const SIGALRM = 14;
const SA_SIGINFO = 0x4;
const SA_RESTORER = 0x0400_0000;
const PR_SET_TIMERSLACK = 29;
const PR_GET_TIMERSLACK = 30;
const FUTEX_WAIT_PRIVATE = 128;
const EPOLL_CTL_ADD = 1;
const MAP_SHARED = 0x01;
const MAP_ANONYMOUS = 0x20;

comptime {
    asm (
        \\.section .text
        \\.global hrtimer_restorer
        \\hrtimer_restorer:
        \\  mov $15, %eax
        \\  syscall
        \\  ud2
    );
}
extern fn hrtimer_restorer() callconv(.c) void;

/// Exit with `n`, the number of the check, if `ok` is false.
fn check(n: u64, ok: bool) void {
    if (!ok) lib.exit(n);
}

/// Under KVM (CPUID's hypervisor leaf says so), where a bound on how late
/// a timer ends is checked.
fn underKvm() bool {
    var a: u32 = 1;
    var b: u32 = undefined;
    var c: u32 = 0;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [a] "+{eax}" (a),
          [b] "={ebx}" (b),
          [c] "+{ecx}" (c),
          [d] "={edx}" (d),
    );
    if (c & (1 << 31) == 0) return false;
    a = 0x4000_0000;
    c = 0;
    asm volatile ("cpuid"
        : [a] "+{eax}" (a),
          [b] "={ebx}" (b),
          [c] "+{ecx}" (c),
          [d] "={edx}" (d),
    );
    return b == 0x4b4d_564b and c == 0x564b_4d56 and d == 0x4d; // "KVMKVMKVM\0\0\0"
}

fn clockNs(id: u64) u64 {
    var ts: abi.TimeSpec = undefined;
    _ = lib.syscall6(Sys.clock_gettime, id, @intFromPtr(&ts), 0, 0, 0, 0);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn monoNs() u64 {
    return clockNs(abi.CLOCK.MONOTONIC);
}

fn timeSpec(ns: u64) abi.TimeSpec {
    return .{ .sec = @intCast(ns / 1_000_000_000), .nsec = @intCast(ns % 1_000_000_000) };
}

/// `clock_nanosleep` on the monotonic clock, for `ns` or (`absolute`)
/// until it reads `ns`.
fn sleepNs(ns: u64, absolute: bool) u64 {
    const ts = timeSpec(ns);
    return lib.syscall6(Sys.clock_nanosleep, abi.CLOCK.MONOTONIC, @intFromBool(absolute), @intFromPtr(&ts), 0, 0, 0);
}

/// The median and the largest of `v` (sorted in place).
fn medianMax(v: []u64) struct { median: u64, max: u64 } {
    std.mem.sort(u64, v, {}, std.sort.asc(u64));
    return .{ .median = v[v.len / 2], .max = v[v.len - 1] };
}

/// How late a wait of `asked` may end, in the median, under KVM: far
/// more than Linux's 50 µs and some, far less than the tick (10 ms) a
/// kernel that ended waits at its tick would be late by.
const LATE_MEDIAN_MOST: u64 = 2 * MS;

var kvm = false;

pub fn main() noreturn {
    kvm = underKvm();
    lib.print("hrtimer: under {s}\n", .{if (kvm) "KVM" else "the emulator"});
    slack();
    sleeps();
    timeouts();
    timerfdEvery2ms();
    realTimer();
    inOrderOnCpus();
    cancelledCostsNothing();
    lib.exit(0);
}

/// `PR_SET_TIMERSLACK` and `PR_GET_TIMERSLACK`: 50 µs at first; set and
/// read back; 0 sets the default again.
fn slack() void {
    check(1, lib.syscall6(Sys.prctl, PR_GET_TIMERSLACK, 0, 0, 0, 0, 0) == 50_000);
    check(2, lib.syscall6(Sys.prctl, PR_SET_TIMERSLACK, 200_000, 0, 0, 0, 0) == 0);
    check(3, lib.syscall6(Sys.prctl, PR_GET_TIMERSLACK, 0, 0, 0, 0, 0) == 200_000);
    check(4, lib.syscall6(Sys.prctl, PR_SET_TIMERSLACK, 0, 0, 0, 0, 0) == 0);
    check(5, lib.syscall6(Sys.prctl, PR_GET_TIMERSLACK, 0, 0, 0, 0, 0) == 50_000);
}

/// Sleeps of 200 µs, 1 ms, 3 ms and 15 ms, 20 of each: none shorter than
/// asked, and under KVM late by at most `LATE_MEDIAN_MOST` in the median;
/// and, from 1 ms up, the thread had less than half the CPU meanwhile (a
/// sleep that gave the CPU away with `yield` until its time spun on it).
/// Checks 6 to 10 for the first, 11 to 15 for the second, and so on.
fn sleeps() void {
    const asked = [_]u64{ 200 * US, 1 * MS, 3 * MS, 15 * MS };
    for (asked, 0..) |ns, i| {
        const base: u64 = 6 + 5 * i;
        var late: [20]u64 = undefined;
        const cpu_before = clockNs(abi.CLOCK.THREAD_CPUTIME_ID);
        var slept: u64 = 0;
        for (&late) |*l| {
            const t0 = monoNs();
            check(base, sleepNs(ns, false) == 0);
            const took = monoNs() - t0;
            check(base + 1, took >= ns); // never shorter
            l.* = took - ns;
            slept += took;
        }
        const cpu_used = clockNs(abi.CLOCK.THREAD_CPUTIME_ID) - cpu_before;
        const m = medianMax(&late);
        lib.print("hrtimer: sleep of {d} us: late by {d} us in the median, {d} us at most; {d} us of CPU in {d} us\n", .{ ns / US, m.median / US, m.max / US, cpu_used / US, slept / US });
        check(base + 2, !kvm or m.median <= LATE_MEDIAN_MOST);
        // Not spent spinning: a sleep is the CPU given away. (Not for the
        // shortest, whose own system calls take a good part of it under
        // the emulator.)
        check(base + 3, ns < MS or cpu_used < slept / 2);
        check(base + 4, m.max < 10_000 * MS); // ended at all, sensibly
    }
}

/// A `poll` with nothing to wait for but its time, an `epoll_wait` on an
/// instance with nothing in it and a futex wait on a word nobody changes,
/// each 1 ms, 20 times: they time out, never early, and under KVM late
/// by at most `LATE_MEDIAN_MOST` in the median. Checks 29 to 31 for
/// `poll`, 32 to 34 for `epoll_wait`, 35 to 37 for the futex.
fn timeouts() void {
    var pipe: [2]i32 = undefined;
    check(26, lib.syscall(Sys.pipe2, @intFromPtr(&pipe), 0, 0) == 0);
    const ep = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    check(27, !lib.isError(ep));
    var ev: abi.EpollEvent = .{ .events = 1, .data = 0 }; // EPOLLIN, never ready: nobody writes
    check(28, lib.syscall6(Sys.epoll_ctl, ep, EPOLL_CTL_ADD, @intCast(pipe[0]), @intFromPtr(&ev), 0, 0) == 0);
    var word: u32 = 7;
    const names = [_][]const u8{ "poll", "epoll_wait", "futex" };
    for (0..3) |which| {
        const base: u64 = 29 + 3 * which;
        var late: [20]u64 = undefined;
        for (&late) |*l| {
            const t0 = monoNs();
            const rc = switch (which) {
                0 => blk: {
                    var pfd: abi.PollFd = .{ .fd = pipe[0], .events = 1, .revents = 0 };
                    break :blk lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, 1);
                },
                1 => blk: {
                    var out: [1]abi.EpollEvent = undefined;
                    break :blk lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&out), 1, 1, 0, 0);
                },
                else => blk: {
                    const ts = timeSpec(MS);
                    break :blk lib.syscall6(Sys.futex, @intFromPtr(&word), FUTEX_WAIT_PRIVATE, 7, @intFromPtr(&ts), 0, 0);
                },
            };
            const took = monoNs() - t0;
            check(base, rc == (if (which == 2) err(.TIMEDOUT) else 0)); // timed out
            check(base + 1, took >= MS); // not before its time
            l.* = took - MS;
        }
        const m = medianMax(&late);
        lib.print("hrtimer: {s} of 1 ms: late by {d} us in the median, {d} us at most\n", .{ names[which], m.median / US, m.max / US });
        check(base + 2, !kvm or m.median <= LATE_MEDIAN_MOST);
    }
    _ = lib.close(ep);
    _ = lib.close(@intCast(pipe[0]));
    _ = lib.close(@intCast(pipe[1]));
}

/// A timerfd every 2 ms, read for 100 ms: each read waits for the next
/// expiration (about one a read: under KVM at least 25 reads), and the
/// expirations counted in all are those the clock says have come.
fn timerfdEvery2ms() void {
    const fd = lib.syscall(Sys.timerfd_create, abi.CLOCK.MONOTONIC, 0, 0);
    check(38, !lib.isError(fd));
    const every = 2 * MS;
    const spec: abi.ITimerSpec = .{ .interval = timeSpec(every), .value = timeSpec(every) };
    const set_at = monoNs();
    check(39, lib.syscall6(Sys.timerfd_settime, fd, 0, @intFromPtr(&spec), 0, 0, 0) == 0);
    const set_done = monoNs();
    var reads: u64 = 0;
    var total: u64 = 0;
    var last_asked = set_done;
    while (monoNs() - set_at < 100 * MS) {
        var n: u64 = 0;
        last_asked = monoNs();
        check(40, lib.read(fd, std.mem.asBytes(&n)) == 8);
        reads += 1;
        total += n;
    }
    const elapsed = monoNs() - set_at;
    _ = lib.close(fd);
    lib.print("hrtimer: timerfd every 2 ms: {d} expirations in {d} reads over {d} us\n", .{ total, reads, elapsed / US });
    // No more than had come by the clock when the last read was done, and
    // no fewer than had come before it was asked for (the timer was set
    // between `set_at` and `set_done`).
    check(41, total <= elapsed / every and total >= (last_asked -| set_done) / every);
    check(42, !kvm or reads >= 25); // a read waits for about one, not a tick's five
}

/// How many `SIGALRM`s the handler has taken.
var alarms: u64 = 0;

fn onAlarm(sig: i32, info: *const anyopaque, ctx: *const anyopaque) callconv(.c) void {
    _ = sig;
    _ = info;
    _ = ctx;
    @atomicStore(u64, &alarms, @atomicLoad(u64, &alarms, .monotonic) + 1, .monotonic);
}

fn alarmsTaken() u64 {
    return @atomicLoad(u64, &alarms, .monotonic);
}

/// `setitimer(ITIMER_REAL)` at 1 ms: once, never early and under KVM late
/// by at most `LATE_MEDIAN_MOST` in the median of 10; then every 1 ms
/// for 50 ms, the signals counted (some run together: under KVM at least
/// 25). And `alarm`'s seconds left, rounded to the nearest as Linux's:
/// 9 for an alarm of 9 just set.
fn realTimer() void {
    const act = abi.SigAction{
        .handler = @intFromPtr(&onAlarm),
        .flags = SA_SIGINFO | SA_RESTORER,
        .restorer = @intFromPtr(&hrtimer_restorer),
        .mask = 0,
    };
    check(43, lib.syscall6(Sys.rt_sigaction, SIGALRM, @intFromPtr(&act), 0, abi.SIGSET_SIZE, 0, 0) == 0);
    var late: [10]u64 = undefined;
    for (&late) |*l| {
        const before = alarmsTaken();
        const nv: abi.ITimerVal = .{ .value = .{ .sec = 0, .usec = 1000 } };
        const t0 = monoNs();
        check(44, lib.syscall6(Sys.setitimer, 0, @intFromPtr(&nv), 0, 0, 0, 0) == 0);
        // Until the signal has come (a sleep it cuts short).
        while (alarmsTaken() == before) _ = sleepNs(1_000 * MS, false);
        const took = monoNs() - t0;
        check(45, took >= MS); // not before its time
        l.* = took - MS;
    }
    const m = medianMax(&late);
    lib.print("hrtimer: setitimer of 1 ms: late by {d} us in the median, {d} us at most\n", .{ m.median / US, m.max / US });
    check(46, !kvm or m.median <= LATE_MEDIAN_MOST);

    // Every 1 ms for 50 ms.
    const before = alarmsTaken();
    const every: abi.ITimerVal = .{ .value = .{ .sec = 0, .usec = 1000 }, .interval = .{ .sec = 0, .usec = 1000 } };
    const t0 = monoNs();
    check(47, lib.syscall6(Sys.setitimer, 0, @intFromPtr(&every), 0, 0, 0, 0) == 0);
    while (monoNs() - t0 < 50 * MS) _ = sleepNs(1_000 * MS, false);
    const off: abi.ITimerVal = .{};
    check(48, lib.syscall6(Sys.setitimer, 0, @intFromPtr(&off), 0, 0, 0, 0) == 0);
    const took = monoNs() - t0;
    const got = alarmsTaken() - before;
    lib.print("hrtimer: setitimer every 1 ms: {d} signals in {d} us\n", .{ got, took / US });
    check(49, got >= 1 and got <= took / MS + 1);
    check(50, !kvm or got >= 25);

    check(51, lib.syscall(Sys.alarm, 9, 0, 0) == 0);
    check(52, lib.syscall(Sys.alarm, 0, 0, 0) == 9); // 8.99... s left: 9
}

/// Eight processes, each kept to a CPU of its own in turn, sleep until
/// times 2 ms apart (`clock_nanosleep` with `TIMER_ABSTIME`) and note
/// when they woke, in memory they share: each after its time, and under
/// KVM in the order of their times (in the best of three rounds: a host
/// may hold one CPU up for longer than 2 ms now and then).
fn inOrderOnCpus() void {
    const N = 8;
    var mask: [16]u64 = @splat(0);
    const got = lib.syscall(Sys.sched_getaffinity, 0, @sizeOf(@TypeOf(mask)), @intFromPtr(&mask));
    check(53, !lib.isError(got));
    var cpus: [64]u32 = undefined;
    var ncpu: usize = 0;
    for (0..64) |i| {
        if (mask[0] & (@as(u64, 1) << @intCast(i)) != 0) {
            cpus[ncpu] = @intCast(i);
            ncpu += 1;
        }
    }
    check(54, ncpu >= 1);
    const page = lib.syscall6(Sys.mmap, 0, 4096, 3, MAP_SHARED | MAP_ANONYMOUS, ~@as(u64, 0), 0);
    check(55, !lib.isError(page));
    const woke: *[N]u64 = @ptrFromInt(page);
    var in_order = false;
    for (0..3) |_| {
        woke.* = @splat(0);
        const start = monoNs() + 50 * MS;
        for (0..N) |j| {
            const child = lib.syscall(Sys.fork, 0, 0, 0);
            if (child == 0) {
                var own: [16]u64 = @splat(0);
                own[0] = @as(u64, 1) << @intCast(cpus[j % ncpu]);
                _ = lib.syscall(Sys.sched_setaffinity, 0, @sizeOf(@TypeOf(own)), @intFromPtr(&own));
                _ = sleepNs(start + j * 2 * MS, true);
                @atomicStore(u64, &woke[j], monoNs(), .release);
                lib.exit(0);
            }
            check(56, !lib.isError(child));
        }
        for (0..N) |_| {
            var status: u32 = 0;
            _ = lib.syscall6(Sys.wait4, ~@as(u64, 0), @intFromPtr(&status), 0, 0, 0, 0);
        }
        var ordered = true;
        for (0..N) |j| {
            const at = @atomicLoad(u64, &woke[j], .acquire);
            check(57, at >= start + j * 2 * MS); // each after its time
            if (j > 0 and at < @atomicLoad(u64, &woke[j - 1], .acquire)) ordered = false;
        }
        if (ordered) {
            in_order = true;
            break;
        }
    }
    lib.print("hrtimer: {d} sleeps on {d} CPUs, 2 ms apart: {s}\n", .{ N, ncpu, if (in_order) "in order" else "out of order in every round" });
    check(58, !kvm or in_order);
    _ = lib.munmap(page, 4096);
}

/// The timer interrupts CPU `cpu` has taken, from `/proc/interrupts`.
fn timerInterrupts(cpu: usize) ?u64 {
    const fd = lib.open("/proc/interrupts");
    if (lib.isError(fd)) return null;
    defer _ = lib.close(fd);
    var buf: [4096]u8 = undefined;
    const n = lib.read(fd, &buf);
    if (lib.isError(n)) return null;
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, "LOC:") orelse continue;
        var fields = std.mem.tokenizeScalar(u8, line[at + 4 ..], ' ');
        var i: usize = 0;
        while (fields.next()) |f| : (i += 1) {
            if (i == cpu) return std.fmt.parseInt(u64, f, 10) catch null;
        }
    }
    return null;
}

/// Kept to CPU 1 (where there are two), a timerfd set 5 ms on and taken
/// away at once, then a sleep of 20 ms: the CPU takes one timer
/// interrupt, the sleep's; with the timerfd left set, two. The first is
/// the least of five rounds (a timer of the kernel's own may come on that
/// CPU in a round), the second the most (a CPU the host held up may take
/// both in one interrupt).
fn cancelledCostsNothing() void {
    var mask: [16]u64 = @splat(0);
    _ = lib.syscall(Sys.sched_getaffinity, 0, @sizeOf(@TypeOf(mask)), @intFromPtr(&mask));
    if (mask[0] & 2 == 0) return; // one CPU: nothing to keep to
    var own: [16]u64 = @splat(0);
    own[0] = 2;
    check(59, lib.syscall(Sys.sched_setaffinity, 0, @sizeOf(@TypeOf(own)), @intFromPtr(&own)) == 0);
    check(60, timerInterrupts(1) != null); // /proc/interrupts says them
    const fd = lib.syscall(Sys.timerfd_create, abi.CLOCK.MONOTONIC, 0, 0);
    check(61, !lib.isError(fd));
    var seen = [2]u64{ std.math.maxInt(u64), 0 };
    for (0..5) |_| {
        for (0..2) |kept| {
            const on: abi.ITimerSpec = .{ .value = timeSpec(5 * MS) };
            const off: abi.ITimerSpec = .{};
            const before = timerInterrupts(1).?;
            _ = lib.syscall6(Sys.timerfd_settime, fd, 0, @intFromPtr(&on), 0, 0, 0);
            if (kept == 0) _ = lib.syscall6(Sys.timerfd_settime, fd, 0, @intFromPtr(&off), 0, 0, 0);
            _ = sleepNs(20 * MS, false);
            const after = timerInterrupts(1).?;
            if (kept == 1) _ = lib.syscall6(Sys.timerfd_settime, fd, 0, @intFromPtr(&off), 0, 0, 0);
            seen[kept] = if (kept == 0) @min(seen[0], after - before) else @max(seen[1], after - before);
        }
    }
    _ = lib.close(fd);
    lib.print("hrtimer: CPU 1's timer interrupts in a 20 ms sleep: {d} with a timer cancelled, {d} with it kept\n", .{ seen[0], seen[1] });
    check(62, seen[0] == 1); // the sleep's own, and nothing for the cancelled one
    check(63, seen[1] >= 2); // the kept one's counted (the count says them)
}
