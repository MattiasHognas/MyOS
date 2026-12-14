//! Host tests for the arithmetic of CPU time (`src/kernel/cputime.zig`):
//! the division of run time into user and system time, the CPU-time
//! clock IDs, the CPU-time interval timers and `RLIMIT_CPU`.

const std = @import("std");
const cputime = @import("cputime");
const expectEqual = std.testing.expectEqual;

test "cputime: run time divided in the samples' proportion" {
    var told: cputime.Split = .{};
    // A quarter of the samples in the kernel.
    try expectEqual(cputime.Split{ .user = 750, .sys = 250 }, cputime.adjust(&told, 1000, .{ .user = 30, .sys = 10 }));
    // No samples yet: all of it user time, as Linux.
    told = .{};
    try expectEqual(cputime.Split{ .user = 500, .sys = 0 }, cputime.adjust(&told, 500, .{}));
    // Only system time sampled: all of it system time.
    told = .{};
    try expectEqual(cputime.Split{ .user = 0, .sys = 500 }, cputime.adjust(&told, 500, .{ .sys = 7 }));
}

test "cputime: neither part is told smaller than before" {
    var told: cputime.Split = .{};
    _ = cputime.adjust(&told, 1000, .{ .user = 1, .sys = 1 }); // 500 / 500
    // The samples now say nearly all user time: system time stays at 500,
    // user time takes the rest.
    try expectEqual(cputime.Split{ .user = 700, .sys = 500 }, cputime.adjust(&told, 1200, .{ .user = 99, .sys = 1 }));
    // Nearly all system time: user time stays.
    try expectEqual(cputime.Split{ .user = 700, .sys = 600 }, cputime.adjust(&told, 1300, .{ .user = 1, .sys = 99 }));
    // A total not above what was told (a reading a moment old): the same.
    try expectEqual(cputime.Split{ .user = 700, .sys = 600 }, cputime.adjust(&told, 1250, .{ .user = 1, .sys = 1 }));
    // The parts always add up to the total.
    const s = cputime.adjust(&told, 5000, .{ .user = 3, .sys = 7 });
    try expectEqual(@as(u64, 5000), s.user + s.sys);
}

test "cputime: no overflow with large counts" {
    var told: cputime.Split = .{};
    const big = std.math.maxInt(u64) / 2;
    const s = cputime.adjust(&told, big, .{ .user = big, .sys = big });
    try expectEqual(big, s.user + s.sys);
    try expectEqual(@as(u64, 1_000_000_000), cputime.cyclesToNs(3_000_000_000, 3_000_000_000));
    try expectEqual(@as(u64, 3_000_000_000), cputime.nsToCycles(1_000_000_000, 3_000_000_000));
    try expectEqual(@as(u64, 42), cputime.cyclesToNs(42, 0)); // rate not known
    try expectEqual(@as(u64, 150), cputime.nsToClockTicks(1_509_999_999));
}

test "cputime: clock IDs as Linux encodes them" {
    try expectEqual(cputime.CpuClock{ .pid = 0, .thread = false, .which = .sched }, cputime.decode(2).?);
    try expectEqual(cputime.CpuClock{ .pid = 0, .thread = true, .which = .sched }, cputime.decode(3).?);
    try expectEqual(@as(?cputime.CpuClock, null), cputime.decode(0));
    try expectEqual(@as(?cputime.CpuClock, null), cputime.decode(1));
    try expectEqual(@as(?cputime.CpuClock, null), cputime.decode(7));
    // glibc's `clock_getcpuclockid(1234)`: ((~1234) << 3) | 2.
    try expectEqual(cputime.CpuClock{ .pid = 1234, .thread = false, .which = .sched }, cputime.decode((~@as(i32, 1234) << 3) | 2).?);
    // `pthread_getcpuclockid` of thread 77: a thread's, bit 2.
    try expectEqual(cputime.CpuClock{ .pid = 77, .thread = true, .which = .sched }, cputime.decode((~@as(i32, 77) << 3) | 6).?);
    // The process's own, by pid 0: -6.
    try expectEqual(cputime.CpuClock{ .pid = 0, .thread = false, .which = .sched }, cputime.decode(-6).?);
    try expectEqual(cputime.CpuClock{ .pid = 5, .thread = false, .which = .virt }, cputime.decode((~@as(i32, 5) << 3) | 1).?);
    // The low bits 3: no clock.
    try expectEqual(@as(?cputime.CpuClock, null), cputime.decode((~@as(i32, 5) << 3) | 3));
    for ([_]u64{ 0, 1, 4_194_304 }) |pid| for ([_]bool{ false, true }) |thread| for ([_]cputime.Which{ .prof, .virt, .sched }) |which| {
        const c: cputime.CpuClock = .{ .pid = pid, .thread = thread, .which = which };
        try expectEqual(c, cputime.decode(cputime.encode(c)).?);
    };
}

test "cputime: an interval timer of CPU time" {
    var t: cputime.Timer = .{};
    try expectEqual(false, t.due(1_000_000));
    try expectEqual(@as(u64, 0), t.left(5, 1));
    t.set(100, 50, 20); // at 150, then every 20
    try expectEqual(@as(u64, 30), t.left(120, 1));
    try expectEqual(false, t.due(149));
    try expectEqual(true, t.due(160));
    try expectEqual(@as(u64, 170), t.expires);
    // Late by more than an interval: one signal, the next one from when it was due.
    try expectEqual(true, t.due(400));
    try expectEqual(@as(u64, 190), t.expires);
    try expectEqual(@as(u64, 1), t.left(400, 1)); // due and not yet sent: the least
    // One shot.
    t.set(0, 10, 0);
    try expectEqual(true, t.due(10));
    try expectEqual(@as(u64, 0), t.expires);
    try expectEqual(false, t.due(1000));
    // Value 0 stops it, whatever the interval.
    t.set(0, 0, 10);
    try expectEqual(@as(u64, 0), t.expires);
}

test "cputime: RLIMIT_CPU as Linux applies it" {
    const inf = std.math.maxInt(u64);
    const s = cputime.NS_PER_SEC;
    try expectEqual(cputime.LimitAction.none, cputime.checkLimit(100 * s, inf, inf, inf));
    try expectEqual(cputime.LimitAction.none, cputime.checkLimit(s - 1, 1, 3, inf));
    // Past the soft limit: SIGXCPU, and the soft limit a second on.
    try expectEqual(cputime.LimitAction{ .xcpu = 2 }, cputime.checkLimit(s, 1, 3, inf));
    try expectEqual(cputime.LimitAction{ .xcpu = 3 }, cputime.checkLimit(2 * s, 2, 3, inf));
    try expectEqual(cputime.LimitAction{ .xcpu = 6 }, cputime.checkLimit(5 * s, 5, inf, inf));
    // At the hard limit: SIGKILL.
    try expectEqual(cputime.LimitAction.kill, cputime.checkLimit(3 * s, 3, 3, inf));
    try expectEqual(@as(u64, s), cputime.limitAt(1, 3, inf));
    try expectEqual(@as(u64, 2 * s), cputime.limitAt(4, 2, inf));
    try expectEqual(@as(u64, inf), cputime.limitAt(inf, 2, inf));
}
