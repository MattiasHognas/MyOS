//! The rules of DRM's sync objects' calls, with no kernel dependencies
//! (the host tests run them): which requests they are, what each takes
//! (Linux's `drm_syncobj.c`, its checks in its order), when a wait is
//! done. The objects and the calls are `syncobj.zig`; the fences and the
//! timeline's rules `fence.zig`.

const std = @import("std");
const E = @import("abi").E;
const uapi = @import("uapi.zig");

const S = uapi.SYNCOBJ;

/// The most handles one call names (Linux's `DRM_SYNCOBJ_MAX_HANDLES`).
pub const MAX_HANDLES: u32 = 1 << 20;

/// Whether `nr` is one of the sync objects' requests.
pub fn isSyncobj(nr: u8) bool {
    return switch (nr) {
        0xBF...0xC5, 0xCA...0xCD, 0xCF => true,
        else => false,
    };
}

/// What a request of the sync objects' does: its number's.
pub const Call = enum { create, destroy, handle_to_fd, fd_to_handle, wait, reset, signal, timeline_wait, query, transfer, timeline_signal, eventfd };

pub fn callOf(nr: u8) ?Call {
    const R = uapi.IOCTL;
    const n = uapi.nrOf;
    return switch (nr) {
        n(R.SYNCOBJ_CREATE) => .create,
        n(R.SYNCOBJ_DESTROY) => .destroy,
        n(R.SYNCOBJ_HANDLE_TO_FD) => .handle_to_fd,
        n(R.SYNCOBJ_FD_TO_HANDLE) => .fd_to_handle,
        n(R.SYNCOBJ_WAIT) => .wait,
        n(R.SYNCOBJ_RESET) => .reset,
        n(R.SYNCOBJ_SIGNAL) => .signal,
        n(R.SYNCOBJ_TIMELINE_WAIT) => .timeline_wait,
        n(R.SYNCOBJ_QUERY) => .query,
        n(R.SYNCOBJ_TRANSFER) => .transfer,
        n(R.SYNCOBJ_TIMELINE_SIGNAL) => .timeline_signal,
        n(R.SYNCOBJ_EVENTFD) => .eventfd,
        else => null,
    };
}

/// `SYNCOBJ_CREATE`'s flags: `EINVAL` for one but `CREATE_SIGNALED`.
pub fn createValid(c: *const uapi.SyncobjCreate) bool {
    return c.flags & ~S.CREATE_SIGNALED == 0;
}

/// What `SYNCOBJ_HANDLE_TO_FD` and `SYNCOBJ_FD_TO_HANDLE` do: the object
/// itself as a descriptor (and back), or a point of it as a sync file
/// (and one taken in at a point, 0 for its fence replaced).
pub const Plan = union(enum) { err: E, object, sync_file: u64 };

/// `SYNCOBJ_HANDLE_TO_FD` (`drm_syncobj_handle_to_fd_ioctl`): `EINVAL`
/// for padding, a flag unknown, or a point without a sync file.
pub fn exportPlan(h: *const uapi.SyncobjHandle) Plan {
    return plan(h, S.HANDLE_TO_FD_EXPORT_SYNC_FILE, S.HANDLE_TO_FD_TIMELINE);
}

/// `SYNCOBJ_FD_TO_HANDLE` (`drm_syncobj_fd_to_handle_ioctl`), as above.
pub fn importPlan(h: *const uapi.SyncobjHandle) Plan {
    return plan(h, S.FD_TO_HANDLE_IMPORT_SYNC_FILE, S.FD_TO_HANDLE_TIMELINE);
}

fn plan(h: *const uapi.SyncobjHandle, sync_file: u32, timeline: u32) Plan {
    if (h.pad != 0) return .{ .err = .INVAL };
    if (h.flags & ~(sync_file | timeline) != 0) return .{ .err = .INVAL };
    const point: u64 = if (h.flags & timeline != 0) h.point else 0;
    if (h.flags & sync_file != 0) return .{ .sync_file = point };
    if (h.point != 0) return .{ .err = .INVAL };
    return .object;
}

/// The flags a wait takes: `WAIT_AVAILABLE` on a timeline's alone.
pub fn waitFlagsValid(flags: u32, timeline: bool) bool {
    var possible = S.WAIT_ALL | S.WAIT_FOR_SUBMIT | S.WAIT_DEADLINE;
    if (timeline) possible |= S.WAIT_AVAILABLE;
    return flags & ~possible == 0;
}

/// When a wait gives up, on the clock of `now` (Linux's
/// `drm_timeout_abs_to_jiffies`): its absolute time, or 0 for a look
/// without waiting (0, or a time past).
pub fn deadlineOf(timeout_nsec: i64, now: u64) u64 {
    if (timeout_nsec <= 0) return 0;
    const t: u64 = @intCast(timeout_nsec);
    return if (t > now) t else 0;
}

/// The handles a call names: `EINVAL` for more than `MAX_HANDLES`; for
/// a call that changes or asks (`RESET`, `SIGNAL`, `QUERY`,
/// `TIMELINE_SIGNAL`) also for none.
pub fn countValid(count: u32, none_ok: bool) bool {
    if (count == 0) return none_ok;
    return count <= MAX_HANDLES;
}

/// One object of a wait, as it stands: no fence for its point yet, a
/// fence not signalled, or reached (signalled; with `WAIT_AVAILABLE`,
/// there at all).
pub const State = enum { missing, pending, reached };

/// How a look at a wait's objects ends: done (and the first one reached,
/// for `first_signaled`), or wait on.
pub const Look = union(enum) { done: ?u32, wait };

/// A look at `states` (Linux's `drm_syncobj_array_wait_timeout`): with
/// `WAIT_ALL` done once every one is reached, else once any is, the
/// first of them named.
pub fn look(states: []const State, flags: u32) Look {
    var first: ?u32 = null;
    var reached: usize = 0;
    for (states, 0..) |s, i| {
        if (s != .reached) continue;
        if (first == null) first = @intCast(i);
        reached += 1;
    }
    if (flags & S.WAIT_ALL != 0) return if (reached == states.len) .{ .done = first } else .wait;
    return if (reached != 0) .{ .done = first } else .wait;
}

/// How long a lookup waits for a fence to be put in (`WAIT_FOR_SUBMIT`
/// of `drm_syncobj_find_fence`, Linux's 5 seconds).
pub const SUBMIT_WAIT_NS: u64 = 5 * std.time.ns_per_s;
