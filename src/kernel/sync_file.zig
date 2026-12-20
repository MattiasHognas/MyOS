//! Fences and sync files, as Linux's `dma_fence` and `sync_file` are seen
//! from a program: a fence is a point in a device's work that is reached
//! once (signalled), and a sync file is a descriptor of one or more
//! fences, readable (`POLLIN`) once all of them are. The GPU's driver
//! makes a fence for each command stream it sends (`drm/drm.zig`,
//! `EXECBUFFER`) and signals it when the device says the work is done;
//! a program gets it out as a sync file and gives sync files back in.
//! What a fence is, its chains (a timeline's points) and arrays, and the
//! slots DRM's sync objects keep theirs in, is `drm/fence.zig`, on the
//! kernel's heap and lock here.
//!
//! What a sync file answers is Linux's: `SYNC_IOC_MERGE` (a new sync
//! file of the fences of two, those already signalled left out, and of
//! two fences of one timeline the later one alone), `SYNC_IOC_FILE_INFO`
//! (its name, its state and each fence's), `poll`; `read` and `write` are
//! `EINVAL`.
//!
//! ## One source for every sync file
//!
//! A waiter (`poll`, `epoll`, the kernel's own `wait`) hooks the one
//! source of all sync files (`source`), which is changed whenever any
//! fence is signalled, and whenever a sync object's fence changes, and
//! looks at its own fences again. Fences are few and short-lived, and so
//! are the waiters on them: one source spares a fence its list of the
//! sync files that hold it, a merged sync file a fence made of others,
//! and a chain node a callback on the fence it holds: whether a chain is
//! reached is worked out when it is looked at.

const std = @import("std");

