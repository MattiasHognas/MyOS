//! The system's image and state (`fs/sysdisk.zig`, `fs/overlay.zig`): a
//! case of the suite for a myfs volume laid over the root as an overlay,
//! and the "image" scenario, which boots twice on one disk with the
//! disk's EROFS partition as the root and its myfs partition as the state
//! over the whole tree.

const std = @import("std");
const helpers = @import("helpers.zig");
const myfs_cases = @import("myfs_cases.zig");
const kernel_root = @import("root");
const vfs = kernel_root.kernel.vfs;
const disks = kernel_root.kernel.block.disks;
const gpt = kernel_root.kernel.block.gpt;
const overlay = kernel_root.kernel.fs.overlay;
const sysdisk = kernel_root.kernel.fs.sysdisk;
const serial = kernel_root.drivers.serial;
const heap = kernel_root.kernel.heap;
const Mutex = kernel_root.kernel.sync.mutex.Mutex;

/// The file at `path`, made if it is not there, holding `text` from its
/// start.
fn put(path: []const u8, text: []const u8) bool {
    return putAt(path, 0, text);
}

/// The file at `path`, made if it is not there, holding `text` at `at`.
fn putAt(path: []const u8, at: u64, text: []const u8) bool {
    const node = vfs.lookup(path) orelse (vfs.create(path) catch return false);
    defer vfs.release(&node);
    return (vfs.write(&node, at, text) catch return false) == text.len;
}

/// Whether the file at `path` begins with `text` and is as long.
fn holds(path: []const u8, text: []const u8) bool {
    var buf: [256]u8 = undefined;
    const node = vfs.lookup(path) orelse return false;
    defer vfs.release(&node);
    if (node.size != text.len) return false;
    return vfs.read(&node, 0, &buf) == text.len and std.mem.eql(u8, buf[0..text.len], text);
}

/// Whether nothing is at `path`.
fn gone(path: []const u8) bool {
    if (vfs.lookup(path)) |n| {
        vfs.release(&n);
        return false;
    }
    return !vfs.isDirectory(path) and !vfs.isLink(path);
}

/// How many entries of the directory `dir` are named `name`.
fn listed(dir: []const u8, name: []const u8) usize {
    var cookie: u64 = 0;
    var buf: [vfs.NAME_MAX]u8 = undefined;
    var n: usize = 0;
    while (vfs.next(dir, &cookie, &buf)) |e| {
        if (std.mem.eql(u8, e.name, name)) n += 1;
    }
    return n;
}

/// How many entries the directory `dir` has.
fn entries(dir: []const u8) usize {
    var cookie: u64 = 0;
    var buf: [vfs.NAME_MAX]u8 = undefined;
    var n: usize = 0;
    while (vfs.next(dir, &cookie, &buf)) |_| n += 1;
    return n;
}

/// Every file in the directory `dir` unlinked, whatever it holds (the
/// driver programs, which grow as drivers move out of the kernel). False
/// if one cannot be, or one unlinked is still listed.
fn unlinkAll(dir: []const u8) bool {
    var buf: [vfs.NAME_MAX]u8 = undefined;
    var path: [256]u8 = undefined;
    for (0..64) |_| {
        var cookie: u64 = 0;
        const e = vfs.next(dir, &cookie, &buf) orelse return true;
        const p = std.fmt.bufPrint(&path, "{s}/{s}", .{ dir, e.name }) catch return false;
        vfs.unlink(p) catch return false;
    }
    return false;
}

/// Whether the link at `path` points to `target`.
fn linksTo(path: []const u8, target: []const u8) bool {
    var buf: [64]u8 = undefined;
    const n = vfs.readLink(path, &buf) orelse return false;
    return std.mem.eql(u8, buf[0..n], target);
}

const MOTD = "Welcome to MyOS!\n";

// An overlay in the suite

/// What the case's overlay is made of, and its lock: for as long as it
/// is mounted, so not on a stack.
var top_fs: vfs.Fs = undefined;
var lower_fs: vfs.Fs = undefined;
var case_fs: vfs.Fs = undefined;
/// The volume's directory `TREE` as a filesystem (`fs/subtree.zig`), the
/// overlay's top when `case_tree` says so: what a userland tree on the
/// state volume is.
var tree_fs: vfs.Fs = undefined;
var case_tree: bool = false;
const TREE = "/tree";
var case_lock: Mutex = .{};
var case_files_lock: Mutex = .{};

/// A myfs volume on a disk in memory (mounted at /media) laid over the
/// root as an overlay, at /mnt. For `onThread`: 0, or the check that
/// failed.
pub fn overlayCase() u32 {
    if (!myfs_cases.openDisk(8)) return 1;
    defer myfs_cases.closeDisk();
    myfs_cases.myfsfs.mountDevice(&myfs_cases.dev, "/media", false) catch return 2;
    const failed = overlayMounted();
    myfs_cases.myfsfs.unmount("/media") catch return 62;
    return failed;
}

noinline fn overlayMounted() u32 {
    if (!caseMount()) return 3;
    const failed = overlayChecks();
    if (!caseUnmount()) return 60;
    return failed;
}

/// `/test/dirobj` (directories held while they are renamed and removed,
/// and the links that lead to them) in a directory of a myfs volume, and
/// then of an overlay with that volume as its top. 0, or 1000 and the
/// program's failing check on the volume, 2000 and it on the overlay.
pub fn dirObjects() u32 {
    if (!myfs_cases.openDisk(8)) return 1;
    defer myfs_cases.closeDisk();
    myfs_cases.myfsfs.mountDevice(&myfs_cases.dev, "/media", false) catch return 2;
    var failed: u32 = 0;
    const on_volume = helpers.runProgramArgs("/test/dirobj", &.{ "/test/dirobj", "/media" }, &.{}) orelse 255;
    if (on_volume != 0) failed = 1000 + @as(u32, @truncate(on_volume));
    if (failed == 0) failed = heldObjects("/media", 3000, true);
    // (A filesystem in memory says nothing of a file by its handle
    // alone: every answer there is by the path's text, and the same.)
    if (failed == 0) failed = heldObjects("/tmp", 4000, false);
    if (failed == 0) {
        if (!caseMount()) {
            failed = 3;
        } else {
            const on_overlay = helpers.runProgramArgs("/test/dirobj", &.{ "/test/dirobj", "/mnt" }, &.{}) orelse 255;
            if (on_overlay != 0) failed = 2000 + @as(u32, @truncate(on_overlay));
            if (failed == 0) failed = heldObjects("/mnt", 5000, true);
            if (!caseUnmount()) failed = 60;
        }
    }
    myfs_cases.myfsfs.unmount("/media") catch return 62;
    return failed;
}

/// `/test/dirobj held` in `where`: names given from held directories one,
/// four and eight deep say what their whole paths say. With `by_object`,
/// the kernel answered them from the directories' objects, with no path
/// made (`vfs.held_walks`): at each of the three depths, of the 400
/// `stat` calls it begins with, all but those the kernel left to the
/// text after a name it had to ask for (64 at most, and the first), at
/// least; else none was. 0, or `base` and the program's failing check,
/// `base` + 900 for the count.
fn heldObjects(comptime where: [:0]const u8, base: u32, by_object: bool) u32 {
    const before = vfs.held_walks.load(.monotonic);
    const code = helpers.runProgramArgs("/test/dirobj", &.{ "/test/dirobj", "held", where }, &.{}) orelse 255;
    if (code != 0) return base + @as(u32, @truncate(code));
    const walks = vfs.held_walks.load(.monotonic) - before;
    if (if (by_object) walks < 3 * 300 else walks != 0) return base + 900;
    return 0;
}

/// The case's overlay made and mounted at /mnt. (Its own frame, and the
/// next's: a `vfs.Fs` is not small.)
noinline fn caseMount() bool {
    top_fs = vfs.fsMountedAt("/media") orelse return false;
    lower_fs = vfs.rootFs() orelse return false;
    if (case_tree) {
        if (!vfs.isDirectory("/media" ++ TREE)) vfs.mkdir("/media" ++ TREE) catch return false;
        if (!vfs.subtree.make(heap.allocator, &top_fs, TREE, &tree_fs)) return false;
    }
    const top = if (case_tree) &tree_fs else &top_fs;
    if (overlay.make(heap.allocator, &.{ top, &lower_fs }, .{ .changes = sysdisk.mutexLock(&case_lock), .files = sysdisk.mutexLock(&case_files_lock) }, &case_fs)) {
        if (vfs.mount("/mnt", case_fs)) return true else |_| {}
        overlay.destroy(case_fs);
    }
    if (case_tree) vfs.subtree.destroy(tree_fs);
    return false;
}

