//! Directories held: what an open directory and a working directory are.
//!
//! A directory a process holds (a descriptor of it, its working
//! directory) is an object, a `Dir`, not the text of the path it was
//! opened by: it is the same directory after a `rename` of it or of a
//! directory above it, and it knows when it was removed. Linux's pinned
//! `dentry`, which `d_move` moves: here the VFS, which every change of a
//! name goes through, tells every held directory of a `rename` and an
//! `rmdir` after the filesystem made it (`moved`, `removed`), and the
//! object's path is rewritten then. So its path is always its present
//! one, for any filesystem, with nothing asked of the filesystem: what
//! `getcwd`, `/proc/self/cwd` and `/proc/self/fd` say, what a view is
//! asked about, and what the calls after a walk still ask a filesystem
//! by.
//!
//! **Where it is in its filesystem** (`Place`): the mount, and what the
//! walk that came to it found there, fixed when it is held: the id the
//! cache of names keeps the names in it under, and the filesystem's
//! handle of it. A filesystem whose handle of a directory lasts
//! (`vfs.Fs.dirs_last`) gives it both, and a walk of a path below it
//! starts there, not at the root (`vfs.From`), so it costs the same
//! however deep the directory is; a directory of a filesystem with no
//! such handle (`id` 0) is walked to by its text.
//!
//! **Reading without locks.** A path relative to a held directory is the
//! most common path there is, so its base is read with no lock and
//! nothing written: one count for all of them (`seq`) is odd while paths
//! are rewritten and moves on by two with every `rename` of a directory
//! and every `rmdir`; a reader notes it (`seen`), reads the text
//! (`textOf`, which may be half rewritten) and uses what it read only if
//! the count is what it noted (`still`). The text's memory stays while
//! the object does: a text that outgrows its block gets a larger one, and
//! the old block waits with the object until it goes (blocks double, so
//! they are less than twice the last one together), so a reader that
//! reads a block just replaced reads memory that is still the object's.
//!
//! **A directory's move, announced** (`moveBegin`, `moveEnd`). The text
//! is rewritten after the filesystem made the change, so between the two
//! it is behind. Whoever renames what may be a directory, or removes
//! one, says so before it asks the filesystem and until the text is
//! rewritten: one at a time, under a lock of the environment's that may
//! be slept on (`Env.moves_lock`), with a flag up meanwhile. A reader
//! that is going to ask a filesystem by the text waits while the flag is
//! up (`awaitMoves`) and uses what it found only if no move began or
//! ended meanwhile (`steady`), else reads and asks again; one that was
//! turned back often enough takes the lock itself for its walk
//! (`movesLock`), and no move runs beside it. So no lookup goes by a
//! text its filesystem has already left. A call that holds the lock so
//! and then renames or removes a directory itself announces its move
//! under it (`Env.moves_mine`).
//!
//! **Held by what a walk found** (`holdAt`). The object of a directory
//! just walked to is put on the list only if no change of a name began
//! in its mount since the walk (`Check`, looked at under the list's
//! lock; `error.Stale` else, and the caller walks again): a rename that
//! began before is seen by the count, and one that begins after finds
//! the object on the list and rewrites it. So an object never has the
//! path its directory had before a rename.
//!
//! **Writing.** The list of held directories, and every change of a
//! text, is under one lock of the environment's (the kernel's: a mutex;
//! memory is taken under it), taken under the lock of the moves if both
//! are. The rewriting itself, while the count is odd, is done with
//! nothing that could put the writer aside (`Env.quiet`: the kernel's
//! interrupts off), since readers spin on an odd count, some with
//! interrupts off themselves.
//!
//! **A removed directory** keeps the path it had (and follows a rename
//! of a directory above that, until the directory it was in is no more
//! either: `Dir.adrift`), so that `..` from it is right; it says it
//! is gone (`isGone`), and keeps what `stat` said of it just before it
//! went (`Dir.last`, which whoever removes it has filled in:
//! `noteLast`), so that `fstat` of it and `stat(".")` in it answer as
//! Linux's: the directory's own metadata, with no link left. Its mode,
//! owner and times are changed there (`changeLast`), in every object of
//! it alike, as Linux's `fchmod`, `fchown` and `futimens` change the
//! inode of a directory that is no more.
//!
//! No kernel dependencies: tested on the host.

const std = @import("std");