const abi = @import("abi");
const E = abi.E;
const heap = @import("heap.zig");
const readiness = @import("readiness.zig");
const clock = @import("clock.zig");
const uaccess = @import("uaccess.zig");
const uapi = @import("drm/uapi.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;
pub const fence = @import("drm/fence.zig");

/// The fences on the kernel's heap, their chains under one lock.
const Env = struct {
    var l: SpinLock = .{ .rank = .fence };
    pub const Held = SpinLock.Held;

    pub fn allocator() std.mem.Allocator {
        return heap.allocator;
    }

    pub fn lock() Held {
        return l.acquire();
    }

    pub fn unlock(h: Held) void {
        l.release(h);
    }
};

pub const F = fence.Fences(Env);

/// A point in a device's work, reached once (`drm/fence.zig`).
pub const Fence = fence.Fence;
pub const Slot = fence.Slot;

/// Changed whenever a fence is signalled or a sync object's fence
/// changes: what every waiter on a sync file or a sync object hooks.
pub var source: readiness.Source = .{};
/// Moves on with each fence signalled (an edge for `epoll`).
pub var version: std.atomic.Value(u64) = .init(0);

/// Fences there are now (tests: none are left once their programs end).
pub const live = &F.live;

/// A new fence, not signalled, held once by the caller.
pub fn create(context: u64, seqno: u64, driver: []const u8, timeline: []const u8) error{OutOfMemory}!*Fence {
    return F.create(context, seqno, driver, timeline);
}

pub const retain = F.retain;
pub const release = F.release;
pub const isSignalled = F.isSignalled;
pub const newContexts = F.newContexts;

/// The work `f` stands for is done: its waiters woken. Once; again is
/// nothing.
pub fn signal(f: *Fence) void {
    if (F.markSignalled(f, clock.nanos(), 0)) changed();
}

/// `f` signalled with error `e` (negative): its work will not be done,
/// as a device reset gives up on it (Linux's `dma_fence_set_error`
/// before `dma_fence_signal`). Nothing if it was signalled already.
pub fn signalError(f: *Fence, e: i32) void {
    if (F.markSignalled(f, clock.nanos(), e)) changed();
}

/// Something a waiter looks at changed: a fence signalled, or a sync
/// object's fence.
pub fn changed() void {
    _ = version.fetchAdd(1, .release);
    source.changed();
}

/// Whether every fence of `fences` is signalled.
pub fn allSignalled(fences: []const *Fence) bool {
    for (fences) |f| if (!isSignalled(f)) return false;
    return true;
}

/// Wait until every fence of `fences` is signalled, the clock reaches
/// `deadline` (null: for ever) or a signal comes.
pub fn wait(fences: []const *Fence, deadline: ?u64) readiness.Outcome {
    return waitUntil(fences, struct {
        fn f(list: []const *Fence) bool {
            return allSignalled(list);
        }
    }.f, deadline);
}

/// Wait until `done(ctx)`, looked at again at each change of a fence or
/// a sync object, the clock reaches `deadline` (null: for ever) or a
/// signal comes.
pub fn waitUntil(ctx: anytype, comptime done: fn (@TypeOf(ctx)) bool, deadline: ?u64) readiness.Outcome {
    if (done(ctx)) return .changed;
    var waiter = readiness.Waiter.init();
    var hook: readiness.Hook = .{};
    readiness.watch(&hook, &source, &waiter);
    defer readiness.unwatch(&hook);
    while (true) {
        waiter.arm(); // before looking: a signal after it ends the wait
        if (done(ctx)) return .changed;
        switch (readiness.wait(&waiter, deadline)) {
            .changed => {},
            else => |o| return o,
        }
    }
}

/// A sync file: the fences it holds (once each), none for one made of
/// fences that were all signalled, and the name `SYNC_IOC_MERGE` gave it.
pub const SyncFile = struct {
    fences: []*Fence,
    name: [32]u8 = @splat(0),
};

/// A sync file of `fences` (each held anew), as Linux's
/// `dma_fence_unwrap_merge` makes one: those signalled left out, and of
/// two on one timeline the later alone; chain nodes and arrays
/// opened up into the fences they hold.
pub fn fromFences(fences: []const *Fence) error{OutOfMemory}!*SyncFile {
    const list = try F.leaves(fences);
    errdefer {
        for (list) |f| release(f);
        heap.allocator.free(list);
    }
    const s = try heap.allocator.create(SyncFile);
    s.* = .{ .fences = list };
    return s;
}

/// The one fence the sync file stands for, held (Linux's
/// `sync_file_get_fence`): its fence, or what its fences merge to.
pub fn fenceOf(s: *const SyncFile) error{OutOfMemory}!*Fence {
    if (s.fences.len == 1) {
        retain(s.fences[0]);
        return s.fences[0];
    }
    return F.merge(s.fences);
}

/// A sync file of the one fence `f` (held anew), signalled or not, as
/// Linux's `sync_file_create` makes the one a driver gives out: its
/// `FILE_INFO` tells of the fence even when the work was done before
/// the file was made.
pub fn ofFence(f: *Fence) error{OutOfMemory}!*SyncFile {
    const list = try heap.allocator.alloc(*Fence, 1);
    errdefer heap.allocator.free(list);
    const s = try heap.allocator.create(SyncFile);
    list[0] = f;
    s.* = .{ .fences = list };
    retain(f);
    return s;
}

pub fn destroy(s: *SyncFile) void {
    for (s.fences) |f| release(f);
    heap.allocator.free(s.fences);
    heap.allocator.destroy(s);
}

/// Whether it is readable: every fence signalled.
pub fn readable(s: *const SyncFile) bool {
    return allSignalled(s.fences);
}

/// What `ioctl` asks of the caller's descriptors (`syscall.zig` gives
/// them): the sync file a descriptor is, and a new descriptor of one.
pub const Descriptors = struct {
    /// The fences of the sync file of descriptor `fd`, each held, in a
    /// list of the heap's (`releaseAll`); `ENOENT` for a descriptor that
    /// is no sync file, or for none, as Linux's merge answers.
    fences: *const fn (fd: i32) Got,
    /// A new descriptor of `s`, which it takes (destroyed on an error),
    /// closed by `execve`.
    install: *const fn (s: *SyncFile) Installed,

    pub const Got = union(enum) { list: []*Fence, err: E };
    pub const Installed = union(enum) { fd: i32, err: E };
};

/// `ioctl` on a sync file: `SYNC_IOC_MERGE`, `SYNC_IOC_FILE_INFO`;
/// `ENOTTY` for anything else.
pub fn ioctl(s: *SyncFile, request: u64, arg: u64, fds: Descriptors) u64 {
    const r: u32 = @truncate(request);
    if (r == uapi.SYNC_IOC.MERGE) return merge(s, arg, fds);
    if (r == uapi.SYNC_IOC.FILE_INFO) return fileInfo(s, arg);
    return abi.err(.NOTTY);
}

/// `SYNC_IOC_MERGE` (`sync_file_ioctl_merge`): a new sync file, closed by
/// `execve`, of this one's fences and those of `fd2`, named as the
/// caller says. `EINVAL` for flags or padding, `ENOENT` for an `fd2`
/// that is no sync file.
fn merge(s: *SyncFile, arg: u64, fds: Descriptors) u64 {
    var d: uapi.SyncMergeData = .{};
    uaccess.copyFromUser(std.mem.asBytes(&d), arg) catch return abi.err(.FAULT);
    if (d.flags != 0 or d.pad != 0) return abi.err(.INVAL);
    const other = switch (fds.fences(d.fd2)) {
        .list => |l| l,
        .err => |e| return abi.err(e),
    };
    const merged = blk: {
        defer releaseAll(other);
        const both = heap.allocator.alloc(*Fence, s.fences.len + other.len) catch return abi.err(.NOMEM);
        defer heap.allocator.free(both);
        @memcpy(both[0..s.fences.len], s.fences);
        @memcpy(both[s.fences.len..], other);
        break :blk fromFences(both) catch return abi.err(.NOMEM);
    };
    merged.name = d.name;
    merged.name[31] = 0;
    d.fence = switch (fds.install(merged)) {
        .fd => |fd| fd,
        .err => |e| return abi.err(e),
    };
    uaccess.copyToUser(arg, std.mem.asBytes(&d)) catch return abi.err(.FAULT);
    return 0;
}

const statusOf = F.status;

/// `SYNC_IOC_FILE_INFO` (`sync_file_ioctl_fence_info`): the file's name
/// and state, how many fences it has, and with room for them (as many as
/// it has, or more) each one's. `EINVAL` for flags, padding, or room for
/// fewer than it has. A sync file of fences all signalled has one, as
/// Linux's stub.
fn fileInfo(s: *SyncFile, arg: u64) u64 {
    var info: uapi.SyncFileInfo = .{};
    uaccess.copyFromUser(std.mem.asBytes(&info), arg) catch return abi.err(.FAULT);
    if (info.flags != 0 or info.pad != 0) return abi.err(.INVAL);
    const count: u32 = @intCast(@max(s.fences.len, 1));
    if (info.num_fences != 0) {
        if (info.num_fences < count) return abi.err(.INVAL);
        for (0..count) |i| {
            var fi: uapi.SyncFenceInfo = .{ .status = 1 };
            if (s.fences.len != 0) {
                const f = s.fences[i];
                copyName(&fi.obj_name, f.timeline);
                copyName(&fi.driver_name, f.driver);
                fi.status = statusOf(f);
                if (fi.status != 0) fi.timestamp_ns = f.timestamp;
            } else {
                copyName(&fi.obj_name, "unbound");
                copyName(&fi.driver_name, "dma_fence_stub");
            }
            uaccess.copyToUser(info.sync_fence_info + i * @sizeOf(uapi.SyncFenceInfo), std.mem.asBytes(&fi)) catch return abi.err(.FAULT);
        }
    }
    info.num_fences = count;
    info.status = @intFromBool(readable(s));
    if (info.status == 1) for (s.fences) |f| {
        const e = statusOf(f);
        if (e < 0) info.status = e;
    };
    info.name = s.name;
    if (info.name[0] == 0 and s.fences.len != 0) {
        const f = s.fences[0];
        _ = std.fmt.bufPrint(info.name[0..31], "{s}-{s}{d}-{d}", .{ f.driver, f.timeline, f.context, f.seqno }) catch {};
    }
    uaccess.copyToUser(arg, std.mem.asBytes(&info)) catch return abi.err(.FAULT);
    return 0;
}

fn copyName(out: *[32]u8, name: []const u8) void {
    const n = @min(name.len, out.len - 1);
    @memcpy(out[0..n], name[0..n]);
}

/// The fences of `s`, each held, in a list of the heap's.
pub fn fencesOf(s: *const SyncFile) error{OutOfMemory}![]*Fence {
    const list = try heap.allocator.dupe(*Fence, s.fences);
    for (list) |f| retain(f);
    return list;
}

/// Let go of each fence of `list`, and of the list.
pub fn releaseAll(list: []*Fence) void {
    for (list) |f| release(f);
    heap.allocator.free(list);
}
