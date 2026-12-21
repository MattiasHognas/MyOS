//! The system on a disk: its image as the root, its writable state over it.
//!
//! The kernel is started with an archive in memory (the initrd) as its
//! root, which is all there is on a machine without a disk. Its command
//! line can name two partitions instead:
//!
//!   root=<partition>    an EROFS volume: the system's image, read-only,
//!                       which becomes the root in place of the archive;
//!   state=<partition>   a myfs volume: what the machine itself wrote,
//!                       laid over the whole tree (`overlay.zig`, as
//!                       Linux's overlayfs): what it has is seen in place
//!                       of the image's, what is made or changed goes to
//!                       it, and a name of the image taken away is a
//!                       whiteout on it. The image is never written.
//!   userland=<name>     the userland tree of the state volume laid over
//!                       the image in its place (below), whatever the
//!                       volume names; made, empty, if it is not there.
//!   userland=none       no userland: the volume's root laid over the
//!                       image, whatever the volume names. MyOS alone,
//!                       the way back when a userland's tree does not
//!                       start (the installed disk's second boot entry),
//!                       from where `userland remove` deletes it.
//!
//! **Userlands.** A distribution installed on the machine (Debian's tree,
//! `app/bin/seed.zig`) is a tree of its own on the state volume, at
//! `/var/lib/myos/userlands/<name>`, and the volume names the one laid
//! over the root with the symbolic link `/var/lib/myos/userland`, whose
//! target is `userlands/<name>`. With one named, what is laid over the
//! image is that tree (`subtree.zig`), not the volume's root: what is
//! made or changed goes into the tree, so a userland is taken away by
//! deleting its directory, and another is put beside it, with nothing
//! else moved. The volume's own `/root` and `/home` are mounted over
//! the tree's (made if they are not there), so the homes are the same
//! files whichever userland is laid over, or none; and so is its
//! `/usr/lib/firmware/updates` (`FIRMWARE_UPDATES`), where MyOS's
//! `firmware` puts the device firmware it fetches, read before
//! `/usr/lib/firmware` as Linux reads it: MyOS's own, seen under every
//! userland and kept when one is removed. The rest of the
//! volume's root (MyOS's own state when no userland is named) is not
//! seen while one is. With none named, or a link of another shape, the
//! volume's root is laid over the image, as it always was; and so with
//! a link that names a tree marked to be removed (`REMOVE_MARK`, a file
//! in the tree `userland remove` writes when it is asked under the
//! userland itself): that boot is MyOS's own, and deletes the tree.
//!
//! A partition is named by its label in the partition table
//! (`LABEL=root`) or as the block layer names it (`nvme0n1p2`,
//! `/dev/nvme0n1p2`): `block/disks.zig`, `find`. So a new image replaces
//! the system and leaves the state alone, and the state follows the disk,
//! not the image. What is named and not there, or does not hold what it
//! should, is said in the log and left out: the system starts with what
//! it has (the archive as the root, a state that is not kept).

const std = @import("std");
const vfs = @import("../vfs.zig");
const disks = @import("../block/disks.zig");
const erofsfs = @import("erofsfs.zig");
const myfsfs = @import("myfsfs.zig");
const overlay = @import("overlay.zig");
const subtree = @import("subtree.zig");
const heap = @import("../heap.zig");
const Mutex = @import("../sync/mutex.zig").Mutex;

const log = std.log.scoped(.boot);

/// The value of `key=` in the command line `line` (words apart by
/// spaces, up to a `--`: the words after it are init's), or null.
pub fn option(line: []const u8, comptime key: []const u8) ?[]const u8 {
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    while (words.next()) |w| {
        if (std.mem.eql(u8, w, "--")) return null;
        if (std.mem.startsWith(u8, w, key ++ "=") and w.len > key.len + 1) return w[key.len + 1 ..];
    }
    return null;
}

/// What `use` did: the image as the root, the state over it, and the
/// userland tree of the state laid over in the volume's root's place.
pub const Used = struct { root: bool = false, state: bool = false, userland: bool = false };

/// Use the partitions the command line `line` names. Once, at boot,
/// before the first program.
pub fn use(line: []const u8) Used {
    var used: Used = .{};
    if (option(line, "root")) |what| used.root = useRoot(what);
    if (option(line, "state")) |what| {
        used.state = useState(what, option(line, "userland"));
        used.userland = used.state and userland_laid;
    }
    return used;
}

