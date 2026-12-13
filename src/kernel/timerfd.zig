//! `timerfd`: a timer read and waited for as a descriptor.
//!
//! A timer is set (`settime`) to expire once, at a time relative to now
//! or on its clock (`TFD_TIMER_ABSTIME`), and then, if it has an
//! interval, every interval after that. A read gives the number of
//! expirations since the last read or setting as 8 bytes and waits while
//! there are none (`EAGAIN` with `TFD_NONBLOCK`); `poll`, `select` and
//! `epoll` see it readable while there are some. As on Linux (`fs/
//! timerfd.c`): the timer expires once and stops; the expirations of a
//! repeating timer that came after the first are counted when it is read
//! or asked for (`gettime`), and only then is it set for the next one, so
//! a repeating timer nobody reads costs one interrupt, not one an
//! interval. Setting it again takes the expirations not yet read away.
//!
//! The clocks: `CLOCK_REALTIME`, `CLOCK_MONOTONIC` and `CLOCK_BOOTTIME`,
//! and the two alarm clocks, which ask for `CAP_WAKE_ALARM` as on Linux
//! (`EPERM`) and are the real-time and boot clocks here (nothing
//! suspends). The time since boot is the monotonic clock's, and the
//! real-time clock is that and a fixed offset (the clock cannot be set:
//! `TFD_TIMER_CANCEL_ON_SET` is taken and never has anything to cancel),
//! so every timer is kept as a monotonic deadline, in nanoseconds.
//!
//! The timer is a kernel timer (`timer.zig`), whose resolution is the
//! tick: a timer expires at the first tick at or after its time, up to a
//! tick (10 ms) late; never early.
//!
//! The descriptor is an open file like any other: `dup`, `fork` and
//! `SCM_RIGHTS` share one timer, and `execve` keeps it unless it was made
//! with `TFD_CLOEXEC`.
//!
//! ## Locking and lifetime
//!
//! Each timer has a spinlock of rank `condition`, which its kernel
//! timer's callback takes in the timer interrupt. The callback may run on
//! one CPU while the descriptor's last close frees the timer on another:
//! every arming of the kernel timer is counted (`inflight`), and given
//! back by the callback it leads to or by the cancel that keeps it from
//! running; `destroy` waits until none is left, as `process.stopAlarm`
//! does for a process's alarm.

const std = @import("std");