noinline fn caseUnmount() bool {
    overlay.loosen(case_fs);
    _ = vfs.unmount("/mnt") catch return false;
    overlay.destroy(case_fs);
    if (case_tree) vfs.subtree.destroy(tree_fs);
    return true;
}

noinline fn overlayChecks() u32 {
    if (overlayNames()) |code| return code;
    if (overlayDirs()) |code| return code;
    if (overlayNumbers()) |code| return code;
    // The root itself, the lower layer, is as it was.
    if (!holds("/etc/motd", MOTD) or helpers.fileSize(kernel_root.init_path) == null) return 50;
    if (!vfs.isDirectory("/usr/lib/myos") or !vfs.isLink("/sbin")) return 51;
    return 0;
}

/// Names of the lower layer: there, not written, taken away, made again
/// and renamed over.
noinline fn overlayNames() ?u32 {
    // The lower layer's names are there, and its directory is one.
    if (!holds("/mnt/etc/motd", MOTD)) return 10;
    if (!vfs.isDirectory("/mnt/etc") or vfs.isDirectory("/mnt/etc/motd")) return 11;
    if (listed("/mnt/etc", "motd") != 1 or listed("/mnt/etc", "passwd") != 1) return 12;
    if (overlayCopies()) |code| return code;
    if (vfs.mkdir("/mnt/etc/motd") != error.Exists) return 16;
    if (vfs.unlink("/mnt/etc/nothing") != error.NotFound) return 17;
    // Taken away: gone from the overlay, a whiteout on the top, the
    // lower layer's own as it was.
    vfs.unlink("/mnt/etc/motd") catch return 18;
    if (!gone("/mnt/etc/motd") or listed("/mnt/etc", "motd") != 0) return 19;
    if (vfs.unlink("/mnt/etc/motd") != error.NotFound) return 20;
    if (!holds("/etc/motd", MOTD)) return 21;
    // Made again, on the top.
    if (!put("/mnt/etc/motd", "again\n") or !holds("/mnt/etc/motd", "again\n") or listed("/mnt/etc", "motd") != 1) return 22;
    if (!holds("/media/etc/motd", "again\n")) return 23;
    // A new file renamed over a lower name takes its place.
    if (!put("/mnt/etc/passwd.new", "changed\n")) return 24;
    vfs.rename("/mnt/etc/passwd.new", "/mnt/etc/passwd") catch return 25;
    if (!holds("/mnt/etc/passwd", "changed\n") or listed("/mnt/etc", "passwd") != 1 or listed("/mnt/etc", "passwd.new") != 0) return 26;
    if (holds("/etc/passwd", "changed\n")) return 27;
    // A link of the lower layer renamed: copied up, its old name gone.
    vfs.rename("/mnt/sbin", "/mnt/sbin.old") catch return 28;
    if (!linksTo("/mnt/sbin.old", "usr/sbin") or !gone("/mnt/sbin") or listed("/mnt", "sbin") != 0) return 29;
    if (!linksTo("/sbin", "usr/sbin")) return 30;
    return null;
}

/// Files of the lower layer copied up: written (what `open` for writing
/// does first, `vfs.prepareWrite`), with a node open on it before, which
/// reads what was written, and a mapping's node, which stays on the lower
/// layer's file; given a mode by path.
noinline fn overlayCopies() ?u32 {
    const held = vfs.lookup("/mnt/etc/passwd") orelse return 13;
    defer vfs.release(&held);
    const mapped = vfs.nodeNow(&held);
    defer vfs.release(&mapped);
    const size = vfs.sizeOf(&held);
    // The node itself is not written: the VFS copies the file first.
    if (vfs.write(&held, 0, "x") != error.ReadOnly) return 14;
    vfs.prepareWrite("/mnt/etc/passwd", null, true) catch return 15;
    {
        const node = vfs.lookup("/mnt/etc/passwd") orelse return 70;
        defer vfs.release(&node);
        if ((vfs.write(&node, 0, "X") catch return 71) != 1) return 71;
    }
    var buf: [2]u8 = undefined;
    if (vfs.read(&held, 0, &buf) != 2 or buf[0] != 'X' or vfs.sizeOf(&held) != size) return 72;
    if (vfs.read(&mapped, 0, &buf) != 2 or buf[0] != 'r') return 73;
    // On the top, whole; the lower layer's own as it was.
    if (helpers.fileSize("/media/etc/passwd") != size) return 74;
    if (vfs.read(&held, 1, &buf) != 2 or buf[0] != 'o' or buf[1] != 'o') return 75;
    if (helpers.readFileAt("/etc/passwd", 0, &buf) != 2 or buf[0] != 'r') return 76;
    // Given a mode by path: copied, its data with it.
    vfs.setMode("/mnt/etc/group", 0o600) catch return 77;
    if (vfs.modeOf("/mnt/etc/group") != 0o600 or helpers.fileSize("/media/etc/group") != helpers.fileSize("/etc/group")) return 78;
    return null;
}

/// Directories of the lower layer: copied up for what is made in them,
/// taken away and made again empty, not renamed.
noinline fn overlayDirs() ?u32 {
    // A file made in a directory only the lower layer has: the
    // directories above it copied to the top, with its modes.
    if (!put("/mnt/usr/lib/myos/note", "n\n") or !holds("/mnt/usr/lib/myos/note", "n\n")) return 31;
    if (!vfs.isDirectory("/media/usr/lib/myos") or vfs.modeOf("/media/usr/lib") != (vfs.modeOf("/usr/lib") orelse 0o755)) return 32;
    if (listed("/mnt/usr/lib/myos", "init") != 1 or listed("/mnt/usr/lib/myos", "note") != 1) return 33;
    // A directory not empty is not taken away; emptied, it is, and made
    // again it is empty: what the lower layer has there stays away.
    if (vfs.rmdir("/mnt/usr/lib/myos") != error.NotEmpty) return 34;
    vfs.unlink("/mnt/usr/lib/myos/init") catch return 35;
    vfs.unlink("/mnt/usr/lib/myos/seed") catch return 35;
    vfs.unlink("/mnt/usr/lib/myos/userland") catch return 35;
    vfs.unlink("/mnt/usr/lib/myos/profiles") catch return 35;
    vfs.unlink("/mnt/usr/lib/myos/login") catch return 35;
    vfs.unlink("/mnt/usr/lib/myos/desktop") catch return 35;
    inline for (.{ "BOOTX64.EFI", "limine-bios.sys", "limine-bios-hdd.bin" }) |f| vfs.unlink("/mnt/usr/lib/myos/boot/" ++ f) catch return 35;
    vfs.rmdir("/mnt/usr/lib/myos/boot") catch return 35;
    if (!unlinkAll("/mnt/usr/lib/myos/drivers")) return 35;
    vfs.rmdir("/mnt/usr/lib/myos/drivers") catch return 35;
    vfs.unlink("/mnt/usr/lib/myos/note") catch return 36;
    vfs.rmdir("/mnt/usr/lib/myos") catch return 37;
    if (!gone("/mnt/usr/lib/myos") or listed("/mnt/usr/lib", "myos") != 0) return 38;
    vfs.mkdir("/mnt/usr/lib/myos") catch return 39;
    if (!vfs.isDirectory("/mnt/usr/lib/myos") or entries("/mnt/usr/lib/myos") != 0 or !gone("/mnt/usr/lib/myos/init")) return 40;
    // A directory the lower layer has is not renamed (`EXDEV`); one of
    // the top's alone is.
    if (vfs.rename("/mnt/usr/bin", "/mnt/usr/bin2") != error.CrossDevice) return 41;
    if (vfs.rename("/mnt/etc", "/mnt/etc2") != error.CrossDevice) return 42;
    vfs.mkdir("/mnt/d") catch return 43;
    vfs.rename("/mnt/d", "/mnt/e") catch return 44;
    if (!vfs.isDirectory("/mnt/e") or !gone("/mnt/d")) return 45;
    // A directory of the lower layer given a mode: copied up.
    vfs.setMode("/mnt/usr/bin", 0o700) catch return 46;
    if (vfs.modeOf("/mnt/usr/bin") != 0o700 or vfs.modeOf("/usr/bin") == 0o700) return 47;
    if (helpers.fileSize("/mnt/usr/bin/false") == null) return 48;
    // And one given a mode decided by what it has now (`chmod`), which
    // the image in memory keeps for no directory: root's 0755, as its
    // copy is made.
    const Decided = struct {
        fn f(_: *const anyopaque, now: vfs.Attrs) vfs.Error!u16 {
            return if (now.mode & 0o777 == 0o755 and now.uid == 0) 0o750 else 0o777;
        }
    };
    vfs.setModeChecked("/mnt/opt", null, .{ .ctx = undefined, .f = Decided.f }) catch return 148;
    if (vfs.modeOf("/mnt/opt") != 0o750) return 149;
    return null;
}

