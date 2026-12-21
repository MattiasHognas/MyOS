//! `/test/procmount`: `/proc` and `/sys` as filesystems mounted like any
//! other. Each is a mount of its own type in `/proc/mounts`, with Linux's
//! device and `statfs` magic; `/proc/self` is a link to the caller's
//! directory; `/proc`, a process's directory (another's with the same
//! names) and its `fd` are listed;
//! `/sys/block` lists the disks, each with its size and model;
//! `/proc` and `/sys` mounted a second time in `/tmp` say the same;
//! a tree entered with `chroot`, with `/proc`, `/sys`, `/dev` and
//! `/dev/pts` mounted in it beside the boot's own,
//! opens `/dev/null` and reads `/proc/self/maps`; `/proc/self/exe` opens
//! and runs the program from inside a view that hides its path.
//!
//! Its names are its process's, and are removed again. Exits with 0, or
//! with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const O = abi.O;
const S = abi.S;

const PROC_MAGIC = 0x9fa0;
const SYSFS_MAGIC = 0x62656572;
const CGROUP2_MAGIC = 0x63677270;

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

fn stat(path: [*:0]const u8) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0) == 0) st else null;
}

fn lstat(path: [*:0]const u8) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall(Sys.lstat, @intFromPtr(path), @intFromPtr(&st), 0) == 0) st else null;
}

fn magic(path: [*:0]const u8) i64 {
    var fs: abi.StatFs = undefined;
    if (lib.syscall(Sys.statfs, @intFromPtr(path), @intFromPtr(&fs), 0) != 0) return -1;
    return fs.type;
}

fn mount(source: [*:0]const u8, target: [*:0]const u8, kind: [*:0]const u8) u64 {
    return lib.syscall6(Sys.mount, @intFromPtr(source), @intFromPtr(target), @intFromPtr(kind), 0, 0, 0);
}

fn umount(target: [*:0]const u8) u64 {
    return lib.syscall(Sys.umount2, @intFromPtr(target), 0, 0);
}

fn mkdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.mkdir, @intFromPtr(path), 0o755, 0);
}

fn rmdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.rmdir, @intFromPtr(path), 0, 0);
}

fn readlink(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const n = lib.syscall(Sys.readlink, @intFromPtr(path), @intFromPtr(buf.ptr), buf.len);
    return if (lib.isError(n)) null else buf[0..n];
}

var text: [16384]u8 = undefined;

fn slurp(path: [*:0]const u8) []const u8 {
    const fd = lib.open(path);
    if (lib.isError(fd)) return "";
    var len: usize = 0;
    while (len < text.len) {
        const n = lib.read(fd, text[len..]);
        if (lib.isError(n) or n == 0) break;
        len += n;
    }
    _ = lib.close(fd);
    return text[0..len];
}

var dents: [4096]u8 align(8) = undefined;
var list_buf: [4096]u8 = undefined;

/// The names `dir` lists, each followed by its `d_type` as a letter
/// (`d`, `f`, `l`), separated by spaces; "" if it cannot be listed.
fn listing(dir: [*:0]const u8) []const u8 {
    const fd = lib.syscall(Sys.open, @intFromPtr(dir), O.RDONLY | O.DIRECTORY, 0);
    if (lib.isError(fd)) return "";
    defer _ = lib.close(fd);
    var len: usize = 0;
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), dents.len);
        if (lib.isError(n)) return "";
        if (n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(dents[at + 19 .. at + reclen], 0);
            const t: u8 = switch (dents[at + 18]) {
                abi.DT.DIR => 'd',
                abi.DT.REG => 'f',
                abi.DT.LNK => 'l',
                else => '?',
            };
            if (len + name.len + 3 > list_buf.len) return list_buf[0..len];
            if (len != 0) {
                list_buf[len] = ' ';
                len += 1;
            }
            @memcpy(list_buf[len..][0..name.len], name);
            len += name.len;
            list_buf[len] = t;
            len += 1;
            at += reclen;
        }
    }
    return list_buf[0..len];
}