/// What the kernel gives (`use`); tests give an allocator and no locks.
pub const Env = struct {
    gpa: std.mem.Allocator,
    ctx: *anyopaque = undefined,
    /// What the list and the texts are changed under: may sleep. Null:
    /// one thread only.
    lock: ?*const fn (ctx: *anyopaque) void = null,
    unlock: ?*const fn (ctx: *anyopaque) void = null,
    /// Around the rewriting of texts: nothing puts the caller aside
    /// between `quiet` and `wake`, which is given what `quiet` returned.
    quiet: ?*const fn () u64 = null,
    wake: ?*const fn (token: u64) void = null,
    /// What a move of a directory is announced under (`moveBegin`), and
    /// a reader turned back too often walks under (`movesLock`): may be
    /// slept on, and is held while a filesystem is asked. Taken before
    /// `lock`, never under it. Null: one thread only.
    moves_ctx: *anyopaque = undefined,
    moves_lock: ?*const fn (ctx: *anyopaque) void = null,
    moves_unlock: ?*const fn (ctx: *anyopaque) void = null,
    /// Whether the caller holds it (`movesLock`): a move it makes then is
    /// announced under it, not taken again (`moveBegin`). Null: never.
    moves_mine: ?*const fn (ctx: *anyopaque) bool = null,
};

var env: ?Env = null;

/// Hold directories with `e` from now on. Once at boot, and by tests
/// (null: none can be held).
pub fn use(e: ?Env) void {
    env = e;
}

/// A block of a path's bytes; the bytes follow it.
const Text = struct {
    /// The block this one replaced, kept until the object goes.
    older: ?*Text,
    cap: u32,

    fn bytes(t: *Text) [*]u8 {
        return @as([*]u8, @ptrCast(t)) + @sizeOf(Text);
    }

    fn make(gpa: std.mem.Allocator, len: usize) ?*Text {
        // A block of a power of two, so that one that outgrows it doubles.
        const whole = std.math.ceilPowerOfTwo(usize, @max(len + @sizeOf(Text), 64)) catch return null;
        const block = gpa.alignedAlloc(u8, .of(Text), whole) catch return null;
        const t: *Text = @ptrCast(block.ptr);
        t.* = .{ .older = null, .cap = @intCast(whole - @sizeOf(Text)) };
        return t;
    }

    fn free(t: *Text, gpa: std.mem.Allocator) void {
        const block: [*]align(@alignOf(Text)) u8 = @ptrCast(t);
        gpa.free(block[0 .. @sizeOf(Text) + t.cap]);
    }
};

/// The bytes of `Dir.last`: Linux's `struct stat` on x86-64.
pub const LAST = 144;

/// Where a held directory is in its filesystem (the top of the file).
pub const Place = struct {
    /// The mount's place in the VFS's table, and its id (0: no mount is
    /// known for it).
    slot: u8 = 0,
    instance: u64 = 0,
    /// What the cache of names keeps the names in it under; 0: nothing a
    /// walk can start from, and it is walked to by its text.
    id: u64 = 0,
    /// The filesystem's handle of it (0: none).
    handle: u64 = 0,
};

/// What `holdAt` looks at under the list's lock: no change of a name is
/// in progress in the mount (`changing`), and none began since the walk
/// (`gen` is still `seen`).
pub const Check = struct {
    gen: *const std.atomic.Value(u64),
    changing: *const std.atomic.Value(u32),
    seen: u64,
};

pub const HoldError = error{ Stale, OutOfMemory };

/// A directory held.
pub const Dir = struct {
    /// One for each holder (an open file, a process's working directory).
    refs: std.atomic.Value(u32) = .init(1),
    /// It was removed (`removed`, or a `rename` put another in its place).
    gone: std.atomic.Value(bool) = .init(false),
    /// Its path now, absolute and plain: `text.bytes()[0..len]`. Changed
    /// only while `seq` is odd.
    len: std.atomic.Value(u32),
    text: std.atomic.Value(*Text),
    /// A larger block made ready for a rewrite, under the lock.
    larger: ?*Text = null,
    /// The list of all, under the lock.
    next: ?*Dir = null,
    prev: ?*Dir = null,
    /// Where it is in its filesystem: never changed.
    place: Place = .{},
    /// Its filesystem finds names without regard to the case of ASCII
    /// letters (`vfs.Fs.fold_case`): a rename or a removal through a name
    /// spelled otherwise is of it all the same.
    fold: bool = false,
    /// `last` was filled in (`noteLast`): read once it is gone.
    has_last: bool = false,
    /// The objects whose `last` one `noteLast` filled in share this
    /// number (0: none): they are of the one directory, and a change of
    /// it once it is gone is a change of each (`changeLast`). Under the
    /// lock.
    kin: u64 = 0,
    /// Gone, and the directory it was in is no more either (removed, or
    /// another put in its place): it follows no rename from now on, as
    /// whatever is at the path it was in is another. Under the lock.
    adrift: bool = false,
    /// What `stat` said of it just before it was removed, as the holder
    /// keeps it (the system calls': Linux's `struct stat`).
    last: [LAST]u8 align(8) = undefined,
};

