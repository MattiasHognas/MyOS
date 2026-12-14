//! `/test/itimer`: the real-time interval timers as a program sees them:
//! `alarm`, `setitimer`, `getitimer` and the `SIGALRM` they send: one
//! shot and repeating, cancelled, a sleep a signal ends with `EINTR`,
//! and what `fork` and `execve` do with the alarm (a child starts
//! without one; `execve` keeps the process's, and it goes off in the new
//! program).
//!
//! With the argument `alarm_child` it is the exec'd child of the last
//! check: it waits for the alarm armed before the `execve` to go off.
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

const SIGALRM = 14;
const SA_SIGINFO = 0x4;
const SA_RESTORER = 0x0400_0000;

// The restorer every handler returns to: `rt_sigreturn`.
comptime {
    asm (
        \\.section .text
        \\.global itimer_restorer
        \\itimer_restorer:
        \\  mov $15, %eax
        \\  syscall
        \\  ud2
    );
}
extern fn itimer_restorer() callconv(.c) void;

var check_no: u64 = 0;

/// Record check number `check_no + 1`; exit with that number if `ok` is false.
fn expect(ok: bool) void {
    check_no += 1;
    if (!ok) lib.exit(check_no);
}

/// How many `SIGALRM`s the handler has taken.
var alarms: u64 = 0;

fn onAlarm(sig: i32, info: *const anyopaque, ctx: *const anyopaque) callconv(.c) void {
    _ = sig;
    _ = info;
    _ = ctx;
    alarms += 1;
}

/// Take `SIGALRM` without restarting anything: a sleep ends with `EINTR`.
fn catchAlarm() void {
    const act = abi.SigAction{
        .handler = @intFromPtr(&onAlarm),
        .flags = SA_SIGINFO | SA_RESTORER,
        .restorer = @intFromPtr(&itimer_restorer),
        .mask = 0,
    };
    if (lib.syscall6(Sys.rt_sigaction, SIGALRM, @intFromPtr(&act), 0, abi.SIGSET_SIZE, 0, 0) != 0) lib.exit(200);
}

/// Sleep for `ms` milliseconds; what the call returned.
fn sleepMs(ms: u64) u64 {
    var req = abi.TimeSpec{ .sec = @intCast(ms / 1000), .nsec = @intCast(ms % 1000 * 1_000_000) };
    return lib.syscall6(Sys.nanosleep, @intFromPtr(&req), 0, 0, 0, 0, 0);
}

