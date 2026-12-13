//! `/test/devnodes`: devices as nodes of the tree. `/dev` is a filesystem
//! of device nodes (Linux's devtmpfs): what `stat` says of the standard
//! nodes (type, number, mode); a node opens the device of its number,
//! whatever its name and wherever it is (made with `mknod` in `/tmp`,
//! renamed, through a link); nodes removed and made again in `/dev`,
//! with their modes and owners changed; a node of a number no device has
//! (`ENXIO`); who may make a node (`EPERM` for another user), and where
//! (`EPERM` in `/dev/pts`); `/dev` mounted a second time; a disk opened
//! for writing through a node made outside `/dev`, refused while a
//! partition of it or that partition is mounted (`EBUSY`; another
//! partition may be), and to another user (`EACCES`); and a partition
//! not mounted while it or its disk is open for writing (`EBUSY`), until
//! the last descriptor of that is closed.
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

const CWD: u64 = @bitCast(@as(i64, abi.AT_FDCWD));

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

fn makedev(major: u32, minor: u32) u32 {
    return (minor & 0xff) | ((major & 0xfff) << 8) | ((minor & ~@as(u32, 0xff)) << 12);
}

fn stat(path: [*:0]const u8) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0) == 0) st else null;
}

fn lstat(path: [*:0]const u8) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall(Sys.lstat, @intFromPtr(path), @intFromPtr(&st), 0) == 0) st else null;
}

fn mknod(path: [*:0]const u8, mode: u64, dev: u64) u64 {
    return lib.syscall6(Sys.mknodat, CWD, @intFromPtr(path), mode, dev, 0, 0);
}

fn open(path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall(Sys.open, @intFromPtr(path), flags, 0);
}

fn write(fd: u64, data: []const u8) u64 {
    return lib.syscall(Sys.write, fd, @intFromPtr(data.ptr), data.len);
}

fn call2(nr: u64, a: [*:0]const u8, b: [*:0]const u8) u64 {
    return lib.syscall(nr, @intFromPtr(a), @intFromPtr(b), 0);
}

/// Whether `path` is the character device `major`, `minor` of mode `mode`.
fn isChar(path: [*:0]const u8, major: u32, minor: u32, mode: u32) bool {
    const st = stat(path) orelse return false;
    return st.mode == S.IFCHR | mode and st.rdev == makedev(major, minor) and st.uid == 0 and st.gid == 0;
}

/// Whether the descriptor `fd` reads as `/dev/null` does: nothing.
fn readsNothing(fd: u64) bool {
    var b: [8]u8 = undefined;
    return lib.read(fd, &b) == 0;
}

/// The `d_type` the directory `dir` gives `name`, or 255 if not listed.
fn listedType(dir: [*:0]const u8, name: []const u8) u8 {
    const fd = open(dir, O.RDONLY | O.DIRECTORY);
    if (lib.isError(fd)) return 255;
    defer _ = lib.close(fd);
    var dents: [4096]u8 align(8) = undefined;
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), dents.len);
        if (lib.isError(n) or n == 0) return 255;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            if (std.mem.eql(u8, std.mem.sliceTo(dents[at + 19 .. at + reclen], 0), name)) return dents[at + 18];
            at += reclen;
        }
    }
}

var names: [9][64:0]u8 = undefined;

/// A name of this process's under `dir`: `<dir>/devnodes-<pid>-<what>`.
fn own(slot: usize, dir: []const u8, what: []const u8) [*:0]const u8 {
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    return (std.fmt.bufPrintSentinel(&names[slot], "{s}/devnodes-{d}-{s}", .{ dir, pid, what }, 0) catch unreachable).ptr;
}

