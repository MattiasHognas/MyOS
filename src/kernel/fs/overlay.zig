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
//! index in their top byte (`HANDLE_SHIFT`).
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
//!   when it is renamed or given an owner, and a directory when it is
//!   given a mode or an owner;
//! - `rename` of a directory a lower layer has, or has a part of, fails
//!   with `error.CrossDevice` (`EXDEV`), as overlayfs's does by default:
//!   `mv` copies and removes. So does a directory renamed over a name a
//!   lower layer has (it would need to be made opaque in the same step,
//!   which myfs's `rename` does not do).
//!
//! **Not yet** (`docs/todo.md`, FS-34): a file of a lower layer is not
//! copied up. Its node is the lower layer's, which cannot be written
//! (`EROFS` to `open` for writing); and its mode, owner, a second name for
//! it and a rename of it are `error.ReadOnly`. A file is replaced by
//! writing a new one and renaming it over the old name, as most programs
//! do; or removed and made again.
//!
//! **Listings** (`next`): the top's entries first (myfs's leave out its
//! whiteouts), then each lower layer's, without the names a layer above
//! has (asked of that layer's `what`, a whiteout included). The position
//! says which layer and where in it (`LOWER`), so nothing is kept in
//! memory and a position stays good.
//!
//! Every function here is called with a layer's own calls under it, which
//! are deep on a kernel stack: frames are kept small (paths are slices of
//! the caller's, or the heap's), and what is done after a layer answered
//! is in a function of its own. This module has no kernel dependencies (the
//! memory and the lock are the caller's), so it is also tested on the host
//! (`tests/host/overlay_test.zig`).

const std = @import("std");
const vfs = @import("../vfs.zig");

/// The most layers an overlay has (Linux's has up to 500 lower ones).
pub const MAX_LAYERS = 4;

/// Where a layer's index is in a handle of the overlay's: the top byte.
/// The top layer's handles are its own; a lower layer's handle that does
/// not fit below is not kept (0).
const HANDLE_SHIFT = 56;
const INNER: u64 = (1 << HANDLE_SHIFT) - 1;

/// A listing's position in a lower layer: this bit, the layer's index
/// from `HANDLE_SHIFT` up, and the layer's own position below (which must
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

/// The overlay: its layers (the caller's, which stay where they are), the
/// memory it takes paths from, and its lock.
pub const Overlay = struct {
    layers: [MAX_LAYERS]*const vfs.Fs = undefined,
    count: u8 = 0,
    gpa: std.mem.Allocator,
    lock: ?Lock = null,
    /// Mounted for good (`busy`).
    fixed: bool = true,
};

/// A filesystem of `layers` (the top first, at least one), into `out`.
/// The layers, and the lock, must stay where they are for as long as it
/// does. For good: `loosen` and `destroy` are for tests. False without
/// memory, or with no layer or more than `MAX_LAYERS`.
pub fn make(gpa: std.mem.Allocator, layers: []const *const vfs.Fs, lock: ?Lock, out: *vfs.Fs) bool {
    if (layers.len == 0 or layers.len > MAX_LAYERS) return false;
    const o = gpa.create(Overlay) catch return false;
    o.* = .{ .gpa = gpa, .lock = lock, .count = @intCast(layers.len) };
    for (layers, 0..) |l, i| o.layers[i] = l;
    fill(out, o);
    return true;
}

