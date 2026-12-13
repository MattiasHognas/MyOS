//! `/sys` (Linux's sysfs) and `/sys/fs/cgroup` (the one control group, as
//! Linux's cgroup2 shows its root) as filesystems: mounted at boot there,
//! and wherever `mount -t sysfs` or `-t cgroup2` puts them again.
//!
//! One implementation, two filesystems: each shows the part of
//! `procfs.sys_tree` below its place (`/sys`, `/sys/fs/cgroup`) and, in
//! `/sys/block`, the disks of the block registry, looked up
//! by the path as `/sys` has it (`procfs.findSys`), so what is added to
//! the tree is in both. In `/sys` also the input devices' directories
//! and the links to them (`/sys/class/input`, `/sys/dev/char`), which
//! `input/evdev.zig` names; a link reads as its target (`readlink`).
//! Sysfs leaves out what is below `/sys/fs/cgroup`: the control groups'
//! own filesystem is mounted there, and is its own to
//! `statfs` (a runtime finds control groups (v2) by its magic and by
//! `/proc/self/mountinfo`'s type). Their files are texts made when one is
//! opened (`Fs.generated`), from the handles `what` gives
//! (`procfs_core.fixedHandle`, which are their inode numbers too).
//! Nothing of them is kept in the cache of names (`Fs.uncached`): the
//! files of the disks come and go, and input devices are added. Read-only.

const std = @import("std");

const vfs = @import("../vfs.zig");
const core = @import("../procfs_core.zig");
const procfs = @import("../procfs.zig");
const evdev = @import("../input/evdev.zig");

/// The device numbers `stat` gives everything of them, wherever they are
/// mounted: the ones they always had here.
pub const SYS_DEV = 21;
pub const CGROUP_DEV = 22;
/// `statfs`'s `f_type`: `SYSFS_MAGIC`, `CGROUP2_SUPER_MAGIC`.
pub const SYS_MAGIC = 0x62656572;
pub const CGROUP_MAGIC = 0x63677270;

const Instance = struct {
    /// Where it is in `procfs.sys_tree`.
    prefix: []const u8,
    file_kind: core.Kind,
    dir_kind: core.Kind,
    magic: i64,
};

var sys: Instance = .{ .prefix = "/sys", .file_kind = .sys_file, .dir_kind = .sys_dir, .magic = SYS_MAGIC };
var cgroup: Instance = .{ .prefix = "/sys/fs/cgroup", .file_kind = .cg_file, .dir_kind = .cg_dir, .magic = CGROUP_MAGIC };

/// Sysfs, to be mounted.
pub fn get() vfs.Fs {
    return fsOf(&sys, "sysfs", SYS_DEV);
}

/// The control groups' filesystem, to be mounted.
pub fn getCgroup() vfs.Fs {
    return fsOf(&cgroup, "cgroup2", CGROUP_DEV);
}

fn fsOf(i: *Instance, kind: []const u8, dev: u32) vfs.Fs {
    return .{
        .ctx = @ptrCast(i),
        .kind = kind,
        .dev = dev,
        .uncached = true,
        .generated = true,
        .lookup = lookup,
        .is_dir = isDir,
        .next = next,
        .what = what,
        .readlink = readlink,
        .meta_of = metaOf,
        .statfs = statfs,
    };
}

fn instanceOf(ctx: *anyopaque) *Instance {
    return @ptrCast(@alignCast(ctx));
}

fn lookup(_: *anyopaque, _: []const u8) ?vfs.Node {
    return null; // its files are opened from their handles (`Fs.generated`)
}

fn statfs(ctx: *anyopaque, out: *vfs.Space) void {
    out.* = .{ .magic = instanceOf(ctx).magic, .block_size = 4096, .blocks = 0, .free = 0, .available = 0, .files = 0, .free_files = 0, .read_only = true };
}

/// The path as `/sys` has it, of `path` inside the mount of `i`, into
/// `buf`; null if it does not fit, or is the control groups' to sysfs.
fn fullPath(i: *const Instance, path: []const u8, buf: []u8) ?[]const u8 {
    const full = if (path.len == 1)
        std.fmt.bufPrint(buf, "{s}", .{i.prefix}) catch return null
    else
        std.fmt.bufPrint(buf, "{s}{s}", .{ i.prefix, path }) catch return null;
    if (i == &sys and std.mem.startsWith(u8, full, "/sys/fs/cgroup/")) return null;
    return full;
}

fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
    out.* = .{ .kind = .none };
    const i = instanceOf(ctx);
    var buf: [160]u8 = undefined;
    const full = fullPath(i, path, &buf) orelse return;
    if (i == &sys) {
        var link: [96]u8 = undefined;
        const input = evdev.sysFind(full, &link) catch return;
        if (input) |node| return inputWhat(i, node, full, out, target);
    }
    const found = procfs.findSys(full) orelse return;
    switch (found) {
        .none => {},
        .directory => out.* = .{ .kind = .directory, .handle = core.fixedHandle(i.dir_kind, 0, 0, full) },
        .file => |f| out.* = .{ .kind = .file, .handle = core.fixedHandle(i.file_kind, @intCast(@backingInt(f.file)), f.arg, full) },
    }
}

