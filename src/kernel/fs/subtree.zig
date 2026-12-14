//! A directory of a filesystem as a filesystem of its own, as a bind
//! mount of a subdirectory is on Linux: what the state volume's userland
//! tree (`/var/lib/myos/userlands/<name>`) is as the overlay's top layer,
//! and its `/root` and `/home` mounted over that (`sysdisk.zig`).
//!
//! Every call is the inner filesystem's, with the directory put before
//! the path it is given (`/` is the directory itself). A path is taken
//! only as the VFS hands one over, absolute and plain (`vfs.normalize`
//! has taken `.` and `..` out): one with a `.` or `..` part, or an empty
//! one, is refused here all the same (nothing there, `error.NotFound`),
//! so that no path given to this filesystem reaches the inner one above
//! the directory. A symbolic link's target is kept and given back as it
//! was stored: the VFS walks it from the root it sees, not from the inner
//! filesystem's.
//!
//! The joined path is made in memory from the allocator given (no buffer
//! of `PATH_MAX` on a stack that is deep under a walk already), and given
//! back once the inner call has returned. A call with no path (`busy`,
//! `sync`, `statfs`, `file_meta`, `create_unnamed`) is passed on as it
//! is, and so are handles: they are the inner filesystem's own. A call
//! that changes a name is given the directory's handle and the name
//! (`vfs.Name`): both are passed on, with the path joined for an inner
//! filesystem that needs it, and this filesystem's root (`vfs.Fs.root`)
//! is the inner one's handle of the directory, taken when it is made (0
//! if the inner one goes by the path).
//!
//! A directory that may be renamed while it is mounted so (a bind mount,
//! `vfs.bind`) is followed: whoever made the tree says where the
//! directory is now, each time a path is joined (`follow`), and a
//! directory that was removed has nothing in it.
//!
//! What is forwarded is every field of `vfs.Fs`; a field added to it
//! fails the build here (`forwarded`) until it is forwarded too. This
//! module has no kernel dependencies, so it is also tested on the host
//! (`tests/host/overlay_test.zig`).

const std = @import("std");
const vfs = @import("../vfs.zig");

/// The fields of `vfs.Fs` this file forwards (or copies), each by name.
const forwarded = [_][]const u8{
    "ctx",             "lookup",         "is_dir",       "next",           "readlink",
    "create",          "mkdir",          "unlink",       "rmdir",          "rename",
    "fifo_at",         "mkfifo",         "symlink",      "mode_of",        "set_mode",
    "owner_of",        "meta_of",        "meta_at",      "set_owner",      "link",
    "busy",            "sync",           "statfs",       "what",           "node_of",
    "file_meta",       "fold_case",      "kind",         "device",         "whiteout",
    "rename_whiteout", "rmdir_whiteout", "mkdir_opaque", "create_unnamed", "link_unnamed",
    "mkdir_as",        "symlink_as",     "copy_up",      "set_times",      "root",
    "link_of",         "dev",            "uncached",     "generated",      "dirs_last",
    "list",            "what_in",        "ino_handles",  "create_as",      "ident",
};

// Every field of `vfs.Fs` is in `forwarded`: one added to it fails the
// build here until it is forwarded too.
comptime {
    @setEvalBranchQuota(20_000);
    for (@typeInfo(vfs.Fs).@"struct".field_names) |field| {
        const known = for (forwarded) |name| {
            if (std.mem.eql(u8, name, field)) break true;
        } else false;
        if (!known) @compileError("subtree.zig does not forward vfs.Fs." ++ field);
    }
}

/// The directory `dir` of `inner`, and the memory joined paths are made
/// in. `dir` is absolute and plain, without a `/` at its end (`/` itself
/// is the whole of `inner`); both stay where they are while it is used.
pub const Subtree = struct {
    inner: *const vfs.Fs,
    dir: []const u8,
    gpa: std.mem.Allocator,
    /// Where the directory is now, for one that is followed (`follow`):
    /// `rest` (a plain path below it, or empty for the directory itself)
    /// after its path in `inner`, in memory of `gpa`; null if it was
    /// removed, or without memory. Null: it stays at `dir`.
    where: ?*const Where = null,
    where_ctx: *anyopaque = undefined,
};

