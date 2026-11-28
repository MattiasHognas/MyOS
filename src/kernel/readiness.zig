//! How `poll`, `select` and `epoll_wait` learn that something they watch
//! may have become ready: each object keeps who waits for it.
//!
//! Every object a program can wait on through a descriptor (a pipe, the
//! terminal, an eventfd, an inotify instance, a process's signals) has a
//! `Source`. A waiter puts a `Hook` on the source of each object it
//! watches for as long as it waits (`watch`, `unwatch`); the object calls
//! `Source.changed` when it may have become readable or writable or hung
//! up, which wakes the waiters hooked to it and no others (Linux's poll
//! table on each object's wait queue). A woken waiter looks at what it
//! watches again.
//!
//! `changed` takes no lock when nobody waits on the object: it moves the
//! object's sequence on (a full fence) and then looks whether there are
//! hooks; a waiter puts its hook in place before it looks at the object's
//! state, so one of the two sees the other.
//!
//! A hook keeps its object, not the open file, alive: closing a pipe's
//! write end gives its reader end of file even while another thread waits
//! on it. An object that would be freed while hooked is `retire`d: its
//! waiters are woken, and the last of them to let go frees it.
//!
//! Each source has a spinlock of rank `readiness`, just inside the
//! condition locks, so an object may call `changed` holding its own.

const std = @import("std");

const SpinLock = @import("sync/spinlock.zig").SpinLock;
const thread = @import("thread.zig");
const timer = @import("timer.zig");

/// One thread waiting in `poll` (or `select`, `epoll_wait`), on as many
/// objects as it watches.
pub const Waiter = struct {
    thread: *thread.Thread,
    /// Set by `changed` on any of its objects; cleared by the waiter
    /// before it looks at them.
    fired: std.atomic.Value(bool) = .init(false),

    pub fn init() Waiter {
        return .{ .thread = thread.current() };
    }

    /// Clear `fired`: from here on a change is either seen by the look
    /// that follows or wakes the wait after it.
    pub fn arm(w: *Waiter) void {
        w.fired.store(false, .seq_cst);
    }

    pub fn done(w: *const Waiter) bool {
        return w.fired.load(.seq_cst);
    }
};

/// A waiter's place on one object's source: a thread to wake, or (an
/// epoll watch, which stays between calls) a function to call. `notify`
/// runs with the source's lock held, so it takes only locks of a rank
/// after `readiness`.
pub const Hook = struct {
    next: ?*Hook = null,
    prev: ?*Hook = null,
    source: ?*Source = null,
    waiter: ?*Waiter = null,
    notify: ?*const fn (*Hook) void = null,
};

pub const Source = struct {
    lock: SpinLock = .{ .rank = .readiness },
    hooks: ?*Hook = null,
    /// Moves on with every change (a full fence, see the top).
    seq: std.atomic.Value(u64) = .init(0),
    /// Hooks on it; under the lock.
    hooked: u32 = 0,
    /// Its object would have been freed (`retire`): the last hook to go
    /// frees it with `free`.
    retired: bool = false,
    free: ?*const fn (*Source) void = null,

    /// The object may be ready now: wake its waiters.
    pub fn changed(self: *Source) void {
        _ = self.seq.fetchAdd(1, .seq_cst);
        if (@atomicLoad(?*Hook, &self.hooks, .seq_cst) == null) return;
        const held = self.lock.acquire();
        defer self.lock.release(held);
        self.fireAllLocked();
    }

    fn fireAllLocked(self: *Source) void {
        var h = self.hooks;
        while (h) |one| : (h = one.next) {
            if (one.notify) |f| {
                f(one);
                continue;
            }
            const w = one.waiter.?;
            w.fired.store(true, .seq_cst);
            thread.wake(w.thread);
        }
    }

    /// The object is done with: freed now with `free` if nobody waits on
    /// it, else by the last waiter to let go (who is woken now).
    pub fn retire(self: *Source, free: *const fn (*Source) void) void {
        const now = blk: {
            const held = self.lock.acquire();
            defer self.lock.release(held);
            self.retired = true;
            if (self.hooked == 0) break :blk true;
            self.free = free;
            self.fireAllLocked();
            break :blk false;
        };
        if (now) free(self);
    }
};

/// Hook `w` to `s` (`h` is the waiter's, and stays where it is until
/// `unwatch`).
pub fn watch(h: *Hook, s: *Source, w: *Waiter) void {
    const held = s.lock.acquire();
    defer s.lock.release(held);
    h.* = .{ .source = s, .waiter = w, .next = s.hooks };
    if (s.hooks) |first| first.prev = h;
    @atomicStore(?*Hook, &s.hooks, h, .seq_cst);
    s.hooked += 1;
}

/// Hook `notify` to `s`, to be called at each change (an epoll watch).
pub fn watchCall(h: *Hook, s: *Source, notify: *const fn (*Hook) void) void {
    const held = s.lock.acquire();
    defer s.lock.release(held);
    h.* = .{ .source = s, .notify = notify, .next = s.hooks };
    if (s.hooks) |first| first.prev = h;
    @atomicStore(?*Hook, &s.hooks, h, .seq_cst);
    s.hooked += 1;
}

/// Take `h` off its source again; frees a retired object nobody else waits on.
pub fn unwatch(h: *Hook) void {
    const s = h.source orelse return;
    const free = blk: {
        const held = s.lock.acquire();
        defer s.lock.release(held);
        if (h.prev) |p| p.next = h.next else @atomicStore(?*Hook, &s.hooks, h.next, .seq_cst);
        if (h.next) |n| n.prev = h.prev;
        s.hooked -= 1;
        h.source = null;
        break :blk if (s.retired and s.hooked == 0) s.free else null;
    };
    if (free) |f| f(s);
}

pub const Outcome = enum { changed, timed_out, interrupted };

/// Wait until one of `w`'s objects has changed since `w.arm()`, until the
/// tick `deadline` (null: for ever). A signal or the end of the process
/// ends the wait (`interrupted`).
pub fn wait(w: *Waiter, deadline: ?u64) Outcome {
    return switch (timer.blockUntil(deadline, w)) {
        .done => .changed,
        .timed_out => if (w.done()) .changed else .timed_out,
        .interrupted => .interrupted,
    };
}
