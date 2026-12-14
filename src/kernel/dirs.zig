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
//! All of this is read while the caller has the object (its process's
//! lock for a working directory, the open file of a descriptor's), and
//! nothing of the object is read or written once the caller has let it
//! go: the path is walked after that, when another thread may have let
//! go of the directory for the last time. What the walk needs of the
//! object goes with it as values (`vfs.From`): its place, and the two
//! words its cell of permission bits holds (`Dir.attrs`); what a walk
//! asked of the directory's bits is written to the cell by its caller,
//! once it has the directory again (`vfs.From.keep`). So a relative
//! path writes nothing to the object but that, once for a directory.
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
//! **The tree** (`Node`). A directory of a filesystem whose handles of
//! directories last, held through a mount whose own directory has one
//! (`holdNode`), is a node in a tree of the directories held and those
//! above them, each known by its filesystem and handle (`Key`: the
//! filesystem's identity, `vfs.Fs.ident`, which a mount of one of its
//! directories shares), and knowing its parent and its name: Linux's
//! `dentry` tree, kept only as far as something is held. One directory
//! seen through two mounts (a volume and a tree of it mounted elsewhere)
//! is one node, held by an object for each mount. A `rename` and an
//! `rmdir` tell the tree of the directory itself, by its key
//! (`movedNode`, `removedNode`): the node gets its new parent and name,
//! and every object below it its path again (`rebuild`), whichever mount
//! the call was made through and whatever path it was given. Such an
//! object's path is made from the tree, as far up as its mount's own
//! directory (`Dir.root`), after the mount's path (`Dir.base`), together
//! with the handles of the directories on the way (`handlesOf`), which
//! `..` from it starts at (`vfs.Above`): its parent, wherever that went,
//! and nothing if that was removed. Moved where its mount does not reach
//! (out from under a mounted directory, through the volume), it says so
//! (`isOutside`) and is no path a walk goes by. `getcwd` and `/proc` ask
//! for the path built anew from the tree, under the lock (`pathOf`).
//! The filesystems the kernel makes up (`/proc`, `/sys`, `/dev/pts`) have
//! lasting handles too, which say what a directory is (a process's by its
//! ID): nothing renames or removes their directories, and a process's
//! that ends is told by its filesystem, which finds nothing in it from
//! then on. Where the filesystem has no lasting handles (FAT32) the
//! object keeps the text it was held by and is told by its path, as
//! above (`moved`, `removed`).
//!
//! No kernel dependencies: tested on the host.

const std = @import("std");
const dirattrs = @import("dirattrs.zig");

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

/// A block of a path's bytes, and of the handles of the directories on
/// it (`handlesOf`): the handles follow it, the bytes them.
const Text = struct {
    /// The block this one replaced, kept until the object goes.
    older: ?*Text,
    cap: u32,
    hcap: u32,

    fn handles(t: *Text) [*]u64 {
        return @ptrCast(@alignCast(@as([*]u8, @ptrCast(t)) + @sizeOf(Text)));
    }

    fn bytes(t: *Text) [*]u8 {
        return @as([*]u8, @ptrCast(t)) + @sizeOf(Text) + @as(usize, t.hcap) * 8;
    }

    /// A block for `len` bytes and `hlen` handles, and at least as many
    /// of each as `at_least` has room for: a block is never smaller than
    /// one before it in either (`textOf`, `handlesOf`).
    fn make(gpa: std.mem.Allocator, len: usize, hlen: usize, at_least: ?*const Text) ?*Text {
        // Each of a power of two, so that one that outgrows it doubles.
        const old_cap: usize = if (at_least) |t| t.cap else 0;
        const old_hcap: usize = if (at_least) |t| t.hcap else 0;
        const cap = std.math.ceilPowerOfTwo(usize, @max(len, old_cap, 48)) catch return null;
        const hcap: usize = if (hlen == 0 and old_hcap == 0) 0 else std.math.ceilPowerOfTwo(usize, @max(hlen, old_hcap, 4)) catch return null;
        if (cap > std.math.maxInt(u32) or hcap > std.math.maxInt(u32) / 8) return null;
        const block = gpa.alignedAlloc(u8, .of(Text), @sizeOf(Text) + hcap * 8 + cap) catch return null;
        const t: *Text = @ptrCast(block.ptr);
        t.* = .{ .older = null, .cap = @intCast(cap), .hcap = @intCast(hcap) };
        return t;
    }

    fn free(t: *Text, gpa: std.mem.Allocator) void {
        const block: [*]align(@alignOf(Text)) u8 = @ptrCast(t);
        gpa.free(block[0 .. @sizeOf(Text) + @as(usize, t.hcap) * 8 + t.cap]);
    }
};