pub const Where = fn (ctx: *anyopaque, gpa: std.mem.Allocator, rest: []const u8) ?[]u8;

/// The tree `fs` (one `make` gave) goes by where `where` says its
/// directory is from now on, not by the path it was made with: set
/// before it is mounted.
pub fn follow(fs: *const vfs.Fs, ctx: *anyopaque, where: *const Where) void {
    const s = of(fs.ctx);
    s.where = where;
    s.where_ctx = ctx;
}

/// `inner`'s directory `dir` as the filesystem `out`; false without
/// memory, or for a `dir` that is not absolute and plain.
pub fn make(gpa: std.mem.Allocator, inner: *const vfs.Fs, dir: []const u8, out: *vfs.Fs) bool {
    if (!plain(dir)) return false;
    // Its root, for an inner filesystem that goes by directories: the
    // inner one's handle of the directory, which names it for as long as
    // the inner one is mounted, wherever it is renamed to.
    var root = inner.root;
    if (root != 0 and dir.len != 1) {
        var w: vfs.What = .{};
        vfs.whatIn(inner, dir, &w, &.{});
        if (w.kind != .directory or w.handle == 0) return false;
        root = w.handle;
    }
    const s = gpa.create(Subtree) catch return false;
    s.* = .{ .inner = inner, .dir = if (dir.len == 1) "" else dir, .gpa = gpa };
    const i = inner;
    out.* = .{
        .ctx = s,
        .root = root,
        // Its handles are the inner one's: a directory held through it is
        // the one held through the inner one's mount.
        .ident = i.ident orelse i.ctx,
        .lookup = lookup,
        .fold_case = i.fold_case,
        .dirs_last = i.dirs_last,
        .ino_handles = i.ino_handles,
        .uncached = i.uncached,
        .generated = i.generated,
        .kind = i.kind,
        .device = i.device,
        .dev = i.dev,
    };
    if (i.is_dir != null) out.is_dir = isDir;
    if (i.next != null) out.next = next;
    if (i.next != null or i.list != null) out.list = list;
    if (i.readlink != null) out.readlink = readLink;
    if (i.create != null) out.create = create;
    if (i.create_as != null) out.create_as = createAs;
    if (i.mkdir != null) out.mkdir = mkdir;
    if (i.unlink != null) out.unlink = unlink;
    if (i.rmdir != null) out.rmdir = rmdir;
    if (i.rename != null) out.rename = rename;
    if (i.fifo_at != null) out.fifo_at = fifoAt;
    if (i.mkfifo != null) out.mkfifo = mkfifo;
    if (i.symlink != null) out.symlink = symlink;
    if (i.mode_of != null) out.mode_of = modeOf;
    if (i.set_mode != null) out.set_mode = setMode;
    if (i.owner_of != null) out.owner_of = ownerOf;
    if (i.meta_of != null) out.meta_of = metaOf;
    if (i.meta_at != null) out.meta_at = metaAt;
    if (i.set_owner != null) out.set_owner = setOwner;
    if (i.link != null) out.link = link;
    if (i.busy != null) out.busy = busy;
    if (i.sync != null) out.sync = sync;
    if (i.statfs != null) out.statfs = statfs;
    if (i.what != null) out.what = what;
    if (i.what_in != null) out.what_in = whatIn;
    if (i.node_of != null) out.node_of = nodeOf;
    if (i.file_meta != null) out.file_meta = fileMeta;
    if (i.whiteout != null) out.whiteout = whiteout;
    if (i.rename_whiteout != null) out.rename_whiteout = renameWhiteout;
    if (i.rmdir_whiteout != null) out.rmdir_whiteout = rmdirWhiteout;
    if (i.mkdir_opaque != null) out.mkdir_opaque = mkdirOpaque;
    if (i.create_unnamed != null) out.create_unnamed = createUnnamed;
    if (i.link_unnamed != null) out.link_unnamed = linkUnnamed;
    if (i.mkdir_as != null) out.mkdir_as = mkdirAs;
    if (i.symlink_as != null) out.symlink_as = symlinkAs;
    if (i.copy_up != null) out.copy_up = copyUp;
    if (i.set_times != null) out.set_times = setTimes;
    if (i.link_of != null) out.link_of = linkOf;
    return true;
}

