//! POSIX timers (`timer_create`, `timer_settime`, `timer_gettime`,
//! `timer_getoverrun`, `timer_delete`), as Linux has them.
//!
//! A process's timers are its own: `fork` gives a child none, `execve`
//! and the process's end delete them. Each has an ID, the lowest not in
//! use from where the last one was given on, from 0 up and round again
//! past 2^31-1, as Linux gives them since 6.4 (a per-process counter, not
//! the lowest free ID).
//!
//! A timer is on a clock and tells of its expirations by a signal: to
//! the process (`SIGEV_SIGNAL`, and `SIGEV_THREAD`, which the C library
//! does in a thread of its own and the kernel sees as a signal), to one
//! of its threads (`SIGEV_THREAD_ID`, how glibc and musl do
//! `SIGEV_THREAD`: a helper thread that waits for `SIGTIMER`, signal 32),
//! or not at all (`SIGEV_NONE`, only asked with `timer_gettime`).
//!
//! The signal is sent with an entry the timer keeps for it
//! (`entry`), as Linux's preallocated `sigqueue`: it is queued once at a
//! time, nothing is allocated in the timer interrupt, and the timer
//! counts against `RLIMIT_SIGPENDING` for as long as it exists (`EAGAIN`
//! beyond it). A repeating timer stops when its signal is sent and is set
//! for its next expiration only when the signal is taken (`delivered`):
//! the expirations it missed meanwhile are its overrun, told in the
//! signal's `si_overrun` and by `timer_getoverrun` (up to
//! `DELAYTIMER_MAX`). A timer whose signal is ignored is set again at once,
//! no sooner than a tick on, as Linux did before 6.13. Setting a timer
//! again or deleting it takes its signal back if it is still pending (as
//! Linux since 6.13, which drops it when it is taken).
//!
//! The clocks: `CLOCK_REALTIME`, `CLOCK_MONOTONIC`, `CLOCK_BOOTTIME`,
//! `CLOCK_TAI` (the real-time clock here, Linux's offset 0 between them),
//! the alarm clocks with `CAP_WAKE_ALARM` (`EPERM` without, as Linux with
//! an RTC) as their base clocks, since nothing suspends; and the CPU-time
//! clocks of the caller's process and of its threads. The coarse and raw
//! clocks have no timers (`EOPNOTSUPP`, as Linux).
//!
//! A timer on a clock of time is a kernel timer (`timer.zig`) due at its
//! nanosecond of the monotonic clock, with no slack, as Linux's: never
//! early. The real-time clock is the monotonic clock and a fixed offset
//! (it cannot be set), so an absolute real-time timer is a monotonic
//! deadline too.
//!
//! A timer on a CPU-time clock hangs on the process's watch of its CPU
//! time (`process.zig`, `cpu_watch`): the process takes every tick while
//! it has one armed or waiting for its signal to be taken, and the tick
//! whose count reaches the earliest of them looks at them
//! (`cpuTimersDueLocked`) against the clock itself, so it is never early
//! either. When its signal is taken, the clock is estimated from the
//! watch's count since it fired (`delivered` holds no lock that would let
//! it read the clock), which is exact for the process's clock and an upper
//! bound for a thread's.
//!
//! ## Locking and lifetime
//!
//! A process's timers and their state are under its `signal_lock`, and
//! everything that changes them or sends their signal holds the
//! process-tree lock first: the kernel timer's callback (in the timer
//! interrupt), the tick that looks at the CPU-time timers, and the system
//! calls. Taking the signal (`delivered`) holds the signal lock alone,
//! and only sets the timer again. The callback may run on one CPU while
//! the timer is deleted on another: every arming of the kernel timer is
//! counted (`inflight`) and given back by the callback it leads to, as
//! the last thing it does, or by the cancel that keeps it from running;
//! a timer is freed once none is left, as `timerfd.zig` does.

const std = @import("std");

const abi = @import("abi");
const proc = @import("process.zig");
const thread = @import("thread.zig");
const signal = @import("signal.zig");
const timer = @import("timer.zig");
const clock = @import("clock.zig");
const cputime = @import("cputime.zig");
const heap = @import("heap.zig");
const ipi = @import("../arch/x86_64/ipi.zig");

