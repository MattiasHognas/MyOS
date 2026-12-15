//! Pipes: a buffer of bytes with a writing end and a reading end.
//!
//! What is written to one end is read from the other, in order. A reader
//! that finds the pipe empty, or a writer that finds it full, hands the
//! pipe a request (`io.zig`) and sleeps, unless its descriptor is
//! non-blocking: the other side ends it with the bytes moved. A write
//! puts its bytes in and then gives the readers waiting what there is; a
//! read takes bytes out and then puts in the writes waiting that now fit,
//! each whole. So a woken call has its result in hand, and one that a
//! signal ends at the same moment still returns what was moved. When the
//! last descriptor for the writing end is closed a reader gets what is
//! left and then end of file; when the last one for the reading end is
//! closed a writer gets `EPIPE`.
//!
//! The buffer is one page: Linux gives a pipe sixteen. A write of up to a
//! page is atomic (it is not mixed with another writer's bytes), as POSIX
//! asks for `PIPE_BUF` bytes: the caller copies all of it from the
//! program first and puts it in with one `write`, which waits for the
//! room for all of it. A larger write goes in pieces of a page, which
//! another writer's may come between. A write that may not wait puts in
//! what fits (a short one, all of it or nothing): `poll` says a pipe can be written while it has any room,
//! and a pipe of one page cannot promise room for `PIPE_BUF` bytes
//! whenever it says so, as Linux's of sixteen does.
//!
//! One spinlock per pipe (rank `condition`) protects the buffer, the two
//! counts and the two queues of requests. Bytes never go between the
//! buffer and a program with the lock held: the callers copy through a
//! buffer of their own, because touching a program's memory can fault
//! and sleep; a request's buffer is that one.

