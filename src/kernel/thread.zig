//! Kernel threads and the round-robin scheduler.
//!
//! Ready threads wait in queues, one per CPU, first in first out. `yield` switches to the next one,
//! loading its address space and kernel stack, and the timer calls `tick` to
//! preempt a thread once its time slice runs out. A thread woken on a busy
//! CPU takes it once the thread running there has run the preempt window
//! (`preemptWindowNs`), far shorter than a slice; the timer is set for the
//! window's end. Exited threads are parked on
//! a zombie list and freed by the next thread that runs, since a thread cannot
//! free the stack it is still running on.
//!
//! Every thread runs on a guarded kernel stack from `kstack.zig`, including
//! the boot thread once `adoptBootStack` has been called.
//!
//! ## States
//!
//!     spawn -> ready <-> running -> dead -> (reaped)
//!                ^          |
//!                +- blocked +
//!
//! - **ready**: in one CPU's ready queue, and nowhere else.
//! - **running**: on a CPU; in no queue.
//! - **blocked**: called `block` and waits for `wake`; in no scheduler queue
//!   (it may be on a `WaitQueue`, which is how others find it).
//! - **dead**: called `exit`; on the zombie list once its CPU has left its
//!   stack, until the next thread that runs on any CPU frees it. Never runs
//!   again.
//!
//! A thread is in at most one scheduler queue, and `Thread.link` says which.
//! Every insertion checks it, so a thread can never be queued twice, and
//! `reap` checks it too, so a thread is freed exactly once.
//!
//! ## Blocking
//!
//! `block` and `wake` are the two halves of every sleep. `wake` leaves a
//! permit when its target is not blocked (yet), and `block` returns at once
//! if a permit is there, so a wake-up that arrives just before the thread
//! blocks is not lost. Because a permit can be left over from an earlier
//! wake-up, `block` may return with nothing having happened: callers loop
//! on their condition. `sync/wait_queue.zig` is the interface to use; it
//! does this.
//!
//! ## Idling
//!
//! There is no idle thread that takes turns with the others. When a thread
//! blocks and nothing is ready, its CPU halts right there, in `block` on
//! that thread's stack, until an interrupt makes a thread ready. So a ready
//! thread never waits behind an idle one. A blocked thread whose CPU idles
//! on its stack is still "on a CPU" (`Thread.on_cpu`): waking it lets it
//! carry on where it is and does not put it in the ready queue, where
//! another CPU could pick it up and run on the same stack. An interrupt
//! that ends the halt switches no threads itself, whatever it asks for:
//! the CPU first leaves its idle state (timer, flags) and then looks,
//! with the lock (`idleOnce`).
//!
//! ## Address spaces
//!
//! A thread of a process runs on its process's address space. A kernel
//! thread runs on whichever one is loaded: it only uses kernel addresses,
//! which are mapped the same in all of them. So a switch to a kernel thread
//! and back costs no CR3 load and no TLB flush.
//!
//! ## Locking
//!
//! One spinlock, the scheduler lock, protects every CPU's ready queue, the zombie
//! list and every thread's `state`, `link`, `on_cpu` and wake-up permit
//! (`docs/locking.md`). It is nearly innermost: nothing is allocated, freed
//! or printed while it is held, so threads are created before it is taken
//! and exited ones are freed after it is released.
//!
//! **The lock is held across the context switch and released by the thread
//! that is switched to** (`finishSwitch`; a new thread's first code does it
//! too). A thread that blocks marks itself blocked and then leaves its
//! stack; if the lock were released in between, another CPU could wake it
//! and a third could run it while the first is still on its stack.
//!
//! The running thread and what is left of its time slice belong to the CPU
//! and are kept in its `PerCpu` (`percpu.zig`), changed with interrupts
//! off. `current` reads the running thread in one instruction, so it is
//! right for code that can be preempted too.
//!
//! ## Several CPUs
//!
//! Each CPU has a ready queue (`queues`), all under the one scheduler
//! lock. A thread that becomes ready waits on the CPU it ran on last if
//! that one is idle (its cache may still hold the thread's data), else on
//! an idle one, else on its last one (`place`); a CPU takes from its own
//! queue first and, when that is empty, from the longest queue of another
//! (`dequeue`), so no CPU sits idle while threads wait elsewhere. A thread
//! kept to some CPUs (`sched_setaffinity`, `Thread.affinity`) waits only on
//! those and is taken over only by them. Splitting the lock per CPU was
//! measured and not done (`docs/decisions.md`): with a few CPUs one lock
//! does not show in the benchmarks. Each CPU starts in a context of its own, which `adoptCpu`
//! makes a thread; once the CPU is up that thread retires, like the boot
//! thread.
//!
//! Each CPU has a thread of its own to fall back to (`PerCpu.idle_thread`:
//! the one it started in, or one made for it), for the two cases where it
//! cannot halt in the thread it ran last: that thread has exited, and
//! would not be freed for as long as the CPU sat on its stack; or the CPU
//! is parked. It is not an idle thread that takes turns: it is never in
//! the ready queue, and a CPU whose thread merely blocks still halts right
//! there.
//!
//! A CPU that halts with nothing to run says so (`PerCpu.idle`). Whoever
//! makes a thread ready sends one idle CPU an interrupt, and whoever wakes
//! a thread in place sends it to that thread's CPU, so neither waits for
//! the next timer tick.
//!
//! A CPU can be **parked** (`setParked`): it gives up the thread it runs,
//! goes back to the thread it started in and halts there, taking only
//! interrupts, until it is unparked. The tests use it to have the machine
//! to themselves; it is also the first half of taking a CPU offline.

const std = @import("std");
const stats = @import("stats.zig");
const cputime = @import("cputime.zig");
const clock = @import("clock.zig");
const root = @import("root");
const abi = @import("abi");

