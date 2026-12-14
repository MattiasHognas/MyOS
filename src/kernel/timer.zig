//! Kernel time in ticks, and timeouts.
//!
//! Time in ticks is the monotonic clock (`clock.zig`) in units of
//! `NS_PER_TICK`, so it goes on while no timer interrupt comes. The timer
//! interrupt of every CPU calls `tick`, which runs the callbacks of the
//! timers that are due (`sync/timer_queue.zig` keeps them, the earliest first). A CPU
//! with nothing to run takes no timer interrupts (`thread.idleOnce`), but
//! CPU 0 has one at the first timer's deadline (`idleNs`), and a timer
//! armed while it waits so wakes it to look again (`add`). Sleeping, waits with a
//! timeout and (later) driver and network timeouts are built on this.
//!
//! Callbacks run in the timer interrupt, with interrupts off and the timer
//! lock released: they must be short and must not block. Waking a thread is
//! the usual thing to do, and they may arm and cancel timers.
//!
//! With several CPUs a callback can run on one CPU while the thread that
//! armed the timer runs on another. A timer that lives in a waiting
//! thread's stack frame therefore needs `WakeTimer`, which makes the waiter
//! stay until the callback is done with it (`docs/locking.md`).
//!
//! Resolution is one tick (10 ms). A timeout of `n` ticks fires at the
//! n-th tick boundary from now, which is between `n - 1` and `n` tick
//! periods away; `sleepTicks` adds one so that a sleep is never shorter
//! than asked.
//!
//! Every CPU's timer is one-shot (`arm`): set at each interrupt for the
//! first timer's deadline and at most a tick away while the CPU runs
//! threads, so that timers fire at their boundary and slices are counted;
//! for the first deadline only on CPU 0 when it idles, and for nothing on
//! the others. Arming a timer that is now the first sets the arming CPU's
//! timer anew if it would come later, and wakes CPU 0 if it idles.

const std = @import("std");
const ipi = @import("../arch/x86_64/ipi.zig");

const thread = @import("thread.zig");
const timer_queue = @import("sync/timer_queue.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const assert = @import("debug/assert.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const clock = @import("clock.zig");
const percpu = @import("../arch/x86_64/percpu.zig");
const apic = @import("../arch/x86_64/apic.zig");
const profile = @import("profile.zig");
const backtrace = @import("debug/backtrace.zig");

pub const Timer = timer_queue.Timer;

/// Timer interrupts per second.
pub const HZ = 100;
/// Nanoseconds per tick.
pub const NS_PER_TICK = 1_000_000_000 / HZ;

var lock: SpinLock = .{ .rank = .timer };
var queue: timer_queue.Queue = .{};
/// The tick `tick` last ran the timers for (for the panic report).
var ticks: u64 = 0;

/// Ticks since boot: the monotonic clock, in ticks.
pub fn now() u64 {
    return clock.nanos() / NS_PER_TICK;
}

/// Whether a CPU that runs a thread alone takes no tick (`arm`). Tests
/// that need the timer to interrupt running programs turn it off.
pub var no_tick_when_alone: bool = true;

/// Longest a CPU waits with nothing to do before its timer comes anyway
/// (`idleNs`).
const IDLE_MAX_NS: u64 = 1_000_000_000;

/// How often the timer comes while a program runs alone on a CPU (no
/// tick otherwise): often enough for its user and system time to be
/// told apart, a tenth of the ticks it would take otherwise.
pub const ALONE_SAMPLE_NS: u64 = 100_000_000;

/// Set this CPU's timer (one-shot) to fire next: when the first kernel
/// timer is due, and at most a tick from now while it runs threads (the
/// scheduler counts its slices in ticks) or `IDLE_MAX_NS` while it idles.
/// A CPU that idles and is not CPU 0 is set for nothing (`stop`): CPU 0
/// keeps the timers. Interrupts off.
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
    if ((mode == .idle or alone) and c.id != 0 and !sampled) {
        c.timer_deadline = std.math.maxInt(u64);
        apic.timerStop();
        return;
    }
    const most: u64 = if (mode == .running and !alone) NS_PER_TICK else if (sampled) ALONE_SAMPLE_NS else IDLE_MAX_NS;
    const t = clock.nanos();
    var ns = most;
    {
        const held = lock.acquire();
        defer lock.release(held);
        // What it is set for: the first deadline, if that comes within
        // `most`. One that has passed already is set for at once, and
        // said to be set for that deadline all the same: what the kernel
        // set the timer for is its own, how much later the interrupt
        // comes the host's (`PerCpu.timer_came_for`).
        var set_for = t + most;
        if (queue.first()) |first| {
            const due = first.deadline * NS_PER_TICK;
            if (due <= t + most) set_for = due;
            ns = if (due <= t) 1_000 else @min(due - t, most);
        }
        // Said with the lock still held: whoever adds a timer holds it
        // too, so it either was in the queue for this to see, or finds
        // what this CPU's timer is being set for (`addLocked`, which
        // interrupts CPU 0 only if that is too late).
        @atomicStore(u64, &c.timer_deadline, set_for, .seq_cst);
    }
    apic.timerOneShot(ns);
}

