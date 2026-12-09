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
//! `getcwd`, `/proc/self/cwd` and `/proc/self/fd` say, and what a path
//! relative to it starts from.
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
//! **Writing.** The list of held directories, and every change of a
//! text, is under one lock of the environment's (the kernel's: a mutex;
//! memory is taken under it). The rewriting itself, while the count is
//! odd, is done with nothing that could put the writer aside
//! (`Env.quiet`: the kernel's interrupts off), since readers spin on an
//! odd count, some with interrupts off themselves.
//!
//! **A removed directory** keeps the path it had (and follows a rename
//! of a directory above that), so that `..` from it is right; it says it
//! is gone (`isGone`), and whoever uses it answers as Linux does for a
//! directory that is no more.
//!
//! What this does not give: the filesystem is still asked by the path
//! made from the object, so a walk from a held directory costs as much as
//! one from the root, and a lookup that reads the path just before a
//! `rename` and walks just after it can miss (the system call layer walks
//! again when the count moved meanwhile, which leaves the moment between
//! the filesystem's change and the rewriting). Walks that start at the
//! object's handle close both (`docs/todo.md`, FS-52).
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
};

/// Odd while paths are rewritten; on by two with every `moved` and
/// `removed`. On a line of its own: every relative path reads it, and
/// only a rename of a directory and an `rmdir` write it.
var seq: std.atomic.Value(u64) align(64) = .init(0);

var first: ?*Dir align(64) = null;

fn lock() void {
    if (env) |e| if (e.lock) |f| f(e.ctx);
}

fn unlock() void {
    if (env) |e| if (e.unlock) |f| f(e.ctx);
}

/// A new object for the directory at `path` (absolute and plain), held
/// once; null without memory.
pub fn hold(path: []const u8) ?*Dir {
    const e = env orelse return null;
    if (path.len > std.math.maxInt(u32) / 2) return null;
    const t = Text.make(e.gpa, path.len) orelse return null;
    const d = e.gpa.create(Dir) catch {
        t.free(e.gpa);
        return null;
    };
    @memcpy(t.bytes()[0..path.len], path);
    d.* = .{ .len = .init(@intCast(path.len)), .text = .init(t) };
    lock();
    defer unlock();
    d.next = first;
    if (first) |f| f.prev = d;
    first = d;
    return d;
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

/// What `copy` gives.
pub const Copy = struct {
    text: []const u8,
    gone: bool,
    /// The count it was read at (`still`).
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

/// Whether `path` is `dir` or below it.
fn within(path: []const u8, dir: []const u8) bool {
    if (dir.len == 1) return true;
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

/// Whether a `rename` of the directory `old` moves `d`: a held directory
/// at it or below it; a removed one only below it (the one at `old` is
/// then another, made since).
fn moves(d: *const Dir, old: []const u8) bool {
    const text = d.text.load(.monotonic).bytes()[0..d.len.load(.monotonic)];
    if (!within(text, old)) return false;
    return !d.gone.load(.monotonic) or text.len > old.len;
}

/// The directory at `old` was given the name `new` (both absolute and
/// plain; what was at `new`, an empty directory if anything, is no
/// more): every held directory at `old` or below it is at or below `new`
/// from now on. Called by the VFS once the filesystem made the change;
/// for what may not be a directory too (nothing is held at or below a
/// file). A held directory whose longer path there is no memory for is
/// lost: it says it is gone.
pub fn moved(old: []const u8, new: []const u8) void {
    if (std.mem.eql(u8, old, new)) return;
    const e = env orelse return;
    lock();
    defer unlock();
    // Larger blocks first, where a path outgrows its own: memory is not
    // taken while the count is odd.
    var any = false;
    var it = first;
    while (it) |d| : (it = d.next) {
        const len = d.len.load(.monotonic);
        const text = d.text.load(.monotonic).bytes()[0..len];
        if (!d.gone.load(.monotonic) and std.mem.eql(u8, text, new)) any = true;
        if (!moves(d, old)) continue;
        any = true;
        const new_len = new.len + (len - old.len);
        if (new_len > d.text.load(.monotonic).cap) d.larger = Text.make(e.gpa, new_len);
    }
    if (!any) {
        _ = seq.fetchAdd(2, .seq_cst);
        return;
    }
    const token = if (e.quiet) |f| f() else 0;
    _ = seq.fetchAdd(1, .seq_cst);
    // What was at `new` first: a directory moved there is not it.
    it = first;
    while (it) |d| : (it = d.next) {
        const text = d.text.load(.monotonic).bytes()[0..d.len.load(.monotonic)];
        if (std.mem.eql(u8, text, new)) d.gone.store(true, .seq_cst);
    }
    it = first;
    while (it) |d| : (it = d.next) {
        if (!moves(d, old)) continue;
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
    if (env == null) return;
    lock();
    defer unlock();
    var it = first;
    while (it) |d| : (it = d.next) {
        if (d.gone.load(.monotonic)) continue;
        const text = d.text.load(.monotonic).bytes()[0..d.len.load(.monotonic)];
        if (std.mem.eql(u8, text, path)) d.gone.store(true, .seq_cst);
    }
    _ = seq.fetchAdd(2, .seq_cst);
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