const context = @import("../arch/x86_64/context.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const fpu = @import("../arch/x86_64/fpu.zig");
const gdt = @import("../arch/x86_64/gdt.zig");
const ipi = @import("../arch/x86_64/ipi.zig");
const apic = @import("../arch/x86_64/apic.zig");
const timer = @import("timer.zig");
const percpu = @import("../arch/x86_64/percpu.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const assert = @import("debug/assert.zig");
const heap = @import("heap.zig");
const kstack = @import("kstack.zig");
const backtrace = @import("debug/backtrace.zig");
const build_options = @import("build_options");
const cred = @import("cred.zig");
const proc = @import("process.zig");
const Process = proc.Process;
const spinlock = @import("sync/spinlock.zig");
const SpinLock = spinlock.SpinLock;
const WaitQueue = @import("sync/wait_queue.zig").WaitQueue;

pub const SLICE_TICKS = 5; // 50 ms at 100 Hz

/// The thread the boot CPU starts in.
var boot_thread: Thread = .{ .id = 0, .stack = null, .state = .running, .on_cpu = true };

/// The scheduler lock. Protects everything below, and in every `Thread`
/// the fields `state`, `link`, `next`, `on_cpu` and `wake_pending`.
var lock: SpinLock = .{ .rank = .scheduler };

var next_id: usize = 1;

/// A CPU's ready queue, first in first out. `free` counts the threads in
/// it that may run on any CPU (an idle CPU looks only for those in the
/// queues of others, without the lock: a thread kept to some CPUs is put
/// straight in the queue of one of them, `place`).
const Queue = struct {
    head: ?*Thread = null,
    tail: ?*Thread = null,
    len: usize = 0,
    free: usize = 0,
};
var queues: [percpu.MAX_CPUS]Queue = @splat(.{});

/// May run on every CPU (`Thread.affinity`).
pub const ALL_CPUS: u64 = std.math.maxInt(u64);

/// May `t` run on CPU number `i`? (A mask names CPUs 0 to 63; beyond them
/// only a thread that may run anywhere goes.)
fn allowed(t: *const Thread, i: usize) bool {
    return t.affinity == ALL_CPUS or (i < 64 and (t.affinity >> @intCast(i)) & 1 != 0);
}

var zombies: ?*Thread = null;
/// In the test kernel: the kernel threads (of no process) that were
/// started and are not reaped yet, newest first, for the report of a
/// test case that hangs (`dumpForPanic`); processes' threads are in
/// their processes' lists. Empty in the real kernel.
var kernel_threads: ?*Thread = null;
/// The thread a CPU is switching away from, from just before the switch
/// until `finishSwitch` on the other side. The lock is held all that time,
/// so one variable does for every CPU.
var switched_from: ?*Thread = null;
/// Threads freed: counted when their memory is back, which is after the
/// lock has been released, so not under it.
var reaped: std.atomic.Value(usize) = .init(0);
var exited: usize = 0;
/// Threads that have left their process's list and not yet come to `exit`
/// (`noteLeaving`): counted nowhere else in between.
var leaving: std.atomic.Value(usize) = .init(0);
var switches: usize = 0;

/// Append `t` to the tail of CPU `i`'s queue. Scheduler lock held.
fn pushOn(i: usize, t: *Thread) void {
    assert.check(.thread, t.state == .ready, "enqueueing thread {d} in state {t}", .{ t.id, t.state });
    assert.check(.thread, t.link == .none, "thread {d} is already queued ({t})", .{ t.id, t.link });
    t.link = .ready_queue;
    t.next = null;
    t.ready_since = stats.rdtsc();
    const q = &queues[i];
    if (q.tail) |tail| tail.next = t else q.head = t;
    q.tail = t;
    @atomicStore(usize, &q.len, q.len + 1, .seq_cst);
    if (t.affinity == ALL_CPUS) @atomicStore(usize, &q.free, q.free + 1, .seq_cst);
    // It waits for a CPU that is busy: the CPUs that run a thread alone
    // without a tick count slices again, so that this one gets its turn
    // here or is taken over there (`timer.arm`). An idle one takes it.
    if (!percpu.get(i).idle) {
        for (0..percpu.count()) |k| {
            const c = percpu.get(k);
            if (@atomicLoad(bool, &c.tickless, .seq_cst)) ipi.wake(c);
        }
    }
}

/// True if CPU `c` runs a thread with nothing to share it with: none waits
/// in its queue, and none that may run anywhere waits in another's (it
/// would take that over at a slice's end). Read without the lock: a
/// thread that comes to wait after this looked interrupts `c`
/// (`pushOn`), which looks again.
pub fn runsAlone(c: *const percpu.PerCpu) bool {
    if (c.thread == c.idle_thread or !c.runs_threads) return false;
    if (@atomicLoad(usize, &queues[c.id].len, .seq_cst) != 0) return false;
    for (0..percpu.count()) |i| {
        if (@atomicLoad(usize, &queues[i].free, .seq_cst) != 0) return false;
    }
    return true;
}

/// Take `t`, which is in CPU `i`'s queue after `before` (null: at its
/// head), out of it. Scheduler lock held.
fn takeFrom(i: usize, t: *Thread, before: ?*Thread) void {
    const q = &queues[i];
    if (before) |b| b.next = t.next else q.head = t.next;
    if (q.tail == t) q.tail = before;
    t.next = null;
    t.link = .none;
    @atomicStore(usize, &q.len, q.len - 1, .seq_cst);
    if (t.affinity == ALL_CPUS) @atomicStore(usize, &q.free, q.free - 1, .seq_cst);
}

/// The CPU `t` is to wait on: the one it ran on last, if it may run there
/// and that CPU is idle (its cache may still hold the thread's data); else
/// an idle one it may run on; else the one it ran on last; else the first
/// it may run on. CPUs that are parked take none. Scheduler lock held.
fn place(t: *const Thread) usize {
    const n = percpu.count();
    const last: ?usize = if (t.cpu) |c| c.id else null;
    if (last) |l| {
        const c = percpu.get(l);
        if (c.runs_threads and c.idle and allowed(t, l)) return l;
    }
    for (0..n) |i| {
        const c = percpu.get(i);
        if (c.runs_threads and c.idle and allowed(t, i)) return i;
    }
    if (last) |l| if (percpu.get(l).runs_threads and allowed(t, l)) return l;
    for (0..n) |i| if (percpu.get(i).runs_threads and allowed(t, i)) return i;
    // Every CPU it may run on is parked: the first that runs threads.
    for (0..n) |i| if (percpu.get(i).runs_threads) return i;
    return 0;
}

/// Put `t` in the queue of the CPU it is to wait on (`place`), and have
/// that CPU look if it is idle (it is taken off the idle list here).
/// Returns the CPU, and whether another idle CPU was told to take the
/// thread (`told`: the CPU was idle, and is not the running one, which
/// looks at its queue by itself). Scheduler lock held.
const Placed = struct { cpu: *percpu.PerCpu, told: bool };

fn enqueue(t: *Thread) Placed {
    const i = place(t);
    pushOn(i, t);
    const c = percpu.get(i);
    if (c.idle and c != percpu.current()) {
        @atomicStore(bool, &c.idle, false, .seq_cst);
        wakeCpu(c);
        return .{ .cpu = c, .told = true };
    }
    return .{ .cpu = c, .told = false };
}

/// After `enqueue` put `t` on `placed.cpu`: who else is to know.
///
/// The thread went to an idle CPU, which was told: one more idle CPU is
/// told too, the spare. Finding nothing, it polls for 50 µs
/// (`pollForWork`, `POLL_NS`) and halts again; within that time it takes
/// the next thread of a chain of hand-offs (one thread waking the next,
/// as a web server's do for a request) without the halt and the interrupt
/// that would end it. One spare, never more, and for no longer than that:
/// a CPU that polls is not idle for its host. Measured 2026-11-30
/// (`http_aspnet`, ns a request with 1/2/4 connections): without the
/// spare 7960/12960/19868, 7828/11754/14246 and 9207/11889/15459; with it
/// 6933/11334/13973 and 6975/11947/13809. (It came about by accident,
/// `wake` reading the CPU's `idle` flag after `enqueue` had cleared it;
/// it is here on purpose now, and with no idle CPU left for a spare no
/// busy one is asked to switch for a thread that has a CPU already, which
/// the accident did.)
///
/// The thread went to a busy CPU: an idle one is told to take it over,
/// or (`preempt`, for a woken thread) a busy one is asked to switch.
/// The scheduler lock must be held.
fn tellOthers(t: *const Thread, placed: Placed, preempt: bool) void {
    if (placed.told) {
        _ = kickIdleCpu(t); // the spare
    } else if (!placed.cpu.idle) {
        if (!kickIdleCpu(t) and preempt) preemptForWoken(t, placed.cpu);
    }
}

/// The next thread for CPU `c`: the head of its own queue, or one taken
/// from the longest queue of another CPU (the first there that may run on
/// `c`). Null if there is none. Scheduler lock held.
fn dequeue(c: *percpu.PerCpu) ?*Thread {
    const own = &queues[c.id];
    if (own.head) |t| {
        takeFrom(c.id, t, null);
        return t;
    }
    var from: ?usize = null;
    for (0..percpu.count()) |i| {
        if (i == c.id or queues[i].len == 0) continue;
        if (from == null or queues[i].len > queues[from.?].len) from = i;
    }
    const i = from orelse return null;
    var before: ?*Thread = null;
    var it = queues[i].head;
    while (it) |t| : ({
        before = t;
        it = t.next;
    }) {
        if (!allowed(t, c.id)) continue;
        takeFrom(i, t, before);
        return t;
    }
    // (The longest queue had none for `c`; the others are looked at the
    // next time round.)
    return null;
}

/// Take every thread off the zombie list and return them, linked through
/// `next`. The scheduler lock must be held; the threads belong to the
/// caller afterwards, to be freed with `reap` once the lock is released.
fn takeZombies() ?*Thread {
    const list = zombies;
    zombies = null;
    var z = list;
    while (z) |t| : (z = t.next) {
        assert.check(.thread, t.state == .dead and t.link == .zombie_list and !t.on_cpu, "reaping thread {d} in state {t} ({t})", .{ t.id, t.state, t.link });
        t.link = .none;
        if (comptime build_options.is_test) forgetKernelThread(t);
    }
    return list;
}

/// `t` into `kernel_threads` if it is a kernel thread (test kernel). With
/// the scheduler lock held.
fn noteKernelThread(t: *Thread) void {
    if (t.process != null or t.kernel_prev != null or kernel_threads == t) return;
    t.kernel_next = kernel_threads;
    t.kernel_prev = null;
    if (kernel_threads) |first| first.kernel_prev = t;
    kernel_threads = t;
}

/// `t` out of `kernel_threads`, if it is there. With the scheduler lock
/// held.
fn forgetKernelThread(t: *Thread) void {
    if (t.kernel_prev) |p| {
        p.kernel_next = t.kernel_next;
    } else if (kernel_threads == t) {
        kernel_threads = t.kernel_next;
    } else return;
    if (t.kernel_next) |n| n.kernel_prev = t.kernel_prev;
    t.kernel_next = null;
    t.kernel_prev = null;
}

/// How many kernel threads a report shows, and how many frames of each.
const REPORT_THREADS = 24;
const REPORT_FRAMES = 12;

/// For the report of a test case that hangs: every kernel thread (the
/// boot thread, which runs the cases, first), its state, whether a CPU is
/// on it, the wait queue it sleeps on, and where it is: for one no CPU is
/// on, the frames its saved registers lead to (`switch_context` keeps
/// RBP and the return address at fixed places); one a CPU is on shows in
/// that CPU's part of the report. Takes no lock: the other CPUs are
/// stopped. Bounded: `REPORT_THREADS` threads of `REPORT_FRAMES` frames.
pub fn dumpForPanic(comptime print: fn (comptime []const u8, anytype) void) void {
    print("kernel threads (the boot thread first):\n", .{});
    dumpThread(print, &boot_thread);
    var t = kernel_threads;
    var shown: usize = 0;
    while (t) |one| : (t = one.kernel_next) {
        shown += 1;
        if (shown > REPORT_THREADS) return print("  (more kernel threads)\n", .{});
        dumpThread(print, one);
    }
}

fn dumpThread(comptime print: fn (comptime []const u8, anytype) void, t: *const Thread) void {
    print("  thread {d}: {t}{s}, cpu {d}{s}{s}\n", .{
        t.id,
        t.state,
        if (t.on_cpu) " on" else "",
        if (t.cpu) |c| c.id else 99,
        if (t.wait_queue != null) ", on a wait queue" else "",
        if (t.wake_pending) ", a wake pending" else "",
    });
    dumpStack(print, t);
}

/// For a panic or a hang's report: where `t`, which is not running, is
/// in the kernel, from its saved stack. Nothing for one that is on a
/// CPU (`otherCpusReport` says where those are) or has ended.
pub fn dumpStack(comptime print: fn (comptime []const u8, anytype) void, t: *const Thread) void {
    if (t.on_cpu or t.state == .dead) return;
    // The saved stack: r15 r14 r13 r12 rbp rbx, then the return address
    // into `switchTo`'s caller (`context.zig`).
    const s = t.stack orelse return;
    const lo = @intFromPtr(s.ptr);
    const hi = lo + s.len;
    if (t.rsp < lo or t.rsp % 8 != 0 or t.rsp + 7 * 8 > hi) return print("    (its saved stack pointer 0x{x} is not on its stack)\n", .{t.rsp});
    const saved: [*]const usize = @ptrFromInt(t.rsp);
    var frames: [REPORT_FRAMES]u64 = undefined;
    frames[0] = saved[6];
    const n = 1 + backtrace.capture(saved[4], frames[1..]);
    for (frames[0..n], 0..) |ret, i| backtrace.printFrame(i, ret, true);
}

/// Free every thread on `list` (from `takeZombies`), together with its
/// process (if any) and its stack, after recording how much of the stack it
/// used. Interrupts are off and no lock is held: this allocator work is
/// what the scheduler lock must not cover.
fn reap(list: ?*Thread) void {
    var rest = list;
    while (rest) |z| {
        rest = z.next;
        assert.check(.thread, z != current(), "thread {d} reaps itself", .{z.id});
        const process = z.process;
        if (kstack.used(z.stack.?)) |bytes| kstack.record(z.id, bytes); // -Dstack-usage
        kstack.free(z.stack.?);
        if (z.fpu_alloc) |a| heap.allocator.free(a);
        if (z.groups) |g| g.release(heap.allocator);
        heap.allocator.destroy(z);
        // After the thread's own memory: when its reference to its
        // process is gone, nothing of the thread is left either.
        if (process) |p| proc.teardown(p);
        _ = reaped.fetchAdd(1, .release); // counted when everything is back
    }
}

/// Scheduling state of a thread.
pub const State = enum {
    /// In the ready queue, waiting for the CPU.
    ready,
    /// Currently on the CPU.
    running,
    /// Waiting for `wake`.
    blocked,
    /// Exited; waiting to be reaped.
    dead,
};

/// Which scheduler queue a thread is in.
pub const Link = enum { none, ready_queue, zombie_list };

/// `Thread.syscall_now` when the thread is in no system call.
pub const NO_SYSCALL: u64 = ~@as(u64, 0);

/// A kernel thread: a stack, saved registers and scheduling state. A thread
/// either belongs to a user process or is a pure kernel thread (`process == null`).
pub const Thread = struct {
    /// Its time (TSC cycles, `stats.zig`): running, ready but waiting for
    /// a CPU, and the time slices it got; and when it last became ready
    /// and last started running. Under the scheduler lock.
    run_cycles: u64 = 0,
    wait_cycles: u64 = 0,
    slices: u64 = 0,
    ready_since: u64 = 0,
    /// When its slice began; 0 while it is not on a CPU. With
    /// `run_cycles`, written between `beginRunUpdate` and `endRunUpdate`.
    run_since: u64 = 0,
    /// Odd while `run_cycles` and `run_since` are being written: a
    /// reader on another CPU reads again (`runTime`).
    run_seq: u32 = 0,
    /// Of its run time, what the timer found it doing (`cputime.zig`):
    /// cycles given to time in its program and in the kernel, and when
    /// it was last sampled (TSC). Written only by the CPU it runs on.
    user_sampled: u64 = 0,
    sys_sampled: u64 = 0,
    sample_at: u64 = 0,
    /// When its process's CPU time began to be watched (`watchFrom`):
    /// what it ran before is in the count it starts from, and is not
    /// charged again from its last sample (TSC). Written under the tree
    /// lock, read by the CPU it runs on.
    watch_from: u64 = 0,
    /// The user and system time told of it last (`cputime.adjust`), that
    /// the next is never less. Under the tree lock.
    cpu_told: cputime.Split = .{},
    /// What was left of its slice (ticks) when it was switched away from
    /// while it could run on (`SLICE_TICKS` if it had used it up); 0 if
    /// it was not, having blocked or being new: its next slice is a whole
    /// one either way (`switchToNext`). Under the scheduler lock.
    slice_rest: u32 = 0,
    id: usize,
    /// Saved stack pointer while the thread is not running.
    rsp: usize = 0,
    /// Kernel stack (from `kstack`), owned by the thread. Null only for the
    /// boot thread until `adoptBootStack`.
    stack: ?[]u8,
    state: State,
    /// Link in the ready queue or the zombie list.
    next: ?*Thread = null,
    /// The scheduler queue the thread is in.
    link: Link = .none,
    /// The wait queue the thread sleeps on, if any, and its link there.
    wait_queue: ?*WaitQueue = null,
    wait_next: ?*Thread = null,
    /// Process this thread runs, if any.
    process: ?*Process = null,
    /// A `wake` arrived while the thread was not blocked, so its next
    /// `block` returns at once.
    wake_pending: bool = false,
    /// The system call it is in (`NO_SYSCALL`: none) and how many it has
    /// made: what a hung program's threads were doing, for the report.
    /// Written by the thread itself; read without a lock by the report.
    syscall_now: u64 = NO_SYSCALL,
    syscalls: u64 = 0,
    /// The address of the open file the system call it is in goes
    /// through (the last `syscall.getFile` not yet given back), compared
    /// only, never followed; bit 0 set once it was taken back meanwhile
    /// (`revoke.zig`), which ends the call's waits as a signal would
    /// (`interrupted`). Changed atomically by the thread and by the one
    /// that revokes (only while it names that file); 0 again as each
    /// system call ends.
    call_file: usize = 0,
    /// Signals given to a handler of this thread, where its program was
    /// (the address it will come back to) the last time, and how many
    /// times in a row that was the same address: a thread that is
    /// signalled again and again without getting anywhere shows here
    /// (`process.dumpForPanic`).
    signals_handled: u64 = 0,
    signal_at: u64 = 0,
    signals_at_same: u64 = 0,
    /// Signals given to a handler, one after the other, each as the
    /// handler before returned (`rt_sigreturn`): the program has not run
    /// its own code since the first of them. One that grows and grows is a
    /// thread kept in its handlers by signals that come faster than it
    /// takes them.
    signals_back_to_back: u64 = 0,
    /// Counted in `leaving` (`noteLeaving`), until `exit` counts it as exited.
    leaving: bool = false,
    /// A CPU is executing on this thread's stack: from when it is switched
    /// to until the CPU that switches away from it has left the stack. A
    /// blocked thread with this set is idling in `block`.
    on_cpu: bool = false,
    /// The FS and GS base the thread's user code runs with (`arch_prctl`):
    /// where a program keeps its thread-local data. Loaded whenever the
    /// thread gets a CPU.
    fs_base: u64 = 0,
    gs_base: u64 = 0,
    /// Where the thread's exit is to be announced (`set_tid_address`), a
    /// user address; 0 if nowhere. Used once there are threads to wait for.
    clear_child_tid: u64 = 0,
    /// For the thread of a child of `fork` with `CLONE_CHILD_SETTID`: where
    /// it writes its ID in its own memory as it starts, a user address
    /// (`process.cloneStart`); 0 once it has, or if nowhere.
    set_child_tid: u64 = 0,
    /// Link in its process's list of threads (`Process.thread_list`,
    /// under the process-tree lock).
    proc_next: ?*Thread = null,
    /// Links in the list of kernel threads (`kernel_threads`), in the
    /// test kernel only: what its hang report shows. Under the scheduler
    /// lock.
    kernel_next: ?*Thread = null,
    kernel_prev: ?*Thread = null,
    /// For a thread made by `clone`: the user registers it starts with, a
    /// heap block it frees when it has taken them. Null otherwise.
    user_frame: ?*anyopaque = null,
    /// Return from the current system call with `iretq`, which restores
    /// RCX and R11 as the frame has them (`execve`, which zeroes them as
    /// Linux does; `sysretq` would put the return address and flags
    /// there). Cleared on the way out.
    return_by_iret: bool = false,
    /// Set while the thread reads user memory under a spinlock: a page
    /// fault then fails the read instead of being resolved, which would
    /// need the address-space lock (`futex.zig`); and while it copies a
    /// read straight from the page cache, deep in a filesystem, where
    /// the fault's handling would not fit on the stack
    /// (`uaccess.copyToUserNoFault`).
    no_fault: bool = false,
    /// Something it sent to ourselves was being taken in by another CPU
    /// (TCP's thread) when it came to take it in: its system call waits
    /// for that before it returns (`net/stack.zig`, `settleLoopback`).
    /// Only the thread itself, and code running on its CPU, touch it.
    loopback_handed: bool = false,
    /// Signals the thread has blocked (bit n-1 for signal n), and the
    /// stack it wants its handlers run on; `SIGKILL` and `SIGSTOP` cannot
    /// be blocked. Changed by the thread itself only (`signal.zig`).
    signal_mask: u64 = 0,
    signal_stack: abi.SigStack = .{},
    /// Its restartable-sequence area, if it registered one (`rseq.zig`),
    /// and whether it has been switched onto a CPU since it last returned
    /// to its program (set by the scheduler; `rseq.atReturn` acts on it).
    rseq: @import("rseq.zig").Registration = .{},
    rseq_resume: bool = false,
    /// Its name (`prctl(PR_SET_NAME)`, `/proc/<pid>/task/<tid>/comm`), at
    /// most 15 bytes; none (length 0) means its process's. Under the
    /// process tree lock.
    comm: [16]u8 = @splat(0),
    comm_len: u8 = 0,
    /// Who it is (`cred.zig`): its users and groups, and its
    /// supplementary groups (a reference to a list it may share). Each
    /// thread's own, as on Linux: a thread starts with its creator's, and
    /// the `set*id` calls and `setgroups` change the caller's alone (the C
    /// libraries make them on every thread). Changed by the thread itself
    /// only, under its process's `files_lock`; read by it without a lock,
    /// by others under that lock. A kernel thread's are user 0's.
    cred: cred.Cred = .{},
    groups: ?*cred.Groups = null,
    /// The credentials its permission checks go by for the rest of a
    /// system call, if not `cred` (Linux's subjective credentials, as
    /// `override_creds` sets them): `access` asks by its real IDs
    /// (`cred.forAccess`), its walk included. Set and cleared by the
    /// thread itself; what others see of it is `cred` all along.
    checks_by: ?*const cred.Cred = null,
    /// Where it sees the filesystem from, if not as its process does
    /// (`process.ThreadFs`: a view with its mount table and root, a
    /// working directory and a creation mask, Linux's mount namespace
    /// and `fs_struct` of one task): its own since it called `unshare`
    /// beside other threads, or the one of the thread that made it.
    /// Null: the process's. Set before it runs and changed by the thread
    /// itself only, under its process's `files_lock`; read by it without
    /// a lock, by others under the tree lock and that one. Given up by
    /// the thread as it ends (`process.leaveOwnFs`).
    own_fs: ?*proc.ThreadFs = null,
    /// The head of its list of robust mutexes in its program's memory
    /// (`set_robust_list`), 0 for none: walked when it ends (`robust.zig`).
    robust_head: u64 = 0,
    /// Signals sent to this thread and not yet delivered (`tgkill`, and
    /// those from its faults). Others set bits, the thread clears them.
    signal_pending: std.atomic.Value(u64) = .init(0),
    /// What was queued with them (`signal.Queue`), under the process's
    /// `signal_lock`.
    signal_queue: @import("signal.zig").Queue = .{},
    /// What the fault that became a pending signal was: delivered with
    /// it, on the way back to the program that made it.
    signal_fault: ?@import("signal_frame.zig").SigInfo = null,
    signal_fault_regs: struct { err: u64 = 0, trapno: u64 = 0, cr2: u64 = 0 } = .{},
    /// The mask to go back to after `rt_sigsuspend`'s handler: saved in
    /// its frame instead of the one that waited.
    signal_saved_mask: ?u64 = null,
    /// The CPU that runs the thread, or ran it last. Null until it has run.
    cpu: ?*percpu.PerCpu = null,
    /// The CPUs it may run on (`sched_setaffinity`), bit n for CPU n;
    /// `ALL_CPUS` for any. Under the scheduler lock; a new thread has its
    /// creator's.
    affinity: u64 = ALL_CPUS,
    /// How much later than asked its waits with a timeout may end
    /// (`PR_SET_TIMERSLACK`, `timer.userDeadline`), in nanoseconds; a new
    /// thread has its creator's.
    timer_slack_ns: u64 = timer.DEFAULT_SLACK_NS,
    /// Heap block holding the saved x87/SSE/AVX state while the thread is
    /// not running (`fpu.zig`). Null for kernel threads, which have none.
    fpu_alloc: ?[]u8 = null,

    /// Set while the thread, in the kernel, fills its save area with a
    /// state from elsewhere (`rt_sigreturn`, from the signal frame), until
    /// it loads it. The CPU's registers are not the thread's state then: a
    /// switch away must not save them over what is being filled in, and a
    /// switch back has nothing to load. (They may hold another thread's
    /// state meanwhile; the thread loads its own before it leaves the
    /// kernel, or ends.) Only the thread itself sets and clears it.
    fpu_filling: bool = false,

    /// The save area inside `fpu_alloc`, at the alignment the CPU requires
    /// (the heap aligns to 16 bytes only, so the block is 64 bytes larger).
    pub fn fpuArea(t: *const Thread) ?[*]align(fpu.AREA_ALIGN) u8 {
        const raw = t.fpu_alloc orelse return null;
        return @ptrFromInt(std.mem.alignForward(usize, @intFromPtr(raw.ptr), fpu.AREA_ALIGN));
    }

    /// The save area for a switch: `fpuArea`, or none while the thread
    /// fills the area itself (`fpu_filling`).
    fn fpuAreaAtSwitch(t: *const Thread) ?[*]align(fpu.AREA_ALIGN) u8 {
        return if (t.fpu_filling) null else t.fpuArea();
    }
};

/// Block the current thread until another thread or interrupt handler calls
/// `wake` on it. Returns immediately if a wake is already pending, and may
/// return for a wake-up left over from earlier, so callers loop on the
/// condition they wait for. Interrupts must be off and no spinlock held;
/// interrupts are off again on return.
///
/// This is the bottom half of waiting. Checking a condition and blocking
/// must be covered by a lock the waker takes too, released only after the
/// thread is on a wait queue: `WaitQueue.wait` does all of that and is
/// what to call.
///
/// While no thread is ready the CPU sleeps here, with interrupts on, until
/// an interrupt wakes this thread or makes another one ready.
pub fn block() void {
    kstack.noteDepth();
    assert.check(.thread, cpu.readFlags() & (1 << 9) == 0, "thread {d} blocks with interrupts on", .{current().id});
    spinlock.assertHeld(0, "blocking");
    lock.take();
    const me = current();
    if (me.wake_pending) { // the event already happened
        me.wake_pending = false;
        lock.drop();
        return;
    }
    me.state = .blocked;
    while (me.state == .blocked) {
        if (!switchToNext()) idleOnce();
    }
    me.wake_pending = false;
    const dead = takeZombies();
    lock.drop();
    reap(dead);
}

/// Sleep until the next interrupt. Called with the scheduler lock held and
/// the ready queue empty (or this CPU parked); the lock is released for the sleep and held again
/// on return. The `sti` takes effect after the following instruction, so no
/// interrupt of this CPU can arrive between enabling them and halting.
///
/// Another CPU can make a thread ready in that gap. It finds this CPU
/// marked idle and sends it an interrupt, which is taken the moment the
/// halt begins.
///
/// A request to switch threads (`preemptForWoken`) that came for the
/// thread this CPU ran before it blocked is dropped here: there is no
/// thread to switch from, and the ready queue is looked at anyway. Left
/// standing, it made `pollForWork` find work at once on every round, and
/// the CPU went round `block` with interrupts off for ever: on the boot
/// CPU, time itself stopped (its tick runs the timers), and every timed
/// wait in the system with it.
///
/// And whatever `pollForWork` finds, interrupts that are waiting are let
/// in before the CPU looks again (`sti; nop; cli`: one instruction with
/// them on), so that no flag left standing can shut this CPU's interrupts
/// out for good.
///
/// No interrupt taken in here switches threads (`PerCpu.in_idle`,
/// `afterInterrupt`): the CPU's state is an idle one until the end, and
/// the caller (`block`, `exit`) looks for a thread right after, with the
/// lock (`switchToNext`). A switch made from in here used to run the next
/// thread with the CPU still set up for idling: its timer set for its
/// first kernel timer or not at all (no slices counted, no tick until
/// the CPU next idled), and `polling` perhaps
/// still said (wakers then sent it no interrupt). That was what a woken
/// thread's request to switch (`preemptForWoken`) did when it reached a
/// CPU halted here that another waker had just taken off the idle list.
fn idleOnce() void {
    const c = percpu.current();
    assert.check(.thread, queues[c.id].head == null or !c.runs_threads, "halting while thread {d} is ready", .{if (queues[c.id].head) |t| t.id else 0});
    c.idle = true;
    // The thread whose stack this is waits (or has ended): its CPU time
    // stops while the CPU idles, and goes on if it runs again from here.
    const me = current();
    const paused = me.run_since != 0;
    if (paused) {
        const now = stats.rdtsc();
        beginRunUpdate(me);
        @atomicStore(u64, &me.run_cycles, me.run_cycles +| stats.cyclesSince(now, me.run_since), .release);
        @atomicStore(u64, &me.run_since, 0, .release);
        endRunUpdate(me);
    }
    defer if (paused) {
        beginRunUpdate(me);
        @atomicStore(u64, &me.run_since, stats.rdtsc(), .release);
        endRunUpdate(me);
    };
    c.preempt_requested = false; // under the scheduler lock, as it is set
    // Polling from here on, said under the lock: a waker never finds this
    // CPU idle and not polling while it is about to poll.
    if (clock.tscHz() != 0) @atomicStore(bool, &c.polling, true, .seq_cst);
    vmm.enterLazy(); // not to be woken for flushes of the address space it has loaded
    // Before the lock goes and interrupts can come; this CPU's own flag,
    // read only by its interrupts' exit, so no ordering with others.
    c.in_idle = true;
    lock.drop();
    if (!pollForWork(c)) {
        c.halts += 1;
        // No tick while there is nothing to do: the CPU's timer comes
        // when the first of its own kernel timers is due, or not at all
        // (it is woken by whoever gives it work; CPU 0 once a second).
        const ticking = apic.timerReady();
        if (ticking) timer.arm(.idle);
        asm volatile ("sti; hlt; cli");
        if (ticking) timer.arm(.running);
    } else {
        asm volatile ("sti; nop; cli");
    }
    vmm.leaveLazy();
    lock.take();
    // Still polling if `pollForWork` found work (see there), until now.
    @atomicStore(bool, &c.polling, false, .seq_cst);
    c.idle = false;
    // With interrupts off until the caller's switch: a switch asked for
    // meanwhile is made by `switchToNext`, which clears the request.
    c.in_idle = false;
}

/// How long a CPU with nothing to run spins before it halts: work that
/// comes meanwhile is taken without the halt, and without the interrupt
/// that would end it, which for a virtual CPU means leaving the guest
/// twice (Linux's guest halt polling, which waits up to 200 µs).
const POLL_NS: u64 = 50_000;

/// Spin, with interrupts off and the scheduler lock released, until there
/// may be work for this CPU (another CPU took it off the idle list to give
/// it a thread, woke the thread it idles in, or a thread is ready) or
/// `POLL_NS` have passed. True if there may be work: the caller does not
/// halt. While spinning the CPU says so (`PerCpu.polling`, set by
/// `idleOnce`), and wakers skip the interrupt. If it gives up, it stops
/// saying so before it looks one last time, and a waker makes the work
/// visible before it looks whether the CPU polls, so one of them sees the
/// other and no wake-up is lost. If it finds work, it goes on saying so
/// until it holds the scheduler lock again (`idleOnce`), from where it
/// looks at everything anyway: a waker, which holds that lock, need not
/// interrupt it. (It used to stop saying so the moment it saw the work,
/// usually before the waker that made it visible looked: that waker then
/// sent an interrupt for nothing, a guest exit of a microsecond or two
/// with the scheduler lock held, which the polling CPU was waiting for,
/// and the interrupt itself after. ASP.NET Core with one connection lost
/// some 7 us a request to it.)
fn pollForWork(c: *percpu.PerCpu) bool {
    const me = current();
    const hz = clock.tscHz();
    if (hz == 0) return false; // no clock to poll by (and not said to poll)
    const until = stats.rdtsc() + POLL_NS * hz / std.time.ns_per_s;
    while (stats.rdtsc() < until) {
        if (workMayBeThere(c, me)) return true;
        ipi.poll(); // a request for this CPU is not to wait either
        std.atomic.spinLoopHint();
    }
    @atomicStore(bool, &c.polling, false, .seq_cst);
    const found = workMayBeThere(c, me);
    // Found in the last look: its waker may have seen it no longer
    // polling, and sent an interrupt it then does not halt for (counted
    // for the tests: a virtual CPU the host holds up while it polls runs
    // out of its time at once).
    if (found) c.late_finds += 1;
    return found;
}

fn workMayBeThere(c: *percpu.PerCpu, me: *Thread) bool {
    if (!@atomicLoad(bool, &c.idle, .seq_cst)) return true; // chosen to run a ready thread
    if (@atomicLoad(State, &me.state, .seq_cst) != .blocked and me != @as(?*Thread, @ptrCast(@alignCast(c.idle_thread)))) return true;
    if (@atomicLoad(bool, &c.preempt_requested, .seq_cst)) return true;
    if (!c.runs_threads) return false;
    if (@atomicLoad(usize, &queues[c.id].len, .seq_cst) != 0) return true;
    // A thread that may run anywhere, waiting in another CPU's queue.
    for (0..percpu.count()) |i| {
        if (i != c.id and @atomicLoad(usize, &queues[i].free, .seq_cst) != 0) return true;
    }
    return false;
}

/// Have the halted (or polling) CPU `c` look for work: an interrupt,
/// unless it is polling and will see it anyway (`pollForWork`). The work
/// is to be visible already. Scheduler lock held.
fn wakeCpu(c: *percpu.PerCpu) void {
    if (@atomicLoad(bool, &c.polling, .seq_cst)) return;
    @atomicStore(u64, &c.wake_interrupts, c.wake_interrupts + 1, .monotonic);
    ipi.wake(c);
}

/// A thread `t` has just been put in a busy CPU's queue: if a CPU it may
/// run on is halted with nothing to run, end its halt so it takes the
/// thread over (`dequeue`). One thread, one CPU: the CPU is marked as no
/// longer idle, so the next thread wakes another. Scheduler lock held.
fn kickIdleCpu(t: *const Thread) bool {
    const me = percpu.current();
    for (0..percpu.count()) |i| {
        const c = percpu.get(i);
        if (c == me or !c.idle or !c.runs_threads or !allowed(t, i)) continue;
        @atomicStore(bool, &c.idle, false, .seq_cst);
        wakeCpu(c);
        return true;
    }
    return false;
}

/// A woken thread `t` is in the queue of `c`, which is busy, and no CPU
/// is idle to take it: have a CPU switch, so the woken one does not wait
/// for a slice to end (up to `SLICE_TICKS`). `c` if its thread has run
/// the preempt window (`preemptWindowNs`) at least -- it is interrupted
/// and switches at once; else, of the CPUs `t` may run on, the one whose
/// thread has used most of its slice (it takes `t` over from `c`'s
/// queue, `dequeue`). A thread that has not run the window since it got
/// the CPU is left alone, so threads waking each other cannot keep a
/// third from running; if every CPU's is such a one, `c` switches at the
/// window's end. Either way `armPreemptWindow` sets the window's end for
/// the CPU chosen: on this CPU the timer is armed at once, another is
/// interrupted and arms it as it takes the interrupt (`preemptRequested`).
/// The scheduler lock must be held.
fn preemptForWoken(t: *const Thread, c: *percpu.PerCpu) void {
    const best = if (preemptible(c)) c else blk: {
        var found: ?*percpu.PerCpu = null;
        for (0..percpu.count()) |i| {
            const other = percpu.get(i);
            if (!allowed(t, i) or !preemptible(other)) continue;
            if (found == null or other.slice_left < found.?.slice_left) found = other;
        }
        break :blk found orelse {
            // Every thread it could take a CPU from has only just got
            // its own. `c`, in whose queue `t` waits, switches at the
            // end of its thread's preempt window: its thread has run
            // until then, and `t` does not wait for a slice to end (five
            // ticks, when the thread there had just come back from a
            // third one that took the CPU for a moment: the network
            // card's thread, for a frame).
            if (c.runs_threads and !c.idle and c.thread != c.idle_thread) {
                c.preempt_requested = true;
                armPreemptWindow(c);
            }
            return;
        };
    };
    best.preempt_requested = true;
    armPreemptWindow(best);
}

/// Arm the preempt window's end for `c`'s running thread: an interrupt
/// then lets a thread woken within the window take the CPU over at the
/// window's end (`preemptForWoken` leaves the request standing until
/// then), rather than at the tick. On this CPU the window is armed at
/// once; another CPU is asked to switch, and arms it as it takes that
/// interrupt (`preemptRequested`).
fn armPreemptWindow(c: *percpu.PerCpu) void {
    c.preempt_due = c.window_end;
    if (c != percpu.current()) {
        ipi.preempt(c);
    } else {
        armWindowTimer(c);
    }
}

/// Set this CPU's timer for its preempt window's end (`preempt_due`),
/// unless it is set for that or sooner already: that interrupt sets it
/// again for what is due next (`timer.arm` after every one). Threads
/// waking each other on one CPU, each wake within the window, then cost
/// one interrupt a window, not a write of the timer each (under KVM, an
/// exit to the host).
fn armWindowTimer(c: *percpu.PerCpu) void {
    if (!apic.timerReady()) return;
    if (@atomicLoad(u64, &c.timer_deadline, .monotonic) <= c.preempt_due) return;
    timer.arm(.running);
}

fn preemptible(c: *const percpu.PerCpu) bool {
    if (!c.runs_threads or c.idle or c.preempt_requested) return false;
    if (c.thread == c.idle_thread) return false; // halting in its own thread
    return ranWindow(c); // it has run the preempt window since it got the CPU
}

/// The preempt window (`preemptible`): how long the thread running on a
/// CPU must run before a woken thread takes the CPU from it. Linux's
/// EEVDF slice minimum (0.75 ms) times 1 plus log2 of the CPUs (about
/// 2.25 ms on 4, 3 ms on 8). The guard keeps threads waking each other
/// from keeping a third from running; the window is far shorter than a
/// tick (`timer.NS_PER_TICK`), so a wake does not wait one.
pub fn preemptWindowNs() u64 {
    var cpus: u64 = @max(percpu.count(), 1);
    var scale: u64 = 1; // 1 plus log2 of the CPUs
    while (cpus > 1) : (cpus >>= 1) scale += 1;
    return 750_000 * scale;
}

/// Whether the thread running on `c` has run the preempt window since it
/// got the CPU (`switchToNext` sets `window_end`). False where no thread
/// runs on it yet. On the monotonic clock, whatever the clock's source is.
pub fn ranWindow(c: *const percpu.PerCpu) bool {
    if (c.window_end == 0) return false;
    return clock.nanos() >= c.window_end;
}

/// For tests: leave a request to switch threads standing on this CPU, as
/// `preemptForWoken` does for a thread that then blocks before the
/// interrupt is taken.
pub fn requestPreemptHere() void {
    const held = lock.acquire();
    defer lock.release(held);
    percpu.current().preempt_requested = true;
}

/// For tests: what two wakers do to CPU `i` while it halts with nothing
/// to run, when the second comes before the CPU has answered the first:
/// the first gives it thread `t` (from `create`, kept to `i`) and takes it
/// off the idle list; the second, finding it busy, asks it to switch for
/// a thread of its own (`preemptForWoken`), here `t` again, with only the
/// interrupt for that. False, having done nothing, if `i` is not halted
/// (idle and not polling) at the moment; then `t` is not started.
pub fn preemptHaltedCpu(i: usize, t: *Thread) bool {
    const held = lock.acquire();
    defer lock.release(held);
    const c = percpu.get(i);
    if (!c.idle or @atomicLoad(bool, &c.polling, .seq_cst) or !c.runs_threads or !allowed(t, i)) return false;
    if (t.id == 0) {
        t.id = next_id;
        next_id += 1;
    }
    pushOn(i, t);
    @atomicStore(bool, &c.idle, false, .seq_cst);
    c.preempt_requested = true;
    ipi.preempt(c);
    return true;
}

/// The interrupt `preemptForWoken` sends: switch threads, if the request
/// still stands.
pub fn preemptRequested() void {
    const c = percpu.current();
    {
        const held = lock.acquire();
        defer lock.release(held);
        if (!c.preempt_requested) return;
        // Within the window: the running thread keeps the CPU until the
        // window's end. Arm the window's interrupt so the woken thread
        // takes the CPU then, rather than now or at the tick.
        if (c.runs_threads and !ranWindow(c)) {
            armWindowTimer(c);
            return; // the request stands for the window's end
        }
        c.preempt_requested = false;
    }
    if (c.runs_threads) yield();
}

/// Wake thread `t`: if it is blocked, make it runnable; otherwise leave a
/// permit so its next `block` returns immediately. Does nothing to a dead
/// thread. Safe from interrupt handlers.
///
/// `t` must still exist. A waker knows that by holding the lock of the
/// condition `t` waits for, which `t` needs to stop waiting
/// (`docs/locking.md`): wake first, release that lock afterwards.
pub fn wake(t: *Thread) void {
    const held = lock.acquire();
    defer lock.release(held);
    if (t.state == .dead) return;
    t.wake_pending = true;
    if (t.state != .blocked) return;
    if (t.on_cpu) {
        // It is blocked but a CPU is still on its stack, idling in `block`
        // because nothing else was ready: it just carries on there. If that
        // is another CPU, it is halted and has to be told.
        @atomicStore(State, &t.state, .running, .seq_cst);
        const c = t.cpu.?;
        if (c != percpu.current()) wakeCpu(c);
    } else {
        t.state = .ready;
        tellOthers(t, enqueue(t), true);
    }
}

/// Create a thread that will run `entry`, without starting it: it runs
/// once `start` is called, and until then `destroy` takes it back.
///
/// `process` is the user process the thread belongs to, or null for a kernel
/// thread. The thread gets a guarded kernel stack from `kstack` and, if it
/// belongs to a process, clean extended CPU state (`fpu.initArea`); when `entry`
/// returns the thread exits. Returns `error.OutOfMemory` if an allocation
/// fails or all kernel stacks are in use.
pub fn create(entry: *const fn () void, process: ?*Process) !*Thread {
    const t = try heap.allocator.create(Thread);
    errdefer heap.allocator.destroy(t);
    const fpu_alloc: ?[]u8 = if (process != null) try heap.allocator.alloc(u8, fpu.areaSize() + fpu.AREA_ALIGN) else null;
    errdefer if (fpu_alloc) |a| heap.allocator.free(a);
    const stack = kstack.alloc() orelse return error.OutOfMemory;

    t.* = .{
        .id = 0, // `start` numbers it
        .stack = stack,
        .state = .ready,
        .rsp = context.initStack(@intFromPtr(stack.ptr) + stack.len, @intFromPtr(&firstRun), @intFromPtr(entry)),
        .process = process,
        .fpu_alloc = fpu_alloc,
    };
    if (t.fpuArea()) |area| fpu.initArea(area[0..fpu.areaSize()]);
    return t;
}

/// Free a thread from `create` that was never started.
pub fn destroy(t: *Thread) void {
    assert.check(.thread, t.id == 0 and t.link == .none, "destroying thread {d}, which was started", .{t.id});
    kstack.free(t.stack.?);
    if (t.fpu_alloc) |a| heap.allocator.free(a);
    if (t.groups) |g| g.release(heap.allocator);
    heap.allocator.destroy(t);
}

/// Give a thread from `create` its ID, without starting it: for a caller
/// that has to tell someone the ID before the thread runs (`clone`).
/// `start` does this itself otherwise. A thread with an ID can no longer
/// be taken back with `destroy`, only with `discard`.
pub fn assignId(t: *Thread) usize {
    const held = lock.acquire();
    defer lock.release(held);
    if (t.id == 0) {
        t.id = next_id;
        next_id += 1;
    }
    return t.id;
}

/// Free a thread that has an ID but was never started. It counts as a
/// thread that came and went.
pub fn discard(t: *Thread) void {
    assert.check(.thread, t.link == .none and !t.on_cpu, "discarding thread {d}, which was started", .{t.id});
    {
        const held = lock.acquire();
        defer lock.release(held);
        exited += 1;
    }
    kstack.free(t.stack.?);
    if (t.fpu_alloc) |a| heap.allocator.free(a);
    if (t.groups) |g| g.release(heap.allocator);
    heap.allocator.destroy(t);
    _ = reaped.fetchAdd(1, .release);
}

/// Give a thread from `create` its ID (if it has none) and put it in the
/// ready queue. From here on it runs, exits and is freed on its own.
pub fn start(t: *Thread) void {
    const held = lock.acquire();
    defer lock.release(held);
    if (t.id == 0) {
        t.id = next_id;
        next_id += 1;
    }
    if (comptime build_options.is_test) noteKernelThread(t);
    // As in `wake`, but for the switch asked of a busy CPU: a new thread
    // waits its turn.
    tellOthers(t, enqueue(t), false);
}

/// Make thread `t` notice, soon, that something has changed for it (its
/// process is ending): a thread that sleeps is woken, and one that runs on
/// another CPU is interrupted, so that it comes through the kernel and
/// looks. A thread that waits for something else goes back to waiting
/// unless the wait is one that ends for this (`WaitQueue.waitKillable`).
pub fn interrupt(t: *Thread) void {
    wake(t);
    const held = lock.acquire();
    defer lock.release(held);
    if (t.on_cpu) {
        if (t.cpu) |c| {
            if (c != percpu.current()) ipi.wake(c);
        }
    }
}

/// True if the calling thread belongs to a process that is ending, so
/// that the thread is to end too instead of waiting or returning to its
/// program (`process.dieIfKilled`).
pub fn dying() bool {
    const me = current();
    const p = me.process orelse return false;
    return proc.ending(p) or proc.endsForExec(p, me);
}

/// True if the calling thread is to stop waiting: its process is ending,
/// or a signal it does not block has come for it, which it is to take on
/// its way back to the program (`signal.zig`). Waits a program may be in
/// for as long as it likes look at this; the system call then returns
/// `EINTR` (and may be made again). The open file the call goes through
/// taken back ends them too (`revoke.zig`); the call then fails with
/// `ENODEV` (`syscall.dispatch`).
pub fn interrupted() bool {
    const me = current();
    return dying() or @atomicLoad(usize, &me.call_file, .seq_cst) & 1 != 0 or @import("signal.zig").pending(me);
}

/// Create a thread that runs `entry` and put it in the ready queue: `create`
/// and `start` in one.
pub fn spawn(entry: *const fn () void, process: ?*Process) !*Thread {
    const t = try create(entry, process);
    start(t);
    return t;
}

/// Record `stack` as the boot thread's kernel stack. Called once by `kmain`
/// right before it moves off the bootloader's stack, so that the boot thread
/// has a guard page like every other thread and fault reports know its stack.
///
/// The boot CPU is told of it too, as a switch tells a CPU of the stack of
/// the thread it switches to: until the first switch on the boot CPU, which
/// may come late (a boot thread that never has to wait), it would otherwise
/// have no kernel stack for an entry from ring 3. Nothing runs in ring 3
/// before a switch, so nothing went wrong; but "a CPU's kernel stack is its
/// running thread's" then holds from the start, as it does on the others
/// (`adoptCpu`).
pub fn adoptBootStack(stack: []u8) void {
    assert.check(.thread, current() == &boot_thread and boot_thread.stack == null, "adoptBootStack called twice or too late", .{});
    boot_thread.stack = stack;
    const top = @intFromPtr(stack.ptr) + stack.len;
    gdt.setKernelStack(top);
    percpu.setKernelStack(top);
    giveInterruptStack(percpu.current());
}

/// Give CPU `c` its interrupt stack (`PerCpu.irq_stack_top`): a kernel
/// stack like a thread's, with its guard page. Without memory for one the
/// CPU goes on as before, its interrupts on the stacks they land on.
fn giveInterruptStack(c: *percpu.PerCpu) void {
    const s = kstack.alloc() orelse return;
    c.irq_stack_base = @intFromPtr(s.ptr);
    c.irq_stack_top = @intFromPtr(s.ptr) + s.len;
}

/// The most any CPU's interrupt stack has been used, in kernels that
/// measure stack use; null otherwise.
pub fn interruptStackPeak() ?usize {
    var most: ?usize = null;
    for (0..percpu.count()) |i| {
        const c = percpu.get(i);
        if (c.irq_stack_top == 0) continue;
        const s = @as([*]const u8, @ptrFromInt(c.irq_stack_base))[0 .. c.irq_stack_top - c.irq_stack_base];
        const used = kstack.used(s) orelse return null;
        most = @max(most orelse 0, used);
    }
    return most;
}

/// Make the boot thread the boot CPU's running thread. Called once, right
/// after `percpu.init`.
pub fn init() void {
    const c = percpu.current();
    c.thread = &boot_thread;
    c.slice_left = SLICE_TICKS;
    boot_thread.cpu = c;
}

/// Give CPU `c` a thread to idle in, for a CPU whose first thread goes on
/// to do other things: the boot CPU, whose boot thread runs the rest of
/// boot and may end up on any CPU. (The other CPUs idle in the thread they
/// started in.) The thread only ever runs on `c`, when `c` has nothing
/// else and must leave the thread it ran: see `switchToNext`. Returns
/// `error.OutOfMemory` if there is no memory for it.
pub fn createIdle(c: *percpu.PerCpu) !void {
    const t = try create(idleBody, null);
    t.state = .blocked;
    {
        const held = lock.acquire();
        defer lock.release(held);
        t.id = next_id;
        next_id += 1;
        c.idle_thread = t;
    }
}

fn idleBody() void {
    retire();
}

/// Create the thread that CPU `c` starts in: the context it runs on `stack`
/// from its first instruction of kernel code. Called for a CPU that is
/// about to be started, by the CPU that starts it. The thread is running
/// from the outset and never in the ready queue until it is switched away
/// from. Returns `error.OutOfMemory` if there is no memory for it.
pub fn adoptCpu(c: *percpu.PerCpu, stack: []u8) !*Thread {
    const t = try heap.allocator.create(Thread);
    t.* = .{ .id = 0, .stack = stack, .state = .running, .on_cpu = true, .cpu = c };
    {
        const held = lock.acquire();
        defer lock.release(held);
        t.id = next_id;
        next_id += 1;
    }
    c.thread = t;
    c.idle_thread = t;
    c.slice_left = SLICE_TICKS;
    giveInterruptStack(c);
    const top = @intFromPtr(stack.ptr) + stack.len;
    c.kernel_rsp = top;
    c.tables.?.tss.rsp0 = top;
    return t;
}

/// Switch to the next ready thread, if there is one.
///
/// A running thread goes back to the tail of its CPU's ready queue; a blocked or
/// dead one does not. Loads the next thread's address space (if it belongs
/// to a process; a kernel thread keeps the one that is loaded), kernel stack
/// and extended CPU state (saving the previous thread's), resets the time
/// slice and switches context. Everything happens with interrupts off, on
/// the previous thread's kernel stack, which stays mapped in every address
/// space. When this thread is scheduled again, frees any zombie threads
/// and returns. No spinlock may be held.
pub fn yield() void {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    spinlock.assertHeld(0, "yielding");
    lock.take();
    _ = switchToNext();
    const dead = takeZombies();
    lock.drop();
    reap(dead);
}

/// `sched_yield` as `docs/decisions.md` defines it: if another
/// thread waits in this CPU's queue, run it; otherwise return at once,
/// without the scheduler lock (spinning runtimes call this millions of
/// times a second, on every CPU). It never sleeps, and never moves the
/// caller or takes threads over from other CPUs.
pub fn yieldIfWaiting() void {
    const flags = cpu.saveAndDisableInterrupts();
    const waiting = @atomicLoad(usize, &queues[percpu.current().id].len, .seq_cst);
    cpu.restoreInterrupts(flags);
    if (waiting != 0) yield();
}

/// Whether the running thread should give up its CPU now: another thread
/// waits in this CPU's queue, or a switch was asked for (a tick ended its
/// time slice, or another CPU woke a thread for this one). For code that
/// spins by choice and should stop for it (`sync/mutex.zig`; Linux's
/// `need_resched`). Without the scheduler lock: a glance.
pub fn shouldYield() bool {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const c = percpu.current();
    if (@atomicLoad(usize, &queues[c.id].len, .monotonic) != 0) return true;
    return @atomicLoad(bool, &c.preempt_requested, .monotonic) or c.switch_for_tick or c.switch_for_preempt;
}

/// The switch behind `yield`. Returns false, having done nothing, if no
/// other thread is ready. The scheduler lock is held on entry and on
/// return, but not by the same thread in between: it is handed to the
/// thread switched to, and whichever thread later switches back to this
/// one hands it over again.
fn switchToNext() bool {
    spinlock.assertHeld(1, "switching threads");
    const c = percpu.current();
    // Never from an interrupt taken while idling (`idleOnce`).
    assert.check(.thread, !c.in_idle, "switching threads from inside idleOnce on CPU {d}", .{c.id});
    // No longer lazy, and flushed if a flush passed this CPU by, before a
    // thread of the address space it has loaded runs (`idleOnce` has done
    // it already; this is the one place every switch passes).
    vmm.leaveLazy();
    const prev = current();
    const next: *Thread = (if (c.runs_threads) dequeue(c) else null) orelse blk: {
        // Nothing to take from the queue. The CPU halts where it is,
        // unless it has a thread of its own to do that in (`idle_thread`,
        // which sits blocked in `retire` and is in no queue) and a reason
        // to leave this one: the CPU is parked, so it may not
        // go on running `prev`; `prev` may no longer run on it (its
        // affinity), and waits in the queue of one it may run on; or
        // `prev` has exited, and would not be freed for as long as the
        // CPU idled on its stack.
        const idle: *Thread = @ptrCast(@alignCast(c.idle_thread orelse return false));
        if (prev == idle) return false;
        if (c.runs_threads and prev.state != .dead and allowed(prev, c.id)) return false;
        break :blk idle;
    };
    assert.check(.thread, next != prev and !next.on_cpu, "thread {d} is to be run while on a CPU", .{next.id});

    // Safe before the switch only because the lock is held across it:
    // nobody can take `prev` from the queue while this CPU is on its stack.
    if (prev.state == .running) {
        prev.state = .ready;
        // Switched away from while it could run on: it comes back to what
        // is left of its slice, not to a new one. With a new one each
        // time, a thread that a third one took the CPU from for a moment
        // (the network card's, for a frame) had "not run a tick yet" when
        // it came back, was not to be preempted (`preemptible`), and a
        // thread woken just then waited its whole slice out. A slice used
        // up, or not begun, is a new one: a whole slice, said as such
        // (never 0, which is a woken thread's: `asked` below).
        prev.slice_rest = if (c.slice_left != 0 and c.slice_left < SLICE_TICKS) c.slice_left else SLICE_TICKS;
        if (c.runs_threads and allowed(prev, c.id)) {
            // Back in this CPU's queue; an idle CPU may take it over, so
            // it need not wait for this one to come back to it.
            pushOn(c.id, prev);
            _ = kickIdleCpu(prev);
        } else {
            _ = enqueue(prev); // it may not stay here (parked, or its affinity)
        }
    }
    const now = stats.rdtsc();
    // (A thread made ready by another CPU has that CPU's reading in
    // `ready_since`, which may be a moment ahead of this one's.)
    if (prev.process) |p| {
        // Its CPU-time timers and limit have the time since its last
        // sample (`sampleCpuTime`): the tick that looks at them next
        // finds it there.
        if (p.cpu_watch.load(.monotonic)) proc.chargeAtSwitch(p, prev, now -| unchargedSince(prev));
    }
    // Its run time, and that it runs no more: a reader on another CPU
    // (`runTime`) sees both or neither.
    beginRunUpdate(prev);
    if (prev.run_since != 0) @atomicStore(u64, &prev.run_cycles, prev.run_cycles +| stats.cyclesSince(now, prev.run_since), .release);
    @atomicStore(u64, &prev.run_since, 0, .release);
    endRunUpdate(prev);
    if (next.ready_since != 0) next.wait_cycles +|= stats.cyclesSince(now, next.ready_since);
    next.ready_since = 0;
    beginRunUpdate(next);
    @atomicStore(u64, &next.run_since, now, .release);
    endRunUpdate(next);
    next.slices += 1;
    next.state = .running;
    next.on_cpu = true;
    if (next.rseq.area != 0) next.rseq_resume = true;
    next.cpu = c;
    c.thread = next;
    c.slice_left = if (next.slice_rest != 0) next.slice_rest else SLICE_TICKS;
    // The preempt window of the thread that now runs: it is taken from
    // for a woken thread once it has run the window (`preemptible`). The
    // window's end is armed when a thread is woken within it
    // (`preemptForWoken`), or here if one is already waiting to take the
    // CPU (`asked`, below), so a switch with nothing waiting neither
    // touches the timer nor costs an extra interrupt.
    c.window_end = clock.nanos() + preemptWindowNs();
    // A woken thread asked for this CPU (`preemptForWoken`), and the CPU
    // goes back to a thread that was switched away from while it could
    // run on (it comes back to the rest of its slice, or to a new one if
    // it had used its slice up) while others still wait: the request
    // stands, for the next of them, from the first tick after this one's
    // first (`tick`). Cleared, it left the woken thread waiting out a
    // slice: woken while a third thread had the CPU, it was queued behind
    // the thread the third had taken the CPU from, and a second wake of
    // it found it ready already and asked nothing. (Taken at the end of
    // its slice, that thread came back to a whole new one, and the woken
    // one waited all of it.)
    const asked = c.preempt_requested and next.slice_rest != 0 and queues[c.id].len != 0;
    next.slice_rest = 0;
    c.preempt_requested = asked;
    // A request that stands is for the window's end. One that the switch
    // answered leaves the window unarmed: if its interrupt is still set,
    // it comes once and finds nothing asked (`tick`).
    if (asked) {
        c.preempt_due = c.window_end;
        armWindowTimer(c);
    } else c.preempt_due = std.math.maxInt(u64);
    switches += 1;

    if (next.stack) |s| {
        const top = @intFromPtr(s.ptr) + s.len;
        gdt.setKernelStack(top); // for interrupts from ring 3
        percpu.setKernelStack(top); // for syscalls
    }

    // A kernel thread uses kernel addresses only, and those are mapped the
    // same in every address space: it runs on whichever is loaded, and CR3
    // (and the TLB) is left alone. `process.exit` takes an address space
    // away from every CPU before it is destroyed.
    if (next.process) |p| {
        assert.check(.thread, p.root != 0, "thread {d} is to run in a process that has exited", .{next.id});
        if (p.root != vmm.loadedRoot()) vmm.loadRoot(p.root);
    }

    // A program can change its bases itself: what they are now is prev's.
    if (prev.process != null) saveUserBases(prev);
    fpu.switchState(prev.fpuAreaAtSwitch(), next.fpuAreaAtSwitch());
    if (next.process != null) percpu.setUserBases(next.fs_base, next.gs_base);

    switched_from = prev;
    context.switchTo(&prev.rsp, next.rsp);
    finishSwitch(); // we're running again, switched to by some other thread
    return true;
}

/// The first thing a thread does when it gets a CPU, on its own stack, with
/// the scheduler lock still held from the other side of the switch: the
/// thread it was switched from is off its stack now. Only from here on may
/// that thread be run by another CPU (once the lock is released) or, if it
/// has exited, be freed.
fn finishSwitch() void {
    const prev = switched_from.?;
    switched_from = null;
    prev.on_cpu = false;
    if (prev.state == .dead) {
        prev.link = .zombie_list;
        prev.next = zombies;
        zombies = prev;
    }
}

/// Stop running the current thread for good without freeing it: it blocks
/// and nothing wakes it, so it never gets the CPU again. For the boot
/// thread once the system is up. While no other thread is ready, the CPU
/// sleeps here or in `block` of whichever thread blocked last. Never returns.
pub fn retire() noreturn {
    _ = cpu.saveAndDisableInterrupts(); // `block` wants them off; it turns them on to sleep
    while (true) block();
}

fn beginRunUpdate(t: *Thread) void {
    @atomicStore(u32, &t.run_seq, t.run_seq +% 1, .release);
}

fn endRunUpdate(t: *Thread) void {
    @atomicStore(u32, &t.run_seq, t.run_seq +% 1, .release);
}

/// What `t` has had of a CPU (TSC cycles) up to now, the slice it is in
/// included: from any CPU, without a lock. Never less than a reading
/// before it, as long as `t` is not freed meanwhile (the caller sees to
/// that: it is the caller, or the tree lock is held).
pub fn runTime(t: *const Thread) u64 {
    while (true) {
        const seq = @atomicLoad(u32, &t.run_seq, .acquire);
        if (seq & 1 != 0) {
            std.atomic.spinLoopHint();
            continue;
        }
        const cycles = @atomicLoad(u64, &t.run_cycles, .acquire);
        const since = @atomicLoad(u64, &t.run_since, .acquire);
        const now = stats.rdtsc();
        if (@atomicLoad(u32, &t.run_seq, .acquire) != seq) continue;
        return cycles +| (if (since != 0) stats.cyclesSince(now, since) else 0);
    }
}

/// Where the time of `t` not yet charged to its process's CPU-time timers
/// and limit begins (`sampleCpuTime`, `switchToNext`): its last sample,
/// the start of its slice, or the moment the watch began, whichever is
/// last.
fn unchargedSince(t: *const Thread) u64 {
    return @max(@max(t.sample_at, t.run_since), @atomicLoad(u64, &t.watch_from, .monotonic));
}

/// The CPU time of `t` (cycles) at the moment `now` its process's CPU
/// time begins to be watched, and from then on charged from `now`: the
/// time it ran before is not charged again from its last sample, which
/// may be up to `timer.ALONE_SAMPLE_NS` back. Tree lock held.
pub fn watchFrom(t: *Thread, now: u64) u64 {
    @atomicStore(u64, &t.watch_from, now, .monotonic);
    while (true) {
        const seq = @atomicLoad(u32, &t.run_seq, .acquire);
        if (seq & 1 != 0) {
            std.atomic.spinLoopHint();
            continue;
        }
        const cycles = @atomicLoad(u64, &t.run_cycles, .acquire);
        const since = @atomicLoad(u64, &t.run_since, .acquire);
        if (@atomicLoad(u32, &t.run_seq, .acquire) != seq) continue;
        return cycles +| (if (since != 0) stats.cyclesSince(now, since) else 0);
    }
}

/// The timer interrupted this CPU, in the program if `user`: the time of
/// the thread here since its last sample is user or system time
/// (`cputime.zig`), and goes to its process's CPU-time timers and limit,
/// if it has any. From the timer interrupt, before anything else.
pub fn sampleCpuTime(user: bool) void {
    const c = percpu.currentIfReady() orelse return;
    const t: *Thread = @ptrCast(@alignCast(c.thread orelse return));
    const p = t.process orelse return;
    if (t.run_since == 0) return;
    const now = stats.rdtsc();
    const d = now -| unchargedSince(t);
    @atomicStore(u64, &t.sample_at, now, .monotonic);
    if (user) {
        @atomicStore(u64, &t.user_sampled, t.user_sampled +| d, .monotonic);
    } else {
        @atomicStore(u64, &t.sys_sampled, t.sys_sampled +| d, .monotonic);
    }
    if (p.cpu_watch.load(.monotonic)) proc.chargeAtTick(p, d, user);
}

/// Whether the thread on `c` has a process whose CPU time is watched
/// (CPU-time timers, `RLIMIT_CPU`): its CPU then takes every tick, as
/// they are looked at in it.
pub fn cpuTimeWatched(c: *const percpu.PerCpu) bool {
    const t: *const Thread = @ptrCast(@alignCast(c.thread orelse return false));
    const p = t.process orelse return false;
    return p.cpu_watch.load(.monotonic);
}

/// Whether the thread on `c` runs a program (its time is sampled while
/// it runs alone, `timer.arm`).
pub fn runsProgram(c: *const percpu.PerCpu) bool {
    const t: *const Thread = @ptrCast(@alignCast(c.thread orelse return false));
    return t.process != null;
}

/// Timer interrupt: at the CPU's tick (`is_tick`; not an interrupt that
/// came for a kernel timer only), count down the current thread's time
/// slice, and ask for it to be preempted once the slice is used up.
/// Called from the timer interrupt handler, which may be on the interrupt
/// stack: the switch itself is `afterInterrupt`'s.
pub fn tick(is_tick: bool) void {
    const c = percpu.current();
    if (!c.runs_threads) {
        // Parked while it was running a thread: give the thread back.
        if (c.thread != c.idle_thread) c.switch_for_tick = true;
        return;
    }
    if (!is_tick) {
        // Came for a timer, or for the end of the running thread's preempt
        // window (`switchToNext` set the timer for it): a switch asked for
        // on this CPU (`preemptForWoken`) happens then, the thread having
        // run the window by now, rather than waiting for the tick.
        if (c.preempt_requested and ranWindow(c)) c.switch_for_tick = true;
        return;
    }
    if (c.slice_left > 0) c.slice_left -= 1;
    // The slice is used up, or a thread woken on this CPU is to have it
    // (`preemptForWoken`; the switch clears the request): the window is
    // shorter than a tick, so by any tick the thread here has run it.
    if (c.slice_left == 0 or c.preempt_requested) c.switch_for_tick = true;
}

/// The switch of threads an interrupt's handler asked for (the timer's
/// for a slice used up, another CPU's for a thread it woke), made when
/// the handler has returned and the CPU is back on the interrupted
/// thread's own stack. On the interrupt stack a switch would leave the
/// thread suspended there, and the next interrupt would run over it.
/// Called by the interrupt entry with interrupts off.
pub fn afterInterrupt() void {
    const c = percpu.current();
    if (c.on_irq_stack) return; // an interrupt inside a handler: the outer one's exit does it
    const for_tick = c.switch_for_tick;
    const for_preempt = c.switch_for_preempt;
    if (!for_tick and !for_preempt) return;
    // Cleared before the switch: when this thread runs again it may be on
    // another CPU, whose requests are not this interrupt's.
    c.switch_for_tick = false;
    c.switch_for_preempt = false;
    // Taken while the CPU idles (`idleOnce`): no switch from in there. The
    // halt is over, and the CPU sets its timer for running, stops saying
    // it polls and is idle, and then switches, with the lock (`block`'s
    // loop); `preempt_requested` stays for that switch to clear.
    if (c.in_idle) return;
    if (for_tick) yield();
    if (for_preempt) preemptRequested();
}

/// Terminate the current thread. It is marked dead; the next thread to run
/// puts it on the zombie list, once this CPU has left its stack, and frees
/// its stack and its process (if any). Never returns.
pub fn exit() noreturn {
    _ = cpu.saveAndDisableInterrupts(); // never restored: this thread is done
    spinlock.assertHeld(0, "exiting");
    lock.take(); // released by the thread that is switched to
    const me = current();
    assert.check(.thread, me.state == .running and me.link == .none, "thread {d} exits in state {t} ({t})", .{ me.id, me.state, me.link });
    assert.check(.thread, me.wait_queue == null, "thread {d} exits while on a wait queue", .{me.id});
    me.state = .dead;
    exited += 1;
    // After it is counted as exited, so that it is always in one count.
    if (me.leaving) _ = leaving.fetchSub(1, .release);
    // Never comes back from the switch. If nothing is ready (every other
    // thread sleeps), idle on this stack until an interrupt wakes one.
    while (true) {
        if (!switchToNext()) idleOnce();
    }
}

/// Keep `t` to the CPUs of `mask` (`sched_setaffinity`); `mask` names one
/// that runs threads (the caller checks). A thread that waits in the queue
/// of a CPU it may no longer run on moves; one that runs on such a CPU is
/// switched off it soon (it moves when it is put back in a queue).
pub fn setAffinity(t: *Thread, mask: u64) void {
    const held = lock.acquire();
    defer lock.release(held);
    if (t.link == .ready_queue) {
        // Out of whichever queue it is in, then placed anew.
        for (0..percpu.count()) |i| {
            var before: ?*Thread = null;
            var it = queues[i].head;
            while (it) |one| : ({
                before = one;
                it = one.next;
            }) {
                if (one != t) continue;
                takeFrom(i, t, before);
                t.affinity = mask;
                _ = enqueue(t);
                return;
            }
        }
    }
    t.affinity = mask;
    if (t.state == .running and t.cpu != null and !allowed(t, t.cpu.?.id)) {
        const c = t.cpu.?;
        c.preempt_requested = true;
        if (c == percpu.current()) c.slice_left = 0 else ipi.preempt(c);
    }
}

/// If the calling thread may no longer run on its CPU, switch off it now
/// (to one it may run on), as Linux moves a thread before
/// `sched_setaffinity` returns.
pub fn moveIfNotAllowed() void {
    const me = current();
    const flags = cpu.saveAndDisableInterrupts();
    const here = percpu.current().id;
    cpu.restoreInterrupts(flags);
    if (!allowed(me, here)) yield();
}

/// The CPUs `t` may run on.
pub fn affinityOf(t: *const Thread) u64 {
    const held = lock.acquire();
    defer lock.release(held);
    return t.affinity;
}

/// Park or unpark CPU number `n` (not one whose first thread still runs): see "Several CPUs" at
/// the top of the file. Returns at once; a CPU that is told to park gives
/// up its thread at its next timer tick, or sooner if the thread blocks,
/// and `isParked` says when it has.
pub fn setParked(n: usize, parked: bool) void {
    const c = percpu.get(n);
    assert.check(.thread, c.idle_thread != null, "CPU {d} cannot be parked", .{n});
    const held = lock.acquire();
    defer lock.release(held);
    c.runs_threads = !parked;
    if (parked) {
        // What waits in its queue goes to the CPUs that run threads.
        while (queues[c.id].head) |t| {
            takeFrom(c.id, t, null);
            _ = enqueue(t);
        }
    }
    if (c != percpu.current()) {
        // It may be halted: unparked, to look at the ready queue; parked,
        // to leave the stack of a blocked thread it idles on (it goes to
        // its idle thread, `switchToNext`).
        c.idle = false;
        ipi.wake(c);
    }
}

/// True if CPU number `n` is parked and has given up the thread it ran.
pub fn isParked(n: usize) bool {
    const c = percpu.get(n);
    const held = lock.acquire();
    defer lock.release(held);
    return !c.runs_threads and c.thread == c.idle_thread;
}

/// Record in `t`, the thread this CPU runs or last ran in ring 3, the FS
/// and GS base its user code has now. Interrupts must be off.
fn saveUserBases(t: *Thread) void {
    const b = percpu.userBases();
    t.fs_base = b.fs;
    t.gs_base = b.gs;
}

/// The calling thread's FS and GS base as its user code has them now.
pub fn userBases() struct { fs: u64, gs: u64 } {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const me = current();
    if (me.process != null) saveUserBases(me);
    return .{ .fs = me.fs_base, .gs = me.gs_base };
}

/// Set the FS or GS base of the calling thread's user code, now and
/// whenever it runs again.
pub fn setUserBase(which: enum { fs, gs }, value: u64) void {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const me = current();
    saveUserBases(me); // the other one, as the program may have set it
    switch (which) {
        .fs => me.fs_base = value,
        .gs => me.gs_base = value,
    }
    percpu.setUserBases(me.fs_base, me.gs_base);
}

/// Threads freed since boot. With `spawnedCount`, tests use it to see that
/// every thread that exited was reaped, once.
pub fn reapedCount() usize {
    return reaped.load(.acquire);
}

/// The calling thread `t` has left its process's list of threads and is
/// on its way to `exit`: counted as leaving until it gets there. Without
/// this, it is for a moment in no count at all (not its process's, not
/// the exited ones'), and a test that waits for memory to settle would
/// measure while it is still to be freed.
pub fn noteLeaving(t: *Thread) void {
    if (t.leaving) return;
    t.leaving = true;
    _ = leaving.fetchAdd(1, .release);
}

/// Threads between their process's list and `exit` (`noteLeaving`).
pub fn leavingCount() usize {
    return leaving.load(.acquire);
}

/// Threads that have exited since boot. The difference to `reapedCount` is
/// the threads that are gone but not freed yet: on the way off their CPU,
/// or waiting for the next thread switch on any CPU.
pub fn exitedCount() usize {
    const held = lock.acquire();
    defer lock.release(held);
    return exited;
}

/// Threads created since boot (not counting the boot thread).
pub fn spawnedCount() usize {
    const held = lock.acquire();
    defer lock.release(held);
    return next_id - 1;
}

/// For tests: the thread CPU `i` runs and what is left of its slice,
/// read together under the scheduler lock. A switch sets the two one
/// after the other, so read apart they may be of two threads.
pub fn runningOn(i: usize) struct { thread: ?*anyopaque, slice_left: u32, fresh: bool, switch_asked: bool, queued: usize } {
    const held = lock.acquire();
    defer lock.release(held);
    const c = percpu.get(i);
    return .{ .thread = c.thread, .slice_left = c.slice_left, .fresh = !ranWindow(c), .switch_asked = c.preempt_requested, .queued = queues[i].len };
}

/// Context switches since boot.
pub fn switchCount() usize {
    const held = lock.acquire();
    defer lock.release(held);
    return switches;
}

/// Times the CPU this is called on was halted because no thread was
/// ready, since boot.
pub fn haltCount() usize {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    return percpu.current().halts;
}

/// Record how much of its kernel stack the current thread has used so far
/// (see `kstack.record`) and return it; null if usage is not measured or the
/// thread has no stack of its own yet. Exited threads are recorded when they
/// are reaped; this is for threads that never exit, like the boot thread.
pub fn recordStackUsage() ?usize {
    const me = current();
    const stack = me.stack orelse return null;
    const bytes = kstack.used(stack) orelse return null;
    kstack.record(me.id, bytes);
    return bytes;
}

/// Return the thread that is currently running.
pub fn current() *Thread {
    const t = percpu.currentThread() orelse return &boot_thread; // before `init`
    return @ptrCast(@alignCast(t));
}

/// Return the ID of the thread that is currently running. The boot thread has ID 0.
pub fn id() usize {
    return current().id;
}

/// First code a new thread runs, reached through `thread_trampoline` (see
/// `context.initStack`). It was switched to like any other thread, so it
/// finishes that switch and releases the scheduler lock; then it enables
/// interrupts, calls the thread's entry function and exits the thread when
/// it returns.
fn firstRun(entry: usize) callconv(.c) noreturn {
    finishSwitch();
    const dead = takeZombies();
    lock.drop();
    reap(dead);
    asm volatile ("sti"); // new threads begin inside a switch, with interrupts off
    const f: *const fn () void = @ptrFromInt(entry);
    f();
    exit();
}