/// What a directory of the tree is known by (`Node`): its filesystem
/// (`vfs.Fs.ident`: a filesystem and a subtree of it are one) and that
/// filesystem's handle of it, which lasts (`vfs.Fs.dirs_last`).
pub const Key = struct {
    ident: usize,
    handle: u64,

    fn eql(a: Key, b: Key) bool {
        return a.ident == b.ident and a.handle == b.handle;
    }
};

/// A handle in a held directory's list (`handlesOf`) for a directory on
/// its path that was removed: a walk starts at none such.
pub const GONE: u64 = std.math.maxInt(u64);

/// A directory of the tree (the top: "The tree"): one for each
/// directory a held one is, or is below, in a filesystem whose handles of
/// directories last. Under the lock, all of it.
const Node = struct {
    key: Key,
    /// One for each object of it, and one for each node in it.
    refs: u32 = 1,
    /// The directory it is in; null for the directory of a mount it was
    /// first held through, until it is held through a mount it is below
    /// the directory of.
    parent: ?*Node = null,
    /// Its name in `parent`: in `short` if it fits (most do), so a node is
    /// one block of memory.
    name: []u8 = &.{},
    short: [SHORT]u8 = undefined,
    /// It was removed, or another put in its place.
    gone: bool = false,
    /// The next in its bucket (`buckets`).
    next: ?*Node = null,
};

/// The longest name a node keeps in itself (`Node.short`).
const SHORT = 32;

/// `name` given to `n` (copied), in place of the one it had; false
/// without memory, with the old name kept.
fn nameNode(gpa: std.mem.Allocator, n: *Node, name: []const u8) bool {
    const own: []u8 = if (name.len <= SHORT) n.short[0..name.len] else gpa.dupe(u8, name) catch return false;
    freeName(gpa, n);
    std.mem.copyForwards(u8, own, name);
    n.name = own;
    return true;
}

fn freeName(gpa: std.mem.Allocator, n: *Node) void {
    if (n.name.len > SHORT) gpa.free(n.name);
    n.name = &.{};
}

/// The nodes, by their keys, under the lock.
const BUCKETS = 64;
var buckets: [BUCKETS]?*Node = @splat(null);
/// How many there are: read with no lock by a `rename` that looks
/// whether any held directory may be its to tell (`anyNodes`).
var node_count: std.atomic.Value(usize) = .init(0);

fn bucketOf(k: Key) *?*Node {
    const h = (k.handle ^ (k.ident >> 4)) *% 0x9E37_79B9_7F4A_7C15;
    return &buckets[@intCast(h >> 58)];
}

fn find(k: Key) ?*Node {
    var it = bucketOf(k).*;
    while (it) |n| : (it = n.next) if (n.key.eql(k)) return n;
    return null;
}

/// A new node of `k` in `parent` (which it holds once more) with the name
/// `name` (copied), in its bucket, held by nobody yet: by what is put in
/// it, or by an object (else `prune` takes it away); null without memory.
fn makeNode(gpa: std.mem.Allocator, k: Key, parent: ?*Node, name: []const u8) ?*Node {
    const n = gpa.create(Node) catch return null;
    n.* = .{ .key = k, .refs = 0, .parent = parent };
    if (!nameNode(gpa, n, name)) {
        gpa.destroy(n);
        return null;
    }
    if (parent) |p| p.refs += 1;
    const b = bucketOf(k);
    n.next = b.*;
    b.* = n;
    _ = node_count.fetchAdd(1, .monotonic);
    return n;
}

/// One holder of `n` lets go (`prune`).
fn dropNode(gpa: std.mem.Allocator, n: *Node) void {
    n.refs -= 1;
    prune(gpa, n);
}

