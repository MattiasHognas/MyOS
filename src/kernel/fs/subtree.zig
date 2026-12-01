//! A directory of one filesystem shown as a filesystem of its own, and,
//! if wanted, laid over a directory of another that is only read.
//!
//! What the system's writable state is mounted with (`sysdisk.zig`): one
//! myfs volume holds `/var`, `/home`, `/root` and `/etc`, and
//! each is put at its place over the read-only image, which the VFS's
//! mounts (a whole filesystem at a path) could not do alone. `/var`,
//! `/home` and `/root` are the volume's directories and nothing else.
//! `/etc` is the volume's directory over the image's: a name is looked
//! for on the volume first and in the image if it is not there, a listing
//! has both (a name once), and everything made or changed goes to the
//! volume. So the image's configuration is there until something is
//! written over it, and a new image brings new defaults for everything
//! that was not.
//!
//! What it does not do, which Linux's overlayfs does: a file of the image
//! is not copied to the volume when it is opened to be written (it is
//! read-only: `EROFS`; a program that rewrites a file by writing a new one
//! and renaming it over the old name, as most do, works, since the new
//! one is made on the volume); and a name of the image cannot be taken
//! away (`unlink`, `rmdir` and a `rename` of it are `EROFS`: there are no
//! "whiteouts"). A name removed from the volume shows the image's again,
//! if it has one.
//!
//! Paths are the VFS's (absolute within the mount, normalized, "/" the
//! mount's own directory); they are given to the two filesystems with
//! their directories' paths before them. The nodes returned are the
//! filesystems' own: nothing is wrapped but names.

const std = @import("std");
const vfs = @import("../vfs.zig");
const heap = @import("../heap.zig");


/// The bit of a listing's position that says it is in the lower
/// directory (the upper filesystem's positions stay below it: myfs's are
/// below 2^62).
const LOWER: u64 = 1 << 62;

/// A directory of one filesystem as a filesystem, perhaps over a
/// directory of another (the file's top comment).
pub const Subtree = struct {
    /// (Both filesystems are the caller's, and stay where they are.)
    upper: *const vfs.Fs,
    /// The directory of `upper` shown: an absolute path without a slash
    /// at its end, or "" for all of it.
    upper_dir: []const u8,
    lower: ?*const vfs.Fs = null,
    lower_dir: []const u8 = "",
    /// Mounted for good (`busy`).
    fixed: bool = true,
};

/// A filesystem showing `upper_dir` of `upper`, over `lower_dir` of
/// `lower` if one is given. The directory on `upper` is made if it is not
/// there. The filesystem is written to `out` (a volume is read and
/// written under this call: no `vfs.Fs` is passed or returned by value).
/// `upper` and `lower` must stay where they are for as long as it does.
/// For good: nothing takes it apart. False without memory, or if the
/// directory cannot be made.
pub fn make(upper: *const vfs.Fs, upper_dir: []const u8, lower: ?*const vfs.Fs, lower_dir: []const u8, out: *vfs.Fs) bool {
    const s = heap.allocator.create(Subtree) catch return false;
    s.* = .{ .upper = upper, .upper_dir = upper_dir, .lower = lower, .lower_dir = lower_dir };
    if (!ensureDir(s)) {
        heap.allocator.destroy(s);
        return false;
    }
    fill(out, s);
    return true;
}

/// The volume's directory is there, made if it was not.
noinline fn ensureDir(s: *Subtree) bool {
    if (s.upper_dir.len == 0 or isDirIn(s.upper, s.upper_dir)) return true;
    const f = s.upper.mkdir orelse return false;
    f(s.upper.ctx, s.upper_dir) catch return false;
    return true;
}

noinline fn fill(out: *vfs.Fs, s: *Subtree) void {
    out.* = .{
        .ctx = s,
        .lookup = lookup,
        .is_dir = isDir,
        .next = next,
        .readlink = readLink,
        .create = create,
        .mkdir = mkdir,
        .unlink = unlink,
        .rmdir = rmdir,
        .rename = rename,
        .fifo_at = fifoAt,
        .mkfifo = mkfifo,
        .symlink = symlink,
        .mode_of = modeOf,
        .set_mode = setMode,
        .owner_of = ownerOf,
        .meta_of = metaOf,
        .set_owner = setOwner,
        .link = link,
        .busy = busy,
        .sync = sync,
        .statfs = statfs,
        .what = what,
        .node_of = nodeOf,
        .file_meta = fileMeta,
    };
}

