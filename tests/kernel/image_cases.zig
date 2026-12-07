//! The system's image and state (`fs/sysdisk.zig`, `fs/subtree.zig`): a
//! case of the suite for one filesystem's directory laid over another's,
//! and the "image" scenario, which boots twice on one disk with the
//! disk's EROFS partition as the root and its myfs partition as the
//! state.

const std = @import("std");
const helpers = @import("helpers.zig");
const kernel_root = @import("root");
const vfs = kernel_root.kernel.vfs;
const disks = kernel_root.kernel.block.disks;
const subtree = kernel_root.kernel.fs.subtree;
const sysdisk = kernel_root.kernel.fs.sysdisk;
const serial = kernel_root.drivers.serial;
const heap = kernel_root.kernel.heap;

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

const MOTD = "Welcome to MyOS!\n";

/// A directory of `/tmp` laid over the root's `/etc`, at `/mnt`. For
/// `onThread`: 0, or the check that failed.
pub fn overlay() u32 {
    const upper = vfs.fsMountedAt("/tmp") orelse return 1;
    const lower = vfs.rootFs() orelse return 2;
    var fs: vfs.Fs = undefined;
    if (!subtree.make(&upper, "/over-state", &lower, "/etc", &fs)) return 3;
    vfs.mount("/mnt", fs) catch return 4;
    const failed = overlayChecks();
    subtree.loosen(fs);
    _ = vfs.unmount("/mnt") catch return 60;
    subtree.destroy(fs);
    vfs.rmdir("/tmp/over-state") catch return 61;
    return failed;
}

noinline fn overlayChecks() u32 {
    // The image's files are there, and its directory is one.
    if (!holds("/mnt/motd", MOTD)) return 10;
    if (!vfs.isDirectory("/mnt") or vfs.isDirectory("/mnt/motd")) return 11;
    if (listed("/mnt", "motd") != 1 or listed("/mnt", "passwd") != 1) return 12;
    // They are not to be written, removed or made again.
    {
        const node = vfs.lookup("/mnt/motd") orelse return 13;
        defer vfs.release(&node);
        if (vfs.write(&node, 0, "x") != error.ReadOnly) return 14;
    }
    if (vfs.unlink("/mnt/motd") != error.ReadOnly) return 15;
    if (vfs.create("/mnt/motd")) |n| {
        vfs.release(&n);
        return 16;
    } else |e| if (e != error.Exists) return 17;
    if (vfs.mkdir("/mnt/motd") != error.Exists) return 18;
    if (vfs.unlink("/mnt/nothing") != error.NotFound) return 19;
    // What is made is made above, and is there with the image's.
    if (!put("/mnt/hostname", "myos\n")) return 20;
    if (!holds("/mnt/hostname", "myos\n") or !holds("/tmp/over-state/hostname", "myos\n")) return 21;
    if (vfs.lookup("/etc/hostname")) |n| {
        vfs.release(&n);
        return 22;
    }
    if (listed("/mnt", "hostname") != 1 or listed("/mnt", "motd") != 1) return 23;
    vfs.mkdir("/mnt/conf.d") catch return 24;
    if (!put("/mnt/conf.d/a", "a") or !vfs.isDirectory("/mnt/conf.d") or listed("/mnt/conf.d", "a") != 1) return 25;
    // A new file renamed over an image's name takes its place: one name
    // in the listing; removed, the image's shows again.
    if (!put("/mnt/motd.new", "changed\n")) return 30;
    vfs.rename("/mnt/motd.new", "/mnt/motd") catch return 31;
    if (!holds("/mnt/motd", "changed\n") or listed("/mnt", "motd") != 1 or listed("/mnt", "motd.new") != 0) return 32;
    if (!holds("/etc/motd", MOTD)) return 33;
    vfs.unlink("/mnt/motd") catch return 34;
    if (!holds("/mnt/motd", MOTD) or listed("/mnt", "motd") != 1) return 35;
    // An image's name cannot be renamed away.
    if (vfs.rename("/mnt/passwd", "/mnt/passwd.old") != error.ReadOnly) return 36;
    // Put back as it was.
    vfs.unlink("/mnt/conf.d/a") catch return 40;
    vfs.rmdir("/mnt/conf.d") catch return 41;
    vfs.unlink("/mnt/hostname") catch return 42;
    if (listed("/mnt", "hostname") != 0 or listed("/mnt", "conf.d") != 0) return 43;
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
    return 0;
}

// ---------------------------------------------------------------------
// The "image" scenario

const LINE = "root=LABEL=three state=LABEL=four";
const NOTE = "kept across a boot\n";

fn say(comptime what: []const u8, code: u32) void {
    var line: [64]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&line, what ++ " {d}\n", .{code}) catch unreachable);
}

/// The first boot: the image as the root and the state over it; the
/// image's program runs, and reads a file the state holds; files are
/// written to the state's directories. Prints `MYOS_IMAGE_FIRST 0`, or
/// the check that failed.
pub fn first() void {
    say("MYOS_IMAGE_FIRST", firstChecks());
}