/// `n` taken away if nothing holds it, and then the one it is in if
/// nothing holds that any more, and so up.
fn prune(gpa: std.mem.Allocator, node: *Node) void {
    var at: ?*Node = node;
    while (at) |n| {
        if (n.refs != 0) return;
        const b = bucketOf(n.key);
        if (b.* == n) b.* = n.next else {
            var it = b.*;
            while (it) |o| : (it = o.next) if (o.next == n) {
                o.next = n.next;
                break;
            };
        }
        _ = node_count.fetchSub(1, .monotonic);
        at = n.parent;
        if (n.parent) |p| p.refs -= 1;
        freeName(gpa, n);
        gpa.destroy(n);
    }
}

/// The way `chain` gives, from its first directory, put in the tree
/// where the tree does not have it: the node it ends at, held by nobody
/// more than before (the caller holds it, or `prune`s it). The directory
/// of a mount that was first held through it (no parent known), found
/// here below another, is put in the one it is in. Null without memory,
/// with what was made taken away again.
fn wayIn(gpa: std.mem.Allocator, chain: *const Chain) ?*Node {
    const k0: Key = .{ .ident = chain.ident, .handle = chain.handles[0] };
    var prev = find(k0) orelse (makeNode(gpa, k0, null, "") orelse return null);
    var start: usize = 1;
    for (chain.handles[1..]) |h| {
        const at = nameAt(chain.names, start);
        start = at.next;
        const k: Key = .{ .ident = chain.ident, .handle = h };
        if (find(k)) |n| {
            if (n.parent == null and n != prev) {
                if (!nameNode(gpa, n, at.name)) {
                    prune(gpa, prev);
                    return null;
                }
                n.parent = prev;
                prev.refs += 1;
            }
            prev = n;
            continue;
        }
        prev = makeNode(gpa, k, prev, at.name) orelse {
            prune(gpa, prev);
            return null;
        };
    }
    return prev;
}

/// Whether `n` is the directory `root` of its filesystem, or below it.
fn reaches(node: *const Node, root: u64) bool {
    var at: ?*const Node = node;
    while (at) |n| : (at = n.parent) if (n.key.handle == root) return true;
    return false;
}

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
    /// Where it is in its filesystem: changed only when its mount is
    /// moved (`rehomed`), with the count odd.
    place: Place = .{},
    /// Its permission bits and owner, as a checked walk that began at it
    /// last read them (`dirattrs.zig`: such a walk comes to it by no
    /// name, so no entry of the cache of names keeps them).
    /// Read into a walk's start while the caller has the object, and
    /// written by the caller after the walk (`vfs.From.of`, `keep`): a
    /// walk has no pointer to it.
    attrs: dirattrs.Cell = .{},
    /// Whether a mount lies below it, as the VFS last found out by its
    /// path, with what that answer is good for (`vfs.heldClear`: this
    /// count and the VFS's of its mounts); 0: never looked. Where none
    /// does, a walk from it meets no mount point, and needs no text to
    /// ask for one by.
    below: std.atomic.Value(u64) = .init(0),
    /// Its directory in the tree (`Node`), for one of a filesystem whose
    /// handles of directories last; null: it goes by its text, which the
    /// path of a `rename` rewrites (`movedAs`). Never changed.
    node: ?*Node = null,
    /// With a node: the path of the mount it is held through, which its
    /// text begins with (the mount's memory, which stays while it is
    /// held), and the handle of the mount's own directory, up to which
    /// its text is made from the tree.
    base: []const u8 = "",
    root: u64 = 0,
    /// How many handles its text block has (`handlesOf`): one for each
    /// directory from the mount's own to it. Changed only while `seq` is
    /// odd.
    hlen: std.atomic.Value(u32) = .init(0),
    /// With a node: it was moved, through another mount of its
    /// filesystem, to where the mount it is held through does not reach.
    /// Its text is the last it had there, which nothing goes by.
    outside: std.atomic.Value(bool) = .init(false),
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
    const t = Text.make(e.gpa, path.len, 0, null) orelse return error.OutOfMemory;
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

