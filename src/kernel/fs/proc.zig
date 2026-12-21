//! `/proc` as a filesystem (Linux's proc), mounted at boot at `/proc` and
//! wherever `mount -t proc` puts it again: one filesystem with nothing of
//! its own, whose names say what the kernel knows now.
//!
//! Its root lists `self`, the machine's files (`procfs.find`), `sys` and
//! `net` (`procfs.findProc`), then a directory for every process by its
//! ID. `self` is a link to the caller's (`<pid>`), as on Linux. A
//! process's directory has its files (`procfs.find`), `task` with a
//! directory for each thread (`comm`, `stat`), `maps` and `environ` (read
//! only by who may trace the process: `cred.mayTraceRead`, asked at
//! `open`), `exe`, `fd` (a link for each open descriptor: its path as the
//! caller's view shows it, where one is kept, with ` (deleted)` after a
//! removed directory's; else Linux's `pipe:[0]`, `socket:[0]` or
//! `anon_inode:[...]`), `cwd` (the working directory, said the same way)
//! and `root` (in the caller's own `/`: the view's root is what the
//! caller calls so; in another's the root of its view, as the caller's
//! shows it). Another process's links are there for anyone, and are read
//! and followed only by who may trace it (`What.refused`: `EACCES` to
//! the rest, as Linux's `proc_fd_access_allowed`); its `fd` is listed by
//! its owner alone, as a directory 0500. Everything of a process is owned
//! by its effective user and group, or user 0's while it is not dumpable
//! (`metaOf`).
//!
//! The links of the caller's own `fd` and `cwd` lead to an object
//! (Linux's "magic links": `What.magic`): `readlink` gives the text, and a
//! walk that asks for objects (`vfs.walk`, `objects`) stops at one as its
//! last name, so that `open`, `stat` and `access` act on the open file or
//! directory itself (`linkedOf` says which; `syscall.openObject`),
//! whatever its name is now and whether it has one. A walk that does not
//! ask, and one that goes on below the link, follows the text.
//!
//! The caller's own `exe` is a link to `stat` without a symbolic link
//! (`lstat`) and to `getdents`, but the walk does not follow it by a
//! text: it says a file there, which the system call layer opens, runs
//! and `stat`s as the program the process runs, view or not, and
//! `readlink` gives as the view shows it (`syscall.Named.exe_link`), as
//! Linux's link goes to the file itself. Another's links lead to their
//! text alone (`othersLink`).
//!
//! Its files are texts the kernel makes when one is opened, from their
//! handles (`Fs.generated`, `procfs_core.Handle`), which are their inode
//! numbers too. Nothing of it is kept in the cache of names
//! (`Fs.uncached`): every name is asked here. Nothing can be made in it
//! (`EPERM`); it is listed as read-write in `/proc/mounts`, as Linux's.
//!
//! A directory's handle says which directory it is (`/proc` itself, a
//! process's by its ID, its `task`, a thread's, its `fd`, one of
//! `/proc/sys` and `/proc/net`), and lasts (`Fs.dirs_last`): a name is
//! found in the directory by its handle (`whatIn`), so a held directory
//! (a descriptor of `/proc/<pid>`, a working directory in it) is a node
//! of the tree of held directories (`dirs.zig`), a walk from it starts
//! at it, and `..` from it is its parent. A process's directory held
//! past the process's end finds nothing (`ENOENT`, and a listing of it
//! too: `vfs.heldLost`), as Linux's, and is never another process's:
//! IDs are not given again here.

const std = @import("std");

const vfs = @import("../vfs.zig");
const core = @import("../procfs_core.zig");
const procfs = @import("../procfs.zig");
const proc = @import("../process.zig");
const thread = @import("../thread.zig");
const kview = @import("../view.zig");
const open_file = @import("../open_file.zig");
const sysfs = @import("sysfs.zig");
const permission = @import("../permission.zig");
const heap = @import("../heap.zig");

/// The device number `stat` gives everything of it, wherever it is
/// mounted: the one `/proc` always had here.
pub const DEV = 20;
/// `statfs`'s `f_type` (`PROC_SUPER_MAGIC`).
pub const MAGIC = 0x9fa0;

var instance: u8 = 0;

