//! A filesystem laid over others, as Linux's overlayfs lays an upper
//! directory over lower ones: what the system's writable state is mounted
//! with (`sysdisk.zig`), once, at `/`, over the read-only image.
//!
//! **Layers.** An ordered list of filesystems (`MAX_LAYERS` at most), the
//! first the top. The top is the one written to (myfs: the state volume);
//! the rest are only read (EROFS: the image). A path is the same path in
//! every layer. Where several layers have a name, the topmost one's is
//! what is seen; under a directory that several have, their entries are
//! merged.
//!
//! **A path's meaning.** A path is walked a name at a time over the
//! layers that still apply (`find`): a layer stops applying where a layer
//! above it has a whiteout or something that is no directory at that
//! name, and every layer below an opaque directory stops applying under
//! it. A whiteout (`vfs.What.whiteout`: myfs's `DT_WHT` entries, which
//! its `what` says are devices) is nothing here, and the layers below are
//! not asked about it. `what` answers with the merged result, so the
//! VFS's cache of names keeps it as it keeps any filesystem's: a name only
//! the image has is asked of the layers once, and is one look in the
//! cache after. The handles kept are the layers' own, with the layer's
//! index above them (`HANDLE_SHIFT`).
//!
//! **A directory has one handle for as long as it is there**
//! (`vfs.Fs.dirs_last`, `lasting`), so a walk from a directory a process
//! holds starts at it (`vfs.From`): the topmost lower layer's handle of
//! it, if a lower layer has it, whether the top has a copy of it or not
//! (a copy-up changes nothing a program sees, and not the handle); the
//! top's own, if the top alone has it. A directory a lower layer has a
//! part of is never renamed, and one made where such a one was taken
//! away is another directory, the top's alone. So every layer's handles
//! of directories must last (`make`).
//!
//! **A change is given a directory's handle and a name** (`vfs.Name`),
//! never a path (`Spot`). A directory a lower layer has a part of has
//! one path for as long as it is there, which the overlay keeps with its
//! handle when it hands the handle out (`Kept`), and under it the layers
//! are gone through by that path. Under a directory of the top alone no
//! lower layer applies: what is there is asked of the top by the
//! directory's handle (`vfs.Fs.what_in`), and changed by it, wherever
//! the directory has been renamed to. With one lower layer the top is
//! asked and changed by a handle in the directories both have too, once
//! the top's handle of its copy is known (`Spot.top`, `KeptDir.top`:
//! from `what` of the directory, or from its copy-up, `copyKnown`), and
//! only the lower layer by the path.
//!
//! **A walk asks by the directory too** (`whatAt`, the overlay's own
//! `vfs.Fs.what_in`): a name in a directory of the top alone is the
//! top's answer by that handle and nothing else, and one in a directory
//! both have the top's by the handle of its copy and the lower layer's
//! by the path (`topFirst`). So the top is not walked from its root for
//! each name of a path, which was most of what a name not yet in the
//! VFS's cache cost in a tree of the top alone (a Debian userland's).
//!
//! **Changes** go to the top layer, one at a time (`Overlay.lock`): each
//! decides from what the layers hold, then makes one operation of the
//! top's, whole or not there after a crash (myfs's own: `vfs.Fs.whiteout`
//! and the rest):
//!
//! - a name taken away (`unlink`, `rmdir`, the old name of a `rename`)
//!   that a lower layer has too leaves a whiteout in its place;
//! - a directory made where a lower one was taken away is opaque;
//! - what is made in a directory only a lower layer has is made in a copy
//!   of that directory on the top, and of those above it, each with the
//!   lower one's mode, owner and times (`vfs.Fs.mkdir_as`: its parent's
//!   times are not changed by it);
//! - a symbolic link of a lower layer is copied up (`vfs.Fs.symlink_as`)
//!   when it is renamed or given an owner or times, and a directory when
//!   it is given a mode, an owner or times;
//! - a file of a lower layer is copied up (`copyFile`) before it is
//!   written or truncated (`vfs.Fs.copy_up`, which the VFS calls:
//!   `vfs.prepareWrite`), given a mode, an owner or times, linked to, or
//!   renamed: its data, mode, owner and times into a file of the top with
//!   no name (`vfs.Fs.create_unnamed`), which one operation then names
//!   (`vfs.Fs.link_unnamed`, with a whiteout at the old name for a
//!   rename), so that only a whole copy is ever named, after a crash too;
//! - `rename` of a directory a lower layer has, or has a part of, fails
//!   with `error.CrossDevice` (`EXDEV`), as overlayfs's does by default:
//!   `mv` copies and removes. So does a directory renamed over a name a
//!   lower layer has (it would need to be made opaque in the same step,
//!   which myfs's `rename` does not do).
//!
//! **Open files of a lower layer follow their copy** (as Linux's since
//! 4.19): the node handed out for one (`lookup`, `nodeOf`) is the
//! overlay's own, of a record (`Follow`) that holds the lower layer's node
//! and, once the file is copied up, the copy's, which its reads, `stat`
//! and changes go to from then on (`fchmod`, `fchown` and `futimens`
//! through it copy the file up first). One record a file open, found by
//! the layer and the inode number. The record keeps where the file was
//! found as a change is given a name: the directory by its handle and the
//! name in it, never a path (the directory is one a lower layer has a
//! part of, whose path the overlay keeps with its handle, `Kept`); the
//! file is copied up there. A mapping is made on the node the
//! record holds then (`vfs.Ops.now`), and stays on the old file.
//!
//! **Listings** (`next`): the top's entries first (myfs's leave out its
//! whiteouts), then each lower layer's, without the names a layer above
//! has (asked of that layer's `what`, a whiteout included). The position
//! says which layer and where in it (`LOWER`), so a listing keeps nothing
//! between calls and a position stays good. `list` does the same a batch
//! at a time, the directory found over the layers once a batch.
//!
//! **What is kept** (`Memo`): which layers apply under the directories
//! asked about lately (`reach`, `Reached`), good until a directory at or
//! above one is made, taken away or renamed on the top (`Memo.dirs`, odd
//! while such a step is under way; all of it for one in a directory of
//! the top alone, whose path is not known); a file made, renamed or
//! taken away changes no directory's. And each directory a lower layer
//! has a part of that `what` handed out (`Kept`): its path, and the
//! handle of its copy on the top once there is one, by which the top's
//! directory is known to be merged with it, no lower layer asked again.
//!
//! **Inode numbers** (`inoIn`), as Linux's overlayfs's with `xino`: the
//! top layer's as they are, a lower layer's with the layer's index in
//! their top byte, so that a file of the image and one of the state never
//! have the same number on the overlay's one device (the mount's,
//! `vfs.devOfSlot`). A file copied up is the top's, with the top's number;
//! a directory keeps the image's (`dirMeta`: a merged directory has the
//! topmost lower layer's number, and a link count of 1). A listing's
//! entries (`numberEntry`) have the numbers `stat` gives.
//!
//! Every function here is called with a layer's own calls under it, which
//! are deep on a kernel stack: frames are kept small (paths are slices of
//! the caller's, or the heap's), and what is done after a layer answered
//! is in a function of its own. This module has no kernel dependencies (the
//! memory and the locks are the caller's), so it is also tested on the host
//! (`tests/host/overlay_test.zig`).

const std = @import("std");
const vfs = @import("../vfs.zig");

/// The most layers an overlay has (Linux's has up to 500 lower ones).
pub const MAX_LAYERS = 4;

/// Where a layer's index is in a handle of the overlay's: above the
/// layer's own handle, the two in the 40 bits the VFS makes the cache's
/// id of a directory from (`vfs.dirId`). The top layer's handles are its
/// own; a handle that does not fit below is not kept (0).
pub const HANDLE_SHIFT = 38;
const INNER: u64 = (1 << HANDLE_SHIFT) - 1;

/// Where a layer's index is in an inode number (`inoIn`) and in a
/// listing's position (`LOWER`): the top byte.
pub const NUMBER_SHIFT = 56;
const NUMBER_INNER: u64 = (1 << NUMBER_SHIFT) - 1;

/// A listing's position in a lower layer: this bit, the layer's index
/// from `NUMBER_SHIFT` up, and the layer's own position below (which must
/// stay below 2^56: EROFS's, a byte offset in the directory, does). The
/// top layer's positions are its own (myfs's stay below 2^62). A myfs
/// below the top does not fit: its listing there ends at the first
/// position too large (not yet a layer of the system's).
const LOWER: u64 = 1 << 62;

/// The longest path the overlay makes of a directory and a name (Linux's
/// `PATH_MAX`): a listing's names are looked up in the layers above.
const PATH_MAX = 4096;

/// A lock the overlay's changes take turns at (the kernel's: a mutex,
/// `sysdisk.zig`); none for a caller with one thread.
pub const Lock = struct {
    ctx: *anyopaque,
    lock: *const fn (ctx: *anyopaque) void,
    unlock: *const fn (ctx: *anyopaque) void,
};

/// The overlay's locks: the one its changes take turns at (held while a
/// file is copied), and the one around its list of open files of lower
/// layers (held for a look in it, by every `lookup` of such a file).
pub const Locks = struct {
    changes: ?Lock = null,
    files: ?Lock = null,
};

/// How many chains the open files of lower layers are kept in (`Follow`).
const FILE_CHAINS = 64;

/// The overlay: its layers (the caller's, which stay where they are), the
/// memory it takes paths from, and its locks.
pub const Overlay = struct {
    layers: [MAX_LAYERS]*const vfs.Fs = undefined,
    count: u8 = 0,
    gpa: std.mem.Allocator,
    lock: ?Lock = null,
    files_lock: ?Lock = null,
    /// The open files of lower layers not copied up, by layer and inode
    /// number (`files_lock`).
    files: [FILE_CHAINS]?*Follow = @splat(null),
    /// Mounted for good (`busy`).
    fixed: bool = true,
    /// What is kept of what the layers said (`memoOf`).
    memo: Memo = .{},
    /// The directories a lower layer has a part of, as `what` handed them
    /// out (`Kept`). Of the heap, as `paths`: not in a frame that makes
    /// the overlay.
    kept: *Kept,
    /// Where a change makes the paths of the names it is given (`spotOf`),
    /// two for `rename` and `link`: under the change lock.
    paths: *[2][PATH_MAX]u8,
};

/// How many chains `Kept` keeps its directories in, by each key.
const KEPT_CHAINS = 1024;

/// The directories a lower layer has a part of, as `what` handed them out
/// (`told`): each by the overlay's handle of it (a lower layer's, which
/// it keeps for as long as it is there, `lasting`), with its path in the
/// overlay, which is the same for as long as it is there (such a
/// directory is never renamed, nor any above it: `rename`), and, once the
/// top is known to have a copy of it, the top's handle of that copy: the
/// lower one merged with the top's directory, by which `lasting` knows
/// the top's directory from then on with no layer asked. A change is
/// given a directory by the handle `what` gave (`vfs.Name.dir`), and
/// finds its path here (`spotOf`). Linux's overlayfs keeps the same with
/// each directory's dentry (its path, and its stack of layers).
///
/// Written by readers with no lock: a directory is put in once, at the
/// head of its chains (a compare-and-swap), and never taken out until the
/// overlay is destroyed; a reader goes down a chain with no lock. No more
/// directories than the lower layers have, some 64 bytes and the path
/// each.
const Kept = struct {
    by_handle: [KEPT_CHAINS]std.atomic.Value(?*KeptDir) = @splat(.init(null)),
    by_top: [KEPT_CHAINS]std.atomic.Value(?*KeptDir) = @splat(.init(null)),
};

/// What `KeptDir.top` is once the directory is taken away: no handle it
/// had names anything from then on.
const GONE: u64 = std.math.maxInt(u64);

/// A directory `Kept` keeps.
const KeptDir = struct {
    /// The overlay's handle of it.
    handle: u64,
    /// The top's handle of its copy, once known (0: none known); set once.
    top: std.atomic.Value(u64) = .init(0),
    /// Its path in the overlay, in memory of its own.
    path: []u8,
    /// The next in its chain of `Kept.by_handle`, and in its chain of
    /// `Kept.by_top`: set before it is put at the head, never after.
    next: ?*KeptDir = null,
    next_top: ?*KeptDir = null,
};

fn keptChain(key: u64) usize {
    return @intCast((key *% 0x9E37_79B9_7F4A_7C15) >> (64 - @ctz(@as(u64, KEPT_CHAINS))));
}

/// The directory kept with the overlay's handle `handle`, if one is.
fn keptOf(o: *const Overlay, handle: u64) ?*KeptDir {
    var it = o.kept.by_handle[keptChain(handle)].load(.acquire);
    while (it) |d| : (it = d.next) if (d.handle == handle) return d;
    return null;
}

/// The directory kept whose copy on the top has the handle `top`, if one
/// is.
fn keptByTop(o: *const Overlay, top: u64) ?*KeptDir {
    var it = o.kept.by_top[keptChain(top)].load(.acquire);
    while (it) |d| : (it = d.next_top) if (d.top.load(.acquire) == top) return d;
    return null;
}

/// The directory with the overlay's handle `handle` at `path` kept (if it
/// is not already), and with `top`, if not 0, as the top's handle of its
/// copy. False without memory.
noinline fn keep(o: *const Overlay, handle: u64, path: []const u8, top: u64) bool {
    const d = keptOf(o, handle) orelse (keepNew(o, handle, path) orelse return false);
    if (top == 0 or d.top.load(.acquire) != 0) return true;
    // (Once: whoever sets it puts it in the chain.)
    if (d.top.cmpxchgStrong(0, top, .acq_rel, .acquire) != null) return true;
    const head = &o.kept.by_top[keptChain(top)];
    var first = head.load(.acquire);
    while (true) {
        d.next_top = first;
        first = head.cmpxchgWeak(first, d, .acq_rel, .acquire) orelse return true;
    }
}