/// Where a directory of a filesystem whose handles of directories last
/// is, as a walk through one of its mounts found it (`holdNode`,
/// `movedNode`).
pub const Chain = struct {
    /// Its filesystem (`Key.ident`).
    ident: usize,
    /// The path of the mount (what the text of a directory held through
    /// it begins with): stays for as long as such a directory is held.
    base: []const u8,
    /// The handle of the mount's own directory.
    root: u64,
    /// The names from the directory of `handles[0]` to the one held, a
    /// path below it ("/a/b"; "/" for none).
    names: []const u8,
    /// The handle of each directory on the way: the first (the mount's
    /// own, or with `from_parent` the one the last name is in), then one
    /// for each name.
    handles: []const u64,
    /// `handles[0]` is the directory the last name is in, which the tree
    /// is to have, as far up as the mount's own directory, already
    /// (`error.Partial` else: the caller finds the whole way).
    from_parent: bool = false,
};

pub const NodeError = HoldError || error{Partial};

/// The `i`th name of `names` (a path, "/" for none), and where the next
/// begins.
fn nameAt(names: []const u8, start: usize) struct { name: []const u8, next: usize } {
    const end = std.mem.indexOfScalarPos(u8, names, start, '/') orelse names.len;
    return .{ .name = names[start..end], .next = end + 1 };
}

/// A new object for the directory `chain` leads to, held once, which is
/// at `place` in its filesystem, and in the tree with every directory
/// above it as far as the mount's own: its text is made from the tree,
/// and a `rename` or `rmdir` of it or of one above it, through whichever
/// mount of the filesystem, is told by the object (`movedNode`,
/// `removedNode`). With `check`, as `holdAt`'s. A directory on the way
/// that the tree does not have yet is put in it only if no directory was
/// renamed or removed since the count `since` was noted, before the walk
/// that found the way (`steady`): the tree has every move of a directory
/// it has, and a walk's answer from before another may be another's by
/// now. `error.Stale` if not, or if the tree has a directory on the way
/// elsewhere than the walk found it: the caller walks again.
pub fn holdNode(place: Place, chain: *const Chain, check: ?*const Check, since: ?u64) NodeError!*Dir {
    const e = env orelse return error.OutOfMemory;
    if (chain.handles.len == 0) return error.OutOfMemory;
    const d = e.gpa.create(Dir) catch return error.OutOfMemory;
    d.* = .{ .len = .init(0), .text = .init(undefined), .place = place, .base = chain.base, .root = chain.root };
    lock();
    defer unlock();
    const fresh = if (check) |c| c.changing.load(.seq_cst) == 0 and c.gen.load(.seq_cst) == c.seen else true;
    if (!fresh) {
        e.gpa.destroy(d);
        return error.Stale;
    }
    const top = chain.handles[0];
    const first_node = find(.{ .ident = chain.ident, .handle = top });
    if (chain.from_parent) {
        const p = first_node orelse {
            e.gpa.destroy(d);
            return error.Partial;
        };
        if (p.gone or !reaches(p, chain.root)) {
            e.gpa.destroy(d);
            return error.Partial;
        }
    }
    // What the tree has looked at first, and nothing changed if it is
    // not where the walk found it.
    {
        var prev: ?*Node = first_node;
        var known = first_node != null;
        var start: usize = 1;
        for (chain.handles[1..]) |h| {
            const at = nameAt(chain.names, start);
            start = at.next;
            const n = find(.{ .ident = chain.ident, .handle = h }) orelse {
                if (since) |s| if (!steady(s)) {
                    e.gpa.destroy(d);
                    return error.Stale;
                };
                known = false;
                prev = null;
                continue;
            };
            const where = n.parent == null or (known and n.parent == prev and std.mem.eql(u8, n.name, at.name));
            if (n.gone or !where or (!known and n.parent != null)) {
                e.gpa.destroy(d);
                return error.Stale;
            }
            prev = n;
            known = true;
        }
    }
    // Then what it does not have put in, from the top; the last held by
    // the object.
    const n = wayIn(e.gpa, chain) orelse {
        e.gpa.destroy(d);
        return error.OutOfMemory;
    };
    n.refs += 1;
    d.node = n;
    if (rebuild(e, d, true)) {
        d.next = first;
        if (first) |f| f.prev = d;
        first = d;
        return d;
    }
    dropNode(e.gpa, n);
    e.gpa.destroy(d);
    return error.OutOfMemory;
}