/// Give back what `make` took for `fs` (one of its).
pub fn destroy(fs: vfs.Fs) void {
    const s = of(fs.ctx);
    s.gpa.destroy(s);
}

fn of(ctx: *anyopaque) *Subtree {
    return @ptrCast(@alignCast(ctx));
}

/// Absolute, and no part empty, `.` or `..` (`/` alone is plain).
fn plain(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    if (path.len == 1) return true;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return false;
    }
    return true;
}

/// `path` below the directory, in memory of the allocator's (to be given
/// back with `drop`); null for a path that is not plain, or no memory.
fn join(s: *Subtree, path: []const u8) ?[]u8 {
    if (!plain(path)) return null;
    const rest = if (path.len == 1) "" else path;
    if (s.where) |f| return f(s.where_ctx, s.gpa, rest);
    if (s.dir.len + rest.len == 0) return s.gpa.dupe(u8, "/") catch null;
    const out = s.gpa.alloc(u8, s.dir.len + rest.len) catch return null;
    @memcpy(out[0..s.dir.len], s.dir);
    @memcpy(out[s.dir.len..], rest);
    return out;
}

fn drop(s: *Subtree, joined: []u8) void {
    s.gpa.free(joined);
}

/// The error for a path `join` did not make: one not plain names
/// nothing, and nothing is in a followed directory that was removed;
/// else there was no memory.
fn failed(s: *const Subtree, path: []const u8) vfs.Error {
    return if (plain(path) and s.where == null) error.NoSpace else error.NotFound;
}

/// The name `at` as the inner filesystem is given it, into `out`: the
/// directory's handle and what was found there as they are (they are the
/// inner filesystem's own; this tree's own directory is given by its
/// handle, `Name.was`), and the path joined, which is returned to be
/// given back with `drop`. For an inner filesystem that goes by the path,
/// the name is the joined path's. A name that is not the last part of
/// its path is refused as a path that is not plain is.
fn inside(s: *Subtree, at: *const vfs.Name, out: *vfs.Name) vfs.ChangeError![]u8 {
    const p = join(s, at.path) orelse return failed(s, at.path);
    if (s.inner.root == 0) {
        out.* = .of(p);
        out.was = at.was;
        return p;
    }
    const last = if (at.path.len == 1) "" else at.path[std.mem.lastIndexOfScalar(u8, at.path, '/').? + 1 ..];
    if (!std.mem.eql(u8, at.name, last)) {
        drop(s, p);
        return error.NotFound;
    }
    out.* = at.*;
    out.path = p;
    return p;
}

// Each call: the path joined, the inner call, the path given back.

fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
    const s = of(ctx);
    const p = join(s, path) orelse return null;
    defer drop(s, p);
    return s.inner.lookup(s.inner.ctx, p);
}

fn isDir(ctx: *anyopaque, path: []const u8) bool {
    const s = of(ctx);
    const p = join(s, path) orelse return false;
    defer drop(s, p);
    return s.inner.is_dir.?(s.inner.ctx, p);
}

fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    const s = of(ctx);
    const p = join(s, dir) orelse return null;
    defer drop(s, p);
    return s.inner.next.?(s.inner.ctx, p, cookie, name_buf);
}

/// `vfs.Fs.list`: the path joined once for the whole batch.
fn list(ctx: *anyopaque, dir: []const u8, cookie: *u64, to: *vfs.List) void {
    const s = of(ctx);
    const p = join(s, dir) orelse return;
    defer drop(s, p);
    vfs.listIn(s.inner, p, cookie, to);
}

fn readLink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
    const s = of(ctx);
    const p = join(s, path) orelse return null;
    defer drop(s, p);
    return s.inner.readlink.?(s.inner.ctx, p, buf);
}