/// What `stat` says over the layers: the overlay a device of its own, a
/// file of the lower layer and one of the top never one number, and a
/// listing's numbers the ones `stat` gives.
noinline fn overlayNumbers() ?u32 {
    if (vfs.devAt("/mnt") == vfs.devAt("/") or vfs.devAt("/mnt") == vfs.devAt("/media")) return 70;
    const lower = vfs.lookup("/mnt/usr/bin/false") orelse return 71;
    defer vfs.release(&lower);
    const top = vfs.lookup("/mnt/etc/motd") orelse return 72; // made on the top above
    defer vfs.release(&top);
    if (lower.dev != vfs.devAt("/mnt") or top.dev != lower.dev) return 73;
    if (vfs.inoOf(&lower) >> 56 != 1 or vfs.inoOf(&top) >> 56 != 0) return 74;
    // A directory copied up keeps the lower layer's number.
    var m: vfs.Meta = undefined;
    if (!vfs.metaAt("/mnt/usr/lib", &m) or m.nlink != 1 or m.dev != vfs.devAt("/mnt")) return 75;
    var cookie: u64 = 0;
    var buf: [vfs.NAME_MAX]u8 = undefined;
    while (vfs.next("/mnt/etc", &cookie, &buf)) |e| {
        if (!std.mem.eql(u8, e.name, "motd")) continue;
        if (e.ino != top.ino) return 76;
    }
    return null;
}

// What the overlay keeps of its layers, under changes on another CPU

/// A directory of the lower layer with few names, taken away and made
/// again (opaque) at the start: none of its names is seen after.
const KEPT_DIR = "/usr/lib/myos/boot";
const KEPT_GONE = KEPT_DIR ++ "/BOOTX64.EFI";
/// A file of the lower layer in a directory never changed: always seen.
const KEPT_STAYS = "/usr/bin/false";
const KEPT_ROUNDS = 400;
const KEPT_ASKERS = 3;

var kept_stop: std.atomic.Value(bool) = .init(false);
var kept_done: std.atomic.Value(u32) = .init(0);
var kept_wrong: std.atomic.Value(u32) = .init(0);
var kept_asked: std.atomic.Value(u32) = .init(0);

/// Asks the overlay itself (not the VFS's cache of names) about names
/// under the directories this case changes, and one it never does, until
/// told to stop.
fn keptAsker() void {
    defer _ = kept_done.fetchAdd(1, .release);
    const thread = kernel_root.kernel.thread;
    var w: vfs.What = undefined;
    var round: usize = 0;
    while (!kept_stop.load(.acquire)) : (round += 1) {
        case_fs.what.?(case_fs.ctx, KEPT_GONE, &w, &.{});
        if (w.kind != .none) _ = kept_wrong.fetchAdd(1, .monotonic);
        case_fs.what.?(case_fs.ctx, KEPT_STAYS, &w, &.{});
        if (w.kind != .file) _ = kept_wrong.fetchAdd(1, .monotonic);
        case_fs.what.?(case_fs.ctx, KEPT_DIR ++ "/t/f", &w, &.{});
        if (w.kind != .none and w.kind != .file) _ = kept_wrong.fetchAdd(1, .monotonic);
        _ = kept_asked.fetchAdd(1, .monotonic);
        if (round % 64 == 0) thread.yield();
    }
}

/// Which layers apply under a directory, kept by the overlay (`reach`)
/// and kept across changes of files, while other CPUs ask it about the
/// names under directories this one makes, takes away (a whiteout left)
/// and makes again (opaque), and renames: the lower layer's names under
/// the directory taken away are never seen again, and those of one never
/// changed always are. For `onThread`: 0, or the check that failed.
pub fn keptUnderChanges() u32 {
    if (!myfs_cases.openDisk(8)) return 1;
    defer myfs_cases.closeDisk();
    myfs_cases.myfsfs.mountDevice(&myfs_cases.dev, "/media", false) catch return 2;
    const failed = if (caseMount()) blk: {
        const code = keptMounted();
        break :blk if (!caseUnmount()) 60 else code;
    } else 3;
    myfs_cases.myfsfs.unmount("/media") catch return 62;
    return failed;
}

noinline fn keptMounted() u32 {
    const thread = kernel_root.kernel.thread;
    const timer = kernel_root.kernel.timer;
    inline for (.{ "BOOTX64.EFI", "limine-bios.sys", "limine-bios-hdd.bin" }) |f| vfs.unlink("/mnt" ++ KEPT_DIR ++ "/" ++ f) catch return 10;
    vfs.rmdir("/mnt" ++ KEPT_DIR) catch return 11;
    vfs.mkdir("/mnt" ++ KEPT_DIR) catch return 12;
    if (!gone("/mnt" ++ KEPT_GONE)) return 13;
    kept_stop.store(false, .monotonic);
    kept_done.store(0, .monotonic);
    kept_wrong.store(0, .monotonic);
    kept_asked.store(0, .monotonic);
    var started: u32 = 0;
    while (started < KEPT_ASKERS) : (started += 1) {
        _ = thread.spawn(keptAsker, null) catch break;
    }
    const result = keptRounds();
    kept_stop.store(true, .release);
    var waited: usize = 0;
    while (kept_done.load(.acquire) < started) : (waited += 1) {
        if (waited > 60 * timer.HZ) return 4;
        timer.sleepTicks(1);
    }
    helpers.quiesce();
    if (result != 0) return result;
    if (started != KEPT_ASKERS) return 5;
    if (kept_wrong.load(.acquire) != 0) return 6;
    if (kept_asked.load(.acquire) == 0) return 7;
    // And what the overlay keeps now is what a walk of its layers finds.
    if (!overlay.keptAgrees(case_fs)) return 8;
    if (!gone("/mnt" ++ KEPT_GONE) or helpers.fileSize("/mnt" ++ KEPT_STAYS) == null) return 9;
    return 0;
}

/// The changes: in the directory made again, a directory of the top's
/// made, a file made in it, the directory renamed, the file renamed,
/// linked and taken away, the directory taken away; and the directory
/// itself taken away (a whiteout, the lower layer's under it) and made
/// again (opaque) every few rounds. 0, or the check that failed.
noinline fn keptRounds() u32 {
    const thread = kernel_root.kernel.thread;
    const d = "/mnt" ++ KEPT_DIR;
    var round: usize = 0;
    while (round < KEPT_ROUNDS) : (round += 1) {
        vfs.mkdir(d ++ "/s") catch return 20;
        if (!put(d ++ "/s/f", "f")) return 21;
        vfs.rename(d ++ "/s", d ++ "/t") catch return 22;
        vfs.rename(d ++ "/t/f", d ++ "/t/g") catch return 23;
        vfs.link(d ++ "/t/g", d ++ "/t/f") catch return 24;
        vfs.unlink(d ++ "/t/g") catch return 25;
        if (!holds(d ++ "/t/f", "f")) return 26;
        vfs.unlink(d ++ "/t/f") catch return 27;
        vfs.rmdir(d ++ "/t") catch return 28;
        if (round % 4 == 0) {
            vfs.rmdir(d) catch return 29;
            vfs.mkdir(d) catch return 30;
        }
        if (round % 16 == 0) thread.yield();
    }
    return 0;
}

// Directories of an overlay held: a walk starts at the object

