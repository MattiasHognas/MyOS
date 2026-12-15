//! How `poll`, `select` and `epoll_wait` learn that something they watch
//! may have become ready: each object keeps who waits for it.
//!
//! Every object a program can wait on through a descriptor (a pipe, the
//! terminal, an eventfd, an inotify instance, a process's signals, a
//! socket, an epoll instance) has a `Source`. A waiter puts a `Hook` on
//! the source of each object it watches for as long as it waits (`watch`,
//! `unwatch`); the object calls `Source.changed` when it may have become
//! readable or writable or hung up, which wakes the waiters hooked to it
//! and no others (Linux's poll table on each object's wait queue). A
//! waiter is a request of the completion core (`io.zig`): the first of
//! its objects to change ends it (by compare-and-swap, so once), and the
//! woken waiter looks at what it watches again; a change that comes as
//! the wait gives up (its time, a signal) counts as one.
//!
//! `changed` takes no lock when nobody waits on the object: it moves the
//! object's sequence on (a full fence) and then looks whether there are
//! hooks; a waiter puts its hook in place before it looks at the object's
//! state, so one of the two sees the other.
//!
//! Exclusive hooks (`EPOLLEXCLUSIVE`, `watchCall` with `exclusive`): of
//! the epoll instances that watch one object so, as few as can be are
//! told of a change. The rule is Linux's, with two differences. Every
//! hook that is not exclusive is told; then the exclusive ones in turn,
//! until one says that a thread was waiting on its instance and was woken
//! (its `notify` returns true); the rest are not told at all. Each one
//! told has the change on its instance's ready list, so an instance whose
//! thread was busy and missed the wake still sees it at its next look:
//! nothing is lost, it is only not woken for. The differences: the hook
//! that woke a thread goes to the end of the exclusive ones, so the next
//! change tries the others first (Linux tries them in the order they were
//! added, and the first one that waits takes every wake); and when an
//! exclusive hook goes (its instance closed, perhaps by a worker that was
//! woken and ended without taking what it was woken for), the wake is
//! passed on to the next one that waits, which looks for itself (Linux
//! leaves the others asleep until the object changes again).
//!
//! An epoll instance is itself an object (watched by `poll` or by another
//! instance): a change that puts a watch on its ready list is a change of
//! the instance. That one is not told while the first object's lock is
//! held, which would hold two locks of one rank: the instance's source
//! goes on a list of the call (`Later`), and is told once the lock is let
//! go, and so on up the chain of instances (at most five, `epoll.zig`).
//!
//! A hook keeps its object, not the open file, alive: closing a pipe's
//! write end gives its reader end of file even while another thread waits
//! on it. An object that would be freed while hooked is `retire`d: its
//! waiters are woken, and the last of them to let go frees it (or the
//! last `Later` that was to tell it).
//!
//! Each source has a spinlock of rank `readiness`, just inside the
//! condition locks, so an object may call `changed` holding its own.

const std = @import("std");

const SpinLock = @import("sync/spinlock.zig").SpinLock;
const thread = @import("thread.zig");
const io = @import("io.zig");

/// One thread waiting in `poll` (or `select`, `epoll_wait`, a signalfd's
/// `read`), on as many objects as it watches: a request (`io.zig`) that
/// the first of them to change ends, and that the thread waits for.
pub const Waiter = struct {
    w: io.Waiter,

    /// A waiter for the calling thread.
    pub fn init() Waiter {
        return .{ .w = io.Waiter.init() };
    }

    /// Hand the request over (again), before the thread looks at its
    /// objects: from here on a change is either seen by the look that
    /// follows or ends the request, and the wait after it.
    pub fn arm(self: *Waiter) void {
        if (self.w.req.pending()) return; // not ended since: still waiting
        self.w.req.begin();
    }

    /// Whether one of its objects has changed since `arm`.
    pub fn done(self: *const Waiter) bool {
        return !self.w.req.pending();
    }

    /// One of its objects changed: the request ends (once, whichever of
    /// them comes first), which wakes the thread.
    fn fire(self: *Waiter) void {
        _ = self.w.req.endAlone(0);
    }
};