/// `keep` of a directory not kept yet: put at the head of its chain, or
/// the one another reader put there meanwhile.
fn keepNew(o: *const Overlay, handle: u64, path: []const u8) ?*KeptDir {
    const d = o.gpa.create(KeptDir) catch return null;
    const p = o.gpa.dupe(u8, path) catch {
        o.gpa.destroy(d);
        return null;
    };
    d.* = .{ .handle = handle, .path = p };
    const head = &o.kept.by_handle[keptChain(handle)];
    var first = head.load(.acquire);
    while (true) {
        var it = first;
        while (it) |other| : (it = other.next) if (other.handle == handle) {
            o.gpa.free(p);
            o.gpa.destroy(d);
            return other;
        };
        d.next = first;
        first = head.cmpxchgWeak(first, d, .acq_rel, .acquire) orelse return d;
    }
}

/// Every directory kept let go of (the overlay is destroyed).
fn dropKept(o: *Overlay) void {
    for (&o.kept.by_handle) |*head| {
        var it = head.load(.acquire);
        while (it) |d| {
            it = d.next;
            o.gpa.free(d.path);
            o.gpa.destroy(d);
        }
        head.store(null, .release);
    }
    for (&o.kept.by_top) |*head| head.store(null, .release);
}

/// What the overlay keeps of what its layers said, written by readers
/// that hold no lock: which layers apply under a directory (`Reached`),
/// good while no directory at it or above it changed on the top.
const Memo = struct {
    /// Counted up as a step that changes which layers apply somewhere
    /// begins and as it ends (`dirBegins`, `dirEnds`): odd while one is
    /// under way, when nothing kept is used and nothing is kept. Only a
    /// directory made (opaque or not, over a whiteout or not, a copy-up
    /// too), taken away (a whiteout left or not) or renamed on the top
    /// changes which layers apply, and only at it and below: a name that
    /// is no directory, made, renamed or taken away, has none under it
    /// before or after (`reachWalk`: a file, a whiteout or nothing there
    /// lets no layer apply under it). At a step's end what was kept at
    /// or below its directory is dropped, and the rest is good at the
    /// new count (`Reached.after`). Every change of the layers goes
    /// through the overlay (the lower ones never change, and the top is
    /// the overlay's alone, as the VFS's cache of names of it assumes
    /// too).
    dirs: std.atomic.Value(u64) = .init(0),
    reached: Reached = .{},
};

/// The overlay's memo, which readers write without a lock (its fields are
/// atomic): the one part of the overlay a `*const` caller changes.
fn memoOf(o: *const Overlay) *Memo {
    return @constCast(&o.memo);
}

/// How many directories `Reached` keeps, and the longest path of one it
/// keeps (in words of 8 bytes).
const REACHED = 32;
const REACHED_WORDS = 16;
const REACHED_SHIFT: u6 = 64 - @ctz(@as(u64, REACHED)); // (REACHED a power of two)

/// Which layers apply under a directory (`reach`), for the directories
/// asked about lately: a slot for each hash of a path, which a new one
/// takes. As myfs's cache of inodes (Linux's seqlock): a count that is odd
/// while the slot is written, and a reader takes what it read if the count
/// was even and did not move. 32 slots of 152 bytes (4.75 KiB), in the
/// overlay, for as long as it is there: no memory taken or given back.
/// Linux's overlayfs keeps the same with each directory's dentry (its
/// stack of layers).
const Reached = struct {
    slots: [REACHED]Slot = @splat(.{}),

    const Slot = struct {
        seq: std.atomic.Value(u32) = .init(0),
        /// The count of changes it was found at.
        gen: std.atomic.Value(u64) = .init(0),
        /// The path's length above the layers that apply (a bit each, the
        /// low byte); 0: nothing kept.
        key: std.atomic.Value(u64) = .init(0),
        words: [REACHED_WORDS]std.atomic.Value(u64) = @splat(.init(0)),
    };

    fn slotOf(r: *Reached, dir: []const u8) *Slot {
        var h: u64 = 0xcbf29ce484222325;
        for (dir) |c| h = (h ^ c) *% 0x100000001b3;
        return &r.slots[@intCast((h *% 0x9E37_79B9_7F4A_7C15) >> REACHED_SHIFT)];
    }

    /// Word `k` of `dir`, with zeros past its end.
    fn wordOf(dir: []const u8, k: usize) u64 {
        var b: [8]u8 = @splat(0);
        const n = @min(8, dir.len - k * 8);
        @memcpy(b[0..n], dir[k * 8 ..][0..n]);
        return std.mem.readInt(u64, &b, .little);
    }

    /// The layers kept for `dir` at the count `gen`, if they are.
    fn get(r: *Reached, dir: []const u8, gen: u64) ?u8 {
        if (dir.len > REACHED_WORDS * 8) return null;
        const s = r.slotOf(dir);
        const before = s.seq.load(.acquire);
        if (before & 1 != 0 or s.gen.load(.acquire) != gen) return null;
        const key = s.key.load(.acquire);
        if (key >> 8 != dir.len) return null;
        for (0..(dir.len + 7) / 8) |k| {
            if (s.words[k].load(.acquire) != wordOf(dir, k)) return null;
        }
        if (s.seq.load(.acquire) != before) return null;
        return @truncate(key);
    }

    /// Keep `applies` for `dir`, found at the count `gen`; not if another
    /// reader is writing the slot.
    fn put(r: *Reached, dir: []const u8, gen: u64, applies: u8) void {
        if (dir.len > REACHED_WORDS * 8) return;
        const s = r.slotOf(dir);
        const seq = s.seq.load(.monotonic);
        if (seq & 1 != 0) return;
        if (s.seq.cmpxchgStrong(seq, seq + 1, .acquire, .monotonic) != null) return;
        s.gen.store(gen, .release);
        s.key.store(@as(u64, dir.len) << 8 | applies, .release);
        for (0..(dir.len + 7) / 8) |k| s.words[k].store(wordOf(dir, k), .release);
        s.seq.store(seq + 2, .release);
    }

    /// The directory a slot keeps, into `buf`.
    fn dirIn(s: *const Slot, len: usize, buf: *[REACHED_WORDS * 8]u8) []const u8 {
        for (0..(len + 7) / 8) |k| std.mem.writeInt(u64, buf[k * 8 ..][0..8], s.words[k].load(.acquire), .little);
        return buf[0..len];
    }

    /// A step that changed the top at `a` (and `b`) ended, the count moved
    /// from `was` (before it) to `now`: what was kept at `was` at or below
    /// them is dropped, the rest is good at `now`. Under the change lock,
    /// so no other step does this meanwhile. A slot a reader is writing
    /// is passed over: it writes the count it read, which is `was` or
    /// older if its walk may have seen the step (never used now), or
    /// `now` if it began after. A walk that saw the step and was kept
    /// before this is at `was`, and either dropped here (at or below the
    /// step's directory) or did not depend on it (the step changed
    /// nothing at the directories above it or at it).
    fn after(r: *Reached, was: u64, now: u64, a: []const u8, b: ?[]const u8) void {
        var buf: [REACHED_WORDS * 8]u8 = undefined;
        for (&r.slots) |*s| {
            const seq = s.seq.load(.monotonic);
            if (seq & 1 != 0) continue;
            if (s.gen.load(.monotonic) != was) continue;
            if (s.seq.cmpxchgStrong(seq, seq + 1, .acquire, .monotonic) != null) continue;
            // (Written between the two looks: kept as it is now.)
            if (s.gen.load(.monotonic) == was) {
                const key = s.key.load(.monotonic);
                const dir = dirIn(s, key >> 8, &buf);
                const under = within(dir, a) or if (b) |p| within(dir, p) else false;
                if (under) s.key.store(0, .release) else s.gen.store(now, .release);
            }
            s.seq.store(seq + 2, .release);
        }
    }
};

/// A filesystem of `layers` (the top first, at least one), into `out`.
/// The layers, and the locks, must stay where they are for as long as it
/// does. For good: `loosen` and `destroy` are for tests. False without
/// memory, with no layer or more than `MAX_LAYERS`, or with a layer whose
/// handles of directories do not last (`lasting`), or a top that can be
/// changed and finds no name by its directory's handle (`vfs.Fs.what_in`:
/// a change in a directory of the top alone asks it so, `Spot`).
pub fn make(gpa: std.mem.Allocator, layers: []const *const vfs.Fs, locks: Locks, out: *vfs.Fs) bool {
    if (layers.len == 0 or layers.len > MAX_LAYERS) return false;
    for (layers) |l| if (!l.dirs_last) return false;
    if (layers[0].create != null and layers[0].what_in == null) return false;
    const o = gpa.create(Overlay) catch return false;
    const kept = gpa.create(Kept) catch {
        gpa.destroy(o);
        return false;
    };
    const paths = gpa.create([2][PATH_MAX]u8) catch {
        gpa.destroy(kept);
        gpa.destroy(o);
        return false;
    };
    kept.* = .{};
    o.* = .{ .gpa = gpa, .lock = locks.changes, .files_lock = locks.files, .count = @intCast(layers.len), .kept = kept, .paths = paths };
    for (layers, 0..) |l, i| o.layers[i] = l;
    fill(out, o);
    return true;
}

noinline fn fill(out: *vfs.Fs, o: *Overlay) void {
    out.* = .{
        .ctx = o,
        .kind = "overlay",
        .lookup = lookup,
        .is_dir = isDir,
        .next = next,
        .list = list,
        .readlink = readLink,
        .fifo_at = fifoAt,
        .mode_of = modeOf,
        .owner_of = ownerOf,
        .meta_of = metaOf,
        .busy = busy,
        .sync = sync,
        .statfs = statfs,
        .what = what,
        .node_of = nodeOf,
        .file_meta = fileMeta,
        .meta_at = metaAt,
        .link_of = linkOf,
        // By directories: the handle of the overlay's own directory is
        // the top's of its own.
        .root = handleOf(0, o.layers[0].root),
        .dirs_last = true,
    };
    // A name asked by its directory's handle, where the top can be: a
    // directory of the top alone is known by the top's handle only.
    if (o.layers[0].what_in != null) out.what_in = whatAt;
    // Changed only if the top can be.
    if (o.layers[0].create == null) return;
    out.create = create;
    if (o.layers[0].create_as != null) out.create_as = createAs;
    out.mkdir = mkdir;
    out.unlink = unlink;
    out.rmdir = rmdir;
    out.rename = rename;
    out.mkfifo = mkfifo;
    out.symlink = symlink;
    out.set_mode = setMode;
    out.set_owner = setOwner;
    out.link = link;
    out.copy_up = copyUp;
    out.set_times = setTimes;
}

fn of(ctx: *anyopaque) *Overlay {
    return @ptrCast(@alignCast(ctx));
}

/// Let a filesystem `make` gave be unmounted (a test's), and free it once
/// it is (`destroy`).
pub fn loosen(fs: vfs.Fs) void {
    of(fs.ctx).fixed = false;
}

pub fn destroy(fs: vfs.Fs) void {
    const o = of(fs.ctx);
    dropKept(o);
    o.gpa.destroy(o.kept);
    o.gpa.destroy(o.paths);
    o.gpa.destroy(o);
}

fn bit(i: usize) u8 {
    return @as(u8, 1) << @intCast(i);
}

/// The layers above `i`.
fn above(i: usize) u8 {
    return bit(i) - 1;
}

/// The directory `path` is in.
fn parentOf(path: []const u8) []const u8 {
    const cut = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "/";
    return if (cut == 0) "/" else path[0..cut];
}

/// What layer `i` has at `path`. (Inlined: no frame of its own between
/// the overlay and its layer, on the deepest paths a walk goes.)
inline fn whatIn(o: *const Overlay, i: usize, path: []const u8, out: *vfs.What, target: []u8) void {
    vfs.whatIn(o.layers[i], path, out, target);
}

// A path walked over the layers

/// What the layers have at a path (`find`).
const Found = struct {
    /// The topmost layer that has something there, which `w` says (with
    /// its own handle); null: nothing is there. `w.kind` `.unknown`: a
    /// layer could not say (a read failed).
    top: ?u8 = null,
    w: vfs.What = .{ .kind = .none },
    /// With `whole`: the layers below `top` that have something there
    /// which no whiteout between hides, which a name taken away at `top`
    /// would show again (so a whiteout must be left).
    under: u8 = 0,
    /// With `whole`, for a directory at `top` that is not opaque: the
    /// layers below it whose directories are merged with it (down to the
    /// first that has something else, or an opaque directory, with that
    /// one if it is a directory).
    merged: u8 = 0,

    fn isDir(f: *const Found) bool {
        return f.top != null and f.w.kind == .directory;
    }
};

/// What `path` is over the layers. A link's target goes into `target` as
/// far as it fits (the top's: what the path is). Without `whole`, the
/// first answer is enough: the top layer, if it has something there, is
/// the only one asked.
fn find(o: *const Overlay, path: []const u8, target: []u8, whole: bool, out: *Found) void {
    out.* = .{};
    var w: vfs.What = undefined;
    // Where the top is known not to apply (`reach` kept it: the
    // directory is not on it, or a whiteout or something else hides it),
    // it is not asked.
    if (o.count > 1) if (reachKept(o, path)) |applies| if (applies & 1 == 0) {
        gather(o, path, target, whole, applies, &w, out);
        return;
    };
    whatIn(o, 0, path, &w, target);
    if (!whole and !w.whiteout and w.kind != .none) {
        out.top = 0;
        out.w = w;
        return;
    }
    if (w.kind == .unknown) {
        out.w.kind = .unknown;
        return;
    }
    // Taken away on the top: nothing, and nothing below is asked.
    if (w.whiteout) return;
    const applies = if (o.count == 1) 1 else reach(o, path);
    if (applies == 0xff) {
        out.w.kind = .unknown;
        return;
    }
    gather(o, path, target, whole, applies, &w, out);
}

/// The rest of `find` once it is known which layers apply at the path's
/// directory, in a frame of its own: what each says of the path, from
/// the top down (the top's, `w0`, asked already).
noinline fn gather(o: *const Overlay, path: []const u8, target: []u8, whole: bool, applies: u8, w0: *const vfs.What, out: *Found) void {
    var w: vfs.What = undefined;
    var merging = true;
    for (0..o.count) |i| {
        if (applies & bit(i) == 0) continue;
        if (i == 0) w = w0.* else whatIn(o, i, path, &w, if (out.top == null) target else target[0..0]);
        if (w.kind == .unknown) {
            out.* = .{ .w = .{ .kind = .unknown } };
            return;
        }
        // Nothing below a whiteout.
        if (w.whiteout) return;
        if (w.kind == .none) continue;
        if (out.top == null) {
            out.top = @intCast(i);
            out.w = w;
            if (!whole) return;
            merging = w.kind == .directory and !w.opaque_dir;
            continue;
        }
        out.under |= bit(i);
        if (merging and w.kind == .directory) {
            out.merged |= bit(i);
            if (w.opaque_dir) merging = false;
        } else merging = false;
    }
}

