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
//! `input/evdev.zig` names, and the display card's, its platform
//! device's and the links to them (`/sys/class/drm`, `/sys/dev/char`,
//! `/sys/bus/platform`), which `drm/drm.zig` names (`kms.sysFind`); a
//! link reads as its target (`readlink`).
//! Sysfs leaves out what is below `/sys/fs/cgroup`: the control groups'
//! own filesystem is mounted there, and is its own to
//! `statfs` (a runtime finds control groups (v2) by its magic and by
//! `/proc/self/mountinfo`'s type). Their files are texts made when one is
//! opened (`Fs.generated`), from the handles `what` gives
//! (`procfs_core.fixedHandle`, which are their inode numbers too).
//! Nothing of them is kept in the cache of names (`Fs.uncached`): the
//! files of the disks come and go, and input devices are added.
//! Read-only, but for a device's `uevent` file, whose write sends the
//! device's event (`syscall.zig`'s `writeUevent`, `uevent.zig`).
//!
//! A directory's handle is made from its path, which no directory leaves,
//! so it lasts (`Fs.dirs_last`), and a name is found in the directory by
//! its handle (`whatIn`): the path is found again from the handle
//! (`dirPath`: a table made when the kernel is built for the directories
//! of `procfs.sys_tree`, a search through the listings for those the
//! kernel adds). A held directory is a node of the tree of held
//! directories (`dirs.zig`), and a walk from it starts at it.

const std = @import("std");

const vfs = @import("../vfs.zig");
const core = @import("../procfs_core.zig");
const procfs = @import("../procfs.zig");
const evdev = @import("../input/evdev.zig");
const drm = @import("../drm/drm.zig");
const served = @import("../drm/served.zig");
const pcisys = @import("../pcisys.zig");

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
        // A directory's handle is its path's (`core.fixedHandle`), which
        // never changes; a name in it is found by that (`whatIn`).
        .root = core.fixedHandle(i.dir_kind, 0, 0, i.prefix),
        .dirs_last = true,
        .what_in = whatIn,
        .meta_at = metaAt,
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

/// Whether the path `full` (as `/sys` has it) is of the mount of `i`: the
/// control groups' are not sysfs's, and only they are theirs.
fn within(i: *const Instance, full: []const u8) bool {
    if (i == &sys) return !begins(full, "/sys/fs/cgroup/");
    return same(full, i.prefix) or (begins(full, i.prefix) and full[i.prefix.len] == '/');
}

/// The path as `/sys` has it, of `path` inside the mount of `i`, into
/// `buf`; null if it does not fit, or is the control groups' to sysfs.
fn fullPath(i: *const Instance, path: []const u8, buf: []u8) ?[]const u8 {
    const full = if (path.len == 1)
        std.fmt.bufPrint(buf, "{s}", .{i.prefix}) catch return null
    else
        std.fmt.bufPrint(buf, "{s}{s}", .{ i.prefix, path }) catch return null;
    if (!within(i, full)) return null;
    return full;
}

/// A directory of `procfs.sys_tree`, by its handle without its kind
/// (`core.fixedHandle` of its path, `>> 5`: the same for sysfs's and the
/// control groups').
const StaticDir = struct { hash: u64, path: []const u8 };

const static_dirs = blk: {
    @setEvalBranchQuota(200_000);
    var n = 0;
    for (procfs.sys_tree) |e| {
        if (e.file == null) n += 1;
    }
    var list: [n]StaticDir = undefined;
    var k = 0;
    for (procfs.sys_tree) |e| {
        if (e.file != null) continue;
        list[k] = .{ .hash = core.fixedHandle(.sys_dir, 0, 0, e.path) >> 5, .path = e.path };
        k += 1;
    }
    break :blk list;
};

/// The path (as `/sys` has it) of the directory of the mount of `i`
/// whose handle `what` gave, found from the handle alone (a hash of the
/// path: `core.fixedHandle`), into `buf`: one of `procfs.sys_tree` from a
/// table, one the kernel adds (a disk's, an input device's) by a search
/// through the listings, below the directories those are added in
/// first. Null if it is none.
fn dirPath(i: *const Instance, handle: u64, buf: []u8) ?[]const u8 {
    if (handle & 0x1f != @backingInt(i.dir_kind)) return null;
    for (&static_dirs) |*d| {
        if (d.hash == handle >> 5 and within(i, d.path)) return d.path;
    }
    const roots: []const []const u8 = if (i == &sys) &.{ "/sys/devices/virtual/input", "/sys/devices/platform", "/sys/devices/pci0000:00", "/sys/bus/platform/drivers", "/sys/block", i.prefix } else &.{i.prefix};
    for (roots) |root| {
        if (root.len > buf.len) continue;
        @memcpy(buf[0..root.len], root);
        if (search(i, handle, buf, root.len)) |n| return buf[0..n];
    }
    return null;
}