const std = @import("std");
const heap = @import("heap.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const io = @import("io.zig");
const readiness = @import("readiness.zig");

/// Bytes a pipe holds, and the most a write puts in as one piece.
pub const SIZE = 4096;

/// Which end of a pipe.
pub const End = enum { read, write };

/// A pipe: its buffer, its two ends' counts, and who waits on it.
pub const Pipe = struct {
    lock: SpinLock = .{ .rank = .condition },
    buf: [SIZE]u8 = undefined,
    /// Index of the oldest byte, and how many there are.
    head: usize = 0,
    len: usize = 0,
    /// Open files for each end. The pipe goes when both are zero.
    readers: u32 = 1,
    writers: u32 = 1,
    /// Readers waiting for bytes or for the last writer to go.
    read_requests: io.Queue = .{},
    /// Writers waiting for room or for the last reader to go.
    write_requests: io.Queue = .{},
    /// For edge-triggered `epoll`: move on with each edge for the reading
    /// end (bytes written, the last writer gone or a new one) and for the
    /// writing end (bytes read, the last reader gone or a new one). A
    /// read is no new edge for a reader, as on Linux.
    in_version: u64 = 0,
    out_version: u64 = 0,
    /// Who waits for it in `poll` and the rest (`readiness.zig`).
    source: readiness.Source = .{},
    /// The FIFO this is the pipe of (`fifo.zig`), 0 for a plain pipe.
    /// Set before anyone else can see the pipe.
    fifo_id: u64 = 0,
};

/// The pipe's state may have changed, for its reading end, its writing
/// end or both: tell its pollers. With the lock.
fn moved(p: *Pipe, for_end: ?End) void {
    if (for_end != .write) p.in_version +%= 1;
    if (for_end != .read) p.out_version +%= 1;
    p.source.changed();
}

/// Free the pipe once nobody waits on it either (`readiness.retire`).
fn free(s: *readiness.Source) void {
    const p: *Pipe = @fieldParentPtr("source", s);
    heap.allocator.destroy(p);
}

/// The edges so far of each end, for `epoll`.
pub fn versions(p: *Pipe) struct { in: u64, out: u64 } {
    const held = p.lock.acquire();
    defer p.lock.release(held);
    return .{ .in = p.in_version, .out = p.out_version };
}

/// What a read of a pipe gives.
pub const ReadResult = union(enum) {
    /// Bytes read; 0 is end of file (no writer left and nothing buffered).
    bytes: usize,
    /// Empty, a writer exists, and the caller would not wait.
    again,
    /// The calling thread's process is ending.
    killed,
};

/// What a write to a pipe gives.
pub const WriteResult = union(enum) {
    bytes: usize,
    /// Full, and the caller would not wait.
    again,
    /// No reader is left.
    broken,
    killed,
};

/// A new pipe with one open file for each end.
pub fn create() error{OutOfMemory}!*Pipe {
    const p = try heap.allocator.create(Pipe);
    p.* = .{};
    return p;
}

/// A pipe with no end open yet, for a FIFO (`fifo.zig`), which opens
/// them one by one.
pub fn createEmpty() error{OutOfMemory}!*Pipe {
    const p = try heap.allocator.create(Pipe);
    p.* = .{ .readers = 0, .writers = 0 };
    return p;
}

/// Free a pipe nobody can reach (no end open): `createEmpty`'s, unused or
/// with its last end closed by `closeEndKeep`.
pub fn destroyUnused(p: *Pipe) void {
    p.source.retire(free);
}

/// What waits for `p` in `poll` hooks to.
pub fn sourceOf(p: *Pipe) *readiness.Source {
    return &p.source;
}

/// Mark `p` as the pipe of the FIFO `id` (`fifo.zig`).
pub fn setFifo(p: *Pipe, id: u64) void {
    p.fifo_id = id;
}

/// One more open file for `end` (a FIFO opened again).
pub fn openEnd(p: *Pipe, end: End) void {
    const held = p.lock.acquire();
    defer p.lock.release(held);
    switch (end) {
        .read => p.readers += 1,
        .write => p.writers += 1,
    }
    moved(p, if (end == .read) .write else .read); // for the other end: a reader or writer more
}

/// How many open files each end has.
pub fn ends(p: *Pipe) struct { readers: u32, writers: u32 } {
    const held = p.lock.acquire();
    defer p.lock.release(held);
    return .{ .readers = p.readers, .writers = p.writers };
}

/// `closeEnd` without freeing: true if that was the last end, and the
/// caller frees the pipe (`destroyUnused`). For a FIFO's pipe, which its
/// table frees under its own lock.
pub fn closeEndKeep(p: *Pipe, end: End) bool {
    const held = p.lock.acquire();
    defer p.lock.release(held);
    switch (end) {
        .read => {
            p.readers -= 1;
            if (p.readers == 0) _ = p.write_requests.endAll(BROKEN);
        },
        .write => {
            p.writers -= 1;
            if (p.writers == 0) _ = p.read_requests.endAll(0);
        },
    }
    moved(p, if (end == .read) .write else .read);
    return p.readers == 0 and p.writers == 0;
}

/// An open file for `end` was closed for the last time.
pub fn closeEnd(p: *Pipe, end: End) void {
    // A FIFO's pipe goes through its table, which others open it from.
    if (p.fifo_id != 0) return @import("fifo.zig").closeEnd(p, p.fifo_id, end);
    const gone = blk: {
        const held = p.lock.acquire();
        defer p.lock.release(held);
        switch (end) {
            .read => {
                p.readers -= 1;
                if (p.readers == 0) _ = p.write_requests.endAll(BROKEN);
            },
            .write => {
                p.writers -= 1;
                if (p.writers == 0) _ = p.read_requests.endAll(0);
            },
        }
        moved(p, if (end == .read) .write else .read);
        break :blk p.readers == 0 and p.writers == 0;
    };
    // Nobody can reach it any more: both ends' last references are gone.
    if (gone) p.source.retire(free);
}

/// Take up to `dst.len` bytes out. Waits while the pipe is empty and has
/// a writer, unless `nonblock`: a request to read, ended by the next
/// write with its bytes (or by the last writer's close with none).
pub fn read(p: *Pipe, dst: []u8, nonblock: bool) ReadResult {
    if (dst.len == 0) return .{ .bytes = 0 };
    const held = p.lock.acquire();
    defer p.lock.release(held);
    if (p.len != 0) {
        const n = take(p, dst);
        settle(p, .{ .read = true });
        return .{ .bytes = n };
    }
    if (p.writers == 0) return .{ .bytes = 0 };
    if (nonblock) return .again;
    var w = io.Waiter.transfer(0, dst, &.{});
    if (!w.waitEnded(&p.read_requests, &p.lock, .signal)) return .killed;
    return .{ .bytes = w.req.result };
}

/// Put the first `SIZE` bytes of `src` in (all of it if it is shorter)
/// as one piece, waiting for the room for all of them. `nonblock` never
/// waits: with `whole` it puts in all of them or nothing (`again`), for
/// a caller in the kernel whose piece must not be split; without, as
/// many as fit (`again` only when there is no room at all), as a
/// program's write does. A write that waits is a request, ended by the reads
/// that make the room for it (with its bytes put in) or by the last
/// reader's close (broken).
pub fn write(p: *Pipe, src: []const u8, nonblock: bool, whole: bool) WriteResult {
    if (src.len == 0) return .{ .bytes = 0 };
    const need = @min(src.len, SIZE);
    const held = p.lock.acquire();
    defer p.lock.release(held);
    if (p.readers == 0) return .broken;
    if (SIZE - p.len >= need) {
        put(p, src[0..need]);
        settle(p, .{ .wrote = true });
        return .{ .bytes = need };
    }
    if (nonblock) {
        if (whole or p.len == SIZE) return .again;
        const room = SIZE - p.len;
        put(p, src[0..room]);
        settle(p, .{ .wrote = true });
        return .{ .bytes = room };
    }
    var w = io.Waiter.transfer(0, &.{}, src[0..need]);
    if (!w.waitEnded(&p.write_requests, &p.lock, .signal)) return .killed;
    if (w.req.result == BROKEN) return .broken;
    return .{ .bytes = w.req.result };
}

/// What a write request ends with when no reader is left.
const BROKEN = std.math.maxInt(u64);

/// Copy the oldest bytes into `dst`, as many as fit: how many.
fn take(p: *Pipe, dst: []u8) usize {
    const n = @min(dst.len, p.len);
    const first = @min(n, SIZE - p.head);
    @memcpy(dst[0..first], p.buf[p.head..][0..first]);
    @memcpy(dst[first..n], p.buf[0 .. n - first]);
    p.head = (p.head + n) % SIZE;
    p.len -= n;
    return n;
}

/// Append `src`, which fits.
fn put(p: *Pipe, src: []const u8) void {
    const tail = (p.head + p.len) % SIZE;
    const first = @min(src.len, SIZE - tail);
    @memcpy(p.buf[tail..][0..first], src[0..first]);
    @memcpy(p.buf[0 .. src.len - first], src[first..]);
    p.len += src.len;
}

/// After a read or a write: the requests waiting that can end now do,
/// writers' put in while they fit (in order, each whole), readers' given
/// what there is, until neither can; then the pollers are told of what
/// moved. With the lock.
fn settle(p: *Pipe, first: struct { read: bool = false, wrote: bool = false }) void {
    var read_any = first.read;
    var wrote_any = first.wrote;
    while (true) {
        var moved_now = false;
        var it = p.write_requests.first();
        while (it) |r| {
            const next = r.next;
            if (SIZE - p.len >= r.data.len) {
                put(p, r.data);
                p.write_requests.end(r, r.data.len);
                wrote_any = true;
                moved_now = true;
            }
            it = next;
        }
        while (p.len != 0) {
            const r = p.read_requests.first() orelse break;
            p.read_requests.end(r, take(p, r.buf));
            read_any = true;
            moved_now = true;
        }
        if (!moved_now) break;
    }
    // Written: an edge for the reading end; read: room, for the writing end.
    if (read_any or wrote_any) moved(p, if (read_any and wrote_any) null else if (wrote_any) .read else .write);
}

/// What `state` reports.
pub const State = struct { readable: bool, writable: bool, hung_up: bool, broken: bool };

/// What `poll` reports: bytes to read, room to write, no writer, no reader.
pub fn state(p: *Pipe) State {
    const held = p.lock.acquire();
    defer p.lock.release(held);
    return .{
        .readable = p.len != 0,
        .writable = p.len < SIZE,
        .hung_up = p.writers == 0,
        .broken = p.readers == 0,
    };
}

/// The bytes a read would find now (`FIONREAD`, which Linux answers for
/// either end).
pub fn available(p: *Pipe) usize {
    const held = p.lock.acquire();
    defer p.lock.release(held);
    return p.len;
}

/// Threads asleep in `read` or `write`, for tests.
pub fn waiting(p: *Pipe) usize {
    const held = p.lock.acquire();
    defer p.lock.release(held);
    return p.read_requests.count() + p.write_requests.count();
}