/// What a hook's `notify` is: it returns whether a thread waiting on its
/// instance was woken (what an exclusive hook is counted by), and may put
/// a source on the `Later` list to be told after.
pub const Notify = *const fn (*Hook, *Later) bool;

/// A waiter's place on one object's source: a thread to wake, or (an
/// epoll watch, which stays between calls) a function to call. `notify`
/// runs with the source's lock held, so it takes only locks of a rank
/// after `readiness`.
pub const Hook = struct {
    next: ?*Hook = null,
    prev: ?*Hook = null,
    source: ?*Source = null,
    waiter: ?*Waiter = null,
    notify: ?Notify = null,
    /// `EPOLLEXCLUSIVE`: told only while no exclusive hook before it has
    /// woken a thread for this change (see the top). Kept after the
    /// others on its source's list.
    exclusive: bool = false,
};

/// Sources to tell of a change once the lock of the one that found it is
/// let go (see the top): a list on the stack of the call that changed.
pub const Later = struct {
    head: ?*Source = null,

    /// Tell `s` too, after. Nothing if nobody waits on it; once if it is
    /// on some call's list already (that call tells it after this
    /// change). Kept from being freed until then (`pins`).
    pub fn add(self: *Later, s: *Source) void {
        _ = s.seq.fetchAdd(1, .seq_cst); // a full fence, as in `changed`
        if (@atomicLoad(?*Hook, &s.hooks, .seq_cst) == null) return;
        if (s.later_queued.swap(true, .seq_cst)) return;
        _ = s.pins.fetchAdd(1, .seq_cst);
        s.later_next = self.head;
        self.head = s;
    }

    /// Tell what was put on the list, and what that puts on it: one
    /// source's lock at a time, none of them held in between.
    pub fn run(self: *Later) void {
        while (self.head) |s| {
            self.head = s.later_next;
            s.later_next = null;
            // Off the list before it is told: a change from here on puts
            // it on a list again, and that call tells it again.
            s.later_queued.store(false, .seq_cst);
            const free = blk: {
                const held = s.lock.acquire();
                defer s.lock.release(held);
                s.fireAllLocked(self);
                const left = s.pins.fetchSub(1, .seq_cst) - 1;
                break :blk if (s.retired and s.hooked == 0 and left == 0) s.free else null;
            };
            if (free) |f| f(s);
        }
    }
};