fn of(ctx: *anyopaque) *Subtree {
    return @ptrCast(@alignCast(ctx));
}

// The functions below are called with a filesystem's own calls under
// them, which are deep on a kernel stack: each keeps a small frame (a
// path of the heap's, no buffers of its own), and what it does after
// the first filesystem has answered is in a function of its own.

/// `dir` and then `path` (the mount's "/" is `dir` itself), from the
/// heap: to be given to `drop`. Null without memory.
noinline fn joined(dir: []const u8, path: []const u8) ?[]u8 {
    const rest = if (path.len == 1) "" else path;
    if (dir.len + rest.len == 0) return heap.allocator.dupe(u8, "/") catch null;
    const text = heap.allocator.alloc(u8, dir.len + rest.len) catch return null;
    @memcpy(text[0..dir.len], dir);
    @memcpy(text[dir.len..], rest);
    return text;
}

/// `path` as the volume has it, and as the image has it.
fn above(s: *const Subtree, path: []const u8) ?[]u8 {
    return joined(s.upper_dir, path);
}

fn below(s: *const Subtree, path: []const u8) ?[]u8 {
    return joined(s.lower_dir, path);
}

fn drop(text: []u8) void {
    heap.allocator.free(text);
}

fn isDirIn(fs: *const vfs.Fs, path: []const u8) bool {
    if (path.len == 1) return true; // a filesystem's own directory
    const f = fs.is_dir orelse return false;
    return f(fs.ctx, path);
}

/// Whether `path` names anything in `fs`: a file, a directory, a link, a
/// FIFO or a socket's name.
noinline fn existsIn(fs: *const vfs.Fs, path: []const u8) bool {
    if (isDirIn(fs, path)) return true;
    if (fs.lookup(fs.ctx, path)) |n| {
        vfs.release(&n);
        return true;
    }
    return isLinkIn(fs, path);
}

noinline fn isLinkIn(fs: *const vfs.Fs, path: []const u8) bool {
    var one: [1]u8 = undefined;
    if (fs.readlink) |f| if (f(fs.ctx, path, &one) != null) return true;
    if (fs.fifo_at) |f| if (f(fs.ctx, path) != null) return true;
    return false;
}

/// Whether the image is asked for a name the volume (at `up`) did not
/// give: there is an image, and the volume has nothing of that name (a
/// name it has as something else hides the image's).
fn falls(s: *Subtree, up: []const u8) bool {
    return s.lower != null and !existsIn(s.upper, up);
}

// ---------------------------------------------------------------------
// Looking

fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
    const s = of(ctx);
    const up = above(s, path) orelse return null;
    defer drop(up);
    if (s.upper.lookup(s.upper.ctx, up)) |n| return n;
    if (!falls(s, up)) return null;
    return lookupBelow(s, path);
}

noinline fn lookupBelow(s: *Subtree, path: []const u8) ?vfs.Node {
    const low = below(s, path) orelse return null;
    defer drop(low);
    return s.lower.?.lookup(s.lower.?.ctx, low);
}

fn isDir(ctx: *anyopaque, path: []const u8) bool {
    const s = of(ctx);
    const up = above(s, path) orelse return false;
    defer drop(up);
    if (isDirIn(s.upper, up)) return true;
    if (!falls(s, up)) return false;
    return isDirBelow(s, path);
}

noinline fn isDirBelow(s: *Subtree, path: []const u8) bool {
    const low = below(s, path) orelse return false;
    defer drop(low);
    return isDirIn(s.lower.?, low);
}

/// The entries of the volume's directory, then those of the image's that
/// the volume has no name for.
fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    const s = of(ctx);
    var e: vfs.DirEntry = undefined;
    if (cookie.* & LOWER == 0) {
        if (nextAbove(s, dir, cookie, name_buf, &e)) return e;
        cookie.* = LOWER;
    }
    if (s.lower == null) return null;
    while (nextBelow(s, dir, cookie, name_buf, &e)) {
        if (!aboveHas(s, dir, e.name)) return e;
    }
    return null;
}

noinline fn nextAbove(s: *Subtree, dir: []const u8, cookie: *u64, name_buf: []u8, out: *vfs.DirEntry) bool {
    const f = s.upper.next orelse return false;
    const up = above(s, dir) orelse return false;
    defer drop(up);
    if (!isDirIn(s.upper, up)) return false;
    out.* = f(s.upper.ctx, up, cookie, name_buf) orelse return false;
    return true;
}