const Process = proc.Process;

/// `sigev_notify`.
pub const SIGEV_SIGNAL = abi.SIGEV.SIGNAL;
pub const SIGEV_NONE = abi.SIGEV.NONE;
pub const SIGEV_THREAD = abi.SIGEV.THREAD;
pub const SIGEV_THREAD_ID = abi.SIGEV.THREAD_ID;

/// `si_code` of a timer's signal.
pub const SI_TIMER: i32 = -2;

/// The most overruns told (`DELAYTIMER_MAX`, Linux's `INT_MAX`).
pub const DELAYTIMER_MAX: i64 = std.math.maxInt(i32);

/// The highest signal number (`SIGRTMAX`).
const SIGRTMAX = 64;

/// What a timer's clock is: the monotonic clock (absolute times of the
/// real-time clock with `realtime`), or a CPU-time clock of the process
/// or of one of its threads (`thread`, its ID).
pub const Clock = union(enum) {
    time: struct { realtime: bool },
    cpu: struct { thread: ?u64, which: cputime.Which },
};

/// Whom a timer tells: its process, one of its threads, or nobody.
pub const Notify = enum { process, thread, none };

/// What `timer_create` was asked for (`struct sigevent`, checked).
pub const Event = struct {
    notify: Notify,
    /// `sigev_notify` as it was given (`/proc/<pid>/timers` shows it).
    sigev_notify: i32,
    signo: u32,
    /// `sigev_value`; with `value_is_id`, the timer's ID (`timer_create`
    /// given no `sigevent`).
    value: u64 = 0,
    value_is_id: bool = false,
    /// The thread for `SIGEV_THREAD_ID`.
    tid: u64 = 0,
};

const State = enum {
    /// Not set, or a one-shot timer that has expired.
    disarmed,
    /// Due at `expires`.
    armed,
    /// A repeating timer whose signal was sent and not yet taken: set
    /// again when it is (`delivered`).
    requeue,
};

pub const PosixTimer = struct {
    /// The next of its process's timers.
    next: ?*PosixTimer = null,
    process: *Process,
    id: i32,
    /// The clock as `timer_create` named it.
    clock_id: i32,
    clock: Clock,
    event: Event,

    state: State = .disarmed,
    /// When it expires next: the monotonic clock's nanoseconds, or for a
    /// CPU-time clock that clock's cycles.
    expires: u64 = 0,
    /// Between expirations, in the same units; 0: once.
    interval: u64 = 0,
    /// Expirations missed since the signal was last taken, less one (as
    /// Linux counts: the expiration that sent the signal is not one).
    overrun: i64 = -1,
    /// What the last signal taken said of them (`timer_getoverrun`).
    overrun_last: i32 = 0,
    /// Each setting's number: an arming of the kernel timer from an
    /// earlier one does nothing (it is in the kernel timer's `context`).
    gen: u64 = 0,
    /// For a CPU-time timer whose signal is waiting: its clock and the
    /// watch's count when it expired, to tell the clock from the count
    /// when the signal is taken.
    fired_clock: u64 = 0,
    fired_watch: u64 = 0,

    /// The signal's entry, queued while `queued_in` is set.
    entry: signal.Queued,
    /// Where `entry` is queued, and the pending signals it is among; null
    /// while it is not. Here and not in the entry: every other queued
    /// signal stays as small as before.
    queued_in: ?*signal.Queue = null,
    queued_bits: ?*std.atomic.Value(u64) = null,
    kernel_timer: timer.Timer = .{ .callback = fired },
    /// Armings of `kernel_timer` not yet given back (see the top).
    inflight: std.atomic.Value(u32) = .init(0),
    /// Deleted: no more expirations.
    dead: bool = false,
};

pub const Error = error{
    /// `RLIMIT_SIGPENDING` reached, or no memory (`EAGAIN`).
    Again,
    /// No such thread of the process for `SIGEV_THREAD_ID`, or no such
    /// CPU-time clock to have a timer on (`EINVAL`).
    Invalid,
};

