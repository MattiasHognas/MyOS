//! DRM's sync objects, as Linux's `drm_syncobj.c` has them, for every
//! DRM device that has them here (a virtio-gpu's card and render node,
//! and a render node a driver process serves): an object a file holds by
//! a handle, whose fence a submit replaces (a binary one) or adds a point
//! to (a timeline), which a program waits for, resets, signals, moves a
//! point of to another, and gives out and takes in as a descriptor of its
//! own or as a sync file. What the calls take is `syncobj_core.zig`; the
//! fence an object holds, chains and points, `fence.zig`, on
//! `sync_file.zig`'s heap and lock.
//!
//! A wait hooks the one source every fence and every object's change
//! moves (`sync_file.source`) and looks again at each change; so does the
//! thread that signals the eventfds programs gave (`SYNCOBJ_EVENTFD`), as
//! Linux's callbacks on the fence would.
//!
//! Who holds what: a file's handles and each descriptor of an object
//! hold it; an object holds its fence. The eventfds waiting on an object
//! are dropped with it, unsignalled, as Linux drops them.

const std = @import("std");

const abi = @import("abi");
const E = abi.E;
const uapi = @import("uapi.zig");
const core = @import("syncobj_core.zig");
const heap = @import("../heap.zig");
const clock = @import("../clock.zig");
const thread = @import("../thread.zig");
const uaccess = @import("../uaccess.zig");
const Mutex = @import("../sync/mutex.zig").Mutex;
const sync_file = @import("../sync_file.zig");

const F = sync_file.F;
const Fence = sync_file.Fence;
const S = uapi.SYNCOBJ;

const log = std.log.scoped(.drm);

/// A sync object.
pub const Syncobj = struct {
    refs: std.atomic.Value(u32) = .init(1),
    slot: sync_file.Slot = .{},
};

/// Sync objects there are now (tests: none are left once their programs
/// end).
pub var live: std.atomic.Value(u64) = .init(0);

/// A new object, held once by the caller: with a fence signalled now if
/// `signalled`, else with none.
pub fn create(signalled: bool) error{OutOfMemory}!*Syncobj {
    const o = try heap.allocator.create(Syncobj);
    o.* = .{};
    if (signalled) {
        const f = F.signalledAt(clock.nanos()) catch |e| {
            heap.allocator.destroy(o);
            return e;
        };
        o.slot.fence = f;
    }
    _ = live.fetchAdd(1, .monotonic);
    return o;
}

pub fn retain(o: *Syncobj) void {
    _ = o.refs.fetchAdd(1, .monotonic);
}

/// Let go of `o`: at its last hold its eventfds are dropped and its
/// fence let go of.
pub fn release(o: *Syncobj) void {
    if (o.refs.fetchSub(1, .acq_rel) != 1) return;
    dropEventfds(o);
    F.replace(&o.slot, null);
    _ = live.fetchSub(1, .monotonic);
    heap.allocator.destroy(o);
}

/// `o`'s fence replaced by `f` (null: none), its waiters told.
pub fn replace(o: *Syncobj, f: ?*Fence) void {
    F.replace(&o.slot, f);
    sync_file.changed();
}

/// Point `point` added to `o`'s timeline with `f`, its waiters told.
pub fn addPoint(o: *Syncobj, f: *Fence, point: u64) error{OutOfMemory}!void {
    try F.addPoint(&o.slot, f, point);
    sync_file.changed();
}

// A file's handles.

const Entry = struct { handle: u32, obj: *Syncobj };

/// A file's handles on sync objects, in the order of their numbers.
pub const Table = struct {
    lock: Mutex = .{},
    entries: std.ArrayListUnmanaged(Entry) = .empty,
};

/// A new handle of `t` on `o` (held anew): the lowest number free, from
/// 1, as Linux's `idr_alloc`.
pub fn add(t: *Table, o: *Syncobj) error{OutOfMemory}!u32 {
    t.lock.lock();
    defer t.lock.unlock();
    var want: u32 = 1;
    var at: usize = 0;
    while (at < t.entries.items.len and t.entries.items[at].handle == want) : (at += 1) want += 1;
    try t.entries.insert(heap.allocator, at, .{ .handle = want, .obj = o });
    retain(o);
    return want;
}