/// The text of `d` (with a node) as the tree has it: its length and its
/// count of handles, or null if the tree does not reach the directory of
/// the mount it is held through (`Dir.outside`).
fn measure(d: *const Dir) ?struct { len: usize, hlen: usize } {
    var len: usize = 0;
    var hlen: usize = 1;
    var at: *const Node = d.node.?;
    while (at.key.handle != d.root) {
        len += 1 + at.name.len;
        hlen += 1;
        at = at.parent orelse return null;
    }
    const base = if (d.base.len == 1) 0 else d.base.len;
    return .{ .len = if (base + len == 0) 1 else base + len, .hlen = hlen };
}

/// The text and the handles of `d` (with a node) as the tree has them,
/// written into `t`, which has room (`measure`).
fn fillFrom(d: *const Dir, t: *Text, len: usize, hlen: usize) void {
    const bytes = t.bytes();
    const handles = t.handles();
    var end = len;
    var h = hlen;
    var at: *const Node = d.node.?;
    while (true) {
        h -= 1;
        handles[h] = if (at.gone) GONE else at.key.handle;
        if (at.key.handle == d.root) break;
        end -= at.name.len;
        @memcpy(bytes[end..][0..at.name.len], at.name);
        end -= 1;
        bytes[end] = '/';
        at = at.parent.?;
    }
    if (d.base.len != 1) {
        @memcpy(bytes[0..d.base.len], d.base);
    } else if (len == 1) bytes[0] = '/';
}

/// `d`'s text and handles made again from the tree, under the lock: a
/// larger block made if they outgrow theirs (false without memory). With
/// `new`, for an object not on the list yet, whose block is made here;
/// else for one that is, with the count odd (`retell`), its larger block
/// made ready before (`ready`).
fn rebuild(e: Env, d: *Dir, new: bool) bool {
    const m = measure(d) orelse {
        if (new) return false;
        d.outside.store(true, .seq_cst);
        return true;
    };
    if (new) {
        const t = Text.make(e.gpa, m.len, m.hlen, null) orelse return false;
        fillFrom(d, t, m.len, m.hlen);
        d.text.store(t, .seq_cst);
        d.len.store(@intCast(m.len), .seq_cst);
        d.hlen.store(@intCast(m.hlen), .seq_cst);
        d.gone.store(d.node.?.gone, .seq_cst);
        return true;
    }
    var t = d.text.load(.monotonic);
    if (m.len > t.cap or m.hlen > t.hcap) {
        const larger = d.larger orelse {
            d.gone.store(true, .seq_cst); // (no memory: lost)
            return false;
        };
        d.larger = null;
        larger.older = t;
        fillFrom(d, larger, m.len, m.hlen);
        t = larger;
        d.text.store(t, .seq_cst);
    } else fillFrom(d, t, m.len, m.hlen);
    d.len.store(@intCast(m.len), .seq_cst);
    d.hlen.store(@intCast(m.hlen), .seq_cst);
    d.outside.store(false, .seq_cst);
    if (d.node.?.gone) d.gone.store(true, .seq_cst);
    return true;
}

/// For `retell`, before the count is made odd: a larger block for `d`
/// where its text or handles outgrow its own (no memory is taken while
/// the count is odd).
fn ready(e: Env, d: *Dir) void {
    const m = measure(d) orelse return;
    const t = d.text.load(.monotonic);
    if (m.len > t.cap or m.hlen > t.hcap) {
        if (d.larger == null) d.larger = Text.make(e.gpa, m.len, m.hlen, t);
    }
}

/// Whether the tree has `n` on the way from `d`'s directory up.
fn below(d: *const Dir, n: *const Node) bool {
    var at: ?*const Node = d.node;
    while (at) |x| : (at = x.parent) if (x == n) return true;
    return false;
}

/// The objects whose way up goes through `a` or `b` made again from the
/// tree (their texts and handles), with the count odd meanwhile; and the
/// count moved on by two either way. Under the lock.
fn retell(e: Env, a: ?*const Node, b: ?*const Node) void {
    var it = first;
    while (it) |d| : (it = d.next) {
        if (d.node == null) continue;
        if ((a != null and below(d, a.?)) or (b != null and below(d, b.?))) ready(e, d);
    }
    const token = if (e.quiet) |f| f() else 0;
    _ = seq.fetchAdd(1, .seq_cst);
    it = first;
    while (it) |d| : (it = d.next) {
        if (d.node == null) continue;
        if ((a != null and below(d, a.?)) or (b != null and below(d, b.?))) _ = rebuild(e, d, false);
    }
    _ = seq.fetchAdd(1, .seq_cst);
    if (e.wake) |f| f(token);
}

