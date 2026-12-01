//! The system on a disk: its image as the root, its writable state over it.
//!
//! The kernel is started with an archive in memory (the initrd) as its
//! root, which is all there is on a machine without a disk. Its command
//! line can name two partitions instead (`docs/todo.md`, 11.6):
//!
//!   root=<partition>    an EROFS volume: the system's image, read-only,
//!                       which becomes the root in place of the archive;
//!   state=<partition>   a myfs volume: what the machine itself wrote.
//!                       Its directories `var`, `home` and `root` are
//!                       put at `/var`, `/home` and `/root`, and its
//!                       `etc` over the image's `/etc` (`subtree.zig`:
//!                       the image's files are there until one is
//!                       written over).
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
const subtree = @import("subtree.zig");

const log = std.log.scoped(.boot);

/// The value of `key=` in the command line `line` (words apart by
/// spaces), or null.
pub fn option(line: []const u8, comptime key: []const u8) ?[]const u8 {
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    while (words.next()) |w| {
        if (std.mem.startsWith(u8, w, key ++ "=") and w.len > key.len + 1) return w[key.len + 1 ..];
    }
    return null;
}

/// What `use` did.
pub const Used = struct { root: bool = false, state: bool = false };

/// The directories of the state volume and where they go; the last is
/// laid over the root's.
const places = [_]struct { dir: []const u8, over: bool }{
    .{ .dir = "/var", .over = false },
    .{ .dir = "/home", .over = false },
    .{ .dir = "/root", .over = false },
    .{ .dir = "/etc", .over = true },
};

/// Use the partitions the command line `line` names. Once, at boot,
/// before the first program.
pub fn use(line: []const u8) Used {
    var used: Used = .{};
    if (option(line, "root")) |what| used.root = useRoot(what);
    if (option(line, "state")) |what| used.state = useState(what);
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

/// The state volume's filesystem, once it is attached (for good). Not a
/// local: the volume is opened under the frames here, deep.
var state_fs: vfs.Fs = undefined;
/// The root as it is when the state is laid over it, and the state's
/// filesystems as they are mounted.
var root_fs: vfs.Fs = undefined;
var have_root = false;
var placed: [places.len]vfs.Fs = undefined;
var placed_count: usize = 0;

fn useState(what: []const u8) bool {
    const dev = disks.find(what) orelse {
        log.info("state={s}: no such partition; nothing written is kept", .{what});
        return false;
    };
    myfsfs.attach(dev, &state_fs) catch |e| {
        log.warn("state={s}: {s}; nothing written is kept", .{ what, @errorName(e) });
        return false;
    };
    noteRoot();
    for (&places) |*p| putState(what, p.dir, p.over);
    log.info("{s}: the system's state (/var, /home, /root, /etc over the image's)", .{dev.name});
    return true;
}

/// The state's directory `dir` at `dir`, over the root's if `over`.
noinline fn putState(what: []const u8, dir: []const u8, over: bool) void {
    const fs = &placed[placed_count];
    if (!subtree.make(&state_fs, dir, if (over and have_root) &root_fs else null, dir, fs))
        return log.warn("state={s}: {s} could not be made on it", .{ what, dir });
    placed_count += 1;
    mountState(what, dir, fs);
}

noinline fn mountState(what: []const u8, dir: []const u8, fs: *const vfs.Fs) void {
    vfs.mount(dir, fs.*) catch log.warn("state={s}: no room to mount {s}", .{ what, dir });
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

noinline fn noteRoot() void {
    root_fs = vfs.rootFs() orelse return;
    have_root = true;
}
