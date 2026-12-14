//! CPU time: how a thread's run time divides into time in its program
//! (user) and time in the kernel for it (system), the CPU-time clock IDs,
//! and the CPU-time interval timers and `RLIMIT_CPU`, as Linux has them.
//! What is here is arithmetic, with no kernel state, so that it is tested
//! on the host; `thread.zig` and `process.zig` keep the counts.
//!
//! A thread's whole run time is exact: the scheduler adds each slice at
//! the switch (`Thread.run_cycles`), and a slice under way counts up to
//! the moment it is read. How it divides is sampled, as Linux's default
//! accounting (by the tick) does: each timer interrupt gives the time
//! since the thread's last sample to user or system time, by what it
//! interrupted. The whole is then divided in the samples' proportion
//! (`adjust`, Linux's `cputime_adjust`), and neither part is ever told
//! smaller than it was told before. Exact parts would need the
//! time-stamp counter read at every entry to and exit from the kernel,
//! two readings of some 20 cycles each a system call, against a
//! `getppid` of 32 ns.

const std = @import("std");

/// Clock ticks a second, as `times` and `/proc/<pid>/stat` count (Linux's
/// `USER_HZ`, what `sysconf(_SC_CLK_TCK)` says: `AT_CLKTCK`).
pub const USER_HZ = 100;

pub const NS_PER_SEC: u64 = 1_000_000_000;

/// User and system time.
pub const Split = struct { user: u64 = 0, sys: u64 = 0 };

/// `total` divided into user and system time in the proportion of the
/// samples `sampled`, never less in either part than what was told
/// before (`told`, updated): Linux's `cputime_adjust`. No samples of
/// system time: all of it is user time; none of user time: all system.
/// A total not above what was told before tells that again.
pub fn adjust(told: *Split, total: u64, sampled: Split) Split {
    if (told.user +| told.sys >= total) return told.*;
    var sys: u64 = if (sampled.sys == 0)
        0
    else if (sampled.user == 0)
        total
    else
        @intCast(@as(u128, sampled.sys) * total / (@as(u128, sampled.sys) + sampled.user));
    sys = @max(sys, told.sys);
    var user = total - @min(sys, total);
    if (user < told.user) {
        user = told.user;
        sys = total - user;
    }
    told.* = .{ .user = user, .sys = sys };
    return told.*;
}

/// `cycles` of the time-stamp counter at `hz` as nanoseconds (`hz` 0: the
/// rate is not known, and a cycle is taken for a nanosecond).
pub fn cyclesToNs(cycles: u64, hz: u64) u64 {
    if (hz == 0) return cycles;
    return @intCast(@min(@as(u128, cycles) * NS_PER_SEC / hz, std.math.maxInt(u64)));
}

/// `ns` as cycles of the time-stamp counter at `hz` (0: one a nanosecond).
pub fn nsToCycles(ns: u64, hz: u64) u64 {
    if (hz == 0) return ns;
    return @intCast(@min(@as(u128, ns) * hz / NS_PER_SEC, std.math.maxInt(u64)));
}

/// Nanoseconds as clock ticks (`USER_HZ`), rounded down.
pub fn nsToClockTicks(ns: u64) u64 {
    return ns / (NS_PER_SEC / USER_HZ);
}

/// What a CPU-time clock counts: user and system time (`PROF`), user
/// time (`VIRT`), or the run time itself (`SCHED`, the two together as
/// exactly as they are known; what `CLOCK_PROCESS_CPUTIME_ID` is).
pub const Which = enum(u2) { prof = 0, virt = 1, sched = 2 };

/// A CPU-time clock: of the process or thread `pid` (0: the caller's own).
pub const CpuClock = struct { pid: u64, thread: bool, which: Which };

/// `CLOCK_PROCESS_CPUTIME_ID` and `CLOCK_THREAD_CPUTIME_ID`.
pub const PROCESS_CPUTIME_ID = 2;
pub const THREAD_CPUTIME_ID = 3;

/// The CPU-time clock `clock` names, or null if it names none: the two
/// fixed ones, or one made for a process or thread
/// (`clock_getcpuclockid`, `pthread_getcpuclockid`), Linux's encoding:
/// the ID's complement shifted up by three bits, bit 2 for a thread, the
/// low two bits what it counts (3 is no clock).
pub fn decode(clock: i32) ?CpuClock {
    if (clock == PROCESS_CPUTIME_ID) return .{ .pid = 0, .thread = false, .which = .sched };
    if (clock == THREAD_CPUTIME_ID) return .{ .pid = 0, .thread = true, .which = .sched };
    if (clock >= 0) return null;
    const which = clock & 3;
    if (which == 3) return null;
    const pid: u32 = @bitCast(~(clock >> 3));
    return .{ .pid = pid, .thread = clock & 4 != 0, .which = @fromBackingInt(@intCast(which)) };
}

/// The clock ID of `c` (for tests): what `clock_getcpuclockid` makes.
pub fn encode(c: CpuClock) i32 {
    const pid: i32 = @intCast(c.pid);
    return (~pid << 3) | (if (c.thread) @as(i32, 4) else 0) | @as(i32, @backingInt(c.which));
}

/// An interval timer that counts CPU time (`ITIMER_VIRTUAL`,
/// `ITIMER_PROF`): due when its count reaches `expires` (0: not set),
/// then every `interval` after (0: once).
pub const Timer = struct {
    expires: u64 = 0,
    interval: u64 = 0,

    /// Set to go off `value` from `now` (0: stop it), then every
    /// `interval`.
    pub fn set(self: *Timer, now: u64, value: u64, interval: u64) void {
        self.* = if (value == 0) .{} else .{ .expires = now +| value, .interval = interval };
    }

    /// What is left to `expires` at `now`: 0 if not set. Due already and
    /// not yet sent for, the least there is (`least`), as Linux tells it.
    pub fn left(self: Timer, now: u64, least: u64) u64 {
        if (self.expires == 0) return 0;
        return if (now >= self.expires) least else self.expires - now;
    }

    /// Whether it goes off at `now`; then set for the next time, from
    /// when it was due (one signal a look, as Linux's: time it was late
    /// by is not made up with more).
    pub fn due(self: *Timer, now: u64) bool {
        if (self.expires == 0 or now < self.expires) return false;
        self.expires = if (self.interval == 0) 0 else self.expires +| self.interval;
        return true;
    }
};

/// What `RLIMIT_CPU` asks for when a process has had `used` of CPU time
/// (nanoseconds) with the limits `soft` and `hard` (seconds; `infinity`
/// for none): `kill` (`SIGKILL`, past the hard limit), `xcpu` (`SIGXCPU`,
/// past the soft one, which then moves a second on: `soft` is what it
/// becomes), or nothing.
pub const LimitAction = union(enum) { none, kill, xcpu: u64 };

pub fn checkLimit(used: u64, soft: u64, hard: u64, infinity: u64) LimitAction {
    if (soft == infinity) return .none;
    if (hard != infinity and used >= hard *| NS_PER_SEC) return .kill;
    if (used < soft *| NS_PER_SEC) return .none;
    return .{ .xcpu = if (hard == infinity or soft < hard) soft + 1 else soft };
}

/// When `checkLimit` has something to do next: the CPU time (ns) the
/// soft limit or the hard one is reached at, whichever comes first;
/// `maxInt` for never.
pub fn limitAt(soft: u64, hard: u64, infinity: u64) u64 {
    if (soft == infinity) return std.math.maxInt(u64);
    const s = soft *| NS_PER_SEC;
    return if (hard == infinity) s else @min(s, hard *| NS_PER_SEC);
}