noinline fn fill(out: *vfs.Fs, o: *Overlay) void {
    out.* = .{
        .ctx = o,
        .lookup = lookup,
        .is_dir = isDir,
        .next = next,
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
    };
    // Changed only if the top can be.
    if (o.layers[0].create == null) return;
    out.create = create;
    out.mkdir = mkdir;
    out.unlink = unlink;
    out.rmdir = rmdir;
    out.rename = rename;
    out.mkfifo = mkfifo;
    out.symlink = symlink;
    out.set_mode = setMode;
    out.set_owner = setOwner;
    out.link = link;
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

/// What layer `i` has at `path`.
fn whatIn(o: *const Overlay, i: usize, path: []const u8, out: *vfs.What, target: []u8) void {
    vfs.whatIn(o.layers[i], path, out, target);
}

// ---------------------------------------------------------------------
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
noinline fn reach(o: *const Overlay, path: []const u8) u8 {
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

// ---------------------------------------------------------------------
// Looking

fn handleOf(layer: usize, inner: u64) u64 {
    if (inner == 0 or inner > INNER) return 0;
    return inner | @as(u64, layer) << HANDLE_SHIFT;
}

/// `vfs.Fs.what`: the merged result, with the layer's handle marked as
/// its (`handleOf`).
fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
    const o = of(ctx);
    var f: Found = undefined;
    find(o, path, target, false, &f);
    out.* = f.w;
    out.whiteout = false;
    if (f.top) |t| out.handle = handleOf(t, f.w.handle);
}

/// The layer a handle of `what`'s is of, or null.
fn layerOf(o: *const Overlay, handle: u64) ?*const vfs.Fs {
    const i = handle >> HANDLE_SHIFT;
    return if (i < o.count) o.layers[@intCast(i)] else null;
}

/// `vfs.Fs.node_of`: given to the layer the handle is of.
fn nodeOf(ctx: *anyopaque, handle: u64, path: []const u8) ?vfs.Node {
    const l = layerOf(of(ctx), handle) orelse return null;
    const f = l.node_of orelse return null;
    return f(l.ctx, handle & INNER, path);
}

/// `vfs.Fs.file_meta`, as `nodeOf`.
fn fileMeta(ctx: *anyopaque, handle: u64, out: *vfs.FileMeta) bool {
    const l = layerOf(of(ctx), handle) orelse return false;
    const f = l.file_meta orelse return false;
    return f(l.ctx, handle & INNER, out);
}

/// The layer whose `path` is what is seen, or null if nothing is there;
/// what it is in `f`.
fn topOf(o: *const Overlay, path: []const u8, f: *Found) ?*const vfs.Fs {
    find(o, path, &.{}, false, f);
    const t = f.top orelse return null;
    return o.layers[t];
}

fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
    var f: Found = undefined;
    const l = topOf(of(ctx), path, &f) orelse return null;
    if (f.w.kind != .file) return null;
    return l.lookup(l.ctx, path);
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

fn metaOf(ctx: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
    var f: Found = undefined;
    const l = topOf(of(ctx), path, &f) orelse return false;
    const m = l.meta_of orelse return false;
    return m(l.ctx, path, out);
}

/// `vfs.Fs.next`: the top layer's entries, then each lower one's that no
/// layer above has (the file's top comment). The position: the top's
/// own, or `LOWER` with the layer and its own (`HANDLE_SHIFT`).
fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    const o = of(ctx);
    var f: Found = undefined;
    find(o, dir, &.{}, true, &f);
    if (!f.isDir()) return null;
    const path = o.gpa.alloc(u8, PATH_MAX) catch return null;
    defer o.gpa.free(path);
    var e: vfs.DirEntry = undefined;
    return if (nextIn(o, dir, bit(f.top.?) | f.merged, cookie, name_buf, path, &e)) e else null;
}

