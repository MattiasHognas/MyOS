//! The requests of a disk whose driver is a process (`pcblock.zig`), as
//! the kernel keeps them: a slot for each request it may have at once,
//! the tag the driver is told for it, and the order they wait in. No
//! kernel dependencies: tested on the host
//! (`tests/host/pcblock_core_test.zig`). Not locked: its owner is.
//!
//! A slot is `free`; `held` by whoever is making a request in it;
//! `waiting` in the queue of requests not yet given to the driver; `sent`
//! once it is in the submission ring, the driver's until it ends it;
//! `ending` from the driver's end until its owner has ended it, and then
//! free again with its generation one higher, so a tag of a request that
//! has ended names nothing.
//!
//! The queue is first come, first served. When the driver ends without
//! ending what it had (`requeue`), those requests go back to the head of
//! the queue in the order they were first queued, before any that came
//! after them, so its next run gets them again as they were.

const std = @import("std");

/// Requests the kernel may have at once: the submission ring's entries.
pub const SLOTS = 256;
/// No slot.
pub const NONE: u16 = 0xFFFF;

pub const State = enum(u8) { free, held, waiting, sent, ending };

/// Why an end the driver put in names no request it has.
pub const Bad = error{
    /// A slot there is not.
    NoSuchSlot,
    /// The slot's request is not the driver's (free, waiting, or ended).
    NotSent,
    /// The slot was used again since: an end of an earlier request.
    Stale,
};