/// Where the case's overlay of the myfs volume (at /media) over the test
/// disk's EROFS volume (at /mnt) is mounted: a lower layer whose
/// directory handles last, as the system's image, which the suite's own
/// root (an archive in memory, read by the path) is not.
const OVER = "/tmp/over";
/// A directory only the EROFS volume has, three deep, and a file in it
/// (`tests/fixtures/erofs`).
const OVER_DEEP = OVER ++ "/docs/guide/deep";
const OVER_FILE = "nested file.md";

/// A directory of the overlay a process holds is walked from by the
/// object, as one of myfs is (`vfs.From`, `overlay.zig`'s `lasting`): a
/// directory of the image before it is copied up and after, one of the
/// volume's alone where it is renamed to, and one made where the image's
/// was taken away, which is another; then `/test/dirobj` in the overlay,
/// with the image's directory to hold. For `onThread`: 0, or the check
/// that failed (3000 and the program's).
pub fn overlayHeld() u32 {
    if (!myfs_cases.openDisk(8)) return 1;
    defer myfs_cases.closeDisk();
    myfs_cases.myfsfs.mountDevice(&myfs_cases.dev, "/media", false) catch return 2;
    var failed: u32 = 3;
    if (helpers.erofsfs.mount("nvme0n1p3", "/mnt")) |_| {
        failed = heldMounted();
        helpers.erofsfs.unmount("/mnt") catch {
            if (failed == 0) failed = 61;
        };
    } else |_| {}
    myfs_cases.myfsfs.unmount("/media") catch return 62;
    return failed;
}

noinline fn heldMounted() u32 {
    if (!heldMount()) return 4;
    var failed = listedInBatches();
    if (failed == 0) failed = heldChecks();
    if (failed == 0) failed = heldProgram();
    if (!heldUnmount()) return 60;
    return failed;
}

/// The EROFS volume's directories (its long and its Unicode names among
/// them) listed by its own `list`, and the overlay's over it, in batches
/// and stages of each size as `next` lists them
/// (`helpers.listsInBatches`). 0, else 4000 and what failed.
noinline fn listedInBatches() u32 {
    const dirs = [_][]const u8{ "/mnt", "/mnt/docs", "/mnt/docs/guide/deep", OVER, OVER ++ "/etc" };
    for (dirs, 0..) |dir, i| {
        var count: usize = 0;
        const r = helpers.listsInBatches(dir, &count);
        if (r != 0) return 4000 + @as(u32, @intCast(i)) * 100 + r;
        if (count == 0) return 4000 + @as(u32, @intCast(i)) * 100 + 99;
    }
    return 0;
}

/// (Frames of their own, as `caseMount`'s: a `vfs.Fs` is not small.)
noinline fn heldMount() bool {
    top_fs = vfs.fsMountedAt("/media") orelse return false;
    lower_fs = vfs.fsMountedAt("/mnt") orelse return false;
    if (!overlay.make(heap.allocator, &.{ &top_fs, &lower_fs }, .{ .changes = sysdisk.mutexLock(&case_lock), .files = sysdisk.mutexLock(&case_files_lock) }, &case_fs)) return false;
    vfs.mount(OVER, case_fs) catch {
        overlay.destroy(case_fs);
        return false;
    };
    return true;
}

noinline fn heldUnmount() bool {
    overlay.loosen(case_fs);
    _ = vfs.unmount(OVER) catch return false;
    overlay.destroy(case_fs);
    return true;
}

noinline fn heldProgram() u32 {
    const code = helpers.runProgramArgs("/test/dirobj", &.{ "/test/dirobj", OVER, OVER ++ "/etc", "os-release" }, &.{}) orelse 255;
    return if (code != 0) 3000 + @as(u32, @truncate(code)) else 0;
}

/// For the "bench" scenario (`tools/bench`, `overlay_*`): the benchmark
/// disk's myfs volume at /media, its EROFS volume at `BENCH_LOWER`, and
/// at /mnt an overlay of a new directory of the first (`/up`, as a
/// userland's tree is a directory of the state volume) over the second.
/// They stay until the machine is turned off. False if the disk is not
/// the benchmark's, or something is still mounted.
pub fn benchOverlay() bool {
    myfs_cases.myfsfs.mount("nvme0n1p1", "/media", false) catch return false;
    helpers.erofsfs.mount("nvme0n1p4", BENCH_LOWER) catch return false;
    return benchLaid();
}

const BENCH_LOWER = "/tmp/lower";

/// `benchOverlay`'s overlay and its two volumes unmounted, and all laid
/// again: nothing of them cached (the benchmark's listings from the disk
/// through the overlay, `overlay_ls_*_cold`, which a program cannot
/// mount itself). False if something would not go.
pub fn benchRelay() bool {
    overlay.loosen(case_fs);
    _ = vfs.unmount("/mnt") catch return false;
    overlay.destroy(case_fs);
    vfs.subtree.destroy(tree_fs);
    myfs_cases.myfsfs.unmount("/media") catch return false;
    helpers.erofsfs.unmount(BENCH_LOWER) catch return false;
    return benchOverlay();
}

noinline fn benchLaid() bool {
    top_fs = vfs.fsMountedAt("/media") orelse return false;
    lower_fs = vfs.fsMountedAt(BENCH_LOWER) orelse return false;
    if (!vfs.isDirectory("/media/up")) vfs.mkdir("/media/up") catch return false;
    if (!vfs.subtree.make(heap.allocator, &top_fs, "/up", &tree_fs)) return false;
    if (!overlay.make(heap.allocator, &.{ &tree_fs, &lower_fs }, .{ .changes = sysdisk.mutexLock(&case_lock), .files = sysdisk.mutexLock(&case_files_lock) }, &case_fs)) return false;
    vfs.mount("/mnt", case_fs) catch return false;
    return true;
}

/// What `name` is in the held directory `d`, walked to from the object,
/// with `dir` as the text of the directory's path (`buf`: room for three
/// paths); null if the walk failed.
noinline fn kindFrom(d: *const vfs.Dir, buf: []u8, dir: []const u8, name: []const u8) ?vfs.names_core.Kind {
    var w: vfs.Walked = undefined;
    if (!walkFrom(d, buf, dir, name, &w)) return null;
    return w.kind;
}

/// `kindFrom`, what the walk found into `w`; false if it failed.
noinline fn walkFrom(d: *const vfs.Dir, buf: []u8, dir: []const u8, name: []const u8, w: *vfs.Walked) bool {
    const third = buf.len / 3;
    const len = dir.len + 1 + name.len;
    if (len > third) return false;
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = '/';
    @memcpy(buf[dir.len + 1 ..][0..name.len], name);
    var from: vfs.From = .of(d, dir.len, vfs.dirs.seen());
    _ = vfs.walk(buf[third .. 2 * third], buf[2 * third ..], buf[0..len], true, null, w, false, &from) catch return false;
    return true;
}

noinline fn heldChecks() u32 {
    if (!case_fs.dirs_last) return 10;
    const buf = heap.allocator.alloc(u8, 3 * 256) catch return 11;
    defer heap.allocator.free(buf);
    if (heldImage(buf)) |code| return code;
    if (heldOwn(buf)) |code| return code;
    return 0;
}

/// A text as long as `OVER_DEEP` that names nothing: a walk given it as
/// the held directory's path finds a name only by the object.
const OVER_WRONG = OVER ++ "/docs/guide/none";

