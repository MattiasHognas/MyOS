//! pidfds: a descriptor that refers to one process (`pidfd_open`,
//! `clone`'s `CLONE_PIDFD`), through which it is signalled
//! (`pidfd_send_signal`) and waited for (`waitid`'s `P_PIDFD`, and
//! `poll` and `epoll`, to which it is readable once the process has
//! ended). GLib watches its children so, and glibc's `pidfd_spawn` makes
//! them so.
//!
//! The descriptor holds a `Handle`, not the process: the process's
//! structure goes when it would without one, and a descriptor kept open
//! for years costs this small structure only. A process has at most one
//! handle (`Process.pidfd`), made the first time a descriptor for it is
//! asked for, which every descriptor for it shares; the process holds a
//! reference to it, and each open file one. The handle points back at
//! the process (`target`, under the process-tree lock) until the
//! process's structure is freed, and is told when the process ends
//! (`ended`), which wakes `poll` and `epoll` (its `Source`).
//!
//! So the descriptor refers to that process and never to another: a
//! process ID is never given twice here (thread IDs count up from boot),
//! and the handle follows the structure, not the number. What Linux's
//! pidfd says of a process that has been waited for (collected) it says
//! too: `pidfd_send_signal` gives `ESRCH`, `waitid` `ECHILD`, and the
//! descriptor stays readable. A process counts as collected once it has
//! ended and no parent will collect it (`collected`): its parent did, or
//! it had none. Before that it is a zombie, which a signal reaches
//! without error and without effect, as on Linux.
//!
//! As Linux 6.1, which MyOS says it is: `PIDFD_NONBLOCK` is the only
//! flag, a descriptor is always close-on-exec, it refers to a whole
//! process (a thread that is not the first gives `EINVAL`), and it is
//! readable (`POLLIN`, `POLLRDNORM`) once every thread has ended, with no
//! `POLLHUP` once collected (6.9 added that, with `PIDFD_THREAD`).

const std = @import("std");

const heap = @import("heap.zig");
const proc = @import("process.zig");
const readiness = @import("readiness.zig");
const signal = @import("signal.zig");
const abi = @import("abi");

/// What every pidfd of one process shares.
pub const Handle = struct {
    /// The process's reference while it has the handle, and one for each
    /// open file on it. Changed atomically.
    refs: std.atomic.Value(u32) = .init(1),
    /// The process's ID, set once it is attached (read without a lock).
    pid: std.atomic.Value(u64) = .init(0),
    /// The process, until its structure is freed. Under the tree lock.
    target: ?*proc.Process = null,
    /// Set once every thread of the process has ended.
    exited: std.atomic.Value(bool) = .init(false),
    /// Who waits for that in `poll` and `epoll`.
    source: readiness.Source = .{},
};

/// A handle with one reference, the caller's, attached to no process yet.
pub fn create() error{OutOfMemory}!*Handle {
    const h = try heap.allocator.create(Handle);
    h.* = .{};
    return h;
}

/// Give up a reference to `h`; it is freed with the last one, once no
/// `poll` or `epoll` waits on it. Not with the tree lock held.
pub fn put(h: *Handle) void {
    if (h.refs.fetchSub(1, .acq_rel) == 1) h.source.retire(freeHandle);
}

fn freeHandle(s: *readiness.Source) void {
    const h: *Handle = @fieldParentPtr("source", s);
    heap.allocator.destroy(h);
}

/// The ID of the process `h` refers to (0 while it is attached to none).
pub fn pidOf(h: *const Handle) u64 {
    return h.pid.load(.acquire);
}

/// What `poll` and `epoll` hook to.
pub fn sourceOf(h: *Handle) *readiness.Source {
    return &h.source;
}

/// Whether the process has ended: what makes the descriptor readable.
pub fn hasExited(h: *const Handle) bool {
    return h.exited.load(.acquire);
}

/// Make `h` the handle of `p`, which has none, with a reference of `p`'s
/// own. Tree lock held.
pub fn attachLocked(h: *Handle, p: *proc.Process) void {
    _ = h.refs.fetchAdd(1, .monotonic);
    h.target = p;
    h.pid.store(p.pid, .release);
    if (p.exit_code != null) h.exited.store(true, .release);
    p.pidfd = h;
}

/// `p`'s structure is being freed: its handle, if it has one, refers to
/// nothing from now on, and is returned for the caller to `put` once the
/// tree lock is let go. Tree lock held.
pub fn forgetLocked(p: *proc.Process) ?*Handle {
    const h = p.pidfd orelse return null;
    h.target = null;
    p.pidfd = null;
    return h;
}

/// The process of `h` has ended (`process.exit`, the tree lock let go):
/// its descriptors become readable, and who waits on them hears.
pub fn ended(h: *Handle) void {
    h.exited.store(true, .release);
    h.source.changed();
}

/// Whether `p` has been collected, as far as a pidfd is concerned: ended,
/// and nobody left to collect it. Tree lock held.
fn collectedLocked(p: *const proc.Process) bool {
    return p.exit_code != null and p.parent == null;
}

pub const OpenError = error{ NoSuchProcess, NotWholeProcess, OutOfMemory };

/// The handle of the process `pid` (`pidfd_open`), made if it has none,
/// with a reference for the caller. `NoSuchProcess` (`ESRCH`) for no
/// such process or one collected already; `NotWholeProcess` (`EINVAL`)
/// for a thread that is not a process's first.
pub fn open(pid: u64) OpenError!*Handle {
    const fresh = try create();
    const got: ?*Handle = blk: {
        const held = proc.tree_lock.acquire();
        defer proc.tree_lock.release(held);
        const p = proc.byPidLocked(pid) orelse break :blk null;
        if (collectedLocked(p)) break :blk null;
        if (p.pidfd) |h| {
            _ = h.refs.fetchAdd(1, .monotonic);
            break :blk h;
        }
        attachLocked(fresh, p);
        break :blk fresh;
    };
    if (got) |h| {
        if (h != fresh) put(fresh);
        return h;
    }
    put(fresh);
    // (Thread IDs are never given again: what is a thread now was one.)
    return if (proc.threadCredById(pid) != null) error.NotWholeProcess else error.NoSuchProcess;
}

/// What `send` did.
pub const SendResult = enum { sent, no_such, invalid, not_permitted, full };

/// `pidfd_send_signal`: send `sig` to the process of `h` as `kill` does,
/// with `info` (null: `kill`'s own, `SI_USER` from the caller). In
/// Linux's order: `no_such` for a process collected (or never attached),
/// `invalid` for a signal number out of range, `not_permitted` by the
/// rule of `kill` (`process.maySignalLocked`); a zombie takes it without
/// error and without effect; signal 0 only asks.
pub fn send(h: *Handle, sig: i64, info: ?signal.SigInfo) SendResult {
    const held = proc.tree_lock.acquire();
    defer proc.tree_lock.release(held);
    const p = h.target orelse return .no_such;
    if (collectedLocked(p)) return .no_such;
    if (sig < 0 or sig > abi.NSIG) return .invalid;
    const s: u32 = @intCast(sig);
    if (!proc.maySignalLocked(p, &proc.credOf(p), s)) return .not_permitted;
    if (p.exit_code != null or s == 0) return .sent;
    signal.sendLocked(p, null, s, info orelse signal.fromCaller(s, signal.SI.USER)) catch return .full;
    return .sent;
}
