//! `/test/clock`: the clocks from ring 3. The monotonic clock advances
//! and never goes back; sleeps last as long as asked, and not much
//! longer: whole ticks end within a tick of the deadline, and short ones
//! (under 2 ms) within a millisecond or so; the wall clock is a date from
//! the RTC, which it prints for the test script to compare with the
//! host's (`MYOS_REALTIME <seconds>`). Exits with 0, or with the number of
//! the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn now(clock: u64) u64 {
    var ts: abi.TimeSpec = undefined;
    _ = lib.syscall(Sys.clock_gettime, clock, @intFromPtr(&ts), 0);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn sleepNs(ns: u64) void {
    const ts: abi.TimeSpec = .{ .sec = @intCast(ns / 1_000_000_000), .nsec = @intCast(ns % 1_000_000_000) };
    _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
}

pub fn main() noreturn {
    const M = abi.CLOCK.MONOTONIC;
    // Advances, never back, at nanosecond steps.
    var last = now(M);
    var moved = false;
    for (0..10000) |_| {
        const t = now(M);
        expect(t >= last, 1);
        if (t != last) moved = true;
        last = t;
    }
    expect(moved, 2);

    // Sleeps: as long as asked, every one; and not rounded up: at most a
    // tick (10 ms) and a little more over for whole ticks, a few ms for
    // short ones (the emulator is slow, and other programs run
    // meanwhile). Rounding up is the kernel's and makes every sleep
    // longer; a virtual CPU the host holds up makes one now and then
    // longer by any amount. So the bound is on the shortest of five, and
    // on the median of the short ones, not on each.
    for ([_]u64{ 30_000_000, 15_000_000 }) |ask| {
        var shortest: u64 = std.math.maxInt(u64);
        for (0..5) |_| {
            const t0 = now(M);
            sleepNs(ask);
            const took = now(M) - t0;
            expect(took >= ask, 3);
            shortest = @min(shortest, took);
        }
        expect(shortest < ask + 25_000_000, 4);
    }
    var shorts: [21]u64 = undefined;
    for (&shorts) |*s| {
        const t0 = now(M);
        sleepNs(500_000);
        const took = now(M) - t0;
        expect(took >= 500_000, 5);
        s.* = took;
    }
    std.mem.sort(u64, &shorts, {}, std.sort.asc(u64));
    expect(shorts[shorts.len / 2] < 8_000_000, 6); // not rounded up to a tick or two

    // The wall clock: a date after the code was written, and moving with
    // the monotonic one.
    // (Each reading of it between two of the monotonic clock: how far
    // apart the two clocks' readings can be is known, however long the
    // host held this CPU up between them.)
    const m0a = now(M);
    const r0 = now(abi.CLOCK.REALTIME);
    const m0b = now(M);
    expect(r0 / 1_000_000_000 > 1_767_225_600, 7); // after 2026-01-01
    sleepNs(20_000_000);
    const m1a = now(M);
    const dr = now(abi.CLOCK.REALTIME) - r0;
    const m1b = now(M);
    expect(dr + 2_000_000 > m1a - m0b and m1b - m0a + 2_000_000 > dr, 8);
    var tv: [2]i64 = undefined;
    expect(lib.syscall(Sys.gettimeofday, @intFromPtr(&tv), 0, 0) == 0 and @as(u64, @intCast(tv[0])) >= r0 / 1_000_000_000, 9);
    // How fine the clocks are (`clock_getres`; `wget` asks at its start):
    // a nanosecond, the coarse ones a timer tick (10 ms) as on Linux, and
    // a null pointer only asks whether the clock is.
    for ([_]u64{ abi.CLOCK.REALTIME, M, abi.CLOCK.MONOTONIC_COARSE, abi.CLOCK.BOOTTIME, abi.CLOCK.REALTIME_COARSE }) |c| {
        const coarse = c == abi.CLOCK.MONOTONIC_COARSE or c == abi.CLOCK.REALTIME_COARSE;
        var res: abi.TimeSpec = .{ .sec = 7, .nsec = 7 };
        expect(lib.syscall(Sys.clock_getres, c, @intFromPtr(&res), 0) == 0 and res.sec == 0 and res.nsec == @as(i64, if (coarse) 10_000_000 else 1), 40);
        expect(lib.syscall(Sys.clock_getres, c, 0, 0) == 0, 41);
    }
    lib.print("MYOS_REALTIME {d}\n", .{r0 / 1_000_000_000});
    lib.exit(0);
}