/// The image's directory, held before anything of the volume's is there.
noinline fn heldImage(buf: []u8) ?u32 {
    const deep = vfs.holdDir(OVER_DEEP, null, true) catch return 12;
    defer vfs.dirs.release(deep);
    // It has a place a walk starts at: the image's handle of it.
    if (deep.place.id == 0 or deep.place.handle >> overlay.HANDLE_SHIFT != 1) return 13;
    if (kindFrom(deep, buf, OVER_DEEP, OVER_FILE) != .file) return 14;
    if (kindFrom(deep, buf, OVER_DEEP, "new") != .none) return 15;
    // From the object, not by the text: the name is found in the
    // directory held whatever the text says (the cache of names has it
    // under the directory's id, and nothing above it is looked at). The
    // text alone names nothing, and the walk says it looked the name up
    // in the held directory: under its id, in the directory of its
    // handle.
    // (Looked up again first: in a cache that is full by now, an entry
    // nobody looked up since it was kept may have gone for another, and
    // the walk would go by the text. A lookup marks it used. The overlay
    // is asked a name by a path, not by a directory's handle, so from
    // the object a name is found through the cache alone.)
    comptime std.debug.assert(OVER_WRONG.len == OVER_DEEP.len);
    if (vfs.kindOf(OVER_WRONG ++ "/" ++ OVER_FILE).kind != .none) return 16;
    if (kindFrom(deep, buf, OVER_DEEP, OVER_FILE) != .file) return 14;
    var by_object: vfs.Walked = undefined;
    if (!walkFrom(deep, buf, OVER_WRONG, OVER_FILE, &by_object)) return 16;
    if (by_object.kind != .file or by_object.parent != deep.place.id or by_object.dir != deep.place.handle) return 16;
    // Something made in it: it is copied to the volume, with those above
    // it, and is the same directory, by the same handle: what was held
    // before finds the new name and the image's, and what is held now
    // is at the same place.
    if (!put(OVER_DEEP ++ "/new", "n\n")) return 17;
    if (!vfs.isDirectory("/media/docs/guide/deep")) return 18;
    if (kindFrom(deep, buf, OVER_DEEP, "new") != .file or kindFrom(deep, buf, OVER_DEEP, OVER_FILE) != .file) return 19;
    if (kindFrom(deep, buf, OVER_WRONG, "new") != .file) return 20;
    {
        const again = vfs.holdDir(OVER_DEEP, null, true) catch return 21;
        defer vfs.dirs.release(again);
        if (again.place.id != deep.place.id or again.place.handle != deep.place.handle) return 22;
    }
    // And the one above it, copied up with it.
    {
        const guide = vfs.holdDir(OVER ++ "/docs/guide", null, true) catch return 23;
        defer vfs.dirs.release(guide);
        if (guide.place.id == 0 or guide.place.id == deep.place.id or guide.place.handle >> overlay.HANDLE_SHIFT != 1) return 24;
        if (kindFrom(guide, buf, OVER ++ "/docs/guide", "deep") != .directory) return 25;
    }
    // Emptied and removed while it is held: the object says so. One made
    // in its place is another, the volume's alone, by another handle,
    // with nothing of the image's in it.
    vfs.unlink(OVER_DEEP ++ "/new") catch return 26;
    vfs.unlink(OVER_DEEP ++ "/" ++ OVER_FILE) catch return 26;
    vfs.rmdir(OVER_DEEP) catch return 27;
    if (!vfs.dirs.isGone(deep)) return 28;
    vfs.mkdir(OVER_DEEP) catch return 29;
    const made = vfs.holdDir(OVER_DEEP, null, true) catch return 30;
    defer vfs.dirs.release(made);
    if (made.place.id == 0 or made.place.id == deep.place.id or made.place.handle >> overlay.HANDLE_SHIFT != 0) return 31;
    if (kindFrom(made, buf, OVER_DEEP, OVER_FILE) != .none) return 32;
    if (!put(OVER_DEEP ++ "/second", "s\n") or kindFrom(made, buf, OVER_DEEP, "second") != .file) return 33;
    return null;
}

/// A directory of the volume's alone, held while it and the one above it
/// are renamed: the same place wherever it is, and a name in it found
/// from the object.
noinline fn heldOwn(buf: []u8) ?u32 {
    vfs.mkdir(OVER ++ "/own") catch return 40;
    vfs.mkdir(OVER ++ "/own/in") catch return 40;
    if (!put(OVER ++ "/own/in/f", "f\n")) return 40;
    const in = vfs.holdDir(OVER ++ "/own/in", null, true) catch return 41;
    defer vfs.dirs.release(in);
    if (in.place.id == 0 or in.place.handle >> overlay.HANDLE_SHIFT != 0) return 42;
    if (kindFrom(in, buf, OVER ++ "/own/in", "f") != .file) return 43;
    // Renamed to below a directory the image has too, and the one above
    // it renamed: the held object's path follows, and its place stays.
    vfs.rename(OVER ++ "/own/in", OVER ++ "/docs/in") catch return 44;
    var text: [64]u8 = undefined;
    const now = vfs.dirs.copy(in, &text) orelse return 45;
    if (now.gone or !std.mem.eql(u8, now.text, OVER ++ "/docs/in")) return 45;
    if (kindFrom(in, buf, OVER ++ "/docs/in", "f") != .file) return 46;
    const again = vfs.holdDir(OVER ++ "/docs/in", null, true) catch return 47;
    defer vfs.dirs.release(again);
    if (again.place.id != in.place.id) return 48;
    vfs.rename(OVER ++ "/docs/in", OVER ++ "/own/in") catch return 49;
    vfs.rename(OVER ++ "/own", OVER ++ "/other") catch return 49;
    if (kindFrom(in, buf, OVER ++ "/other/in", "f") != .file or kindFrom(in, buf, OVER ++ "/other/in", "g") != .none) return 50;
    if (!put(OVER ++ "/other/in/g", "g\n") or kindFrom(in, buf, OVER ++ "/other/in", "g") != .file) return 51;
    return null;
}

// Deep paths: a program and its interpreter on the state, read cold

/// A program whose interpreter (`PT_INTERP`) is `COLD_INTERP`, made by the
/// caller (`main.zig`'s `buildElf`) before `coldCase` runs.
pub var cold_program: []const u8 = &.{};
const COLD_DIR = "/mnt/cold/a/b/c";
pub const COLD_INTERP = COLD_DIR ++ "/interp";
const COLD_PROGRAM = COLD_DIR ++ "/program";
/// A script whose interpreter is `COLD_INTERP`, and a file that is not
/// there before a call makes it.
const COLD_SCRIPT = COLD_DIR ++ "/script";
const COLD_NEW = COLD_DIR ++ "/new";
/// Two files of `LARGE` blocks with a hole between each two (an extent
/// a block, so that freeing them empties leaves of the tree, which are
/// merged with their neighbours, read for it): one is unlinked, the
/// other has `COLD_OVER.new` renamed over it.
const COLD_LARGE = COLD_DIR ++ "/large";
const COLD_OVER = COLD_DIR ++ "/over";
/// A file as `COLD_LARGE`, whose last block (after a hole) starts with
/// `COLD_INTERP`: `/test/exec mapped` maps it and asks `faccessat` of that
/// path from the mapping. The page is faulted in during the copy of the
/// path, deep in the call, and its extent is in a leaf of the tree no
/// lookup on the way to the file has read: read from the disk under the
/// fault, through the page cache, below the file's own page being read
/// into the cache (the deepest path a library's page took under Debian's
/// `apt-get`).
const COLD_MAPPED = COLD_DIR ++ "/mapped";
const LARGE = 250;
/// The program again, where nothing of the volume is on the way to it:
/// only the interpreter is looked up and read through the overlay.
const TMP_PROGRAM = "/tmp/cold-program";
/// Empty files beside the program, enough that the volume's tree has
/// more than a level (the root is read when the volume is mounted, what
/// is below it only when a path leads there).
const FILLERS = 200;

/// The calls that go deepest into a filesystem (Linux's own, as
/// programs make them): an `execve` of a program with an interpreter and
/// of a `#!` script, an `openat` that makes a file,
/// `statx`, `statfs` and `openat`, and a `faccessat` whose path is in a
/// page of a file mapped private that faults in while it is copied
/// (`COLD_MAPPED`), and `utimensat` of a file and a directory of the
/// volume and of the image's file, directory and link, copied up for it
/// (`/test/utimes`), through the overlay into a myfs volume whose tree
/// and data are read from the disk, with nothing of it in a cache. The suite's check of the kernel stack's peak
/// (`MYOS_STACK_PEAK`) is what fails if they go too deep. For `onThread`:
/// 0, or the check that failed.
pub fn coldCase() u32 {
    case_tree = false;
    return coldChecks();
}

/// The same with the overlay's top a directory of the volume
/// (`fs/subtree.zig`), as a userland tree on the state volume is: one
/// more filesystem between the overlay and myfs in every call.
pub fn coldTreeCase() u32 {
    case_tree = true;
    defer case_tree = false;
    return coldChecks();
}

