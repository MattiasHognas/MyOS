//! `eventfd` and `epoll`: a counter to wait on, and a set of descriptors
//! to wait on together.
//!
//! An eventfd holds a 64-bit counter. A write adds to it; a read takes it
//! (or, in semaphore mode, takes one) and waits while it is zero. Runtimes
//! use one to wake a thread that waits in `epoll_wait`: Go's network
//! poller, which its timers and `time.Sleep` sit on, is the first user.
//!
//! An epoll instance is a set of watches, each a descriptor with the
//! events it is watched for, and a ready list: a watched object's change
//! puts its watch there (`Watch`), and `epoll_wait` looks at the watches
//! on it only, reporting those that are ready as `poll` sees them
//! (`syscall.pollState`). A level-triggered watch that is still ready goes
//! back on the list; an edge-triggered one (`EPOLLET`) is reported once,
//! and again only after the object has changed since
//! (`syscall.objectVersion`). A watch is on the open file the descriptor
//! had when it was added: it ends when that open file's last descriptor
//! is closed, or when `epoll_wait` finds the number on another open file.
//!
//! Each object has a spinlock of rank `condition`, held for a few
//! instructions; bytes are copied to and from programs without it.

const std = @import("std");

const heap = @import("heap.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const WaitQueue = @import("sync/wait_queue.zig").WaitQueue;
const readiness = @import("readiness.zig");

// ---------------------------------------------------------------------------
// eventfd

pub const EventFd = struct {
    lock: SpinLock = .{ .rank = .condition },
    value: u64 = 0,
    /// `EFD_SEMAPHORE`: a read takes 1 instead of all.
    semaphore: bool = false,
    readers: WaitQueue = .{},
    writers: WaitQueue = .{},
    /// Moves on with every read and write: for edge-triggered `epoll`.
    version: u64 = 0,
    /// Who waits for it in `poll` and the rest.
    source: readiness.Source = .{},
};

fn freeEventFd(s: *readiness.Source) void {
    const e: *EventFd = @fieldParentPtr("source", s);
    heap.allocator.destroy(e);
}

/// The most the counter can hold.
pub const EVENTFD_MAX: u64 = std.math.maxInt(u64) - 1;

pub fn createEventFd(initial: u32, semaphore: bool) error{OutOfMemory}!*EventFd {
    const e = try heap.allocator.create(EventFd);
    e.* = .{ .value = initial, .semaphore = semaphore };
    return e;
}

pub fn destroyEventFd(e: *EventFd) void {
    e.source.retire(freeEventFd);
}

pub const Result = union(enum) { value: u64, again, killed };

/// Take what a read of the counter gets: all of it, or 1 in semaphore
/// mode. Waits while it is zero, unless `nonblock`.
pub fn eventRead(e: *EventFd, nonblock: bool) Result {
    const held = e.lock.acquire();
    defer e.lock.release(held);
    while (e.value == 0) {
        if (nonblock) return .again;
        if (!e.readers.waitKillable(&e.lock)) return .killed;
    }
    const taken = if (e.semaphore) 1 else e.value;
    e.value -= taken;
    _ = e.writers.wakeAll();
    e.version +%= 1;
    e.source.changed();
    return .{ .value = taken };
}

/// Add `n` to the counter. Waits while that would go past `EVENTFD_MAX`,
/// unless `nonblock`.
pub fn eventWrite(e: *EventFd, n: u64, nonblock: bool) Result {
    const held = e.lock.acquire();
    defer e.lock.release(held);
    while (EVENTFD_MAX - e.value < n) {
        if (nonblock) return .again;
        if (!e.writers.waitKillable(&e.lock)) return .killed;
    }
    e.value += n;
    _ = e.readers.wakeAll();
    e.version +%= 1;
    e.source.changed();
    return .{ .value = n };
}

/// Whether a read would not wait, and whether a write of 1 would not.
pub fn eventState(e: *EventFd) struct { readable: bool, writable: bool } {
    const held = e.lock.acquire();
    defer e.lock.release(held);
    return .{ .readable = e.value != 0, .writable = e.value < EVENTFD_MAX };
}

pub fn eventVersion(e: *EventFd) u64 {
    const held = e.lock.acquire();
    defer e.lock.release(held);
    return e.version;
}

// ---------------------------------------------------------------------------
// epoll

/// One descriptor an instance watches. Its hook stays on the watched
/// object's source between calls (`readiness.watchCall`), and a change
/// puts it on the instance's ready list (Linux's `ep_poll_callback`), so
/// `epoll_wait` looks at what may be ready only.
///
/// A watch is the instance's (the list `all`), its open file's (`by_file`,
/// for the close of the open file to end it, as on Linux) and, while it is
/// on the ready list or being looked at by `epoll_wait`, theirs too: it is
/// freed when `refs` comes to 0.
pub const Watch = struct {
    ep: *Epoll,
    fd: u32,
    /// The open file watched (`open_file.id`), and its list of watches.
    file: u64,
    file_list: *?*Watch,
    /// The events asked for and the flags (`EPOLLET`, `EPOLLONESHOT`);
    /// given back with each event. Under the instance's lock.
    events: u32,
    data: u64,
    /// For `EPOLLET`: the object's change count when it was last reported.
    seen: u64 = std.math.maxInt(u64),
    /// `EPOLLONESHOT` after its event: no more until `EPOLL_CTL_MOD`.
    disabled: bool = false,
    /// Taken off its instance: no more events.
    removed: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(u32) = .init(1),
    hook: readiness.Hook = .{},
    hooked: bool = false,
    /// In the instance's list (its lock).
    all_next: ?*Watch = null,
    all_prev: ?*Watch = null,
    /// In its open file's list (`registry`).
    file_next: ?*Watch = null,
    file_prev: ?*Watch = null,
    /// On the ready list (the instance's `ready_lock`).
    ready_next: ?*Watch = null,
    on_ready: bool = false,
};

pub const Epoll = struct {
    /// The watches and what they ask for.
    lock: SpinLock = .{ .rank = .condition },
    all: ?*Watch = null,
    count: usize = 0,
    /// The ready list, and the threads in `epoll_wait` waiting for it.
    ready_lock: SpinLock = .{ .rank = .epoll_ready },
    ready_head: ?*Watch = null,
    ready_tail: ?*Watch = null,
    waiters: WaitQueue = .{},
};

/// Which watches are on which open file, for its close: one lock for all
/// (`epoll_ctl` and closes are rare beside `epoll_wait`).
var registry: SpinLock = .{ .rank = .epoll_registry };

pub fn createEpoll() error{OutOfMemory}!*Epoll {
    const ep = try heap.allocator.create(Epoll);
    ep.* = .{};
    return ep;
}

/// The instance's last descriptor is closed: its watches end.
pub fn destroyEpoll(ep: *Epoll) void {
    while (true) {
        const w = blk: {
            const held = ep.lock.acquire();
            defer ep.lock.release(held);
            break :blk ep.all orelse break;
        };
        remove(w);
    }
    heap.allocator.destroy(ep);
}

pub const CtlError = error{ Exists, NotFound, OutOfMemory, TooMany };

pub const Op = enum { add, del, mod };

/// Most descriptors one instance watches.
pub const MAX_WATCHED = 1024;

/// Watch `fd`, on the open file `file` (`id`), whose object `source` is
/// (null: one that never changes, ready as it is), for `events` with
/// `data`. `ready_now` says whether it is ready already: then it goes on
/// the ready list at once.
pub fn add(ep: *Epoll, fd: u32, file: u64, file_list: *?*Watch, source: ?*readiness.Source, events: u32, data: u64, ready_now: *const fn (*Watch) bool) CtlError!void {
    const w = heap.allocator.create(Watch) catch return error.OutOfMemory;
    w.* = .{ .ep = ep, .fd = fd, .file = file, .file_list = file_list, .events = events, .data = data };
    {
        const reg = registry.acquire();
        defer registry.release(reg);
        const held = ep.lock.acquire();
        defer ep.lock.release(held);
        if (find(ep, fd) != null) {
            heap.allocator.destroy(w);
            return error.Exists;
        }
        if (ep.count == MAX_WATCHED) {
            heap.allocator.destroy(w);
            return error.TooMany;
        }
        w.all_next = ep.all;
        if (ep.all) |first| first.all_prev = w;
        ep.all = w;
        ep.count += 1;
        w.file_next = file_list.*;
        if (file_list.*) |first| first.file_prev = w;
        file_list.* = w;
    }
    // Hooked before its state is looked at: a change in between is seen.
    if (source) |s| {
        readiness.watchCall(&w.hook, s, onChange);
        w.hooked = true;
    }
    if (ready_now(w)) queue(w);
}

/// `EPOLL_CTL_MOD`: new events and data for `fd`'s watch; looked at again.
pub fn modify(ep: *Epoll, fd: u32, events: u32, data: u64) CtlError!void {
    const w = blk: {
        const held = ep.lock.acquire();
        defer ep.lock.release(held);
        const w = find(ep, fd) orelse return error.NotFound;
        w.events = events;
        w.data = data;
        w.seen = std.math.maxInt(u64);
        w.disabled = false;
        break :blk w;
    };
    queue(w); // `epoll_wait` looks: it may be ready for what it asks now
}

/// `EPOLL_CTL_DEL`.
pub fn delete(ep: *Epoll, fd: u32) CtlError!void {
    const w = blk: {
        const held = ep.lock.acquire();
        defer ep.lock.release(held);
        break :blk find(ep, fd) orelse return error.NotFound;
    };
    remove(w);
}

fn find(ep: *Epoll, fd: u32) ?*Watch {
    var w = ep.all;
    while (w) |one| : (w = one.all_next) {
        if (one.fd == fd and !one.removed.load(.acquire)) return one;
    }
    return null;
}

/// The watched object changed: on the ready list, and its waiters woken.
/// With the object's `readiness` lock held.
fn onChange(h: *readiness.Hook) void {
    const w: *Watch = @fieldParentPtr("hook", h);
    queue(w);
}

fn queue(w: *Watch) void {
    const ep = w.ep;
    const held = ep.ready_lock.acquire();
    defer ep.ready_lock.release(held);
    if (w.on_ready or w.removed.load(.acquire)) return;
    w.on_ready = true;
    _ = w.refs.fetchAdd(1, .acq_rel); // the list's
    w.ready_next = null;
    if (ep.ready_tail) |t| t.ready_next = w else ep.ready_head = w;
    ep.ready_tail = w;
    _ = ep.waiters.wakeAll();
}

/// End a watch: off the instance, its open file, its object and the ready
/// list; freed once nobody looks at it.
fn remove(w: *Watch) void {
    if (w.removed.swap(true, .acq_rel)) return;
    const ep = w.ep;
    {
        const reg = registry.acquire();
        defer registry.release(reg);
        const held = ep.lock.acquire();
        defer ep.lock.release(held);
        if (w.all_prev) |p| p.all_next = w.all_next else ep.all = w.all_next;
        if (w.all_next) |n| n.all_prev = w.all_prev;
        ep.count -= 1;
        if (w.file_prev) |p| p.file_next = w.file_next else w.file_list.* = w.file_next;
        if (w.file_next) |n| n.file_prev = w.file_prev;
    }
    if (w.hooked) readiness.unwatch(&w.hook); // no more changes from here on
    {
        const held = ep.ready_lock.acquire();
        defer ep.ready_lock.release(held);
        if (w.on_ready) {
            var link = &ep.ready_head;
            var before: ?*Watch = null;
            while (link.*) |one| : ({
                before = one;
                link = &one.ready_next;
            }) {
                if (one != w) continue;
                link.* = w.ready_next;
                if (ep.ready_tail == w) ep.ready_tail = before;
                break;
            }
            w.on_ready = false;
            _ = w.refs.fetchSub(1, .acq_rel); // (not the last: the owner's is still there)
        }
    }
    put(w);
}

fn put(w: *Watch) void {
    if (w.refs.fetchSub(1, .acq_rel) == 1) heap.allocator.destroy(w);
}

/// The last reference to an open file is gone: the watches on it end
/// (Linux's `eventpoll_release`). `list` is the open file's list.
pub fn forgetFile(list: *?*Watch) void {
    while (true) {
        const w = blk: {
            const reg = registry.acquire();
            defer registry.release(reg);
            const first = list.* orelse return;
            _ = first.refs.fetchAdd(1, .acq_rel); // kept while it is removed
            break :blk first;
        };
        remove(w);
        put(w);
        // (`remove` took it off the list, unless another got there first,
        // which then did.)
    }
}

/// What `epoll_wait` takes off the ready list: watches, each with the
/// list's reference, to report and `putBack` or `done` with.
pub fn takeReady(ep: *Epoll, buf: []*Watch) []*Watch {
    const held = ep.ready_lock.acquire();
    defer ep.ready_lock.release(held);
    var n: usize = 0;
    while (n < buf.len) {
        const w = ep.ready_head orelse break;
        ep.ready_head = w.ready_next;
        if (ep.ready_head == null) ep.ready_tail = null;
        w.on_ready = false;
        buf[n] = w;
        n += 1;
    }
    return buf[0..n];
}

/// Back on the ready list, at its end (level-triggered and still ready, or
/// not reported this time): its reference goes back with it.
pub fn putBack(w: *Watch) void {
    const ep = w.ep;
    {
        const held = ep.ready_lock.acquire();
        defer ep.ready_lock.release(held);
        if (!w.on_ready and !w.removed.load(.acquire)) {
            w.on_ready = true;
            w.ready_next = null;
            if (ep.ready_tail) |t| t.ready_next = w else ep.ready_head = w;
            ep.ready_tail = w;
            return;
        }
    }
    put(w); // already back (a change meanwhile), or ended
}

/// Done with a watch taken off the ready list.
pub fn done(w: *Watch) void {
    put(w);
}

/// End `w` (its descriptor was closed, or is on another open file now),
/// with the reference `takeReady` gave.
pub fn drop(w: *Watch) void {
    remove(w);
    put(w);
}

/// What a watch asks for, read under the instance's lock.
pub const Asked = struct { events: u32, data: u64, seen: u64, disabled: bool };

pub fn asked(w: *Watch) Asked {
    const held = w.ep.lock.acquire();
    defer w.ep.lock.release(held);
    return .{ .events = w.events, .data = w.data, .seen = w.seen, .disabled = w.disabled };
}

/// After an event: for `EPOLLET` the change count it was reported at; for
/// `EPOLLONESHOT` no more until `EPOLL_CTL_MOD`.
pub fn reported(w: *Watch, version: u64) void {
    const held = w.ep.lock.acquire();
    defer w.ep.lock.release(held);
    w.seen = version;
    if (w.events & ONESHOT != 0) w.disabled = true;
}

const ONESHOT: u32 = 1 << 30;

/// Wait until the ready list has something, for at most `ticks` (null:
/// for ever). False if a signal or the end of the process ended it.
pub fn waitReady(ep: *Epoll, ticks: ?u64) enum { ready, timed_out, interrupted } {
    const held = ep.ready_lock.acquire();
    defer ep.ready_lock.release(held);
    while (ep.ready_head == null) {
        if (ticks) |t| {
            if (t == 0) return .timed_out;
            switch (ep.waiters.waitTimeoutKillable(&ep.ready_lock, t)) {
                .woken => {},
                .timed_out => return if (ep.ready_head != null) .ready else .timed_out,
                .interrupted => return .interrupted,
            }
        } else if (!ep.waiters.waitKillable(&ep.ready_lock)) return .interrupted;
    }
    return .ready;
}