/// The clock `id` names for a timer: `error.Invalid` for none, `error.
/// NotSupported` for a clock without timers, `error.Alarm` for an alarm
/// clock (the caller asks for `CAP_WAKE_ALARM`), and for a CPU-time
/// clock the clock with its thread not yet looked up (`own_tid` for the
/// caller's own).
pub fn clockOf(id: i32, own_pid: u64, own_tid: u64) error{ Invalid, NotSupported }!struct { clock: Clock, alarm: bool } {
    switch (id) {
        abi.CLOCK.REALTIME, abi.CLOCK.TAI => return .{ .clock = .{ .time = .{ .realtime = true } }, .alarm = false },
        abi.CLOCK.MONOTONIC, abi.CLOCK.BOOTTIME => return .{ .clock = .{ .time = .{ .realtime = false } }, .alarm = false },
        abi.CLOCK.REALTIME_ALARM => return .{ .clock = .{ .time = .{ .realtime = true } }, .alarm = true },
        abi.CLOCK.BOOTTIME_ALARM => return .{ .clock = .{ .time = .{ .realtime = false } }, .alarm = true },
        abi.CLOCK.MONOTONIC_RAW, abi.CLOCK.REALTIME_COARSE, abi.CLOCK.MONOTONIC_COARSE => return error.NotSupported,
        else => {},
    }
    // A clock of a descriptor (low bits 3: a PTP device's) has no timers
    // on Linux either.
    if (id < 0 and id & 7 == 3) return error.NotSupported;
    const c = cputime.decode(id) orelse return error.Invalid;
    if (c.thread) return .{ .clock = .{ .cpu = .{ .thread = if (c.pid == 0) own_tid else c.pid, .which = c.which } }, .alarm = false };
    // A timer on another process's CPU time is not done here (Linux has
    // them): its expirations would be counted in that process.
    if (c.pid != 0 and c.pid != own_pid) return error.Invalid;
    return .{ .clock = .{ .cpu = .{ .thread = null, .which = c.which } }, .alarm = false };
}

/// Whether `signo` may be a timer's signal (1 to `SIGRTMAX`).
pub fn validSignal(signo: i64) bool {
    return signo > 0 and signo <= SIGRTMAX;
}

fn findThreadLocked(p: *Process, tid: u64) ?*thread.Thread {
    var t = p.thread_list;
    while (t) |one| : (t = one.proc_next) if (one.id == tid) return one;
    return null;
}

fn findLocked(p: *Process, id: i32) ?*PosixTimer {
    var it = p.posix_timers;
    while (it) |pt| : (it = pt.next) if (pt.id == id) return pt;
    return null;
}

/// A new timer of `p` on `c`, telling `event`, not set: its ID. The
/// thread of `SIGEV_THREAD_ID` and of a thread's CPU-time clock must be
/// one of `p`'s (`error.Invalid`).
pub fn create(p: *Process, clock_id: i32, c: Clock, event: Event) Error!i32 {
    const pt = heap.allocator.create(PosixTimer) catch return error.Again;
    pt.* = .{ .process = p, .id = 0, .clock_id = clock_id, .clock = c, .event = event, .entry = .{ .info = .{} } };
    const tree = proc.tree_lock.acquire();
    defer proc.tree_lock.release(tree);
    const held = p.signal_lock.acquire();
    defer p.signal_lock.release(held);
    // Counted as a queued signal for as long as it is there, as Linux's
    // preallocated `sigqueue`.
    if (p.signals_queued >= p.other_limits[abi.RLIMIT.SIGPENDING].cur) {
        heap.allocator.destroy(pt);
        return error.Again;
    }
    const bad_thread = (event.notify == .thread and findThreadLocked(p, event.tid) == null) or
        (c == .cpu and c.cpu.thread != null and findThreadLocked(p, c.cpu.thread.?) == null);
    if (bad_thread) {
        heap.allocator.destroy(pt);
        return error.Invalid;
    }
    // The next ID not in use, from where the last one was given.
    var id = p.posix_timer_id;
    while (findLocked(p, id) != null) id = (id +% 1) & std.math.maxInt(i32);
    p.posix_timer_id = (id +% 1) & std.math.maxInt(i32);
    pt.id = id;
    if (event.value_is_id) pt.event.value = @as(u32, @bitCast(id));
    var info: signal.SigInfo = .{ .signo = @intCast(event.signo), .code = SI_TIMER };
    std.mem.writeInt(i32, info.fields[0..4], id, .little);
    std.mem.writeInt(u64, info.fields[8..16], pt.event.value, .little);
    pt.entry = .{ .info = info, .timer = pt };
    pt.next = p.posix_timers;
    p.posix_timers = pt;
    p.signals_queued += 1;
    return id;
}