/// The object of handle `h`, held; null for none.
pub fn find(t: *Table, h: u32) ?*Syncobj {
    t.lock.lock();
    defer t.lock.unlock();
    for (t.entries.items) |e| {
        if (e.handle != h) continue;
        retain(e.obj);
        return e.obj;
    }
    return null;
}

fn remove(t: *Table, h: u32) ?*Syncobj {
    t.lock.lock();
    defer t.lock.unlock();
    for (t.entries.items, 0..) |e, i| {
        if (e.handle != h) continue;
        _ = t.entries.orderedRemove(i);
        return e.obj;
    }
    return null;
}

/// The file is closed: its handles let go of.
pub fn closeTable(t: *Table) void {
    for (t.entries.items) |e| release(e.obj);
    t.entries.deinit(heap.allocator);
    t.entries = .empty;
}

/// How many handles `t` has (tests).
pub fn count(t: *Table) usize {
    t.lock.lock();
    defer t.lock.unlock();
    return t.entries.items.len;
}

// The caller's descriptors.

/// What the calls ask of the caller's descriptors (`syscall.zig` gives
/// them). Never called with a lock held.
pub const Descriptors = struct {
    /// The object descriptor `fd` is, held; null for no descriptor or one
    /// of anything else.
    object: *const fn (fd: i32) ?*Syncobj,
    /// A new descriptor of `o`, closed by `execve` (as Linux makes
    /// each), taking the caller's hold (let go of on an error).
    install: *const fn (o: *Syncobj) Installed,
    /// The eventfd descriptor `fd` is, held: `EBADF` for no descriptor,
    /// `EINVAL` for one of anything else.
    eventfd: *const fn (fd: i32) GotEventfd,
    /// The sync files' calls on the caller's descriptors.
    sync: sync_file.Descriptors,

    pub const Installed = union(enum) { fd: i32, err: E };
    pub const GotEventfd = union(enum) { ok: Eventfd, err: E };
};

/// An eventfd held: `signal` adds 1 to its counter, `release` lets go.
pub const Eventfd = struct {
    ctx: *anyopaque,
    signal: *const fn (*anyopaque) void,
    release: *const fn (*anyopaque) void,
};

// The calls.

/// A call of the sync objects' (`nr`, its structure in `k`), on the file
/// of `t`. With no lock held: a wait sleeps here.
pub fn ioctl(t: *Table, nr: u8, k: [*]u8, fds: Descriptors) ?E {
    return switch (core.callOf(nr) orelse return .INVAL) {
        .create => createCall(t, as(uapi.SyncobjCreate, k)),
        .destroy => blk: {
            const d = as(uapi.SyncobjDestroy, k);
            if (d.pad != 0) break :blk .INVAL;
            const o = remove(t, d.handle) orelse break :blk .INVAL;
            release(o);
            break :blk null;
        },
        .handle_to_fd => handleToFd(t, as(uapi.SyncobjHandle, k), fds),
        .fd_to_handle => fdToHandle(t, as(uapi.SyncobjHandle, k), fds),
        .wait => blk: {
            const w = as(uapi.SyncobjWait, k);
            break :blk waitCall(t, w.handles, 0, w.count_handles, w.flags, w.timeout_nsec, false, &w.first_signaled);
        },
        .timeline_wait => blk: {
            const w = as(uapi.SyncobjTimelineWait, k);
            break :blk waitCall(t, w.handles, w.points, w.count_handles, w.flags, w.timeout_nsec, true, &w.first_signaled);
        },
        .reset, .signal => blk: {
            const a = as(uapi.SyncobjArray, k);
            if (a.pad != 0) break :blk .INVAL;
            break :blk eachObject(t, a.handles, 0, a.count_handles, if (core.callOf(nr).? == .reset) .reset else .signal);
        },
        .timeline_signal => blk: {
            const a = as(uapi.SyncobjTimelineArray, k);
            if (a.flags != 0) break :blk .INVAL;
            break :blk eachObject(t, a.handles, a.points, a.count_handles, .timeline_signal);
        },
        .query => blk: {
            const a = as(uapi.SyncobjTimelineArray, k);
            if (a.flags & ~S.QUERY_LAST_SUBMITTED != 0) break :blk .INVAL;
            break :blk eachObject(t, a.handles, a.points, a.count_handles, if (a.flags != 0) .query_submitted else .query);
        },
        .transfer => transfer(t, as(uapi.SyncobjTransfer, k)),
        .eventfd => eventfdCall(t, as(uapi.SyncobjEventfd, k), fds),
    };
}