noinline fn firstChecks() u32 {
    const used = sysdisk.use(LINE);
    if (!used.root or !used.state) return 1;
    // The root is the image: its files, none of the archive's.
    if (!holds("/etc/os-release", "NAME=MyOS\n") or helpers.fileSize("/README.txt") == null) return 2;
    if (vfs.lookup("/test/hello")) |n| {
        vfs.release(&n);
        return 3;
    }
    // It is not written; the state's places are.
    if (vfs.create("/new")) |n| {
        vfs.release(&n);
        return 4;
    } else |_| {}
    // Nothing of an earlier boot (the disk is a fresh copy).
    if (vfs.lookup("/home/note")) |n| {
        vfs.release(&n);
        return 5;
    }
    if (!put("/home/note", NOTE) or !put("/root/note", NOTE)) return 6;
    vfs.mkdir("/var/log") catch return 7;
    if (!put("/var/log/boot", "1\n")) return 8;
    // `/etc`: the image's file is there, a new one beside it, and one
    // of the image's replaced by a rename.
    if (!put("/etc/motd", MOTD)) return 9;
    if (!put("/etc/os-release.new", "NAME=Changed\n")) return 10;
    vfs.rename("/etc/os-release.new", "/etc/os-release") catch return 11;
    if (!holds("/etc/os-release", "NAME=Changed\n") or listed("/etc", "os-release") != 1 or listed("/etc", "secret") != 1 or listed("/etc", "motd") != 1) return 12;
    // The image's program, which reads /etc/motd: the state's.
    if ((helpers.runProgram("/bin/hello") orelse 255) != 0) return 13;
    _ = vfs.syncAll();
    return 0;
}

/// The second boot, on the disk the first left: what it wrote is there.
/// Prints `MYOS_IMAGE_SECOND 0`, or the check that failed.
pub fn second() void {
    say("MYOS_IMAGE_SECOND", secondChecks());
}

noinline fn secondChecks() u32 {
    const used = sysdisk.use(LINE);
    if (!used.root or !used.state) return 1;
    if (!holds("/home/note", NOTE) or !holds("/root/note", NOTE)) return 2;
    if (!holds("/var/log/boot", "1\n")) return 3;
    if (!holds("/etc/motd", MOTD) or !holds("/etc/os-release", "NAME=Changed\n")) return 4;
    if (listed("/etc", "os-release") != 1 or listed("/etc", "secret") != 1) return 5;
    if ((helpers.runProgram("/bin/hello") orelse 255) != 0) return 6;
    // Removed from the state, the image's own shows again.
    vfs.unlink("/etc/os-release") catch return 7;
    if (!holds("/etc/os-release", "NAME=MyOS\n")) return 8;
    _ = vfs.syncAll();
    return 0;
}

// ---------------------------------------------------------------------
// The "shell" scenario's decoy `init`

/// What `decoyInit` lays over the image's `/usr/sbin`: for as long as
/// the scenario runs, so here rather than on a stack.
var decoy_upper: vfs.Fs = undefined;
var decoy_lower: vfs.Fs = undefined;
var decoy_fs: vfs.Fs = undefined;

/// Another program at `/usr/sbin/init`, and so at `/sbin/init` (`/sbin`
/// is `usr/sbin`), hiding the image's link to MyOS's `init`: a copy of
/// `/usr/bin/false`, in a directory of `/tmp` laid over the image's
/// `/usr/sbin`, as the state laid over the whole tree will hide the
/// image's names (`fs/subtree.zig`). Started, it would end at once with
/// status 1 and no shell; the kernel starts `init_path` instead. For the
/// "shell" scenario, before it starts `init`: 0, or the check that
/// failed.
pub fn decoyInit() u32 {
    // The image as it is built: /sbin/init is MyOS's `init`, by a link.
    const init_size = helpers.fileSize(kernel_root.init_path) orelse return 1;
    if (helpers.fileSize("/sbin/init") != init_size or helpers.fileSize("/usr/sbin/init") != init_size) return 2;
    // The decoy, made where it is to be seen from.
    const size = helpers.fileSize("/usr/bin/false") orelse return 3;
    if (size == init_size) return 4; // (the checks below could not tell them apart)
    const program = heap.allocator.alloc(u8, size) catch return 5;
    defer heap.allocator.free(program);
    if (helpers.readFileAt("/usr/bin/false", 0, program) != size) return 6;
    vfs.mkdir("/tmp/init-decoy") catch return 7;
    if (!put("/tmp/init-decoy/init", program)) return 8;
    vfs.setMode("/tmp/init-decoy/init", 0o755) catch return 9;
    // Laid over the image's /usr/sbin.
    decoy_upper = vfs.fsMountedAt("/tmp") orelse return 10;
    decoy_lower = vfs.rootFs() orelse return 11;
    if (!subtree.make(&decoy_upper, "/init-decoy", &decoy_lower, "/usr/sbin", &decoy_fs)) return 12;
    vfs.mount("/usr/sbin", decoy_fs) catch return 13;
    // Both names lead to the decoy; MyOS's `init` is where it was.
    if (helpers.fileSize("/usr/sbin/init") != size or helpers.fileSize("/sbin/init") != size) return 14;
    if (helpers.fileSize(kernel_root.init_path) != init_size) return 15;
    return 0;
}