const heap = @import("heap.zig");
const io = @import("io.zig");
const readiness = @import("readiness.zig");
const timer = @import("timer.zig");
const clock = @import("clock.zig");
const ipi = @import("../arch/x86_64/ipi.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;

pub const NS_PER_SEC: u64 = 1_000_000_000;

/// The clocks a timer may be on (Linux's numbers).
pub const Clock = enum(u32) {
    realtime = 0,
    monotonic = 1,
    boottime = 7,
    realtime_alarm = 8,
    boottime_alarm = 9,

    /// The clock numbered `id`, if a timer may be on it.
    pub fn of(id: u64) ?Clock {
        return switch (id) {
            0, 1, 7, 8, 9 => @fromBackingInt(@intCast(@as(u32, @intCast(id)))),
            else => null,
        };
    }

    /// Whether it asks for `CAP_WAKE_ALARM`.
    pub fn isAlarm(c: Clock) bool {
        return c == .realtime_alarm or c == .boottime_alarm;
    }

    fn isRealtime(c: Clock) bool {
        return c == .realtime or c == .realtime_alarm;
    }
};

/// A timer: when it expires next, how often after that, and the
/// expirations not yet read.
pub const TimerFd = struct {
    lock: SpinLock = .{ .rank = .condition },
    clock: Clock,
    /// Set, and when it expires (first, or next): the monotonic clock's
    /// nanoseconds.
    armed: bool = false,
    next: u64 = 0,
    /// Nanoseconds between expirations; 0: once.
    interval: u64 = 0,
    /// Expirations not yet read.
    ticks: u64 = 0,
    /// It has expired at `next` and has not been set for the expiration
    /// after it: those that came since are counted when it is read
    /// (Linux's `expired`).
    expired: bool = false,
    /// The kernel timer, and how many of its armings have not yet been
    /// given back (see the top).
    kernel_timer: timer.Timer = .{ .callback = fired },
    inflight: std.atomic.Value(u32) = .init(0),
    /// The descriptor's last close: no more expirations.
    dead: bool = false,
    /// Moves on with every expiration: an edge for an `EPOLLET` watch.
    version: u64 = 0,
    /// Reads waiting for an expiration.
    readers: io.Queue = .{},
    /// Who waits for it in `poll` and the rest.
    source: readiness.Source = .{},
};

/// A new timer on `c`, not set.
pub fn create(c: Clock) error{OutOfMemory}!*TimerFd {
    const t = try heap.allocator.create(TimerFd);
    t.* = .{ .clock = c };
    return t;
}

fn free(s: *readiness.Source) void {
    const t: *TimerFd = @fieldParentPtr("source", s);
    heap.allocator.destroy(t);
}

/// The descriptor's last close: the timer stops for good, and is freed
/// once its callback is done with it and no `poll` waits on it.
pub fn destroy(t: *TimerFd) void {
    {
        const held = t.lock.acquire();
        defer t.lock.release(held);
        t.dead = true;
        cancelLocked(t);
    }
    // A callback under way finds `dead` and gives its arming back; the
    // wait answers other CPUs' requests meanwhile (`ipi.zig`).
    while (t.inflight.load(.acquire) != 0) {
        ipi.poll();
        std.atomic.spinLoopHint();
    }
    // Its release of the lock is the last it touches of the timer.
    const held = t.lock.acquire();
    t.lock.release(held);
    t.source.retire(free);
}

/// The monotonic clock's nanoseconds.
fn monoNow() u64 {
    return clock.nanos();
}

/// Take the kernel timer out of the queue, if it is there. Under the lock.
fn cancelLocked(t: *TimerFd) void {
    if (timer.cancel(&t.kernel_timer)) _ = t.inflight.fetchSub(1, .release);
}

/// Arm the kernel timer for `t.next`: the first tick at or after it.
/// Under the lock, with the kernel timer not in the queue.
fn armLocked(t: *TimerFd) void {
    const due_tick = t.next / timer.NS_PER_TICK + @intFromBool(t.next % timer.NS_PER_TICK != 0);
    const now_tick = timer.now();
    _ = t.inflight.fetchAdd(1, .acquire);
    timer.add(&t.kernel_timer, if (due_tick > now_tick) due_tick - now_tick else 1);
}

/// It expires now: one more expiration counted, its readers and pollers
/// woken. Under the lock.
fn expireLocked(t: *TimerFd) void {
    t.ticks +|= 1;
    t.expired = true;
    t.version +%= 1;
    _ = t.readers.endAll(0);
    t.source.changed();
}

fn fired(kt: *timer.Timer) void {
    const t: *TimerFd = @fieldParentPtr("kernel_timer", kt);
    const held = t.lock.acquire();
    defer t.lock.release(held);
    defer _ = t.inflight.fetchSub(1, .release);
    // Closed; or set again (and armed anew, or not at all) since this
    // arming was taken out of the queue to run; or already expired.
    if (t.dead or kt.armed or !t.armed or t.expired) return;
    if (monoNow() < t.next) {
        // (Not before its tick: only if the clock and the tick disagree.)
        armLocked(t);
        return;
    }
    expireLocked(t);
}

/// For a repeating timer that has expired: the expirations that came
/// since the one counted, counted, and the kernel timer armed for the
/// next one after now (Linux's `hrtimer_forward_now`). Under the lock.
fn forwardLocked(t: *TimerFd) void {
    if (!t.expired or t.interval == 0) return;
    const now = monoNow();
    const missed = if (now >= t.next) (now - t.next) / t.interval else 0;
    t.ticks +|= missed;
    t.next +|= (missed +| 1) *| t.interval;
    t.expired = false;
    cancelLocked(t);
    armLocked(t);
}

/// A timer's setting as `timerfd_gettime` says it: the time to the next
/// expiration (0: not set, or a one-shot timer that has expired) and the
/// interval, in nanoseconds.
pub const Setting = struct { value: u64, interval: u64 };

fn settingLocked(t: *TimerFd) Setting {
    const left: u64 = if (!t.armed or (t.expired and t.interval == 0)) 0 else t.next -| monoNow();
    return .{ .value = left, .interval = t.interval };
}

/// `timerfd_gettime`: what is left and the interval. The expirations of a
/// repeating timer that came meanwhile are counted (as on Linux).
pub fn get(t: *TimerFd) Setting {
    const held = t.lock.acquire();
    defer t.lock.release(held);
    forwardLocked(t);
    return settingLocked(t);
}

/// `timerfd_settime`: set `t` to expire after `value` nanoseconds (on
/// its clock at `value`, with `absolute`), and every `interval` after;
/// `value` 0 stops it. Expirations not yet read are taken away. Returns
/// the setting it had.
pub fn set(t: *TimerFd, value: u64, interval: u64, absolute: bool) Setting {
    const held = t.lock.acquire();
    defer t.lock.release(held);
    // What it was, with a repeating timer moved past now first (Linux
    // moves it without counting what it passes).
    if (t.expired and t.interval != 0) {
        const now = monoNow();
        if (now >= t.next) t.next +|= ((now - t.next) / t.interval +| 1) *| t.interval;
        t.expired = false;
    }
    const before = settingLocked(t);
    cancelLocked(t);
    t.ticks = 0;
    t.expired = false;
    t.interval = interval;
    t.armed = value != 0;
    if (!t.armed) return before;
    const mono = monoNow();
    t.next = if (absolute) blk: {
        // The clock's time as the monotonic clock's: the two differ by
        // a fixed offset (the real-time clock is not set).
        const offset: u64 = if (t.clock.isRealtime()) @intCast(@max(clock.vdsoState().realtime_offset, 0)) else 0;
        break :blk @max(value -| offset, 1);
    } else mono +| value;
    if (t.next <= mono) expireLocked(t) else armLocked(t);
    return before;
}

/// What a read of a timer gives: the expirations, none yet (`EAGAIN`),
/// or the wait was interrupted.
pub const Result = union(enum) { value: u64, again, interrupted };

/// `read`: the expirations since the last read or setting, taken; waits
/// while there are none, unless `nonblock`.
pub fn read(t: *TimerFd, nonblock: bool) Result {
    const held = t.lock.acquire();
    defer t.lock.release(held);
    while (t.ticks == 0) {
        if (nonblock) return .again;
        if (!io.waitKillable(&t.readers, &t.lock)) return .interrupted;
    }
    forwardLocked(t);
    const n = t.ticks;
    t.ticks = 0;
    t.expired = false;
    return .{ .value = n };
}

/// Whether a read would not wait.
pub fn readable(t: *TimerFd) bool {
    const held = t.lock.acquire();
    defer t.lock.release(held);
    return t.ticks != 0;
}

/// The expirations so far, for an edge-triggered `epoll` watch.
pub fn versionOf(t: *TimerFd) u64 {
    const held = t.lock.acquire();
    defer t.lock.release(held);
    return t.version;
}

/// The nanoseconds of a `timespec`, or null for one that is not valid
/// (negative, or nanoseconds of a second or more). One too far off is
/// clamped: as good as never.
pub fn nanosOf(sec: i64, nsec: i64) ?u64 {
    if (sec < 0 or nsec < 0 or nsec >= NS_PER_SEC) return null;
    const s: u64 = @intCast(sec);
    if (s > std.math.maxInt(u64) / NS_PER_SEC / 2) return std.math.maxInt(u64) / 2;
    return s * NS_PER_SEC + @as(u64, @intCast(nsec));
}

/// Kernel timers armed for timerfds (for tests: a closed timer leaves
/// none).
pub fn pendingTimers() usize {
    return timer.pendingOf(fired, null);
}