/// Which layers apply at the directory `path` is in, a bit each: walked
/// a name at a time from the root, each layer that still applies asked
/// about each directory on the way (all but the lowest that applies: no
/// layer below it is for it to hide). 0xff: a layer could not say.
/// Kept for the directory `path` is in, for as long as nothing changes
/// (`Reached`): asked of the layers once for all the names in it.
noinline fn reach(o: *const Overlay, path: []const u8) u8 {
    const dir = dirOf(path) orelse return reachWalk(o, path);
    const m = memoOf(o);
    const gen = m.dirs.load(.acquire);
    if (gen & 1 == 0) if (m.reached.get(dir, gen)) |applies| return applies;
    const applies = reachWalk(o, path);
    if (gen & 1 == 0 and applies != 0xff) m.reached.put(dir, gen, applies);
    return applies;
}

/// What `reach` keeps for the directory `path` is in, if it is kept.
fn reachKept(o: *const Overlay, path: []const u8) ?u8 {
    const dir = dirOf(path) orelse return null;
    const m = memoOf(o);
    const gen = m.dirs.load(.acquire);
    if (gen & 1 != 0) return null;
    return m.reached.get(dir, gen);
}

/// For tests, with no change under way: whether every directory `reach`
/// keeps good now has what a walk of the layers finds there.
pub fn keptAgrees(fs: vfs.Fs) bool {
    const o = of(fs.ctx);
    const m = memoOf(o);
    const gen = m.dirs.load(.acquire);
    var buf: [REACHED_WORDS * 8 + 2]u8 = undefined;
    for (&m.reached.slots) |*s| {
        const key = s.key.load(.acquire);
        const len: usize = @intCast(key >> 8);
        if (s.gen.load(.acquire) != gen or len == 0) continue;
        _ = Reached.dirIn(s, len, buf[0 .. REACHED_WORDS * 8]);
        buf[len] = '/';
        buf[len + 1] = 'x';
        if (reachWalk(o, buf[0 .. len + 2]) != @as(u8, @truncate(key))) return false;
    }
    return true;
}

/// For tests: how many directories `reach` keeps good now.
pub fn keptNow(fs: vfs.Fs) usize {
    const m = memoOf(of(fs.ctx));
    const gen = m.dirs.load(.acquire);
    var n: usize = 0;
    for (&m.reached.slots) |*s| {
        if (s.gen.load(.acquire) == gen and s.key.load(.acquire) >> 8 != 0) n += 1;
    }
    return n;
}

/// The directory `path` is in, but for the root (where every layer
/// applies, nothing asked).
fn dirOf(path: []const u8) ?[]const u8 {
    const cut = std.mem.lastIndexOfScalar(u8, path, '/') orelse return null;
    return if (cut == 0) null else path[0..cut];
}

/// `reach` asked of the layers.
noinline fn reachWalk(o: *const Overlay, path: []const u8) u8 {
    var applies: u8 = bit(o.count) - 1;
    var w: vfs.What = undefined;
    var end: usize = 1;
    while (std.mem.indexOfScalarPos(u8, path, end, '/')) |slash| : (end = slash + 1) {
        const dir = path[0..slash];
        for (0..o.count) |i| {
            if (applies & bit(i) == 0) continue;
            // The lowest that applies: nothing left for it to hide.
            if (applies & ~(bit(i + 1) - 1) == 0) break;
            whatIn(o, i, dir, &w, &.{});
            if (w.kind == .unknown) return 0xff;
            if (w.whiteout) {
                // The name taken away: from this layer and those below.
                applies &= above(i);
                break;
            }
            switch (w.kind) {
                .none => applies &= ~bit(i),
                .directory => if (w.opaque_dir) {
                    applies &= above(i) | bit(i);
                    break;
                },
                // Something that is no directory hides what is below it,
                // and has nothing under it itself.
                else => {
                    applies &= above(i);
                    break;
                },
            }
        }
        if (applies == 0) return 0;
    }
    return applies;
}

// Looking

fn handleOf(layer: usize, inner: u64) u64 {
    if (inner == 0 or inner > INNER) return 0;
    return inner | @as(u64, layer) << HANDLE_SHIFT;
}

/// The inode number `stat` gives what layer `layer` numbers `ino`: the top
/// layer's as it is, a lower layer's with the layer's index in its top
/// byte (`NUMBER_SHIFT`), so that no file of one layer has
/// another's number. A lower layer's own numbers stay below 2^56 (EROFS's,
/// a node's place; the initrd's, a block of its archive: `tar.inoOf`).
/// 0, no number, stays 0.
pub fn inoIn(layer: usize, ino: u64) u64 {
    if (layer == 0 or ino == 0) return ino;
    return (ino & NUMBER_INNER) | @as(u64, layer) << NUMBER_SHIFT;
}

/// A node of layer `layer`, numbered as `inoIn` says.
fn numbered(layer: usize, node: vfs.Node) vfs.Node {
    var n = node;
    if (layer != 0) n.ino = inoIn(layer, vfs.inoOf(&node));
    return n;
}

/// `vfs.Fs.what`: the merged result, with the layer's handle marked as
/// its (`handleOf`), and a file of a lower layer marked as one
/// (`vfs.What.lower`: the VFS asks for its copy before it changes it).
fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
    const o = of(ctx);
    var f: Found = undefined;
    find(o, path, target, false, &f);
    told(o, path, &f, out);
}

/// `what` once the layers said what is at `path` (`f`, which is written
/// over): into `out`. A function of its own, as each of those it calls:
/// `what`'s frame is under every call into a layer a walk makes, and
/// what is done after a layer answered is not in it.
///
/// A directory a lower layer has a part of is kept by the handle given
/// (`Kept`), with its path, for a change in it (`spotOf`); `unknown`
/// without memory for that. One that is merged with a directory of the
/// top is found by the top's handle of it from then on, with no lower
/// layer asked.
noinline fn told(o: *const Overlay, path: []const u8, f: *Found, out: *vfs.What) void {
    out.* = f.w;
    out.whiteout = false;
    const t = f.top orelse return;
    out.handle = handleOf(t, f.w.handle);
    out.lower = t != 0 and f.w.kind == .file;
    if (f.w.kind != .directory or out.handle == 0) return;
    if (t != 0) {
        if (!keep(o, out.handle, path, 0)) out.* = .{ .kind = .unknown };
        return;
    }
    if (!mayMerge(o, path, f)) return;
    if (keptByTop(o, out.handle)) |d| {
        out.handle = d.handle;
        return;
    }
    const handle = lasting(o, path, &f.w);
    if (handle == UNKNOWN) {
        out.* = .{ .kind = .unknown };
        return;
    }
    if (handle >> HANDLE_SHIFT != 0 and !keep(o, handle, path, out.handle)) {
        out.* = .{ .kind = .unknown };
        return;
    }
    out.handle = handle;
}

/// `vfs.Fs.what_in`: `what` of `name` in the directory `what` gave the
/// handle `dir`, as a walk asks about a name its cache does not have. In
/// a directory of the top alone no lower layer applies (`Spot`): the top
/// says what is there, asked by the directory's handle, and no layer is
/// asked by a path. A directory a lower layer has a part of, and the
/// overlay's own, has its path kept (`Kept`), and the answer is `what`'s
/// of that path and the name (`whatKept`).
fn whatAt(ctx: *anyopaque, dir: u64, name: []const u8, out: *vfs.What, target: []u8) void {
    const o = of(ctx);
    const top = topFs(o);
    if (dir >> HANDLE_SHIFT != 0 or dir == handleOf(0, top.root)) return whatKept(o, dir, name, out, target);
    top.what_in.?(top.ctx, dir, name, out, target);
    if (out.kind == .unknown) return;
    if (out.whiteout or out.kind == .none) {
        out.* = .{ .kind = .none };
        return;
    }
    // (As `told` says what the top alone has: a directory here is the
    // top's alone too, known by the top's handle.)
    out.handle = handleOf(0, out.handle);
    out.lower = false;
}

/// `whatAt` in a directory a lower layer has a part of, or the overlay's
/// own: `what` of its path and the name, the path made in memory of the
/// heap for the call (`keptPath`, in a frame of its own: the layers are
/// asked under this one). With one lower layer, the top is asked by its
/// own handle of the directory where that is known (the overlay's own
/// directory, and a kept one whose copy on the top `told` or `copyDir`
/// found), not walked to from its root: the lower layer applies under
/// such a directory (it is the one whose handle it has), so it is asked
/// next if the top has nothing there, with no walk of the layers above
/// (`topFirst`).
noinline fn whatKept(o: *const Overlay, dir: u64, name: []const u8, out: *vfs.What, target: []u8) void {
    var on_top: u64 = 0;
    const path = keptPath(o, dir, name, &on_top, out) orelse return;
    defer o.gpa.free(path);
    var f: Found = undefined;
    if (o.count == 2 and on_top != 0) {
        topFirst(o, on_top, name, path, target, false, &f);
    } else find(o, path, target, false, &f);
    told(o, path, &f, out);
}

/// For `whatKept`: the path of `name` in the kept directory `dir` (or
/// the overlay's own), in memory of the heap that is the caller's to
/// free (as long as the two, not `PATH_MAX`), and the top's handle of
/// the directory into `on_top` (0: not known). Null with the answer in
/// `out`: nothing for a directory taken away, or a path too long.
noinline fn keptPath(o: *const Overlay, dir: u64, name: []const u8, on_top: *u64, out: *vfs.What) ?[]u8 {
    var at: []const u8 = "";
    on_top.* = topFs(o).root;
    if (dir >> HANDLE_SHIFT != 0) {
        // (`told` gave none it did not keep.)
        const d = keptOf(o, dir) orelse {
            out.* = .{ .kind = .unknown };
            return null;
        };
        on_top.* = d.top.load(.acquire);
        at = d.path;
    }
    if (on_top.* == GONE or at.len + 1 + name.len > PATH_MAX) {
        out.* = .{ .kind = .none };
        return null;
    }
    const path = o.gpa.alloc(u8, at.len + 1 + name.len) catch {
        out.* = .{ .kind = .unknown };
        return null;
    };
    @memcpy(path[0..at.len], at);
    path[at.len] = '/';
    @memcpy(path[at.len + 1 ..], name);
    return path;
}

/// `find` of `path`, whose last name is `name`, where the top's handle
/// of its directory is `on_top` and every layer applies under it: the
/// top asked by that handle, the layers below by the path, and no walk
/// of the layers above (`reach`).
noinline fn topFirst(o: *const Overlay, on_top: u64, name: []const u8, path: []const u8, target: []u8, whole: bool, out: *Found) void {
    const top = topFs(o);
    out.* = .{};
    var w: vfs.What = undefined;
    top.what_in.?(top.ctx, on_top, name, &w, target);
    if (w.kind == .unknown) {
        out.w.kind = .unknown;
        return;
    }
    gather(o, path, target, whole, bit(o.count) - 1, &w, out);
}

/// What `lasting` says where a layer could not say.
const UNKNOWN: u64 = std.math.maxInt(u64);

/// Whether what `f` found at `path` is a directory of the top layer that
/// a lower layer's may be merged with, whose handle is then that one's
/// (`lasting`): any directory of the top but an opaque one and the
/// overlay's own.
fn mayMerge(o: *const Overlay, path: []const u8, f: *const Found) bool {
    return f.top == 0 and f.w.kind == .directory and !f.w.opaque_dir and o.count > 1 and path.len > 1;
}

/// The handle of the directory `path`, which the top layer has, not
/// opaque (`w`: what the top said of it, which is written over): the
/// one it has for as long as it is there. A directory a lower layer has
/// is known by the topmost such layer's handle of it, before it is
/// copied up (`find` says that layer then) and after, when the top has a
/// directory merged with it: so here that layer is looked for, and only
/// a directory no lower layer has a part of is known by the top's
/// handle. `UNKNOWN`: a layer could not say.
///
/// A lasting handle it is (`vfs.Fs.dirs_last`): the lower layers never
/// change, a directory one of them has a part of is never renamed
/// (`rename`, `error.CrossDevice`), nor is one above it, and one made
/// where it was taken away is opaque, the top's alone; a directory of
/// the top alone is renamed only to where no lower layer has a name, and
/// keeps the top's handle.
///
/// Each lower layer is asked by the path alone first: most directories
/// of the top are in none of them (a userland's tree over the image),
/// and that is one look that ends at the first name the layer has not.
/// Only where one has a directory there is it found out whether it
/// applies (`reach`: no whiteout and no opaque directory above hides
/// it).
///
/// (Each step a function of its own that has returned before the next:
/// a layer is asked under them, deep on a walk's stack.)
noinline fn lasting(o: *const Overlay, path: []const u8, w: *vfs.What) u64 {
    const own = handleOf(0, w.handle);
    const first = lowerDir(o, path, w);
    if (first == 0) return own;
    if (first == 0xff) return UNKNOWN;
    const first_handle = handleOf(first, w.handle);
    const applies = reach(o, path);
    if (applies == 0xff) return UNKNOWN;
    return mergedWith(o, path, applies, .{ first, first_handle, own }, w);
}

/// For `lasting`: the topmost lower layer that has a directory at
/// `path`, asked by the path alone (what it says in `w`); 0: none has,
/// 0xff: one could not say.
noinline fn lowerDir(o: *const Overlay, path: []const u8, w: *vfs.What) u8 {
    for (1..o.count) |i| {
        whatIn(o, i, path, w, &.{});
        if (w.kind == .unknown) return 0xff;
        if (w.kind == .directory) return @intCast(i);
    }
    return 0;
}