/// The filesystem, to be mounted.
pub fn get() vfs.Fs {
    return .{
        .ctx = @ptrCast(&instance),
        .kind = "proc",
        .dev = DEV,
        .uncached = true,
        .generated = true,
        // A directory's handle says which it is (a process's by its ID,
        // which is never another's), and a name in it is found by that:
        // a held one is the directory, not the path it was opened by.
        .root = rootHandle(),
        .dirs_last = true,
        .what_in = whatIn,
        .meta_at = metaAt,
        .lookup = lookup,
        .is_dir = isDir,
        .next = next,
        .readlink = readlink,
        .what = what,
        .meta_of = metaOf,
        .statfs = statfs,
        .create = create,
        .mkdir = refusedMkdir,
        .unlink = refused,
        .rmdir = refused,
    };
}

fn lookup(_: *anyopaque, _: []const u8) ?vfs.Node {
    return null; // its files are opened from their handles (`Fs.generated`)
}

fn create(_: *anyopaque, _: *const vfs.Name) vfs.ChangeError!vfs.Node {
    return error.NotPermitted;
}

fn refused(_: *anyopaque, _: *const vfs.Name) vfs.ChangeError!void {
    return error.NotPermitted;
}

fn refusedMkdir(_: *anyopaque, _: *const vfs.Name, _: u16, _: u32, _: u32) vfs.ChangeError!void {
    return error.NotPermitted;
}

fn statfs(_: *anyopaque, out: *vfs.Space) void {
    out.* = .{ .magic = MAGIC, .block_size = 4096, .blocks = 0, .free = 0, .available = 0, .files = 0, .free_files = 0, .read_only = false };
}

/// The calling process, if the caller is one.
fn caller() ?*proc.Process {
    return thread.current().process;
}

/// Whether the process `pid` is there (the caller's own always is).
fn exists(me: *proc.Process, pid: u64) bool {
    if (pid == me.pid) return true;
    const other = proc.findShown(pid) orelse return false;
    proc.release(other);
    return true;
}

/// Copy `text` into `buf` as far as it fits; its whole length.
fn copyTarget(text: []const u8, buf: []u8) usize {
    const n = @min(text.len, buf.len);
    @memcpy(buf[0..n], text[0..n]);
    return text.len;
}

/// What `path` (inside the mount) is, into `out`; a link's target copied
/// into `target` as far as it fits. Asked for every name of every walk in
/// the mount: it parses, and looks a process up at most once.
fn what(_: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
    out.* = .{ .kind = .none };
    const me = caller() orelse {
        if (path.len == 1) out.* = .{ .kind = .directory, .handle = rootHandle() };
        return;
    };
    switch (core.parse(path)) {
        .none => {},
        .root => out.* = .{ .kind = .directory, .handle = rootHandle() },
        .self => {
            var buf: [24]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{me.pid}) catch unreachable;
            out.* = .{ .kind = .symlink, .handle = (core.Handle{ .kind = .self_link }).encode().?, .target_len = copyTarget(text, target) };
        },
        .top => |whole| topWhat(whole, out),
        .pid => |p| {
            if (!exists(me, p.pid)) return;
            pidWhat(me, p.pid, p.in, out, target);
        },
    }
}

fn rootHandle() u64 {
    return (core.Handle{ .kind = .root }).encode().?;
}

/// A directory of `/proc/sys` or `/proc/net` (`procfs.proc_tree`), by its
/// handle (`core.fixedHandle` of its path, which says nothing of it).
const TopDir = struct { handle: u64, path: []const u8 };

const top_dirs = blk: {
    @setEvalBranchQuota(20_000);
    var n = 0;
    for (procfs.proc_tree) |e| {
        if (e.file == null) n += 1;
    }
    var list: [n]TopDir = undefined;
    var i = 0;
    for (procfs.proc_tree) |e| {
        if (e.file != null) continue;
        const path = e.path["/proc".len..];
        list[i] = .{ .handle = core.fixedHandle(.top_dir, 0, 0, path), .path = path };
        i += 1;
    }
    break :blk list;
};