/// `next` over the layers in `layers` (a bit each), into `out`; false at
/// the end. `path` is room for a directory's path and a name.
noinline fn nextIn(o: *const Overlay, dir: []const u8, layers: u8, cookie: *u64, name_buf: []u8, path: []u8, out: *vfs.DirEntry) bool {
    var i: usize = if (cookie.* & LOWER == 0) 0 else @intCast((cookie.* >> HANDLE_SHIFT) & 0x3f);
    var at: u64 = if (cookie.* & LOWER == 0) cookie.* else cookie.* & INNER;
    while (i < o.count) : ({
        i += 1;
        at = 0;
    }) {
        if (layers & bit(i) == 0) continue;
        const l = o.layers[i];
        const f = l.next orelse continue;
        while (f(l.ctx, dir, &at, name_buf)) |e| {
            if (i != 0 and at > INNER) break; // (past what a position here holds)
            cookie.* = if (i == 0) at else LOWER | @as(u64, i) << HANDLE_SHIFT | at;
            if (i != 0 and hiddenAbove(o, dir, e.name, layers & above(i), path)) continue;
            out.* = e;
            return true;
        }
    }
    cookie.* = LOWER | @as(u64, MAX_LAYERS) << HANDLE_SHIFT;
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

// ---------------------------------------------------------------------
// Changing: on the top layer

/// The top layer, which changes go to.
fn topFs(o: *const Overlay) *const vfs.Fs {
    return o.layers[0];
}

fn lockChanges(o: *const Overlay) void {
    if (o.lock) |l| l.lock(l.ctx);
}

fn unlockChanges(o: *const Overlay) void {
    if (o.lock) |l| l.unlock(l.ctx);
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
noinline fn topDir(o: *const Overlay, path: []const u8) vfs.Error!void {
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
noinline fn copyDir(o: *const Overlay, path: []const u8) vfs.Error!void {
    var f: Found = undefined;
    whatIn(o, 0, path, &f.w, &.{});
    if (f.w.kind == .directory) return;
    if (f.w.kind != .none and !f.w.whiteout) return error.NotDirectory;
    find(o, path, &.{}, false, &f);
    const t = f.top orelse return error.NotFound;
    if (f.w.kind != .directory) return error.NotDirectory;
    const c = copyOf(o, t, path, true);
    return makeDir(o, path, &c);
}

/// A directory on the top layer made as `c` says.
fn makeDir(o: *const Overlay, path: []const u8, c: *const vfs.CopyOf) vfs.Error!void {
    const top = topFs(o);
    if (top.mkdir_as) |f| return f(top.ctx, path, c);
    // (A top that cannot copy: the mode and owner after, the times now.)
    const mk = top.mkdir orelse return error.ReadOnly;
    try mk(top.ctx, path);
    if (top.set_mode) |f| try f(top.ctx, path, c.mode);
    if (top.set_owner) |f| try f(top.ctx, path, c.uid, c.gid);
}

/// The symbolic link at `path`, which lower layer `i` has, copied to the
/// top (`vfs.Fs.symlink_as`), its directory first.
noinline fn copyLink(o: *const Overlay, i: usize, path: []const u8) vfs.Error!void {
    try topDir(o, parentOf(path));
    const top = topFs(o);
    const l = o.layers[i];
    const buf = o.gpa.alloc(u8, PATH_MAX) catch return error.NoSpace;
    defer o.gpa.free(buf);
    const read = l.readlink orelse return error.Io;
    const n = read(l.ctx, path, buf) orelse return error.Io;
    if (n > buf.len) return error.NameTooLong;
    const c = copyOf(o, i, path, false);
    if (top.symlink_as) |f| return f(top.ctx, path, buf[0..n], &c);
    const mk = top.symlink orelse return error.ReadOnly;
    try mk(top.ctx, path, buf[0..n]);
    if (top.set_owner) |f| try f(top.ctx, path, c.uid, c.gid);
}

/// Before something new is made at `path`: nothing is there, and its
/// directory is a directory, on the top too.
noinline fn roomFor(o: *const Overlay, path: []const u8) vfs.Error!void {
    var f: Found = undefined;
    find(o, path, &.{}, false, &f);
    if (f.w.kind == .unknown) return error.Io;
    if (f.top != null) return error.Exists;
    const dir = parentOf(path);
    find(o, dir, &.{}, false, &f);
    if (f.w.kind == .unknown) return error.Io;
    if (f.top == null) return error.NotFound;
    if (f.w.kind != .directory) return error.NotDirectory;
    return topDir(o, dir);
}

fn create(ctx: *anyopaque, path: []const u8) vfs.Error!vfs.Node {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    try roomFor(o, path);
    const top = topFs(o);
    return top.create.?(top.ctx, path);
}

fn mkdir(ctx: *anyopaque, path: []const u8) vfs.Error!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    try roomFor(o, path);
    return mkdirTop(o, path);
}

/// `mkdir` on the top, opaque over a whiteout: what a lower layer had
/// there was taken away, and stays away under it.
noinline fn mkdirTop(o: *const Overlay, path: []const u8) vfs.Error!void {
    const top = topFs(o);
    var w: vfs.What = undefined;
    whatIn(o, 0, path, &w, &.{});
    if (w.whiteout) if (top.mkdir_opaque) |f| return f(top.ctx, path);
    const f = top.mkdir orelse return error.ReadOnly;
    return f(top.ctx, path);
}

fn symlink(ctx: *anyopaque, path: []const u8, target: []const u8) vfs.Error!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    try roomFor(o, path);
    const top = topFs(o);
    const f = top.symlink orelse return error.ReadOnly;
    return f(top.ctx, path, target);
}

fn mkfifo(ctx: *anyopaque, path: []const u8, id: u64) vfs.Error!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    try roomFor(o, path);
    const top = topFs(o);
    const f = top.mkfifo orelse return error.ReadOnly;
    return f(top.ctx, path, id);
}