noinline fn nextBelow(s: *Subtree, dir: []const u8, cookie: *u64, name_buf: []u8, out: *vfs.DirEntry) bool {
    const f = s.lower.?.next orelse return false;
    const low = below(s, dir) orelse return false;
    defer drop(low);
    var at = cookie.* & ~LOWER;
    defer cookie.* = at | LOWER;
    out.* = f(s.lower.?.ctx, low, &at, name_buf) orelse return false;
    return true;
}

/// Whether the volume has the name `name` in its directory `dir`.
noinline fn aboveHas(s: *Subtree, dir: []const u8, name: []const u8) bool {
    const base = if (dir.len == 1) "" else dir;
    const at = s.upper_dir.len + base.len;
    const text = heap.allocator.alloc(u8, at + 1 + name.len) catch return false;
    defer heap.allocator.free(text);
    @memcpy(text[0..s.upper_dir.len], s.upper_dir);
    @memcpy(text[s.upper_dir.len..at], base);
    text[at] = '/';
    @memcpy(text[at + 1 ..], name);
    return existsIn(s.upper, text);
}

/// `vfs.Fs.what`: what the volume has at `path`, else what the image has
/// (a name the volume has as something else hides the image's). The
/// volume's handles are kept (`nodeOf` gives them to it), the image's
/// are not.
fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
    const s = of(ctx);
    out.* = .{};
    const up = above(s, path) orelse return;
    defer drop(up);
    vfs.whatIn(s.upper, up, out, target);
    if (s.upper.node_of == null) out.handle = 0;
    if (s.lower == null or (out.kind != .none and out.kind != .other)) return;
    whatBelow(s, path, out, target);
}

noinline fn whatBelow(s: *Subtree, path: []const u8, out: *vfs.What, target: []u8) void {
    const low = below(s, path) orelse return;
    defer drop(low);
    vfs.whatIn(s.lower.?, low, out, target);
    out.handle = 0;
}

/// `vfs.Fs.node_of`: a handle the volume gave (`what`), given back to it.
fn nodeOf(ctx: *anyopaque, handle: u64, path: []const u8) ?vfs.Node {
    const s = of(ctx);
    const f = s.upper.node_of orelse return null;
    const up = above(s, path) orelse return null;
    defer drop(up);
    return f(s.upper.ctx, handle, up);
}

/// `vfs.Fs.file_meta`: by a handle the volume gave, as `nodeOf`.
fn fileMeta(ctx: *anyopaque, handle: u64, out: *vfs.FileMeta) bool {
    const s = of(ctx);
    const f = s.upper.file_meta orelse return false;
    return f(s.upper.ctx, handle, out);
}

fn readLink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
    const s = of(ctx);
    const up = above(s, path) orelse return null;
    defer drop(up);
    if (s.upper.readlink) |f| if (f(s.upper.ctx, up, buf)) |n| return n;
    if (!falls(s, up)) return null;
    return readLinkBelow(s, path, buf);
}

noinline fn readLinkBelow(s: *Subtree, path: []const u8, buf: []u8) ?usize {
    const f = s.lower.?.readlink orelse return null;
    const low = below(s, path) orelse return null;
    defer drop(low);
    return f(s.lower.?.ctx, low, buf);
}

fn fifoAt(ctx: *anyopaque, path: []const u8) ?u64 {
    const s = of(ctx);
    const f = s.upper.fifo_at orelse return null;
    const up = above(s, path) orelse return null;
    defer drop(up);
    return f(s.upper.ctx, up); // (the image holds none)
}

fn modeOf(ctx: *anyopaque, path: []const u8) ?u16 {
    const s = of(ctx);
    const up = above(s, path) orelse return null;
    defer drop(up);
    if (s.upper.mode_of) |f| if (f(s.upper.ctx, up)) |m| return m;
    if (!falls(s, up)) return null;
    return modeBelow(s, path);
}

noinline fn modeBelow(s: *Subtree, path: []const u8) ?u16 {
    const f = s.lower.?.mode_of orelse return null;
    const low = below(s, path) orelse return null;
    defer drop(low);
    return f(s.lower.?.ctx, low);
}

fn ownerOf(ctx: *anyopaque, path: []const u8) ?[2]u32 {
    const s = of(ctx);
    const up = above(s, path) orelse return null;
    defer drop(up);
    if (s.upper.owner_of) |f| if (f(s.upper.ctx, up)) |o| return o;
    if (!falls(s, up)) return null;
    return ownerBelow(s, path);
}