pub fn main() noreturn {
    // The standard nodes, as Linux's devtmpfs makes them.
    expect(isChar("/dev/null", 1, 3, 0o666) and isChar("/dev/zero", 1, 5, 0o666) and isChar("/dev/full", 1, 7, 0o666), 1);
    expect(isChar("/dev/random", 1, 8, 0o666) and isChar("/dev/urandom", 1, 9, 0o666), 2);
    expect(isChar("/dev/tty", 5, 0, 0o666) and isChar("/dev/console", 5, 1, 0o600) and isChar("/dev/ptmx", 5, 2, 0o666), 3);
    const dev = stat("/dev") orelse lib.exit(4);
    const pts = stat("/dev/pts") orelse lib.exit(4);
    expect(dev.mode & S.IFMT == S.IFDIR and pts.mode & S.IFMT == S.IFDIR and pts.dev != dev.dev, 4);
    const stdout_link = lstat("/dev/stdout") orelse lib.exit(5);
    expect(stdout_link.mode & S.IFMT == S.IFLNK and (lstat("/dev/fd") orelse lib.exit(5)).mode & S.IFMT == S.IFLNK, 5);
    expect(listedType("/dev", "null") == abi.DT.CHR and listedType("/dev", "pts") == abi.DT.DIR, 6);
    // `/dev/full`: zeros to read, no room to write.
    const full = open("/dev/full", O.RDWR);
    var b: [4]u8 = .{ 1, 1, 1, 1 };
    expect(!lib.isError(full) and lib.read(full, &b) == 4 and std.mem.eql(u8, &b, &.{ 0, 0, 0, 0 }), 7);
    expect(write(full, "x") == lib.err(.NOSPC), 8);
    _ = lib.close(full);

    // `/dev/null`'s number, made in `/tmp`: `/dev/null` there.
    const tmp_null = own(0, "/tmp", "null");
    expect(mknod(tmp_null, S.IFCHR | 0o600, makedev(1, 3)) == 0, 10);
    expect(mknod(tmp_null, S.IFCHR | 0o600, makedev(1, 3)) == lib.err(.EXIST), 10);
    const made = stat(tmp_null) orelse lib.exit(11);
    expect(made.mode == S.IFCHR | 0o600 and made.rdev == makedev(1, 3), 11);
    expect(listedType("/tmp", std.mem.span(tmp_null)["/tmp/".len..]) == abi.DT.CHR, 12);
    var fd = open(tmp_null, O.RDWR);
    expect(!lib.isError(fd) and write(fd, "away") == 4 and readsNothing(fd), 13);
    // `fstat` says what `stat` says of the node it was opened by.
    var st: abi.Stat = undefined;
    expect(lib.syscall(Sys.fstat, fd, @intFromPtr(&st), 0) == 0 and st.ino == made.ino and st.dev == made.dev and st.rdev == made.rdev and st.mode == made.mode, 14);
    _ = lib.close(fd);
    // Renamed, and through a link: the same device.
    const renamed = own(1, "/tmp", "renamed");
    expect(call2(Sys.rename, tmp_null, renamed) == 0 and stat(tmp_null) == null, 15);
    const link = own(2, "/tmp", "link");
    expect(call2(Sys.symlink, renamed, link) == 0, 16);
    fd = open(link, O.RDONLY);
    expect(!lib.isError(fd) and readsNothing(fd), 17);
    _ = lib.close(fd);
    expect(lib.syscall(Sys.unlink, @intFromPtr(link), 0, 0) == 0 and lib.syscall(Sys.unlink, @intFromPtr(renamed), 0, 0) == 0, 18);

    // A number no device has: the node is made, its open fails.
    const none = own(0, "/tmp", "none");
    expect(mknod(none, S.IFCHR | 0o600, makedev(42, 7)) == 0, 20);
    expect(open(none, O.RDONLY) == lib.err(.NXIO), 21);
    expect(lib.syscall(Sys.unlink, @intFromPtr(none), 0, 0) == 0, 22);
    expect(mknod(none, S.IFBLK | 0o600, makedev(259, 250)) == 0 and open(none, O.RDONLY) == lib.err(.NXIO), 23);
    expect(lib.syscall(Sys.unlink, @intFromPtr(none), 0, 0) == 0, 24);

    // In `/dev`: a node made, its mode and owner changed, renamed,
    // removed and made again, as on Linux's devtmpfs.
    const in_dev = own(0, "/dev", "zero");
    expect(mknod(in_dev, S.IFCHR | 0o666, makedev(1, 5)) == 0, 30);
    expect(lib.syscall(Sys.chmod, @intFromPtr(in_dev), 0o640, 0) == 0 and lib.syscall(Sys.chown, @intFromPtr(in_dev), 0, 5) == 0, 31);
    const changed = stat(in_dev) orelse lib.exit(32);
    expect(changed.mode == S.IFCHR | 0o640 and changed.gid == 5 and changed.dev == dev.dev, 32);
    const in_dev2 = own(1, "/dev", "moved");
    expect(call2(Sys.rename, in_dev, in_dev2) == 0, 33);
    fd = open(in_dev2, O.RDONLY);
    b = .{ 1, 1, 1, 1 };
    expect(!lib.isError(fd) and lib.read(fd, &b) == 4 and std.mem.eql(u8, &b, &.{ 0, 0, 0, 0 }), 34);
    _ = lib.close(fd);
    expect(lib.syscall(Sys.unlink, @intFromPtr(in_dev2), 0, 0) == 0 and stat(in_dev2) == null, 35);
    expect(mknod(in_dev2, S.IFCHR | 0o600, makedev(1, 3)) == 0, 36);
    fd = open(in_dev2, O.RDWR);
    expect(!lib.isError(fd) and readsNothing(fd), 37);
    _ = lib.close(fd);
    expect(lib.syscall(Sys.unlink, @intFromPtr(in_dev2), 0, 0) == 0, 38);
    // A directory and a link there too.
    const dir = own(2, "/dev", "dir");
    expect(lib.syscall(Sys.mkdir, @intFromPtr(dir), 0o755, 0) == 0 and lib.syscall(Sys.rmdir, @intFromPtr(dir), 0, 0) == 0, 39);

    // Where no node can be made: in `/dev/pts`.
    expect(mknod("/dev/pts/devnodes", S.IFCHR | 0o600, makedev(1, 3)) == lib.err(.PERM), 40);

    // `/dev` mounted again, in `/tmp`: the same nodes.
    const again = own(3, "/tmp", "dev");
    expect(lib.syscall(Sys.mkdir, @intFromPtr(again), 0o755, 0) == 0, 50);
    expect(lib.syscall6(Sys.mount, @intFromPtr("devtmpfs"), @intFromPtr(again), @intFromPtr("devtmpfs"), 0, 0, 0) == 0, 51);
    var path_buf: [96:0]u8 = undefined;
    const through = (std.fmt.bufPrintSentinel(&path_buf, "{s}/null", .{std.mem.span(again)}, 0) catch unreachable).ptr;
    const via = stat(through) orelse lib.exit(52);
    expect(via.rdev == makedev(1, 3) and via.dev == dev.dev, 52);
    fd = open(through, O.RDWR);
    expect(!lib.isError(fd) and readsNothing(fd), 53);
    _ = lib.close(fd);
    // A node made through one mount is seen through the other.
    const seen = own(5, "/dev", "seen");
    expect(mknod(seen, S.IFCHR | 0o600, makedev(1, 3)) == 0, 54);
    const seen_there = (std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ std.mem.span(again), std.mem.span(seen)["/dev/".len..] }, 0) catch unreachable).ptr;
    expect(stat(seen_there) != null and lib.syscall(Sys.unlink, @intFromPtr(seen_there), 0, 0) == 0 and stat(seen) == null, 55);
    expect(lib.syscall(Sys.umount2, @intFromPtr(again), 0, 0) == 0 and lib.syscall(Sys.rmdir, @intFromPtr(again), 0, 0) == 0, 56);

    // A disk opened for writing by a node of its own, made outside
    // `/dev`: refused (`EBUSY`) while a partition of it is mounted, as
    // through `/dev`'s; allowed once it is not. Nothing is written.
    const disk = stat("/dev/nvme0n1") orelse lib.exit(70);
    const part = stat("/dev/nvme0n1p3") orelse lib.exit(70);
    const disk_node = own(6, "/tmp", "disk");
    const part_node = own(7, "/tmp", "part");
    expect(mknod(disk_node, S.IFBLK | 0o600, disk.rdev) == 0 and mknod(part_node, S.IFBLK | 0o600, part.rdev) == 0, 71);
    const at = own(8, "/tmp", "mounted");
    expect(lib.syscall(Sys.mkdir, @intFromPtr(at), 0o755, 0) == 0, 72);
    const RDONLY_MOUNT = 1; // MS_RDONLY
    expect(lib.syscall6(Sys.mount, @intFromPtr("/dev/nvme0n1p3"), @intFromPtr(at), @intFromPtr("erofs"), RDONLY_MOUNT, 0, 0) == 0, 73);
    expect(open(disk_node, O.RDWR) == lib.err(.BUSY), 74);
    expect(open(part_node, O.WRONLY) == lib.err(.BUSY), 75); // the mounted partition itself
    fd = open("/dev/nvme0n1p1", O.WRONLY); // another partition: its blocks are not the volume's
    expect(!lib.isError(fd), 82);
    _ = lib.close(fd);
    expect(open("/dev/nvme0n1", O.RDWR) == lib.err(.BUSY), 76);
    fd = open(disk_node, O.RDONLY); // reading is always allowed
    expect(!lib.isError(fd), 77);
    _ = lib.close(fd);
    expect(lib.syscall(Sys.umount2, @intFromPtr(at), 0, 0) == 0 and lib.syscall(Sys.rmdir, @intFromPtr(at), 0, 0) == 0, 78);
    fd = open(disk_node, O.RDWR);
    expect(!lib.isError(fd), 79);
    // And the other way: while the disk is open for writing, neither a
    // partition of it nor the partition opened so is mounted (`EBUSY`);
    // once the last descriptor of it is closed, it is.
    expect(lib.syscall(Sys.mkdir, @intFromPtr(at), 0o755, 0) == 0, 83);
    expect(lib.syscall6(Sys.mount, @intFromPtr("/dev/nvme0n1p3"), @intFromPtr(at), @intFromPtr("erofs"), RDONLY_MOUNT, 0, 0) == lib.err(.BUSY), 84);
    const again_fd = lib.syscall(Sys.dup, fd, 0, 0);
    expect(!lib.isError(again_fd), 85);
    _ = lib.close(fd);
    expect(lib.syscall6(Sys.mount, @intFromPtr("/dev/nvme0n1p3"), @intFromPtr(at), @intFromPtr("erofs"), RDONLY_MOUNT, 0, 0) == lib.err(.BUSY), 86);
    _ = lib.close(again_fd);
    fd = open(part_node, O.WRONLY);
    expect(!lib.isError(fd), 87);
    expect(lib.syscall6(Sys.mount, @intFromPtr("/dev/nvme0n1p3"), @intFromPtr(at), @intFromPtr("erofs"), RDONLY_MOUNT, 0, 0) == lib.err(.BUSY), 88);
    _ = lib.close(fd);
    expect(lib.syscall6(Sys.mount, @intFromPtr("/dev/nvme0n1p3"), @intFromPtr(at), @intFromPtr("erofs"), RDONLY_MOUNT, 0, 0) == 0, 89);
    expect(lib.syscall(Sys.umount2, @intFromPtr(at), 0, 0) == 0 and lib.syscall(Sys.rmdir, @intFromPtr(at), 0, 0) == 0, 90);
    const grandchild = lib.syscall(Sys.fork, 0, 0, 0);
    if (grandchild == 0) {
        if (lib.syscall(Sys.setuid, 1000, 0, 0) != 0) lib.exit(1);
        lib.exit(if (open(disk_node, O.RDWR) == lib.err(.ACCES)) 0 else 2);
    }
    var gstatus: i32 = -1;
    _ = lib.syscall6(Sys.wait4, grandchild, @intFromPtr(&gstatus), 0, 0, 0, 0);
    expect(gstatus == 0, 80); // another user: `EACCES`
    expect(lib.syscall(Sys.unlink, @intFromPtr(disk_node), 0, 0) == 0 and lib.syscall(Sys.unlink, @intFromPtr(part_node), 0, 0) == 0, 81);

    // Another user may make a FIFO, not a device's node.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        if (lib.syscall(Sys.setuid, 1000, 0, 0) != 0) lib.exit(61);
        if (mknod(own(0, "/tmp", "user"), S.IFCHR | 0o600, makedev(1, 3)) != lib.err(.PERM)) lib.exit(62);
        if (mknod(own(0, "/tmp", "user"), S.IFBLK | 0o600, makedev(259, 0)) != lib.err(.PERM)) lib.exit(63);
        if (mknod(own(0, "/tmp", "user"), S.IFIFO | 0o600, 0) != 0) lib.exit(64);
        if (lib.syscall(Sys.unlink, @intFromPtr(own(0, "/tmp", "user")), 0, 0) != 0) lib.exit(65);
        lib.exit(0);
    }
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    expect(status == 0, 60);
    lib.exit(0);
}