fn link(ctx: *anyopaque, old: []const u8, new: []const u8) vfs.Error!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    var f: Found = undefined;
    find(o, old, &.{}, false, &f);
    if (f.w.kind == .unknown) return error.Io;
    const t = f.top orelse return error.NotFound;
    if (f.w.kind == .directory) return error.Invalid;
    // A second name for a file of a lower layer is a copy of it (FS-34).
    if (t != 0) return error.ReadOnly;
    try roomFor(o, new);
    const top = topFs(o);
    const l = top.link orelse return error.ReadOnly;
    return l(top.ctx, old, new);
}

fn unlink(ctx: *anyopaque, path: []const u8) vfs.Error!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    var f: Found = undefined;
    find(o, path, &.{}, true, &f);
    if (f.w.kind == .unknown) return error.Io;
    const t = f.top orelse return error.NotFound;
    if (f.w.kind == .directory) return error.IsDirectory;
    return takeAway(o, path, t, f.under);
}

/// The name `path`, whose topmost layer is `t` and which the layers
/// `under` have too, taken away: from the top, or a whiteout put there if
/// any layer below would show it.
noinline fn takeAway(o: *const Overlay, path: []const u8, t: u8, under: u8) vfs.Error!void {
    const top = topFs(o);
    if (t == 0 and under == 0) {
        const f = top.unlink orelse return error.ReadOnly;
        return f(top.ctx, path);
    }
    const wh = top.whiteout orelse return error.ReadOnly;
    if (t != 0) try topDir(o, parentOf(path));
    return wh(top.ctx, path);
}

fn rmdir(ctx: *anyopaque, path: []const u8) vfs.Error!void {
    const o = of(ctx);
    if (path.len == 1) return error.Busy; // the mount's own directory
    lockChanges(o);
    defer unlockChanges(o);
    var f: Found = undefined;
    find(o, path, &.{}, true, &f);
    if (f.w.kind == .unknown) return error.Io;
    const t = f.top orelse return error.NotFound;
    if (f.w.kind != .directory) return error.NotDirectory;
    if (!try emptyDir(o, path, &f)) return error.NotEmpty;
    if (t != 0) return takeAway(o, path, t, f.under);
    return rmdirTop(o, path, f.under != 0);
}

/// `rmdir` of the top's directory `path`, empty over all the layers: with
/// a whiteout left if a lower layer would show something there (or the
/// top's holds whiteouts still).
noinline fn rmdirTop(o: *const Overlay, path: []const u8, leave: bool) vfs.Error!void {
    const top = topFs(o);
    if (!leave) {
        const f = top.rmdir orelse return error.ReadOnly;
        f(top.ctx, path) catch |e| if (e != error.NotEmpty or top.rmdir_whiteout == null) return e else return top.rmdir_whiteout.?(top.ctx, path);
        return;
    }
    const f = top.rmdir_whiteout orelse return error.ReadOnly;
    return f(top.ctx, path);
}

/// Whether `path` is `dir` or below it.
fn within(path: []const u8, dir: []const u8) bool {
    if (dir.len == 1) return true;
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

fn rename(ctx: *anyopaque, old: []const u8, new: []const u8) vfs.Error!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    // (Each look in a frame of its own: `Found` is not small.)
    const from = try renameFrom(o, old, new);
    if (std.mem.eql(u8, old, new)) return;
    try roomForRename(o, new, from.dir);
    if (from.copy) |t| try copyLink(o, t, old);
    const top = topFs(o);
    if (from.leave) {
        const f = top.rename_whiteout orelse return error.ReadOnly;
        return f(top.ctx, old, new);
    }
    const f = top.rename orelse return error.ReadOnly;
    return f(top.ctx, old, new);
}

