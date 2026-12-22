//! Which paths are mount points, said from one cache line.
//!
//! A path walk asks of every name it comes to whether a filesystem is
//! mounted at the path so far (`vfs.mountAt`), and nearly every answer is
//! no. The mount table's slots are a cache line each, so asking them
//! costs as many lines as the table has slots. Here the question is
//! answered from one line that only `mount` and `unmount` write
//! (`Index.line`), whatever the table's size:
//!
//! - a **filter** of 256 bits (128 for a table of more than 24 slots,
//!   whose tags take the room): a mount point sets the bit its path's key
//!   says (`Key.bit`). A path whose bit is clear is no mount point, and
//!   that is all a walk reads for it: one word.
//! - a **tag** for each slot, a byte (`Key.tag`, never 0; 0: the slot has
//!   no mount): a path whose bit is set is compared with all the tags at
//!   once (eight to a word), and only a slot whose tag is the path's is
//!   looked at itself.
//! - the **live** slots, a bit each, for those that go over the table
//!   (the mount a path is in, `unmount`): the empty slots are not read.
//!
//! All three may say more than there is (two paths with one key, a mount
//! that is going), never less: a slot the line points to is still looked
//! at by its own rules (`vfs.sees`), and a slot that holds a mount is
//! always pointed to. For that, `add` is called before the slot is shown
//! as holding its mount, and `remove` after it stopped being shown and
//! before it is given out again; the two write the line one at a time
//! (`Index.busy`), and readers take no lock: each word is read whole, and
//! any word is right with any other from just before or after a change.
//!
//! No kernel dependencies: tested on the host
//! (`tests/host/mountpoints_test.zig`).

const std = @import("std");

/// What a path is known by in an `Index`: 16 bits of a hash of its length
/// and its last bytes.
pub const Key = struct {
    /// Its bit in the filter.
    bit: u8,
    /// Its slot's tag: never 0.
    tag: u8,
};

/// The key of `path`: of its length and its last eight bytes (all of a
/// shorter one), which is where paths that share their directories
/// differ. A few loads from the path, which the walk has just read, and
/// one multiplication.
pub fn keyOf(path: []const u8) Key {
    const n = path.len;
    const a: u64 = if (n >= 8)
        std.mem.readInt(u64, path[n - 8 ..][0..8], .little)
    else if (n >= 4)
        @as(u64, std.mem.readInt(u32, path[0..4], .little)) | @as(u64, std.mem.readInt(u32, path[n - 4 ..][0..4], .little)) << 32
    else if (n != 0)
        @as(u64, path[0]) << 16 | @as(u64, path[n >> 1]) << 8 | path[n - 1]
    else
        0;
    // Both halves of the whole product, one over the other: each bit of
    // the key is made of every byte read and the length (the last bytes
    // of a path, where names differ, are the highest of `a`, and would
    // reach only the highest bits of a product's low half).
    const product = @as(u128, a ^ 0x2545F4914F6CDD1D) * (@as(u64, n) ^ 0xD6E8FEB86659FD93);
    const h = @as(u64, @truncate(product)) ^ @as(u64, @truncate(product >> 64));
    const tag: u8 = @truncate(h >> 8);
    return .{ .bit = @truncate(h), .tag = tag + @intFromBool(tag == 0) };
}

const ONES: u64 = 0x0101010101010101;
const LOW7: u64 = 0x7f7f7f7f7f7f7f7f;

/// The bytes of `word` that are `tag`: bit 7 of each such byte set, and
/// nothing else (no branch, no loop).
pub fn sameBytes(word: u64, tag: u8) u64 {
    const x = word ^ (ONES * tag);
    return ~(((x & LOW7) + LOW7) | x | LOW7);
}