/// Called with the place of a directory nobody holds any more, if it has
/// a mount (the VFS's count of the directories held in each); set by the
/// VFS.
pub var on_last: ?*const fn (place: *const Place) void = null;

/// Odd while paths are rewritten; on by two with every `moved` and
/// `removed`. On a line of its own: every relative path reads it, and
/// only a rename of a directory and an `rmdir` write it.
var seq: std.atomic.Value(u64) align(64) = .init(0);

/// Not 0 while a directory is being renamed or removed (`moveBegin`): on
/// the count's line, read with it.
var moving: std.atomic.Value(u32) = .init(0);

var first: ?*Dir align(64) = null;

fn lock() void {
    if (env) |e| if (e.lock) |f| f(e.ctx);
}

fn unlock() void {
    if (env) |e| if (e.unlock) |f| f(e.ctx);
}

/// A new object for the directory at `path` (absolute and plain), held
/// once, with no place in a filesystem (it is walked to by its text);
/// null without memory.
pub fn hold(path: []const u8) ?*Dir {
    return holdAt(path, .{}, false, null) catch null;
}

/// A new object for the directory at `path` (absolute and plain), which
/// is at `place` in its filesystem (`fold`: as `Dir.fold`), held once.
/// With `check`, only if no change of a name began in its mount since
/// the walk that found it there (`error.Stale` else: the path may be
/// another's by now, and the caller walks again).
pub fn holdAt(path: []const u8, place: Place, fold: bool, check: ?*const Check) HoldError!*Dir {
    const e = env orelse return error.OutOfMemory;
    if (path.len > std.math.maxInt(u32) / 2) return error.OutOfMemory;
    const t = Text.make(e.gpa, path.len) orelse return error.OutOfMemory;
    const d = e.gpa.create(Dir) catch {
        t.free(e.gpa);
        return error.OutOfMemory;
    };
    @memcpy(t.bytes()[0..path.len], path);
    d.* = .{ .len = .init(@intCast(path.len)), .text = .init(t), .place = place, .fold = fold };
    {
        lock();
        defer unlock();
        const fresh = if (check) |c| c.changing.load(.seq_cst) == 0 and c.gen.load(.seq_cst) == c.seen else true;
        if (fresh) {
            d.next = first;
            if (first) |f| f.prev = d;
            first = d;
            return d;
        }
    }
    t.free(e.gpa);
    e.gpa.destroy(d);
    return error.Stale;
}

/// One more holder of `d`.
pub fn retain(d: *Dir) *Dir {
    _ = d.refs.fetchAdd(1, .monotonic);
    return d;
}

/// A holder of `d` lets go; the object goes with the last. May sleep.
pub fn release(d: *Dir) void {
    if (d.refs.fetchSub(1, .acq_rel) != 1) return;
    const e = env.?;
    {
        lock();
        defer unlock();
        if (d.prev) |p| p.next = d.next else first = d.next;
        if (d.next) |n| n.prev = d.prev;
    }
    if (d.place.instance != 0) if (on_last) |f| f(&d.place);
    var t: ?*Text = d.text.load(.monotonic);
    while (t) |block| {
        t = block.older;
        block.free(e.gpa);
    }
    e.gpa.destroy(d);
}

/// The count to read a held directory by: noted before `textOf` and
/// `isGone`, whose answers are used only if `still` says so after.
pub fn seen() u64 {
    while (true) {
        const s = seq.load(.seq_cst);
        if (s & 1 == 0) return s;
        std.atomic.spinLoopHint();
    }
}

/// Whether no directory was renamed or removed since `s` was noted.
pub fn still(s: u64) bool {
    return seq.load(.seq_cst) == s;
}