fn as(comptime T: type, k: [*]u8) *T {
    return @ptrCast(@alignCast(k));
}

fn createCall(t: *Table, c: *uapi.SyncobjCreate) ?E {
    if (!core.createValid(c)) return .INVAL;
    const o = create(c.flags & S.CREATE_SIGNALED != 0) catch return .NOMEM;
    defer release(o);
    c.handle = add(t, o) catch return .NOMEM;
    return null;
}

/// The fence of point `point` of `o`, held (`drm_syncobj_find_fence`):
/// `EINVAL` for none, or with `WAIT_FOR_SUBMIT` waited for up to 5 s
/// (`ETIME` then, `EINTR` for a signal).
pub fn findFence(o: *Syncobj, point: u64, flags: u32) union(enum) { fence: *Fence, err: E } {
    if (F.find(&o.slot, point)) |f| return .{ .fence = f } else |_| {}
    if (flags & S.WAIT_FOR_SUBMIT == 0) return .{ .err = .INVAL };
    var look: Lookup = .{ .o = o, .point = point };
    return switch (sync_file.waitUntil(&look, Lookup.found, clock.nanos() + core.SUBMIT_WAIT_NS)) {
        .changed => .{ .fence = look.fence.? },
        .timed_out => .{ .err = .TIME },
        .interrupted => .{ .err = .INTR },
    };
}

const Lookup = struct {
    o: *Syncobj,
    point: u64,
    fence: ?*Fence = null,

    fn found(l: *Lookup) bool {
        if (l.fence == null) l.fence = F.find(&l.o.slot, l.point) catch null;
        return l.fence != null;
    }
};

/// The object of handle `h` and point `point`'s fence, held: `ENOENT`
/// for no such handle, then as `findFence`.
fn fenceOfHandle(t: *Table, h: u32, point: u64, flags: u32) union(enum) { fence: *Fence, err: E } {
    const o = find(t, h) orelse return .{ .err = .NOENT };
    defer release(o);
    return switch (findFence(o, point, flags)) {
        .fence => |f| .{ .fence = f },
        .err => |e| .{ .err = e },
    };
}

fn handleToFd(t: *Table, h: *uapi.SyncobjHandle, fds: Descriptors) ?E {
    switch (core.exportPlan(h)) {
        .err => |e| return e,
        .object => {
            const o = find(t, h.handle) orelse return .INVAL;
            switch (fds.install(o)) {
                .fd => |fd| h.fd = fd,
                .err => |e| return e,
            }
        },
        .sync_file => |point| {
            const f = switch (fenceOfHandle(t, h.handle, point, 0)) {
                .fence => |f| f,
                .err => |e| return e,
            };
            const s = sync_file.ofFence(f);
            F.release(f);
            switch (fds.sync.install(s catch return .NOMEM)) {
                .fd => |fd| h.fd = fd,
                .err => |e| return e,
            }
        },
    }
    return null;
}