fn create(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!vfs.Node {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.create.?(s.inner.ctx, &in);
}

fn createAs(ctx: *anyopaque, at: *const vfs.Name, as: *const vfs.Made) vfs.ChangeError!vfs.Node {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.create_as.?(s.inner.ctx, &in, as);
}

fn mkdir(ctx: *anyopaque, at: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.mkdir.?(s.inner.ctx, &in, mode, uid, gid);
}

fn unlink(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.unlink.?(s.inner.ctx, &in);
}

fn rmdir(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.rmdir.?(s.inner.ctx, &in);
}

fn rename(ctx: *anyopaque, old: *const vfs.Name, new: *const vfs.Name) vfs.ChangeError!void {
    const s = of(ctx);
    var in: [2]vfs.Name = undefined;
    const o = try inside(s, old, &in[0]);
    defer drop(s, o);
    const n = try inside(s, new, &in[1]);
    defer drop(s, n);
    return s.inner.rename.?(s.inner.ctx, &in[0], &in[1]);
}

fn fifoAt(ctx: *anyopaque, path: []const u8) ?u64 {
    const s = of(ctx);
    const p = join(s, path) orelse return null;
    defer drop(s, p);
    return s.inner.fifo_at.?(s.inner.ctx, p);
}

fn mkfifo(ctx: *anyopaque, at: *const vfs.Name, id: u64, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.mkfifo.?(s.inner.ctx, &in, id, mode, uid, gid);
}

fn symlink(ctx: *anyopaque, at: *const vfs.Name, target: []const u8, uid: u32, gid: u32) vfs.ChangeError!void {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.symlink.?(s.inner.ctx, &in, target, uid, gid);
}

fn modeOf(ctx: *anyopaque, path: []const u8) ?u16 {
    const s = of(ctx);
    const p = join(s, path) orelse return null;
    defer drop(s, p);
    return s.inner.mode_of.?(s.inner.ctx, p);
}

fn setMode(ctx: *anyopaque, at: *const vfs.Name, mode: u16) vfs.ChangeError!void {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.set_mode.?(s.inner.ctx, &in, mode);
}

fn ownerOf(ctx: *anyopaque, path: []const u8) ?[2]u32 {
    const s = of(ctx);
    const p = join(s, path) orelse return null;
    defer drop(s, p);
    return s.inner.owner_of.?(s.inner.ctx, p);
}

fn metaOf(ctx: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
    const s = of(ctx);
    const p = join(s, path) orelse return false;
    defer drop(s, p);
    return s.inner.meta_of.?(s.inner.ctx, p, out);
}

/// `vfs.Fs.meta_at`: the inner filesystem's, whose handles these are.
fn metaAt(ctx: *anyopaque, handle: u64, out: *vfs.Meta) bool {
    const s = of(ctx);
    return s.inner.meta_at.?(s.inner.ctx, handle, out);
}

fn setOwner(ctx: *anyopaque, at: *const vfs.Name, uid: ?u32, gid: ?u32, clear_setid: bool) vfs.ChangeError!void {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.set_owner.?(s.inner.ctx, &in, uid, gid, clear_setid);
}

fn link(ctx: *anyopaque, old: *const vfs.Name, new: *const vfs.Name) vfs.ChangeError!void {
    const s = of(ctx);
    var in: [2]vfs.Name = undefined;
    const o = try inside(s, old, &in[0]);
    defer drop(s, o);
    const n = try inside(s, new, &in[1]);
    defer drop(s, n);
    return s.inner.link.?(s.inner.ctx, &in[0], &in[1]);
}

fn busy(ctx: *anyopaque) bool {
    const s = of(ctx);
    return s.inner.busy.?(s.inner.ctx);
}

fn sync(ctx: *anyopaque) vfs.Error!void {
    const s = of(ctx);
    return s.inner.sync.?(s.inner.ctx);
}

fn statfs(ctx: *anyopaque, out: *vfs.Space) void {
    const s = of(ctx);
    s.inner.statfs.?(s.inner.ctx, out);
}

fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
    const s = of(ctx);
    const p = join(s, path) orelse {
        out.* = .{ .kind = if (plain(path) and s.where == null) .unknown else .none };
        return;
    };
    defer drop(s, p);
    s.inner.what.?(s.inner.ctx, p, out, target);
}

