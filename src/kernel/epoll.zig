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
//! back on the list, at its end (so a call that takes fewer than are
//! ready takes the others next time, in turn); an edge-triggered one
//! (`EPOLLET`) is reported once, and again only after a new edge of what
//! it watches (`syscall.objectVersion`: new data, room, a hang-up; new
//! data where there was some already is one, as on Linux). A watch is on
//! the open file the descriptor had when it was added: it ends when that
//! open file's last descriptor is closed, or when `epoll_wait` finds the
//! number on another open file.
//!
//! `EPOLLEXCLUSIVE` watches are woken as `readiness.zig` says: of several
//! instances watching one object so, one with a thread waiting.
//!
//! An instance can be watched by `poll` or by another instance: it is
//! readable while a watch on its ready list is ready (`anyReady`), and a
//! change that puts a watch there is a change of the instance
//! (`readiness.Later`). Instances watching instances may not make a loop,
//! nor a chain longer than five (`EPOLL_CTL_ADD` refuses with `ELOOP`), as
//! on Linux (`EP_MAX_NESTS`).
//!
//! Each object has a spinlock of rank `condition`, held for a few
//! instructions; bytes are copied to and from programs without it.

const std = @import("std");

const heap = @import("heap.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const io = @import("io.zig");
const readiness = @import("readiness.zig");

// ---------------------------------------------------------------------------
// eventfd

/// An `eventfd`: a counter, and who waits on it.
pub const EventFd = struct {
    lock: SpinLock = .{ .rank = .condition },
    value: u64 = 0,
    /// `EFD_SEMAPHORE`: a read takes 1 instead of all.
    semaphore: bool = false,
    /// Reads waiting for a value, writes waiting for room (`io.zig`).
    read_requests: io.Queue = .{},
    write_requests: io.Queue = .{},
    /// For edge-triggered `epoll`: moves on with every write (an edge for
    /// reading), and with every read (for writing), as Linux wakes each.
    in_version: u64 = 0,
    out_version: u64 = 0,
    /// Who waits for it in `poll` and the rest.
    source: readiness.Source = .{},
};

fn freeEventFd(s: *readiness.Source) void {
    const e: *EventFd = @fieldParentPtr("source", s);
    heap.allocator.destroy(e);
}

/// The most the counter can hold.
pub const EVENTFD_MAX: u64 = std.math.maxInt(u64) - 1;

/// A new `eventfd` counter starting at `initial`.
pub fn createEventFd(initial: u32, semaphore: bool) error{OutOfMemory}!*EventFd {
    const e = try heap.allocator.create(EventFd);
    e.* = .{ .value = initial, .semaphore = semaphore };
    return e;
}

/// Let go of `e`; it is freed once no `poll` or `epoll` waits on it.
pub fn destroyEventFd(e: *EventFd) void {
    e.source.retire(freeEventFd);
}

/// What a read of an `eventfd` gives: a value, nothing yet (`EAGAIN`),
/// or the thread was killed.
pub const Result = union(enum) { value: u64, again, killed };

/// Take what a read of the counter gets: all of it, or 1 in semaphore
/// mode. Waits while it is zero, unless `nonblock`: a request, ended by
/// the write that makes it non-zero, with what it took.
pub fn eventRead(e: *EventFd, nonblock: bool) Result {
    const held = e.lock.acquire();
    defer e.lock.release(held);
    if (e.value != 0) {
        const taken = takeLocked(e);
        settleEventFd(e, .{ .read = true });
        return .{ .value = taken };
    }
    if (nonblock) return .again;
    var w = io.Waiter.init();
    if (!w.waitEnded(&e.read_requests, &e.lock, .signal)) return .killed;
    return .{ .value = w.req.result };
}

/// Add `n` to the counter. Waits while that would go past `EVENTFD_MAX`,
/// unless `nonblock`: a request, ended by the reads that make the room,
/// with `n` added.
pub fn eventWrite(e: *EventFd, n: u64, nonblock: bool) Result {
    const held = e.lock.acquire();
    defer e.lock.release(held);
    if (EVENTFD_MAX - e.value >= n) {
        e.value += n;
        settleEventFd(e, .{ .wrote = true });
        return .{ .value = n };
    }
    if (nonblock) return .again;
    var w = io.Waiter.init();
    w.req.arg = n;
    if (!w.waitEnded(&e.write_requests, &e.lock, .signal)) return .killed;
    return .{ .value = n };
}

fn takeLocked(e: *EventFd) u64 {
    const taken = if (e.semaphore) 1 else e.value;
    e.value -= taken;
    return taken;
}

/// After a read or a write: the waiting writes that fit are added (in
/// order), the waiting reads take what there is, until neither can; each
/// write an edge for reading and each read one for writing.
fn settleEventFd(e: *EventFd, first: struct { read: bool = false, wrote: bool = false }) void {
    var reads: u64 = @intFromBool(first.read);
    var writes: u64 = @intFromBool(first.wrote);
    while (true) {
        var progress = false;
        var it = e.write_requests.first();
        while (it) |r| {
            const next = r.next;
            if (EVENTFD_MAX - e.value >= r.arg) {
                e.value += r.arg;
                e.write_requests.end(r, r.arg);
                writes += 1;
                progress = true;
            }
            it = next;
        }
        while (e.value != 0) {
            const r = e.read_requests.first() orelse break;
            e.read_requests.end(r, takeLocked(e));
            reads += 1;
            progress = true;
        }
        if (!progress) break;
    }
    e.in_version +%= writes;
    e.out_version +%= reads;
    e.source.changed();
}

/// Whether a read would not wait, and whether a write of 1 would not.
pub fn eventState(e: *EventFd) struct { readable: bool, writable: bool } {
    const held = e.lock.acquire();
    defer e.lock.release(held);
    return .{ .readable = e.value != 0, .writable = e.value < EVENTFD_MAX };
}

/// The edges so far, for reading and for writing.
pub fn eventVersion(e: *EventFd) struct { in: u64, out: u64 } {
    const held = e.lock.acquire();
    defer e.lock.release(held);
    return .{ .in = e.in_version, .out = e.out_version };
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
    /// For `EPOLLET`: the object's edge count when it was last reported.
    seen: u64 = std.math.maxInt(u64),
    /// `EPOLLONESHOT` after its event: no more until `EPOLL_CTL_MOD`.
    /// Written under the instance's lock; read without by a change.
    disabled: std.atomic.Value(bool) = .init(false),
    /// `EPOLLEXCLUSIVE`, given at `EPOLL_CTL_ADD` and kept.
    exclusive: bool = false,
    /// The instance it watches, if it watches one; and its place among the
    /// watches on that one (`parents`), under `registry`.
    target: ?*Epoll = null,
    parent_next: ?*Watch = null,
    parent_prev: ?*Watch = null,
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

/// An `epoll` instance: what it watches, and which of those are ready.
pub const Epoll = struct {
    /// The watches and what they ask for. Their links also change only
    /// with `registry` held, so with it the lists can be walked without
    /// this lock (the loop check).
    lock: SpinLock = .{ .rank = .condition },
    all: ?*Watch = null,
    count: usize = 0,
    /// The ready list, and the threads in `epoll_wait` waiting for it.
    ready_lock: SpinLock = .{ .rank = .epoll_ready },
    ready_head: ?*Watch = null,
    ready_tail: ?*Watch = null,
    waiters: io.Queue = .{},
    /// Who waits for the instance itself: `poll`, or another instance.
    source: readiness.Source = .{},
    /// Moves on with every change of what it watches: for an
    /// edge-triggered watch on the instance.
    version: std.atomic.Value(u64) = .init(0),
    /// The watches on this instance (other instances'), under `registry`.
    parents: ?*Watch = null,
    /// What the last loop check found (`registry`): the longest chain of
    /// instances below this one and above it.
    below_gen: u64 = 0,
    below_depth: u32 = 0,
    above_gen: u64 = 0,
    above_depth: u32 = 0,
};

/// Which watches are on which open file, for its close, and which
/// instances watch which: one lock for all (`epoll_ctl` and closes are
/// rare beside `epoll_wait`).
var registry: SpinLock = .{ .rank = .epoll_registry };
/// Counts the loop checks, to know what one has looked at (`registry`).
var check_gen: u64 = 0;

/// A new `epoll` instance, watching nothing.
pub fn createEpoll() error{OutOfMemory}!*Epoll {
    const ep = try heap.allocator.create(Epoll);
    ep.* = .{};
    return ep;
}

fn freeEpoll(s: *readiness.Source) void {
    const ep: *Epoll = @fieldParentPtr("source", s);
    heap.allocator.destroy(ep);
}

/// The instance's last descriptor is closed: its watches end. It is freed
/// once nothing waits on it any more (`poll`, another instance's watch).
pub fn destroyEpoll(ep: *Epoll) void {
    while (true) {
        const w = blk: {
            const held = ep.lock.acquire();
            defer ep.lock.release(held);
            break :blk ep.all orelse break;
        };
        remove(w);
    }
    ep.source.retire(freeEpoll);
}

pub const CtlError = error{ Exists, NotFound, OutOfMemory, TooMany, Invalid, Loop };

/// `epoll_ctl`'s operations.
pub const Op = enum { add, del, mod };

/// Most descriptors one instance watches.
pub const MAX_WATCHED = 1024;

/// The longest chain of instances watching instances, in watches: five
/// instances (Linux's `EP_MAX_NESTS`).
pub const MAX_NESTS = 4;

const EXCLUSIVE: u32 = 1 << 28;
const ONESHOT: u32 = 1 << 30;

/// Watch `fd`, on the open file `file` (`id`), whose object `source` is
/// (null: one that never changes, ready as it is), for `events` with
/// `data`; `target` if it is an epoll instance. It goes on the ready list
/// at once, for `epoll_wait` to look at as at any other there.
pub fn add(ep: *Epoll, fd: u32, file: u64, file_list: *?*Watch, source: ?*readiness.Source, target: ?*Epoll, events: u32, data: u64) CtlError!void {
    const w = heap.allocator.create(Watch) catch return error.OutOfMemory;
    w.* = .{ .ep = ep, .fd = fd, .file = file, .file_list = file_list, .events = events, .data = data, .exclusive = events & EXCLUSIVE != 0, .target = target };
    {
        const reg = registry.acquire();
        defer registry.release(reg);
        if (target) |t| {
            if (!nestingAllowed(ep, t)) {
                heap.allocator.destroy(w);
                return error.Loop;
            }
        }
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
        if (target) |t| {
            w.parent_next = t.parents;
            if (t.parents) |first| first.parent_prev = w;
            t.parents = w;
        }
    }
    // Hooked before its state is looked at: a change in between is seen.
    if (source) |s| {
        readiness.watchCall(&w.hook, s, onChange, w.exclusive);
        w.hooked = true;
    }
    _ = queue(w, null);
}

/// Whether `ep` may watch the instance `to` (`registry` held): no loop,
/// and no chain of more than `MAX_NESTS` watches through the new one,
/// counting those below `to` and those above `ep` (Linux's
/// `ep_loop_check`).
fn nestingAllowed(ep: *Epoll, to: *Epoll) bool {
    check_gen +%= 1;
    const down = depthBelow(to, ep, 0);
    if (down > MAX_NESTS) return false;
    return down + 1 + depthAbove(ep, 0) <= MAX_NESTS;
}

/// The longest chain of watches on instances below `ep`, or more than
/// `MAX_NESTS` if it reaches `into` (a loop) or goes too deep. Each
/// instance is looked at once per check. Recursive, at most
/// `MAX_NESTS + 2` deep.
fn depthBelow(ep: *Epoll, into: *Epoll, level: u32) u32 {
    if (ep.below_gen == check_gen) return ep.below_depth;
    var result: u32 = 0;
    var w = ep.all;
    while (w) |one| : (w = one.all_next) {
        const t = one.target orelse continue;
        result = if (t == into or level > MAX_NESTS) MAX_NESTS + 1 else @max(result, depthBelow(t, into, level + 1) + 1);
        if (result > MAX_NESTS) break;
    }
    ep.below_gen = check_gen;
    ep.below_depth = result;
    return result;
}

/// The longest chain of watches on instances above `ep` (`registry` held).
fn depthAbove(ep: *Epoll, level: u32) u32 {
    if (ep.above_gen == check_gen) return ep.above_depth;
    var result: u32 = 0;
    var w = ep.parents;
    while (w) |one| : (w = one.parent_next) {
        result = if (level > MAX_NESTS) MAX_NESTS + 1 else @max(result, depthAbove(one.ep, level + 1) + 1);
        if (result > MAX_NESTS) break;
    }
    ep.above_gen = check_gen;
    ep.above_depth = result;
    return result;
}

/// `EPOLL_CTL_MOD`: new events and data for `fd`'s watch; looked at again
/// (a one-shot watch is armed again, an edge-triggered one reports what
/// is there now). `Invalid` for an exclusive watch, as on Linux.
pub fn modify(ep: *Epoll, fd: u32, events: u32, data: u64) CtlError!void {
    const w = blk: {
        const held = ep.lock.acquire();
        defer ep.lock.release(held);
        const w = find(ep, fd) orelse return error.NotFound;
        if (w.exclusive) return error.Invalid;
        w.events = events;
        w.data = data;
        w.seen = std.math.maxInt(u64);
        w.disabled.store(false, .release);
        break :blk w;
    };
    _ = queue(w, null); // `epoll_wait` looks: it may be ready for what it asks now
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
/// With the object's `readiness` lock held. True if a thread waiting on
/// the instance was woken (what an exclusive watch is counted by). A
/// one-shot watch that has reported is not looked at again.
fn onChange(h: *readiness.Hook, later: *readiness.Later) bool {
    const w: *Watch = @fieldParentPtr("hook", h);
    if (w.disabled.load(.acquire)) return false;
    return queue(w, later);
}

/// Put `w` on its instance's ready list (if it is not there) and wake the
/// threads waiting for it; true if there were any. Then the instance has
/// changed too, for what waits on it: told after, through `later` (or at
/// once, with no lock held, if null).
fn queue(w: *Watch, later: ?*readiness.Later) bool {
    const ep = w.ep;
    _ = ep.version.fetchAdd(1, .monotonic);
    const woke = blk: {
        const held = ep.ready_lock.acquire();
        defer ep.ready_lock.release(held);
        if (w.removed.load(.acquire)) return false;
        if (!w.on_ready) {
            w.on_ready = true;
            _ = w.refs.fetchAdd(1, .acq_rel); // the list's
            w.ready_next = null;
            if (ep.ready_tail) |t| t.ready_next = w else ep.ready_head = w;
            ep.ready_tail = w;
        }
        break :blk ep.waiters.endAll(0) != 0;
    };
    if (later) |l| {
        l.add(&ep.source);
    } else {
        var own: readiness.Later = .{};
        own.add(&ep.source);
        own.run();
    }
    return woke;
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
        if (w.target) |t| {
            if (w.parent_prev) |p| p.parent_next = w.parent_next else t.parents = w.parent_next;
            if (w.parent_next) |n| n.parent_prev = w.parent_prev;
        }
    }
    // No more changes from here on (and an exclusive one passes its wake
    // on to another instance).
    if (w.hooked) readiness.unwatch(&w.hook);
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

/// Back at the head of the ready list, where `takeReady` found it (by
/// `anyReady`, looking for `poll`). A thread that came to `epoll_wait`
/// meanwhile found the list without it and sleeps: woken, or it would
/// sleep through a watch that is ready (Linux's `ep_done_scan` does so).
fn putFront(w: *Watch) void {
    const ep = w.ep;
    {
        const held = ep.ready_lock.acquire();
        defer ep.ready_lock.release(held);
        if (!w.on_ready and !w.removed.load(.acquire)) {
            w.on_ready = true;
            w.ready_next = ep.ready_head;
            ep.ready_head = w;
            if (ep.ready_tail == null) ep.ready_tail = w;
            _ = ep.waiters.endAll(0);
            return;
        }
    }
    put(w);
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

/// What `look` says of a watch taken off the ready list.
pub const Look = enum { ready, not_ready, gone };

/// Whether the instance is readable, for `poll` or a watch on it: a watch
/// on its ready list is ready now (`look`: what `epoll_wait` would report
/// for it). Those that are not are taken off the list on the way, as
/// Linux's `ep_eventpoll_poll` does; the ready one stays where it was.
pub fn anyReady(ep: *Epoll, look: *const fn (*Watch) Look) bool {
    while (true) {
        var one: [1]*Watch = undefined;
        const taken = takeReady(ep, &one);
        if (taken.len == 0) return false;
        switch (look(taken[0])) {
            .ready => {
                putFront(taken[0]);
                return true;
            },
            .not_ready => done(taken[0]),
            .gone => drop(taken[0]),
        }
    }
}

/// What a watch asks for, read under the instance's lock.
pub const Asked = struct { events: u32, data: u64, seen: u64, disabled: bool };

/// What `w` asks for now.
pub fn asked(w: *Watch) Asked {
    const held = w.ep.lock.acquire();
    defer w.ep.lock.release(held);
    return .{ .events = w.events, .data = w.data, .seen = w.seen, .disabled = w.disabled.load(.acquire) };
}

/// After an event: for `EPOLLET` the edge count it was reported at; for
/// `EPOLLONESHOT` no more until `EPOLL_CTL_MOD`.
pub fn reported(w: *Watch, version: u64) void {
    const held = w.ep.lock.acquire();
    defer w.ep.lock.release(held);
    w.seen = version;
    if (w.events & ONESHOT != 0) w.disabled.store(true, .release);
}

/// The instance's edge count, for an edge-triggered watch on it.
pub fn versionOf(ep: *Epoll) u64 {
    return ep.version.load(.monotonic);
}

/// Wait until the ready list has something, until the tick `deadline`
/// (null: for ever): a request on the instance (`io.zig`), ended by the
/// change that puts a watch on the list. `interrupted` if a signal or the
/// end of the process ended it.
pub fn waitReady(ep: *Epoll, deadline: ?u64) enum { ready, timed_out, interrupted } {
    const held = ep.ready_lock.acquire();
    defer ep.ready_lock.release(held);
    while (ep.ready_head == null) {
        var w = io.Waiter.init();
        switch (w.wait(&ep.waiters, &ep.ready_lock, deadline, .signal)) {
            .ended => {},
            .timed_out => return if (ep.ready_head != null) .ready else .timed_out,
            .interrupted => return .interrupted,
        }
    }
    return .ready;
}