fn fdToHandle(t: *Table, h: *uapi.SyncobjHandle, fds: Descriptors) ?E {
    switch (core.importPlan(h)) {
        .err => |e| return e,
        .object => {
            const o = fds.object(h.fd) orelse return .INVAL;
            defer release(o);
            h.handle = add(t, o) catch return .NOMEM;
        },
        .sync_file => |point| {
            const list = switch (fds.sync.fences(h.fd)) {
                .list => |l| l,
                .err => return .INVAL,
            };
            const f = blk: {
                defer sync_file.releaseAll(list);
                break :blk (if (list.len == 1) one: {
                    F.retain(list[0]);
                    break :one list[0];
                } else F.merge(list)) catch return .NOMEM;
            };
            defer F.release(f);
            const o = find(t, h.handle) orelse return .NOENT;
            defer release(o);
            if (point != 0) addPoint(o, f, point) catch return .NOMEM else replace(o, f);
        },
    }
    return null;
}

/// The objects of `count` handles at `handles`, each held, in a list of
/// the heap's (`releaseList`): `EINVAL` past `MAX_HANDLES`, `EFAULT`,
/// `ENOENT` for a handle there is not.
fn objects(t: *Table, handles: u64, n: u32) union(enum) { list: []*Syncobj, err: E } {
    if (n > core.MAX_HANDLES) return .{ .err = .INVAL };
    const ids = heap.allocator.alloc(u32, n) catch return .{ .err = .NOMEM };
    defer heap.allocator.free(ids);
    uaccess.copyFromUser(std.mem.sliceAsBytes(ids), handles) catch return .{ .err = .FAULT };
    const list = heap.allocator.alloc(*Syncobj, n) catch return .{ .err = .NOMEM };
    for (ids, 0..) |id, i| {
        list[i] = find(t, id) orelse {
            for (list[0..i]) |o| release(o);
            heap.allocator.free(list);
            return .{ .err = .NOENT };
        };
    }
    return .{ .list = list };
}

fn releaseList(list: []*Syncobj) void {
    for (list) |o| release(o);
    heap.allocator.free(list);
}

/// `count` points at `ptr` (zeroes for a null pointer, as Linux takes
/// it), in a list of the heap's.
fn pointsOf(ptr: u64, n: u32) union(enum) { list: []u64, err: E } {
    const list = heap.allocator.alloc(u64, n) catch return .{ .err = .NOMEM };
    if (ptr == 0) {
        @memset(list, 0);
    } else uaccess.copyFromUser(std.mem.sliceAsBytes(list), ptr) catch {
        heap.allocator.free(list);
        return .{ .err = .FAULT };
    };
    return .{ .list = list };
}

const Each = enum { reset, signal, timeline_signal, query, query_submitted };

/// `RESET`, `SIGNAL`, `TIMELINE_SIGNAL` and `QUERY`: `EINVAL` for no
/// handles; each object's fence replaced, a point added, or its point
/// written out.
fn eachObject(t: *Table, handles: u64, points_ptr: u64, n: u32, what: Each) ?E {
    if (!core.countValid(n, false)) return .INVAL;
    const list = switch (objects(t, handles, n)) {
        .list => |l| l,
        .err => |e| return e,
    };
    defer releaseList(list);
    switch (what) {
        .reset => for (list) |o| replace(o, null),
        .signal => for (list) |o| {
            const f = F.signalledAt(clock.nanos()) catch return .NOMEM;
            replace(o, f);
            F.release(f);
        },
        .timeline_signal => {
            const points = switch (pointsOf(points_ptr, n)) {
                .list => |l| l,
                .err => |e| return e,
            };
            defer heap.allocator.free(points);
            for (list, points) |o, p| addPoint(o, &F.stub, p) catch return .NOMEM;
        },
        .query, .query_submitted => for (list, 0..) |o, i| {
            const point = F.query(&o.slot, what == .query_submitted);
            uaccess.copyToUser(points_ptr + i * 8, std.mem.asBytes(&point)) catch return .FAULT;
        },
    }
    return null;
}