/// The path inside the mount of the directory or link whose handle `what`
/// gave (`exe` too, a link to all but the walk), made from the handle
/// alone, into `buf`: what a name in it, and `stat` of it, are found by
/// (`whatIn`, `metaAt`). Null for a generated file's handle (it is
/// opened by its handle, `openedOf`) and one of nothing.
fn pathOf(handle: u64, buf: []u8) ?[]const u8 {
    const h = core.Handle.decode(handle) orelse return null;
    return switch (h.kind) {
        .root => "/",
        .self_link => "/self",
        .top_dir => for (&top_dirs) |*d| {
            if (d.handle == handle) break d.path;
        } else null,
        .pid_dir => std.fmt.bufPrint(buf, "/{d}", .{h.pid}) catch null,
        .exe => std.fmt.bufPrint(buf, "/{d}/exe", .{h.pid}) catch null,
        .cwd_link => std.fmt.bufPrint(buf, "/{d}/cwd", .{h.pid}) catch null,
        .root_link => std.fmt.bufPrint(buf, "/{d}/root", .{h.pid}) catch null,
        .task_dir => std.fmt.bufPrint(buf, "/{d}/task", .{h.pid}) catch null,
        .tid_dir => std.fmt.bufPrint(buf, "/{d}/task/{d}", .{ h.pid, h.sub }) catch null,
        .fd_dir => std.fmt.bufPrint(buf, "/{d}/fd", .{h.pid}) catch null,
        .fd_link => std.fmt.bufPrint(buf, "/{d}/fd/{d}", .{ h.pid, h.sub }) catch null,
        else => null,
    };
}

/// Whether `handle` is of a directory (`whatIn`'s).
fn isDirHandle(handle: u64) bool {
    const h = core.Handle.decode(handle) orelse return false;
    return switch (h.kind) {
        .root, .top_dir, .pid_dir, .task_dir, .tid_dir, .fd_dir => true,
        else => false,
    };
}

/// `vfs.Fs.what_in`: `what` of `name` in the directory whose handle is
/// `dir`: the directory as its handle says it (a process's by its ID,
/// never another's), not the path it was opened by. In the directory of
/// a process that has ended nothing is found (`ENOENT`, as Linux's), and
/// no other process is ever found there.
fn whatIn(ctx: *anyopaque, dir: u64, name: []const u8, out: *vfs.What, target: []u8) void {
    out.* = .{ .kind = .none };
    if (!isDirHandle(dir)) return;
    var buf: [96]u8 = undefined;
    const at = pathOf(dir, &buf) orelse return;
    // (The name after it, in the same buffer: a table's path copied in.)
    const base = if (at.len == 1) 0 else at.len;
    const len = base + 1 + name.len;
    if (len > buf.len) return;
    if (at.ptr != @as([*]const u8, &buf)) std.mem.copyForwards(u8, buf[0..base], at[0..base]);
    buf[base] = '/';
    @memcpy(buf[base + 1 .. len], name);
    what(ctx, buf[0..len], out, target);
}

/// `vfs.Fs.meta_at`: what `stat` says of the directory or link whose
/// handle is `handle`, if it is still there (a process's things are not
/// once it has ended). False for a generated file: the VFS asks by the
/// path then.
fn metaAt(ctx: *anyopaque, handle: u64, out: *vfs.Meta) bool {
    var buf: [48]u8 = undefined;
    const path = pathOf(handle, &buf) orelse return false;
    if (!metaOf(ctx, path, out)) return false;
    return out.ino == handle;
}

/// `what` of a path not in a process's directory: a file of `/proc`
/// itself, or what is in `/proc/sys` and `/proc/net` (`procfs.findProc`,
/// by the path as `/proc` has it).
fn topWhat(path: []const u8, out: *vfs.What) void {
    if (std.mem.indexOfScalarPos(u8, path, 1, '/') == null) {
        if (procfs.find(path[1..], false)) |f| {
            out.* = .{ .kind = .file, .handle = (core.Handle{ .kind = .top_file, .file = @intCast(@backingInt(f)) }).encode().? };
            return;
        }
    }
    var buf: [96]u8 = undefined;
    if (path.len + 5 > buf.len) return;
    const full = std.fmt.bufPrint(&buf, "/proc{s}", .{path}) catch return;
    const found = procfs.findProc(full) orelse return;
    switch (found) {
        .none => {},
        .directory => out.* = .{ .kind = .directory, .handle = core.fixedHandle(.top_dir, 0, 0, path) },
        .file => |f| out.* = .{ .kind = .file, .handle = (core.Handle{ .kind = .top_file, .file = @intCast(@backingInt(f)) }).encode().? },
    }
}