/// Whether the tree has any directory: a `rename` or `rmdir` with none
/// asks nothing more (`movedNode`). Read with no lock.
pub fn anyNodes() bool {
    return node_count.load(.monotonic) != 0;
}

/// Whether the tree has the directory `k`: whether a `rename` of it
/// has anything to tell (`movedNode`).
pub fn hasNode(k: Key) bool {
    if (env == null or k.handle == 0) return false;
    lock();
    defer unlock();
    return find(k) != null;
}

/// The directory `moved_handle` of the filesystem `chain.ident` was given the
/// name `name` in the directory `chain` leads to (through the mount the
/// `rename` was made in), and what had that name (`over`, its handle; 0:
/// nothing, or not a directory) is no more. Each object of it, and of a
/// directory below it, held through whichever mount, is at its new path
/// from now on, made from the tree (`retell`), and each of `over` is
/// gone. Called by the VFS once the filesystem made the change, with the
/// move announced (`moveBegin`); `chain` only matters if the tree has
/// `moved_handle`. A directory the tree cannot follow there (no memory) is lost:
/// its objects say they are gone.
pub fn movedNode(moved_handle: u64, chain: *const Chain, name: []const u8, over: u64) void {
    const e = env orelse return;
    lock();
    defer unlock();
    const gone_node: ?*Node = if (over != 0 and over != moved_handle) find(.{ .ident = chain.ident, .handle = over }) else null;
    if (gone_node) |g| g.gone = true;
    const x = find(.{ .ident = chain.ident, .handle = moved_handle });
    if (x) |n| {
        if (chain.handles.len == 0 or !placeNode(e, n, chain, name)) n.gone = true;
    }
    if (x == null and gone_node == null) {
        _ = seq.fetchAdd(2, .seq_cst);
        return;
    }
    // The objects of what was there, and of the one moved if it is lost.
    var it = first;
    while (it) |d| : (it = d.next) {
        if (d.node) |dn| if (dn.gone) d.gone.store(true, .seq_cst);
    }
    retell(e, x, gone_node);
}

/// `n` put in the directory `chain` leads to, under the name `name`: the
/// way there put in the tree where it is not. False without memory.
fn placeNode(e: Env, n: *Node, chain: *const Chain, name: []const u8) bool {
    const to = wayIn(e.gpa, chain) orelse return false;
    // (Into itself, or below: the filesystem refused that.)
    if (onWay(to, n)) {
        prune(e.gpa, to);
        return false;
    }
    if (!nameNode(e.gpa, n, name)) {
        prune(e.gpa, to);
        return false;
    }
    to.refs += 1;
    const old = n.parent;
    n.parent = to;
    if (old) |o| dropNode(e.gpa, o);
    return true;
}

/// Whether `n` is on the way up from `from` (or is it).
fn onWay(from: *const Node, n: *const Node) bool {
    var at: ?*const Node = from;
    while (at) |x| : (at = x.parent) if (x == n) return true;
    return false;
}

/// The directory `k` was removed (`rmdir`): its objects say so from now
/// on, and a walk from one below it does not start there (`handlesOf`).
/// Called by the VFS once the filesystem removed it.
pub fn removedNode(k: Key) void {
    const e = env orelse return;
    lock();
    defer unlock();
    const n = find(k) orelse {
        _ = seq.fetchAdd(2, .seq_cst);
        return;
    };
    n.gone = true;
    var it = first;
    while (it) |d| : (it = d.next) {
        if (d.node == n) d.gone.store(true, .seq_cst);
    }
    retell(e, n, null);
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
        if (d.node) |n| dropNode(e.gpa, n);
    }
    if (d.place.instance != 0) if (on_last) |f| f(&d.place);
    if (d.larger) |t| t.free(e.gpa);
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

