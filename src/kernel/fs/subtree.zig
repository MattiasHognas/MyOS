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
//! is, and so are handles: they are the inner filesystem's own.
//!
//! What is forwarded is every field of `vfs.Fs`; a field added to it
//! fails the build here (`forwarded`) until it is forwarded too. This
//! module has no kernel dependencies, so it is also tested on the host
//! (`tests/host/overlay_test.zig`).

const std = @import("std");
const vfs = @import("../vfs.zig");

/// The fields of `vfs.Fs` this file forwards (or copies), each by name.
const forwarded = [_][]const u8{
    "ctx",            "lookup",       "is_dir",         "next",         "readlink",
    "create",         "mkdir",        "unlink",         "rmdir",        "rename",
    "fifo_at",        "mkfifo",       "symlink",        "mode_of",      "set_mode",
    "owner_of",       "meta_of",      "set_owner",      "link",         "busy",
    "sync",           "statfs",       "what",           "node_of",      "file_meta",
    "fold_case",      "kind",         "device",         "whiteout",     "rename_whiteout",
    "rmdir_whiteout", "mkdir_opaque", "create_unnamed", "link_unnamed", "mkdir_as",
    "symlink_as",     "copy_up",      "set_times",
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
};

/// `inner`'s directory `dir` as the filesystem `out`; false without
/// memory, or for a `dir` that is not absolute and plain.
pub fn make(gpa: std.mem.Allocator, inner: *const vfs.Fs, dir: []const u8, out: *vfs.Fs) bool {
    if (!plain(dir)) return false;
    const s = gpa.create(Subtree) catch return false;
    s.* = .{ .inner = inner, .dir = if (dir.len == 1) "" else dir, .gpa = gpa };
    const i = inner;
    out.* = .{
        .ctx = s,
        .lookup = lookup,
        .fold_case = i.fold_case,
        .kind = i.kind,
        .device = i.device,
    };
    if (i.is_dir != null) out.is_dir = isDir;
    if (i.next != null) out.next = next;
    if (i.readlink != null) out.readlink = readLink;
    if (i.create != null) out.create = create;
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
    if (i.set_owner != null) out.set_owner = setOwner;
    if (i.link != null) out.link = link;
    if (i.busy != null) out.busy = busy;
    if (i.sync != null) out.sync = sync;
    if (i.statfs != null) out.statfs = statfs;
    if (i.what != null) out.what = what;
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
/// nothing; else there was no memory.
fn failed(path: []const u8) vfs.Error {
    return if (plain(path)) error.NoSpace else error.NotFound;
}

// ---------------------------------------------------------------------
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

fn readLink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
    const s = of(ctx);
    const p = join(s, path) orelse return null;
    defer drop(s, p);
    return s.inner.readlink.?(s.inner.ctx, p, buf);
}

fn create(ctx: *anyopaque, path: []const u8) vfs.Error!vfs.Node {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    return s.inner.create.?(s.inner.ctx, p);
}

fn mkdir(ctx: *anyopaque, path: []const u8) vfs.Error!void {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    return s.inner.mkdir.?(s.inner.ctx, p);
}

fn unlink(ctx: *anyopaque, path: []const u8) vfs.Error!void {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    return s.inner.unlink.?(s.inner.ctx, p);
}

fn rmdir(ctx: *anyopaque, path: []const u8) vfs.Error!void {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    return s.inner.rmdir.?(s.inner.ctx, p);
}

fn rename(ctx: *anyopaque, old: []const u8, new: []const u8) vfs.Error!void {
    const s = of(ctx);
    const o = join(s, old) orelse return failed(old);
    defer drop(s, o);
    const n = join(s, new) orelse return failed(new);
    defer drop(s, n);
    return s.inner.rename.?(s.inner.ctx, o, n);
}

fn fifoAt(ctx: *anyopaque, path: []const u8) ?u64 {
    const s = of(ctx);
    const p = join(s, path) orelse return null;
    defer drop(s, p);
    return s.inner.fifo_at.?(s.inner.ctx, p);
}