/// `what` of a path in the directory of the process `pid`, which is there.
fn pidWhat(me: *proc.Process, pid: u64, in: core.Shape.In, out: *vfs.What, target: []u8) void {
    const own = pid == me.pid;
    switch (in) {
        .dir => out.* = .{ .kind = .directory, .handle = (core.Handle{ .kind = .pid_dir, .pid = pid }).encode().? },
        .name => |name| {
            // `exe`: a file to the walk, a link to the rest (above).
            if (std.mem.eql(u8, name, "exe")) {
                if (own) out.* = .{ .kind = .file, .handle = (core.Handle{ .kind = .exe, .pid = pid }).encode().? } else othersLink(me, pid, .exe, 0, out, target);
                return;
            }
            // `cwd`: the working directory, itself (a link to an object);
            // `root`: the root, which a process's own view shows at `/`.
            if (std.mem.eql(u8, name, "cwd")) {
                if (own) out.* = .{ .kind = .symlink, .handle = (core.Handle{ .kind = .cwd_link, .pid = pid }).encode().?, .target_len = cwdTarget(me, target), .magic = true } else othersLink(me, pid, .cwd_link, 0, out, target);
                return;
            }
            if (std.mem.eql(u8, name, "root")) {
                if (own) out.* = .{ .kind = .symlink, .handle = (core.Handle{ .kind = .root_link, .pid = pid }).encode().?, .target_len = copyTarget("/", target) } else othersLink(me, pid, .root_link, 0, out, target);
                return;
            }
            // (Another's `maps` and `environ` are there, and read only by
            // who may trace it: `syscall.openGenerated`.)
            const f = procfs.find(name, true) orelse return;
            out.* = .{ .kind = .file, .handle = (core.Handle{ .kind = .pid_file, .file = @intCast(@backingInt(f)), .pid = pid }).encode().? };
        },
        .task => out.* = .{ .kind = .directory, .handle = (core.Handle{ .kind = .task_dir, .pid = pid }).encode().? },
        .tid => |tid| if (hasThread(me, pid, tid)) {
            out.* = .{ .kind = .directory, .handle = (core.Handle{ .kind = .tid_dir, .pid = pid, .sub = tid }).encode().? };
        },
        .tid_name => |t| {
            const f: procfs.File = if (std.mem.eql(u8, t.name, "comm")) .task_comm else if (std.mem.eql(u8, t.name, "stat")) .task_stat else if (std.mem.eql(u8, t.name, "status")) .task_status else return;
            if (!hasThread(me, pid, t.tid)) return;
            out.* = .{ .kind = .file, .handle = (core.Handle{ .kind = .tid_file, .file = @intCast(@backingInt(f)), .pid = pid, .sub = t.tid }).encode().? };
        },
        .fd => out.* = .{ .kind = .directory, .handle = (core.Handle{ .kind = .fd_dir, .pid = pid }).encode().? },
        .fd_n => |fd| if (own) {
            const len = fdTarget(proc.viewOf(me), me, fd, target) orelse return;
            out.* = .{ .kind = .symlink, .handle = (core.Handle{ .kind = .fd_link, .pid = pid, .sub = fd }).encode().?, .target_len = len, .magic = true };
        } else othersLink(me, pid, .fd_link, fd, out, target),
    }
}

/// `what` of `exe`, `cwd`, `root` or `fd/<fd>` (`kind` says which) of
/// another process, `pid`: a link whose text is what it leads to, said as
/// the caller's view shows it, as the caller's own are. A walk follows
/// the text (no link of another's leads to an object). To a caller that
/// may not trace the process (`permission.mayTraceRead`) the link is there
/// all the same, but is neither read nor followed (`What.refused`), as
/// Linux's `proc_fd_access_allowed` refuses it. Nothing for a process
/// that gave up what the link would lead to on its way out, and for a
/// descriptor not open.
noinline fn othersLink(me: *proc.Process, pid: u64, kind: core.Kind, fd: u64, out: *vfs.What, target: []u8) void {
    const p = proc.findShown(pid) orelse return;
    defer proc.release(p);
    const handle = (core.Handle{ .kind = kind, .pid = pid, .sub = fd }).encode() orelse return;
    const c = proc.credOf(p);
    if (!permission.mayTraceRead(&c, false, p.dumpable.load(.acquire) == 1)) {
        if (kind == .fd_link and nextFd(p, fd) != fd) return;
        out.* = .{ .kind = .symlink, .handle = handle, .refused = true };
        return;
    }
    const v = proc.viewOf(me);
    const len = switch (kind) {
        .exe => exeTarget(v, p, target),
        .cwd_link => blk: {
            const d = proc.cwdHeldOf(p) orelse return;
            defer vfs.dirs.release(d);
            break :blk dirTarget(v, d, target);
        },
        .root_link => rootTarget(v, p, target),
        .fd_link => fdTarget(v, p, fd, target),
        else => null,
    } orelse return;
    out.* = .{ .kind = .symlink, .handle = handle, .target_len = len };
}