/// The count as it is, without waiting while it is odd: for a walk that
/// notes it before it looks (`Walked.moves`, `holdNode`). An odd count
/// gives one `steady` never says of again.
pub fn noteMoves() u64 {
    const s = seq.load(.seq_cst);
    return if (s & 1 == 0) s else s -% 1;
}

/// The memory held directories are made in; null with none.
pub fn allocator() ?std.mem.Allocator {
    return if (env) |e| e.gpa else null;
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
    /// It was removed; or it is `outside` the mount it is held through,
    /// and its text is where it was last seen there.
    gone: bool,
    /// The count it was read at (`still`, `steady`).
    seen: u64,
    outside: bool = false,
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
        const outside = d.outside.load(.seq_cst);
        const gone = isGone(d) or outside;
        if (still(s)) return .{ .text = buf[0..text.len], .gone = gone, .seen = s, .outside = outside };
    }
}

/// The handles of the directories on `d`'s path, from the directory of
/// the mount it is held through (the first) to its own (the last), `GONE`
/// for one that was removed; none for an object not in the tree. Read as
/// `textOf` (the count is read before the block, which is never smaller
/// than one before it), to be used if `still`.
pub fn handlesOf(d: *const Dir) []const u64 {
    const n = d.hlen.load(.seq_cst);
    return d.text.load(.seq_cst).handles()[0..n];
}

/// Whether `d` was moved to where the mount it is held through does not
/// reach (`Dir.outside`); as `textOf`, to be used if `still`.
pub fn isOutside(d: *const Dir) bool {
    return d.outside.load(.seq_cst);
}

/// The path of `d` now, made from the tree when it is asked for: the
/// names of the directories from its own up to that of the mount it is
/// held through, after the mount's path, into `buf` (an object not in
/// the tree gives its text); null if `buf` is too short. For `getcwd`
/// and `/proc`, which ask for it seldom. Under the list's lock.
pub fn pathOf(d: *const Dir, buf: []u8) ?Copy {
    lock();
    defer unlock();
    const s = seq.load(.seq_cst);
    if (d.node == null) {
        const text = textNow(d);
        if (text.len > buf.len) return null;
        @memcpy(buf[0..text.len], text);
        return .{ .text = buf[0..text.len], .gone = d.gone.load(.seq_cst), .seen = s };
    }
    const m = measure(d) orelse {
        // Out of the mount's reach: its text is where it was last seen.
        const text = textNow(d);
        if (text.len > buf.len) return null;
        @memcpy(buf[0..text.len], text);
        return .{ .text = buf[0..text.len], .gone = true, .seen = s, .outside = true };
    };
    if (m.len > buf.len) return null;
    var end = m.len;
    var at: *const Node = d.node.?;
    while (at.key.handle != d.root) {
        end -= at.name.len;
        @memcpy(buf[end..][0..at.name.len], at.name);
        end -= 1;
        buf[end] = '/';
        at = at.parent.?;
    }
    if (d.base.len != 1) {
        @memcpy(buf[0..d.base.len], d.base);
    } else if (m.len == 1) buf[0] = '/';
    return .{ .text = buf[0..m.len], .gone = d.gone.load(.seq_cst), .seen = s };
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
    if (d.adrift or d.node != null) return false;
    const text = textNow(d);
    if (!within(text, old, fold and d.fold)) return false;
    return !d.gone.load(.monotonic) or text.len > old.len;
}