/// Arm `timer` to fire `delay` ticks from now (at least one). It must not
/// be armed, and must stay valid until it fires or is cancelled.
pub fn add(timer: *Timer, delay: u64) void {
    const held = lock.acquire();
    defer lock.release(held);
    assert.check(.timer, !timer.armed, "arming a timer that is already armed", .{});
    addLocked(timer, now() + @max(delay, 1));
}

/// `timer` fires `delay` ticks from now (at least one), whether or not it
/// was armed: `cancel` and `add` in one, with the lock held throughout.
/// For a timer set again and again (TCP's, at each round of its thread):
/// cancelled and then added, it was out of the queue for a moment, and
/// CPU 0, setting its own timer just then, set it for whatever came
/// after and had to be interrupted for the next `add`. If the callback
/// has started (see `cancel`), it may still be running when this returns.
pub fn set(timer: *Timer, delay: u64) void {
    const held = lock.acquire();
    defer lock.release(held);
    _ = queue.cancel(timer);
    addLocked(timer, now() + @max(delay, 1));
}

/// Put `timer` in the queue, due at tick `deadline`, with the lock held;
/// every timer is armed through here. If it is the first now: this CPU's
/// timer comes by its deadline (set anew if it would come later); and if
/// CPU 0 waits with nothing to do, its timer is set for later (or not at
/// all), so it is woken to set it anew.
fn addLocked(timer: *Timer, deadline: u64) void {
    queue.add(timer, deadline);
    if (queue.first() != timer or !apic.timerReady()) return;
    const due = deadline * NS_PER_TICK;
    if (percpu.currentIfReady()) |me| {
        if (due < me.timer_deadline) {
            const t = clock.nanos();
            const ns = if (due <= t) 1_000 else due - t;
            me.timer_deadline = due; // (as `arm`: one due already, for its deadline)
            apic.timerOneShot(ns);
        }
    }
    if (percpu.count() > 0) {
        const zero = percpu.get(0);
        // Only if its timer is set for later than this one: CPU 0 says
        // what its timer is set for with this lock held (`arm`), so what
        // is read here is what it will be woken by, whether it idles,
        // runs a thread alone or counts slices. (It used to be
        // interrupted for every new first timer while it idled or ran
        // alone, also with its timer already set early enough, and each
        // such interrupt sets the timer anew: with TCP's thread at its
        // rounds every few microseconds, each of which sets TCP's timer
        // again, CPU 0 did nothing else until that timer's deadline had
        // passed, and a program on it stood still for 40 ms at a time, or
        // for a whole probe of a closed window. 2026-11-30, the tests'
        // poker of TCP's thread; once in CI for more than 90 s.) This CPU
        // stops its own timer when it idles, so without CPU 0 the timer
        // came up to a second late (a keepalive probe, in the four-CPU
        // tests).
        const later = @atomicLoad(u64, &zero.timer_deadline, .seq_cst) > due;
        if (later and percpu.currentIfReady() != zero) {
            _ = zero_woken.fetchAdd(1, .monotonic);
            ipi.wake(zero);
        }
    }
}

/// How often CPU 0 was interrupted to set its timer for a new first
/// timer (`addLocked`): for tests.
var zero_woken: std.atomic.Value(u64) = .init(0);
/// How often a CPU was woken for a timer due at once (for tests).
pub fn zeroWoken() u64 {
    return zero_woken.load(.monotonic);
}

/// The interrupt that wakes a CPU (`ipi.wake`): one that ran a thread
/// alone without a tick, or CPU 0 told of a new first timer, sets its
/// timer anew. (One that halted does so when its halt ends.)
pub fn wakeUp() void {
    const c = percpu.currentIfReady() orelse return;
    if ((c.id == 0 or @atomicLoad(bool, &c.tickless, .seq_cst)) and apic.timerReady()) arm(.running);
}

/// Disarm `timer`. Returns true if it was still pending: its callback will
/// not run. Returns false if it was never armed, or if it has been taken
/// out of the queue to fire: then its callback has started, and with
/// several CPUs it may still be running. Whoever owns the timer's memory
/// must then wait for the callback before letting the memory go
/// (`WakeTimer.finish`).
pub fn cancel(timer: *Timer) bool {
    const held = lock.acquire();
    defer lock.release(held);
    return queue.cancel(timer);
}

