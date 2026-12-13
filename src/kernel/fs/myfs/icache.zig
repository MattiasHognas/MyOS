//! The kernel's cache of myfs's inodes: one for every mounted volume
//! together, sized by the machine's memory (`slotsFor`), kept for the
//! calls that take no lock of a volume's (`stat` of an open file, its
//! size) and for those that do, which then do not walk the tree.
//!
//! A slot for each (volume, inode number) modulo the slots' count, the
//! volume's number spreading volumes apart (a new inode takes the place
//! of the one there): myfs gives numbers out in order and never again, so
//! files of one volume made together (a directory's, a package's) have
//! slots of their own, as many as there are slots. With a count that is
//! odd while the slot is written (Linux's seqlock): a reader copies the
//! slot and takes the copy if the count was even and did not move.
//!
//! What is in a slot is a copy: the inode itself is the tree's, on the
//! disk, and an inode in use (a file open, a directory walked) is held by
//! its number, not by its slot. So a slot taken by another inode loses
//! nothing; the next look for the one that was there reads it from the
//! tree again (`myfsfs.inodeOf`). Its owner keeps the copies no older
//! than the tree (`myfsfs.zig`, "The inode cache"). It depends on `std`
//! and myfs's format only, so that the host tests use it as it is.

const std = @import("std");
const format = @import("format.zig");
const Inode = format.Inode;

const WORDS = (Inode.SIZE + 7) / 8;

pub const Slot = struct {
    seq: std.atomic.Value(u32) = .init(0),
    /// The volume's number in the cache (`Icache.newVolume`); 0: empty.
    vol: std.atomic.Value(u32) = .init(0),
    ino: std.atomic.Value(u64) = .init(0),
    words: [WORDS]std.atomic.Value(u64) = @splat(.init(0)),
};

/// The fewest and the most slots there are: 120 KiB and 7.5 MiB.
pub const FEWEST_SLOTS = 1024;
pub const MOST_SLOTS = 65536;

/// The slots for a machine of `pages` pages of memory, however many
/// volumes are mounted: one for every 16 pages, rounded up to a power of
/// two, from `FEWEST_SLOTS` to `MOST_SLOTS` (16384, 1.875 MiB, with
/// 1 GiB). Linux keeps beyond its inode hash table (512 KiB with 1 GiB)
/// the inodes themselves, about 1.1 KiB each on ext4, for as long as
/// memory is free, and gives them back under pressure: with as many
/// files in use it holds more than this, and these slots are one share
/// for all volumes, not one each.
pub fn slotsFor(pages: usize) usize {
    return std.math.ceilPowerOfTwoAssert(usize, std.math.clamp(pages / 16, FEWEST_SLOTS, MOST_SLOTS));
}

/// A volume in the cache (`Icache.newVolume`).
pub const Vol = struct {
    id: u32 = 0,
    start: u64 = 0,
};