/// `what` of a path of the input devices' (`input/evdev.zig`): a link's
/// target copied into `target` as far as it fits.
fn inputWhat(i: *const Instance, node: evdev.SysNode, full: []const u8, out: *vfs.What, target: []u8) void {
    switch (node) {
        .directory => out.* = .{ .kind = .directory, .handle = core.fixedHandle(i.dir_kind, 0, 0, full) },
        .file => |f| {
            const a = evdev.argOf(f.attr, f.index);
            out.* = .{ .kind = .file, .handle = core.fixedHandle(i.file_kind, @intCast(@backingInt(procfs.inputFile(a.group))), a.arg, full) };
        },
        .link => |t| {
            const n = @min(t.len, target.len);
            @memcpy(target[0..n], t[0..n]);
            out.* = .{ .kind = .symlink, .handle = core.fixedHandle(i.dir_kind, 0, 0, full), .target_len = t.len };
        },
    }
}

fn readlink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
    var w: vfs.What = .{};
    var target: [96]u8 = undefined;
    what(ctx, path, &w, &target);
    if (w.kind != .symlink) return null;
    const n = @min(w.target_len, buf.len);
    @memcpy(buf[0..n], target[0..n]);
    return w.target_len;
}

fn isDir(ctx: *anyopaque, path: []const u8) bool {
    var w: vfs.What = .{};
    what(ctx, path, &w, &.{});
    return w.kind == .directory;
}

/// Directories 0555, files 0444 and links 0777, root's, numbered by
/// their handles.
fn metaOf(ctx: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
    var w: vfs.What = .{};
    var target: [96]u8 = undefined;
    what(ctx, path, &w, &target);
    out.* = .{ .atime = 0, .mtime = 0, .ctime = 0, .nlink = 1, .mode = 0o444, .ino = w.handle };
    switch (w.kind) {
        .directory => {
            out.mode = 0o555;
            out.nlink = 2;
        },
        .symlink => out.mode = 0o777,
        .file => {},
        else => return false,
    }
    return true;
}

/// The entries of `procfs.sys_tree` whose directory is `dir`, then what
/// the block registry puts below `/sys/block` (`procfs.nextSysBlock`): the
/// cookie is the place in the tree to look at next, and past the tree's
/// end the place among those.
fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    const i = instanceOf(ctx);
    var buf: [160]u8 = undefined;
    const full = fullPath(i, dir, &buf) orelse return null;
    while (cookie.* < procfs.sys_tree.len) {
        const e = procfs.sys_tree[@intCast(cookie.*)];
        cookie.* += 1;
        const slash = std.mem.lastIndexOfScalar(u8, e.path, '/') orelse continue;
        if (!std.mem.eql(u8, e.path[0..slash], full)) continue;
        if (i == &sys and std.mem.startsWith(u8, e.path, "/sys/fs/cgroup/")) continue;
        const name = e.path[slash + 1 ..];
        if (name.len > name_buf.len) return null;
        @memcpy(name_buf[0..name.len], name);
        const ino = if (e.file) |f| core.fixedHandle(i.file_kind, @intCast(@backingInt(f)), e.arg, e.path) else core.fixedHandle(i.dir_kind, 0, 0, e.path);
        return .{ .name = name_buf[0..name.len], .kind = if (e.file == null) .directory else .file, .ino = ino };
    }
    if (i != &sys) return null;
    var at = cookie.* - procfs.sys_tree.len;
    if (evdev.sysNext(full, &at, name_buf)) |e| {
        cookie.* = procfs.sys_tree.len + at;
        var path_buf: [160]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ full, e.name }) catch return null;
        var w: vfs.What = .{};
        var target: [96]u8 = undefined;
        what(ctx, path[i.prefix.len..], &w, &target);
        return .{ .name = e.name, .kind = switch (e.kind) {
            .directory => .directory,
            .file => .file,
            .link => .symlink,
        }, .ino = w.handle };
    }
    const e = procfs.nextSysBlock(full, &at) orelse return null;
    cookie.* = procfs.sys_tree.len + at;
    // Its number is its handle's, as `what` makes it: from its whole path.
    var path_buf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ full, e.name }) catch return null;
    if (e.name.len > name_buf.len) return null;
    @memcpy(name_buf[0..e.name.len], e.name);
    const ino = if (e.file) |f| core.fixedHandle(i.file_kind, @intCast(@backingInt(f)), e.arg, path) else core.fixedHandle(i.dir_kind, 0, 0, path);
    return .{ .name = name_buf[0..e.name.len], .kind = if (e.file == null) .directory else .file, .ino = ino };
}
