//! `/dev/pts`: the pseudo-terminals' slave ends, as Linux's devpts.
//!
//! A filesystem with nothing of its own: its root lists a node for each
//! pseudo-terminal whose master is open (`pty.zig`), named by its number,
//! a character device of major 136 and its number as the minor, owned
//! by whoever opened `/dev/ptmx` for it, mode 0620. It opens as any node
//! does, by its number (`devices.zig`). A pseudo-terminal coming and
//! going is told to the cache of names of every mount of it (`changed`).
//! Nothing can be made or removed in it (`EPERM`, as on Linux).
//!
//! What `stat` gives of a node here and `fstat` of an open slave agree
//! (`syscall.ptsStat`): one device number (`DEV`) wherever it is mounted,
//! and the terminal's number plus 3 as its inode number (devpts's: 1 is
//! the root, 2 `ptmx`); glibc's `ttyname` compares them.

const std = @import("std");

const vfs = @import("../vfs.zig");
const kpty = @import("../pty.zig");
const devices = @import("../devices.zig");

/// The device number of devpts: Linux's usual one.
pub const DEV = 0x18;
/// `statfs`'s `f_type` (`DEVPTS_SUPER_MAGIC`).
const MAGIC = 0x1cd1;

/// What tells its mounts from others' (`vfs.changeBy`): its address.
var instance: u8 = 0;

/// The filesystem, to be mounted (at `/dev/pts`, and wherever `mount`
/// puts it again).
pub fn get() vfs.Fs {
    return .{
        .ctx = @ptrCast(&instance),
        .kind = "devpts",
        .dev = DEV,
        .lookup = lookup,
        .is_dir = isDir,
        .next = next,
        .fifo_at = fifoAt,
        .what = what,
        .mode_of = modeOf,
        .owner_of = ownerOf,
        .meta_of = metaOf,
        .set_owner = setOwner,
        .set_mode = setMode,
        .statfs = statfs,
        .create = create,
        .mkdir = refusedMkdir,
        .unlink = refused,
        .rmdir = refused,
        .mkfifo = mkfifo,
    };
}

/// Pseudo-terminal `index` came or went: what the cache of names keeps
/// of its name goes. Called after the change, outside the terminals'
/// lock.
pub fn changed(index: u32) void {
    var buf: [12]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "/{d}", .{index}) catch unreachable;
    const c = vfs.changeBy(@ptrCast(&instance), path);
    c.end();
}

/// The terminal `path` names ("/<n>"), if it is listed.
fn terminalAt(path: []const u8) ?struct { index: u32, uid: u32, gid: u32, mode: u16 } {
    if (path.len < 2) return null;
    const n = std.fmt.parseInt(u32, path[1..], 10) catch return null;
    // (Its name is its number as `next` gives it: no "07".)
    if (path[1] == '0' and path.len > 2) return null;
    const owner = kpty.find(n) orelse return null;
    return .{ .index = n, .uid = owner.uid, .gid = owner.gid, .mode = owner.mode };
}

fn wordOf(index: u32) u64 {
    return devices.Special.node(.{ .type = .char, .rdev = devices.makedev(devices.PTS_MAJOR, index) }).word;
}

fn lookup(_: *anyopaque, _: []const u8) ?vfs.Node {
    return null;
}

fn isDir(_: *anyopaque, path: []const u8) bool {
    return path.len == 1;
}

fn fifoAt(_: *anyopaque, path: []const u8) ?u64 {
    const t = terminalAt(path) orelse return null;
    return wordOf(t.index);
}

fn what(_: *anyopaque, path: []const u8, out: *vfs.What, _: []u8) void {
    out.* = .{ .kind = .none };
    if (path.len == 1) {
        out.kind = .directory;
        return;
    }
    const t = terminalAt(path) orelse return;
    out.* = .{ .kind = .fifo, .fifo = wordOf(t.index) };
}

/// The terminals listed, by number: the cookie is the next to look at.
fn next(_: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    if (dir.len != 1) return null;
    const n = kpty.nextListed(cookie.*) orelse return null;
    cookie.* = n + 1;
    const name = std.fmt.bufPrint(name_buf, "{d}", .{n}) catch return null;
    return .{ .name = name, .kind = .fifo, .ino = n + 3 };
}

fn modeOf(_: *anyopaque, path: []const u8) ?u16 {
    if (path.len == 1) return 0o755;
    const t = terminalAt(path) orelse return null;
    return t.mode;
}

/// `chown` of a terminal's node: its owner and group are the terminal's
/// (what `sudo` and a login do to the terminal they made for someone, as
/// Linux's devpts lets them). The directory's own cannot change.
fn setOwner(_: *anyopaque, at: *const vfs.Name, uid: ?u32, gid: ?u32, clear_setid: bool) vfs.ChangeError!void {
    if (at.path.len == 1) return error.NotPermitted;
    const t = terminalAt(at.path) orelse return error.NotFound;
    if (!kpty.setOwner(t.index, uid, gid, clear_setid)) return error.NotFound;
}

/// `chmod` of a terminal's node (`mesg n`).
fn setMode(_: *anyopaque, at: *const vfs.Name, mode: u16) vfs.ChangeError!void {
    if (at.path.len == 1) return error.NotPermitted;
    const t = terminalAt(at.path) orelse return error.NotFound;
    if (!kpty.setMode(t.index, mode)) return error.NotFound;
}

fn ownerOf(_: *anyopaque, path: []const u8) ?[2]u32 {
    if (path.len == 1) return .{ 0, 0 };
    const t = terminalAt(path) orelse return null;
    return .{ t.uid, t.gid };
}

fn metaOf(_: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
    if (path.len == 1) {
        out.* = .{ .atime = 0, .mtime = 0, .ctime = 0, .nlink = 2, .mode = 0o755, .ino = 1 };
        return true;
    }
    const t = terminalAt(path) orelse return false;
    out.* = .{ .atime = 0, .mtime = 0, .ctime = 0, .nlink = 1, .mode = t.mode, .uid = t.uid, .gid = t.gid, .ino = t.index + 3 };
    return true;
}

fn statfs(_: *anyopaque, out: *vfs.Space) void {
    out.* = .{ .magic = MAGIC, .block_size = 4096, .blocks = 0, .free = 0, .available = 0, .files = 0, .free_files = 0, .read_only = false };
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

fn mkfifo(_: *anyopaque, _: *const vfs.Name, _: u64, _: u16, _: u32, _: u32) vfs.ChangeError!void {
    return error.NotPermitted;
}