pub const Icache = struct {
    slots: []Slot = &.{},
    /// How far a volume's number times the golden ratio is shifted down
    /// to its start in the slots (`newVolume`): 64 less the slots' count's
    /// power of two.
    shift: u6 = 63,
    /// The next volume's number (`newVolume`).
    next_vol: u32 = 1,

    /// `n` slots, all empty: a power of two, at least 2.
    pub fn init(gpa: std.mem.Allocator, n: usize) error{OutOfMemory}!Icache {
        std.debug.assert(n >= 2 and std.math.isPowerOfTwo(n));
        const slots = try gpa.alloc(Slot, n);
        for (slots) |*s| s.* = .{};
        return .{ .slots = slots, .shift = @intCast(64 - @as(u32, std.math.log2_int(usize, n))) };
    }

    pub fn deinit(c: *Icache, gpa: std.mem.Allocator) void {
        if (c.slots.len != 0) gpa.free(c.slots);
        c.slots = &.{};
    }

    /// A volume mounted now: a number not that of any volume whose slots
    /// are still there (each `forget`s its own when it goes), and where
    /// its inodes start in the slots: the fraction of the table that is
    /// the fraction of its number times the golden ratio (one volume's
    /// start and the next's are some 0.38 to 0.62 of the table apart).
    pub fn newVolume(c: *Icache) Vol {
        const n = c.next_vol;
        c.next_vol +%= 1;
        if (c.next_vol == 0) c.next_vol = 1;
        return .{ .id = n, .start = (@as(u64, n) *% 0x9e37_79b9_7f4a_7c15) >> c.shift };
    }

    /// Inode `ino` of volume `vol`'s slot: the volume's inodes in order
    /// from its start.
    fn slotOf(c: *const Icache, vol: Vol, ino: u64) ?*Slot {
        if (c.slots.len == 0) return null;
        return &c.slots[@intCast((ino +% vol.start) & (c.slots.len - 1))];
    }

    /// Inode `ino` of volume `vol` into `out`, if it is kept.
    pub fn get(c: *const Icache, vol: Vol, ino: u64, out: *Inode) bool {
        const s = c.slotOf(vol, ino) orelse return false;
        const before = s.seq.load(.acquire);
        if (before & 1 != 0 or s.ino.load(.acquire) != ino or s.vol.load(.acquire) != vol.id) return false;
        var bytes: [WORDS * 8]u8 = undefined;
        for (0..WORDS) |k| std.mem.writeInt(u64, bytes[k * 8 ..][0..8], s.words[k].load(.acquire), .little);
        if (s.seq.load(.acquire) != before) return false;
        Inode.decodeInto(bytes[0..Inode.SIZE], out) catch return false;
        return true;
    }

    /// Takes slot `s` for writing: its count before, or null if it was
    /// left. `must`: a change's, which
    /// waits out another writer (none is in the way for long); else a
    /// reader's, which leaves a slot another is writing.
    fn take(s: *Slot, must: bool) ?u32 {
        var seq = s.seq.load(.monotonic);
        while (true) {
            if (seq & 1 != 0) {
                if (!must) return null;
                std.atomic.spinLoopHint();
                seq = s.seq.load(.monotonic);
                continue;
            }
            seq = s.seq.cmpxchgWeak(seq, seq + 1, .acquire, .monotonic) orelse return seq;
            if (!must) return null;
        }
    }

    /// Inode `ino` of volume `vol` is `inode` now (null: gone). `must` as
    /// for `take`.
    pub fn put(c: *Icache, vol: Vol, ino: u64, inode: ?*const Inode, must: bool) void {
        const s = c.slotOf(vol, ino) orelse return;
        const seq = take(s, must) orelse return;
        if (inode) |i| {
            var bytes: [WORDS * 8]u8 = @splat(0);
            i.encode(bytes[0..Inode.SIZE]);
            s.vol.store(vol.id, .release);
            s.ino.store(ino, .release);
            for (0..WORDS) |k| s.words[k].store(std.mem.readInt(u64, bytes[k * 8 ..][0..8], .little), .release);
        } else if (s.ino.load(.monotonic) == ino and s.vol.load(.monotonic) == vol.id) {
            s.vol.store(0, .release);
            s.ino.store(0, .release);
        }
        s.seq.store(seq + 2, .release);
    }

    /// Every slot of volume `vol` emptied: it goes (unmounted), and its
    /// number may come again.
    pub fn forget(c: *Icache, vol: Vol) void {
        for (c.slots) |*s| {
            if (s.vol.load(.monotonic) != vol.id) continue;
            const seq = take(s, true).?;
            if (s.vol.load(.monotonic) == vol.id) {
                s.vol.store(0, .release);
                s.ino.store(0, .release);
            }
            s.seq.store(seq + 2, .release);
        }
    }

    /// Slots holding an inode of volume `vol`, for tests.
    pub fn countOf(c: *const Icache, vol: Vol) usize {
        var n: usize = 0;
        for (c.slots) |*s| {
            if (s.vol.load(.acquire) == vol.id) n += 1;
        }
        return n;
    }
};