/// `vfs.Fs.what_in`: the inner filesystem's, whose handles these are; a
/// name that is not one (empty, `.`, `..`, with a slash) is nothing
/// here, so nothing above the directory is reached by it.
fn whatIn(ctx: *anyopaque, dir: u64, name: []const u8, out: *vfs.What, target: []u8) void {
    const s = of(ctx);
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        out.* = .{ .kind = .none };
        return;
    }
    s.inner.what_in.?(s.inner.ctx, dir, name, out, target);
}

fn nodeOf(ctx: *anyopaque, handle: u64, path: []const u8) ?vfs.Node {
    const s = of(ctx);
    const p = join(s, path) orelse return null;
    defer drop(s, p);
    return s.inner.node_of.?(s.inner.ctx, handle, p);
}

fn fileMeta(ctx: *anyopaque, handle: u64, out: *vfs.FileMeta) bool {
    const s = of(ctx);
    return s.inner.file_meta.?(s.inner.ctx, handle, out);
}

fn whiteout(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.whiteout.?(s.inner.ctx, &in);
}

fn renameWhiteout(ctx: *anyopaque, old: *const vfs.Name, new: *const vfs.Name) vfs.ChangeError!void {
    const s = of(ctx);
    var in: [2]vfs.Name = undefined;
    const o = try inside(s, old, &in[0]);
    defer drop(s, o);
    const n = try inside(s, new, &in[1]);
    defer drop(s, n);
    return s.inner.rename_whiteout.?(s.inner.ctx, &in[0], &in[1]);
}

fn rmdirWhiteout(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.rmdir_whiteout.?(s.inner.ctx, &in);
}

fn mkdirOpaque(ctx: *anyopaque, at: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.mkdir_opaque.?(s.inner.ctx, &in, mode, uid, gid);
}

fn createUnnamed(ctx: *anyopaque, mode: u16, uid: u32, gid: u32) vfs.Error!vfs.Node {
    const s = of(ctx);
    return s.inner.create_unnamed.?(s.inner.ctx, mode, uid, gid);
}

fn linkUnnamed(ctx: *anyopaque, node: *const vfs.Node, at: *const vfs.Name, whiteout_at: ?*const vfs.Name) vfs.ChangeError!void {
    const s = of(ctx);
    var in: [2]vfs.Name = undefined;
    const p = try inside(s, at, &in[0]);
    defer drop(s, p);
    const w = if (whiteout_at) |other| try inside(s, other, &in[1]) else null;
    defer if (w) |joined| drop(s, joined);
    return s.inner.link_unnamed.?(s.inner.ctx, node, &in[0], if (w != null) &in[1] else null);
}

fn linkOf(ctx: *anyopaque, handle: u64, buf: []u8) ?usize {
    const s = of(ctx);
    return s.inner.link_of.?(s.inner.ctx, handle, buf);
}

fn mkdirAs(ctx: *anyopaque, at: *const vfs.Name, copy: *const vfs.CopyOf) vfs.ChangeError!void {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.mkdir_as.?(s.inner.ctx, &in, copy);
}

fn symlinkAs(ctx: *anyopaque, at: *const vfs.Name, target: []const u8, copy: *const vfs.CopyOf) vfs.ChangeError!void {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.symlink_as.?(s.inner.ctx, &in, target, copy);
}

fn copyUp(ctx: *anyopaque, at: *const vfs.Name, keep_data: bool) vfs.ChangeError!void {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.copy_up.?(s.inner.ctx, &in, keep_data);
}

fn setTimes(ctx: *anyopaque, at: *const vfs.Name, atime: ?i64, mtime: ?i64) vfs.ChangeError!void {
    const s = of(ctx);
    var in: vfs.Name = undefined;
    const p = try inside(s, at, &in);
    defer drop(s, p);
    return s.inner.set_times.?(s.inner.ctx, &in, atime, mtime);
}
