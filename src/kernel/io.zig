//! The I/O core as the kernel uses it: requests that end in a callback
//! (`io_core.zig`, where their states and lifetime rules are), and a
//! thread that waits for its own.
//!
//! **A call that blocks is "submit, then wait for the completion".** A
//! system call that cannot go on (a pipe with nothing in it, a socket with
//! no room, `epoll_wait` with nothing ready) hands the object a request in
//! its own stack frame (`Waiter`) and sleeps until the request ends. The
//! object ends it when it can, holding its own lock: with the bytes the
//! request was for moved already (a pipe, an eventfd), or with the news
//! that what it waited for may have come (a socket, `epoll_wait`, `poll`),
//! and the call then looks again. The callback of a waiter's request only
//! wakes the thread.
//!
//! **Timeouts, signals and the end of the process.** A waiter may give up:
//! its deadline passes (a `WakeTimer` in its frame), a signal comes or its
//! process is ending (`thread.interrupted`; what may end a wait is the
//! caller's choice, `Ends`). It then cancels the request under the
//! object's lock (`io_core.Queue.cancel`). If the object ended it first,
//! the request counts as ended, and the call returns its result: a pipe's
//! bytes that were moved are never lost to a signal that came at the same
//! moment. A request no queue holds (`poll`'s, ended by any of the
//! objects it watches; the disk's) is cancelled by a compare-and-swap,
//! and a waiter that lost that race waits until the callback has done
//! (`io_core.Request.waitOver`) before its frame goes.
//!
//! **Locks.** A waiter holds the object's lock (a condition lock, or the
//! network's) and no other spinlock when it waits; it is let go while the
//! thread sleeps and held again on return, as with a wait queue
//! (`docs/locking.md`, "Sleeping and waking"). The object ends requests
//! holding that lock, and wakes the thread before it lets it go.