/// How deep `search` looks: deeper than any directory the kernel adds.
const SEARCH_DEPTH = 6;

/// The directory whose handle is `handle`, below the one whose path is
/// `buf[0..start]`, at most `SEARCH_DEPTH` deep: the length of its path,
/// written into `buf` after that one's. One frame, whatever the depth:
/// it is asked under a walk (`whatIn`), deep in the kernel's stack.
fn search(i: *const Instance, handle: u64, buf: []u8, start: usize) ?usize {
    var cookies: [SEARCH_DEPTH]u64 = @splat(0);
    var lens: [SEARCH_DEPTH]u16 = undefined;
    var name_buf: [64]u8 = undefined;
    var depth: usize = 0;
    lens[0] = @intCast(start);
    while (true) {
        const len: usize = lens[depth];
        const e = nextFull(i, buf[0..len], &cookies[depth], &name_buf) orelse {
            if (depth == 0) return null;
            depth -= 1;
            continue;
        };
        if (e.kind != .directory) continue;
        const end = len + 1 + e.name.len;
        if (end > buf.len) continue;
        buf[len] = '/';
        @memcpy(buf[len + 1 .. end], e.name);
        if (e.ino == handle) return end;
        if (depth + 1 == SEARCH_DEPTH) continue;
        depth += 1;
        lens[depth] = @intCast(end);
        cookies[depth] = 0;
    }
}

fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
    out.* = .{ .kind = .none };
    const i = instanceOf(ctx);
    var buf: [160]u8 = undefined;
    const full = fullPath(i, path, &buf) orelse return;
    whatFull(i, full, out, target);
}

/// `vfs.Fs.what_in`: `what` of `name` in the directory whose handle is
/// `dir`, found by the handle (`dirPath`), not by the path it was
/// opened by.
fn whatIn(ctx: *anyopaque, dir: u64, name: []const u8, out: *vfs.What, target: []u8) void {
    out.* = .{ .kind = .none };
    const i = instanceOf(ctx);
    var buf: [160]u8 = undefined;
    const at = dirPath(i, dir, &buf) orelse return;
    // (The name after it, in the same buffer: a table's path copied in.)
    const len = at.len + 1 + name.len;
    if (len > buf.len) return;
    if (at.ptr != @as([*]const u8, &buf)) std.mem.copyForwards(u8, buf[0..at.len], at);
    buf[at.len] = '/';
    @memcpy(buf[at.len + 1 .. len], name);
    const full = buf[0..len];
    if (!within(i, full)) return;
    whatFull(i, full, out, target);
}