/// For `lasting`: the handle of the top's directory `path`, where the
/// lower layers in `applies` (a bit each) apply. As `gather` goes down
/// the layers under the top's directory: the first that applies and has
/// something there is merged with it if that is a directory, and hides
/// the rest if not. `known`: the layer `lowerDir` found, the handle of
/// its directory, and the top's own.
noinline fn mergedWith(o: *const Overlay, path: []const u8, applies: u8, known: [3]u64, w: *vfs.What) u64 {
    const own = known[2];
    for (1..o.count) |i| {
        if (applies & bit(i) == 0) continue;
        if (i == known[0]) return known[1];
        whatIn(o, i, path, w, &.{});
        if (w.kind == .unknown) return UNKNOWN;
        if (w.whiteout) return own;
        if (w.kind == .none) continue;
        return if (w.kind == .directory) handleOf(i, w.handle) else own;
    }
    return own;
}

/// The handle `what` gives for what `f` found at `path` (0: none).
noinline fn handleAt(o: *const Overlay, path: []const u8, f: *const Found) u64 {
    const t = f.top orelse return 0;
    if (!mayMerge(o, path, f)) return handleOf(t, f.w.handle);
    var w = f.w;
    const handle = lasting(o, path, &w);
    return if (handle == UNKNOWN) 0 else handle;
}

/// The layer a handle of `what`'s is of, or null.
fn layerOf(o: *const Overlay, handle: u64) ?*const vfs.Fs {
    const i = handle >> HANDLE_SHIFT;
    return if (i < o.count) o.layers[@intCast(i)] else null;
}

/// `vfs.Fs.node_of`: given to the layer the handle is of; a lower
/// layer's file in a node that follows its copy (`follow`).
fn nodeOf(ctx: *anyopaque, handle: u64, in: *const vfs.Name) ?vfs.Node {
    const o = of(ctx);
    const l = layerOf(o, handle) orelse return null;
    const f = l.node_of orelse return null;
    const i: u8 = @intCast(handle >> HANDLE_SHIFT);
    // A lower layer's file is kept by where it was found (`Follow`): none
    // without the directory (the caller then asks by the path, `lookup`).
    if (i != 0 and in.dir == 0) return null;
    // (The layer is given no directory: the overlay's handle of one is
    // not always the layer's own.)
    const node = f(l.ctx, handle & INNER, &.{}) orelse return null;
    return if (i == 0) node else follow(o, i, in.dir, in.name, node);
}

/// `vfs.Fs.file_meta`, as `nodeOf`.
fn fileMeta(ctx: *anyopaque, handle: u64, out: *vfs.FileMeta) bool {
    const l = layerOf(of(ctx), handle) orelse return false;
    const f = l.file_meta orelse return false;
    if (!f(l.ctx, handle & INNER, out)) return false;
    out.meta.ino = inoIn(@intCast(handle >> HANDLE_SHIFT), out.meta.ino);
    return true;
}

/// `vfs.Fs.meta_at`: what `stat` says of the link, FIFO or directory of
/// the top whose handle `what` gave, by the handle, as `metaOf` says it
/// by the path. A directory's handle lasts (`lasting`): one known by the
/// top's own handle is the top's alone and stays so, which
/// `dirMeta` says as the top does; a directory merged with a lower
/// layer's is given that layer's handle, and the overlay's root (merged
/// too) is not asked here: those, and what a lower layer has (a link of
/// it may be copied up, and its handle does not say whether it is a
/// directory), by the path.
fn metaAt(ctx: *anyopaque, handle: u64, out: *vfs.Meta) bool {
    const o = of(ctx);
    if (handle >> HANDLE_SHIFT != 0 or handle == handleOf(0, o.layers[0].root)) return false;
    const l = o.layers[0];
    const f = l.meta_at orelse return false;
    return f(l.ctx, handle, out);
}

/// `vfs.Fs.link_of`, as `nodeOf`.
fn linkOf(ctx: *anyopaque, handle: u64, buf: []u8) ?usize {
    const l = layerOf(of(ctx), handle) orelse return null;
    const f = l.link_of orelse return null;
    return f(l.ctx, handle & INNER, buf);
}

/// The layer whose `path` is what is seen, or null if nothing is there;
/// what it is in `f`.
fn topOf(o: *const Overlay, path: []const u8, f: *Found) ?*const vfs.Fs {
    find(o, path, &.{}, false, f);
    const t = f.top orelse return null;
    return o.layers[t];
}

fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
    const o = of(ctx);
    var f: Found = undefined;
    const l = topOf(o, path, &f) orelse return null;
    if (f.w.kind != .file) return null;
    const node = l.lookup(l.ctx, path) orelse return null;
    return if (f.top.? == 0) node else followAt(o, f.top.?, path, node);
}

fn isDir(ctx: *anyopaque, path: []const u8) bool {
    var f: Found = undefined;
    find(of(ctx), path, &.{}, false, &f);
    return f.isDir();
}

fn readLink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
    var f: Found = undefined;
    find(of(ctx), path, buf, false, &f);
    return if (f.top != null and f.w.kind == .symlink) f.w.target_len else null;
}

fn fifoAt(ctx: *anyopaque, path: []const u8) ?u64 {
    var f: Found = undefined;
    find(of(ctx), path, &.{}, false, &f);
    return if (f.top != null and f.w.kind == .fifo) f.w.fifo else null;
}

fn modeOf(ctx: *anyopaque, path: []const u8) ?u16 {
    var f: Found = undefined;
    const l = topOf(of(ctx), path, &f) orelse return null;
    const m = l.mode_of orelse return null;
    return m(l.ctx, path);
}

fn ownerOf(ctx: *anyopaque, path: []const u8) ?[2]u32 {
    var f: Found = undefined;
    const l = topOf(of(ctx), path, &f) orelse return null;
    const m = l.owner_of orelse return null;
    return m(l.ctx, path);
}

/// `vfs.Fs.meta_of`: the topmost layer's, its inode number as `inoIn`
/// says; a directory's as `dirMeta` says.
fn metaOf(ctx: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
    const o = of(ctx);
    var f: Found = undefined;
    find(o, path, &.{}, false, &f);
    const t = f.top orelse return false;
    // (Of the lowest layer: nothing below it to be merged with, and the
    // layers are not asked again.)
    if (f.w.kind == .directory and t + 1 < o.count) return dirMeta(o, path, &f, out);
    return metaIn(o, t, path, out);
}

/// What layer `i` keeps of `path`, numbered as `inoIn` says.
fn metaIn(o: *const Overlay, i: usize, path: []const u8, out: *vfs.Meta) bool {
    const l = o.layers[i];
    const m = l.meta_of orelse return false;
    if (!m(l.ctx, path, out)) return false;
    out.ino = inoIn(i, out.ino);
    return true;
}

/// `metaOf` of the directory `path`, which `f` says the layers have
/// (`find` without `whole`; written over), over all the layers, as
/// overlayfs says it: the topmost layer's, but for a directory merged
/// with a lower layer's, a link count of 1 (its subdirectories are not
/// counted over the layers) and the inode number of the topmost lower
/// layer's (the image's), so that a directory keeps its number when it is
/// copied up. The top's own is asked by the handle `f` has of it where
/// the top says it so (`vfs.Fs.meta_at`), not walked to again.
noinline fn dirMeta(o: *const Overlay, path: []const u8, f: *Found, out: *vfs.Meta) bool {
    mergedOf(o, path, f);
    const t = f.top orelse return false;
    if (!(t == 0 and topMeta(o, f.w.handle, out)) and !metaIn(o, t, path, out)) return false;
    if (f.merged == 0) return true;
    out.nlink = 1;
    if (t != 0) return true;
    var below: vfs.Meta = undefined;
    out.ino = if (metaIn(o, @ctz(f.merged), path, &below)) below.ino else 0;
    return true;
}

/// For `dirMeta`: what the top keeps of its directory `handle`, asked by
/// the handle; false where the top does not say it so.
fn topMeta(o: *const Overlay, handle: u64, out: *vfs.Meta) bool {
    const l = o.layers[0];
    const m = l.meta_at orelse return false;
    return handle != 0 and m(l.ctx, handle, out);
}

/// What `find` with `whole` says of the layers the directory at `path`
/// is merged over (`Found.top` and `Found.merged`; not `Found.under`),
/// made of what `find` without it said (`f`, a directory). With one lower
/// layer and the directory the top's, the top is not walked to again,
/// and no walk of the layers above is made (`reach`) unless the lower
/// layer has a directory at the path: whether the top's is merged with
/// that one is what its handle says (`Kept`, `lasting`).
noinline fn mergedOf(o: *const Overlay, path: []const u8, f: *Found) void {
    const t = f.top orelse return;
    // (The lowest layer's: nothing below to be merged with.)
    if (t + 1 == o.count) return;
    if (o.count != 2) return find(o, path, &.{}, true, f);
    // The overlay's own directory is every layer's.
    if (path.len == 1) {
        f.merged = bit(1);
        return;
    }
    if (f.w.opaque_dir) return;
    var handle = handleOf(0, f.w.handle);
    if (keptByTop(o, handle)) |d| {
        handle = d.handle;
    } else {
        var w = f.w;
        handle = lasting(o, path, &w);
    }
    if (handle == UNKNOWN) {
        f.* = .{ .w = .{ .kind = .unknown } };
        return;
    }
    if (handle >> HANDLE_SHIFT != 0) f.merged = bit(1);
}

/// `find` of a directory to be listed: `Found.top` and `Found.merged` as
/// with `whole` (`mergedOf`); what is no directory as `find` says it.
noinline fn findDir(o: *const Overlay, path: []const u8, f: *Found) void {
    find(o, path, &.{}, false, f);
    if (f.isDir()) mergedOf(o, path, f);
}

/// `vfs.Fs.next`: the top layer's entries, then each lower one's that no
/// layer above has (the file's top comment). The position: the top's
/// own, or `LOWER` with the layer and its own (`NUMBER_SHIFT`).
fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    const o = of(ctx);
    var f: Found = undefined;
    findDir(o, dir, &f);
    if (!f.isDir()) return null;
    const layers = bit(f.top.?) | f.merged;
    const path: []u8 = if (@popCount(layers) > 1) (o.gpa.alloc(u8, PATH_MAX) catch return null) else &.{};
    defer if (path.len != 0) o.gpa.free(path);
    var e: vfs.DirEntry = undefined;
    if (!nextIn(o, dir, layers, cookie, name_buf, path, &e)) return null;
    numberEntry(o, dir, layers, cookie.*, path, &e);
    return e;
}

/// `vfs.Fs.list`: what `next` gives, a batch at a time: the directory
/// found over the layers once for all the entries `to` takes. Each layer
/// is listed as a batch too (`vfs.listIn`). Room for a path is taken
/// only where an entry needs one (`Batch.room`), and once a batch.
fn list(ctx: *anyopaque, dir: []const u8, cookie: *u64, to: *vfs.List) void {
    const o = of(ctx);
    // At the end already (the call after the last batch): no layer asked.
    if (cookie.* & LOWER != 0 and (cookie.* >> NUMBER_SHIFT) & 0x3f >= o.count) return;
    var f: Found = undefined;
    findDir(o, dir, &f);
    if (!f.isDir()) return;
    listLayers(o, dir, bit(f.top.?) | f.merged, cookie, to);
}

/// What a layer's entries go through on their way to a listing (`list`):
/// the names a layer above has left out, the position made the
/// overlay's, the inode number `stat`'s (`numberEntry`).
const Batch = struct {
    o: *const Overlay,
    dir: []const u8,
    layers: u8,
    /// The layer listed.
    i: usize,
    /// Room for a path, from the heap once an entry needs it (`room`).
    path: []u8 = &.{},
    to: *vfs.List,
    /// Past the last entry `to` took.
    cookie: u64,
    /// The layer's positions went past what a position here holds.
    past: bool = false,

    fn take(ctx: *anyopaque, e: *const vfs.DirEntry, after: u64) bool {
        const b: *Batch = @ptrCast(@alignCast(ctx));
        if (b.i != 0 and after > NUMBER_INNER) {
            b.past = true;
            return false;
        }
        const c = if (b.i == 0) after else LOWER | @as(u64, b.i) << NUMBER_SHIFT | after;
        // Only in a directory merged over several layers is a layer above
        // asked about a lower layer's name, or a subdirectory over the
        // layers: then with a path. (None: no more this batch, as if it
        // were full.)
        const asks = @popCount(b.layers) > 1 and (b.i != 0 or e.kind == .directory);
        const path = if (asks) b.room() orelse return false else b.path;
        // Taken, not listed: the next batch starts after it all the same.
        if (b.i != 0 and hiddenAbove(b.o, b.dir, e.name, b.layers & above(b.i), path)) return true;
        var out = e.*;
        numberEntry(b.o, b.dir, b.layers, c, path, &out);
        if (!b.to.put(&out, c)) return false;
        b.cookie = c;
        return true;
    }

    fn room(b: *Batch) ?[]u8 {
        if (b.path.len == 0) b.path = b.o.gpa.alloc(u8, PATH_MAX) catch return null;
        return b.path;
    }
};

/// `list` over the layers in `layers` (a bit each), from `cookie` on.
noinline fn listLayers(o: *const Overlay, dir: []const u8, layers: u8, cookie: *u64, to: *vfs.List) void {
    var i: usize = if (cookie.* & LOWER == 0) 0 else @intCast((cookie.* >> NUMBER_SHIFT) & 0x3f);
    var at: u64 = if (cookie.* & LOWER == 0) cookie.* else cookie.* & NUMBER_INNER;
    var b: Batch = .{ .o = o, .dir = dir, .layers = layers, .i = i, .to = to, .cookie = cookie.* };
    defer if (b.path.len != 0) o.gpa.free(b.path);
    while (i < o.count) : ({
        i += 1;
        at = 0;
    }) {
        if (layers & bit(i) == 0) continue;
        b.i = i;
        b.past = false;
        var inner: vfs.List = .{ .ctx = &b, .take = Batch.take, .name_buf = to.name_buf, .stage = to.stage };
        vfs.listIn(o.layers[i], dir, &at, &inner);
        if (inner.full and !b.past) {
            cookie.* = b.cookie;
            return;
        }
    }
    cookie.* = LOWER | @as(u64, MAX_LAYERS) << NUMBER_SHIFT;
}