/// A timer's setting as `timer_gettime` says it: the time to its next
/// expiration (0: not set) and its interval, in nanoseconds.
pub const Setting = struct { value: u64, interval: u64 };

/// Nanoseconds as cycles of the time-stamp counter, rounded up: a CPU-time
/// timer then never expires before its time in nanoseconds.
fn nsToCyclesUp(ns: u64) u64 {
    const hz = clock.cycleHz();
    if (hz == 0) return ns;
    const c = cputime.nsToCycles(ns, hz);
    return if (cputime.cyclesToNs(c, hz) < ns) c +| 1 else c;
}

fn toNs(pt: *const PosixTimer, v: u64) u64 {
    return if (pt.clock == .cpu) proc.cpuNs(v) else v;
}

/// What the CPU-time clock `c` of `p` reads now, in cycles; null for a
/// thread that has gone. Tree lock held.
fn cpuNowLocked(p: *Process, c: anytype) ?u64 {
    return proc.cpuClockLocked(p, c.thread, c.which);
}

/// The count of the watch a CPU-time timer on `which` goes by.
fn watchOf(p: *Process, which: cputime.Which) u64 {
    return if (which == .virt) p.watch_virt.load(.monotonic) else p.watch_prof.load(.monotonic);
}

/// What its clock reads now. Tree lock held.
fn nowLocked(pt: *PosixTimer) ?u64 {
    return switch (pt.clock) {
        .time => clock.nanos(),
        .cpu => |c| cpuNowLocked(pt.process, c),
    };
}

/// Move `expires` of a repeating timer past `now`, the expirations passed
/// counted as overruns (Linux's `hrtimer_forward`). Signal lock held.
fn forward(pt: *PosixTimer, now: u64) void {
    if (pt.interval == 0 or now < pt.expires) return;
    const n = (now - pt.expires) / pt.interval +| 1;
    pt.expires +|= n *| pt.interval;
    pt.overrun +|= @intCast(@min(n, std.math.maxInt(i64) / 2));
}

/// Arm the kernel timer for `expires`. Signal lock held, the kernel timer
/// not in the queue.
fn armLocked(pt: *PosixTimer) void {
    pt.kernel_timer.context = pt.gen;
    _ = pt.inflight.fetchAdd(1, .acquire);
    timer.addAt(&pt.kernel_timer, pt.expires);
}

/// Take the kernel timer out of the queue, if it is there. Signal lock held.
fn cancelLocked(pt: *PosixTimer) void {
    if (timer.cancel(&pt.kernel_timer)) _ = pt.inflight.fetchSub(1, .release);
}

fn settingLocked(pt: *PosixTimer) Setting {
    const interval = toNs(pt, pt.interval);
    if (pt.state == .disarmed) return .{ .value = 0, .interval = interval };
    const now = nowLocked(pt) orelse return .{ .value = 0, .interval = interval };
    // A repeating timer not running (its signal waits, or it tells
    // nobody) is moved past now, counting what it passes, as Linux's.
    if (pt.interval != 0 and (pt.state == .requeue or pt.event.notify == .none)) {
        forward(pt, now);
        if (pt.clock == .cpu) {
            pt.fired_clock = now;
            pt.fired_watch = watchOf(pt.process, pt.clock.cpu.which);
        }
    }
    const left = pt.expires -| now;
    // Due and its signal not yet sent: the least there is, as Linux tells it.
    if (left == 0) return .{ .value = if (pt.event.notify == .none) 0 else 1, .interval = interval };
    return .{ .value = @max(toNs(pt, left), 1), .interval = interval };
}