/// For a panic report: the time in ticks and the first timers due, printed
/// with `print`. Takes no lock (the other CPUs are stopped): a tick that
/// stopped advancing shows here, with timers due long ago still waiting.
pub fn dumpForPanic(comptime print: fn (comptime []const u8, anytype) void) void {
    print("timers: tick {d}, {d} pending, lock {s}\n", .{ ticks, queue.count(), if (lock.isHeld()) "held" else "free" });
    // The earliest, and the ones right under it in the heap (each later
    // than it, in no order among themselves).
    const first = queue.first() orelse return;
    print("  earliest due at tick {d} (in {d})\n", .{ first.deadline, @as(i64, @intCast(first.deadline)) - @as(i64, @intCast(ticks)) });
    // Every one, in the heap's order (a parent before its children), up
    // to `REPORT_TIMERS`: whose it is, by its callback, and the thread a
    // `WakeTimer` wakes.
    var at: ?*Timer = first;
    var n: usize = 0;
    while (at) |one| {
        n += 1;
        if (n > REPORT_TIMERS) return print("  ...\n", .{});
        const name = if (backtrace.symbolize(@intFromPtr(one.callback))) |s| s.name else "?";
        if (one.callback == WakeTimer.fire) {
            const t: *const thread.Thread = @ptrFromInt(one.context);
            print("  due at tick {d} (in {d}): wakes thread {d}\n", .{ one.deadline, @as(i64, @intCast(one.deadline)) - @as(i64, @intCast(ticks)), t.id });
        } else print("  due at tick {d} (in {d}): {s}, 0x{x}\n", .{ one.deadline, @as(i64, @intCast(one.deadline)) - @as(i64, @intCast(ticks)), name, one.context });
        at = heapNext(first, one);
    }
}

/// How many timers a panic report shows.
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

/// Number of timers pending.
pub fn pending() usize {
    const held = lock.acquire();
    defer lock.release(held);
    return queue.count();
}

/// Number of timers pending with this callback (and context, if given).
/// For tests, whose own timers are counted among those of the rest of
/// the kernel: a committer's, the page cache's, NVMe's, TCP's come and
/// go meanwhile (`pending` alone counts them too).
pub fn pendingOf(callback: *const fn (*Timer) void, context: ?usize) usize {
    const held = lock.acquire();
    defer lock.release(held);
    return queue.countOf(callback, context);
}

/// Number of `WakeTimer`s pending that wake `t` (for tests: a wait with
/// a timeout that has returned leaves none).
pub fn pendingWakeTimersOf(t: *const thread.Thread) usize {
    return pendingOf(WakeTimer.fire, @intFromPtr(t));
}

/// Advance time by one tick and run the timers that are due, earliest
/// first. Called from the timer interrupt, before the scheduler's tick, so
/// a thread a timer wakes can be chosen right away.
pub fn tick() void {
    // What this interrupt was set for, before a callback sets it anew.
    if (percpu.currentIfReady()) |c| c.timer_came_for = c.timer_deadline;
    var held = lock.acquire();
    ticks = now();
    while (queue.popExpired(ticks)) |timer| {
        // Not under the lock: the callback may arm timers itself.
        lock.release(held);
        timer.callback(timer);
        held = lock.acquire();
    }
    lock.release(held);
}

/// Ticks needed to cover `ms` milliseconds, rounded up.
pub fn msToTicks(ms: u64) u64 {
    return (ms * HZ + 999) / 1000;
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

    /// A timer that wakes `t`. Arm it with `timer.add(&w.timer, delay)`.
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
/// the process ends (`interrupted`), or the tick `deadline` has come (null:
/// no deadline). Whoever makes `done` true wakes the thread
/// (`thread.wake`); it is looked at again after every wake-up.
pub fn blockUntil(deadline: ?u64, ctx: anytype) enum { done, timed_out, interrupted } {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    var sleeper = WakeTimer.init(thread.current());
    if (deadline) |d| {
        if (now() >= d) return if (ctx.done()) .done else .timed_out;
        const held = lock.acquire();
        defer lock.release(held);
        addLocked(&sleeper.timer, d);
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
    var sleeper = WakeTimer.init(thread.current());
    // Interrupts stay off from here on, as `block` wants. If the timer
    // fires before the thread blocks, the wake-up leaves a permit.
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    {
        const held = lock.acquire();
        defer lock.release(held);
        addLocked(&sleeper.timer, now() + n + 1);
    }
    // An unrelated wake-up may end `block` early; only the timer ends the sleep.
    while (!sleeper.hasFired()) thread.block();
    sleeper.finish();
}

/// Like `sleepTicks`, for a sleep a program asked for: it ends early if
/// the calling thread's process is ending. Returns true if the whole time
/// passed.
pub fn sleepTicksKillable(n: u64) bool {
    var sleeper = WakeTimer.init(thread.current());
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    {
        const held = lock.acquire();
        defer lock.release(held);
        addLocked(&sleeper.timer, now() + n + 1);
    }
    while (!sleeper.hasFired() and !thread.interrupted()) thread.block();
    sleeper.finish();
    return sleeper.hasFired();
}

/// Block the calling thread for at least `ms` milliseconds.
pub fn sleepMs(ms: u64) void {
    sleepTicks(msToTicks(ms));
}
