//! The completion core: requests, what ends them, and the rules of their
//! lifetime. The kernel's side (a thread waiting for its request, with a
//! timeout and signals) is `io.zig`; this file has no kernel dependencies
//! and is tested on the host (`tests/host/io_test.zig`).
//!
//! **A request** (`Request`) is an operation handed to an object (a pipe,
//! an eventfd, a socket, an epoll instance, the disk) that ends once, in a
//! callback (`Request.done`). What it is for and what it ended with are the
//! operation's own: bytes to move (`buf`, `data`) and how many moved,
//! events, a status. An object keeps the requests it has not ended yet in
//! a `Queue`, under its own lock; the disk keeps them in its driver (a
//! command in flight) and ends them from its interrupt.
//!
//! **States.** `idle` until it is handed over; `queued` while the object
//! has it; `ending` while its callback runs; then `ended` for good. Or,
//! from `queued`, `cancelled`, by whoever handed it over (a timeout, a
//! signal, a call that is ending), when the object had not ended it yet.
//! A request ends or is cancelled, never both, and only once:
//!
//! - In a queue, both happen under the object's lock (`Queue.end`,
//!   `Queue.cancel`), so whichever comes first wins and the other sees it.
//! - Alone (no queue: a command in flight, a `poll` that many objects may
//!   end), both are a compare-and-swap from `queued` (`Request.endAlone`,
//!   `Request.cancelAlone`): the first wins.
//!
//! **Lifetime.** A request lives in its submitter's memory (a waiting
//! thread's stack frame, a page-cache request, a driver's command) and
//! must stay there until it is `over` (ended or cancelled). The ender
//! touches it from `ending` until it stores `ended`, which is the last
//! thing it does: so a submitter that finds it `ending` (it lost the race
//! to cancel) waits until it is `ended` (`waitOver`: a few instructions
//! of a callback, on another CPU) before it lets the memory go. In a
//! queue that wait never happens, since the ender holds the object's lock
//! for the whole of it and the submitter takes that lock to cancel. This
//! is the rule `timer.WakeTimer` keeps for timers, and the reason for
//! `ending` and `ended` both (one state cannot say "the callback has
//! started" and "the callback is done": `tests/models/request.zig`).
//!
//! **Callbacks** run where the request ends: with the object's lock held,
//! or in an interrupt handler (the disk). They are short and never sleep:
//! wake a thread (`io.Waiter`), put a page-cache request's pages in their
//! new states, put an epoll watch on its ready list. A callback may use
//! the request's fields; it must not touch the request once it returns.
//!
//! **Readiness is a completion too.** A request that waits for an object
//! to become readable or writable (a socket's `recv` that found nothing,
//! `epoll_wait`, `poll`) ends with what changed, and the caller then
//! looks again; a request that moves bytes (a pipe's `read` and `write`,
//! an eventfd's) is ended by the other side with the bytes moved, under
//! the object's lock, and the caller has its result in hand.

const std = @import("std");

/// Where a request is in its life (see the top).
pub const State = enum(u8) { idle, queued, ending, ended, cancelled };

