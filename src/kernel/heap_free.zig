//! The kernel heap's list of free chunks, and the poisoning of what is in
//! them: sorted by address, merged with their neighbours when freed, cut
//! first-fit. `heap.zig` keeps the list under its lock, grows the heap and
//! serves the size classes; this has no kernel dependencies and is tested
//! on the host (`tests/host/heap_free_test.zig`).
//!
//! **Poison.** With poisoning on, a freed block up to `POISON_ALL_MAX`
//! bytes is filled with `POISON` all through, and a larger one only for
//! `POISON_EDGE` bytes at each end: so a free and an allocation cost at
//! most a fixed amount whatever the size. The interior of such a large
//! block is raw, not known to be poison. A chunk keeps where its raw bytes
//! are (`rawOf`), as one range: what is cut from it is checked everywhere
//! outside that range (all of a block up to `POISON_ALL_MAX` bytes, the
//! ends of a larger one), so a small block freed beside a large one and
//! merged with it is still checked all through when it is handed out
//! again. Two raw ranges come into one chunk only where nothing but the
//! poisoned ends of two large blocks lies between them (`JOIN_GAP`);
//! chunks whose raw ranges have more between them stay side by side,
//! unmerged, and are joined when one of them is cut and its rest given
//! back.

const std = @import("std");

/// Granularity of every chunk and block, and the largest alignment.
pub const MIN = 16;
/// The byte free heap memory is filled with.
pub const POISON: u8 = 0xDD;
/// A freed block up to this size is poisoned all through, and checked all
/// through when it is handed out again: Linux's limit for what its slab
/// caches serve (and SLUB poisons), two pages.
pub const POISON_ALL_MAX: usize = 2 * 4096;
/// The bytes poisoned at each end of a larger freed block.
pub const POISON_EDGE: usize = 256;
/// The most poisoned bytes between two raw ranges that still go into one
/// chunk: the ends of two large blocks freed side by side.
pub const JOIN_GAP: usize = 2 * POISON_EDGE;

/// What `FreeList.insert` does with the bytes of the range it is given.
pub const Fill = enum {
    /// Poison them: all of them up to `POISON_ALL_MAX` bytes, the ends of
    /// a larger range (whose interior is then raw).
    freed,
    /// Poison them all, whatever the size: memory new to the heap, and
    /// whole slabs.
    all,
    /// They are poison already.
    poisoned,
};

/// Bytes `[lo, hi)`, by address.
pub const Range = struct {
    lo: usize,
    hi: usize,

    fn len(r: Range) usize {
        return r.hi - r.lo;
    }
};

/// Header of a free chunk, stored inside the free memory itself. `size`
/// holds the chunk's bytes in its low 32 bits; with poisoning on, its
/// lowest bit (sizes are multiples of 16) is `RAW` (the chunk has raw
/// bytes), and its high 32 bits are where they begin, from the chunk's
/// start. Where they end is kept in their first word: raw bytes are not
/// checked, so the word costs nothing. Read with `bytes` and `rawOf`.
pub const Chunk = struct {
    size: usize,
    next: ?*Chunk,

    pub fn bytes(c: *const Chunk) usize {
        return c.size & SIZE_MASK;
    }
};

/// The bytes of a chunk's header: never checked, as they are not poison.
pub const HEADER = @sizeOf(Chunk);
const SIZE_MASK: usize = 0xFFFF_FFFF & ~@as(usize, MIN - 1);
const RAW: usize = 1;

/// `r` cut to `[lo, hi)`, or null if nothing of it is there.
pub fn clip(r: ?Range, lo: usize, hi: usize) ?Range {
    const x = r orelse return null;
    const out: Range = .{ .lo = @max(x.lo, lo), .hi = @min(x.hi, hi) };
    return if (out.lo < out.hi) out else null;
}

/// Whether two chunks side by side, `a` before `b`, with the raw ranges
/// given, can go into one: unless both have raw bytes with more than
/// `JOIN_GAP` poisoned bytes between them, which a range covering both
/// would leave unchecked.
pub fn joinable(a: ?Range, b: ?Range) bool {
    const x = a orelse return true;
    const y = b orelse return true;
    return y.lo - x.hi <= JOIN_GAP;
}

/// The raw range of two chunks made one (`joinable`).
pub fn joined(a: ?Range, b: ?Range) ?Range {
    const x = a orelse return b;
    const y = b orelse return a;
    return .{ .lo = @min(x.lo, y.lo), .hi = @max(x.hi, y.hi) };
}

