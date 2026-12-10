//! A mutex for kernel code that may block while holding it.
//!
//! Unlike a spinlock, a `Mutex` leaves interrupts on and lets its holder be
//! preempted, sleep, or wait for I/O; threads that want it meanwhile sleep
//! on its wait queue. Use it for anything longer than a few instructions.
//! Never from an interrupt handler, and never while holding a spinlock.
//!
//! As Linux's mutex (`kernel/locking/mutex.c`), it is taken by whoever
//! comes to it free, not handed to a sleeper while it is idle:
//! - **Spinning while the owner runs.** A thread that finds the mutex held
//!   by a thread running on a CPU waits for it there, for a while
//!   (`SPIN_CYCLES`, about 20 µs), instead of sleeping: a mutex held for a
//!   few microseconds is free again before a sleeper could have been
//!   woken. It sleeps as soon as the owner is not on a CPU (it sleeps or
//!   waits for I/O), another thread waits for its own CPU, or the while is
//!   up. One thread spins at a time, the others sleep; none spins with
//!   interrupts off.
//! - **Taken, not handed over.** `unlock` leaves the mutex free and wakes
//!   the thread that has waited longest; a thread that comes to it first
//!   (spinning, or just arriving) may take it before the woken one runs.
//!   The woken one then waits again at the head of the queue.
//! - **Handed over after a while, so nobody starves.** A woken thread that
//!   finds the mutex taken again, having waited `HANDOFF_CYCLES` (about 1 ms) or
//!   more, asks for it: the next `unlock` makes it the owner before it
//!   runs, as every `unlock` once did (Linux's `MUTEX_FLAG_HANDOFF`).
//!
//! Before 2026-12-10 every `unlock` handed the mutex to the longest waiter:
//! with several threads at a mutex held for 1.5 µs a time (myfs's
//! `change`), each waited 7.4 µs, most of it for the next owner to be
//! woken while the mutex was idle (`docs/development.md`, FS-2).
//!
//! Not recursive: locking a mutex the caller already holds is a bug and
//! panics, as does unlocking one it does not hold.
//!
//! The owner, the queue of waiters and the hand-over asked for are
//! protected by a spinlock inside the mutex (`guard`), held for a few
//! instructions: looking at the owner and taking the mutex, or joining the
//! queue, is one step that no other CPU can get into
//! (`tests/models/mutex.zig`). A spinner reads the owner without it, and
//! takes the mutex under it.

const std = @import("std");
const thread = @import("../thread.zig");
const WaitQueue = @import("wait_queue.zig").WaitQueue;
const spinlock = @import("spinlock.zig");
const SpinLock = spinlock.SpinLock;
const panicFmt = @import("../debug/panic.zig").panicFmt;
const percpu = @import("../../arch/x86_64/percpu.zig");
const clock = @import("../clock.zig");
const cpu = @import("../../arch/x86_64/cpu.zig");

const Thread = thread.Thread;

/// How long a thread spins for a mutex whose owner runs, at most, in TSC
/// cycles (the clock's time is not read here: a mutex is taken before
/// the clock has a source): about 20 µs at 3 GHz, a few times a short
/// hold, far below a time slice.
pub const SPIN_CYCLES: u64 = 60_000;
/// `SPIN_CYCLES`, changed only by tests (made long, so that only the
/// other rules end a spin).
pub var spin_cycles: u64 = SPIN_CYCLES;
/// How long a thread waits before the mutex is handed to it, in TSC
/// cycles: about 1 ms at 3 GHz (Linux's is of that order: a woken waiter
/// that loses the mutex again asks for it).
pub const HANDOFF_CYCLES: u64 = 3_000_000;

// The rules of spinning for a sleeping lock, the mutex's and `RwLock`'s.

/// Become the lock's one spinner (`spinner`, the lock's flag); false if
/// this thread is not to spin: one CPU only, interrupts off (nothing else
/// could run on this CPU meanwhile, and the caller sleeps in any case), or
/// another thread spins for the lock already.
pub fn spinStart(spinner: *bool) bool {
    if (percpu.count() < 2 or cpu.readFlags() & (1 << 9) == 0) return false;
    return @cmpxchgStrong(bool, spinner, false, true, .acquire, .monotonic) == null;
}

pub fn spinEnd(spinner: *bool) void {
    @atomicStore(bool, spinner, false, .release);
}

/// The spin is to end: its time (`until`, TSC) is up, or another thread
/// waits for this CPU (`thread.shouldYield`, Linux's `need_resched`).
pub fn spinOver(until: u64) bool {
    return clock.rdtsc() >= until or thread.shouldYield();
}

/// Whether `t` is on a CPU now: compared with each CPU's running thread,
/// never read through (it may have exited since it was seen).
pub fn running(t: *Thread) bool {
    for (0..percpu.count()) |n| {
        if (@atomicLoad(?*anyopaque, &percpu.get(n).thread, .monotonic) == @as(*anyopaque, t)) return true;
    }
    return false;
}