/// The inode number of the entry `e` of `dir` that `next` found (at the
/// position `cookie`, which says the layer), as `stat` gives it: a
/// lower layer's as `inoIn` says; in a directory merged over several
/// layers, a subdirectory's as `dirMeta` says (it may be merged too).
/// `path` is room for a path.
noinline fn numberEntry(o: *const Overlay, dir: []const u8, layers: u8, cookie: u64, path: []u8, e: *vfs.DirEntry) void {
    const i: usize = if (cookie & LOWER == 0) 0 else @intCast((cookie >> NUMBER_SHIFT) & 0x3f);
    if (e.kind != .directory or @popCount(layers) == 1) {
        e.ino = inoIn(i, e.ino);
        return;
    }
    var m: vfs.Meta = undefined;
    const p = childPath(path, dir, e.name) orelse {
        e.ino = inoIn(i, e.ino);
        return;
    };
    var f: Found = undefined;
    find(o, p, &.{}, false, &f);
    e.ino = if (f.isDir() and dirMeta(o, p, &f, &m)) m.ino else 0;
}

/// `next` over the layers in `layers` (a bit each), into `out`; false at
/// the end. `path` is room for a directory's path and a name.
noinline fn nextIn(o: *const Overlay, dir: []const u8, layers: u8, cookie: *u64, name_buf: []u8, path: []u8, out: *vfs.DirEntry) bool {
    var i: usize = if (cookie.* & LOWER == 0) 0 else @intCast((cookie.* >> NUMBER_SHIFT) & 0x3f);
    var at: u64 = if (cookie.* & LOWER == 0) cookie.* else cookie.* & NUMBER_INNER;
    while (i < o.count) : ({
        i += 1;
        at = 0;
    }) {
        if (layers & bit(i) == 0) continue;
        const l = o.layers[i];
        const f = l.next orelse continue;
        while (f(l.ctx, dir, &at, name_buf)) |e| {
            if (i != 0 and at > NUMBER_INNER) break; // (past what a position here holds)
            cookie.* = if (i == 0) at else LOWER | @as(u64, i) << NUMBER_SHIFT | at;
            if (i != 0 and hiddenAbove(o, dir, e.name, layers & above(i), path)) continue;
            out.* = e;
            return true;
        }
    }
    cookie.* = LOWER | @as(u64, MAX_LAYERS) << NUMBER_SHIFT;
    return false;
}

/// Whether one of `layers` (a bit each) has anything at `name` in `dir`,
/// a whiteout included: a lower layer's entry of that name is not listed.
fn hiddenAbove(o: *const Overlay, dir: []const u8, name: []const u8, layers: u8, path: []u8) bool {
    const p = childPath(path, dir, name) orelse return false;
    var w: vfs.What = undefined;
    for (0..o.count) |i| {
        if (layers & bit(i) == 0) continue;
        whatIn(o, i, p, &w, &.{});
        if (w.whiteout or w.kind != .none) return true;
    }
    return false;
}

/// `dir` and `name` joined, in `buf`; null if it does not fit.
fn childPath(buf: []u8, dir: []const u8, name: []const u8) ?[]const u8 {
    const base = if (dir.len == 1) "" else dir;
    if (base.len + 1 + name.len > buf.len) return null;
    @memcpy(buf[0..base.len], base);
    buf[base.len] = '/';
    @memcpy(buf[base.len + 1 ..][0..name.len], name);
    return buf[0 .. base.len + 1 + name.len];
}

/// Whether the directory `dir`, which `f` found, holds nothing over all
/// its layers (whiteouts are nothing).
/// Not `nextIn`: a layer's own positions here, which need not fit in a
/// listing's.
noinline fn emptyDir(o: *const Overlay, dir: []const u8, f: *const Found) vfs.Error!bool {
    const path = o.gpa.alloc(u8, PATH_MAX + vfs.NAME_MAX + 1) catch return error.NoSpace;
    defer o.gpa.free(path);
    const layers = bit(f.top.?) | f.merged;
    for (0..o.count) |i| {
        if (layers & bit(i) == 0) continue;
        const l = o.layers[i];
        const next_fn = l.next orelse continue;
        var at: u64 = 0;
        while (next_fn(l.ctx, dir, &at, path[PATH_MAX..])) |e| {
            if (i == 0 or !hiddenAbove(o, dir, e.name, layers & above(i), path[0..PATH_MAX])) return false;
        }
    }
    return true;
}

// Changing: on the top layer

/// The top layer, which changes go to.
fn topFs(o: *const Overlay) *const vfs.Fs {
    return o.layers[0];
}

/// A change begins: its turn taken. What is kept of the layers stays good
/// through it, but for the steps that change a directory (`dirBegins`).
fn lockChanges(o: *const Overlay) void {
    if (o.lock) |l| l.lock(l.ctx);
}

fn unlockChanges(o: *const Overlay) void {
    if (o.lock) |l| l.unlock(l.ctx);
}

/// A step of a change that makes, takes away or renames a directory on
/// the top begins (under the change lock, one at a time): what is kept of
/// the layers is not used, and nothing is kept, until it ends
/// (`Memo.dirs`, odd). The count before it, for `dirEnds`.
fn dirBegins(o: *const Overlay) u64 {
    const was = memoOf(o).dirs.fetchAdd(1, .acq_rel);
    std.debug.assert(was & 1 == 0); // (one at a time, none inside another)
    return was;
}

/// The step `dirBegins` began ends, whether it was made or not: what was
/// kept at or below `a` (and `b`) is dropped, the rest kept.
fn dirEnds(o: *const Overlay, was: u64, a: []const u8, b: ?[]const u8) void {
    const m = memoOf(o);
    _ = m.dirs.fetchAdd(1, .acq_rel);
    m.reached.after(was, was + 2, a, b);
}

// A change is given the name it is of as the directory and the name in it
// that its caller found (`vfs.Name`), by the handle `what` gave the
// directory, and makes of it a `Spot`. A directory a lower layer has a
// part of, and the overlay's own, has the same path for as long as it is
// there (`Kept`), and under it the layers are gone through by the path:
// a read-only layer never changes, so a path in it is always the same
// thing, and the top is changed by nobody else while the change lock is
// held. So what the caller found is looked at under that lock first,
// against the layers: the directory at the path is the one it found
// (`sameDir`) and the name is what it found (`isWas`), else
// `error.Stale`; and the top layer is then changed by its own directory
// and name (`topName`), with what the top is to find there. Under a
// directory of the top alone (its handle the top's: `lasting`) no lower
// layer applies, whatever its path is: a name there is what the top has,
// asked of the top by its directory's handle (`vfs.Fs.what_in`, `findAt`),
// and the top is changed by that directory and name as they are. So is a
// name in a directory a lower layer has a part of once the top's handle
// of its copy is known (`Spot.top`: with one lower layer, which applies
// under it): the top is asked and changed by that handle, the lower layer
// asked by the path, and the directory, kept and not taken away, is the
// one at its path with nothing asked.

/// A name a change is of, as the overlay goes through it: the caller's
/// (`vfs.Name`), with its path in the overlay if its directory is one a
/// lower layer has a part of, or the overlay's own; with no path ("") in
/// a directory of the top alone. Where the name has a path and the top
/// is known to have its directory, with every layer applying under it
/// (the overlay's own, and with one lower layer a kept one whose copy on
/// the top is known, `KeptDir.top`), `dir` is the top's own handle of the
/// directory, not the overlay's (`Spot.top`): the top is asked and
/// changed by it. (No field for it: a `Spot` is in the frames a change
/// of the top is made under.)
const Spot = struct {
    dir: u64,
    name: []const u8,
    was: u64,
    path: []const u8,

    /// The top's own handle of the directory of a name with a path, if
    /// `spotOf` knew it; 0: not known, and the top is asked by the path.
    /// (The overlay's handle of a directory with a path is a lower
    /// layer's, marked with its layer.)
    fn top(at: *const Spot) u64 {
        return if (at.path.len > 1 and at.dir >> HANDLE_SHIFT == 0) at.dir else 0;
    }
};

/// `at` as a `Spot` (into `out`), its path made in the overlay's buffer
/// `k` (under the change lock). `error.NotFound` for a directory a lower
/// layer had a part of that was taken away.
noinline fn spotOf(o: *const Overlay, at: *const vfs.Name, k: u1, out: *Spot) vfs.ChangeError!void {
    out.* = .{ .dir = at.dir, .name = at.name, .was = at.was, .path = "" };
    if (at.name.len == 0) {
        out.path = "/";
        return;
    }
    var dir: []const u8 = "";
    var on_top = topFs(o).root;
    if (at.dir != topFs(o).root) {
        // The top's alone.
        if (at.dir >> HANDLE_SHIFT == 0) return;
        // (`told` gave none it did not keep.)
        const d = keptOf(o, at.dir) orelse return error.Io;
        on_top = d.top.load(.acquire);
        if (on_top == GONE) return error.NotFound;
        dir = d.path;
    }
    if (dir.len + 1 + at.name.len > PATH_MAX) return error.NameTooLong;
    const buf = &o.paths[k];
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = '/';
    @memcpy(buf[dir.len + 1 ..][0..at.name.len], at.name);
    out.path = buf[0 .. dir.len + 1 + at.name.len];
    // (Under the overlay's own directory every layer applies, however
    // many there are; `out.dir` is the top's handle of it already.)
    if (o.count == 2 and on_top != 0) out.dir = on_top;
}

/// What the layers have at `at` (`find`); in a directory of the top
/// alone, what the top has there, asked by the directory's handle.
fn findAt(o: *const Overlay, at: *const Spot, whole: bool, out: *Found) void {
    if (at.top() != 0) return topFirst(o, at.top(), at.name, at.path, &.{}, whole, out);
    if (at.path.len != 0) return find(o, at.path, &.{}, whole, out);
    out.* = .{};
    topWhat(o, at, &out.w);
    if (out.w.kind == .unknown) return;
    if (out.w.whiteout or out.w.kind == .none) {
        out.w = .{ .kind = .none };
        return;
    }
    out.top = 0;
}

/// What the top layer alone has at `at`.
fn topWhat(o: *const Overlay, at: *const Spot, w: *vfs.What) void {
    const top = topFs(o);
    if (at.top() == 0 and at.path.len != 0) return whatIn(o, 0, at.path, w, &.{});
    top.what_in.?(top.ctx, at.dir, at.name, w, &.{});
}

/// `at` as the top layer is given it, into `out` (`topAt`), with `was`
/// for the top to find there.
noinline fn topName(o: *const Overlay, at: *const Spot, was: u64, out: *vfs.Name) vfs.ChangeError!void {
    if (at.top() == 0 and at.path.len != 0) return topAt(o, at.path, was, out);
    out.* = .{ .dir = at.dir, .name = at.name, .was = was };
}

/// The path what is kept of the layers is dropped at and below, after a
/// step that changed a directory at `at` (`dirEnds`): all of it in a
/// directory of the top alone, whose path is not known.
fn memoPath(at: *const Spot) []const u8 {
    return if (at.path.len == 0) "/" else at.path;
}

/// Whether two names of a rename are the same.
fn sameSpot(a: *const Spot, b: *const Spot) bool {
    if (a.path.len != 0 or b.path.len != 0) return std.mem.eql(u8, a.path, b.path);
    return a.dir == b.dir and std.mem.eql(u8, a.name, b.name);
}

/// Whether what the layers have at the name of `at` (`f`, from `find`) is
/// what the caller found there, if it found something.
fn isWas(o: *const Overlay, at: *const Spot, f: *const Found) bool {
    if (at.was == 0 or at.path.len == 1) return true;
    if (f.top == null) return false;
    return isHandle(o, at.path, f, at.was);
}

/// Whether `want` is the handle `what` gives for what `f` found at
/// `path` (`handleAt`), with the layers below asked only if it may be
/// one of theirs: the top's own handle of a directory was given for a
/// directory of the top alone, which never comes to be merged with a
/// lower layer's (`lasting`), so it is that directory's still.
fn isHandle(o: *const Overlay, path: []const u8, f: *const Found, want: u64) bool {
    const t = f.top orelse return false;
    const own = handleOf(t, f.w.handle);
    if (own == want) return want != 0;
    if (want >> HANDLE_SHIFT == 0 or !mayMerge(o, path, f)) return false;
    if (keptByTop(o, own)) |d| return d.handle == want;
    return handleAt(o, path, f) == want;
}

/// The top layer's handle of what `f` found, for the top to find there
/// (`vfs.Name.was`): 0 if it is a lower layer's, or nothing.
fn topWas(f: *const Found) u64 {
    return if (f.top == 0) f.w.handle else 0;
}

/// The directory the caller found the name of `at` in (`at.dir`) is the
/// one at its path now, by its handle (`isHandle`: a directory has one
/// handle, before it is copied up and after): one a lower layer had a
/// part of may have been taken away, and another made there. `error.Stale`
/// if it is another, or none. Nothing is looked at in a directory of the
/// top alone (the top finds it by its handle), in one whose copy on the
/// top is known (`Spot.top`: `spotOf` found it kept and not taken away,
/// and such a one is at its path for as long as it is there) or for the
/// overlay's own directory itself (no directory: `at.dir` 0).
noinline fn sameDir(o: *const Overlay, at: *const Spot) vfs.ChangeError!void {
    if (at.dir == 0 or at.path.len == 0 or at.top() != 0) return;
    const dir = parentOf(at.path);
    if (dir.len == 1) return if (at.dir == topFs(o).root) {} else error.Stale;
    var f: Found = undefined;
    find(o, dir, &.{}, false, &f);
    return sameDirAs(o, at, &f);
}

/// `sameDir` with what the layers have at the directory found already
/// (`d`, by `find`): for a change that looks at the directory itself too.
fn sameDirAs(o: *const Overlay, at: *const Spot, d: *const Found) vfs.ChangeError!void {
    if (at.dir == 0 or at.path.len == 0 or at.top() != 0) return;
    const dir = parentOf(at.path);
    if (dir.len == 1) return if (at.dir == topFs(o).root) {} else error.Stale;
    if (d.w.kind == .unknown) return error.Io;
    if (d.top == null or d.w.kind != .directory) return error.Stale;
    if (!isHandle(o, dir, d, at.dir)) return error.Stale;
}

/// Where something new is to be made in the directory `d` says (`find`
/// of it, without `whole`): it is one, and on the top, copied up if only
/// a lower layer has it (`topDir`, not asked again if the top has it).
fn roomIn(o: *const Overlay, dir: []const u8, d: *const Found) vfs.ChangeError!void {
    if (d.w.kind == .unknown) return error.Io;
    const t = d.top orelse return error.NotFound;
    if (d.w.kind != .directory) return error.NotDirectory;
    if (t != 0) return topDir(o, dir);
}