noinline fn useRoot(what: []const u8) bool {
    const dev = disks.find(what) orelse {
        log.info("root={s}: no such partition; the root stays the archive in memory", .{what});
        return false;
    };
    erofsfs.mountRoot(dev) catch |e| {
        log.warn("root={s}: {s}; the root stays the archive in memory", .{ what, @errorName(e) });
        return false;
    };
    return true;
}

/// The state volume's filesystem, once it is attached (for good), the
/// root it is laid over, and the overlay of the two. Not locals: the
/// volume is opened under the frames here, deep.
var state_fs: vfs.Fs = undefined;
var root_fs: vfs.Fs = undefined;
var over_fs: vfs.Fs = undefined;
/// What the overlay's changes take turns at, and what its list of open
/// files of the image is kept under.
var over_lock: Mutex = .{};
var over_files_lock: Mutex = .{};

fn useState(what: []const u8, userland_word: ?[]const u8) bool {
    const dev = disks.find(what) orelse {
        log.info("state={s}: no such partition; nothing written is kept", .{what});
        return false;
    };
    myfsfs.attach(dev, &state_fs) catch |e| {
        log.warn("state={s}: {s}; nothing written is kept", .{ what, @errorName(e) });
        return false;
    };
    const top = userlandOf(userland_word);
    if (!layOver(top)) {
        log.warn("state={s}: no memory to lay it over the root; nothing written is kept", .{what});
        return false;
    }
    if (userland_laid) {
        log.info("{s}: the userland {s} ({s}), over the whole tree", .{ dev.name, userland_name[0..userland_name_len], userland_path[0..userland_path_len] });
        mountHomes();
    } else log.info("{s}: the system's state, over the whole tree", .{dev.name});
    return true;
}

/// The state laid over the root as it is now: the overlay of `top` (the
/// state volume, or its userland tree) and the root mounted at `/` in
/// its place.
noinline fn layOver(top: *const vfs.Fs) bool {
    root_fs = vfs.rootFs() orelse return false;
    if (!overlay.make(heap.allocator, &.{ top, &root_fs }, .{ .changes = mutexLock(&over_lock), .files = mutexLock(&over_files_lock) }, &over_fs)) return false;
    vfs.mountRoot(over_fs);
    return true;
}

// The userland laid over the root

/// Where the userland trees are on the state volume, and the link that
/// names the one laid over the root.
pub const USERLANDS = "/var/lib/myos/userlands";
pub const USERLAND_LINK = "/var/lib/myos/userland";
/// The longest name of a userland.
pub const NAME_MAX = 64;

/// The userland laid over the root (`userland_laid`): its name, its
/// tree's path on the volume (which the subtree keeps), and the tree as a
/// filesystem. Not locals, for the same reason as the volume's.
var userland_laid = false;
var userland_name: [NAME_MAX]u8 = undefined;
var userland_name_len: usize = 0;
var userland_path: [USERLANDS.len + 1 + NAME_MAX]u8 = undefined;
var userland_path_len: usize = 0;
var tree_fs: vfs.Fs = undefined;
/// The directory of the device firmware MyOS fetches (`app/bin/firmware.zig`).
pub const FIRMWARE_UPDATES = "/usr/lib/firmware/updates";
/// The volume's `/root`, `/home` and `FIRMWARE_UPDATES`, mounted over the
/// tree's.
var home_fs: [3]vfs.Fs = undefined;
const HOMES = [_]struct { path: []const u8, mode: u16 }{
    .{ .path = "/root", .mode = 0o700 },
    .{ .path = "/home", .mode = 0o755 },
    .{ .path = FIRMWARE_UPDATES, .mode = 0o755 },
};

/// The word of the command line that lays no userland over the image
/// (`userland=none`), whatever the volume names: no userland has it as
/// its name.
pub const NO_USERLAND = "none";

/// A userland's name: a directory's name, no more (no `/`, not `.` or
/// `..`), of `NAME_MAX` bytes at most, and not `NO_USERLAND`.
pub fn isUserlandName(name: []const u8) bool {
    if (name.len == 0 or name.len > NAME_MAX) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    if (std.mem.eql(u8, name, NO_USERLAND)) return false;
    return std.mem.indexOfAny(u8, name, "/\x00") == null;
}