/// A sleeping lock (the file's top comment says how).
pub const Mutex = struct {
    /// Protects `owner`, `waiters` and `handoff`.
    guard: SpinLock = .{ .rank = .condition },
    /// The thread that holds the mutex, or null if it is free. Read
    /// without `guard` by spinners only.
    owner: ?*Thread = null,
    waiters: WaitQueue = .{},
    /// The thread at the head of the queue has waited long: the next
    /// `unlock` hands the mutex to it.
    handoff: bool = false,
    /// A thread spins for the mutex: others that come meanwhile sleep
    /// rather than spin too, so that the CPUs do not all pull at one
    /// cache line (Linux queues its spinners, `osq_lock`, for the same).
    /// Atomic, without `guard`.
    spinner: bool = false,

    /// Take the mutex: at once if it is free, else spinning while its
    /// owner runs, else sleeping until it is free or handed over.
    pub fn lock(self: *Mutex) void {
        const me = thread.current();
        {
            const held = self.guard.acquire();
            defer self.guard.release(held);
            spinlock.assertHeld(1, "locking a mutex"); // it may sleep
            if (self.owner == me) panicFmt("mutex: thread {d} locks a mutex it already holds", .{me.id});
            if (self.takeFree(me)) return;
        }
        if (self.spin(me)) return;
        self.sleepFor(me);
    }

    /// Take the mutex if it is free and nobody asked for it to be handed
    /// over; `guard` held.
    fn takeFree(self: *Mutex, me: *Thread) bool {
        if (self.owner != null or self.handoff) return false;
        @atomicStore(?*Thread, &self.owner, me, .monotonic);
        return true;
    }

    /// Wait on this CPU while the owner runs on one, for `SPIN_CYCLES` at
    /// most; true if the mutex was taken meanwhile.
    /// One spinner at a time (`spinner`); none with interrupts off, where
    /// nothing else could run on this CPU meanwhile; and it stops as soon
    /// as another thread waits for this CPU (`thread.shouldYield`).
    fn spin(self: *Mutex, me: *Thread) bool {
        if (!spinStart(&self.spinner)) return false;
        defer spinEnd(&self.spinner);
        const until = clock.rdtsc() +| spin_cycles;
        while (true) {
            const owner = @atomicLoad(?*Thread, &self.owner, .monotonic);
            if (owner == null) {
                const held = self.guard.acquire();
                defer self.guard.release(held);
                if (self.takeFree(me)) return true;
                if (self.handoff) return false;
            } else if (!running(owner.?)) return false;
            if (spinOver(until)) return false;
            std.atomic.spinLoopHint();
        }
    }

    /// Sleep on the queue until the mutex is free (and taken) or handed
    /// over. A thread woken that finds it taken again waits at the head
    /// of the queue, and asks for it to be handed over once it has waited
    /// `HANDOFF_CYCLES`.
    fn sleepFor(self: *Mutex, me: *Thread) void {
        const held = self.guard.acquire();
        defer self.guard.release(held);
        const since = clock.rdtsc();
        var woken = false;
        while (true) {
            if (self.owner == me) return; // handed over
            if (self.owner == null) {
                // (A hand-over is asked for only while the mutex is
                // held, and `unlock` ends it: free, it is anyone's.)
                self.handoff = false;
                @atomicStore(?*Thread, &self.owner, me, .monotonic);
                return;
            }
            if (woken and !self.handoff and clock.rdtsc() -| since >= HANDOFF_CYCLES) self.handoff = true;
            if (woken) self.waiters.waitFirst(&self.guard) else self.waiters.wait(&self.guard);
            woken = true;
        }
    }

    /// Take the mutex if it is free. Returns false, without waiting, if it is not.
    pub fn tryLock(self: *Mutex) bool {
        const held = self.guard.acquire();
        defer self.guard.release(held);
        return self.takeFree(thread.current());
    }

    /// Release the mutex. The longest waiter is woken to take it, or, if
    /// it asked for a hand-over, made the owner first.
    pub fn unlock(self: *Mutex) void {
        const held = self.guard.acquire();
        defer self.guard.release(held);
        const me = thread.current();
        if (self.owner != me) panicFmt("mutex: thread {d} unlocks a mutex it does not hold", .{me.id});
        if (self.handoff) {
            // Under the guard, so the woken thread cannot look before it
            // has been made the owner, and nobody else can take it.
            self.handoff = false;
            @atomicStore(?*Thread, &self.owner, self.waiters.wakeOne(), .release);
            return;
        }
        @atomicStore(?*Thread, &self.owner, null, .release);
        _ = self.waiters.wakeOne();
    }

    /// True if the calling thread holds the mutex.
    pub fn heldByMe(self: *Mutex) bool {
        const held = self.guard.acquire();
        defer self.guard.release(held);
        return self.owner == thread.current();
    }

    /// Number of threads waiting for the mutex.
    pub fn waiterCount(self: *Mutex) usize {
        const held = self.guard.acquire();
        defer self.guard.release(held);
        return self.waiters.waiting();
    }
};