/// One operation handed to an object, ended once by a callback.
pub const Request = struct {
    /// Called once, when the request ends (`ending`), where it ends; it
    /// must not touch the request after it returns.
    done: *const fn (*Request) void,
    /// For `done`: a thread to wake, a page-cache request, ...
    ctx: usize = 0,
    state: std.atomic.Value(State) = .init(.idle),
    /// What the request asks for (events, a flag): the operation's own.
    op: u32 = 0,
    /// A number it asks for (a value to add, a count): the operation's own.
    arg: u64 = 0,
    /// What it ended with (bytes moved, events, a status): set by the ender
    /// before `done` is called.
    result: u64 = 0,
    /// A transfer's memory, the submitter's (kernel memory): where bytes go
    /// to (`buf`) or come from (`data`).
    buf: []u8 = &.{},
    data: []const u8 = &.{},
    /// In its object's queue.
    next: ?*Request = null,
    prev: ?*Request = null,

    /// It may be handed to an object (again): `queued`. Only by its
    /// submitter, while nobody else can see it.
    pub fn begin(r: *Request) void {
        std.debug.assert(r.state.load(.acquire) != .queued and r.state.load(.acquire) != .ending);
        r.result = 0;
        r.next = null;
        r.prev = null;
        r.state.store(.queued, .release);
    }

    /// Ended or cancelled: its memory is its submitter's again.
    pub fn over(r: *const Request) bool {
        const s = r.state.load(.acquire);
        return s == .ended or s == .cancelled;
    }

    /// Ended (not cancelled): `result` is what it ended with.
    pub fn ended(r: *const Request) bool {
        return r.state.load(.acquire) == .ended;
    }

    /// Still with the object: neither ended nor cancelled, nor ending.
    pub fn pending(r: *const Request) bool {
        return r.state.load(.acquire) == .queued;
    }

    /// End a request no queue holds, with `result`: true if this call ended
    /// it, false if it was ended or cancelled already (by another CPU).
    pub fn endAlone(r: *Request, result: u64) bool {
        if (r.state.cmpxchgStrong(.queued, .ending, .acq_rel, .acquire) != null) return false;
        r.finish(result);
        return true;
    }

    /// Cancel a request no queue holds: true if it had not ended; false if
    /// it has ended or is ending (then wait with `waitOver` before letting
    /// it go).
    pub fn cancelAlone(r: *Request) bool {
        return r.state.cmpxchgStrong(.queued, .cancelled, .acq_rel, .acquire) == null;
    }

    /// Wait until the request is over, spinning: for a submitter that lost
    /// the race to cancel it, while its callback runs on another CPU.
    /// `relax` is called at each turn (the kernel's answers the other
    /// CPUs' requests: `ipi.poll`).
    pub fn waitOver(r: *const Request, comptime relax: fn () void) void {
        while (!r.over()) relax();
    }

    /// The callback, then `ended`, the last touch (see the top).
    fn finish(r: *Request, result: u64) void {
        r.result = result;
        r.done(r);
        r.state.store(.ended, .release);
    }
};

/// The requests an object has not ended yet, first come first; under the
/// object's lock, which every function here is called with.
pub const Queue = struct {
    head: ?*Request = null,
    tail: ?*Request = null,

    /// Hand `r` to the object, at the end.
    pub fn add(q: *Queue, r: *Request) void {
        r.begin();
        r.prev = q.tail;
        if (q.tail) |t| t.next = r else q.head = r;
        q.tail = r;
    }

    pub fn first(q: *const Queue) ?*Request {
        return q.head;
    }

    pub fn empty(q: *const Queue) bool {
        return q.head == null;
    }

    /// How many requests wait (for tests and `/proc`).
    pub fn count(q: *const Queue) usize {
        var n: usize = 0;
        var it = q.head;
        while (it) |r| : (it = r.next) n += 1;
        return n;
    }

    fn unlink(q: *Queue, r: *Request) void {
        if (r.prev) |p| p.next = r.next else q.head = r.next;
        if (r.next) |n| n.prev = r.prev else q.tail = r.prev;
        r.next = null;
        r.prev = null;
    }

    /// End `r` (in this queue) with `result`.
    pub fn end(q: *Queue, r: *Request, result: u64) void {
        std.debug.assert(r.state.load(.acquire) == .queued);
        q.unlink(r);
        r.state.store(.ending, .release);
        r.finish(result);
    }

    /// End the first request with `result`; it, or null if none waited.
    pub fn endFirst(q: *Queue, result: u64) ?*Request {
        const r = q.head orelse return null;
        q.end(r, result);
        return r;
    }

    /// End every request with `result`; how many there were.
    pub fn endAll(q: *Queue, result: u64) usize {
        var n: usize = 0;
        while (q.head) |r| : (n += 1) q.end(r, result);
        return n;
    }

    /// Take `r` back before the object ends it: true if it was still in
    /// the queue (now `cancelled`), false if it has ended.
    pub fn cancel(q: *Queue, r: *Request) bool {
        if (r.state.load(.acquire) != .queued) return false;
        q.unlink(r);
        r.state.store(.cancelled, .release);
        return true;
    }
};