noinline fn coldChecks() u32 {
    if (!myfs_cases.openDisk(8)) return 1;
    defer myfs_cases.closeDisk();
    defer vfs.unlink(TMP_PROGRAM) catch {};
    if (coldMounted(coldFiles)) |code| return code;
    const calls = [_][2][]const u8{
        .{ "run", COLD_PROGRAM },
        .{ "run", TMP_PROGRAM },
        .{ "run", COLD_SCRIPT },
        .{ "create", COLD_NEW },
        .{ "unlink", COLD_LARGE },
        .{ "replace", COLD_OVER },
        .{ "statx", COLD_INTERP },
        .{ "statfs", COLD_INTERP },
        .{ "open", COLD_INTERP },
        .{ "mapped", COLD_MAPPED },
        .{ "utimens", COLD_INTERP },
        .{ "utimens", COLD_DIR },
    };
    for (calls, 0..) |call, i| {
        cold_call = call;
        if (coldMounted(coldCall)) |code| return code + 30 * @as(u32, @intCast(i));
    }
    if (coldMounted(utimesRun)) |code| return code + 500;
    return 0;
}

/// `/test/flock` in a directory of the overlay, whose top is a directory
/// of the volume as a userland tree's is: its two opens of one file
/// through the overlay, and the one from a `chroot` to the directory, are
/// one file to its locks (the overlay's device and the file's inode),
/// as two `userland install` runs in one tree find apt's lock taken.
/// For `onThread`: 0, or the check that failed.
pub fn overlayLocks() u32 {
    case_tree = true;
    defer case_tree = false;
    if (!myfs_cases.openDisk(8)) return 1;
    defer myfs_cases.closeDisk();
    return coldMounted(lockRun) orelse 0;
}

noinline fn lockRun() u32 {
    vfs.mkdir("/mnt/locks") catch return 4;
    const code = helpers.runProgramArgs("/test/flock", &.{ "/test/flock", "/mnt/locks" }, &.{}) orelse return 5;
    if (code != 0) {
        say("  overlay locks: /test/flock failed check", @intCast(code));
        return 6;
    }
    return 0;
}

/// What `coldCall` asks `/test/exec` to do, and of which path.
var cold_call: [2][]const u8 = .{ "", "" };

/// `f` run with the volume mounted at /media and the overlay at /mnt,
/// nothing of the volume in the page cache before; null, or the check
/// that failed.
noinline fn coldMounted(f: *const fn () u32) ?u32 {
    _ = kernel_root.kernel.pagecache.dropAll();
    myfs_cases.myfsfs.mountDevice(&myfs_cases.dev, "/media", false) catch return 2;
    const failed = if (caseMount()) blk: {
        const code = f();
        break :blk if (!caseUnmount()) 60 else code;
    } else 3;
    myfs_cases.myfsfs.unmount("/media") catch return 62;
    return if (failed == 0) null else failed;
}

/// `/test/exec` asked to do `cold_call`: a program run (the
/// interpreter's exit status is its argument count), or the interpreter
/// asked about.
noinline fn coldCall() u32 {
    const run = std.mem.eql(u8, cold_call[0], "run");
    const script = std.mem.eql(u8, cold_call[1], COLD_SCRIPT);
    return coldRun(&.{ "/test/exec", cold_call[0], cold_call[1] }, if (!run) 0 else if (script) 2 else 1);
}

/// The interpreter (a copy of `/fixtures/musl-hello-static-pie`) and the
/// program on the state, a few directories down, with the fillers; the
/// program in /tmp as well.
noinline fn coldFiles() u32 {
    const size = helpers.fileSize("/fixtures/musl-hello-static-pie") orelse return 10;
    const interp = heap.allocator.alloc(u8, @intCast(size)) catch return 11;
    defer heap.allocator.free(interp);
    if (helpers.readFileAt("/fixtures/musl-hello-static-pie", 0, interp) != size) return 12;
    for ([_][]const u8{ "/mnt/cold", "/mnt/cold/a", "/mnt/cold/a/b", COLD_DIR }) |dir| vfs.mkdir(dir) catch return 13;
    for (0..FILLERS) |i| {
        var name: [32]u8 = undefined;
        if (!put(std.fmt.bufPrint(&name, COLD_DIR ++ "/f{d}", .{i}) catch unreachable, "")) return 16;
    }
    if (!put(COLD_INTERP, interp) or !put(COLD_PROGRAM, cold_program) or !put(TMP_PROGRAM, cold_program)) return 14;
    if (!put(COLD_SCRIPT, "#!" ++ COLD_INTERP ++ "\n")) return 14;
    if (!putLarge(COLD_LARGE) or !putLarge(COLD_OVER) or !put(COLD_OVER ++ ".new", "new")) return 17;
    if (!putLarge(COLD_MAPPED) or !putAt(COLD_MAPPED, 2 * LARGE * 4096, COLD_INTERP ++ "\x00")) return 18;
    for ([_][]const u8{ COLD_INTERP, COLD_PROGRAM, COLD_SCRIPT, TMP_PROGRAM }) |path| vfs.setMode(path, 0o755) catch return 15;
    return 0;
}

/// A file at `path` of `LARGE` blocks, every other block of it a hole.
noinline fn putLarge(path: []const u8) bool {
    const node = vfs.create(path) catch return false;
    defer vfs.release(&node);
    for (0..LARGE) |i| {
        if ((vfs.write(&node, i * 2 * 4096, "block") catch return false) != 5) return false;
    }
    return true;
}

/// `/test/utimes` with the overlay at /mnt over the image: `utimensat` of
/// the image's file, directory and link through it, each copied up into
/// the volume read cold.
noinline fn utimesRun() u32 {
    const code = helpers.runProgramArgs("/test/utimes", &.{ "/test/utimes", "/mnt", "" }, &.{}) orelse return 25;
    if (code != 0) {
        say("  cold case: /test/utimes failed check", @intCast(code));
        return 26;
    }
    return 0;
}

/// `/test/exec` run with `argv`; 0 if it exits with `want`.
noinline fn coldRun(argv: []const []const u8, want: u64) u32 {
    const code = helpers.runProgramArgs("/test/exec", argv, &.{}) orelse return 25;
    if (code != want) {
        say("  cold case: /test/exec exit", @intCast(code));
        return 26;
    }
    return 0;
}

/// A partition is found by its label and by its names; what there is
/// none of is not.
pub fn labels() u32 {
    const four = disks.find("nvme0n1p4") orelse return 1;
    if (disks.find("LABEL=four") != four or disks.find("/dev/nvme0n1p4") != four) return 2;
    if (disks.find("LABEL=three") == four or disks.find("LABEL=three") == null) return 3;
    if (disks.find("LABEL=") != null or disks.find("LABEL=five") != null or disks.find("nvme7n1") != null) return 4;
    if (!std.mem.eql(u8, sysdisk.option("quiet root=LABEL=a  state=b", "root") orelse "", "LABEL=a")) return 5;
    if (!std.mem.eql(u8, sysdisk.option("quiet root=LABEL=a  state=b", "state") orelse "", "b")) return 6;
    if (sysdisk.option("xroot=1 root=", "root") != null or sysdisk.option("", "state") != null) return 7;
    // By its unique GUID in the table, in either case; and not by a GUID
    // no partition has, nor by one that is no GUID.
    const guid = disks.uniqueGuidOf(four) orelse return 8;
    var text: [36]u8 = undefined;
    var line: [9 + 36]u8 = undefined;
    const upper = std.fmt.bufPrint(&line, "PARTUUID={s}", .{gpt.guidText(guid, &text)}) catch return 9;
    if (disks.find(upper) != four) return 10;
    for (line[9..]) |*c| c.* = std.ascii.toLower(c.*);
    if (disks.find(&line) != four) return 11;
    line[9] = if (line[9] == '0') '1' else '0';
    if (disks.find(&line) != null) return 12;
    if (disks.find("PARTUUID=") != null or disks.find("PARTUUID=four") != null) return 13;
    const three = disks.find("LABEL=three") orelse return 14;
    if (std.mem.eql(u8, &(disks.uniqueGuidOf(three) orelse return 15), &guid)) return 16;
    // No userland is named `none`: that word lays none over the image.
    if (sysdisk.isUserlandName(sysdisk.NO_USERLAND) or sysdisk.userlandOfLink("userlands/none") != null) return 17;
    if (!sysdisk.isUserlandName("debian") or sysdisk.userlandOfLink("userlands/debian") == null) return 18;
    return 0;
}

// The "image" scenario

const LINE = "root=LABEL=three state=LABEL=four";
const NOTE = "kept across a boot\n";
/// 2026-01-01 00:00 UTC, in nanoseconds: the time `tools/mkerofs` gives
/// everything on the test disk's EROFS volume.
const IMAGE_TIME: i64 = 1_767_225_600 * std.time.ns_per_s;

