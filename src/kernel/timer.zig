//! Kernel timers, due at a nanosecond of the monotonic clock.
//!
//! A timer is due at a value of `clock.nanos` and fires there, as Linux's
//! high-resolution timers do: each CPU keeps its own timers (the ones
//! armed on it, `Base`), in a queue ordered by deadline
//! (`sync/timer_queue.zig`), and its timer interrupt is one-shot, set for
//! the first of them or for its tick, whichever comes first (`arm`). The
//! tick (`NS_PER_TICK`) is only one of the deadlines: it counts the
//! running thread's slice, and comes only while the CPU runs threads that
//! share it (every `ALONE_SAMPLE_NS` while a program runs alone, none
//! while it idles). A CPU with nothing to run and no timer due takes no
//! timer interrupt at all (CPU 0 one a second).
//!
//! Waits a program asks for end at their time and the calling thread's
//! timer slack after it (`slackNs`; Linux's default, 50 µs), not earlier:
//! the slack is what Linux gives itself to put wake-ups together, and a
//! kernel that woke more precisely would only take more interrupts.
//!
//! Callbacks run in the timer interrupt of the CPU the timer was armed
//! on, with interrupts off and no timer lock held: they must be short and
//! must not block. Waking a thread is the usual thing to do, and they may
//! arm and cancel timers.
//!
//! With several CPUs a callback can run on one CPU while the thread that
//! armed the timer runs on another (it was woken there). A timer that
//! lives in a waiting thread's stack frame therefore needs `WakeTimer`,
//! which makes the waiter stay until the callback is done with it
//! (`docs/locking.md`).
//!
//! Timers in ticks (`add`, `set`, `sleepTicks`) are for the kernel's own
//! periodic work: a timeout of `n` ticks fires at the n-th tick boundary
//! of the clock from now, which is between `n - 1` and `n` tick periods
//! away; `sleepTicks` adds one so that a sleep is never shorter than
//! asked. A timer at a nanosecond (`addAt`, `setAt`, `blockUntil`,
//! `sleepUntil`) fires at it.

const std = @import("std");