/// The directory at `path` is no more (removed, or another put in its
/// place): the removed ones held below it are `adrift`. Under the lock.
fn setAdrift(path: []const u8, fold: bool) void {
    var it = first;
    while (it) |d| : (it = d.next) {
        if (!d.gone.load(.monotonic) or d.node != null) continue;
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
        if (d.node == null and !d.gone.load(.monotonic) and same(text, new, fold and d.fold)) any = true;
        if (!moves(d, old, fold)) continue;
        any = true;
        const new_len = new.len + (text.len - old.len);
        if (new_len > d.text.load(.monotonic).cap) d.larger = Text.make(e.gpa, new_len, 0, d.text.load(.monotonic));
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
        if (d.node == null and same(textNow(d), new, fold and d.fold) and !moves(d, old, fold)) d.gone.store(true, .seq_cst);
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

/// The mount at `from` (its slot and id) was moved: it is the mount at
/// `to` from now on, mounted at `new_base` where it was at `old_base`
/// (neither the root). Every directory held through it is held through
/// the new one, with its path there (`mount --move` on Linux, where the
/// mount itself moves and what is held in it with it), but those of
/// `keep`, which stay with the old mount. `id_of` gives the id the cache
/// of names keeps a directory's names under in the new mount, by its
/// handle. A held directory whose longer path there is no memory for is
/// lost, as in `movedAs`. Places and texts are written with the count
/// odd: a reader that read either meanwhile reads again (`still`). How
/// many objects went over, for the VFS's counts of them.
pub fn rehomed(from: Place, to: Place, old_base: []const u8, new_base: []const u8, keep: []const *const Dir, id_of: *const fn (instance: u64, handle: u64) u64) usize {
    const e = env orelse return 0;
    lock();
    defer unlock();
    const Of = struct {
        fn is(d: *const Dir, f: Place, kept: []const *const Dir) bool {
            if (d.place.instance != f.instance or d.place.slot != f.slot) return false;
            for (kept) |k| if (k == d) return false;
            return true;
        }
    };
    // Larger blocks first: memory is not taken while the count is odd.
    var it = first;
    while (it) |d| : (it = d.next) {
        if (!Of.is(d, from, keep)) continue;
        const t = d.text.load(.monotonic);
        const new_len = if (d.node != null) t.cap + new_base.len else new_base.len + (d.len.load(.monotonic) - old_base.len);
        if (new_len > t.cap and d.larger == null) d.larger = Text.make(e.gpa, new_len, d.hlen.load(.monotonic), t);
    }
    var n: usize = 0;
    const token = if (e.quiet) |f| f() else 0;
    _ = seq.fetchAdd(1, .seq_cst);
    it = first;
    while (it) |d| : (it = d.next) {
        if (!Of.is(d, from, keep)) continue;
        n += 1;
        const id = d.place.id;
        d.place.id = if (id == 0) 0 else if (id == from.instance) to.instance else id_of(to.instance, d.place.handle);
        d.place.slot = to.slot;
        d.place.instance = to.instance;
        if (d.node != null) {
            d.base = new_base;
            _ = rebuild(e, d, false);
            continue;
        }
        const len = d.len.load(.monotonic);
        const new_len = new_base.len + (len - old_base.len);
        var t = d.text.load(.monotonic);
        if (new_len > t.cap) {
            const larger = d.larger orelse {
                d.gone.store(true, .seq_cst); // (no memory: lost)
                continue;
            };
            d.larger = null;
            @memcpy(larger.bytes()[new_base.len..new_len], t.bytes()[old_base.len..len]);
            larger.older = t;
            t = larger;
            d.text.store(t, .seq_cst);
        } else {
            const dst = t.bytes()[new_base.len..new_len];
            const src = t.bytes()[old_base.len..len];
            if (new_base.len > old_base.len) std.mem.copyBackwards(u8, dst, src) else std.mem.copyForwards(u8, dst, src);
        }
        @memcpy(t.bytes()[0..new_base.len], new_base);
        d.len.store(@intCast(new_len), .seq_cst);
    }
    _ = seq.fetchAdd(1, .seq_cst);
    if (e.wake) |f| f(token);
    return n;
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
        if (d.gone.load(.monotonic) or d.node != null) continue;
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
/// this and `removed`. An object in the tree (`Dir.node`) is found by the
/// directory's key, `key` (held through whichever mount), not by `path`.
pub fn noteLast(path: []const u8, fold: bool, key: ?Key, fill: *const fn (path: []const u8, out: *[LAST]u8) bool) void {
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
            if (isOf(d, path, fold, key)) break :found retain(d);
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
        if (!isOf(d, path, fold, key)) continue;
        if (d != got) d.last = got.last;
        d.has_last = true;
        d.kin = kin;
    }
}

/// Whether `d` is of the directory at `path` (`fold` as `movedAs`'s),
/// whose key is `key`: by the key for one in the tree, else by its text.
/// Under the lock.
fn isOf(d: *const Dir, path: []const u8, fold: bool, key: ?Key) bool {
    if (d.node) |n| return if (key) |k| n.key.eql(k) else false;
    return same(textNow(d), path, fold and d.fold);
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