/// `SYNCOBJ_TRANSFER`: the fence of a point of one object put in
/// another, replacing its fence (`dst_point` 0) or as a point of its
/// timeline (flattened first).
fn transfer(t: *Table, x: *uapi.SyncobjTransfer) ?E {
    if (x.pad != 0) return .INVAL;
    const dst = find(t, x.dst_handle) orelse return .NOENT;
    defer release(dst);
    if (x.flags & ~S.WAIT_FOR_SUBMIT != 0) return .INVAL;
    const f = switch (fenceOfHandle(t, x.src_handle, x.src_point, x.flags)) {
        .fence => |f| f,
        .err => |e| return e,
    };
    defer F.release(f);
    if (x.dst_point == 0) {
        replace(dst, f);
        return null;
    }
    const merged = F.merge(&.{f}) catch return .NOMEM;
    defer F.release(merged);
    addPoint(dst, merged, x.dst_point) catch return .NOMEM;
    return null;
}

/// What a wait has of each object: the fence of its point, once there.
const Waiting = struct {
    objs: []*Syncobj,
    points: []u64,
    fences: []?*Fence,
    states: []core.State,
    flags: u32,
    result: core.Look = .wait,

    /// The fences put in since, looked up (with `WAIT_FOR_SUBMIT` or
    /// `WAIT_AVAILABLE`), each one's state, and whether the wait is done.
    fn done(w: *Waiting) bool {
        for (w.objs, w.points, w.fences, w.states) |o, p, *f, *s| {
            if (f.* == null) f.* = F.find(&o.slot, p) catch null;
            s.* = if (f.* == null) .missing else if (w.flags & S.WAIT_AVAILABLE != 0 or F.isSignalled(f.*.?)) .reached else .pending;
        }
        w.result = core.look(w.states, w.flags);
        return w.result != .wait;
    }
};

pub var waiting: std.atomic.Value(u32) = .init(0);

/// `SYNCOBJ_WAIT` and `SYNCOBJ_TIMELINE_WAIT`
/// (`drm_syncobj_array_wait_timeout`): `EINVAL` for a flag unknown, or
/// an object with no fence for its point and neither `WAIT_FOR_SUBMIT`
/// nor `WAIT_AVAILABLE`; `ETIME` when the time came first, `EINTR` for a
/// signal. The first object reached in `first`.
fn waitCall(t: *Table, handles: u64, points_ptr: u64, n: u32, flags: u32, timeout_nsec: i64, timeline: bool, first: *u32) ?E {
    if (!core.waitFlagsValid(flags, timeline)) return .INVAL;
    if (n == 0) return null;
    const list = switch (objects(t, handles, n)) {
        .list => |l| l,
        .err => |e| return e,
    };
    defer releaseList(list);
    const points = switch (pointsOf(if (timeline) points_ptr else 0, n)) {
        .list => |l| l,
        .err => |e| return e,
    };
    defer heap.allocator.free(points);
    const fences = heap.allocator.alloc(?*Fence, n) catch return .NOMEM;
    defer heap.allocator.free(fences);
    @memset(fences, null);
    defer for (fences) |f| if (f) |one| F.release(one);
    const states = heap.allocator.alloc(core.State, n) catch return .NOMEM;
    defer heap.allocator.free(states);
    var w: Waiting = .{ .objs = list, .points = points, .fences = fences, .states = states, .flags = flags };
    const submit = flags & (S.WAIT_FOR_SUBMIT | S.WAIT_AVAILABLE) != 0;
    const now_done = w.done();
    if (!submit) for (states) |s| if (s == .missing) return .INVAL;
    // With `WAIT_ALL`, the first object reached at the first look (Linux
    // names no later one).
    const first_look: ?u32 = switch (w.result) {
        .done => |d| d,
        .wait => for (states, 0..) |s, i| {
            if (s == .reached) break @intCast(i);
        } else null,
    };
    if (!now_done) {
        const deadline = core.deadlineOf(timeout_nsec, clock.nanos());
        if (deadline == 0) return .TIME;
        _ = waiting.fetchAdd(1, .monotonic);
        defer _ = waiting.fetchSub(1, .monotonic);
        switch (sync_file.waitUntil(&w, Waiting.done, deadline)) {
            .changed => {},
            .timed_out => return .TIME,
            .interrupted => return .INTR,
        }
    }
    const reached = w.result.done;
    first.* = (if (flags & S.WAIT_ALL != 0) first_look else reached) orelse std.math.maxInt(u32);
    return null;
}