/// Whether a directory is being renamed or removed right now: its
/// filesystem may have made the change, and the texts are not rewritten
/// yet. A reader that is going to ask a filesystem by a text waits
/// (`awaitMoves`).
pub fn isMoving() bool {
    return moving.load(.seq_cst) != 0;
}

/// `still`, and no move is in progress: what a filesystem was asked by a
/// text read at `s` was asked by the path the directory had all the
/// while. (A move that began after `s` either is still in progress, or
/// has ended and moved the count, or was refused and changed nothing.)
///
/// The flag is looked at first, then the count. The other way round, a
/// whole move could come between the two looks: the count read before
/// its texts were rewritten, the flag after it was taken down. The
/// caller had asked its filesystem after that move's change (by a path
/// the directory no longer had), and was told all was steady. With the
/// flag first, a flag down after a move that changed what was asked
/// means the move has ended, and its count is seen; a move that begins
/// after the flag was seen down changes its filesystem after what was
/// asked, which was asked by the path the directory had.
pub fn steady(s: u64) bool {
    return steadyAround(s, struct {
        fn none() void {}
    }.none);
}

/// `steady`, with `between` run between its two looks: for tests, which
/// make a whole move there.
pub inline fn steadyAround(s: u64, comptime between: fn () void) bool {
    if (moving.load(.seq_cst) != 0) return false;
    between();
    return seq.load(.seq_cst) == s;
}

/// A move of a directory (a `rename` of what may be one, an `rmdir`)
/// begins: before its filesystem is asked. One at a time; may sleep.
/// `moveEnd` once the texts are rewritten (`moved`, `removed`), or the
/// filesystem refused.
/// A caller that holds the lock already (`movesLock`: a call made again
/// with no move beside its walk, which then renames or removes a
/// directory itself) announces its move under it.
pub fn moveBegin() void {
    if (movesMine()) {
        nested = true;
    } else movesLock();
    moving.store(1, .seq_cst);
}

pub fn moveEnd() void {
    moving.store(0, .seq_cst);
    if (nested) {
        nested = false;
    } else movesUnlock();
}

/// The move in progress was begun by the holder of the lock, which lets
/// go of it itself (`moveBegin`). Written by that holder only.
var nested = false;

/// Whether the caller holds the lock of the moves.
fn movesMine() bool {
    const e = env orelse return false;
    const f = e.moves_mine orelse return false;
    return f(e.moves_ctx);
}

/// No move of a directory begins until `movesUnlock`: for a reader that
/// was turned back too often, around its walk. May sleep.
pub fn movesLock() void {
    if (env) |e| if (e.moves_lock) |f| f(e.moves_ctx);
}

pub fn movesUnlock() void {
    if (env) |e| if (e.moves_unlock) |f| f(e.moves_ctx);
}

/// Wait until the move in progress, if any, has ended. May sleep: with
/// nothing held that a move waits for.
pub fn awaitMoves() void {
    if (!isMoving()) return;
    movesLock();
    movesUnlock();
}

/// The path of `d`, as it is read with nothing held: memory of the
/// object's that stays while the caller holds `d`, whose bytes are the
/// path only if `still` says so once they have been used (copied, made a
/// path from). (The length is read before the block: a block is never
/// smaller than one before it, so the length fits whichever block is
/// read.)
pub fn textOf(d: *const Dir) []const u8 {
    const len = d.len.load(.seq_cst);
    return d.text.load(.seq_cst).bytes()[0..len];
}

/// Whether `d` was removed; as `textOf`, to be used if `still`.
pub fn isGone(d: *const Dir) bool {
    return d.gone.load(.seq_cst);
}

/// What `stat` said of `d` just before it was removed, with the changes
/// made of it since (`changeLast`), into `out`; false if nobody noted it
/// (the caller makes it up then). For a directory that is gone.
pub fn lastOf(d: *const Dir, out: *[LAST]u8) bool {
    lock();
    defer unlock();
    if (!d.has_last) return false;
    out.* = d.last;
    return true;
}

