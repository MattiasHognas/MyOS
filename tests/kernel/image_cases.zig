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
const overlay = kernel_root.kernel.fs.overlay;
const sysdisk = kernel_root.kernel.fs.sysdisk;
const serial = kernel_root.drivers.serial;
const heap = kernel_root.kernel.heap;
const Mutex = kernel_root.kernel.sync.mutex.Mutex;

/// The file at `path`, made if it is not there, holding `text` from its
/// start.
fn put(path: []const u8, text: []const u8) bool {
    const node = vfs.lookup(path) orelse (vfs.create(path) catch return false);
    defer vfs.release(&node);
    return (vfs.write(&node, 0, text) catch return false) == text.len;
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

/// Whether the link at `path` points to `target`.
fn linksTo(path: []const u8, target: []const u8) bool {
    var buf: [64]u8 = undefined;
    const n = vfs.readLink(path, &buf) orelse return false;
    return std.mem.eql(u8, buf[0..n], target);
}

const MOTD = "Welcome to MyOS!\n";

// ---------------------------------------------------------------------
// An overlay in the suite

/// What the case's overlay is made of, and its lock: for as long as it
/// is mounted, so not on a stack.
var top_fs: vfs.Fs = undefined;
var lower_fs: vfs.Fs = undefined;
var case_fs: vfs.Fs = undefined;
var case_lock: Mutex = .{};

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

/// The case's overlay made and mounted at /mnt. (Its own frame, and the
/// next's: a `vfs.Fs` is not small.)
noinline fn caseMount() bool {
    top_fs = vfs.fsMountedAt("/media") orelse return false;
    lower_fs = vfs.rootFs() orelse return false;
    if (!overlay.make(heap.allocator, &.{ &top_fs, &lower_fs }, sysdisk.mutexLock(&case_lock), &case_fs)) return false;
    vfs.mount("/mnt", case_fs) catch {
        overlay.destroy(case_fs);
        return false;
    };
    return true;
}

noinline fn caseUnmount() bool {
    overlay.loosen(case_fs);
    _ = vfs.unmount("/mnt") catch return false;
    overlay.destroy(case_fs);
    return true;
}

noinline fn overlayChecks() u32 {
    if (overlayNames()) |code| return code;
    if (overlayDirs()) |code| return code;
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
    // A file of it is not written (its data is not copied up yet).
    {
        const node = vfs.lookup("/mnt/etc/motd") orelse return 13;
        defer vfs.release(&node);
        if (vfs.write(&node, 0, "x") != error.ReadOnly) return 14;
    }
    if (vfs.setMode("/mnt/etc/motd", 0o600) != error.ReadOnly) return 15;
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
    return null;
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
    return 0;
}

// ---------------------------------------------------------------------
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
    // A file of the image is not written (its data is not copied up yet).
    {
        const node = vfs.lookup("/empty.dat") orelse return 6;
        defer vfs.release(&node);
        if (vfs.write(&node, 0, "x") != error.ReadOnly) return 7;
    }
    if (firstNames()) |code| return code;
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
    return null;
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
    var m: vfs.Meta = undefined;
    if (!holds("/usr/lib/myos/note", NOTE) or !vfs.metaAt("/usr/lib", &m) or m.mtime != IMAGE_TIME) return 14;
    // Another program at /usr/sbin/init; the kernel's path leads to the
    // image's `init`, which runs (it is the image's `hello`).
    const size = helpers.fileSize(kernel_root.init_path) orelse return 15;
    if (helpers.fileSize("/usr/sbin/init") != size + 1) return 16;
    if ((helpers.runProgram(kernel_root.init_path) orelse 255) != 0) return 17;
    return null;
}