/// What the caller found (`at`) is what the layers have (`f`, the name's):
/// the name, if it found something there; else the directory.
fn asFound(o: *const Overlay, at: *const Spot, f: *const Found) vfs.ChangeError!void {
    if (at.was != 0) return if (isWas(o, at, f)) {} else error.Stale;
    return sameDir(o, at);
}

/// `path` as the top layer is given it, into `out`: its directory's
/// handle on the top (which must have it: `topDir`) and the last name,
/// with `was` for the top to find there (0: nothing expected).
noinline fn topAt(o: *const Overlay, path: []const u8, was: u64, out: *vfs.Name) vfs.ChangeError!void {
    return vfs.nameIn(topFs(o), path, was, out);
}

/// What a copy of what layer `i` has at `path` is made with: its mode,
/// owner and times, as far as the layer keeps them.
noinline fn copyOf(o: *const Overlay, i: usize, path: []const u8, dir: bool) vfs.CopyOf {
    const l = o.layers[i];
    var c: vfs.CopyOf = .{ .mode = if (dir) 0o755 else 0o777 };
    var m: vfs.Meta = undefined;
    if (l.meta_of) |f| if (f(l.ctx, path, &m)) {
        return .{ .mode = m.mode, .uid = m.uid, .gid = m.gid, .atime = m.atime, .mtime = m.mtime };
    };
    if (l.mode_of) |f| if (f(l.ctx, path)) |mode| {
        c.mode = mode;
    };
    if (l.owner_of) |f| if (f(l.ctx, path)) |owner| {
        c.uid = owner[0];
        c.gid = owner[1];
    };
    return c;
}

/// The directory `path` (one over the layers: the caller found it so) on
/// the top layer, and those above it: each the top has not is made as a
/// copy of the topmost lower one's (`vfs.Fs.mkdir_as`).
noinline fn topDir(o: *const Overlay, path: []const u8) vfs.ChangeError!void {
    var w: vfs.What = undefined;
    whatIn(o, 0, path, &w, &.{});
    if (w.kind == .directory) return;
    var end_at: usize = 1;
    while (true) {
        const slash = std.mem.indexOfScalarPos(u8, path, end_at, '/');
        try copyDir(o, path[0 .. slash orelse path.len]);
        end_at = (slash orelse return) + 1;
    }
}

/// `topDir` of one directory, those above it on the top already.
noinline fn copyDir(o: *const Overlay, path: []const u8) vfs.ChangeError!void {
    var f: Found = undefined;
    whatIn(o, 0, path, &f.w, &.{});
    if (f.w.kind == .directory) return;
    if (f.w.kind != .none and !f.w.whiteout) return error.NotDirectory;
    find(o, path, &.{}, false, &f);
    const t = f.top orelse return error.NotFound;
    if (f.w.kind != .directory) return error.NotDirectory;
    const c = copyOf(o, t, path, true);
    const was = dirBegins(o);
    defer dirEnds(o, was, path, null);
    try makeDir(o, path, &c);
    copyKnown(o, path, handleOf(t, f.w.handle));
}

/// For `copyDir`: the copy just made at `path` of the directory the
/// overlay knows by `handle` (the lower layer's, as `told` gives it) is
/// kept with it (`KeptDir.top`), so that a name in it is asked of the top
/// by the copy's handle from now on (`whatKept`, `spotOf`), as it is of a
/// directory whose copy `told` found. Where the top cannot say its
/// handle, or without memory, the directory goes by its path as before.
noinline fn copyKnown(o: *const Overlay, path: []const u8, handle: u64) void {
    if (handle == 0) return;
    var w: vfs.What = undefined;
    whatIn(o, 0, path, &w, &.{});
    if (w.kind != .directory or w.handle == 0 or w.opaque_dir) return;
    _ = keep(o, handle, path, w.handle);
}

/// A directory on the top layer made as `c` says.
fn makeDir(o: *const Overlay, path: []const u8, c: *const vfs.CopyOf) vfs.ChangeError!void {
    const top = topFs(o);
    var n: vfs.Name = undefined;
    try topAt(o, path, 0, &n);
    if (top.mkdir_as) |f| return f(top.ctx, &n, c);
    // (A top that cannot copy: the mode and owner are made with it, and
    // the times are now, in the one change.)
    const mk = top.mkdir orelse return error.ReadOnly;
    try mk(top.ctx, &n, c.mode, c.uid, c.gid);
}

/// The symbolic link at `path`, which lower layer `i` has, copied to the
/// top (`vfs.Fs.symlink_as`), its directory first. (The directory is made
/// from a frame that holds nothing else, as `copyFile`'s.)
noinline fn copyLink(o: *const Overlay, i: usize, path: []const u8) vfs.ChangeError!void {
    try topDir(o, parentOf(path));
    return copyLinkIn(o, i, path);
}

/// For `copyLink`, once its directory is on the top: the link made. What
/// it is made of is read in `linkCopy`, so that this frame, under the
/// top's making of it, holds no more than that.
noinline fn copyLinkIn(o: *const Overlay, i: usize, path: []const u8) vfs.ChangeError!void {
    const top = topFs(o);
    const buf = o.gpa.alloc(u8, PATH_MAX) catch return error.NoSpace;
    defer o.gpa.free(buf);
    var c: vfs.CopyOf = undefined;
    var at: vfs.Name = undefined;
    const n = try linkCopy(o, i, path, buf, &c, &at);
    if (top.symlink_as) |f| return f(top.ctx, &at, buf[0..n], &c);
    return linkMade(top, &at, buf[0..n], &c);
}

/// For `copyLinkIn`: the link's target into `buf` (its length returned),
/// its mode, owner and times into `c`, and its name on the top into `at`.
noinline fn linkCopy(o: *const Overlay, i: usize, path: []const u8, buf: []u8, c: *vfs.CopyOf, at: *vfs.Name) vfs.ChangeError!usize {
    const l = o.layers[i];
    const read = l.readlink orelse return error.Io;
    const n = read(l.ctx, path, buf) orelse return error.Io;
    if (n > buf.len) return error.NameTooLong;
    c.* = copyOf(o, i, path, false);
    try topAt(o, path, 0, at);
    return n;
}

/// For `copyLinkIn`, on a top without `symlink_as`: the link made, then
/// given its owner.
noinline fn linkMade(top: *const vfs.Fs, at: *const vfs.Name, target: []const u8, c: *const vfs.CopyOf) vfs.ChangeError!void {
    const mk = top.symlink orelse return error.ReadOnly;
    try mk(top.ctx, at, target, c.uid, c.gid);
    if (top.set_owner) |f| try f(top.ctx, at, c.uid, c.gid, false);
}

/// How much of a file is copied at a time: through the heap, not the
/// stack.
const COPY_CHUNK = 64 * 1024;

/// The file at `path`, which lower layer `i` has, copied to the top: its
/// data (unless `keep_data` is false), mode, owner and times, into a file
/// with no name (`vfs.Fs.create_unnamed`: freed by a crash before it is
/// named), which one operation then names (`vfs.Fs.link_unnamed`): at
/// `path`, or with `rename_to` at that name, a whiteout put at `path` in
/// the same operation. Its directory (and `rename_to`'s, which the caller
/// made) is made on the top first. The descriptors open on the lower file
/// follow the copy (`moveFollowers`).
///
/// (The directory is made first, from a frame that holds nothing else:
/// making it goes deep into the top's filesystem, and the copy's nodes
/// and attributes, in `copyFileIn`, are not on the stack then.)
noinline fn copyFile(o: *Overlay, i: u8, path: []const u8, keep_data: bool, rename_to: ?*const Spot) vfs.ChangeError!void {
    try topDir(o, parentOf(path));
    return copyFileIn(o, i, path, keep_data, rename_to);
}

/// For `copyFile`, once its directory is on the top: the copy made and
/// named.
noinline fn copyFileIn(o: *Overlay, i: u8, path: []const u8, keep_data: bool, rename_to: ?*const Spot) vfs.ChangeError!void {
    const top = topFs(o);
    const make_fn = top.create_unnamed orelse return error.ReadOnly;
    const link_fn = top.link_unnamed orelse return error.ReadOnly;
    const l = o.layers[i];
    const lower = l.lookup(l.ctx, path) orelse return error.Io;
    defer vfs.release(&lower);
    const c = copyOf(o, i, path, false);
    const copy = try make_fn(top.ctx, c.mode, c.uid, c.gid);
    defer vfs.release(&copy);
    if (keep_data) try copyData(o, &lower, &copy);
    if (copy.ops.set_times) |f| if (c.atime != null or c.mtime != null) try f(&copy, c.atime, c.mtime);
    try nameCopy(o, link_fn, &copy, path, rename_to);
    moveFollowers(o, i, vfs.inoOf(&lower), &copy);
}

/// For `copyFile`: the copy named on the top (`link`: its
/// `link_unnamed`), at `path`, or at `rename_to` with a whiteout at
/// `path`. A function of its own: the names are not in `copyFile`'s
/// frame while the data is copied.
noinline fn nameCopy(o: *const Overlay, link_fn: @typeInfo(@FieldType(vfs.Fs, "link_unnamed")).optional.child, copy: *const vfs.Node, path: []const u8, rename_to: ?*const Spot) vfs.ChangeError!void {
    const top = topFs(o);
    var at: vfs.Name = undefined;
    try topAt(o, path, 0, &at);
    const to = rename_to orelse return link_fn(top.ctx, copy, &at, null);
    var new: vfs.Name = undefined;
    try topName(o, to, 0, &new);
    return link_fn(top.ctx, copy, &new, &at);
}

/// The bytes of `from` written to `to`, a chunk at a time through the
/// heap.
fn copyData(o: *const Overlay, from: *const vfs.Node, to: *const vfs.Node) vfs.ChangeError!void {
    const size = vfs.sizeOf(from);
    if (size == 0) return;
    const buf = o.gpa.alloc(u8, @intCast(@min(size, COPY_CHUNK))) catch return error.NoSpace;
    defer o.gpa.free(buf);
    var at: u64 = 0;
    while (at < size) {
        const want: usize = @intCast(@min(buf.len, size - at));
        const n = try vfs.readChecked(from, at, buf[0..want]);
        if (n == 0) return error.Io; // (shorter than it said)
        var put: usize = 0;
        while (put < n) {
            const w = try vfs.write(to, at + put, buf[put..n]);
            if (w == 0) return error.NoSpace;
            put += w;
        }
        at += n;
    }
}

/// Before something new is made at `at`: its directory is the one the
/// caller found, nothing is there, and the directory is a directory, on
/// the top too. The directory is asked of the layers once.
/// In a directory of the top alone, the top finds the directory, and
/// what is there, itself.
noinline fn roomFor(o: *const Overlay, at: *const Spot) vfs.ChangeError!void {
    if (at.path.len == 0) return;
    // The directory is there, and on the top (`Spot.top`).
    if (at.top() != 0) return nothingAt(o, at);
    const dir = parentOf(at.path);
    var d: Found = undefined;
    find(o, dir, &.{}, false, &d);
    try sameDirAs(o, at, &d);
    try nothingAt(o, at);
    return roomIn(o, dir, &d);
}

/// Nothing is at `at` over the layers (`error.Exists`).
noinline fn nothingAt(o: *const Overlay, at: *const Spot) vfs.ChangeError!void {
    var f: Found = undefined;
    findAt(o, at, false, &f);
    if (f.w.kind == .unknown) return error.Io;
    if (f.top != null) return error.Exists;
}

fn create(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!vfs.Node {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    var n: vfs.Name = undefined;
    try createdName(o, at, &n);
    const top = topFs(o);
    return top.create.?(top.ctx, &n);
}

/// `create` with the mode and owner the file is to have, where the top
/// makes a file so: one change of the top, not one for the file and one
/// each for its mode and owner (`vfs.Fs.create_as`).
fn createAs(ctx: *anyopaque, at: *const vfs.Name, as: *const vfs.Made) vfs.ChangeError!vfs.Node {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    var n: vfs.Name = undefined;
    try createdName(o, at, &n);
    const top = topFs(o);
    return top.create_as.?(top.ctx, &n, as);
}

/// For `create`: the name in the top a file is made at for `at`, into
/// `out`, if nothing is there. A frame of its own: its spot is not on
/// the stack while the top makes the file.
noinline fn createdName(o: *const Overlay, at: *const vfs.Name, out: *vfs.Name) vfs.ChangeError!void {
    var s: Spot = undefined;
    try spotOf(o, at, 0, &s);
    try roomFor(o, &s);
    try topName(o, &s, 0, out);
}

fn mkdir(ctx: *anyopaque, at: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    var s: Spot = undefined;
    try spotOf(o, at, 0, &s);
    try roomFor(o, &s);
    const was = dirBegins(o);
    defer dirEnds(o, was, memoPath(&s), null);
    return mkdirTop(o, &s, mode, uid, gid);
}

/// `mkdir` on the top, opaque over a whiteout: what a lower layer had
/// there was taken away, and stays away under it.
noinline fn mkdirTop(o: *const Overlay, at: *const Spot, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    const top = topFs(o);
    var w: vfs.What = undefined;
    topWhat(o, at, &w);
    var n: vfs.Name = undefined;
    try topName(o, at, 0, &n);
    if (w.whiteout) if (top.mkdir_opaque) |f| return f(top.ctx, &n, mode, uid, gid);
    const f = top.mkdir orelse return error.ReadOnly;
    return f(top.ctx, &n, mode, uid, gid);
}

fn symlink(ctx: *anyopaque, at: *const vfs.Name, target: []const u8, uid: u32, gid: u32) vfs.ChangeError!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    var s: Spot = undefined;
    try spotOf(o, at, 0, &s);
    try roomFor(o, &s);
    const top = topFs(o);
    const f = top.symlink orelse return error.ReadOnly;
    var n: vfs.Name = undefined;
    try topName(o, &s, 0, &n);
    return f(top.ctx, &n, target, uid, gid);
}