/// A change of a directory that is gone, made on what is kept of it
/// (`Dir.last`), as Linux changes the inode of a removed directory that
/// is still open (its mode, owner, times): `f` is given `last` under the
/// list's lock, and `noted` false if nobody noted it (`f` makes it up
/// then, as `stat` does), and changes it, or says false if it is not
/// what the change was decided by (another changed it meanwhile: the
/// caller decides again). What it changed is then what each object of
/// the same directory keeps (`Dir.kin`). Null if `d` is not gone (the
/// caller changes the directory in its filesystem); else what `f` said.
/// `f` takes no lock and no memory.
pub fn changeLast(d: *Dir, ctx: *anyopaque, f: *const fn (ctx: *anyopaque, last: *[LAST]u8, noted: bool) bool) ?bool {
    lock();
    defer unlock();
    if (!d.gone.load(.seq_cst)) return null;
    const changed = f(ctx, &d.last, d.has_last);
    if (!changed) return false;
    d.has_last = true;
    if (d.kin == 0) return true;
    var it = first;
    while (it) |other| : (it = other.next) {
        if (other != d and other.kin == d.kin and other.gone.load(.monotonic)) other.last = d.last;
    }
    return true;
}

/// The number the next `noteLast` gives the objects it fills in
/// (`Dir.kin`): under the lock.
var next_kin: u64 = 1;

/// What `copy` gives.
pub const Copy = struct {
    text: []const u8,
    gone: bool,
    /// The count it was read at (`still`, `steady`).
    seen: u64,
};

/// The path of `d` now, copied into `buf`, and whether it was removed;
/// null if `buf` is too short. For a caller that uses the path for longer
/// than a copy takes.
pub fn copy(d: *const Dir, buf: []u8) ?Copy {
    while (true) {
        const s = seen();
        const text = textOf(d);
        if (text.len > buf.len) {
            if (still(s)) return null;
            continue;
        }
        @memcpy(buf[0..text.len], text);
        const gone = isGone(d);
        if (still(s)) return .{ .text = buf[0..text.len], .gone = gone, .seen = s };
    }
}