/// The name of the userland the link's target `target` names
/// (`userlands/<name>`), or null.
pub fn userlandOfLink(target: []const u8) ?[]const u8 {
    const head = "userlands/";
    if (!std.mem.startsWith(u8, target, head)) return null;
    const name = target[head.len..];
    return if (isUserlandName(name)) name else null;
}

/// What is laid over the image: the userland tree the command line
/// (`word`) or else the volume's link names, made if it is not there;
/// the volume's root if none is named, if the command line says
/// `NO_USERLAND`, or if the tree cannot be had.
noinline fn userlandOf(word: ?[]const u8) *const vfs.Fs {
    if (word) |w| if (std.mem.eql(u8, w, NO_USERLAND)) {
        log.info("userland=" ++ NO_USERLAND ++ ": no userland; the volume's root is laid over the image, whatever it names", .{});
        return &state_fs;
    };
    var target: [USERLANDS.len + NAME_MAX]u8 = undefined;
    const name = if (word) |w| w else blk: {
        const read = state_fs.readlink orelse return &state_fs;
        const n = read(state_fs.ctx, USERLAND_LINK, &target) orelse return &state_fs;
        if (n > target.len) {
            log.warn("{s}: its target is too long; the volume's root is laid over the image", .{USERLAND_LINK});
            return &state_fs;
        }
        const linked = userlandOfLink(target[0..n]) orelse {
            log.warn("{s} -> {s}: not userlands/<name>; the volume's root is laid over the image", .{ USERLAND_LINK, target[0..n] });
            return &state_fs;
        };
        if (markedForRemoval(linked)) {
            log.info("the userland {s} is marked to be removed ({s} in its tree); the volume's root is laid over the image", .{ linked, REMOVE_MARK });
            return &state_fs;
        }
        break :blk linked;
    };
    if (!isUserlandName(name)) {
        log.warn("userland={s}: not a name; the volume's root is laid over the image", .{name});
        return &state_fs;
    }
    @memcpy(userland_name[0..name.len], name);
    userland_name_len = name.len;
    const path = std.fmt.bufPrint(&userland_path, USERLANDS ++ "/{s}", .{name}) catch unreachable;
    userland_path_len = path.len;
    if (!madeDirs(path)) return &state_fs;
    if (!subtree.make(heap.allocator, &state_fs, path, &tree_fs)) {
        log.warn("userland {s}: no memory; the volume's root is laid over the image", .{name});
        return &state_fs;
    }
    userland_laid = true;
    return &tree_fs;
}

/// The mark of a userland that is to be removed, by its path in the
/// userland's tree: `userland remove` (`app/bin/userland.zig`) writes it
/// there when it is asked under the userland itself, where the tree is
/// the root and cannot be deleted. A tree the volume's link names that
/// has it is not laid over the root, so that boot is MyOS's own, which
/// deletes the tree (`init`). One the command line names is laid over
/// whatever it holds.
pub const REMOVE_MARK = "/var/lib/myos/userland.remove";

var mark_path: [USERLANDS.len + 1 + NAME_MAX + REMOVE_MARK.len]u8 = undefined;

/// Whether the tree of the userland `name` on the state volume has the
/// mark, a file.
noinline fn markedForRemoval(name: []const u8) bool {
    if (!isUserlandName(name)) return false;
    const path = std.fmt.bufPrint(&mark_path, USERLANDS ++ "/{s}" ++ REMOVE_MARK, .{name}) catch return false;
    var w: vfs.What = .{};
    vfs.whatIn(&state_fs, path, &w, &.{});
    return w.kind == .file;
}

/// Every directory of `path` (absolute, plain) on the state volume, made
/// where it is not there yet (mode 0755, user 0's); false, said in the
/// log, if one cannot be.
fn madeDirs(path: []const u8) bool {
    madeEach(path, path.len) catch |e| {
        log.warn("{s} on the state volume: {s}; the volume's root is laid over the image", .{ path, @errorName(e) });
        return false;
    };
    return true;
}