fn say(comptime what: []const u8, code: u32) void {
    var line: [64]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&line, what ++ " {d}\n", .{code}) catch unreachable);
}

/// A digest of every byte of the image's partition, read from the device
/// itself: it must never change. 0 if it could not be read.
noinline fn imageDigest() u64 {
    const dev = disks.find("LABEL=three") orelse return 0;
    const per: u32 = 128;
    const buf = heap.allocator.alloc(u8, per * dev.block_size) catch return 0;
    defer heap.allocator.free(buf);
    var h = std.hash.Fnv1a_64.init();
    var lba: u64 = 0;
    while (lba < dev.blocks) {
        const n: u32 = @intCast(@min(per, dev.blocks - lba));
        const part = buf[0 .. n * dev.block_size];
        dev.read(lba, n, part) catch return 0;
        h.update(part);
        lba += n;
    }
    return h.final() | 1;
}

/// Where the first boot keeps the image's digest for the second.
const DIGEST = "/var/image-digest";

/// The first boot: the image as the root and the state over the whole
/// tree; names of the image taken away, made again and renamed over,
/// under `/etc`, `/usr` and elsewhere; a directory of it removed and made
/// again empty; files made where only the image has the directory, and
/// where it has nothing; another program at `/usr/sbin/init`; the image's
/// program runs, and reads a file the state holds; the image is not
/// written. Prints `MYOS_IMAGE_FIRST 0`, or the check that failed.
pub fn first() void {
    say("MYOS_IMAGE_FIRST", firstChecks());
}

noinline fn firstChecks() u32 {
    const digest = imageDigest();
    if (digest == 0) return 1;
    const used = sysdisk.use(LINE);
    if (!used.root or !used.state) return 2;
    // The root is the image: its files, none of the archive's.
    if (!holds("/etc/os-release", "NAME=MyOS\n") or helpers.fileSize("/README.txt") == null) return 3;
    if (!gone("/test/hello")) return 4;
    // Nothing of an earlier boot (the disk is a fresh copy).
    if (!gone("/home")) return 5;
    if (firstNames()) |code| return code;
    if (firstCopies()) |code| return code;
    if (firstDirs()) |code| return code;
    if (firstInit()) |code| return code;
    // The image's program, which reads /etc/motd: the state's.
    if ((helpers.runProgram("/bin/hello") orelse 255) != 0) return 60;
    if (!vfs.syncAll()) return 61;
    if (imageDigest() != digest) return 62;
    var text: [16]u8 = undefined;
    if (!put(DIGEST, std.fmt.bufPrint(&text, "{x:0>16}", .{digest}) catch unreachable)) return 63;
    _ = vfs.syncAll();
    return 0;
}

/// Names of the image and new ones, for the first boot.
noinline fn firstNames() ?u32 {
    // Where the image has nothing: made on the state.
    vfs.mkdir("/home") catch return 10;
    vfs.mkdir("/root") catch return 11;
    vfs.mkdir("/var") catch return 12;
    vfs.mkdir("/var/log") catch return 13;
    if (!put("/home/note", NOTE) or !put("/root/note", NOTE) or !put("/var/log/boot", "1\n")) return 14;
    if (!put("/new", "new\n")) return 15;
    // `/etc`: a file beside the image's, one of the image's replaced by
    // a rename, and one taken away and made again.
    if (!put("/etc/motd", MOTD)) return 16;
    if (!put("/etc/os-release.new", "NAME=Changed\n")) return 17;
    vfs.rename("/etc/os-release.new", "/etc/os-release") catch return 18;
    vfs.unlink("/etc/secret") catch return 19;
    if (!gone("/etc/secret") or listed("/etc", "secret") != 0) return 20;
    if (!put("/etc/secret", "mine\n")) return 21;
    if (!holds("/etc/os-release", "NAME=Changed\n") or listed("/etc", "os-release") != 1 or listed("/etc", "secret") != 1 or listed("/etc", "motd") != 1) return 22;
    // A link of the image given an owner: copied up.
    vfs.setOwner("/link-to-readme", 5, 6) catch return 23;
    const owner = vfs.ownerOf("/link-to-readme") orelse return 24;
    if (owner[0] != 5 or owner[1] != 6 or !linksTo("/link-to-readme", "README.txt")) return 25;
    // More in `/etc`, whose copy on the state the overlay knows by now
    // (it asks and changes the state by the copy's handle): files made,
    // one renamed over the other and taken away, with the names beside
    // them as they were.
    if (!put("/etc/extra", "1\n") or !put("/etc/extra.new", "2\n")) return 26;
    vfs.rename("/etc/extra.new", "/etc/extra") catch return 27;
    if (!holds("/etc/extra", "2\n") or !gone("/etc/extra.new") or listed("/etc", "extra") != 1) return 28;
    vfs.unlink("/etc/extra") catch return 29;
    if (!gone("/etc/extra") or listed("/etc", "extra") != 0) return 29;
    if (!holds("/etc/motd", MOTD) or !holds("/etc/os-release", "NAME=Changed\n") or listed("/etc", "secret") != 1) return 29;
    return null;
}

/// Where `firstCopies` writes into the image's file of 300 KiB.
const PATTERN = "/data/pattern.bin";
const WRITTEN_AT = 5000;
const WRITTEN = "COPIED";
/// The times `firstCopies` sets: 2025-01-01 00:00 UTC.
const SET_TIME: i64 = 1_735_689_600 * std.time.ns_per_s;

/// Files of the image copied to the state, for the first boot: one of
/// several pieces written in its middle, with a node open on it from
/// before (what a descriptor holds), which reads what was written, and a
/// mapping's node, which stays on the image's; one emptied as `O_TRUNC`
/// empties it; one linked to and truncated; one given a mode and an
/// owner; one given times and renamed; and times set on a directory and
/// a link of the image.
noinline fn firstCopies() ?u32 {
    const held = vfs.lookup(PATTERN) orelse return 6;
    defer vfs.release(&held);
    const mapped = vfs.nodeNow(&held);
    defer vfs.release(&mapped);
    const size = vfs.sizeOf(&held);
    // The node itself is not written: the VFS copies the file first.
    if (vfs.write(&held, 0, "x") != error.ReadOnly) return 7;
    vfs.prepareWrite(PATTERN, null, true) catch return 70;
    {
        const node = vfs.lookup(PATTERN) orelse return 71;
        defer vfs.release(&node);
        if ((vfs.write(&node, WRITTEN_AT, WRITTEN) catch return 72) != WRITTEN.len) return 72;
    }
    var buf: [WRITTEN.len]u8 = undefined;
    if (vfs.read(&held, WRITTEN_AT, &buf) != buf.len or !std.mem.eql(u8, &buf, WRITTEN) or vfs.sizeOf(&held) != size) return 73;
    if (vfs.read(&mapped, WRITTEN_AT, &buf) != buf.len or std.mem.eql(u8, &buf, WRITTEN)) return 74;
    if (!sameBut(&held, &mapped, size)) return 75;
    // Emptied as it is opened (`O_TRUNC`): copied without its data.
    vfs.prepareWrite("/README.txt", null, false) catch return 76;
    {
        const node = vfs.lookup("/README.txt") orelse return 77;
        defer vfs.release(&node);
        vfs.truncate(&node, 0) catch return 77;
        _ = vfs.write(&node, 0, "rewritten\n") catch return 77;
    }
    if (!holds("/README.txt", "rewritten\n")) return 78;
    // Linked to, then truncated by the new name: the one file.
    vfs.link(LONG, "/long.txt") catch return 79;
    vfs.prepareWrite("/long.txt", null, true) catch return 80;
    {
        const node = vfs.lookup("/long.txt") orelse return 81;
        defer vfs.release(&node);
        vfs.truncate(&node, 4) catch return 81;
    }
    if (!holds(LONG, "long") or !holds("/long.txt", "long")) return 82;
    // A mode and an owner: copied, its data and times the image's.
    vfs.setMode(UNICODE, 0o600) catch return 83;
    vfs.setOwner(UNICODE, 7, 8) catch return 83;
    var m: vfs.Meta = undefined;
    if (!vfs.metaAt(UNICODE, &m) or m.mode != 0o600 or m.uid != 7 or m.mtime != IMAGE_TIME) return 84;
    if (!holds(UNICODE, "non-ASCII names work\n")) return 85;
    // Times by path: a file's, a directory's and a link's own.
    vfs.setTimesAt("/empty.dat", SET_TIME, SET_TIME) catch return 86;
    vfs.setTimesAt("/docs", SET_TIME, SET_TIME) catch return 86;
    vfs.setTimesAt("/docs/up", SET_TIME, SET_TIME) catch return 86;
    if (!vfs.metaAt("/docs", &m) or m.mtime != SET_TIME or !vfs.metaAt("/docs/up", &m) or m.mtime != SET_TIME) return 87;
    if (!linksTo("/docs/up", "../README.txt")) return 87;
    // Renamed, into a directory only the image has: copied and renamed
    // in one, a whiteout at the old name.
    vfs.rename("/empty.dat", "/data/empty.moved") catch return 88;
    if (!gone("/empty.dat") or listed("/", "empty.dat") != 0 or !holds("/data/empty.moved", "")) return 89;
    if (!vfs.metaAt("/data/empty.moved", &m) or m.mtime != SET_TIME) return 89;
    return null;
}