noinline fn ownerBelow(s: *Subtree, path: []const u8) ?[2]u32 {
    const f = s.lower.?.owner_of orelse return null;
    const low = below(s, path) orelse return null;
    defer drop(low);
    return f(s.lower.?.ctx, low);
}

fn metaOf(ctx: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
    const s = of(ctx);
    const up = above(s, path) orelse return false;
    defer drop(up);
    if (s.upper.meta_of) |f| if (f(s.upper.ctx, up, out)) return true;
    if (!falls(s, up)) return false;
    return metaBelow(s, path, out);
}

noinline fn metaBelow(s: *Subtree, path: []const u8, out: *vfs.Meta) bool {
    const f = s.lower.?.meta_of orelse return false;
    const low = below(s, path) orelse return false;
    defer drop(low);
    return f(s.lower.?.ctx, low, out);
}

// ---------------------------------------------------------------------
// Changing: on the volume

/// Whether the image has `path` (the volume is asked by the caller).
noinline fn belowHas(s: *Subtree, path: []const u8) bool {
    if (s.lower == null) return false;
    const low = below(s, path) orelse return false;
    defer drop(low);
    return existsIn(s.lower.?, low);
}

/// What the directory `path` is on the volume: there, something else, or
/// not there.
noinline fn dirAbove(s: *Subtree, path: []const u8) vfs.Error!bool {
    const up = above(s, path) orelse return error.NoSpace;
    defer drop(up);
    if (isDirIn(s.upper, up)) return true;
    if (existsIn(s.upper, up)) return error.NotDirectory;
    return false;
}

noinline fn dirBelow(s: *Subtree, path: []const u8) vfs.Error!void {
    if (s.lower == null) return error.NotFound;
    const low = below(s, path) orelse return error.NoSpace;
    defer drop(low);
    if (isDirIn(s.lower.?, low)) return;
    return if (existsIn(s.lower.?, low)) error.NotDirectory else error.NotFound;
}

noinline fn mkdirAbove(s: *Subtree, path: []const u8) vfs.Error!void {
    const f = s.upper.mkdir orelse return error.ReadOnly;
    const up = above(s, path) orelse return error.NoSpace;
    defer drop(up);
    f(s.upper.ctx, up) catch |e| if (e != error.Exists) return e;
}

/// The directory `path` is to hold something new: it must be a directory
/// here, and is made on the volume (and those above it, the nearest
/// first found there) if only the image has it.
noinline fn dirFor(s: *Subtree, path: []const u8) vfs.Error!void {
    if (try dirAbove(s, path)) return;
    try dirBelow(s, path);
    // Only in the image. How far up the volume has them: made from
    // there down, one at a time (no call inside another).
    var have: usize = path.len;
    while (have > 1) {
        have = std.mem.lastIndexOfScalar(u8, path[0..have], '/') orelse 0;
        if (have == 0) break;
        if (try dirAbove(s, path[0..have])) break;
    }
    while (have < path.len) {
        have = std.mem.indexOfScalarPos(u8, path, have + 1, '/') orelse path.len;
        try mkdirAbove(s, path[0..have]);
    }
}

fn parentOf(path: []const u8) []const u8 {
    const cut = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "/";
    return if (cut == 0) "/" else path[0..cut];
}

/// Before something new is made at `path`: no name of the image's, and
/// its directory there on the volume.
noinline fn roomFor(s: *Subtree, path: []const u8) vfs.Error!void {
    if (belowHas(s, path)) return error.Exists;
    return dirFor(s, parentOf(path));
}

/// What `path` is for a call that changes or takes away a name: on the
/// volume (the call goes there), only in the image (read-only), or
/// nowhere.
noinline fn onVolume(s: *Subtree, path: []const u8) vfs.Error!void {
    {
        const up = above(s, path) orelse return error.NoSpace;
        defer drop(up);
        if (existsIn(s.upper, up)) return;
    }
    return if (belowHas(s, path)) error.ReadOnly else error.NotFound;
}

fn create(ctx: *anyopaque, path: []const u8) vfs.Error!vfs.Node {
    const s = of(ctx);
    const f = s.upper.create orelse return error.ReadOnly;
    try roomFor(s, path);
    const up = above(s, path) orelse return error.NoSpace;
    defer drop(up);
    return f(s.upper.ctx, up);
}