pub const Tags = struct {
    state: [SLOTS]State = @splat(.free),
    generation: [SLOTS]u16 = @splat(0),
    /// When each was queued first, as a count: the order of the queue.
    seq: [SLOTS]u64 = @splat(0),
    /// The free list's and the queue's links.
    next: [SLOTS]u16 = @splat(NONE),
    free_head: u16 = NONE,
    head: u16 = NONE,
    tail: u16 = NONE,
    next_seq: u64 = 0,
    free_count: u32 = 0,
    waiting_count: u32 = 0,
    sent_count: u32 = 0,

    pub fn init(t: *Tags) void {
        t.* = .{};
        var i: usize = SLOTS;
        while (i > 0) {
            i -= 1;
            t.next[i] = t.free_head;
            t.free_head = @intCast(i);
        }
        t.free_count = SLOTS;
    }

    /// A free slot, `held` by the caller; null when none is.
    pub fn take(t: *Tags) ?u16 {
        const i = t.free_head;
        if (i == NONE) return null;
        t.free_head = t.next[i];
        t.next[i] = NONE;
        t.state[i] = .held;
        t.free_count -= 1;
        return i;
    }

    /// A held or ending slot free again, its generation the next.
    pub fn put(t: *Tags, i: u16) void {
        std.debug.assert(t.state[i] == .held or t.state[i] == .ending);
        t.state[i] = .free;
        t.generation[i] +%= 1;
        t.next[i] = t.free_head;
        t.free_head = i;
        t.free_count += 1;
    }

    /// A held slot's request queued, last.
    pub fn enqueue(t: *Tags, i: u16) void {
        std.debug.assert(t.state[i] == .held);
        t.seq[i] = t.next_seq;
        t.next_seq += 1;
        t.state[i] = .waiting;
        t.next[i] = NONE;
        if (t.tail == NONE) t.head = i else t.next[t.tail] = i;
        t.tail = i;
        t.waiting_count += 1;
    }

    /// The request first in the queue, taken out of it and `sent`; null
    /// when none waits.
    pub fn send(t: *Tags) ?u16 {
        const i = t.head;
        if (i == NONE) return null;
        t.head = t.next[i];
        if (t.head == NONE) t.tail = NONE;
        t.next[i] = NONE;
        t.state[i] = .sent;
        t.waiting_count -= 1;
        t.sent_count += 1;
        return i;
    }

    /// A request `send` gave that could not be put in the ring after all,
    /// first in the queue again.
    pub fn unsend(t: *Tags, i: u16) void {
        std.debug.assert(t.state[i] == .sent);
        t.state[i] = .waiting;
        t.next[i] = t.head;
        t.head = i;
        if (t.tail == NONE) t.tail = i;
        t.sent_count -= 1;
        t.waiting_count += 1;
    }

    /// The tag the driver is told for slot `i`.
    pub fn tag(t: *const Tags, i: u16) u32 {
        return @as(u32, t.generation[i]) << 16 | i;
    }

    /// The slot of the request the driver ended with `tag`, now `ending`;
    /// an error, and nothing changed, if the tag is of no request the
    /// driver has.
    pub fn end(t: *Tags, tag_value: u32) Bad!u16 {
        const i: u16 = @truncate(tag_value);
        if (i >= SLOTS) return error.NoSuchSlot;
        if (t.generation[i] != @as(u16, @truncate(tag_value >> 16))) return error.Stale;
        if (t.state[i] != .sent) return error.NotSent;
        t.state[i] = .ending;
        t.sent_count -= 1;
        return i;
    }

    /// Every request the driver had and did not end, back at the head of
    /// the queue in the order they were queued, before those waiting; the
    /// slots in `out` (room for `SLOTS`), in that order. How many.
    pub fn requeue(t: *Tags, out: []u16) usize {
        var n: usize = 0;
        for (0..SLOTS) |k| {
            if (t.state[k] != .sent) continue;
            // In order of `seq`, by insertion: at most `SLOTS`, rarely.
            var at = n;
            while (at > 0 and t.seq[out[at - 1]] > t.seq[k]) : (at -= 1) out[at] = out[at - 1];
            out[at] = @intCast(k);
            n += 1;
        }
        var k = n;
        while (k > 0) {
            k -= 1;
            const i = out[k];
            t.state[i] = .waiting;
            t.next[i] = t.head;
            t.head = i;
            if (t.tail == NONE) t.tail = i;
        }
        t.sent_count -= @intCast(n);
        t.waiting_count += @intCast(n);
        return n;
    }

    /// A waiting request taken out of the queue, `held` by the caller
    /// (to end it without the driver). False if it is not waiting.
    pub fn unqueue(t: *Tags, i: u16) bool {
        if (t.state[i] != .waiting) return false;
        var prev: u16 = NONE;
        var at = t.head;
        while (at != NONE and at != i) {
            prev = at;
            at = t.next[at];
        }
        if (at == NONE) return false;
        if (prev == NONE) t.head = t.next[i] else t.next[prev] = t.next[i];
        if (t.tail == i) t.tail = prev;
        t.next[i] = NONE;
        t.state[i] = .held;
        t.waiting_count -= 1;
        return true;
    }
};

/// The block layer's error code (`block/device.zig`'s `codeOf`) of a
/// status the driver put in: those of `pcidev_uapi` as they are, any
/// other an I/O error.
pub fn codeOfStatus(status: u16) u16 {
    return switch (status) {
        0, 1, 3, 4, 5 => status,
        else => 3,
    };
}

/// Whether `status` is one a driver may put in.
pub fn statusKnown(status: u16) bool {
    return switch (status) {
        0, 1, 3, 4, 5 => true,
        else => false,
    };
}

/// The pieces a request of `count` blocks of `block_size` bytes is cut
/// into for a driver whose requests have at most `max_blocks` blocks
/// and `max_pages` pages: the blocks of each but the last (whole pages
/// when the blocks are smaller than a page).
pub fn pieceBlocks(block_size: u32, max_blocks: u32, max_pages: u32) u32 {
    const by_pages: u64 = @as(u64, max_pages) * 4096 / block_size;
    const n: u32 = @intCast(@min(@as(u64, max_blocks), by_pages));
    if (block_size >= 4096) return @max(n, 1);
    const per: u32 = 4096 / block_size;
    return @max(n / per, 1) * per;
}