fn mkfifo(ctx: *anyopaque, at: *const vfs.Name, id: u64, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    var s: Spot = undefined;
    try spotOf(o, at, 0, &s);
    try roomFor(o, &s);
    const top = topFs(o);
    const f = top.mkfifo orelse return error.ReadOnly;
    var n: vfs.Name = undefined;
    try topName(o, &s, 0, &n);
    return f(top.ctx, &n, id, mode, uid, gid);
}

fn link(ctx: *anyopaque, old_at: *const vfs.Name, new_at: *const vfs.Name) vfs.ChangeError!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    var pair: [2]Spot = undefined;
    try spotOf(o, old_at, 0, &pair[0]);
    try spotOf(o, new_at, 1, &pair[1]);
    const old = &pair[0];
    const new = &pair[1];
    const was = try linkFrom(o, old);
    try roomFor(o, new);
    // A second name for a file of a lower layer: for its copy.
    if (was.lower) |t| try copyFile(o, t, old.path, true, null);
    return linkTop(o, old, was.top, new);
}

/// For `link`: what is at `old` may be given a second name. The lower
/// layer that has it (it is copied first), or the top's handle of it.
noinline fn linkFrom(o: *const Overlay, old: *const Spot) vfs.ChangeError!struct { lower: ?u8, top: u64 } {
    var f: Found = undefined;
    findAt(o, old, false, &f);
    if (f.w.kind == .unknown) return error.Io;
    try asFound(o, old, &f);
    const t = f.top orelse return error.NotFound;
    if (f.w.kind == .directory) return error.Invalid;
    return .{ .lower = if (t != 0) t else null, .top = topWas(&f) };
}

/// `link` on the top, of what it has at `old` (`was`: its handle there,
/// 0 for a copy just made) to `new`.
noinline fn linkTop(o: *const Overlay, old: *const Spot, was: u64, new: *const Spot) vfs.ChangeError!void {
    const top = topFs(o);
    const l = top.link orelse return error.ReadOnly;
    var pair: [2]vfs.Name = undefined;
    try topName(o, old, was, &pair[0]);
    try topName(o, new, 0, &pair[1]);
    return l(top.ctx, &pair[0], &pair[1]);
}

fn unlink(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    var s: Spot = undefined;
    try spotOf(o, at, 0, &s);
    var f: Found = undefined;
    findAt(o, &s, true, &f);
    if (f.w.kind == .unknown) return error.Io;
    try asFound(o, &s, &f);
    const t = f.top orelse return error.NotFound;
    if (f.w.kind == .directory) return error.IsDirectory;
    return takeAway(o, &s, t, f.under, topWas(&f));
}

/// The name `at`, whose topmost layer is `t` (the top's handle of it
/// `was`) and which the layers `under` have too, taken away: from the
/// top, or a whiteout put there if any layer below would show it.
noinline fn takeAway(o: *const Overlay, at: *const Spot, t: u8, under: u8, was: u64) vfs.ChangeError!void {
    const top = topFs(o);
    var n: vfs.Name = undefined;
    if (t == 0 and under == 0) {
        const f = top.unlink orelse return error.ReadOnly;
        try topName(o, at, was, &n);
        return f(top.ctx, &n);
    }
    const wh = top.whiteout orelse return error.ReadOnly;
    if (t != 0 and at.top() == 0) try topDir(o, parentOf(at.path));
    try topName(o, at, was, &n);
    return wh(top.ctx, &n);
}

fn rmdir(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const o = of(ctx);
    if (at.name.len == 0) return error.Busy; // the mount's own directory
    lockChanges(o);
    defer unlockChanges(o);
    var s: Spot = undefined;
    try spotOf(o, at, 0, &s);
    var f: Found = undefined;
    findAt(o, &s, true, &f);
    if (f.w.kind == .unknown) return error.Io;
    try asFound(o, &s, &f);
    const t = f.top orelse return error.NotFound;
    if (f.w.kind != .directory) return error.NotDirectory;
    // In a directory of the top alone, one of the top alone, which the
    // top finds empty or not itself (nothing of a lower layer in it).
    if (s.path.len == 0) return rmdirAlone(o, &s, topWas(&f));
    const path = s.path;
    if (!try emptyDir(o, path, &f)) return error.NotEmpty;
    // (Its directory on the top before the step: a copy-up is a step of
    // its own, `copyDir`.)
    if (t != 0 and s.top() == 0) try topDir(o, parentOf(path));
    // One a lower layer has a part of: its handle names nothing from now
    // on (`spotOf`), nor its copy's on the top (`lasting`).
    const gone = if (t != 0 or f.merged != 0) handleAt(o, path, &f) else 0;
    const was = dirBegins(o);
    defer dirEnds(o, was, path, null);
    if (t != 0) {
        try takeAway(o, &s, t, f.under, 0);
    } else try rmdirTop(o, &s, f.under != 0, topWas(&f));
    if (gone != 0) if (keptOf(o, gone)) |d| d.top.store(GONE, .release);
}

/// `rmdir` of a directory of the top alone, in one of the top alone.
noinline fn rmdirAlone(o: *const Overlay, at: *const Spot, was: u64) vfs.ChangeError!void {
    const top = topFs(o);
    const f = top.rmdir orelse return error.ReadOnly;
    const n: vfs.Name = .{ .dir = at.dir, .name = at.name, .was = was };
    const begun = dirBegins(o);
    defer dirEnds(o, begun, memoPath(at), null);
    return f(top.ctx, &n);
}

/// `rmdir` of the top's directory `at` (its handle there `was`), empty
/// over all the layers: with a whiteout left if a lower layer would show
/// something there (or the top's holds whiteouts still).
noinline fn rmdirTop(o: *const Overlay, at: *const Spot, leave: bool, was: u64) vfs.ChangeError!void {
    const top = topFs(o);
    var n: vfs.Name = undefined;
    try topName(o, at, was, &n);
    if (!leave) {
        const f = top.rmdir orelse return error.ReadOnly;
        f(top.ctx, &n) catch |e| if (e != error.NotEmpty or top.rmdir_whiteout == null) return e else return top.rmdir_whiteout.?(top.ctx, &n);
        return;
    }
    const f = top.rmdir_whiteout orelse return error.ReadOnly;
    return f(top.ctx, &n);
}

/// Whether `path` is `dir` or below it.
fn within(path: []const u8, dir: []const u8) bool {
    if (dir.len == 1) return true;
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

fn rename(ctx: *anyopaque, old_at: *const vfs.Name, new_at: *const vfs.Name) vfs.ChangeError!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    var pair: [2]Spot = undefined;
    try spotOf(o, old_at, 0, &pair[0]);
    try spotOf(o, new_at, 1, &pair[1]);
    const old = &pair[0];
    const new = &pair[1];
    // (Each look in a frame of its own: `Found` is not small.)
    const from = try renameFrom(o, old, new);
    if (sameSpot(old, new)) return;
    try roomForRename(o, new, from.dir);
    if (from.copy) |t| {
        if (!from.file) {
            try copyLink(o, t, old.path);
        } else if (nothingOnTop(o, new)) {
            // Copied and renamed in one: the copy named `new`, a
            // whiteout at `old`.
            return copyFile(o, t, old.path, true, new);
        } else try copyFile(o, t, old.path, true, null);
    }
    if (!from.dir) return renameTop(o, old, from.was, new, from.leave);
    const was = dirBegins(o);
    defer dirEnds(o, was, memoPath(old), memoPath(new));
    return renameTop(o, old, from.was, new, from.leave);
}

/// `rename` on the top, of what it has at `old` (`was`: its handle
/// there, 0 for a copy just made) to `new`; with `leave`, a whiteout
/// left at `old`.
noinline fn renameTop(o: *const Overlay, old: *const Spot, was: u64, new: *const Spot, leave: bool) vfs.ChangeError!void {
    const top = topFs(o);
    const f = (if (leave) top.rename_whiteout else top.rename) orelse return error.ReadOnly;
    var pair: [2]vfs.Name = undefined;
    try topName(o, old, was, &pair[0]);
    try topName(o, new, 0, &pair[1]);
    return f(top.ctx, &pair[0], &pair[1]);
}

/// What `renameFrom` found of the old name.
const From = struct {
    /// A directory.
    dir: bool = false,
    /// A whiteout is to be left at the old name.
    leave: bool = false,
    /// A link or a file (`file`) of this lower layer, to be copied to the
    /// top first.
    copy: ?u8 = null,
    file: bool = false,
    /// The top's handle of it, if the top has it (`topWas`).
    was: u64 = 0,
};

/// For `rename`: what is at `old` is what the caller found, and may be
/// renamed to `new`. (A directory into itself, where a path is not known,
/// the top refuses: one of the top alone has nothing of a lower layer in
/// it.)
noinline fn renameFrom(o: *const Overlay, old: *const Spot, new: *const Spot) vfs.ChangeError!From {
    var f: Found = undefined;
    findAt(o, old, true, &f);
    if (f.w.kind == .unknown) return error.Io;
    try asFound(o, old, &f);
    const t = f.top orelse return error.NotFound;
    if (f.w.kind == .directory) {
        if (sameSpot(old, new)) return .{ .dir = true };
        if (old.path.len != 0 and new.path.len != 0 and within(new.path, old.path)) return error.Invalid;
        // A directory a lower layer has, or has a part of.
        if (t != 0 or f.merged != 0) return error.CrossDevice;
        return .{ .dir = true, .leave = f.under != 0, .was = f.w.handle };
    }
    if (t == 0) return .{ .leave = f.under != 0, .was = f.w.handle };
    // A file or link of a lower layer: copied.
    if (f.w.kind != .symlink and f.w.kind != .file) return error.ReadOnly;
    return .{ .leave = true, .copy = t, .file = f.w.kind == .file };
}

/// Whether the top has nothing at `at`, or a whiteout: where a copy can
/// be named (`vfs.Fs.link_unnamed`).
fn nothingOnTop(o: *const Overlay, at: *const Spot) bool {
    var w: vfs.What = undefined;
    topWhat(o, at, &w);
    return w.whiteout or w.kind == .none;
}

/// For `rename`: what is at `new` is what the caller found there (its
/// directory, if it found nothing), may be replaced by what is at the old
/// name (a directory if `moving_dir`), and the directory of `new` is on
/// the top. The directory is asked of the layers once.
noinline fn roomForRename(o: *const Overlay, new_at: *const Spot, moving_dir: bool) vfs.ChangeError!void {
    var d: Found = .{};
    // (Or its directory is there, and on the top: `Spot.top`.)
    if (new_at.path.len == 0 or new_at.top() != 0) return replaceable(o, new_at, moving_dir, &d);
    const dir = parentOf(new_at.path);
    find(o, dir, &.{}, false, &d);
    try replaceable(o, new_at, moving_dir, &d);
    return roomIn(o, dir, &d);
}

/// For `roomForRename`: what is at `new` (in the directory `d` says) is
/// what the caller found there and may be replaced.
noinline fn replaceable(o: *const Overlay, new_at: *const Spot, moving_dir: bool, d: *const Found) vfs.ChangeError!void {
    const new = new_at.path;
    var f: Found = undefined;
    findAt(o, new_at, true, &f);
    if (f.w.kind == .unknown) return error.Io;
    if (new_at.was != 0) {
        if (!isWas(o, new_at, &f)) return error.Stale;
    } else try sameDirAs(o, new_at, d);
    // In a directory of the top alone, what is there is the top's alone:
    // the top says what it says of it. (A directory moved below itself
    // the VFS refuses before it asks, `vfs.rename`: that is not known
    // here without the path.)
    if (new.len == 0) return;
    if (f.top) |t| {
        if (f.w.kind == .directory and !moving_dir) return error.IsDirectory;
        if (f.w.kind != .directory and moving_dir) return error.NotDirectory;
        // A directory over one a lower layer has a part of.
        if (moving_dir and (t != 0 or f.merged != 0)) return error.CrossDevice;
    }
    if (moving_dir and (f.under != 0 or coversLower(o, new_at))) return error.CrossDevice;
}

/// Whether the top has a whiteout at `at`: a name a lower layer had,
/// taken away. A directory renamed there would have to be opaque. (None
/// in a directory of the top alone.)
fn coversLower(o: *const Overlay, at: *const Spot) bool {
    var w: vfs.What = undefined;
    topWhat(o, at, &w);
    return w.whiteout;
}

fn setMode(ctx: *anyopaque, at: *const vfs.Name, mode: u16) vfs.ChangeError!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    var n: vfs.Name = undefined;
    try onTop(o, at, &n);
    const top = topFs(o);
    const f = top.set_mode orelse return error.ReadOnly;
    return f(top.ctx, &n, mode);
}

fn setOwner(ctx: *anyopaque, at: *const vfs.Name, uid: ?u32, gid: ?u32, clear_setid: bool) vfs.ChangeError!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    var n: vfs.Name = undefined;
    try onTop(o, at, &n);
    const top = topFs(o);
    const f = top.set_owner orelse return error.ReadOnly;
    return f(top.ctx, &n, uid, gid, clear_setid);
}

/// `vfs.Fs.set_times`: a link's and a directory's too, copied up first.
fn setTimes(ctx: *anyopaque, at: *const vfs.Name, atime: ?i64, mtime: ?i64) vfs.ChangeError!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    var n: vfs.Name = undefined;
    try onTop(o, at, &n);
    const top = topFs(o);
    const f = top.set_times orelse return error.ReadOnly;
    return f(top.ctx, &n, atime, mtime);
}

/// `vfs.Fs.copy_up`: what `at` names on the top layer.
fn copyUp(ctx: *anyopaque, at: *const vfs.Name, keep_data: bool) vfs.ChangeError!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    var s: Spot = undefined;
    try spotOf(o, at, 0, &s);
    _ = try copied(o, &s, keep_data);
}

/// What is at `at` on the top layer, for its metadata to change there
/// (a directory, a link or a file of a lower layer copied up), as the
/// top is given it, into `out`.
noinline fn onTop(o: *Overlay, at: *const vfs.Name, out: *vfs.Name) vfs.ChangeError!void {
    var s: Spot = undefined;
    try spotOf(o, at, 0, &s);
    const was = try copied(o, &s, true);
    return topName(o, &s, was, out);
}

