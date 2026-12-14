//! What the VFS keeps of a directory's permission bits, owner and group,
//! so that a path walk checked by permission (`vfs.zig`, "Each directory
//! the walk goes through is searched") reads them where it already is
//! and asks no filesystem: in the directory's entry in the cache of names
//! (`names_core.zig`), and, for the two directories a walk comes to by
//! no name, in a cell of its own (`Cell`): a mount's own directory
//! (`vfs.zig`'s `root_attrs`) and a held one (`dirs.Dir.attrs`).
//!
//! **Two words.** The bits and when they were read are one word (`word`:
//! the 12 bits, and above them the stamp), the owner and group another
//! (`owners`). No word: 0.
//!
//! **When what is kept is right.** One count for the whole machine
//! (`gen`) goes up before any change of a directory's bits or owner is
//! asked of its filesystem (`changeBegin`: every `chmod` and `chown` of
//! what is or may be a directory goes through `vfs.zig`'s four functions
//! that make them), and a second says how many such changes are in
//! progress. What is kept is stamped with the count read before its
//! filesystem was asked, and only if no change was in progress just
//! after (`stampNow`); it is right for as long as the count is that
//! stamp (`current`). So a change, through whichever mount of whichever
//! filesystem the directory is seen by (a tree of a volume mounted on its
//! own, a filesystem laid over it), makes everything kept before it
//! wrong at once, with nothing found and nothing removed: a walk that
//! meets a stamp that is not the count asks the filesystem, as it did
//! before anything was kept, and keeps the answer. Changes of
//! directories' bits are rare (a file's are not kept, and move nothing
//! here), so one count for all is enough; one for each filesystem would
//! need the filesystems laid over others to say whose they are.
//!
//! A walk reads the words, then the count: if the count is the stamp,
//! no change had begun when it was read, so the words say what the
//! directory had at that moment, which is within the walk. A walk beside
//! a change is so decided by the bits before it or after it, never by a
//! mix (`tests/models/attrs_kept.zig`).
//!
//! **The words are changed in place**, under what makes their writers
//! take turns, and read with no lock. In an entry of the cache of names
//! (writers: the lock of its group) a reader reads the first word, the
//! second, and the first again, and takes them if the first did not
//! change: a writer makes the first 0, writes the second, then the
//! first. The entry is one directory's for as long as it lives, and two
//! readings of one directory under one stamp are the same, so the same
//! first word twice means a second word that goes with it. A cell is
//! used for one directory after another (a mount's place in the table),
//! so it has a count of its writes (`Cell.seq`, odd while one is made),
//! which also makes its writers take turns: one that finds another
//! writing writes nothing.
//!
//! No kernel dependencies: tested on the host.

const std = @import("std");

/// The count of changes of directories' bits and owners begun, and how
/// many are in progress. On a line of their own: every checked walk
/// reads the first for each directory, and only such a change writes it.
const Counts = struct {
    gen: std.atomic.Value(u64) align(64) = .init(1),
    changing: std.atomic.Value(u32) = .init(0),
};
var counts: Counts = .{};

/// A change of a directory's permission bits, owner or group begins:
/// before its filesystem is asked. What is kept of any directory is
/// wrong from now.
pub fn changeBegin() void {
    _ = counts.changing.fetchAdd(1, .seq_cst);
    _ = counts.gen.fetchAdd(1, .seq_cst);
}

/// The change has been made, or refused.
pub fn changeEnd() void {
    _ = counts.changing.fetchSub(1, .seq_cst);
}

/// The stamp for what a filesystem is asked next; 0: not to be kept (a
/// change is in progress, and may be made before or after the asking).
/// A change that began before the count was read and has ended by the
/// second look is in what the filesystem says; one that begins later
/// moves the count past the stamp.
pub fn stampNow() u64 {
    const g = counts.gen.load(.seq_cst);
    return if (counts.changing.load(.seq_cst) == 0) g else 0;
}

/// The count now: for tests.
pub fn genNow() u64 {
    return counts.gen.load(.seq_cst);
}

const MODE_BITS = 12;

/// The permission bits `mode`, read at the stamp `stamp` (not 0).
pub fn word(mode: u16, stamp: u64) u64 {
    return stamp << MODE_BITS | (mode & 0o7777);
}

pub fn owners(uid: u32, gid: u32) u64 {
    return @as(u64, uid) << 32 | gid;
}

pub fn stampOf(w: u64) u64 {
    return w >> MODE_BITS;
}

/// What two words say.
pub const Kept = struct { mode: u16, uid: u32, gid: u32 };

/// What the words `w` and `o`, read together, say of their directory
/// now; null if nothing is kept or a change began since it was.
pub fn current(w: u64, o: u64) ?Kept {
    if (w == 0 or stampOf(w) != counts.gen.load(.seq_cst)) return null;
    return .{ .mode = @intCast(w & 0o7777), .uid = @intCast(o >> 32), .gid = @truncate(o) };
}

/// The words of a directory that has no entry in the cache of names to
/// keep them in (the top of the file).
pub const Cell = struct {
    /// Writes made, twice; odd while one is made.
    seq: std.atomic.Value(u64) = .init(0),
    w: std.atomic.Value(u64) = .init(0),
    o: std.atomic.Value(u64) = .init(0),

    /// What is kept, if it is right now.
    pub fn read(c: *const Cell) ?Kept {
        const s = c.seq.load(.acquire);
        if (s & 1 != 0) return null;
        const w = c.w.load(.acquire);
        const o = c.o.load(.acquire);
        if (c.seq.load(.acquire) != s) return null;
        return current(w, o);
    }

    /// Keep the words `w` and `o`, unless another is writing or what is
    /// kept is as new.
    pub fn write(c: *Cell, w: u64, o: u64) void {
        const s = c.seq.load(.acquire);
        if (s & 1 != 0) return;
        if (c.seq.cmpxchgStrong(s, s + 1, .seq_cst, .acquire) != null) return;
        if (stampOf(c.w.load(.monotonic)) < stampOf(w)) {
            c.w.store(w, .seq_cst);
            c.o.store(o, .seq_cst);
        }
        c.seq.store(s + 2, .seq_cst);
    }

    /// Nothing kept: the cell is another directory's from now. With no
    /// reader or writer of it about (a mount's, while its place in the
    /// table is being filled).
    pub fn reset(c: *Cell) void {
        c.w.store(0, .seq_cst);
        c.o.store(0, .seq_cst);
    }
};