const LONG = "/a file with a rather long name that goes on and on.txt";
const UNICODE = "/Ünïcödé ñame.txt";

/// Whether `a` and `b` hold the same `size` bytes but at `WRITTEN_AT`.
noinline fn sameBut(a: *const vfs.Node, b: *const vfs.Node, size: u64) bool {
    const buf = heap.allocator.alloc(u8, 2 * 4096) catch return false;
    defer heap.allocator.free(buf);
    var at: u64 = 0;
    while (at < size) : (at += 4096) {
        const n = vfs.read(a, at, buf[0..4096]);
        if (n != @min(4096, size - at) or vfs.read(b, at, buf[4096..][0..n]) != n) return false;
        for (0..n) |i| {
            const off = at + i;
            if (off >= WRITTEN_AT and off < WRITTEN_AT + WRITTEN.len) continue;
            if (buf[i] != buf[4096 + i]) return false;
        }
    }
    return true;
}

/// Directories of the image, for the first boot.
noinline fn firstDirs() ?u32 {
    // A file made where only the image has the directories: they are
    // copied to the state with the image's mode, owner and times.
    if (!put("/usr/lib/myos/note", NOTE)) return 30;
    var m: vfs.Meta = undefined;
    if (!vfs.metaAt("/usr/lib", &m) or m.mode != 0o755 or m.uid != 0 or m.mtime != IMAGE_TIME) return 31;
    if (!vfs.metaAt("/usr", &m) or m.mtime != IMAGE_TIME) return 32;
    if (listed("/usr/lib/myos", "init") != 1 or listed("/usr/lib/myos", "note") != 1) return 33;
    // A directory of the image emptied, removed and made again: empty.
    if (vfs.rmdir("/docs/guide/deep") != error.NotEmpty) return 34;
    vfs.unlink("/docs/guide/deep/nested file.md") catch return 35;
    vfs.rmdir("/docs/guide/deep") catch return 36;
    if (!gone("/docs/guide/deep") or listed("/docs/guide", "deep") != 0) return 37;
    vfs.mkdir("/docs/guide/deep") catch return 38;
    if (entries("/docs/guide/deep") != 0) return 39;
    // Not renamed; given a mode, copied up.
    if (vfs.rename("/docs", "/docs2") != error.CrossDevice or vfs.rename("/etc", "/etc2") != error.CrossDevice) return 40;
    vfs.setMode("/docs/guide", 0o700) catch return 41;
    if (vfs.modeOf("/docs/guide") != 0o700) return 42;
    return null;
}

/// Another program at `/usr/sbin/init`, over the image's (a copy of the
/// image's `init` and a byte more), made on the state: what the kernel
/// starts is its own path (`init_path`), not this one.
noinline fn firstInit() ?u32 {
    const size = helpers.fileSize(kernel_root.init_path) orelse return 50;
    if (helpers.fileSize("/usr/sbin/init") != size) return 51;
    const program = heap.allocator.alloc(u8, @intCast(size + 1)) catch return 52;
    defer heap.allocator.free(program);
    if (helpers.readFileAt(kernel_root.init_path, 0, program) != size) return 53;
    program[@intCast(size)] = 0;
    vfs.unlink("/usr/sbin/init") catch return 54;
    if (!put("/usr/sbin/init", program)) return 55;
    if (helpers.fileSize("/usr/sbin/init") != size + 1 or helpers.fileSize(kernel_root.init_path) != size) return 56;
    return null;
}

/// What `firstCopies` did, kept: the copies, whole.
noinline fn secondCopies() ?u32 {
    var buf: [WRITTEN.len]u8 = undefined;
    const size = helpers.fileSize(PATTERN) orelse return 18;
    if (size != 307200 or helpers.readFileAt(PATTERN, WRITTEN_AT, &buf) != buf.len or !std.mem.eql(u8, &buf, WRITTEN)) return 19;
    if (!holds("/README.txt", "rewritten\n")) return 20;
    if (!holds(LONG, "long") or !holds("/long.txt", "long")) return 21;
    var m: vfs.Meta = undefined;
    if (!vfs.metaAt(UNICODE, &m) or m.mode != 0o600 or m.uid != 7 or m.mtime != IMAGE_TIME or !holds(UNICODE, "non-ASCII names work\n")) return 22;
    if (!gone("/empty.dat") or !holds("/data/empty.moved", "") or !vfs.metaAt("/data/empty.moved", &m) or m.mtime != SET_TIME) return 23;
    if (!vfs.metaAt("/docs", &m) or m.mtime != SET_TIME) return 24;
    return null;
}

/// The second boot, on the disk the first left: everything as the first
/// left it, the image's `init` what the kernel's path leads to, and the
/// image still not written. Prints `MYOS_IMAGE_SECOND 0`, or the check
/// that failed.
pub fn second() void {
    say("MYOS_IMAGE_SECOND", secondChecks());
}

noinline fn secondChecks() u32 {
    const used = sysdisk.use(LINE);
    if (!used.root or !used.state) return 1;
    if (!holds("/home/note", NOTE) or !holds("/root/note", NOTE) or !holds("/new", "new\n")) return 2;
    if (!holds("/var/log/boot", "1\n")) return 3;
    if (!holds("/etc/motd", MOTD) or !holds("/etc/os-release", "NAME=Changed\n") or !holds("/etc/secret", "mine\n")) return 4;
    if (listed("/etc", "os-release") != 1 or listed("/etc", "secret") != 1) return 5;
    if (secondKept()) |code| return code;
    if ((helpers.runProgram("/bin/hello") orelse 255) != 0) return 30;
    // Taken away, the state's file does not show the image's again.
    vfs.unlink("/etc/os-release") catch return 31;
    if (!gone("/etc/os-release") or listed("/etc", "os-release") != 0) return 32;
    if (!vfs.syncAll()) return 33;
    var text: [16]u8 = undefined;
    const want = std.fmt.bufPrint(&text, "{x:0>16}", .{imageDigest()}) catch unreachable;
    if (!holds(DIGEST, want)) return 34;
    return 0;
}

/// What the first boot did to the image's names and directories, kept.
noinline fn secondKept() ?u32 {
    if (!gone("/docs/guide/deep/nested file.md") or !vfs.isDirectory("/docs/guide/deep") or entries("/docs/guide/deep") != 0) return 10;
    if (vfs.modeOf("/docs/guide") != 0o700) return 11;
    const owner = vfs.ownerOf("/link-to-readme") orelse return 12;
    if (owner[0] != 5 or !linksTo("/link-to-readme", "README.txt")) return 13;
    if (secondCopies()) |code| return code;
    var m: vfs.Meta = undefined;
    if (!holds("/usr/lib/myos/note", NOTE) or !vfs.metaAt("/usr/lib", &m) or m.mtime != IMAGE_TIME) return 14;
    // Another program at /usr/sbin/init; the kernel's path leads to the
    // image's `init`, which runs (it is the image's `hello`).
    const size = helpers.fileSize(kernel_root.init_path) orelse return 15;
    if (helpers.fileSize("/usr/sbin/init") != size + 1) return 16;
    if ((helpers.runProgram(kernel_root.init_path) orelse 255) != 0) return 17;
    return null;
}