/// What is at `at`, which is what the caller found there, copied to the
/// top layer, if a lower layer's is what is seen there; a file without
/// its data unless `keep_data`. The top's handle of it, if the top had it
/// (0 for a copy just made).
noinline fn copied(o: *Overlay, at: *const Spot, keep_data: bool) vfs.ChangeError!u64 {
    const path = at.path;
    var f: Found = undefined;
    findAt(o, at, false, &f);
    if (f.w.kind == .unknown) return error.Io;
    try asFound(o, at, &f);
    const t = f.top orelse return error.NotFound;
    if (t == 0) return if (path.len == 1) 0 else f.w.handle;
    try switch (f.w.kind) {
        .directory => topDir(o, path),
        .symlink => copyLink(o, t, path),
        .file => copyFile(o, t, path, keep_data, null),
        else => error.ReadOnly,
    };
    return 0;
}

// Open files of lower layers, which follow their copy

/// A file of a lower layer, open: what every node `lookup` and `nodeOf`
/// hand out for it stands for (`follow_ops`), until the last is released.
/// Its reads go to the lower layer's node until the file is copied up
/// (`moveFollowers`), and to the copy's from then on; a change of its
/// mode, owner or times through it copies it up first (`upFor`).
const Follow = struct {
    o: *Overlay,
    /// The next in its chain (`Overlay.files`), while `listed`.
    next: ?*Follow = null,
    /// In the overlay's list (under `files_lock`): until its file is
    /// copied up, or it goes.
    listed: bool = true,
    /// A count for each node handed out; it goes with the last.
    refs: std.atomic.Value(u32) = .init(1),
    /// The lower layer and the file's inode number there: how a copy-up
    /// finds it.
    layer: u8,
    ino: u64,
    /// The lower layer's node, held; and once `up` is set (once, under the
    /// overlay's change lock), the copy's, held too.
    lower: vfs.Node,
    upper: vfs.Node = undefined,
    up: std.atomic.Value(bool) = .init(false),
    /// Where it was found: the overlay's handle of the directory (one a
    /// lower layer has a part of, or the overlay's own: `spotOf` has its
    /// path), and the name in it, in memory of its own. What a change
    /// through it copies up (`upFor`).
    dir: u64,
    name: []u8,

    /// The node its reads go to now.
    fn now(f: *const Follow) *const vfs.Node {
        return if (f.up.load(.acquire)) &f.upper else &f.lower;
    }
};

fn lockFiles(o: *const Overlay) void {
    if (o.files_lock) |l| l.lock(l.ctx);
}

fn unlockFiles(o: *const Overlay) void {
    if (o.files_lock) |l| l.unlock(l.ctx);
}

fn chainOf(layer: u8, ino: u64) usize {
    return @intCast((ino ^ (@as(u64, layer) << 7)) % FILE_CHAINS);
}

/// The record listed for the file `ino` of `layer` that is still held,
/// held once more; null if none is (one whose last node is being let go
/// is not taken). Under `files_lock`.
fn heldListed(o: *Overlay, layer: u8, ino: u64) ?*Follow {
    var it = o.files[chainOf(layer, ino)];
    while (it) |f| : (it = f.next) {
        if (f.layer != layer or f.ino != ino) continue;
        var n = f.refs.load(.monotonic);
        while (n != 0) n = f.refs.cmpxchgWeak(n, n + 1, .acquire, .monotonic) orelse return f;
    }
    return null;
}

/// `f` out of the overlay's list. Under `files_lock`.
fn unlistLocked(o: *Overlay, f: *Follow) void {
    if (!f.listed) return;
    f.listed = false;
    var at = &o.files[chainOf(f.layer, f.ino)];
    while (at.*) |e| : (at = &e.next) {
        if (e == f) {
            at.* = e.next;
            return;
        }
    }
}

/// `follow` for a caller that has the file's path and not its directory
/// (`lookup`): the directory's handle is asked for as `what` gives it,
/// only where no record of the file is there yet.
noinline fn followAt(o: *Overlay, layer: u8, path: []const u8, node: vfs.Node) ?vfs.Node {
    lockFiles(o);
    const had = heldListed(o, layer, vfs.inoOf(&node));
    unlockFiles(o);
    if (had) |f| {
        vfs.release(&node);
        return nodeOfFollow(f);
    }
    const parent = parentOf(path);
    var dir = handleOf(0, topFs(o).root);
    if (parent.len != 1) {
        var w: vfs.What = .{};
        what(o, parent, &w, &.{});
        dir = if (w.kind == .directory) w.handle else 0;
    }
    if (dir == 0) {
        vfs.release(&node);
        return null;
    }
    return follow(o, layer, dir, path[(if (parent.len == 1) 1 else parent.len + 1)..], node);
}

/// The node handed out for the file `name` of the lower layer `layer`,
/// found in the directory whose handle (the overlay's) is `dir`, whose
/// own node is `node` (given over: held by the record, or let go): one of
/// the record already there for it, or of a new one. Null without
/// memory.
noinline fn follow(o: *Overlay, layer: u8, dir: u64, name: []const u8, node: vfs.Node) ?vfs.Node {
    const ino = vfs.inoOf(&node);
    lockFiles(o);
    const had = heldListed(o, layer, ino);
    unlockFiles(o);
    if (had) |f| {
        vfs.release(&node);
        return nodeOfFollow(f);
    }
    const f = o.gpa.create(Follow) catch {
        vfs.release(&node);
        return null;
    };
    const p = o.gpa.dupe(u8, name) catch {
        o.gpa.destroy(f);
        vfs.release(&node);
        return null;
    };
    f.* = .{ .o = o, .layer = layer, .ino = ino, .lower = node, .dir = dir, .name = p };
    lockFiles(o);
    // (Another made one meanwhile: that one.)
    if (heldListed(o, layer, ino)) |g| {
        unlockFiles(o);
        o.gpa.free(p);
        o.gpa.destroy(f);
        vfs.release(&node);
        return nodeOfFollow(g);
    }
    const chain = &o.files[chainOf(layer, ino)];
    f.next = chain.*;
    chain.* = f;
    unlockFiles(o);
    return nodeOfFollow(f);
}

fn nodeOfFollow(f: *Follow) vfs.Node {
    const ops = if (f.lower.ops.meta != null) &follow_ops else &follow_bare_ops;
    return .{ .size = vfs.sizeOf(f.now()), .ctx = @intFromPtr(f), .ops = ops, .ino = inoIn(f.layer, vfs.inoOf(&f.lower)) };
}

/// The descriptors open on the file `ino` of lower layer `layer`, which
/// is copied up now as `copy`: their reads and changes go to it from now
/// on. Under the change lock.
fn moveFollowers(o: *Overlay, layer: u8, ino: u64, copy: *const vfs.Node) void {
    lockFiles(o);
    const f = heldListed(o, layer, ino);
    if (f) |g| unlistLocked(o, g);
    unlockFiles(o);
    const g = f orelse return;
    vfs.retain(copy);
    g.upper = copy.*;
    g.up.store(true, .release);
    releaseFollow(g);
}

fn followOf(node: *const vfs.Node) *Follow {
    return @ptrFromInt(node.ctx);
}

fn releaseFollow(f: *Follow) void {
    if (f.refs.fetchSub(1, .acq_rel) != 1) return;
    const o = f.o;
    lockFiles(o);
    unlistLocked(o, f);
    unlockFiles(o);
    vfs.release(&f.lower);
    if (f.up.load(.acquire)) vfs.release(&f.upper);
    o.gpa.free(f.name);
    o.gpa.destroy(f);
}

/// The file of `f` copied up, if it is not yet: for a change through a
/// descriptor open on it. Where it was found, as any change of a name
/// goes (`spotOf`: the directory by its handle, and the name), and only
/// if the name there is still its file's; else `error.ReadOnly` (it was
/// taken away, or its directory was, and is not copied).
noinline fn upFor(f: *Follow) vfs.Error!void {
    if (f.up.load(.acquire)) return;
    const o = f.o;
    lockChanges(o);
    defer unlockChanges(o);
    if (f.up.load(.acquire)) return;
    var s: Spot = undefined;
    spotOf(o, &.{ .dir = f.dir, .name = f.name }, 0, &s) catch |e| return switch (e) {
        error.NotFound, error.Stale => error.ReadOnly,
        else => |other| other,
    };
    // (A directory of the top alone has no file of a lower layer.)
    if (s.path.len == 0) return error.ReadOnly;
    // As the VFS counts a change of a name it makes: what the cache of
    // names keeps of the name goes.
    const changing = vfs.changeBy(o, s.path);
    defer changing.end();
    if (!stillThere(o, f, s.path)) return error.ReadOnly;
    return copyFile(o, f.layer, s.path, true, null) catch |e| switch (e) {
        error.Stale => error.ReadOnly,
        else => |other| other,
    };
}

/// Whether the name `f` was found by, at `path` now, names its file
/// still.
noinline fn stillThere(o: *const Overlay, f: *const Follow, path: []const u8) bool {
    var found: Found = undefined;
    find(o, path, &.{}, false, &found);
    if (found.top != f.layer or found.w.kind != .file) return false;
    const l = o.layers[f.layer];
    const node = l.lookup(l.ctx, path) orelse return false;
    defer vfs.release(&node);
    return vfs.inoOf(&node) == f.ino;
}

const follow_ops: vfs.Ops = .{
    .read = followRead,
    .read_checked = followReadChecked,
    .read_user = followReadUser,
    .map_object = followMapObject,
    .truncate = followTruncate,
    .size = followSize,
    .on_disk = true,
    .meta = followMeta,
    .set_times = followSetTimes,
    .set_mode = followSetMode,
    .set_owner = followSetOwner,
    .retain = followRetain,
    .release = followRelease,
    .sync = followSync,
    .flush = followFlush,
    .now = followNow,
};

/// `follow_ops` for a lower layer that keeps no metadata but a mode (the
/// initrd's tar headers).
const follow_bare_ops: vfs.Ops = blk: {
    var ops = follow_ops;
    ops.meta = null;
    ops.mode = followMode;
    break :blk ops;
};

/// `vfs.Ops.map_object`: the object of the file its reads go to now (a
/// mapping made before a copy-up goes on mapping the lower file, as on
/// Linux's overlayfs); `Invalid` where that layer has none (the
/// initrd's files: mapped as their own then).
fn followMapObject(node: *const vfs.Node) vfs.Error!vfs.Node {
    const n = followOf(node).now();
    const map = n.ops.map_object orelse return error.Invalid;
    return map(n);
}

fn followRead(node: *const vfs.Node, offset: u64, buf: []u8) usize {
    return vfs.read(followOf(node).now(), offset, buf);
}

fn followReadChecked(node: *const vfs.Node, offset: u64, buf: []u8) vfs.Error!usize {
    return vfs.readChecked(followOf(node).now(), offset, buf);
}

fn followReadUser(node: *const vfs.Node, offset: u64, addr: u64, len: usize) vfs.Error!vfs.UserRead {
    return vfs.readUser(followOf(node).now(), offset, addr, len);
}

fn followTruncate(node: *const vfs.Node, size: u64) vfs.Error!void {
    const f = followOf(node);
    if (!f.up.load(.acquire)) return error.ReadOnly;
    return vfs.truncate(&f.upper, size);
}

fn followSize(node: *const vfs.Node) u64 {
    return vfs.sizeOf(followOf(node).now());
}

fn followMeta(node: *const vfs.Node) vfs.Meta {
    const n = followOf(node).now();
    if (vfs.metaOf(n)) |m| return m;
    return .{ .atime = 0, .mtime = 0, .ctime = 0, .nlink = 1, .mode = vfs.modeOfNode(n) orelse 0o444 };
}

fn followMode(node: *const vfs.Node) u16 {
    return vfs.modeOfNode(followOf(node).now()) orelse 0o444;
}

fn followSetTimes(node: *const vfs.Node, atime: ?i64, mtime: ?i64) vfs.Error!void {
    const f = followOf(node);
    try upFor(f);
    return vfs.setTimes(&f.upper, atime, mtime);
}

fn followSetMode(node: *const vfs.Node, mode: u16) vfs.Error!void {
    const f = followOf(node);
    try upFor(f);
    return vfs.setNodeMode(&f.upper, mode);
}

fn followSetOwner(node: *const vfs.Node, uid: ?u32, gid: ?u32, clear_setid: bool) vfs.Error!void {
    const f = followOf(node);
    try upFor(f);
    return vfs.setNodeOwner(&f.upper, uid, gid, clear_setid);
}

fn followRetain(node: *const vfs.Node) void {
    _ = followOf(node).refs.fetchAdd(1, .monotonic);
}

fn followRelease(node: *const vfs.Node) void {
    releaseFollow(followOf(node));
}

fn followSync(node: *const vfs.Node, data_only: bool) vfs.Error!void {
    return vfs.sync(followOf(node).now(), data_only);
}

fn followFlush(node: *const vfs.Node) vfs.Error!void {
    return vfs.flush(followOf(node).now());
}

fn followNow(node: *const vfs.Node) vfs.Node {
    return vfs.nodeNow(followOf(node).now());
}

// The top's own

/// `vfs.Fs.busy`: mounted for good, or not. The layers are not asked: a
/// node of the overlay is a layer's own and holds that layer, not the
/// overlay, so whether one is in use is for the layer's own unmount to
/// say. A layer's `busy` says more than the overlay's files besides
/// (myfs's: the files it keeps once read, until its unmount lets them
/// go; and what was opened through its own mount), and would keep an
/// overlay over any volume that was read from ever being unmounted.
fn busy(ctx: *anyopaque) bool {
    return of(ctx).fixed;
}

fn sync(ctx: *anyopaque) vfs.Error!void {
    const top = topFs(of(ctx));
    const f = top.sync orelse return;
    return f(top.ctx);
}

/// Linux's overlayfs's `f_type`.
pub const MAGIC: i64 = 0x794c7630;

/// `vfs.Fs.statfs`: the top layer's numbers (what can still be written,
/// none for a top in memory), with overlayfs's type, as Linux's says.
fn statfs(ctx: *anyopaque, out: *vfs.Space) void {
    const top = topFs(of(ctx));
    out.* = .{ .magic = MAGIC, .block_size = 4096, .blocks = 0, .free = 0, .available = 0, .files = 0, .free_files = 0, .read_only = top.create == null };
    if (top.statfs) |f| f(top.ctx, out);
    out.magic = MAGIC;
}
