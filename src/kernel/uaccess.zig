//! Safe access to user memory: the only way the kernel reads or writes
//! memory named by a user-space pointer.
//!
//! A copy first checks that the whole range lies in user space
//! (`user_range.valid`), then runs the fault-tolerant copy routine of the arch
//! layer. Pages that are unmapped, or read-only for `copyToUser`, make the
//! copy fail with `error.Fault` instead of crashing the kernel. Syscalls copy
//! user data into kernel buffers with these functions and never keep a user
//! pointer around.

const std = @import("std");

const usercopy = @import("../arch/x86_64/usercopy.zig");
const user_range = @import("user_range.zig");
const thread = @import("thread.zig");

/// The user range is outside user space, not mapped, or not writable.
pub const Error = error{Fault};

/// Copy `dst.len` bytes from the user address `src` into `dst`.
///
/// On `error.Fault`, `dst` may have been partly overwritten. The copy uses
/// the current address space, so it must be called on a thread of the process
/// that owns the pointer.
pub fn copyFromUser(dst: []u8, src: u64) Error!void {
    if (!user_range.valid(src, dst.len)) return error.Fault;
    if (!usercopy.copyFromUser(@intFromPtr(dst.ptr), src, dst.len)) return error.Fault;
}

/// Copy `src` to the user address `dst`.
///
/// On `error.Fault`, the bytes before the faulting page may already have
/// been written. Same address-space rule as `copyFromUser`.
pub fn copyToUser(dst: u64, src: []const u8) Error!void {
    if (!user_range.valid(dst, src.len)) return error.Fault;
    if (!usercopy.copyToUser(dst, @intFromPtr(src.ptr), src.len)) return error.Fault;
}

/// `copyToUser` that resolves no page fault: a page of `dst` that is not
/// there to be written as it is (never touched yet, shared copy-on-write,
/// a mapped file's page not read yet, or bad) fails the copy at
/// once, as a bad pointer does (`thread.Thread.no_fault`). For a copy
/// made deep in the kernel, where the fault's handling (which may read a
/// page of a file from a disk) would not fit on the stack: the caller
/// moves that part another way, at a depth where a fault may be handled
/// (`syscall.readAt`). Bytes before the page that failed may have been
/// written.
pub fn copyToUserNoFault(dst: u64, src: []const u8) Error!void {
    if (!user_range.valid(dst, src.len)) return error.Fault;
    const me = thread.current();
    const was = me.no_fault;
    me.no_fault = true;
    defer me.no_fault = was;
    if (!usercopy.copyToUser(dst, @intFromPtr(src.ptr), src.len)) return error.Fault;
}

/// Why `copyStringFromUser` failed.
pub const StringError = error{
    /// Part of the string is outside user space or not mapped.
    Fault,
    /// No NUL within the buffer.
    TooLong,
};

const PAGE_SIZE = 4096;

/// Copy the NUL-terminated string at the user address `src` into `dst`,
/// including the NUL, and return its length without it.
///
/// The string is read in pieces that never cross the end of a page, so a
/// string that ends just before an unmapped page is not a fault: the
/// first of `FIRST_PIECE` bytes (a path is mostly shorter), each after
/// twice the last, so a short string is not copied with the rest of its
/// page behind it. `error.TooLong` means `dst` filled up before a NUL was
/// found.
pub fn copyStringFromUser(dst: []u8, src: u64) StringError!usize {
    var done: usize = 0;
    var piece: usize = FIRST_PIECE;
    while (done < dst.len) : (piece *|= 2) {
        const addr = std.math.add(u64, src, done) catch return error.Fault;
        const in_page: usize = @intCast(PAGE_SIZE - addr % PAGE_SIZE);
        const part = dst[done..][0..@min(in_page, dst.len - done, piece)];
        copyFromUser(part, addr) catch return error.Fault;
        if (std.mem.indexOfScalar(u8, part, 0)) |i| return done + i;
        done += part.len;
    }
    return error.TooLong;
}

/// The first piece `copyStringFromUser` reads.
const FIRST_PIECE = 128;