/// Whether `a` and `b` are the same bytes; with `fold`, ASCII letters in
/// either case are the same.
fn same(a: []const u8, b: []const u8, fold: bool) bool {
    return if (fold) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

/// Whether `path` is `dir` or below it.
fn within(path: []const u8, dir: []const u8, fold: bool) bool {
    if (dir.len == 1) return true;
    return path.len >= dir.len and same(path[0..dir.len], dir, fold) and (path.len == dir.len or path[dir.len] == '/');
}

/// The text of `d`, under the lock.
fn textNow(d: *const Dir) []const u8 {
    return d.text.load(.monotonic).bytes()[0..d.len.load(.monotonic)];
}

/// Whether a `rename` of the directory `old` moves `d`: a held directory
/// at it or below it; a removed one only below it (the one at `old` is
/// then another, made since), and only while the directories above it
/// are still the ones it was in (not `adrift`).
fn moves(d: *const Dir, old: []const u8, fold: bool) bool {
    if (d.adrift) return false;
    const text = textNow(d);
    if (!within(text, old, fold and d.fold)) return false;
    return !d.gone.load(.monotonic) or text.len > old.len;
}

/// The directory at `path` is no more (removed, or another put in its
/// place): the removed ones held below it are `adrift`. Under the lock.
fn setAdrift(path: []const u8, fold: bool) void {
    var it = first;
    while (it) |d| : (it = d.next) {
        if (!d.gone.load(.monotonic)) continue;
        const text = textNow(d);
        if (text.len > path.len and within(text, path, fold and d.fold)) d.adrift = true;
    }
}

/// The directory at `old` was given the name `new` (both absolute and
/// plain; what was at `new`, an empty directory if anything, is no
/// more): every held directory at `old` or below it is at or below `new`
/// from now on. Called by the VFS once the filesystem made the change;
/// for what may not be a directory too (nothing is held at or below a
/// file). A held directory whose longer path there is no memory for is
/// lost: it says it is gone.
pub fn moved(old: []const u8, new: []const u8) void {
    movedAs(old, new, false);
}

/// `moved` in a filesystem that finds names without regard to the case
/// of ASCII letters, if `fold` (`Dir.fold`): its held directories are
/// found by `old` and `new` however those are spelled.
pub fn movedAs(old: []const u8, new: []const u8, fold: bool) void {
    if (std.mem.eql(u8, old, new)) return;
    const e = env orelse return;
    lock();
    defer unlock();
    // What was at `new` is no more: the removed ones held below it were
    // in it, and are not moved by a rename of what is there from now on.
    setAdrift(new, fold);
    // Larger blocks first, where a path outgrows its own: memory is not
    // taken while the count is odd.
    var any = false;
    var it = first;
    while (it) |d| : (it = d.next) {
        const text = textNow(d);
        if (!d.gone.load(.monotonic) and same(text, new, fold and d.fold)) any = true;
        if (!moves(d, old, fold)) continue;
        any = true;
        const new_len = new.len + (text.len - old.len);
        if (new_len > d.text.load(.monotonic).cap) d.larger = Text.make(e.gpa, new_len);
    }
    if (!any) {
        _ = seq.fetchAdd(2, .seq_cst);
        return;
    }
    const token = if (e.quiet) |f| f() else 0;
    _ = seq.fetchAdd(1, .seq_cst);
    // What was at `new` first: a directory moved there is not it. (One
    // at `old` itself that only differs in its spelling is the one
    // moved.)
    it = first;
    while (it) |d| : (it = d.next) {
        if (same(textNow(d), new, fold and d.fold) and !moves(d, old, fold)) d.gone.store(true, .seq_cst);
    }
    it = first;
    while (it) |d| : (it = d.next) {
        if (!moves(d, old, fold)) continue;
        const len = d.len.load(.monotonic);
        const new_len = new.len + (len - old.len);
        var t = d.text.load(.monotonic);
        if (new_len > t.cap) {
            const larger = d.larger orelse {
                d.gone.store(true, .seq_cst); // (no memory: lost)
                continue;
            };
            d.larger = null;
            // The rest of the path, which the smaller block has, first.
            @memcpy(larger.bytes()[new.len..new_len], t.bytes()[old.len..len]);
            larger.older = t;
            t = larger;
            d.text.store(t, .seq_cst);
        } else {
            // The rest of the path moved up or down in the block.
            const to = t.bytes()[new.len..new_len];
            const from = t.bytes()[old.len..len];
            if (new.len > old.len) std.mem.copyBackwards(u8, to, from) else std.mem.copyForwards(u8, to, from);
        }
        @memcpy(t.bytes()[0..new.len], new);
        d.len.store(@intCast(new_len), .seq_cst);
    }
    _ = seq.fetchAdd(1, .seq_cst);
    if (e.wake) |f| f(token);
}

/// The directory at `path` was removed (`rmdir`): a held one at it says
/// so from now on. Called by the VFS once the filesystem removed it.
pub fn removed(path: []const u8) void {
    removedAs(path, false);
}

/// `removed`, with `fold` as `movedAs`'s.
pub fn removedAs(path: []const u8, fold: bool) void {
    if (env == null) return;
    lock();
    defer unlock();
    setAdrift(path, fold);
    var it = first;
    while (it) |d| : (it = d.next) {
        if (d.gone.load(.monotonic)) continue;
        if (same(textNow(d), path, fold and d.fold)) d.gone.store(true, .seq_cst);
    }
    _ = seq.fetchAdd(2, .seq_cst);
}

/// The directory at `path` is about to be removed, or to have another
/// put in its place: what `stat` says of it now is kept in each object
/// held of it (`Dir.last`), asked of `fill` once, if there is such an
/// object (not under the list's lock: `fill` asks a filesystem). Called by
/// whoever removes it, with the move announced (`moveBegin`) and the
/// change counted in its mount, so that nobody comes to hold it between
/// this and `removed`.
pub fn noteLast(path: []const u8, fold: bool, fill: *const fn (path: []const u8, out: *[LAST]u8) bool) void {
    if (env == null) return;
    // The first object of it, held meanwhile, is filled in with the
    // list's lock let go: `fill` asks a filesystem, which is not done
    // under it. (Nothing else writes `last` of a directory not gone, and
    // nothing reads it before `has_last`, which is set under the lock.)
    const got = found: {
        lock();
        defer unlock();
        var it = first;
        while (it) |d| : (it = d.next) {
            if (d.gone.load(.monotonic)) continue;
            if (same(textNow(d), path, fold and d.fold)) break :found retain(d);
        }
        return;
    };
    defer release(got);
    if (!fill(path, &got.last)) return;
    lock();
    defer unlock();
    const kin = next_kin;
    next_kin += 1;
    var it = first;
    while (it) |d| : (it = d.next) {
        if (d.gone.load(.monotonic)) continue;
        if (!same(textNow(d), path, fold and d.fold)) continue;
        if (d != got) d.last = got.last;
        d.has_last = true;
        d.kin = kin;
    }
}

/// How many directories are held: for tests.
pub fn count() usize {
    lock();
    defer unlock();
    var n: usize = 0;
    var it = first;
    while (it) |d| : (it = d.next) n += 1;
    return n;
}