/// Every directory of `path` (absolute, plain) on the state volume that
/// ends at or before `upto`, made where it is not there yet (mode 0755,
/// user 0's).
fn madeEach(path: []const u8, upto: usize) vfs.ChangeError!void {
    const mk = state_fs.mkdir orelse return error.ReadOnly;
    var at: usize = 1;
    while (at <= upto) {
        const end = std.mem.indexOfScalarPos(u8, path, at, '/') orelse path.len;
        if (end > upto) break;
        const dir = path[0..end];
        if (!isDirOnState(dir)) try onState(mk, dir, 0o755, 0, 0);
        at = end + 1;
    }
}

/// `mk` (the state volume's `mkdir`) of `path` there, the name given as
/// the volume takes it (`vfs.nameIn`), made with mode `mode` and owner
/// `uid`, group `gid`, in the one change.
fn onState(mk: *const fn (ctx: *anyopaque, at: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void, path: []const u8, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    var n: vfs.Name = undefined;
    try vfs.nameIn(&state_fs, path, 0, &n);
    return mk(state_fs.ctx, &n, mode, uid, gid);
}

fn isDirOnState(path: []const u8) bool {
    const f = state_fs.is_dir orelse return false;
    return f(state_fs.ctx, path);
}

/// The volume's `/root`, `/home` and `FIRMWARE_UPDATES` mounted over the
/// userland's (made on the volume, with Debian's modes, where they are
/// not there yet, the directories above them 0755). The firmware's
/// directory is made in the tree too, empty, so that a listing of its
/// parent there shows it.
noinline fn mountHomes() void {
    for (HOMES, &home_fs) |h, *fs| {
        if (!isDirOnState(h.path)) {
            const mk = state_fs.mkdir orelse return;
            const parent = std.mem.lastIndexOfScalar(u8, h.path, '/') orelse 0;
            madeEach(h.path, parent) catch {};
            onState(mk, h.path, h.mode, 0, 0) catch |e| {
                log.warn("{s} on the state volume: {s}; the userland's own is seen", .{ h.path, @errorName(e) });
                continue;
            };
        }
        if (h.path.ptr == FIRMWARE_UPDATES.ptr) madeInTree(h.path);
        if (!subtree.make(heap.allocator, &state_fs, h.path, fs)) {
            log.warn("{s}: no memory; the userland's own is seen", .{h.path});
            continue;
        }
        vfs.mount(h.path, fs.*) catch {
            log.warn("{s}: no room for one more mount; the userland's own is seen", .{h.path});
            subtree.destroy(fs.*);
        };
    }
}

var in_tree_path: [USERLANDS.len + 1 + NAME_MAX + FIRMWARE_UPDATES.len]u8 = undefined;

/// `path` made in the userland's tree on the volume, where it is not
/// there yet; said in the log if it cannot be (the mount is made all the
/// same: only a listing of the parent leaves it out).
fn madeInTree(path: []const u8) void {
    const tree = userland_path[0..userland_path_len];
    const full = std.fmt.bufPrint(&in_tree_path, "{s}{s}", .{ tree, path }) catch return;
    madeEach(full, full.len) catch |e| log.warn("{s} on the state volume: {s}; a listing of its parent leaves it out", .{ full, @errorName(e) });
}

/// `m` as one of an overlay's locks (`overlay.Lock`).
pub fn mutexLock(m: *Mutex) overlay.Lock {
    return .{ .ctx = m, .lock = lockMutex, .unlock = unlockMutex };
}

fn lockMutex(ctx: *anyopaque) void {
    const m: *Mutex = @ptrCast(@alignCast(ctx));
    m.lock();
}

fn unlockMutex(ctx: *anyopaque) void {
    const m: *Mutex = @ptrCast(@alignCast(ctx));
    m.unlock();
}

// `use` at boot, on a thread of its own: the volumes are opened deep
// (their logs replayed, their trees read), on a whole kernel stack and
// not below the boot thread's frames.

const thread = @import("../thread.zig");
const timer = @import("../timer.zig");

var boot_line: []const u8 = "";
var boot_done: std.atomic.Value(bool) = .init(false);

fn bootThread() void {
    _ = use(boot_line);
    boot_done.store(true, .release);
}

/// `use(line)` on a thread of its own, waited for. Without a thread, on
/// this one.
pub fn useAtBoot(line: []const u8) void {
    boot_line = line;
    if (option(line, "root") == null and option(line, "state") == null) return;
    _ = thread.spawn(bootThread, null) catch {
        _ = use(line);
        return;
    };
    while (!boot_done.load(.acquire)) timer.sleepTicks(1);
}