/// What the link `exe` of another process `p` says: the program it runs,
/// as the view `v` shows it; null for one the view does not show.
noinline fn exeTarget(v: ?*kview.View, p: *proc.Process, buf: []u8) ?usize {
    var name_buf: [256]u8 = undefined;
    var name: []u8 = &name_buf;
    var heap_buf: ?[]u8 = null;
    defer if (heap_buf) |h| heap.allocator.free(h);
    var n = proc.programNameOf(p, name);
    if (n > name.len) {
        // (A longer path, on the heap: it may have changed meanwhile.)
        heap_buf = heap.allocator.alloc(u8, n) catch return null;
        name = heap_buf.?;
        n = proc.programNameOf(p, name);
        if (n > name.len) return null;
    }
    const shown = kview.shownOf(v, name[0..n], &.{}) orelse return null;
    return copyTarget(shown, buf);
}

/// What the link `root` of another process `p` says: the root of its
/// view, as the view `v` shows it (`/` for one at or above `v`'s); null
/// once the process gave up its view on its way out.
noinline fn rootTarget(v: ?*kview.View, p: *proc.Process, buf: []u8) ?usize {
    var ended = false;
    const its = proc.viewHeldOf(p, &ended);
    defer proc.putView(its);
    if (ended) return null;
    const shown = kview.shownOf(v, kview.rootOf(its), &.{}) orelse "/";
    return copyTarget(shown, buf);
}

/// Whether the process `pid` has the thread `tid`.
fn hasThread(me: *proc.Process, pid: u64, tid: u64) bool {
    const p = if (pid == me.pid) me else proc.findShown(pid) orelse return false;
    defer if (p != me) proc.release(p);
    return proc.hasThread(p, tid);
}

/// What the link of descriptor `fd` of `p` says, copied into `buf` as far
/// as it fits; its whole length, or null if `fd` is not open. A
/// directory's path as it is now (`dirTarget`), and the path kept with a
/// file open for writing, as the caller's view `v` shows them; else what
/// Linux says of a pipe, a socket or an anonymous file. A text for
/// `readlink` and for a path that goes on through it: what the caller's
/// own link leads to is the open file itself (`linkedOf`).
fn fdTarget(v: ?*kview.View, p: *proc.Process, fd: u64, buf: []u8) ?usize {
    // Held past the table's lock: the open file may be closed meanwhile
    // (and another process's table emptied as it ends: `closeFiles`).
    const of = blk: {
        const held = p.files_lock.acquire();
        defer p.files_lock.release(held);
        if (fd >= p.files.len) return null;
        const of = p.files[@intCast(fd)] orelse return null;
        open_file.retain(of);
        break :blk of;
    };
    defer open_file.unref(of);
    if (of.dir) |d| return dirTarget(v, d, buf);
    if (of.path.len != 0) {
        var shown_buf: [512]u8 = undefined;
        if (kview.shownOf(v, of.path, &shown_buf)) |shown| return copyTarget(shown, buf);
    }
    return otherTarget(of, buf);
}

/// What the link `cwd` of `me` says: its working directory's path now.
fn cwdTarget(me: *proc.Process, buf: []u8) usize {
    const v = proc.viewOf(me);
    // (The process's, as `/proc/self` is: its main thread's.)
    const d = proc.cwdHeldOf(me) orelse return 0;
    defer vfs.dirs.release(d);
    return dirTarget(v, d, buf);
}