const thread = @import("thread.zig");
const timer_queue = @import("sync/timer_queue.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const assert = @import("debug/assert.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const ipi = @import("../arch/x86_64/ipi.zig");
const clock = @import("clock.zig");
const percpu = @import("../arch/x86_64/percpu.zig");
const apic = @import("../arch/x86_64/apic.zig");
const profile = @import("profile.zig");
const backtrace = @import("debug/backtrace.zig");

pub const Timer = timer_queue.Timer;

/// Timer interrupts per second while threads share a CPU.
pub const HZ = 100;
/// Nanoseconds per tick.
pub const NS_PER_TICK = 1_000_000_000 / HZ;

/// Linux's default timer slack (`PR_SET_TIMERSLACK`): how much later than
/// asked a program's wait may end, for wake-ups to come together.
pub const DEFAULT_SLACK_NS: u64 = 50_000;

/// One CPU's timers: those armed on it, fired by its timer interrupt.
const Base = struct {
    lock: SpinLock = .{ .rank = .timer },
    queue: timer_queue.Queue = .{},
};

var bases: [percpu.MAX_CPUS]Base = @splat(.{});

/// The tick `tick` last ran the timers for (for the panic report).
var ticks: u64 = 0;

/// Ticks since boot: the monotonic clock, in ticks.
pub fn now() u64 {
    return clock.nanos() / NS_PER_TICK;
}

/// Whether a CPU that runs a thread alone takes no tick (`arm`). Tests
/// that need the timer to interrupt running programs turn it off.
pub var no_tick_when_alone: bool = true;

/// Longest CPU 0 waits with nothing to do before its timer comes anyway
/// (`arm`): something in the system still looks at the clock now and then
/// (the test kernel's watchdog).
const IDLE_MAX_NS: u64 = 1_000_000_000;

/// How often the timer comes while a program runs alone on a CPU (no
/// tick otherwise): often enough for its user and system time to be
/// told apart, a tenth of the ticks it would take otherwise.
pub const ALONE_SAMPLE_NS: u64 = 100_000_000;

/// An interrupt this soon before the tick is due counts as the tick
/// (`tick`): in count mode the timer may come a little early, its rate
/// measured against another clock.
const TICK_EARLY_NS: u64 = 100_000;

/// The base of the running CPU, where a timer armed now goes; CPU 0's
/// this early in boot that there are no CPUs yet.
fn ownBase() *Base {
    const c = percpu.currentIfReady() orelse return &bases[0];
    return &bases[c.id];
}

fn baseOf(q: *timer_queue.Queue) *Base {
    return @fieldParentPtr("queue", q);
}

/// Set this CPU's timer (one-shot) to fire next: at the first of its
/// timers' deadlines and its tick, whichever comes first. The tick comes
/// every `NS_PER_TICK` while it runs threads that share it (the scheduler
/// counts its slices in ticks), every `ALONE_SAMPLE_NS` while a program
/// runs alone on it, and not at all while it idles or a kernel thread
/// runs alone; with neither a tick nor a timer due its timer is stopped
/// (CPU 0's comes within `IDLE_MAX_NS`). Interrupts off.
pub fn arm(mode: enum { running, idle }) void {
    const c = percpu.current();
    // A thread that runs alone here, with nothing waiting for this CPU or
    // to be taken over by it, needs no slices counted: no tick, as when
    // idle (Linux's `nohz_full`), until a thread comes to wait
    // (`thread.pushOn` interrupts this CPU, and `wakeUp` sets it again).
    // Not where the profiler samples at every tick.
    // A program's whose CPU time has timers or a limit on it takes every
    // tick: they are looked at there (`thread.sampleCpuTime`).
    const alone = mode == .running and !profile.enabled and @atomicLoad(bool, &no_tick_when_alone, .monotonic) and thread.runsAlone(c) and !thread.cpuTimeWatched(c);
    // A program alone still has its time sampled, every `ALONE_SAMPLE_NS`,
    // for its user and system time to be told apart (`cputime.zig`).
    const sampled = alone and thread.runsProgram(c);
    @atomicStore(bool, &c.tickless, alone, .seq_cst);
    if (alone) {
        // Look again: a thread may have come to wait meanwhile, and its
        // waker may not have seen this CPU as tickless yet.
        if (!thread.runsAlone(c)) {
            @atomicStore(bool, &c.tickless, false, .seq_cst);
            return arm(.running);
        }
    }
    const period: ?u64 = if (mode == .running and !alone) NS_PER_TICK else if (sampled) ALONE_SAMPLE_NS else null;
    const t = clock.nanos();
    // The tick stays where it was set (a timer's interrupt in between
    // does not put it off), unless it is to come sooner now; one that is
    // due already comes at once (`tick` counts it).
    if (period) |p| {
        if (c.tick_due > t + p) c.tick_due = t + p;
    } else c.tick_due = std.math.maxInt(u64);
    var set_for = c.tick_due;
    if (c.id == 0 and period == null) set_for = t + IDLE_MAX_NS;
    // The end of the running thread's preempt window (set when a
    // preemption is asked for, `thread.preemptForWoken`): an interrupt
    // then lets a thread woken within the window take the CPU over, rather
    // than its waiting for the tick.
    set_for = @min(set_for, c.preempt_due);
    const b = &bases[c.id];
    {
        const held = b.lock.acquire();
        defer b.lock.release(held);
        // One that has passed already is set for at once, and said to be
        // set for that deadline all the same: what the kernel set the
        // timer for is its own, how much later the interrupt comes the
        // host's (`PerCpu.timer_came_for`).
        if (b.queue.first()) |first| set_for = @min(set_for, first.deadline);
        // Said with the lock held: whoever adds a timer here holds it too.
        @atomicStore(u64, &c.timer_deadline, set_for, .seq_cst);
    }
    if (set_for == std.math.maxInt(u64)) {
        apic.timerStop();
    } else {
        apic.timerOneShot(if (set_for <= t) 1_000 else set_for - t);
    }
}

/// Arm `timer` to fire `delay` ticks from now (at least one), at a tick
/// boundary of the clock. It must not be armed, and must stay valid until
/// it fires or is cancelled.
pub fn add(timer: *Timer, delay: u64) void {
    addAt(timer, (now() + @max(delay, 1)) * NS_PER_TICK);
}

/// Arm `timer` to fire at `deadline`, nanoseconds of the monotonic clock
/// (`clock.nanos`); one that has passed fires at once. On the calling
/// CPU, whose interrupt runs its callback. It must not be armed, and must
/// stay valid until it fires or is cancelled (`cancel`).
pub fn addAt(timer: *Timer, deadline: u64) void {
    const b = ownBase();
    const held = b.lock.acquire();
    defer b.lock.release(held);
    assert.check(.timer, !timer.armed, "arming a timer that is already armed", .{});
    addLocked(b, timer, deadline);
}

/// `timer` fires `delay` ticks from now (at least one), whether or not it
/// was armed: `cancel` and `add` in one. For a timer set again and again
/// (TCP's, at each round of its thread). If the callback has started (see
/// `cancel`), it may still be running when this returns.
pub fn set(timer: *Timer, delay: u64) void {
    setAt(timer, (now() + @max(delay, 1)) * NS_PER_TICK);
}

/// `timer` fires at `deadline` (as `addAt`), whether or not it was armed.
/// Armed on this CPU already, it is moved with the lock held throughout,
/// and this CPU's timer is not set anew unless the first deadline came
/// sooner.
pub fn setAt(timer: *Timer, deadline: u64) void {
    const b = ownBase();
    {
        const held = b.lock.acquire();
        defer b.lock.release(held);
        if (!timer.armed or timer.queue == &b.queue) {
            _ = b.queue.cancel(timer);
            return addLocked(b, timer, deadline);
        }
    }
    // Armed on another CPU: out of there first.
    _ = cancel(timer);
    addAt(timer, deadline);
}

/// Put `timer` in `b`'s queue, due at `deadline`, with its lock held;
/// every timer is armed through here. If it is the first now and `b` is
/// this CPU's, this CPU's timer comes by its deadline (set anew if it
/// would come later).
fn addLocked(b: *Base, timer: *Timer, deadline: u64) void {
    b.queue.add(timer, deadline);
    if (b.queue.first() != timer or !apic.timerReady()) return;
    const me = percpu.currentIfReady() orelse return;
    if (b != &bases[me.id] or deadline >= me.timer_deadline) return;
    const t = clock.nanos();
    me.timer_deadline = deadline; // (as `arm`: one due already, for its deadline)
    apic.timerOneShot(if (deadline <= t) 1_000 else deadline - t);
}

/// The interrupt that wakes a CPU (`ipi.wake`): one that ran a thread
/// alone without a tick sets its timer anew, a thread having come to
/// share it. (One that halted does so when its halt ends.)
pub fn wakeUp() void {
    const c = percpu.currentIfReady() orelse return;
    if (@atomicLoad(bool, &c.tickless, .seq_cst) and apic.timerReady()) arm(.running);
}

/// Disarm `timer`. Returns true if it was still pending: its callback will
/// not run. Returns false if it was never armed, or if it has been taken
/// out of the queue to fire: then its callback has started, and with
/// several CPUs it may still be running. Whoever owns the timer's memory
/// must then wait for the callback before letting the memory go
/// (`WakeTimer.finish`). A timer cancelled on the CPU it was armed on,
/// that CPU's timer set for it, has that timer set anew: it costs no
/// interrupt.
pub fn cancel(timer: *Timer) bool {
    while (true) {
        const q = @atomicLoad(?*timer_queue.Queue, &timer.queue, .acquire) orelse return false;
        const b = baseOf(q);
        const flags = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(flags);
        var again = false;
        var reset = false;
        {
            const held = b.lock.acquire();
            defer b.lock.release(held);
            // Moved meanwhile (fired and armed again elsewhere): look again.
            if (timer.queue != q) {
                again = true;
            } else {
                const deadline = timer.deadline;
                const was_first = b.queue.first() == timer;
                _ = b.queue.cancel(timer);
                if (was_first and apic.timerReady()) {
                    if (percpu.currentIfReady()) |me| reset = b == &bases[me.id] and me.timer_deadline == deadline;
                }
            }
        }
        if (again) continue;
        if (reset and !percpu.current().in_idle) arm(.running);
        return true;
    }
}

/// For a panic report: the time in ticks and the first timers due on each
/// CPU, printed with `print`. Takes no lock (the other CPUs are stopped): a
/// clock that stopped advancing shows here, with timers due long ago still
/// waiting.
pub fn dumpForPanic(comptime print: fn (comptime []const u8, anytype) void) void {
    const t = clock.nanos();
    print("timers: tick {d}, {d} pending\n", .{ ticks, countAll() });
    for (0..@max(percpu.count(), 1)) |i| {
        const b = &bases[i];
        // The earliest, and the ones right under it in the heap (each
        // later than it, in no order among themselves).
        const first = b.queue.first() orelse continue;
        print("  CPU {d}: {d} pending, lock {s}\n", .{ i, b.queue.count(), if (b.lock.isHeld()) "held" else "free" });
        // Every one, in the heap's order (a parent before its children),
        // up to `REPORT_TIMERS`: whose it is, by its callback, and the
        // thread a `WakeTimer` wakes.
        var at: ?*Timer = first;
        var n: usize = 0;
        while (at) |one| {
            n += 1;
            if (n > REPORT_TIMERS) {
                print("    ...\n", .{});
                break;
            }
            const in_us = @divTrunc(@as(i64, @intCast(one.deadline)) - @as(i64, @intCast(t)), 1000);
            const name = if (backtrace.symbolize(@intFromPtr(one.callback))) |s| s.name else "?";
            if (one.callback == WakeTimer.fire) {
                const th: *const thread.Thread = @ptrFromInt(one.context);
                print("    due in {d} us: wakes thread {d}\n", .{ in_us, th.id });
            } else print("    due in {d} us: {s}, 0x{x}\n", .{ in_us, name, one.context });
            at = heapNext(first, one);
        }
    }
}

/// How many timers a panic report shows for each CPU.
const REPORT_TIMERS = 24;

/// The timer after `t` in a walk of the heap under `root` (a timer's
/// children before its later siblings), or null at the end. A first
/// child's `prev` is its parent; any other's, the sibling before it.
fn heapNext(root: *const Timer, t: *Timer) ?*Timer {
    if (t.child) |c| return c;
    var x = t;
    while (x != root) {
        if (x.next) |s| return s;
        // Up to the parent: back over the siblings before it.
        var y = x;
        while (y.prev) |p| {
            if (p.child == y) break;
            y = p;
        }
        x = y.prev orelse return null;
    }
    return null;
}

/// Every CPU's timers, without their locks (a panic report).
fn countAll() usize {
    var n: usize = 0;
    for (0..@max(percpu.count(), 1)) |i| n += bases[i].queue.count();
    return n;
}

/// Number of timers pending, on all CPUs.
pub fn pending() usize {
    var n: usize = 0;
    for (0..@max(percpu.count(), 1)) |i| {
        const held = bases[i].lock.acquire();
        defer bases[i].lock.release(held);
        n += bases[i].queue.count();
    }
    return n;
}

/// Number of timers pending with this callback (and context, if given).
/// For tests, whose own timers are counted among those of the rest of
/// the kernel: a committer's, the page cache's, NVMe's, TCP's come and
/// go meanwhile (`pending` alone counts them too).
pub fn pendingOf(callback: *const fn (*Timer) void, context: ?usize) usize {
    var n: usize = 0;
    for (0..@max(percpu.count(), 1)) |i| {
        const held = bases[i].lock.acquire();
        defer bases[i].lock.release(held);
        n += bases[i].queue.countOf(callback, context);
    }
    return n;
}

/// Number of `WakeTimer`s pending that wake `t` (for tests: a wait with
/// a timeout that has returned leaves none).
pub fn pendingWakeTimersOf(t: *const thread.Thread) usize {
    return pendingOf(WakeTimer.fire, @intFromPtr(t));
}

/// Run this CPU's timers that are due, earliest first. Called from the
/// timer interrupt, before the scheduler's tick, so a thread a timer
/// wakes can be chosen right away. Returns whether this interrupt is the
/// CPU's tick (`arm`), which the scheduler counts, or came for a timer
/// only.
pub fn tick() bool {
    var is_tick = false;
    const b = ownBase();
    if (percpu.currentIfReady()) |c| {
        c.ticks += 1;
        // What this interrupt was set for, before a callback sets it anew.
        c.timer_came_for = c.timer_deadline;
        const t = clock.nanos();
        if (t + TICK_EARLY_NS >= c.tick_due) {
            is_tick = true;
            c.sched_ticks += 1;
            c.tick_due = std.math.maxInt(u64); // `arm` sets the next
        }
        // The preempt window's end has come (`thread.armPreemptWindow` set it):
        // it has had its interrupt, and `arm` no longer brings the next one
        // forward to it.
        if (t >= c.preempt_due) c.preempt_due = std.math.maxInt(u64);
    }
    var held = b.lock.acquire();
    const t = clock.nanos();
    ticks = t / NS_PER_TICK;
    while (b.queue.popExpired(t)) |timer| {
        // Not under the lock: the callback may arm timers itself.
        b.lock.release(held);
        timer.callback(timer);
        held = b.lock.acquire();
    }
    b.lock.release(held);
    return is_tick;
}

/// Ticks needed to cover `ms` milliseconds, rounded up.
pub fn msToTicks(ms: u64) u64 {
    return (ms * HZ + 999) / 1000;
}

/// The calling thread's timer slack (`PR_SET_TIMERSLACK`).
pub fn slackNs() u64 {
    return @atomicLoad(u64, &thread.current().timer_slack_ns, .monotonic);
}

/// The deadline of a wait a program asked for, `ns` from now: then, and
/// the calling thread's timer slack after it. 0 is no wait: now.
pub fn userDeadline(ns: u64) u64 {
    const t = clock.nanos();
    return if (ns == 0) t else t +| ns +| slackNs();
}

/// A timer that wakes a thread, made to live in that thread's stack frame.
///
/// The callback sets `fired`, wakes the thread, and sets `finished` as the
/// last thing it does. The thread loops on `fired` (or on whatever else
/// ends its wait) and calls `finish` before it returns; `finish` does not
/// return while the callback can still touch the timer or the thread.
///
/// Two flags, because one cannot do both jobs: a flag set before the wake
/// lets the thread leave, and even exit, while the callback is still about
/// to wake it; a flag set after the wake can be found unset by the woken
/// thread, which then sleeps again with nobody left to wake it
/// (`tests/models/timeout.zig` shows both).
pub const WakeTimer = struct {
    timer: Timer,
    fired: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),

    /// A timer that wakes `t`. Arm it with `timer.add(&w.timer, delay)`
    /// or `timer.addAt(&w.timer, deadline)`.
    pub fn init(t: *thread.Thread) WakeTimer {
        return .{ .timer = .{ .callback = fire, .context = @intFromPtr(t) } };
    }

    fn fire(timer: *Timer) void {
        const self: *WakeTimer = @fieldParentPtr("timer", timer);
        self.fired.store(true, .release);
        // The thread is still there: it does not leave before `finished`.
        thread.wake(@ptrFromInt(timer.context));
        self.finished.store(true, .release); // nothing of the waiter's is touched after this
    }

    /// True once time is up.
    pub fn hasFired(self: *const WakeTimer) bool {
        return self.fired.load(.acquire);
    }

    /// Disarm the timer, or, if its callback has already started, wait
    /// until the callback is done. Must be called once the timer has been
    /// armed, before the `WakeTimer` goes out of scope. The callback is a
    /// few instructions in an interrupt handler on another CPU, so the
    /// wait is a short spin. The caller may hold its condition's lock (the
    /// callback takes only the scheduler lock) but not the scheduler lock.
    pub fn finish(self: *WakeTimer) void {
        if (cancel(&self.timer)) return;
        // With interrupts off this is a loop that waits, so it does the
        // requests of other CPUs meanwhile (`ipi.zig`): the CPU running the
        // callback may be waiting for one this CPU has to answer.
        while (!self.finished.load(.acquire)) {
            ipi.poll();
            std.atomic.spinLoopHint();
        }
    }
};