fn mkdir(ctx: *anyopaque, path: []const u8) vfs.Error!void {
    const s = of(ctx);
    const f = s.upper.mkdir orelse return error.ReadOnly;
    try roomFor(s, path);
    const up = above(s, path) orelse return error.NoSpace;
    defer drop(up);
    return f(s.upper.ctx, up);
}

fn unlink(ctx: *anyopaque, path: []const u8) vfs.Error!void {
    const s = of(ctx);
    const f = s.upper.unlink orelse return error.ReadOnly;
    try onVolume(s, path);
    const up = above(s, path) orelse return error.NoSpace;
    defer drop(up);
    return f(s.upper.ctx, up);
}

fn rmdir(ctx: *anyopaque, path: []const u8) vfs.Error!void {
    const s = of(ctx);
    const f = s.upper.rmdir orelse return error.ReadOnly;
    if (path.len == 1) return error.Busy; // the mount's own directory
    try onVolume(s, path);
    // (A directory the image has too goes from the volume, with what
    // the volume held in it; the image's shows again.)
    const up = above(s, path) orelse return error.NoSpace;
    defer drop(up);
    return f(s.upper.ctx, up);
}

fn rename(ctx: *anyopaque, old: []const u8, new: []const u8) vfs.Error!void {
    const s = of(ctx);
    const f = s.upper.rename orelse return error.ReadOnly;
    try onVolume(s, old);
    try dirFor(s, parentOf(new));
    const from = above(s, old) orelse return error.NoSpace;
    defer drop(from);
    const to = above(s, new) orelse return error.NoSpace;
    defer drop(to);
    return f(s.upper.ctx, from, to);
}

fn link(ctx: *anyopaque, old: []const u8, new: []const u8) vfs.Error!void {
    const s = of(ctx);
    const f = s.upper.link orelse return error.ReadOnly;
    try onVolume(s, old); // (a second name for a file of the image would be on another filesystem)
    try roomFor(s, new);
    const from = above(s, old) orelse return error.NoSpace;
    defer drop(from);
    const to = above(s, new) orelse return error.NoSpace;
    defer drop(to);
    return f(s.upper.ctx, from, to);
}

fn mkfifo(ctx: *anyopaque, path: []const u8, id: u64) vfs.Error!void {
    const s = of(ctx);
    const f = s.upper.mkfifo orelse return error.ReadOnly;
    try roomFor(s, path);
    const up = above(s, path) orelse return error.NoSpace;
    defer drop(up);
    return f(s.upper.ctx, up, id);
}

fn symlink(ctx: *anyopaque, path: []const u8, target: []const u8) vfs.Error!void {
    const s = of(ctx);
    const f = s.upper.symlink orelse return error.ReadOnly;
    try roomFor(s, path);
    const up = above(s, path) orelse return error.NoSpace;
    defer drop(up);
    return f(s.upper.ctx, up, target);
}

fn setMode(ctx: *anyopaque, path: []const u8, mode: u16) vfs.Error!void {
    const s = of(ctx);
    const f = s.upper.set_mode orelse return error.ReadOnly;
    try onVolume(s, path);
    const up = above(s, path) orelse return error.NoSpace;
    defer drop(up);
    return f(s.upper.ctx, up, mode);
}

fn setOwner(ctx: *anyopaque, path: []const u8, uid: ?u32, gid: ?u32) vfs.Error!void {
    const s = of(ctx);
    const f = s.upper.set_owner orelse return error.ReadOnly;
    try onVolume(s, path);
    const up = above(s, path) orelse return error.NoSpace;
    defer drop(up);
    return f(s.upper.ctx, up, uid, gid);
}

// ---------------------------------------------------------------------
// The volume's own

fn busy(ctx: *anyopaque) bool {
    return of(ctx).fixed; // for good, but a test's
}

/// Let a filesystem `make` gave be unmounted (a test's), and free it once
/// it is.
pub fn loosen(fs: vfs.Fs) void {
    of(fs.ctx).fixed = false;
}

/// Free what `make` made (once it is unmounted).
pub fn destroy(fs: vfs.Fs) void {
    heap.allocator.destroy(of(fs.ctx));
}

fn sync(ctx: *anyopaque) vfs.Error!void {
    const s = of(ctx);
    const f = s.upper.sync orelse return;
    return f(s.upper.ctx);
}

fn statfs(ctx: *anyopaque, out: *vfs.Space) void {
    const s = of(ctx);
    if (s.upper.statfs) |f| f(s.upper.ctx, out);
}