/// The path the held directory `d` has now, as the view `v` shows it,
/// copied into `buf` as far as it fits (its whole length): after a
/// `rename` of it or of a directory above it, its new one; with
/// " (deleted)" after it, as Linux's, once it was removed. A directory
/// the view does not show, or one of a path longer than this has room
/// for, is not told; nor is one moved, through another mount of its
/// filesystem, to where its own does not reach. The path is made from
/// the tree of held directories when it is asked for (`vfs.dirs.pathOf`).
noinline fn dirTarget(v: ?*kview.View, d: *const vfs.Dir, buf: []u8) usize {
    var text_buf: [512]u8 = undefined;
    var shown_buf: [512]u8 = undefined;
    const hidden = "anon_inode:[directory]";
    const now = vfs.dirs.pathOf(d, &text_buf) orelse return copyTarget(hidden, buf);
    if (now.outside) return copyTarget(hidden, buf);
    const shown = kview.shownOf(v, now.text, &shown_buf) orelse return copyTarget(hidden, buf);
    const n = copyTarget(shown, buf);
    if (!now.gone) return n;
    const mark = " (deleted)";
    if (buf.len > n) {
        const room = @min(mark.len, buf.len - n);
        @memcpy(buf[n..][0..room], mark[0..room]);
    }
    return n + mark.len;
}

/// `fdTarget` of an open file with no path.
noinline fn otherTarget(of: *const open_file.OpenFile, buf: []u8) usize {
    var text_buf: [48]u8 = undefined;
    const text = switch (of.kind) {
        .pipe_read, .pipe_write, .pipe_both => "pipe:[0]",
        .socket => "socket:[0]",
        .console, .pty_slave, .pty_master => "/dev/console",
        .input => std.fmt.bufPrint(&text_buf, "/dev/input/event{d}", .{of.input.device.index}) catch "/dev/input",
        else => std.fmt.bufPrint(&text_buf, "anon_inode:[{s}]", .{@tagName(of.kind)}) catch "anon_inode:[file]",
    };
    return copyTarget(text, buf);
}

fn isDir(ctx: *anyopaque, path: []const u8) bool {
    var w: vfs.What = .{};
    what(ctx, path, &w, &.{});
    return w.kind == .directory;
}

fn readlink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
    var w: vfs.What = .{};
    what(ctx, path, &w, buf);
    return if (w.kind == .symlink) w.target_len else null;
}

/// What `stat` says besides the type: the handle as the inode number;
/// a process's things owned by its user, the rest by root's; files 0444
/// (`comm` 0644, `environ` 0400), directories 0555 (`fd` 0500), links
/// 0777, as Linux's (`fs/proc/base.c`). These are also the bits the
/// walk and `open` ask of who comes (`permission.zig`).
///
/// A process's own `fd` is its own to search and list, whoever owns it
/// (Linux's `proc_fd_permission`: one that is not dumpable, and so user
/// 0's, lists its descriptors all the same): it is said to be the
/// caller's (its filesystem user and group) to the process itself.
/// Another process's `fd` is searched and listed by its owner, as any
/// directory 0500 is (`EACCES` to others).
fn metaOf(ctx: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
    var w: vfs.What = .{};
    var none: [0]u8 = .{};
    what(ctx, path, &w, &none);
    const h = core.Handle.decode(w.handle) orelse return false;
    out.* = .{ .atime = 0, .mtime = 0, .ctime = 0, .nlink = 1, .mode = 0o444, .ino = w.handle };
    switch (w.kind) {
        .directory => {
            out.mode = 0o555;
            out.nlink = 2;
            if (h.kind == .fd_dir) {
                out.mode = 0o500;
                const me = caller() orelse return false;
                if (h.pid == me.pid) {
                    const c = permission.credNow();
                    out.uid = c.uid[proc.Cred.FS];
                    out.gid = c.gid[proc.Cred.FS];
                    return true;
                }
            }
        },
        .symlink => out.mode = 0o777,
        .file => if (h.kind == .exe) {
            out.mode = 0o777;
        } else if (h.kind == .pid_file and h.file == @backingInt(procfs.File.environ)) {
            out.mode = 0o400;
        } else if (h.kind == .pid_file and (h.file == @backingInt(procfs.File.comm) or h.file == @backingInt(procfs.File.loginuid)) or h.kind == .tid_file and h.file == @backingInt(procfs.File.task_comm)) {
            out.mode = 0o644;
        },
        else => return false,
    }
    if (h.kind != .root and h.kind != .top_file and h.kind != .top_dir and h.kind != .self_link) owner(h.pid, out);
    return true;
}