/// Block the calling thread until `ctx.done()` is true, a signal comes or
/// the process ends (`interrupted`), or the clock reaches `deadline`
/// (nanoseconds, `clock.nanos`; null: no deadline). Whoever makes `done`
/// true wakes the thread (`thread.wake`); it is looked at again after
/// every wake-up.
pub fn blockUntil(deadline: ?u64, ctx: anytype) enum { done, timed_out, interrupted } {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    var sleeper = WakeTimer.init(thread.current());
    if (deadline) |d| {
        if (clock.nanos() >= d) return if (ctx.done()) .done else .timed_out;
        addAt(&sleeper.timer, d);
    }
    defer if (deadline != null) sleeper.finish();
    while (true) {
        if (ctx.done()) return .done;
        if (thread.interrupted()) return .interrupted;
        if (deadline != null and sleeper.hasFired()) return .timed_out;
        thread.block();
    }
}

/// Block the calling thread for at least `n` tick periods. Other threads
/// run meanwhile; if none is ready the CPU idles. Not for interrupt
/// handlers.
pub fn sleepTicks(n: u64) void {
    // (`sleepUntil` with the deadline at a tick boundary, as `add` has it.)
    sleepUntil((now() + n + 1) * NS_PER_TICK);
}

/// Block the calling thread until the clock reaches `deadline`
/// (nanoseconds, `clock.nanos`). Not for interrupt handlers.
pub fn sleepUntil(deadline: u64) void {
    var sleeper = WakeTimer.init(thread.current());
    // Interrupts stay off from here on, as `block` wants. If the timer
    // fires before the thread blocks, the wake-up leaves a permit.
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    addAt(&sleeper.timer, deadline);
    // An unrelated wake-up may end `block` early; only the timer ends the sleep.
    while (!sleeper.hasFired()) thread.block();
    sleeper.finish();
}

/// Like `sleepTicks`, for a sleep a program asked for: it ends early if
/// the calling thread's process is ending. Returns true if the whole time
/// passed.
pub fn sleepTicksKillable(n: u64) bool {
    return sleepUntilKillable((now() + n + 1) * NS_PER_TICK);
}

/// Like `sleepUntil`, for a sleep a program asked for: it ends early if a
/// signal comes or the process is ending (`thread.interrupted`). Returns
/// true if the clock reached `deadline`.
pub fn sleepUntilKillable(deadline: u64) bool {
    var sleeper = WakeTimer.init(thread.current());
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    addAt(&sleeper.timer, deadline);
    while (!sleeper.hasFired() and !thread.interrupted()) thread.block();
    sleeper.finish();
    return sleeper.hasFired();
}

/// Block the calling thread for at least `ms` milliseconds.
pub fn sleepMs(ms: u64) void {
    sleepTicks(msToTicks(ms));
}