/// `timer_gettime`: what is left of timer `id` of `p` and its interval;
/// null if `p` has no such timer.
pub fn get(p: *Process, id: i32) ?Setting {
    const tree = proc.tree_lock.acquire();
    defer proc.tree_lock.release(tree);
    const held = p.signal_lock.acquire();
    defer p.signal_lock.release(held);
    return settingLocked(findLocked(p, id) orelse return null);
}

/// `timer_getoverrun`: the overruns the last signal of timer `id` of `p`
/// told; null if there is no such timer.
pub fn getOverrun(p: *Process, id: i32) ?i32 {
    const held = p.signal_lock.acquire();
    defer p.signal_lock.release(held);
    return (findLocked(p, id) orelse return null).overrun_last;
}

/// `timer_settime`: timer `id` of `p` set to expire after `value`
/// nanoseconds (at `value` on its clock with `absolute`) and every
/// `interval` after; `value` 0 stops it. Its signal, if still pending, is
/// taken back. Returns what it was; null if there is no such timer.
pub fn set(p: *Process, id: i32, value: u64, interval: u64, absolute: bool) ?Setting {
    const tree = proc.tree_lock.acquire();
    defer proc.tree_lock.release(tree);
    const pt, const before = blk: {
        const held = p.signal_lock.acquire();
        defer p.signal_lock.release(held);
        const pt = findLocked(p, id) orelse return null;
        const before = settingLocked(pt);
        pt.gen +%= 1;
        cancelLocked(pt);
        signal.unqueueTimerLocked(&pt.entry);
        pt.overrun = -1;
        pt.overrun_last = 0;
        if (value == 0) {
            pt.state = .disarmed;
            pt.interval = 0;
            break :blk .{ pt, before };
        }
        switch (pt.clock) {
            .time => |c| {
                const now = clock.nanos();
                pt.interval = interval;
                pt.expires = if (absolute) blk2: {
                    // The clock's time as the monotonic clock's: the two
                    // differ by a fixed offset (the real-time clock is not
                    // set).
                    const offset: u64 = if (c.realtime) @intCast(@max(clock.vdsoState().realtime_offset, 0)) else 0;
                    break :blk2 value -| offset;
                } else now +| value;
                pt.state = .armed;
                if (pt.event.notify != .none) armLocked(pt);
            },
            .cpu => |c| {
                pt.interval = nsToCyclesUp(interval);
                const target = nsToCyclesUp(value);
                pt.expires = if (absolute) target else (cpuNowLocked(p, c) orelse 0) +| target;
                pt.state = .armed;
            },
        }
        break :blk .{ pt, before };
    };
    if (pt.clock == .cpu) proc.cpuTimersChangedLocked(p);
    return before;
}

/// Take `pt` out of its process's list and stop it for good. Tree lock
/// and signal lock held; the caller waits for it (`finish`).
fn unlinkLocked(p: *Process, pt: *PosixTimer) void {
    var link = &p.posix_timers;
    while (link.*) |one| : (link = &one.next) {
        if (one != pt) continue;
        link.* = pt.next;
        break;
    }
    pt.next = null;
    pt.dead = true;
    pt.gen +%= 1;
    pt.state = .disarmed;
    cancelLocked(pt);
    signal.unqueueTimerLocked(&pt.entry);
    p.signals_queued -= 1;
}

/// Free a timer taken out of its list, once its kernel timer's callback,
/// if one is under way on another CPU, is done with it. No lock held.
fn finish(pt: *PosixTimer) void {
    while (pt.inflight.load(.acquire) != 0) {
        ipi.poll();
        std.atomic.spinLoopHint();
    }
    heap.allocator.destroy(pt);
}

/// `timer_delete`: timer `id` of `p` stopped and gone, with its signal if
/// that is still pending. False if there is no such timer.
pub fn delete(p: *Process, id: i32) bool {
    const pt = blk: {
        const tree = proc.tree_lock.acquire();
        defer proc.tree_lock.release(tree);
        const pt = inner: {
            const held = p.signal_lock.acquire();
            defer p.signal_lock.release(held);
            const pt = findLocked(p, id) orelse return false;
            unlinkLocked(p, pt);
            break :inner pt;
        };
        if (pt.clock == .cpu) proc.cpuTimersChangedLocked(p);
        break :blk pt;
    };
    finish(pt);
    return true;
}