/// Whether `list` (as `listing` gives it) has the entry `entry` ("namet").
fn has(list: []const u8, entry: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |e| if (std.mem.eql(u8, e, entry)) return true;
    return false;
}

/// The line of `/proc/mounts` for the mount point `at`, "" if none.
fn mountLine(at: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, slurp("/proc/mounts"), '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next() orelse continue;
        if (std.mem.eql(u8, fields.next() orelse continue, at)) return line;
    }
    return "";
}

var names: [6][80:0]u8 = undefined;

/// A path of this process's: `/tmp/procmount-<pid><rest>`.
fn own(slot: usize, rest: []const u8) [*:0]const u8 {
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    return (std.fmt.bufPrintSentinel(&names[slot], "/tmp/procmount-{d}{s}", .{ pid, rest }, 0) catch unreachable).ptr;
}

fn waitFor(child: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

pub fn main() noreturn {
    const args = lib.argv();
    // Run again through `/proc/self/exe` (below): it ran.
    if (args.len > 1 and std.mem.eql(u8, std.mem.span(args[1]), "again")) lib.exit(0);
    var buf: [256]u8 = undefined;
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);

    // Mounted at boot, each its own filesystem, as Linux's.
    expect(std.mem.startsWith(u8, mountLine("/proc"), "proc /proc proc rw"), 1);
    expect(std.mem.startsWith(u8, mountLine("/sys"), "sysfs /sys sysfs ro"), 2);
    expect(std.mem.startsWith(u8, mountLine("/sys/fs/cgroup"), "cgroup2 /sys/fs/cgroup cgroup2 ro"), 3);
    expect(magic("/proc") == PROC_MAGIC and magic("/proc/self/status") == PROC_MAGIC, 4);
    expect(magic("/sys") == SYSFS_MAGIC and magic("/sys/devices/system/cpu") == SYSFS_MAGIC, 5);
    expect(magic("/sys/fs/cgroup") == CGROUP2_MAGIC and magic("/sys/fs/cgroup/memory.max") == CGROUP2_MAGIC, 6);
    const proc_st = stat("/proc") orelse lib.exit(7);
    const sys_st = stat("/sys") orelse lib.exit(7);
    const cg_st = stat("/sys/fs/cgroup") orelse lib.exit(7);
    expect(proc_st.dev == 20 and sys_st.dev == 21 and cg_st.dev == 22, 7);
    expect(proc_st.mode & S.IFMT == S.IFDIR and proc_st.mode & 0o777 == 0o555, 8);
    // `fstatfs` of an open text: its filesystem's magic.
    const cpu_fd = lib.open("/sys/devices/system/cpu/online");
    var sfs: abi.StatFs = undefined;
    expect(!lib.isError(cpu_fd) and lib.syscall(Sys.fstatfs, cpu_fd, @intFromPtr(&sfs), 0) == 0 and sfs.type == SYSFS_MAGIC, 9);
    var fst: abi.Stat = undefined;
    expect(lib.syscall(Sys.fstat, cpu_fd, @intFromPtr(&fst), 0) == 0 and fst.dev == 21, 9);
    expect(fst.ino == (stat("/sys/devices/system/cpu/online") orelse lib.exit(9)).ino, 9);
    _ = lib.close(cpu_fd);
    // Three files of one text, three files.
    expect((stat("/sys/devices/system/cpu/online") orelse lib.exit(10)).ino != (stat("/sys/devices/system/cpu/possible") orelse lib.exit(10)).ino, 10);

    // `/proc/self`: a link to the caller's directory, by its ID.
    const self_link = lstat("/proc/self") orelse lib.exit(20);
    expect(self_link.mode & S.IFMT == S.IFLNK and self_link.dev == 20, 20);
    var id_buf: [24]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buf, "{d}", .{pid}) catch unreachable;
    expect(std.mem.eql(u8, readlink("/proc/self", &buf) orelse "", id), 21);
    const self_dir = stat("/proc/self") orelse lib.exit(22);
    var own_buf: [40:0]u8 = undefined;
    const own_dir = std.fmt.bufPrintSentinel(&own_buf, "/proc/{d}", .{pid}, 0) catch unreachable;
    expect(self_dir.ino == (stat(own_dir.ptr) orelse lib.exit(22)).ino, 22);
    // `exe`: a link to `lstat` and a listing; the program to `stat`.
    expect((lstat("/proc/self/exe") orelse lib.exit(23)).mode & S.IFMT == S.IFLNK, 23);
    expect((stat("/proc/self/exe") orelse lib.exit(23)).mode & S.IFMT == S.IFREG, 23);
    // Nothing can be made in it.
    expect(lib.isError(mkdir("/proc/procmount")) and stat("/proc/procmount") == null, 24);

    // What is listed.
    const root_list = listing("/proc");
    expect(has(root_list, "selfl") and has(root_list, "meminfof") and has(root_list, "sysd") and has(root_list, "netd"), 30);
    var pid_entry: [32]u8 = undefined;
    expect(has(root_list, std.fmt.bufPrint(&pid_entry, "{d}d", .{pid}) catch unreachable), 31);
    const self_list = listing("/proc/self/");
    expect(has(self_list, "statusf") and has(self_list, "taskd") and has(self_list, "exel") and has(self_list, "mapsf") and has(self_list, "fdd"), 32);
    // Another process's: the same names (read only by who may trace it).
    var hold: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe, @intFromPtr(&hold), 0, 0) == 0, 33);
    const other = lib.syscall(Sys.fork, 0, 0, 0);
    if (other == 0) {
        _ = lib.close(@intCast(hold[1]));
        var b: [1]u8 = undefined;
        _ = lib.read(@intCast(hold[0]), &b); // until the end is closed
        lib.exit(0);
    }
    _ = lib.close(@intCast(hold[0]));
    var other_dir: [32:0]u8 = @splat(0);
    _ = std.fmt.bufPrint(other_dir[0..31], "/proc/{d}", .{other}) catch unreachable;
    const other_list = listing(&other_dir);
    _ = lib.close(@intCast(hold[1]));
    _ = lib.syscall6(Sys.wait4, other, 0, 0, 0, 0, 0);
    expect(has(other_list, "mapsf") and has(other_list, "environf") and has(other_list, "exel") and has(other_list, "fdd") and has(other_list, "cwdl") and has(other_list, "rootl"), 33);
    // `fd`: a link for each descriptor open, here a directory's, by its path.
    const dir_fd = lib.syscall(Sys.open, @intFromPtr("/tmp"), O.RDONLY | O.DIRECTORY, 0);
    expect(!lib.isError(dir_fd), 34);
    var fd_name: [16]u8 = undefined;
    const fd_list = listing("/proc/self/fd");
    expect(has(fd_list, std.fmt.bufPrint(&fd_name, "{d}l", .{dir_fd}) catch unreachable), 34);
    var fd_path: [48:0]u8 = undefined;
    const fd_link = std.fmt.bufPrintSentinel(&fd_path, "/proc/self/fd/{d}", .{dir_fd}, 0) catch unreachable;
    expect(std.mem.eql(u8, readlink(fd_link.ptr, &buf) orelse "", "/tmp"), 35);
    _ = lib.close(dir_fd);
    expect(readlink(fd_link.ptr, &buf) == null, 36); // closed: gone
    expect(has(listing("/proc/sys/kernel"), "ostypef") and has(listing("/proc/net"), "devf"), 37);
    expect(has(listing("/sys"), "devicesd") and has(listing("/sys/fs"), "cgroupd"), 38);
    const cg_list = listing("/sys/fs/cgroup");
    expect(has(cg_list, "memory.maxf") and has(cg_list, "cpu.maxf"), 39);
    // `/sys/block`: the disks, which are not of the fixed tree, and no
    // partitions; a disk's size in blocks of 512 bytes, as its device
    // says it (`BLKGETSIZE64`), and its model.
    const disks = listing("/sys/block");
    expect(has(disks, "nvme0n1d") and !has(disks, "nvme0n1p1d") and !has(disks, "sized"), 60);
    const disk_list = listing("/sys/block/nvme0n1");
    expect(has(disk_list, "sizef") and has(disk_list, "deviced") and !has(disk_list, "modelf"), 61);
    expect(has(listing("/sys/block/nvme0n1/device"), "modelf") and !has(listing("/sys/block/nvme0n1/device"), "sizef"), 62);
    const sectors = std.fmt.parseInt(u64, std.mem.trimEnd(u8, slurp("/sys/block/nvme0n1/size"), "\n"), 10) catch 0;
    const disk_fd = lib.open("/dev/nvme0n1");
    var disk_bytes: u64 = 0;
    expect(!lib.isError(disk_fd) and lib.syscall(Sys.ioctl, disk_fd, 0x8008_1272, @intFromPtr(&disk_bytes)) == 0, 63);
    _ = lib.close(disk_fd);
    expect(sectors != 0 and sectors == disk_bytes / 512, 63);
    const model = slurp("/sys/block/nvme0n1/device/model");
    expect(model.len > 1 and model[model.len - 1] == '\n', 64);
    expect(magic("/sys/block/nvme0n1/size") == SYSFS_MAGIC and (stat("/sys/block/nvme0n1") orelse lib.exit(65)).mode & S.IFMT == S.IFDIR, 65);
    expect(stat("/sys/block/nvme0n1p1") == null and stat("/sys/block/none") == null and stat("/sys/block/nvme0n1/model") == null and stat("/sys/block/nvme0n1/device/size") == null, 66);

    // Mounted again, in `/tmp`: the same filesystems.
    const top = own(0, "");
    expect(mkdir(top) == 0, 40);
    const again_proc = own(1, "/proc");
    const again_sys = own(2, "/sys");
    expect(mkdir(again_proc) == 0 and mkdir(again_sys) == 0, 40);
    expect(mount("proc", again_proc, "proc") == 0, 41);
    expect(mount("sysfs", again_sys, "sysfs") == 0, 42);
    expect(std.mem.indexOf(u8, slurp("/proc/mounts"), std.mem.span(again_proc)) != null, 43);
    var p_buf: [120:0]u8 = undefined;
    const maps_again = std.fmt.bufPrintSentinel(&p_buf, "{s}/self/maps", .{std.mem.span(again_proc)}, 0) catch unreachable;
    expect(slurp(maps_again.ptr).len > 0, 44);
    expect((stat(maps_again.ptr) orelse lib.exit(45)).dev == 20 and magic(maps_again.ptr) == PROC_MAGIC, 45);
    var s_buf: [120:0]u8 = undefined;
    const online_again = std.fmt.bufPrintSentinel(&s_buf, "{s}/devices/system/cpu/online", .{std.mem.span(again_sys)}, 0) catch unreachable;
    expect(std.mem.eql(u8, slurp(online_again.ptr), slurp("/sys/devices/system/cpu/online")), 46);
    expect(magic(online_again.ptr) == SYSFS_MAGIC, 46);
    const block_again = std.fmt.bufPrintSentinel(&s_buf, "{s}/block", .{std.mem.span(again_sys)}, 0) catch unreachable;
    expect(has(listing(block_again.ptr), "nvme0n1d"), 67);
    expect(umount(again_sys) == 0 and umount(again_proc) == 0, 47);
    expect(stat(maps_again.ptr) == null, 48);

    // A tree entered with `chroot`, with what a Debian tree's `dpkg`
    // wants mounted in it (`/proc`, `/sys`, `/dev`, `/dev/pts`) while the
    // boot's own mounts are there: four more than the boot's in the table.
    const dev_in = own(4, "/dev");
    const pts_in = own(5, "/dev/pts");
    expect(mkdir(dev_in) == 0, 50);
    const boot_mounts = std.mem.count(u8, slurp("/proc/mounts"), "\n");
    expect(mount("proc", again_proc, "proc") == 0 and mount("devtmpfs", dev_in, "devtmpfs") == 0, 51);
    expect(mount("sysfs", again_sys, "sysfs") == 0 and mount("devpts", pts_in, "devpts") == 0, 51);
    const with_tree = slurp("/proc/mounts");
    expect(std.mem.count(u8, with_tree, "\n") == boot_mounts + 4, 55);
    for ([_][*:0]const u8{ again_proc, again_sys, dev_in, pts_in }) |point| {
        expect(std.mem.indexOf(u8, with_tree, std.mem.span(point)) != null, 55);
    }
    inline for (.{ " /proc proc ", " /sys sysfs ", " /dev devtmpfs ", " /dev/pts devpts ", " /tmp " }) |line| {
        expect(std.mem.indexOf(u8, with_tree, line) != null, 56);
    }
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        if (lib.syscall(Sys.chroot, @intFromPtr(top), 0, 0) != 0) lib.exit(1);
        const null_fd = lib.syscall(Sys.open, @intFromPtr("/dev/null"), O.RDWR, 0);
        if (lib.isError(null_fd)) lib.exit(2);
        if (slurp("/proc/self/maps").len == 0) lib.exit(3);
        if (std.mem.indexOf(u8, slurp("/proc/self/status"), "Name:") == null) lib.exit(4);
        if (magic("/proc") != PROC_MAGIC) lib.exit(5);
        if (magic("/sys") != SYSFS_MAGIC or slurp("/sys/devices/system/cpu/online").len == 0) lib.exit(6);
        const pts = stat("/dev/pts") orelse lib.exit(7);
        const dev = stat("/dev") orelse lib.exit(7);
        if (pts.mode & S.IFMT != S.IFDIR or pts.dev == dev.dev) lib.exit(7); // a mount of its own
        if (lib.isError(lib.syscall(Sys.open, @intFromPtr("/dev/ptmx"), O.RDWR, 0))) lib.exit(8);
        lib.exit(0);
    }
    expect(waitFor(child) == 0, 52);
    // The boot's are as they were, beside the tree's.
    expect(slurp("/proc/self/maps").len > 0 and stat("/dev/pts") != null and magic("/sys") == SYSFS_MAGIC, 57);
    // A mount with another mounted in it stays.
    expect(umount(dev_in) == lib.err(.BUSY), 58);
    expect(umount(again_sys) == 0 and umount(pts_in) == 0, 53);
    expect(umount(dev_in) == 0 and umount(again_proc) == 0, 53);
    expect(std.mem.count(u8, slurp("/proc/mounts"), "\n") == boot_mounts, 59);
    expect(rmdir(dev_in) == 0 and rmdir(again_proc) == 0 and rmdir(again_sys) == 0 and rmdir(top) == 0, 54);

    // `/proc/self/exe` from a view that hides the program's path:
    // opened, `stat`ed and run as the program itself.
    const viewer = lib.syscall(Sys.fork, 0, 0, 0);
    if (viewer == 0) {
        const paths = [_][*:0]const u8{ "/proc", "/tmp" };
        if (lib.syscall(Sys.myos_view, @intFromPtr(&paths), paths.len, 0) != 0) lib.exit(1);
        if (stat("/test/procmount") != null) lib.exit(2);
        // (A view that does not move shows paths as they are: the text is
        // the program's path, as it was before `/proc` was a mount.)
        if (!std.mem.eql(u8, readlink("/proc/self/exe", &buf) orelse "", "/test/procmount")) lib.exit(3);
        const exe = lib.open("/proc/self/exe");
        var head: [4]u8 = undefined;
        if (lib.isError(exe) or lib.read(exe, &head) != 4 or !std.mem.eql(u8, &head, "\x7fELF")) lib.exit(4);
        _ = lib.close(exe);
        if ((stat("/proc/self/exe") orelse lib.exit(5)).mode & S.IFMT != S.IFREG) lib.exit(5);
        const argv = [_]?[*:0]const u8{ "procmount", "again", null };
        const envp = [_]?[*:0]const u8{null};
        _ = lib.syscall(Sys.execve, @intFromPtr("/proc/self/exe"), @intFromPtr(&argv), @intFromPtr(&envp));
        lib.exit(6);
    }
    const viewed = waitFor(viewer);
    expect(viewed == 0, 60 + @as(u64, @intCast((viewed >> 8) & 0xff)));
    lib.exit(0);
}