/// The mount points of a table of `slots` slots (32 at most).
pub fn Index(comptime slots: usize) type {
    return struct {
        const Self = @This();
        const WORDS = (slots + 7) / 8;
        /// The filter's words: four, or two where the tags take more
        /// than three (a table of more than 24 slots).
        const FILTER = if (WORDS <= 3) 4 else 2;
        const FILTER_MASK: u8 = FILTER * 64 - 1;

        /// What walks read: a cache line, written only when a mount
        /// comes or goes.
        line: Line align(64) = .{},
        /// One writer at a time (`add`, `remove`). Spun for: whoever has
        /// it stays on its CPU until it lets go (`quiet`).
        busy: std.atomic.Value(bool) = .init(false),
        /// Around each write: nothing puts the caller aside between
        /// `quiet` and `wake`, which is given what `quiet` returned (the
        /// kernel's: interrupts off, and back as they were), so that no
        /// writer waits for one that is not running (for ever, if it
        /// waits with interrupts off on the same CPU). Null: tests.
        quiet: ?*const fn () u64 = null,
        wake: ?*const fn (token: u64) void = null,
        /// What `quiet` returned to whoever has `busy`.
        token: u64 = 0,
        /// Each slot's bit in the filter, for the writers: what the
        /// filter is made of again when a mount goes.
        bits: [slots]u8 = @splat(0),

        const Line = struct {
            filter: [FILTER]std.atomic.Value(u64) = @splat(.init(0)),
            tags: [WORDS]std.atomic.Value(u64) = @splat(.init(0)),
            live: std.atomic.Value(u32) = .init(0),
        };

        comptime {
            std.debug.assert(slots <= 32); // a bit each in `live`
            std.debug.assert(@sizeOf(Line) <= 64);
        }

        /// False: no mount has the key (its path is no mount point).
        /// True: one may have; `next` says which slots to look at.
        pub inline fn mayHold(ix: *const Self, key: Key) bool {
            const b = key.bit & FILTER_MASK;
            return ix.line.filter[b >> 6].load(.acquire) >> @as(u6, @truncate(b)) & 1 != 0;
        }

        /// The first slot at or after `from` whose mount has the key's
        /// tag; null: none.
        pub fn next(ix: *const Self, key: Key, from: usize) ?usize {
            var w = from / 8;
            if (w >= WORDS) return null;
            // In the first word, only the bytes from `from` on.
            var same = sameBytes(ix.line.tags[w].load(.acquire), key.tag) & (~@as(u64, 0) << @intCast(from % 8 * 8));
            while (true) {
                if (same != 0) return w * 8 + @ctz(same) / 8;
                w += 1;
                if (w == WORDS) return null;
                same = sameBytes(ix.line.tags[w].load(.acquire), key.tag);
            }
        }

        /// The slots that may hold a mount, a bit each.
        pub inline fn live(ix: *const Self) u32 {
            return ix.line.live.load(.acquire);
        }

        fn lock(ix: *Self) void {
            const token = if (ix.quiet) |f| f() else 0;
            while (ix.busy.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
            ix.token = token;
        }

        fn unlock(ix: *Self) void {
            const token = ix.token;
            ix.busy.store(false, .release);
            if (ix.wake) |f| f(token);
        }

        /// The slot `i` is getting a mount with the key `key`: before the
        /// slot is shown to hold it. Sequentially consistent, as the
        /// slot's own state is: a walk that begins after the mount is
        /// shown finds it here.
        pub fn add(ix: *Self, i: usize, key: Key) void {
            ix.lock();
            defer ix.unlock();
            const b = key.bit & FILTER_MASK;
            ix.bits[i] = b;
            _ = ix.line.tags[i / 8].fetchOr(@as(u64, key.tag) << @intCast(i % 8 * 8), .seq_cst);
            _ = ix.line.filter[b >> 6].fetchOr(@as(u64, 1) << @as(u6, @truncate(b)), .seq_cst);
            _ = ix.line.live.fetchOr(@as(u32, 1) << @intCast(i), .seq_cst);
        }

        /// The mount in the slot `i` has gone: after the slot stopped
        /// being shown to hold it, before it is given to another. The
        /// filter is made again of the mounts left (a bit may be more
        /// than one mount's).
        pub fn remove(ix: *Self, i: usize) void {
            ix.lock();
            defer ix.unlock();
            _ = ix.line.live.fetchAnd(~(@as(u32, 1) << @intCast(i)), .seq_cst);
            _ = ix.line.tags[i / 8].fetchAnd(~(@as(u64, 0xff) << @intCast(i % 8 * 8)), .seq_cst);
            var filter: [FILTER]u64 = @splat(0);
            for (ix.bits, 0..) |bit, k| {
                const tag: u8 = @truncate(ix.line.tags[k / 8].load(.monotonic) >> @intCast(k % 8 * 8));
                if (tag != 0) filter[bit >> 6] |= @as(u64, 1) << @as(u6, @truncate(bit));
            }
            for (&ix.line.filter, filter) |*word, new| word.store(new, .seq_cst);
        }
    };
}