/// The owner of the process `pid`'s things: its effective user and group,
/// or user 0's while it is not dumpable (`Process.dumpable`), as Linux's
/// `task_dump_owner` has it.
fn owner(pid: u64, out: *vfs.Meta) void {
    const me = caller() orelse return;
    const p = if (pid == me.pid) me else proc.findShown(pid) orelse return;
    defer if (p != me) proc.release(p);
    if (p.dumpable.load(.acquire) != 1) {
        out.uid = 0;
        out.gid = 0;
        return;
    }
    const cred = proc.credOf(p);
    out.uid = cred.uid[proc.Cred.EFFECTIVE];
    out.gid = cred.gid[proc.Cred.EFFECTIVE];
}

/// The next entry of the directory `dir`. The root: `root_entries`, then
/// the processes (the cookie past `PIDS_COOKIE` the last ID listed, so
/// processes that come and go meanwhile move nothing); a process's
/// directory: `pid_entries`; `task` and `fd`: by ID and number.
fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    const me = caller() orelse return null;
    switch (core.parse(dir)) {
        .root => {
            while (cookie.* < core.root_entries.len) {
                const name = core.root_entries[@intCast(cookie.*)];
                cookie.* += 1;
                if (entry(ctx, "", name, name_buf)) |e| return e;
            }
            const after = if (cookie.* < core.PIDS_COOKIE) 0 else cookie.* - core.PIDS_COOKIE;
            const pid = proc.pidAfter(after) orelse return null;
            if (pid > core.MAX_ID) return null;
            cookie.* = core.PIDS_COOKIE + pid;
            const name = std.fmt.bufPrint(name_buf, "{d}", .{pid}) catch return null;
            return .{ .name = name, .kind = .directory, .ino = (core.Handle{ .kind = .pid_dir, .pid = pid }).encode().? };
        },
        .top => |whole| return topNext(whole, cookie, name_buf),
        .pid => |p| {
            if (!exists(me, p.pid)) return null;
            switch (p.in) {
                .dir => {
                    // (A link of a process on its way out that leads to
                    // nothing any more is left out; the rest come after.)
                    while (cookie.* < core.pid_entries.len) {
                        const name = core.pid_entries[@intCast(cookie.*)].name;
                        cookie.* += 1;
                        if (entry(ctx, dir, name, name_buf)) |e| return e;
                    }
                    return null;
                },
                .task => {
                    const t = if (p.pid == me.pid) me else proc.findShown(p.pid) orelse return null;
                    defer if (t != me) proc.release(t);
                    const tid = proc.tidAfter(t, cookie.*) orelse return null;
                    if (tid > core.MAX_ID) return null;
                    cookie.* = tid;
                    const name = std.fmt.bufPrint(name_buf, "{d}", .{tid}) catch return null;
                    return .{ .name = name, .kind = .directory, .ino = (core.Handle{ .kind = .tid_dir, .pid = p.pid, .sub = tid }).encode().? };
                },
                .tid => {
                    const names = [_][]const u8{ "comm", "stat", "status" };
                    if (cookie.* >= names.len) return null;
                    const name = names[@intCast(cookie.*)];
                    cookie.* += 1;
                    return entry(ctx, dir, name, name_buf);
                },
                .fd => {
                    const t = if (p.pid == me.pid) me else proc.findShown(p.pid) orelse return null;
                    defer if (t != me) proc.release(t);
                    const fd = nextFd(t, cookie.*) orelse return null;
                    cookie.* = fd + 1;
                    const name = std.fmt.bufPrint(name_buf, "{d}", .{fd}) catch return null;
                    return .{ .name = name, .kind = .symlink, .ino = (core.Handle{ .kind = .fd_link, .pid = p.pid, .sub = fd }).encode().? };
                },
                else => return null,
            }
        },
        else => return null,
    }
}

/// The lowest open descriptor of `p` at or above `from`.
fn nextFd(p: *proc.Process, from: u64) ?u64 {
    const held = p.files_lock.acquire();
    defer p.files_lock.release(held);
    var fd = from;
    while (fd < p.files.len) : (fd += 1) {
        if (p.files[@intCast(fd)] != null) return fd;
    }
    return null;
}