/// The monotonic clock, in nanoseconds.
fn monoNs() u64 {
    var ts: abi.TimeSpec = undefined;
    _ = lib.syscall6(Sys.clock_gettime, abi.CLOCK.MONOTONIC, @intFromPtr(&ts), 0, 0, 0, 0);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

pub fn main() noreturn {
    if (lib.argv().len > 1) alarmChild();
    intervalTimers();
    lib.exit(0);
}

fn intervalTimers() void {
    catchAlarm();

    // Nothing set: zero everywhere (the virtual timer too, `/test/cputime`).
    var v: abi.ITimerVal = .{};
    expect(lib.syscall6(Sys.getitimer, 0, @intFromPtr(&v), 0, 0, 0, 0) == 0); // 1
    expect(v.value.sec == 0 and v.value.usec == 0 and v.interval.sec == 0 and v.interval.usec == 0); // 2
    expect(lib.syscall6(Sys.getitimer, 1, @intFromPtr(&v), 0, 0, 0, 0) == 0 and v.value.sec == 0 and v.value.usec == 0); // 3
    expect(lib.syscall6(Sys.getitimer, 3, @intFromPtr(&v), 0, 0, 0, 0) == err(.INVAL)); // 4: no such timer

    // One shot: 5 ticks (50 ms), no interval; nothing was set before.
    var nv: abi.ITimerVal = .{ .value = .{ .sec = 0, .usec = 50_000 } };
    var old: abi.ITimerVal = .{};
    const set_at = monoNs();
    expect(lib.syscall6(Sys.setitimer, 0, @intFromPtr(&nv), @intFromPtr(&old), 0, 0, 0) == 0); // 5
    expect(old.value.sec == 0 and old.value.usec == 0 and old.interval.sec == 0 and old.interval.usec == 0); // 6
    v = .{};
    expect(lib.syscall6(Sys.getitimer, 0, @intFromPtr(&v), 0, 0, 0, 0) == 0); // 7
    const got_at = monoNs();
    expect(v.interval.sec == 0 and v.interval.usec == 0); // 8: one shot
    // 9: the 50 ms, in ticks: what is left and what has passed since it
    // was set make at least 40 ms (a tick is lost to where in its tick it
    // was set). Not "at least 40 ms left": that is a host that did not
    // hold this CPU up for 10 ms between the two calls.
    expect(v.value.sec == 0 and v.value.usec <= 50_000 and @as(u64, @intCast(v.value.usec)) * 1000 + (got_at - set_at) >= 40_000_000);

    // The sleep is ended by the signal, with `EINTR`; the handler ran.
    // (Unless the signal came before the sleep began, the host having held
    // this CPU up for most of the 50 ms: then by the clock the alarm was
    // nearly due when the sleep was asked for, and the sleep is not cut
    // short but takes its whole 500 ms.)
    const sleep_at = monoNs();
    const slept = sleepMs(500);
    const slept_ns = monoNs() - sleep_at;
    expect(slept == err(.INTR) or (slept == 0 and sleep_at - set_at >= 30_000_000 and slept_ns >= 500_000_000)); // 10
    expect(alarms == 1); // 11
    // The one shot is spent: nothing left.
    v = .{};
    expect(lib.syscall6(Sys.getitimer, 0, @intFromPtr(&v), 0, 0, 0, 0) == 0); // 12
    expect(v.value.sec == 0 and v.value.usec == 0); // 13

    // Repeating: a `SIGALRM` every 3 ticks (30 ms).
    nv = .{ .value = .{ .sec = 0, .usec = 30_000 }, .interval = .{ .sec = 0, .usec = 30_000 } };
    expect(lib.syscall6(Sys.setitimer, 0, @intFromPtr(&nv), 0, 0, 0, 0) == 0); // 14
    expect(sleepMs(150) == err(.INTR)); // 15: the first alarm ends the sleep
    const after_first = alarms;
    expect(after_first >= 1); // 16

    // Cancelled (no time left, whatever the interval): nothing more.
    nv = .{ .value = .{}, .interval = .{ .sec = 0, .usec = 30_000 } };
    expect(lib.syscall6(Sys.setitimer, 0, @intFromPtr(&nv), 0, 0, 0, 0) == 0); // 17
    v = .{};
    expect(lib.syscall6(Sys.getitimer, 0, @intFromPtr(&v), 0, 0, 0, 0) == 0); // 18
    expect(v.value.sec == 0 and v.value.usec == 0 and v.interval.sec == 0); // 19: nothing left
    expect(sleepMs(200) == 0); // 20: the sleep goes on to its end
    expect(alarms == after_first); // 21: no more `SIGALRM`s

    // `alarm`: returns the seconds that were left; one shot.
    expect(lib.syscall(Sys.alarm, 5, 0, 0) == 0); // 22: nothing was set
    const left = lib.syscall(Sys.alarm, 0, 0, 0);
    expect(left == 5 or left == 4); // 23: the 5 s, a tick or two gone
    expect(lib.syscall(Sys.alarm, 0, 0, 0) == 0); // 24: nothing left now

    // fork: a child starts without the alarm; the parent's is its own.
    _ = lib.syscall(Sys.alarm, 30, 0, 0); // half a minute away, out of the way
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        var cv: abi.ITimerVal = .{};
        const crc = lib.syscall6(Sys.getitimer, 0, @intFromPtr(&cv), 0, 0, 0, 0);
        lib.exit(if (crc == 0 and cv.value.sec == 0 and cv.value.usec == 0 and cv.interval.sec == 0) 0 else 1);
    }
    var status: u32 = 0;
    expect(lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0) == child); // 25
    expect(status == 0); // 26: the child saw no alarm
    const still = lib.syscall(Sys.alarm, 0, 0, 0);
    expect(!lib.isError(still) and still >= 28); // 27: the parent's is still set

    // execve: the alarm is kept; it goes off in the new program.
    const echild = lib.syscall(Sys.fork, 0, 0, 0);
    if (echild == 0) {
        _ = lib.syscall(Sys.alarm, 1, 0, 0);
        const argv = [_]?[*:0]const u8{ "/test/itimer", "alarm_child", null };
        _ = lib.syscall6(Sys.execve, @intFromPtr("/test/itimer"), @intFromPtr(&argv), 0, 0, 0, 0);
        lib.exit(2); // the execve failed
    }
    _ = lib.syscall6(Sys.wait4, echild, @intFromPtr(&status), 0, 0, 0, 0);
    expect(status == 0); // 28: the new program saw the alarm go off
}

/// The exec'd child: an alarm armed before the `execve` (a second away)
/// goes off here. Wait for it, and no longer than two seconds.
fn alarmChild() noreturn {
    catchAlarm();
    for (0..20) |_| {
        if (alarms >= 1) lib.exit(0);
        _ = sleepMs(100);
    }
    lib.exit(1);
}