/// A free list, poisoned or not. `Hooks` has `written(addr, byte, offset,
/// size)`, called when a check finds a byte of the block of `size` at
/// `addr - offset` that is not poison (the kernel panics);
/// `counted(bytes)`, told of every byte poisoned or checked (what
/// poisoning costs, for the tests that keep it bounded); and
/// `overlaps(addr, size, before_end, after)` to check a range given back
/// against the free chunks around it, called where `Hooks.check_ranges`.
pub fn FreeList(comptime poison: bool, comptime Hooks: type) type {
    return struct {
        const Self = @This();

        /// Sorted by address.
        head: ?*Chunk = null,

        /// The raw bytes of `c`, if it has any.
        pub fn rawOf(c: *const Chunk) ?Range {
            if (!poison or c.size & RAW == 0) return null;
            const lo = @intFromPtr(c) + (c.size >> 32);
            return .{ .lo = lo, .hi = @as(*const usize, @ptrFromInt(lo)).* };
        }

        /// Write the header of a chunk of `size` at `at`, with its raw
        /// bytes `raw` (within it, after its header).
        fn put(at: usize, size: usize, raw: ?Range, next: ?*Chunk) *Chunk {
            const c: *Chunk = @ptrFromInt(at);
            var word = size;
            if (poison) {
                if (raw) |r| {
                    word |= RAW | (r.lo - at) << 32;
                    @as(*usize, @ptrFromInt(r.lo)).* = r.hi;
                }
            }
            c.* = .{ .size = word, .next = next };
            return c;
        }

        /// Fill `len` bytes at `addr` with the poison byte.
        pub fn poisonRange(_: *Self, addr: usize, len: usize) void {
            Hooks.counted(len);
            @memset(@as([*]u8, @ptrFromInt(addr))[0..len], POISON);
        }

        /// Check that the bytes `from` to `to` of the block of `size` at
        /// `addr` hold the poison byte. If not, something wrote to the
        /// memory after it was freed: `Hooks.written` names the first byte.
        pub fn checkIn(_: *Self, addr: usize, size: usize, from: usize, to: usize) void {
            if (!poison or to <= from) return;
            Hooks.counted(to - from);
            const b = @as([*]const u8, @ptrFromInt(addr))[0..size];
            for (b[from..to], from..) |byte, i| {
                if (byte != POISON) return Hooks.written(addr + i, byte, i, size);
            }
        }

        /// `checkIn` of all of a block after the word a free list of
        /// blocks keeps in it (a slab's, or a chunk's header).
        pub fn checkPoison(self: *Self, addr: usize, size: usize) void {
            self.checkIn(addr, size, HEADER, size);
        }

        /// The check of a block `[start, start + n)` about to be handed
        /// out from the chunk at `at` with raw bytes `raw`: all of it up to
        /// `POISON_ALL_MAX` bytes, `POISON_EDGE` bytes at each end of a
        /// larger one; never the chunk's header or its raw bytes.
        fn checkTaken(self: *Self, at: usize, raw: ?Range, start: usize, n: usize) void {
            if (!poison) return;
            if (n <= POISON_ALL_MAX) return self.checkWindow(at, raw, start, n, start, start + n);
            self.checkWindow(at, raw, start, n, start, start + POISON_EDGE);
            self.checkWindow(at, raw, start, n, start + n - POISON_EDGE, start + n);
        }

        fn checkWindow(self: *Self, at: usize, raw: ?Range, start: usize, n: usize, from: usize, to: usize) void {
            const lo = @max(from, at + HEADER);
            if (lo >= to) return;
            if (raw) |r| {
                self.checkIn(start, n, lo - start, @max(lo, @min(to, r.lo)) - start);
                self.checkIn(start, n, @min(to, @max(lo, r.hi)) - start, to - start);
            } else self.checkIn(start, n, lo - start, to - start);
        }

        /// Return `size` bytes at `addr` to the list, keeping it sorted by
        /// address and merging with adjacent free chunks where their raw
        /// bytes allow (`joinable`). The range must not overlap any free
        /// chunk. With poisoning on, everything in a free chunk after its
        /// header holds the poison byte, except its raw bytes: `fill` says
        /// how the range comes to (see `Fill`), and the headers that
        /// disappear when chunks merge are filled here.
        pub fn insert(self: *Self, addr: usize, size: usize, fill: Fill) void {
            var raw: ?Range = null;
            if (poison) switch (fill) {
                .all => self.poisonRange(addr, size),
                .freed => if (size <= POISON_ALL_MAX) self.poisonRange(addr, size) else {
                    self.poisonRange(addr, POISON_EDGE);
                    self.poisonRange(addr + size - POISON_EDGE, POISON_EDGE);
                    raw = .{ .lo = addr + POISON_EDGE, .hi = addr + size - POISON_EDGE };
                },
                .poisoned => {},
            };
            self.insertRaw(addr, size, raw);
        }

        /// `insert` of a range whose bytes are poison except `raw`.
        ///
        /// (Where it goes is found, and the range checked, by a function
        /// that has returned before the chunks are merged: every large
        /// block is taken through here, on top of deep paths.)
        fn insertRaw(self: *Self, addr: usize, size: usize, raw_in: ?Range) void {
            var prev: ?*Chunk = null;
            var cur: ?*Chunk = null;
            self.placeOf(addr, size, &prev, &cur);
            self.insertBetween(addr, size, raw_in, prev, cur);
        }

        /// For `insertRaw`: the free chunks before and after `addr`, which
        /// the range may not overlap (`Hooks.overlaps`).
        fn placeOf(self: *Self, addr: usize, size: usize, prev_out: *?*Chunk, cur_out: *?*Chunk) void {
            var prev: ?*Chunk = null;
            var cur = self.head;
            while (cur) |c| : (cur = c.next) {
                if (@intFromPtr(c) > addr) break;
                prev = c;
            }
            if (Hooks.check_ranges) Hooks.overlaps(addr, size, if (prev) |p| @intFromPtr(p) + p.bytes() else 0, if (cur) |c| @intFromPtr(c) else std.math.maxInt(usize));
            prev_out.* = prev;
            cur_out.* = cur;
        }

        /// For `insertRaw`: the range put between `prev` and `cur`, merged
        /// with them where it can be.
        fn insertBetween(self: *Self, addr: usize, size: usize, raw_in: ?Range, prev: ?*Chunk, cur: ?*Chunk) void {
            // Its raw bytes begin after its header: the header's are not
            // checked anyway, and the first raw word keeps where they end.
            var piece: Piece = .{ .at = addr, .bytes = size, .raw = clip(raw_in, addr + HEADER, addr + size), .next = cur };
            if (cur) |c| self.mergeNext(&piece, c);
            if (prev) |p| return self.putAfter(&piece, p);
            self.head = put(piece.at, piece.bytes, piece.raw, piece.next);
        }

        /// A free range on its way into the list (`insertBetween`): where
        /// it is, its raw bytes, and the chunk after it.
        const Piece = struct { at: usize, bytes: usize, raw: ?Range, next: ?*Chunk };

        /// For `insertBetween`: `piece` merged with `c`, the chunk that
        /// follows it, if they touch and their raw bytes allow.
        fn mergeNext(self: *Self, piece: *Piece, c: *Chunk) void {
            const c_raw = rawOf(c);
            if (piece.at + piece.bytes != @intFromPtr(c) or !joinable(piece.raw, c_raw)) return;
            piece.bytes += c.bytes();
            piece.raw = joined(piece.raw, c_raw);
            piece.next = c.next;
            // Its header is inside the chunk now.
            if (poison) self.poisonRange(@intFromPtr(c), HEADER);
        }

        /// For `insertBetween`: `piece` put after `p`, the chunk before
        /// it, merged with it if they touch and their raw bytes allow.
        fn putAfter(self: *Self, piece: *Piece, p: *Chunk) void {
            const p_raw = rawOf(p);
            if (@intFromPtr(p) + p.bytes() == piece.at and joinable(p_raw, piece.raw)) {
                if (poison) self.poisonRange(piece.at, HEADER);
                _ = put(@intFromPtr(p), piece.bytes + p.bytes(), joined(p_raw, piece.raw), piece.next);
                return;
            }
            p.next = put(piece.at, piece.bytes, piece.raw, piece.next);
        }

        /// Where a block taken (`take`) is, and where the chunk it was cut
        /// from ended.
        pub const Taken = struct { at: usize, end: usize };

        /// Take `n` bytes, aligned to `alignment`, from the first free
        /// chunk with room for them: checked (`checkTaken`), and the parts
        /// of the chunk around them given back, poison still where they
        /// were, not filled again (the rest of the chunk can be most of
        /// the heap). Null if no chunk has room.
        pub fn take(self: *Self, n: usize, alignment: usize) ?Taken {
            var prev: ?*Chunk = null;
            var cur = self.head;
            while (cur) |c| : ({
                prev = c;
                cur = c.next;
            }) {
                const at = @intFromPtr(c);
                const start = std.mem.alignForward(usize, at, alignment);
                if (start + n > at + c.bytes()) continue;
                const raw = rawOf(c);
                self.checkTaken(at, raw, start, n);
                const end = at + c.bytes();
                if (prev) |p| p.next = c.next else self.head = c.next;
                if (start > at) self.insertRaw(at, start - at, clip(raw, at, start));
                if (end > start + n) self.insertRaw(start + n, end - start - n, clip(raw, start + n, end));
                return .{ .at = start, .end = end };
            }
            return null;
        }

        /// For tests: check `[addr, addr + n)`, which is free, as `take`
        /// would check it were it the block taken, without taking it.
        /// False if no free chunk holds it all.
        pub fn checkAt(self: *Self, addr: usize, n: usize) bool {
            var cur = self.head;
            while (cur) |c| : (cur = c.next) {
                const at = @intFromPtr(c);
                if (at > addr) return false;
                if (addr + n > at + c.bytes()) continue;
                self.checkTaken(at, rawOf(c), addr, n);
                return true;
            }
            return false;
        }

        /// The free bytes of the last chunk if it ends at `end`: what a
        /// large block is cut from when nothing lower fits.
        pub fn tailFree(self: *const Self, end: usize) usize {
            var last = self.head orelse return 0;
            while (last.next) |n| last = n;
            return if (@intFromPtr(last) + last.bytes() == end) last.bytes() else 0;
        }
    };
}