/// Every timer of `p` deleted: it runs another program, or ends. No lock
/// held, no other thread of `p` left.
pub fn deleteAll(p: *Process) void {
    while (true) {
        const pt = blk: {
            const tree = proc.tree_lock.acquire();
            defer proc.tree_lock.release(tree);
            const pt = inner: {
                const held = p.signal_lock.acquire();
                defer p.signal_lock.release(held);
                const pt = p.posix_timers orelse return;
                unlinkLocked(p, pt);
                break :inner pt;
            };
            if (pt.clock == .cpu) proc.cpuTimersChangedLocked(p);
            break :blk pt;
        };
        finish(pt);
    }
}

/// Send the signal of `pt`, which has expired: false if it is thrown away
/// (ignored). A thread it is for that has gone gets nothing, and the
/// timer stops, as on Linux. Tree lock held, signal lock not.
fn sendLocked(p: *Process, pt: *PosixTimer) bool {
    const t: ?*thread.Thread = if (pt.event.notify == .thread) findThreadLocked(p, pt.event.tid) orelse return true else null;
    return signal.sendTimerLocked(p, t, &pt.entry);
}

/// A repeating timer whose signal was thrown away goes on: due next after
/// `now`, and no sooner than a tick on (a timer of a short interval
/// would otherwise take the CPU in interrupts), as Linux did before it
/// kept such timers aside. Signal lock held.
fn goOnIgnored(pt: *PosixTimer, now: u64) void {
    if (pt.dead or pt.state != .requeue) return;
    const least: u64 = switch (pt.clock) {
        .time => timer.NS_PER_TICK,
        .cpu => cputime.nsToCycles(timer.NS_PER_TICK, clock.cycleHz()),
    };
    forward(pt, if (pt.interval < least) now +| least else now);
    pt.state = .armed;
    if (pt.clock == .time) armLocked(pt);
}

/// The kernel timer's callback, in the timer interrupt.
fn fired(kt: *timer.Timer) void {
    const pt: *PosixTimer = @fieldParentPtr("kernel_timer", kt);
    const p = pt.process;
    {
        const tree = proc.tree_lock.acquire();
        defer proc.tree_lock.release(tree);
        expireLocked(p, pt, kt);
    }
    // Nothing of the timer's is touched after this.
    _ = pt.inflight.fetchSub(1, .release);
}

fn expireLocked(p: *Process, pt: *PosixTimer, kt: *timer.Timer) void {
    const now = clock.nanos();
    {
        const held = p.signal_lock.acquire();
        defer p.signal_lock.release(held);
        // Deleted; set again since this arming was taken out of the queue
        // to run (and armed anew, or not); or expired already.
        if (pt.dead or kt.armed or kt.context != pt.gen or pt.state != .armed) return;
        if (now < pt.expires) {
            // (Not before its time: the timer's interrupt came early.)
            armLocked(pt);
            return;
        }
        pt.state = if (pt.interval != 0) .requeue else .disarmed;
    }
    if (sendLocked(p, pt)) return;
    const held = p.signal_lock.acquire();
    defer p.signal_lock.release(held);
    goOnIgnored(pt, now);
}

/// The CPU-time timers of `p` that are due, their signals sent. From
/// the tick that found the watch's count at the earliest of them
/// (`process.cpuTimersDue`); tree lock held.
pub fn cpuTimersDueLocked(p: *Process) void {
    while (true) {
        const pt, const now = blk: {
            const held = p.signal_lock.acquire();
            defer p.signal_lock.release(held);
            var it = p.posix_timers;
            while (it) |pt| : (it = pt.next) {
                if (pt.clock != .cpu or pt.state != .armed or pt.event.notify == .none) continue;
                const now = cpuNowLocked(p, pt.clock.cpu) orelse continue;
                if (now < pt.expires) continue;
                pt.state = if (pt.interval != 0) .requeue else .disarmed;
                pt.fired_clock = now;
                pt.fired_watch = watchOf(p, pt.clock.cpu.which);
                break :blk .{ pt, now };
            }
            return;
        };
        if (!sendLocked(p, pt)) {
            const held = p.signal_lock.acquire();
            defer p.signal_lock.release(held);
            goOnIgnored(pt, now);
        }
    }
}