/// What `renameFrom` found of the old name.
const From = struct {
    /// A directory.
    dir: bool = false,
    /// A whiteout is to be left at the old name.
    leave: bool = false,
    /// A link of this lower layer, to be copied to the top first.
    copy: ?u8 = null,
};

/// For `rename`: what is at `old` may be renamed to `new`.
noinline fn renameFrom(o: *const Overlay, old: []const u8, new: []const u8) vfs.Error!From {
    var f: Found = undefined;
    find(o, old, &.{}, true, &f);
    if (f.w.kind == .unknown) return error.Io;
    const t = f.top orelse return error.NotFound;
    if (f.w.kind == .directory) {
        if (std.mem.eql(u8, old, new)) return .{ .dir = true };
        if (within(new, old)) return error.Invalid;
        // A directory a lower layer has, or has a part of.
        if (t != 0 or f.merged != 0) return error.CrossDevice;
        return .{ .dir = true, .leave = f.under != 0 };
    }
    if (t == 0) return .{ .leave = f.under != 0 };
    // A file of a lower layer is a copy of it (FS-34); a link is copied.
    if (f.w.kind != .symlink) return error.ReadOnly;
    return .{ .leave = true, .copy = t };
}

/// For `rename`: what is at `new` may be replaced by what is at the old
/// name (a directory if `moving_dir`), and the directory of `new` is on
/// the top.
noinline fn roomForRename(o: *const Overlay, new: []const u8, moving_dir: bool) vfs.Error!void {
    var f: Found = undefined;
    find(o, new, &.{}, true, &f);
    if (f.w.kind == .unknown) return error.Io;
    if (f.top) |t| {
        if (f.w.kind == .directory and !moving_dir) return error.IsDirectory;
        if (f.w.kind != .directory and moving_dir) return error.NotDirectory;
        // A directory over one a lower layer has a part of.
        if (moving_dir and (t != 0 or f.merged != 0)) return error.CrossDevice;
    }
    if (moving_dir and (f.under != 0 or coversLower(o, new))) return error.CrossDevice;
    const dir = parentOf(new);
    find(o, dir, &.{}, false, &f);
    if (f.w.kind == .unknown) return error.Io;
    if (f.top == null) return error.NotFound;
    if (f.w.kind != .directory) return error.NotDirectory;
    return topDir(o, dir);
}

/// Whether the top has a whiteout at `path`: a name a lower layer had,
/// taken away. A directory renamed there would have to be opaque.
fn coversLower(o: *const Overlay, path: []const u8) bool {
    var w: vfs.What = undefined;
    whatIn(o, 0, path, &w, &.{});
    return w.whiteout;
}

fn setMode(ctx: *anyopaque, path: []const u8, mode: u16) vfs.Error!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    try onTop(o, path);
    const top = topFs(o);
    const f = top.set_mode orelse return error.ReadOnly;
    return f(top.ctx, path, mode);
}

fn setOwner(ctx: *anyopaque, path: []const u8, uid: ?u32, gid: ?u32) vfs.Error!void {
    const o = of(ctx);
    lockChanges(o);
    defer unlockChanges(o);
    try onTop(o, path);
    const top = topFs(o);
    const f = top.set_owner orelse return error.ReadOnly;
    return f(top.ctx, path, uid, gid);
}

/// What is at `path` on the top layer, for its metadata to change there:
/// a directory or a link of a lower layer copied up. A file of a lower
/// layer is a copy of it (FS-34): `error.ReadOnly`.
noinline fn onTop(o: *const Overlay, path: []const u8) vfs.Error!void {
    var f: Found = undefined;
    find(o, path, &.{}, false, &f);
    if (f.w.kind == .unknown) return error.Io;
    const t = f.top orelse return error.NotFound;
    if (t == 0) return;
    return switch (f.w.kind) {
        .directory => topDir(o, path),
        .symlink => copyLink(o, t, path),
        else => error.ReadOnly,
    };
}

// ---------------------------------------------------------------------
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

fn statfs(ctx: *anyopaque, out: *vfs.Space) void {
    const top = topFs(of(ctx));
    if (top.statfs) |f| f(top.ctx, out);
}