const std = @import("std");
const core = @import("io_core.zig");
const thread = @import("thread.zig");
const timer = @import("timer.zig");
const clock = @import("clock.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const ipi = @import("../arch/x86_64/ipi.zig");
const spinlock = @import("sync/spinlock.zig");
const SpinLock = spinlock.SpinLock;
const assert = @import("debug/assert.zig");

pub const Request = core.Request;
pub const Queue = core.Queue;
pub const State = core.State;

/// What may end a wait before its request has ended or its time is up.
pub const Ends = enum {
    /// Nothing: the request will end (a page being read, a disk command).
    never,
    /// A signal for the thread, or its process ending (`thread.interrupted`):
    /// for waits a program may be in as long as it likes.
    signal,
    /// Only the process ending (`thread.dying`): for a wait that cannot be
    /// made again from the start.
    death,
};

/// How a wait ended.
pub const Outcome = enum { ended, timed_out, interrupted };

/// A thread's request, in its stack frame, whose callback wakes it.
pub const Waiter = struct {
    req: Request,

    /// A request of the calling thread.
    pub fn init() Waiter {
        return .{ .req = .{ .done = wakeThread, .ctx = @intFromPtr(thread.current()) } };
    }

    /// The same, asking for `op` with the buffer `buf` (to fill) or `data`
    /// (to take): what the object reads into or writes from.
    pub fn transfer(op: u32, buf: []u8, data: []const u8) Waiter {
        var w = init();
        w.req.op = op;
        w.req.buf = buf;
        w.req.data = data;
        return w;
    }

    fn wakeThread(r: *Request) void {
        thread.wake(@ptrFromInt(r.ctx));
    }

    /// Hand the request to `q` and sleep until it ends, the clock reaches
    /// `deadline` (nanoseconds, `clock.nanos`; null: never) or what `ends`
    /// names happens. `lock` is the object's, held by the caller and no
    /// other spinlock with it; let go while the thread sleeps, held again
    /// on return. On `timed_out` and `interrupted` the request was
    /// cancelled before the object ended it; on `ended`, `req.result` is
    /// what it ended with.
    pub fn wait(w: *Waiter, q: *Queue, lock: *SpinLock, deadline: ?u64, ends: Ends) Outcome {
        assert.check(.wait_queue, lock.isHeld(), "a request waited for without its object's lock", .{});
        spinlock.assertHeld(1, "waiting for a request");
        q.add(&w.req);
        var t = timer.WakeTimer.init(thread.current());
        if (deadline) |d| {
            if (d <= clock.nanos()) {
                _ = q.cancel(&w.req);
                return .timed_out;
            }
            timer.addAt(&t.timer, d);
        }
        while (w.req.pending() and !(deadline != null and t.hasFired()) and !stops(ends)) {
            lock.drop();
            thread.block();
            lock.take();
        }
        // The callback may be running on another CPU: done with the frame
        // before it goes.
        if (deadline != null) t.finish();
        if (!q.cancel(&w.req)) return .ended; // under the lock: `ended`, not `ending`
        return if (stops(ends)) .interrupted else .timed_out;
    }

    /// `wait` with nothing but the request to end it: true when it ended.
    pub fn waitEnded(w: *Waiter, q: *Queue, lock: *SpinLock, ends: Ends) bool {
        return w.wait(q, lock, null, ends) == .ended;
    }

    /// Wait for a request no queue holds (`begin` was called, and it was
    /// handed over), with no lock held: as `wait`. On `timed_out` and
    /// `interrupted` it was cancelled first; one found ending is waited
    /// for and counts as ended.
    pub fn waitAlone(w: *Waiter, deadline: ?u64, ends: Ends) Outcome {
        const flags = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(flags);
        var t = timer.WakeTimer.init(thread.current());
        var armed = false;
        if (deadline) |d| {
            if (d > clock.nanos()) {
                timer.addAt(&t.timer, d);
                armed = true;
            }
        }
        while (w.req.pending() and !(deadline != null and (!armed or t.hasFired())) and !stops(ends)) thread.block();
        if (armed) t.finish();
        if (w.req.cancelAlone()) return if (stops(ends)) .interrupted else .timed_out;
        w.req.waitOver(relax);
        return .ended;
    }
};

fn stops(ends: Ends) bool {
    return switch (ends) {
        .never => false,
        .signal => thread.interrupted(),
        .death => thread.dying(),
    };
}

// Waits for readiness
//
// An object whose calls wait for it to change (a socket, the terminal, an
// inotify instance) ends all of its requests at each change (`endAll`),
// and each call looks again. These are those calls' waits.

/// Wait on `q` until the object ends the request (true), or a signal or
/// the end of the process comes first (false). `lock` as for `wait`.
pub fn waitKillable(q: *Queue, lock: *SpinLock) bool {
    var w = Waiter.init();
    return w.wait(q, lock, null, .signal) == .ended;
}

/// `waitKillable` for the end of the process only (`Ends.death`).
pub fn waitUnlessEnding(q: *Queue, lock: *SpinLock) bool {
    var w = Waiter.init();
    return w.wait(q, lock, null, .death) == .ended;
}

/// How a wait with a timeout ended.
pub const TimedOutcome = enum { woken, timed_out, interrupted };

/// `waitKillable` that also gives up after `ticks` ticks.
pub fn waitTimeoutKillable(q: *Queue, lock: *SpinLock, ticks: u64) TimedOutcome {
    return waitUntilKillable(q, lock, (timer.now() + @max(ticks, 1)) * timer.NS_PER_TICK);
}

/// `waitKillable` that also gives up when the clock reaches `deadline`
/// (nanoseconds, `clock.nanos`).
pub fn waitUntilKillable(q: *Queue, lock: *SpinLock, deadline: u64) TimedOutcome {
    var w = Waiter.init();
    return switch (w.wait(q, lock, deadline, .signal)) {
        .ended => .woken,
        .timed_out => .timed_out,
        .interrupted => .interrupted,
    };
}

/// One turn of a spin waiting for another CPU's callback.
fn relax() void {
    ipi.poll();
    std.atomic.spinLoopHint();
}
