//! Rights taken back from running processes: an open file revoked
//! (`docs/decisions.md`, "Rights are taken back through the open file").
//!
//! A right handed to a process is a descriptor, and every copy of it
//! (`dup`, `fork`, `execve`, one passed over a Unix-domain socket) is on
//! the same open file. So the open file is the handle the giver empties:
//! it is marked revoked once (`OpenFile.revoked`), and from then on every
//! call that goes through any of those descriptors to the object fails
//! (`syscall.getFile`: `ENODEV`), in every process at once. What only
//! describes the descriptor (`fstat`, `fcntl`'s flags, `dup`, passing it
//! on) and `close` still work, as for a device that went away on Linux.
//!
//! **A call under way.** A thread in a call through the open file
//! (`Thread.call_file`) is told (`Thread.call_revoked`) and woken: its
//! wait ends as for a signal (`thread.interrupted`), and the call fails
//! with `ENODEV` instead of `EINTR`. What it already moved stays moved.
//! `poll`, `select` and `epoll` are told through the object's readiness
//! source, and see the open file hung up and in error.
//!
//! **Its object.** Each kind is told as well, for what it holds beyond
//! the calls: an input device stops passing events and lets go of a grab
//! (Linux's `evdev_revoke`), the DRM device's file stops being master,
//! and a PCI device handed to a process is stopped at once.
//!
//! **Mappings already made** stay: what a mapping shows is memory, not a
//! right to the device, and on Linux neither `EVIOCREVOKE` (no mapping)
//! nor DRM's master (buffers stay mapped) takes one away. A new `mmap`
//! through a revoked descriptor fails. The exception is a device's
//! registers, which are what the right was: the device stops decoding
//! them (`pcidev.zig`).

const std = @import("std");
const abi = @import("abi");
const open_file = @import("open_file.zig");
const OpenFile = open_file.OpenFile;
const proc = @import("process.zig");
const thread = @import("thread.zig");
const readiness = @import("readiness.zig");

/// Take `of` back from every descriptor on it: false if it was already.
/// `source` is its object's readiness source, if it has one, whose
/// pollers are told.
pub fn revoke(of: *OpenFile, source: ?*readiness.Source) bool {
    if (@cmpxchgStrong(bool, &of.revoked, false, true, .seq_cst, .seq_cst) != null) return false;
    // The object first: what it holds for the file let go of, its own
    // waiters ended.
    switch (of.kind) {
        .input => @import("input/evdev.zig").revoked(of.input),
        .drm => @import("drm/drm.zig").revoked(of.drm),
        .pcidev => @import("pcidev.zig").revoked(of.pcidev),
        else => {},
    }
    endCalls(of);
    if (source) |s| s.changed();
    return true;
}

/// Every thread in a call through `of` told, and woken. Each process's
/// threads are looked at under its descriptor table's lock, which a
/// thread holds while it names its file and reads the mark
/// (`syscall.getFile`): either that comes after this, and the thread
/// finds `of` revoked, or before, and this finds the thread.
fn endCalls(of: *const OpenFile) void {
    const at = @intFromPtr(of);
    const held = proc.tree_lock.acquire();
    defer proc.tree_lock.release(held);
    var p = proc.allProcessesLocked();
    while (p) |q| : (p = q.all_next) {
        const files = q.files_lock.acquire();
        defer q.files_lock.release(files);
        var t = q.thread_list;
        while (t) |th| : (t = th.proc_next) {
            if (th == thread.current()) continue; // revoking: in no wait
            // Only while it still names `of`: a call that ended meanwhile
            // is not marked, nor the thread's next one.
            if (@cmpxchgStrong(usize, &th.call_file, at, at | 1, .seq_cst, .seq_cst) == null) thread.interrupt(th);
        }
    }
}

/// The calling thread is in a call through `of` (`syscall.getFile`, under
/// its descriptor table's lock).
pub fn enter(of: *const OpenFile) void {
    const me = thread.current();
    // A mark the call has already stays.
    const now = @atomicLoad(usize, &me.call_file, .monotonic);
    @atomicStore(usize, &me.call_file, @intFromPtr(of) | (now & 1), .monotonic);
}

/// The calling thread gives `of` back (`syscall.putFile`): it names no
/// file, keeping the mark if `of` was revoked meanwhile.
pub fn leave(of: *const OpenFile) void {
    const me = thread.current();
    // No locked instruction on this path, the hot one: a mark the revoke
    // sets between the load and the store is lost, which is harmless, as
    // the call is done with `of` by then.
    const now = @atomicLoad(usize, &me.call_file, .monotonic);
    if (now & ~@as(usize, 1) == @intFromPtr(of)) @atomicStore(usize, &me.call_file, now & 1, .monotonic);
}

/// The calling thread's system call has ended with `result`: what it is
/// to return. A wait ended by a revoke (`EINTR`) is `ENODEV`. (A mark set
/// as the call ends is lost as in `leave`; none is left for the next
/// call, as the revoke marks only a thread that names the file.)
pub fn callEnded(result: u64) u64 {
    const me = thread.current();
    const was = @atomicLoad(usize, &me.call_file, .monotonic);
    if (was == 0) return result;
    @atomicStore(usize, &me.call_file, 0, .monotonic);
    return if (was & 1 != 0 and result == abi.err(.INTR)) abi.err(.NODEV) else result;
}
