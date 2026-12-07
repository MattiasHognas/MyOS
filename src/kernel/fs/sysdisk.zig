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
const heap = @import("../heap.zig");
const Mutex = @import("../sync/mutex.zig").Mutex;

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

fn useState(what: []const u8) bool {
    const dev = disks.find(what) orelse {
        log.info("state={s}: no such partition; nothing written is kept", .{what});
        return false;
    };
    myfsfs.attach(dev, &state_fs) catch |e| {
        log.warn("state={s}: {s}; nothing written is kept", .{ what, @errorName(e) });
        return false;
    };
    if (!layOver()) {
        log.warn("state={s}: no memory to lay it over the root; nothing written is kept", .{what});
        return false;
    }
    log.info("{s}: the system's state, over the whole tree", .{dev.name});
    return true;
}

/// The state laid over the root as it is now: the overlay of the two
/// mounted at `/` in its place.
noinline fn layOver() bool {
    root_fs = vfs.rootFs() orelse return false;
    if (!overlay.make(heap.allocator, &.{ &state_fs, &root_fs }, .{ .changes = mutexLock(&over_lock), .files = mutexLock(&over_files_lock) }, &over_fs)) return false;
    vfs.mountRoot(over_fs);
    return true;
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