/// What `poll` and `epoll` wait on for one object: the hooks of those
/// waiting, and the object's edges.
pub const Source = struct {
    lock: SpinLock = .{ .rank = .readiness },
    /// The hooks, those that are not exclusive first; and the last one.
    hooks: ?*Hook = null,
    last: ?*Hook = null,
    /// Moves on with every change (a full fence, see the top).
    seq: std.atomic.Value(u64) = .init(0),
    /// Hooks on it; under the lock.
    hooked: u32 = 0,
    /// Its object would have been freed (`retire`): the last hook to go
    /// (or the last `Later` to tell it) frees it with `free`.
    retired: bool = false,
    free: ?*const fn (*Source) void = null,
    /// On some call's `Later` list, and the next one there; how many such
    /// lists keep it from being freed.
    later_next: ?*Source = null,
    later_queued: std.atomic.Value(bool) = .init(false),
    pins: std.atomic.Value(u32) = .init(0),

    /// The object may be ready now: wake its waiters.
    pub fn changed(self: *Source) void {
        _ = self.seq.fetchAdd(1, .seq_cst);
        if (@atomicLoad(?*Hook, &self.hooks, .seq_cst) == null) return;
        var later: Later = .{};
        {
            const held = self.lock.acquire();
            defer self.lock.release(held);
            self.fireAllLocked(&later);
        }
        later.run();
    }

    fn fireAllLocked(self: *Source, later: *Later) void {
        var h = self.hooks;
        while (h) |one| : (h = one.next) {
            if (one.exclusive) return self.fireExclusiveLocked(one, later);
            if (one.notify) |f| {
                _ = f(one, later);
                continue;
            }
            one.waiter.?.fire();
        }
    }

    /// The exclusive hooks from `first` on, in turn, until one wakes a
    /// thread; that one goes to the end (see the top).
    fn fireExclusiveLocked(self: *Source, first: *Hook, later: *Later) void {
        var h: ?*Hook = first;
        while (h) |one| : (h = one.next) {
            if (!one.notify.?(one, later)) continue;
            if (one != self.last) {
                self.unlinkLocked(one);
                self.linkLastLocked(one);
            }
            return;
        }
    }

    fn firstExclusiveLocked(self: *Source) ?*Hook {
        var h = self.hooks;
        while (h) |one| : (h = one.next) {
            if (one.exclusive) return one;
        }
        return null;
    }

    fn linkFirstLocked(self: *Source, h: *Hook) void {
        h.prev = null;
        h.next = self.hooks;
        if (self.hooks) |first| first.prev = h else self.last = h;
        @atomicStore(?*Hook, &self.hooks, h, .seq_cst);
    }

    fn linkLastLocked(self: *Source, h: *Hook) void {
        h.next = null;
        h.prev = self.last;
        if (self.last) |l| l.next = h else @atomicStore(?*Hook, &self.hooks, h, .seq_cst);
        self.last = h;
    }

    fn unlinkLocked(self: *Source, h: *Hook) void {
        if (h.prev) |p| p.next = h.next else @atomicStore(?*Hook, &self.hooks, h.next, .seq_cst);
        if (h.next) |n| n.prev = h.prev else self.last = h.prev;
        h.next = null;
        h.prev = null;
    }

    /// The object is done with: freed now with `free` if nobody waits on
    /// it, else by the last waiter to let go (who is woken now).
    pub fn retire(self: *Source, free: *const fn (*Source) void) void {
        var later: Later = .{};
        const now = blk: {
            const held = self.lock.acquire();
            defer self.lock.release(held);
            self.retired = true;
            if (self.hooked == 0 and self.pins.load(.seq_cst) == 0) break :blk true;
            self.free = free;
            self.fireAllLocked(&later);
            break :blk false;
        };
        later.run();
        if (now) free(self);
    }
};

/// Hook `w` to `s` (`h` is the waiter's, and stays where it is until
/// `unwatch`).
pub fn watch(h: *Hook, s: *Source, w: *Waiter) void {
    const held = s.lock.acquire();
    defer s.lock.release(held);
    h.* = .{ .source = s, .waiter = w };
    s.linkFirstLocked(h);
    s.hooked += 1;
}

/// Hook `notify` to `s`, to be called at each change (an epoll watch);
/// `exclusive` for `EPOLLEXCLUSIVE` (see the top).
pub fn watchCall(h: *Hook, s: *Source, notify: Notify, exclusive: bool) void {
    const held = s.lock.acquire();
    defer s.lock.release(held);
    h.* = .{ .source = s, .notify = notify, .exclusive = exclusive };
    if (exclusive) s.linkLastLocked(h) else s.linkFirstLocked(h);
    s.hooked += 1;
}

/// Take `h` off its source again; frees a retired object nobody else
/// waits on. An exclusive hook passes a wake on as it goes (see the top).
pub fn unwatch(h: *Hook) void {
    const s = h.source orelse return;
    var later: Later = .{};
    const free = blk: {
        const held = s.lock.acquire();
        defer s.lock.release(held);
        s.unlinkLocked(h);
        s.hooked -= 1;
        h.source = null;
        if (h.exclusive and !s.retired) {
            if (s.firstExclusiveLocked()) |first| s.fireExclusiveLocked(first, &later);
        }
        break :blk if (s.retired and s.hooked == 0 and s.pins.load(.seq_cst) == 0) s.free else null;
    };
    later.run();
    if (free) |f| f(s);
}

/// How `wait` ended.
pub const Outcome = enum { changed, timed_out, interrupted };

/// Wait until one of `w`'s objects has changed since `w.arm()`, until the
/// clock reaches `deadline` (nanoseconds, `clock.nanos`; null: for ever).
/// A signal or the end of the process ends the wait (`interrupted`). A
/// change that came as the wait gave up counts as one.
pub fn wait(w: *Waiter, deadline: ?u64) Outcome {
    return switch (w.w.waitAlone(deadline, .signal)) {
        .ended => .changed,
        .timed_out => .timed_out,
        .interrupted => .interrupted,
    };
}