fn mkfifo(ctx: *anyopaque, path: []const u8, id: u64) vfs.Error!void {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    return s.inner.mkfifo.?(s.inner.ctx, p, id);
}

fn symlink(ctx: *anyopaque, path: []const u8, target: []const u8) vfs.Error!void {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    return s.inner.symlink.?(s.inner.ctx, p, target);
}

fn modeOf(ctx: *anyopaque, path: []const u8) ?u16 {
    const s = of(ctx);
    const p = join(s, path) orelse return null;
    defer drop(s, p);
    return s.inner.mode_of.?(s.inner.ctx, p);
}

fn setMode(ctx: *anyopaque, path: []const u8, mode: u16) vfs.Error!void {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    return s.inner.set_mode.?(s.inner.ctx, p, mode);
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

fn setOwner(ctx: *anyopaque, path: []const u8, uid: ?u32, gid: ?u32) vfs.Error!void {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    return s.inner.set_owner.?(s.inner.ctx, p, uid, gid);
}

fn link(ctx: *anyopaque, old: []const u8, new: []const u8) vfs.Error!void {
    const s = of(ctx);
    const o = join(s, old) orelse return failed(old);
    defer drop(s, o);
    const n = join(s, new) orelse return failed(new);
    defer drop(s, n);
    return s.inner.link.?(s.inner.ctx, o, n);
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
        out.* = .{ .kind = if (plain(path)) .unknown else .none };
        return;
    };
    defer drop(s, p);
    s.inner.what.?(s.inner.ctx, p, out, target);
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

fn whiteout(ctx: *anyopaque, path: []const u8) vfs.Error!void {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    return s.inner.whiteout.?(s.inner.ctx, p);
}

fn renameWhiteout(ctx: *anyopaque, old: []const u8, new: []const u8) vfs.Error!void {
    const s = of(ctx);
    const o = join(s, old) orelse return failed(old);
    defer drop(s, o);
    const n = join(s, new) orelse return failed(new);
    defer drop(s, n);
    return s.inner.rename_whiteout.?(s.inner.ctx, o, n);
}

fn rmdirWhiteout(ctx: *anyopaque, path: []const u8) vfs.Error!void {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    return s.inner.rmdir_whiteout.?(s.inner.ctx, p);
}

fn mkdirOpaque(ctx: *anyopaque, path: []const u8) vfs.Error!void {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    return s.inner.mkdir_opaque.?(s.inner.ctx, p);
}

fn createUnnamed(ctx: *anyopaque, mode: u16, uid: u32, gid: u32) vfs.Error!vfs.Node {
    const s = of(ctx);
    return s.inner.create_unnamed.?(s.inner.ctx, mode, uid, gid);
}

fn linkUnnamed(ctx: *anyopaque, node: *const vfs.Node, path: []const u8, whiteout_at: ?[]const u8) vfs.Error!void {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    const w = if (whiteout_at) |at| join(s, at) orelse return failed(at) else null;
    defer if (w) |joined| drop(s, joined);
    return s.inner.link_unnamed.?(s.inner.ctx, node, p, w);
}

fn mkdirAs(ctx: *anyopaque, path: []const u8, copy: *const vfs.CopyOf) vfs.Error!void {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    return s.inner.mkdir_as.?(s.inner.ctx, p, copy);
}

fn symlinkAs(ctx: *anyopaque, path: []const u8, target: []const u8, copy: *const vfs.CopyOf) vfs.Error!void {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    return s.inner.symlink_as.?(s.inner.ctx, p, target, copy);
}

fn copyUp(ctx: *anyopaque, path: []const u8, keep_data: bool) vfs.Error!void {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    return s.inner.copy_up.?(s.inner.ctx, p, keep_data);
}

fn setTimes(ctx: *anyopaque, path: []const u8, atime: ?i64, mtime: ?i64) vfs.Error!void {
    const s = of(ctx);
    const p = join(s, path) orelse return failed(path);
    defer drop(s, p);
    return s.inner.set_times.?(s.inner.ctx, p, atime, mtime);
}