// Eventfds signalled from a point (`SYNCOBJ_EVENTFD`).

/// An eventfd waiting on an object's point: for the fence to be there
/// (`WAIT_AVAILABLE`) or signalled. The object is not held: it drops
/// its eventfds as it goes.
const Waiter = struct {
    obj: *Syncobj,
    point: u64,
    available: bool,
    efd: Eventfd,
    fence: ?*Fence = null,
};

var ev_lock: Mutex = .{};
var ev_list: std.ArrayListUnmanaged(Waiter) = .empty;
var ev_thread: bool = false;

/// Eventfds waiting now (tests).
pub fn eventfdsWaiting() usize {
    ev_lock.lock();
    defer ev_lock.unlock();
    return ev_list.items.len;
}

fn eventfdCall(t: *Table, a: *uapi.SyncobjEventfd, fds: Descriptors) ?E {
    if (a.flags & ~S.WAIT_AVAILABLE != 0) return .INVAL;
    if (a.pad != 0) return .INVAL;
    const o = find(t, a.handle) orelse return .NOENT;
    defer release(o);
    const efd = switch (fds.eventfd(a.fd)) {
        .ok => |e| e,
        .err => |e| return e,
    };
    {
        ev_lock.lock();
        defer ev_lock.unlock();
        if (!ev_thread) {
            _ = thread.spawn(eventfdThread, null) catch {
                efd.release(efd.ctx);
                return .NOMEM;
            };
            ev_thread = true;
        }
        ev_list.append(heap.allocator, .{ .obj = o, .point = a.point, .available = a.flags & S.WAIT_AVAILABLE != 0, .efd = efd }) catch {
            efd.release(efd.ctx);
            return .NOMEM;
        };
    }
    sync_file.changed();
    return null;
}

/// `o` is going: its eventfds dropped, not signalled.
fn dropEventfds(o: *Syncobj) void {
    var gone: [8]Waiter = undefined;
    while (true) {
        var n: usize = 0;
        {
            ev_lock.lock();
            defer ev_lock.unlock();
            var i: usize = 0;
            while (i < ev_list.items.len and n < gone.len) {
                if (ev_list.items[i].obj != o) {
                    i += 1;
                    continue;
                }
                gone[n] = ev_list.swapRemove(i);
                n += 1;
            }
        }
        for (gone[0..n]) |w| {
            if (w.fence) |f| F.release(f);
            w.efd.release(w.efd.ctx);
        }
        if (n < gone.len) return;
    }
}

/// The thread that signals eventfds: at each change, each eventfd whose
/// point is there (or signalled) signalled and dropped.
fn eventfdThread() void {
    var seen: u64 = 0;
    while (true) {
        seen = sync_file.version.load(.acquire);
        var done: [8]Waiter = undefined;
        var more = true;
        while (more) {
            var n: usize = 0;
            {
                ev_lock.lock();
                defer ev_lock.unlock();
                var i: usize = 0;
                while (i < ev_list.items.len and n < done.len) {
                    const w = &ev_list.items[i];
                    if (w.fence == null) w.fence = F.find(&w.obj.slot, w.point) catch null;
                    const ready = if (w.fence) |f| w.available or F.isSignalled(f) else false;
                    if (!ready) {
                        i += 1;
                        continue;
                    }
                    done[n] = ev_list.swapRemove(i);
                    n += 1;
                }
                more = n == done.len;
            }
            for (done[0..n]) |w| {
                w.efd.signal(w.efd.ctx);
                if (w.fence) |f| F.release(f);
                w.efd.release(w.efd.ctx);
            }
        }
        _ = sync_file.waitUntil(&seen, struct {
            fn moved(s: *u64) bool {
                return sync_file.version.load(.acquire) != s.*;
            }
        }.moved, null);
    }
}