/// `what` of the path `full`, as `/sys` has it.
fn whatFull(i: *const Instance, full: []const u8, out: *vfs.What, target: []u8) void {
    out.* = .{ .kind = .none };
    if (i == &sys) {
        var link: [96]u8 = undefined;
        // The card's first: `/sys/dev/char` has its link among the input
        // devices', which name nothing else there.
        const card = drm.sysFind(full) catch return;
        if (card) |node| return cardWhat(i, node, full, out, target);
        const node_of = served.sysFind(full) catch return;
        if (node_of) |node| return servedWhat(i, node, full, out, target);
        const pci_node = pcisys.find(full) catch return;
        if (pci_node) |node| return pciWhat(i, node, full, out, target);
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

/// `what` of a path of the display card's (`drm/drm.zig`), as
/// `inputWhat`.
fn cardWhat(i: *const Instance, node: drm.kms.SysNode, full: []const u8, out: *vfs.What, target: []u8) void {
    switch (node) {
        .directory => out.* = .{ .kind = .directory, .handle = core.fixedHandle(i.dir_kind, 0, 0, full) },
        .file => |f| out.* = .{ .kind = .file, .handle = core.fixedHandle(i.file_kind, @intCast(@backingInt(procfs.File.drm_sys)), @backingInt(f), full) },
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
/// their handles; a device's `uevent` file 0644, as Linux's (root writes
/// it to have the device's event sent again).
fn metaOf(ctx: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
    const i = instanceOf(ctx);
    var buf: [160]u8 = undefined;
    const full = fullPath(i, path, &buf) orelse return false;
    return metaFull(i, full, out);
}

/// `vfs.Fs.meta_at`: `metaOf` of the directory whose handle is `handle`,
/// found by it (`dirPath`). False for a file or a link: the VFS asks by
/// the path then.
fn metaAt(ctx: *anyopaque, handle: u64, out: *vfs.Meta) bool {
    const i = instanceOf(ctx);
    var buf: [160]u8 = undefined;
    const full = dirPath(i, handle, &buf) orelse return false;
    return metaFull(i, full, out) and out.ino == handle;
}

/// `metaOf` of the path `full`, as `/sys` has it.
fn metaFull(i: *const Instance, full: []const u8, out: *vfs.Meta) bool {
    var w: vfs.What = .{};
    var target: [96]u8 = undefined;
    whatFull(i, full, &w, &target);
    out.* = .{ .atime = 0, .mtime = 0, .ctime = 0, .nlink = 1, .mode = 0o444, .ino = w.handle };
    switch (w.kind) {
        .directory => {
            out.mode = 0o555;
            out.nlink = 2;
        },
        .symlink => out.mode = 0o777,
        .file => if (begins(full[full.len -| "/uevent".len..], "/uevent")) {
            out.mode = 0o644;
        },
        else => return false,
    }
    return true;
}

/// The entries of `procfs.sys_tree` whose directory is `dir`, then the
/// input devices' (`evdev.sysNext`) or what the block registry puts
/// below `/sys/block` (`procfs.nextSysBlock`), then the display card's
/// (`drm.sysNext`, from `CARD_COOKIE` on): the cookie is the place in
/// the tree to look at next, and past the tree's end the place among
/// those.
fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    const i = instanceOf(ctx);
    var buf: [160]u8 = undefined;
    const full = fullPath(i, dir, &buf) orelse return null;
    return nextFull(i, full, cookie, name_buf);
}

/// Where the display card's entries of a directory begin among a
/// listing's cookies, past the tree's and the input devices' (`nextFull`).
const CARD_COOKIE: u64 = 1 << 32;

/// An entry `name` of the directory `full` that the kernel adds (an
/// input device's, the card's), numbered by its handle as `what` makes
/// it.
/// A directory's and a link's handle is made from the path alone; only a
/// file's needs what the file is (`whatFull`), so that `search`, which
/// looks for directories, asks for no more.
fn dynamicEntry(i: *const Instance, full: []const u8, name: []const u8, kind: @FieldType(vfs.DirEntry, "kind")) ?vfs.DirEntry {
    var path_buf: [160]u8 = undefined;
    const len = full.len + 1 + name.len;
    if (len > path_buf.len) return null;
    @memcpy(path_buf[0..full.len], full);
    path_buf[full.len] = '/';
    @memcpy(path_buf[full.len + 1 .. len], name);
    const path = path_buf[0..len];
    if (kind != .file) return .{ .name = name, .kind = kind, .ino = core.fixedHandle(i.dir_kind, 0, 0, path) };
    var w: vfs.What = .{};
    var target: [96]u8 = undefined;
    whatFull(i, path, &w, &target);
    return .{ .name = name, .kind = kind, .ino = w.handle };
}

/// `next` of the directory `full`, as `/sys` has it.
///
/// (An entry the kernel adds is numbered by `dynamicEntry`, which asks
/// what it is, from this frame, with the entry alone in it: the listing
/// that found it, `nextListed`, has returned by then. `search` goes
/// through here under a walk, deep in the kernel's stack.)
fn nextFull(i: *const Instance, full: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    var out: ?vfs.DirEntry = null;
    var added: Added = undefined;
    if (!nextListed(i, full, cookie, name_buf, &out, &added)) return out;
    return dynamicEntry(i, full, added.name, added.kind);
}

/// An entry the kernel adds to a directory, for `nextFull` to number.
const Added = struct { name: []const u8, kind: @FieldType(vfs.DirEntry, "kind") };

/// For `nextFull`: the next entry of `full`. False: it is in `out`,
/// whole (null: no more). True: it is one the kernel adds (an input
/// device's, the card's), in `added`, not yet numbered.
fn nextListed(i: *const Instance, full: []const u8, cookie: *u64, name_buf: []u8, out: *?vfs.DirEntry, added: *Added) bool {
    if (nextFixed(i, full, cookie, name_buf, out)) return false;
    if (i != &sys) return false;
    const at = cookie.* - procfs.sys_tree.len;
    if (at < CARD_COOKIE) {
        // The input devices' and the block registry's are in directories
        // of their own, which have none of the card's but `/sys/dev/char`.
        if (nextInput(full, at, cookie, name_buf, added)) return true;
        if (nextBlock(i, full, at, cookie, name_buf, out)) return false;
    }
    if (at < SERVED_COOKIE and nextCard(full, at, cookie, name_buf, added)) return true;
    if (at < PCI_COOKIE and nextServed(full, at, cookie, name_buf, added)) return true;
    return nextPci(full, at, cookie, name_buf, added);
}

/// For `nextListed`: the next entry of `full` among the files `/sys`
/// always has, into `out`. True: that is the answer (an entry, or none
/// for a name that does not fit); false: the fixed ones are at their end.
fn nextFixed(i: *const Instance, full: []const u8, cookie: *u64, name_buf: []u8, out: *?vfs.DirEntry) bool {
    while (cookie.* < procfs.sys_tree.len) {
        const e = procfs.sys_tree[@intCast(cookie.*)];
        cookie.* += 1;
        const slash = std.mem.lastIndexOfScalar(u8, e.path, '/') orelse continue;
        if (!same(e.path[0..slash], full)) continue;
        if (!within(i, e.path)) continue;
        const name = e.path[slash + 1 ..];
        if (name.len > name_buf.len) return true;
        @memcpy(name_buf[0..name.len], name);
        const ino = if (e.file) |f| core.fixedHandle(i.file_kind, @intCast(@backingInt(f)), e.arg, e.path) else core.fixedHandle(i.dir_kind, 0, 0, e.path);
        out.* = .{ .name = name_buf[0..name.len], .kind = if (e.file == null) .directory else .file, .ino = ino };
        return true;
    }
    return false;
}

/// For `nextListed`: the next entry of `full` among the input devices',
/// into `added`; false if it has none.
fn nextInput(full: []const u8, at: u64, cookie: *u64, name_buf: []u8, added: *Added) bool {
    var input_at = at;
    const e = evdev.sysNext(full, &input_at, name_buf) orelse return false;
    cookie.* = procfs.sys_tree.len + input_at;
    added.* = .{ .name = e.name, .kind = switch (e.kind) {
        .directory => .directory,
        .file => .file,
        .link => .symlink,
    } };
    return true;
}

/// For `nextListed`: the next entry of `full` among the block registry's,
/// into `out`. True: that is the answer (an entry, or none for a name
/// that does not fit); false: the registry has no more there.
fn nextBlock(i: *const Instance, full: []const u8, at: u64, cookie: *u64, name_buf: []u8, out: *?vfs.DirEntry) bool {
    var block_at = at;
    const e = procfs.nextSysBlock(full, &block_at) orelse return false;
    cookie.* = procfs.sys_tree.len + block_at;
    // Its number is its handle's, as `what` makes it: from its whole path.
    var path_buf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ full, e.name }) catch return true;
    if (e.name.len > name_buf.len) return true;
    @memcpy(name_buf[0..e.name.len], e.name);
    const ino = if (e.file) |f| core.fixedHandle(i.file_kind, @intCast(@backingInt(f)), e.arg, path) else core.fixedHandle(i.dir_kind, 0, 0, path);
    out.* = .{ .name = name_buf[0..e.name.len], .kind = if (e.file == null) .directory else .file, .ino = ino };
    return true;
}

/// For `nextListed`: the next entry of `full` among the card's, into
/// `added`; false at the end, and for a name that does not fit.
fn nextCard(full: []const u8, at: u64, cookie: *u64, name_buf: []u8, added: *Added) bool {
    var card_at = at -| CARD_COOKIE;
    const e = drm.sysNext(full, &card_at) orelse return false;
    cookie.* = procfs.sys_tree.len + CARD_COOKIE + card_at;
    if (e.name.len > name_buf.len) return false;
    @memcpy(name_buf[0..e.name.len], e.name);
    added.* = .{ .name = name_buf[0..e.name.len], .kind = switch (e.kind) {
        .directory => .directory,
        .file => .file,
        .link => .symlink,
    } };
    return true;
}

/// Whether `a` and `b` are the same bytes. A loop of its own, not
/// `std.mem.eql`: these names are compared at the bottom of the deepest
/// path the kernel has (a directory of `/sys` opened: the walk, the
/// listing, each entry asked what it is), and a Debug build's
/// `std.mem.eql` takes over a kilobyte of stack there.
fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

/// Whether `text` begins with `prefix` (`same`).
fn begins(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and same(text[0..prefix.len], prefix);
}

/// Where the DRM nodes' entries of a directory begin among a listing's
/// cookies, past the card's (`nextFull`).
const SERVED_COOKIE: u64 = 1 << 40;

/// For `nextListed`: the next entry of `full` among the DRM nodes'
/// drivers serve (`served.sysNext`), into `added`; false at the end, and
/// for a name that does not fit.
fn nextServed(full: []const u8, at: u64, cookie: *u64, name_buf: []u8, added: *Added) bool {
    var served_at = at -| SERVED_COOKIE;
    const e = served.sysNext(full, &served_at) orelse return false;
    cookie.* = procfs.sys_tree.len + SERVED_COOKIE + served_at;
    if (e.name.len > name_buf.len) return false;
    @memcpy(name_buf[0..e.name.len], e.name);
    added.* = .{ .name = name_buf[0..e.name.len], .kind = switch (e.kind) {
        .directory => .directory,
        .file => .file,
        .link => .symlink,
    } };
    return true;
}

/// `what` of a path of a DRM node's (`drm/served.zig`), as `cardWhat`.
fn servedWhat(i: *const Instance, node: served.SysNode, full: []const u8, out: *vfs.What, target: []u8) void {
    switch (node) {
        .directory => out.* = .{ .kind = .directory, .handle = core.fixedHandle(i.dir_kind, 0, 0, full) },
        .file => |arg| out.* = .{ .kind = .file, .handle = core.fixedHandle(i.file_kind, @intCast(@backingInt(procfs.File.drm_served)), arg, full) },
        .link => |t| {
            const n = @min(t.len, target.len);
            @memcpy(target[0..n], t[0..n]);
            out.* = .{ .kind = .symlink, .handle = core.fixedHandle(i.dir_kind, 0, 0, full), .target_len = t.len };
        },
    }
}

/// Where the PCI devices' entries of a directory begin among a listing's
/// cookies, past the DRM nodes' (`nextFull`).
const PCI_COOKIE: u64 = 1 << 48;

/// For `nextListed`: the next entry of `full` among the PCI devices'
/// (`pcisys.next`), into `added`, leaving out what the display card or a
/// DRM node lists there already; false at the end, and for a name that
/// does not fit.
noinline fn nextPci(full: []const u8, at: u64, cookie: *u64, name_buf: []u8, added: *Added) bool {
    var pci_at = at -| PCI_COOKIE;
    while (true) {
        const e = pcisys.next(full, &pci_at) orelse return false;
        cookie.* = procfs.sys_tree.len + PCI_COOKIE + pci_at;
        if (listedElsewhere(full, e.name)) continue;
        if (e.name.len > name_buf.len) return false;
        @memcpy(name_buf[0..e.name.len], e.name);
        added.* = .{ .name = name_buf[0..e.name.len], .kind = switch (e.kind) {
            .directory => .directory,
            .file => .file,
            .link => .symlink,
        } };
        return true;
    }
}

/// Whether the display card's or a DRM node's layout has `name` in `dir`.
noinline fn listedElsewhere(dir: []const u8, name: []const u8) bool {
    var buf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch return true;
    const card = drm.sysFind(path) catch return true;
    if (card != null) return true;
    const node = served.sysFind(path) catch return true;
    return node != null;
}

/// `what` of a path of a PCI device's (`pcisys.zig`), as `cardWhat`.
fn pciWhat(i: *const Instance, node: pcisys.core.Node, full: []const u8, out: *vfs.What, target: []u8) void {
    switch (node) {
        .directory => out.* = .{ .kind = .directory, .handle = core.fixedHandle(i.dir_kind, 0, 0, full) },
        .file => |f| {
            const kind: procfs.File = if (f.group == 0) .pci_a else .pci_b;
            out.* = .{ .kind = .file, .handle = core.fixedHandle(i.file_kind, @intCast(@backingInt(kind)), f.arg, full) };
        },
        .link => |t| {
            const n = @min(t.len, target.len);
            @memcpy(target[0..n], t[0..n]);
            out.* = .{ .kind = .symlink, .handle = core.fixedHandle(i.dir_kind, 0, 0, full), .target_len = t.len };
        },
    }
}