/// The entry `name` of the directory `dir` (inside the mount; "" for its
/// root), as `what` says it is; null if it is nothing (a link of
/// another process's that gave up what it leads to). The name is copied into `name_buf`.
fn entry(ctx: *anyopaque, dir: []const u8, name: []const u8, name_buf: []u8) ?vfs.DirEntry {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, name }) catch return null;
    var w: vfs.What = .{};
    var none: [0]u8 = .{};
    what(ctx, path, &w, &none);
    const h = core.Handle.decode(w.handle);
    const kind: @FieldType(vfs.DirEntry, "kind") = switch (w.kind) {
        .directory => .directory,
        .symlink => .symlink,
        // `exe`: a link to a listing (`ls -l`), as on Linux.
        .file => if (h != null and h.?.kind == .exe) .symlink else .file,
        else => return null,
    };
    if (name.len > name_buf.len) return null;
    @memcpy(name_buf[0..name.len], name);
    return .{ .name = name_buf[0..name.len], .kind = kind, .ino = w.handle };
}

/// The next entry of a directory of `/proc/sys` or `/proc/net`
/// (`procfs.proc_dirs`).
fn topNext(dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    var buf: [96]u8 = undefined;
    const full = std.fmt.bufPrint(&buf, "/proc{s}", .{dir}) catch return null;
    while (procfs.procEntryAt(@intCast(@min(cookie.*, std.math.maxInt(u32))))) |e| {
        cookie.* += 1;
        const slash = std.mem.lastIndexOfScalar(u8, e.path, '/').?;
        if (!std.mem.eql(u8, e.path[0..slash], full)) continue;
        const name = e.path[slash + 1 ..];
        if (name.len > name_buf.len) return null;
        @memcpy(name_buf[0..name.len], name);
        const ino = if (e.file) |f| (core.Handle{ .kind = .top_file, .file = @intCast(@backingInt(f)) }).encode().? else core.fixedHandle(.top_dir, 0, 0, e.path["/proc".len..]);
        return .{ .name = name_buf[0..name.len], .kind = if (e.file == null) .directory else .file, .ino = ino };
    }
    return null;
}

/// What the system call layer opens for a generated file (`Fs.generated`)
/// of this filesystem or of sysfs (`fs/sysfs.zig`), by its handle: the
/// text of `file`, about the process `pid` (0: the caller, for the
/// machine's) and its thread `tid`, with the argument `arg`, numbered
/// `ino` on the device `dev`; or the process's program (`exe`). Null for
/// a handle of no such file.
pub const Opened = union(enum) {
    text: struct { file: procfs.File, pid: u64 = 0, tid: u64 = 0, arg: u8 = 0, ino: u64, dev: u32 },
    exe,
};

pub fn openedOf(handle: u64) ?Opened {
    const h = core.Handle.decode(handle) orelse return null;
    const file = std.enums.fromInt(procfs.File, h.file) orelse return null;
    return switch (h.kind) {
        .exe => .exe,
        .top_file => .{ .text = .{ .file = file, .ino = handle, .dev = DEV } },
        .pid_file => .{ .text = .{ .file = file, .pid = h.pid, .ino = handle, .dev = DEV } },
        .tid_file => .{ .text = .{ .file = file, .pid = h.pid, .tid = h.sub, .ino = handle, .dev = DEV } },
        .sys_file => .{ .text = .{ .file = file, .arg = @truncate(h.pid), .ino = handle, .dev = sysfs.SYS_DEV } },
        .cg_file => .{ .text = .{ .file = file, .arg = @truncate(h.pid), .ino = handle, .dev = sysfs.CGROUP_DEV } },
        else => null,
    };
}

/// What a link of this filesystem that leads to an object (`vfs.What.magic`)
/// leads to, by the link's handle: a descriptor of the caller's, or its
/// working directory. Null for any other handle, and for a link of
/// another process's.
pub const Linked = union(enum) { fd: u64, cwd };

pub fn linkedOf(handle: u64) ?Linked {
    const h = core.Handle.decode(handle) orelse return null;
    const me = caller() orelse return null;
    if (h.pid != me.pid) return null;
    return switch (h.kind) {
        .fd_link => .{ .fd = h.sub },
        .cwd_link => .cwd,
        else => null,
    };
}

/// `statfs`'s `f_type` of the filesystem of the device `dev`, if it is
/// one of these (what `fstatfs` of a generated file says).
pub fn magicOfDev(dev: u32) ?i64 {
    return switch (dev) {
        DEV => MAGIC,
        sysfs.SYS_DEV => sysfs.SYS_MAGIC,
        sysfs.CGROUP_DEV => sysfs.CGROUP_MAGIC,
        else => null,
    };
}