/// When the CPU-time timers of `p` want looking at, in counts of its
/// watch (`watch_prof`, `watch_virt`; `maxInt` for never), and whether
/// any is armed or waits for its signal to be taken (the watch is kept
/// on for it). Tree lock and signal lock held.
pub fn cpuTriggersLocked(p: *Process) struct { prof: u64, virt: u64, active: bool } {
    var prof: u64 = std.math.maxInt(u64);
    var virt: u64 = std.math.maxInt(u64);
    var active = false;
    var it = p.posix_timers;
    while (it) |pt| : (it = pt.next) {
        if (pt.clock != .cpu or pt.event.notify == .none) continue;
        if (pt.state == .requeue) active = true;
        if (pt.state != .armed) continue;
        active = true;
        const c = pt.clock.cpu;
        const now = cpuNowLocked(p, c) orelse continue;
        // The clock moves no faster than the watch's count: it is due no
        // sooner than the count has moved as far.
        const at = watchOf(p, c.which) +| (pt.expires -| now);
        if (c.which == .virt) virt = @min(virt, at) else prof = @min(prof, at);
    }
    return .{ .prof = prof, .virt = virt, .active = active };
}

/// The signal of `pt` is taken, with `info` (its `siginfo`, filled in
/// here): a repeating timer is set for its next expiration after now, and
/// what it missed is told (`si_overrun`). Signal lock held (and no
/// other: the CPU-time clock is told from the watch's count).
pub fn delivered(pt: *PosixTimer, info: *signal.SigInfo) void {
    var overrun: i32 = 0;
    if (pt.state == .requeue and !pt.dead) {
        const p = pt.process;
        switch (pt.clock) {
            .time => {
                forward(pt, clock.nanos());
                pt.state = .armed;
                armLocked(pt);
            },
            .cpu => |c| {
                const watch = watchOf(p, c.which);
                const now = pt.fired_clock +| (watch -| pt.fired_watch);
                forward(pt, now);
                pt.state = .armed;
                // Looked at again when the count has moved as far (the
                // watch is on: a timer waiting for its signal keeps it so).
                const at = watch +| (pt.expires -| now);
                const next = if (c.which == .virt) &p.next_virt else &p.next_prof;
                if (at < next.load(.monotonic)) next.store(at, .monotonic);
            },
        }
        pt.overrun_last = @intCast(@min(@max(pt.overrun, 0), DELAYTIMER_MAX));
        pt.overrun = -1;
        overrun = pt.overrun_last;
    }
    std.mem.writeInt(i32, info.fields[4..8], overrun, .little);
}

/// `/proc/<pid>/timers`: each timer of `p` as Linux shows it, added to `out`.
pub fn describe(p: *Process, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
    const held = p.signal_lock.acquire();
    defer p.signal_lock.release(held);
    var it = p.posix_timers;
    while (it) |pt| : (it = pt.next) {
        const kind = switch (pt.event.sigev_notify & ~@as(i32, SIGEV_THREAD_ID)) {
            SIGEV_NONE => "none",
            SIGEV_THREAD => "thread",
            else => "signal",
        };
        const thread_id = pt.event.sigev_notify & SIGEV_THREAD_ID != 0;
        try out.print(heap.allocator, "ID: {d}\nsignal: {d}/{x:0>16}\nnotify: {s}/{s}.{d}\nClockID: {d}\n", .{
            pt.id,                           pt.event.signo,
            pt.event.value,                  kind,
            if (thread_id) "tid" else "pid", if (thread_id) pt.event.tid else p.pid,
            pt.clock_id,
        });
    }
}

/// Timers armed in the kernel's timer queues for POSIX timers (for tests:
/// a deleted timer leaves none).
pub fn pendingKernelTimers() usize {
    return timer.pendingOf(fired, null);
}
