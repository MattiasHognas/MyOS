//! `/test/viewmounts`: a mount table for each view. Two processes, each
//! in a view of its own, mount another filesystem at one directory at
//! once: each sees its own there, in its walks and in
//! `/proc/self/mounts`, and the process outside sees neither. A mount
//! under a held working directory is not unmounted (`EBUSY`) until it is
//! let go of. Twenty mounts in one view. A mount of the machine's
//! unmounted in a view is gone there and nowhere else. A view that never
//! mounted sees what the machine mounts after it was made. What the views
//! left mounted goes with them, with no call made after: a volume a view
//! left mounted is closed, and its device opens for writing (the kernel's
//! case counts the slots).
//!
//! A mount's own flags: one filesystem (`devtmpfs`, the kernel's `/dev`)
//! mounted read-only, `nodev`, `noexec` and `nosuid` in a view's table and
//! with none in the machine's. Through the first every call that changes
//! is `EROFS` (after `EEXIST` and `EXDEV`, before `EACCES` but for an open
//! for writing, as Linux), a device's node does not open (`EACCES`), a
//! program does not run (`EACCES`) nor is mapped to be run (`EPERM`), and
//! `statfs` and `/proc/self/mounts` say the flags; through the second
//! each of those goes through.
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

const PROC_MAGIC = 0x9fa0;
const SYSFS_MAGIC = 0x62656572;
const CGROUP2_MAGIC = 0x63677270;
const TMPFS_MAGIC = 0x01021994;

/// How many mounts one view makes at once.
const MANY = 20;

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

fn magic(path: [*:0]const u8) i64 {
    var fs: abi.StatFs = undefined;
    if (lib.syscall(Sys.statfs, @intFromPtr(path), @intFromPtr(&fs), 0) != 0) return -1;
    return fs.type;
}

fn mount(target: [*:0]const u8, kind: [*:0]const u8) u64 {
    return lib.syscall6(Sys.mount, @intFromPtr(kind), @intFromPtr(target), @intFromPtr(kind), 0, 0, 0);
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

fn chdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.chdir, @intFromPtr(path), 0, 0);
}

/// Into a view of its own (all of the tree): what it mounts is its own.
fn enterView() void {
    const paths = [_][*:0]const u8{"/"};
    if (lib.syscall(Sys.myos_view, @intFromPtr(&paths), paths.len, 0) != 0) lib.exit(100);
}

var text: [16384]u8 = undefined;

/// `/proc/self/mounts`, as this process's table says it.
fn mounts() []const u8 {
    const fd = lib.open("/proc/self/mounts");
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

fn lines() usize {
    return std.mem.count(u8, mounts(), "\n");
}

/// The type `/proc/self/mounts` gives the mount at `at`; "" if none.
fn typeAt(at: [*:0]const u8) []const u8 {
    var it = std.mem.splitScalar(u8, mounts(), '\n');
    while (it.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next() orelse continue;
        if (!std.mem.eql(u8, fields.next() orelse continue, std.mem.span(at))) continue;
        return fields.next() orelse "";
    }
    return "";
}

var names: [MANY + 64][80:0]u8 = undefined;

/// A path of this process's: `/tmp/viewmounts-<pid><rest>`.
fn own(slot: usize, comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    var rest: [32]u8 = undefined;
    const r = std.fmt.bufPrint(&rest, fmt, args) catch unreachable;
    return (std.fmt.bufPrintSentinel(&names[slot], "/tmp/viewmounts-{d}{s}", .{ pid, r }, 0) catch unreachable).ptr;
}

var pid: u64 = 0;

fn waitFor(child: u64) u64 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    if (status & 0x7f != 0) return 200;
    return @intCast((status >> 8) & 0xff);
}

fn pipe() [2]u64 {
    var fds: [2]i32 = undefined;
    if (lib.syscall(Sys.pipe2, @intFromPtr(&fds), 0, 0) != 0) lib.exit(101);
    return .{ @intCast(fds[0]), @intCast(fds[1]) };
}

fn say(fd: u64) void {
    _ = lib.syscall(Sys.write, fd, @intFromPtr("x"), 1);
}

fn hear(fd: u64) void {
    var b: [1]u8 = undefined;
    _ = lib.read(fd, &b);
}

fn fork() u64 {
    return lib.syscall(Sys.fork, 0, 0, 0);
}

pub fn main() noreturn {
    pid = lib.syscall(Sys.getpid, 0, 0, 0);
    const top = own(0, "", .{});
    const at = own(1, "/at", .{});
    const late = own(2, "/late", .{});
    expect(mkdir(top) == 0 and mkdir(at) == 0 and mkdir(late) == 0, 1);
    for (0..MANY) |i| expect(mkdir(own(4 + i, "/m{d}", .{i})) == 0, 1);
    const base = lines();
    expect(base > 0 and typeAt(at).len == 0, 2);

    // Two views mount at one place at once, each its own filesystem.
    const ready = pipe();
    const go = pipe();
    const a = fork();
    if (a == 0) {
        enterView();
        if (mount(at, "proc") != 0) lib.exit(10);
        if (magic(at) != PROC_MAGIC or !std.mem.eql(u8, typeAt(at), "proc")) lib.exit(11);
        if (lines() != base + 1) lib.exit(12);
        say(ready[1]);
        hear(go[0]);
        // The other view's mount at the same place is not seen here.
        if (magic(at) != PROC_MAGIC or !std.mem.eql(u8, typeAt(at), "proc") or lines() != base + 1) lib.exit(13);
        // Held as the working directory: not unmounted; then it is.
        if (chdir(at) != 0) lib.exit(14);
        if (umount(at) != lib.err(.BUSY)) lib.exit(15);
        if (chdir("/") != 0) lib.exit(16);
        if (umount(at) != 0 or magic(at) != TMPFS_MAGIC or lines() != base) lib.exit(17);
        // Mounted again and left: it goes with the view.
        if (mount(at, "proc") != 0) lib.exit(18);
        lib.exit(0);
    }
    hear(ready[0]);
    const b = fork();
    if (b == 0) {
        enterView();
        if (mount(at, "sysfs") != 0) lib.exit(20);
        if (magic(at) != SYSFS_MAGIC or !std.mem.eql(u8, typeAt(at), "sysfs")) lib.exit(21);
        if (lines() != base + 1) lib.exit(22);
        lib.exit(0); // its mount left for the view's end
    }
    expect(waitFor(b) == 0, 3);
    // Outside both views: neither mount.
    expect(magic(at) == TMPFS_MAGIC and typeAt(at).len == 0 and lines() == base, 4);
    say(go[1]);
    const a_code = waitFor(a);
    expect(a_code == 0, a_code);
    expect(magic(at) == TMPFS_MAGIC and lines() == base, 5);

    // Twenty mounts in one view; none seen outside it.
    const many = fork();
    if (many == 0) {
        enterView();
        for (0..MANY) |i| if (mount(own(4 + i, "/m{d}", .{i}), "proc") != 0) lib.exit(30);
        if (lines() != base + MANY) lib.exit(31);
        for (0..MANY) |i| if (magic(own(4 + i, "/m{d}", .{i})) != PROC_MAGIC) lib.exit(32);
        lib.exit(0);
    }
    const many_code = waitFor(many);
    expect(many_code == 0, many_code);
    expect(lines() == base and magic(own(4, "/m0", .{})) == TMPFS_MAGIC, 6);

    // The machine's `/sys/fs/cgroup` unmounted in a view: gone there,
    // here as it was.
    const cut = fork();
    if (cut == 0) {
        enterView();
        if (umount("/sys/fs/cgroup") != 0) lib.exit(40);
        if (magic("/sys/fs/cgroup") != SYSFS_MAGIC or typeAt("/sys/fs/cgroup").len != 0) lib.exit(41);
        if (lines() != base - 1) lib.exit(42);
        lib.exit(0);
    }
    const cut_code = waitFor(cut);
    expect(cut_code == 0, cut_code);
    expect(magic("/sys/fs/cgroup") == CGROUP2_MAGIC and std.mem.eql(u8, typeAt("/sys/fs/cgroup"), "cgroup2"), 7);

    // A view that never mounted sees what the machine mounts after it
    // was made (it is in the machine's table, as a `chroot` is in its
    // namespace on Linux).
    const seen = pipe();
    const mounted = pipe();
    const watcher = fork();
    if (watcher == 0) {
        enterView();
        say(seen[1]);
        hear(mounted[0]);
        if (magic(late) != PROC_MAGIC or !std.mem.eql(u8, typeAt(late), "proc")) lib.exit(50);
        lib.exit(0);
    }
    hear(seen[0]);
    expect(mount(late, "proc") == 0, 8);
    say(mounted[1]);
    const watcher_code = waitFor(watcher);
    expect(watcher_code == 0, watcher_code);
    expect(umount(late) == 0, 9);

    // A volume a view left mounted is closed when the view's last
    // process ends, with no call made after: its device opens for
    // writing (once the kernel's thread has taken the mount apart).
    const vol = own(34, "/vol", .{});
    expect(mkdir(vol) == 0, 63);
    const volume = fork();
    if (volume == 0) {
        enterView();
        if (lib.syscall6(Sys.mount, @intFromPtr("/dev/nvme0n1p3"), @intFromPtr(vol), @intFromPtr("erofs"), abi.MS.RDONLY, 0, 0) != 0) lib.exit(64);
        if (!std.mem.eql(u8, typeAt(vol), "erofs")) lib.exit(65);
        lib.exit(0); // left mounted
    }
    const volume_code = waitFor(volume);
    expect(volume_code == 0, volume_code);
    const written = openWhenFree("/dev/nvme0n1p3");
    expect(!lib.isError(written), 66);
    _ = lib.close(written);

    mountFlags();

    // The views' own mounts went with them (the kernel's case counts
    // what is left).
    for (0..MANY) |i| expect(rmdir(own(4 + i, "/m{d}", .{i})) == 0, 61);
    expect(rmdir(at) == 0 and rmdir(late) == 0 and rmdir(vol) == 0 and rmdir(top) == 0, 62);
    lib.exit(0);
}

/// `path`, a block device's node, opened for writing once no volume is
/// open on it (`EBUSY` until then): tried every millisecond, for two
/// seconds at most. The descriptor, or the last error.
fn openWhenFree(path: [*:0]const u8) u64 {
    var tries: usize = 0;
    while (true) : (tries += 1) {
        const fd = lib.syscall(Sys.open, @intFromPtr(path), abi.O.WRONLY, 0);
        if (fd != lib.err(.BUSY) or tries == 2000) return fd;
        const ms: abi.TimeSpec = .{ .sec = 0, .nsec = 1_000_000 };
        _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ms), 0, 0);
    }
}

fn mountWith(target: [*:0]const u8, kind: [*:0]const u8, flags: u64) u64 {
    return lib.syscall6(Sys.mount, @intFromPtr(kind), @intFromPtr(target), @intFromPtr(kind), flags, 0, 0);
}

fn openMode(path: [*:0]const u8, flags: u64, mode: u64) u64 {
    return lib.syscall(Sys.open, @intFromPtr(path), flags, mode);
}

/// A file at `path` with `mode`, holding `data`.
fn writeFile(path: [*:0]const u8, data: []const u8, mode: u64) bool {
    const fd = openMode(path, abi.O.CREAT | abi.O.EXCL | abi.O.WRONLY, mode);
    if (lib.isError(fd)) return false;
    defer _ = lib.close(fd);
    return lib.syscall(Sys.write, fd, @intFromPtr(data.ptr), data.len) == data.len;
}

var copy_buf: [64 * 1024]u8 = undefined;

/// The file `from` copied to a new one at `to` with `mode`.
fn copyFile(from: [*:0]const u8, to: [*:0]const u8, mode: u64) bool {
    const in = lib.open(from);
    if (lib.isError(in)) return false;
    defer _ = lib.close(in);
    const out = openMode(to, abi.O.CREAT | abi.O.EXCL | abi.O.WRONLY, mode);
    if (lib.isError(out)) return false;
    defer _ = lib.close(out);
    while (true) {
        const n = lib.read(in, &copy_buf);
        if (lib.isError(n)) return false;
        if (n == 0) return true;
        if (lib.syscall(Sys.write, out, @intFromPtr(&copy_buf), n) != n) return false;
    }
}

/// What the file at `path` holds starts with `want`.
fn holds(path: [*:0]const u8, want: []const u8) bool {
    const fd = lib.open(path);
    if (lib.isError(fd)) return false;
    defer _ = lib.close(fd);
    var b: [16]u8 = undefined;
    const n = lib.read(fd, &b);
    return !lib.isError(n) and n >= want.len and std.mem.eql(u8, b[0..want.len], want);
}

fn statfsFlags(path: [*:0]const u8) i64 {
    var fs: abi.StatFs = undefined;
    if (lib.syscall(Sys.statfs, @intFromPtr(path), @intFromPtr(&fs), 0) != 0) return -1;
    return fs.flags;
}

/// The line of `file` (`/proc/self/mounts`, `/proc/self/mountinfo`)
/// whose fields include `at` as a whole field; "" if none.
fn lineOf(file: [*:0]const u8, at: [*:0]const u8) []const u8 {
    const fd = lib.open(file);
    if (lib.isError(fd)) return "";
    var len: usize = 0;
    while (len < text.len) {
        const n = lib.read(fd, text[len..]);
        if (lib.isError(n) or n == 0) break;
        len += n;
    }
    _ = lib.close(fd);
    var it = std.mem.splitScalar(u8, text[0..len], '\n');
    while (it.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        while (fields.next()) |f| if (std.mem.eql(u8, f, std.mem.span(at))) return line;
    }
    return "";
}

/// Whether mapping the file at `path` to be run is refused (`EPERM`).
fn mapRunRefused(path: [*:0]const u8) bool {
    const fd = lib.open(path);
    if (lib.isError(fd)) return false;
    defer _ = lib.close(fd);
    const addr = lib.syscall6(Sys.mmap, 0, 4096, abi.PROT.READ | abi.PROT.EXEC, abi.MAP.PRIVATE, fd, 0);
    if (!lib.isError(addr)) _ = lib.munmap(addr, 4096);
    return addr == lib.err(.PERM);
}

/// A mount's own flags (see the top): `devtmpfs` read-only, `nodev`,
/// `noexec` and `nosuid` in a view's table at `ro`, and with none in the
/// machine's at `rw`.
fn mountFlags() void {
    const rw = own(24, "/rw", .{});
    const ro = own(25, "/ro", .{});
    expect(mkdir(rw) == 0 and mkdir(ro) == 0, 70);
    expect(mountWith(rw, "devtmpfs", 0) == 0, 71);
    // A directory, a file and a program of the parent's, in `devtmpfs`.
    const dir_rw = own(26, "/rw/vm{d}", .{pid});
    const file_rw = own(27, "/rw/vm{d}/file", .{pid});
    const prog_rw = own(28, "/rw/vm{d}/prog", .{pid});
    expect(mkdir(dir_rw) == 0 and writeFile(file_rw, "hi", 0o644) and copyFile("/bin/true", prog_rw, 0o755), 72);

    const child = fork();
    if (child == 0) {
        enterView();
        const all = abi.MS.RDONLY | abi.MS.NOSUID | abi.MS.NODEV | abi.MS.NOEXEC;
        if (mountWith(ro, "devtmpfs", all) != 0) lib.exit(80);
        const dir = own(29, "/ro/vm{d}", .{pid});
        const file = own(30, "/ro/vm{d}/file", .{pid});
        const prog = own(31, "/ro/vm{d}/prog", .{pid});
        const sub = own(32, "/ro/vm{d}/sub", .{pid});
        const other = own(33, "/ro/vm{d}/other", .{pid});
        // The same filesystem: the parent's file is here.
        if (!holds(file, "hi")) lib.exit(81);
        // What Linux says before `EROFS`: `EEXIST`, `EXDEV`.
        if (mkdir(dir) != lib.err(.EXIST)) lib.exit(82);
        if (openMode(file, abi.O.CREAT | abi.O.EXCL | abi.O.WRONLY, 0o644) != lib.err(.EXIST)) lib.exit(83);
        if (lib.syscall(Sys.rename, @intFromPtr(file), @intFromPtr(own(35, "/moved", .{})), 0) != lib.err(.XDEV)) lib.exit(84);
        // Every call that changes: `EROFS`.
        const ROFS = lib.err(.ROFS);
        if (openMode(file, abi.O.WRONLY, 0) != ROFS) lib.exit(85);
        if (openMode(file, abi.O.RDONLY | abi.O.TRUNC, 0) != ROFS) lib.exit(86);
        if (openMode(other, abi.O.CREAT | abi.O.WRONLY, 0o644) != ROFS) lib.exit(87);
        if (mkdir(sub) != ROFS) lib.exit(88);
        if (lib.syscall(Sys.unlink, @intFromPtr(file), 0, 0) != ROFS) lib.exit(89);
        if (rmdir(dir) != ROFS) lib.exit(90);
        if (lib.syscall(Sys.rename, @intFromPtr(file), @intFromPtr(other), 0) != ROFS) lib.exit(91);
        if (lib.syscall(Sys.link, @intFromPtr(file), @intFromPtr(other), 0) != ROFS) lib.exit(92);
        if (lib.syscall(Sys.symlink, @intFromPtr("file"), @intFromPtr(other), 0) != ROFS) lib.exit(93);
        if (lib.syscall(Sys.mknod, @intFromPtr(other), 0o010644, 0) != ROFS) lib.exit(94);
        if (lib.syscall(Sys.chmod, @intFromPtr(file), 0o600, 0) != ROFS) lib.exit(95);
        if (lib.syscall(Sys.chown, @intFromPtr(file), 0, 0) != ROFS) lib.exit(96);
        if (lib.syscall6(Sys.utimensat, AT_FDCWD, @intFromPtr(file), 0, 0, 0, 0) != ROFS) lib.exit(97);
        if (lib.syscall(Sys.truncate, @intFromPtr(file), 0, 0) != ROFS) lib.exit(98);
        if (lib.syscall6(Sys.setxattr, @intFromPtr(file), @intFromPtr("user.x"), @intFromPtr("1"), 1, 0, 0) != ROFS) lib.exit(99);
        if (lib.syscall(Sys.removexattr, @intFromPtr(file), @intFromPtr("user.x"), 0) != ROFS) lib.exit(79);
        if (lib.syscall(Sys.access, @intFromPtr(file), 2, 0) != ROFS) lib.exit(101); // W_OK
        // By a descriptor opened for reading through it.
        const fd = lib.open(file);
        if (lib.isError(fd)) lib.exit(102);
        if (lib.syscall(Sys.fchmod, fd, 0o600, 0) != ROFS or lib.syscall(Sys.fchown, fd, 0, 0) != ROFS) lib.exit(103);
        if (lib.syscall6(Sys.utimensat, fd, 0, 0, 0, 0, 0) != ROFS) lib.exit(104);
        if (lib.syscall6(Sys.fsetxattr, fd, @intFromPtr("user.x"), @intFromPtr("1"), 1, 0, 0) != ROFS) lib.exit(105);
        _ = lib.close(fd);
        // Nothing of it changed.
        if (!holds(file, "hi")) lib.exit(106);
        // `nodev`: a device's node does not open; the same device's node
        // through `/dev` does.
        if (openMode(own(36, "/ro/null", .{}), abi.O.RDWR, 0) != lib.err(.ACCES)) lib.exit(107);
        const dev_null = openMode("/dev/null", abi.O.RDWR, 0);
        if (lib.isError(dev_null)) lib.exit(108);
        _ = lib.close(dev_null);
        // `noexec`: the program does not run, nor is it mapped to be run;
        // it is read.
        if (lib.run(prog) != lib.err(.ACCES)) lib.exit(109);
        if (!mapRunRefused(prog) or !holds(prog, "\x7fELF")) lib.exit(110);
        // `statfs` and the table of mounts say the flags.
        const f_ro = statfsFlags(ro);
        if (f_ro < 0 or f_ro & 0xf != 0xf or f_ro & abi.ST.VALID == 0) lib.exit(111);
        // (Its `ST_RDONLY` is the filesystem's: one with no `statfs` of its own
        // is said to be read-only, as before mounts had flags.)
        const f_rw = statfsFlags(rw);
        if (f_rw < 0 or f_rw & 0xe != 0 or f_rw & abi.ST.VALID == 0) lib.exit(112);
        if (std.mem.indexOf(u8, lineOf("/proc/self/mounts", ro), " ro,nosuid,nodev,noexec,relatime ") == null) lib.exit(113);
        if (std.mem.indexOf(u8, lineOf("/proc/self/mounts", rw), " rw,relatime ") == null) lib.exit(114);
        if (std.mem.indexOf(u8, lineOf("/proc/self/mountinfo", ro), " ro,nosuid,nodev,noexec,relatime - devtmpfs devtmpfs rw") == null) lib.exit(115);
        // As a user who may not: `EROFS` before `EACCES` for a name made
        // and a file emptied, `EACCES` before it for an open for writing
        // (Linux's `do_dentry_open` asks the mount after the permission).
        if (lib.syscall(Sys.setresuid, 1000, 1000, 1000) != 0) lib.exit(116);
        if (mkdir(sub) != ROFS) lib.exit(117);
        if (openMode(file, abi.O.RDONLY | abi.O.TRUNC, 0) != ROFS) lib.exit(118);
        if (openMode(file, abi.O.WRONLY, 0) != lib.err(.ACCES)) lib.exit(119);
        lib.exit(0);
    }
    const code = waitFor(child);
    expect(code == 0, code);

    // Through the machine's mount of the same filesystem, with no flags,
    // each of those goes through.
    const other = own(37, "/rw/vm{d}/other", .{pid});
    const moved = own(38, "/rw/vm{d}/moved", .{pid});
    const hard = own(39, "/rw/vm{d}/hard", .{pid});
    const sym = own(40, "/rw/vm{d}/sym", .{pid});
    const fifo = own(41, "/rw/vm{d}/fifo", .{pid});
    const sub = own(42, "/rw/vm{d}/sub", .{pid});
    const fd = openMode(file_rw, abi.O.WRONLY | abi.O.TRUNC, 0);
    expect(!lib.isError(fd), 120);
    _ = lib.close(fd);
    const made = openMode(other, abi.O.CREAT | abi.O.WRONLY, 0o644);
    expect(!lib.isError(made), 121);
    _ = lib.close(made);
    expect(mkdir(sub) == 0, 122);
    expect(lib.syscall(Sys.rename, @intFromPtr(other), @intFromPtr(moved), 0) == 0, 123);
    expect(lib.syscall(Sys.link, @intFromPtr(file_rw), @intFromPtr(hard), 0) == 0, 124);
    expect(lib.syscall(Sys.symlink, @intFromPtr("file"), @intFromPtr(sym), 0) == 0, 125);
    expect(lib.syscall(Sys.mknod, @intFromPtr(fifo), 0o010644, 0) == 0, 126);
    expect(lib.syscall(Sys.chmod, @intFromPtr(file_rw), 0o600, 0) == 0 and lib.syscall(Sys.chown, @intFromPtr(file_rw), 0, 0) == 0, 127);
    expect(lib.syscall6(Sys.utimensat, AT_FDCWD, @intFromPtr(file_rw), 0, 0, 0, 0) == 0 and lib.syscall(Sys.truncate, @intFromPtr(file_rw), 0, 0) == 0, 128);
    expect(lib.syscall6(Sys.setxattr, @intFromPtr(file_rw), @intFromPtr("user.x"), @intFromPtr("1"), 1, 0, 0) == lib.err(.OPNOTSUPP), 129);
    expect(lib.syscall(Sys.access, @intFromPtr(file_rw), 2, 0) == 0, 130);
    const null_rw = openMode(own(43, "/rw/null", .{}), abi.O.RDWR, 0);
    expect(!lib.isError(null_rw), 131);
    _ = lib.close(null_rw);
    expect(lib.run(prog_rw) == 0 and !mapRunRefused(prog_rw), 132);

    // All of it taken away again.
    for ([_][*:0]const u8{ file_rw, prog_rw, moved, hard, sym, fifo }) |name| expect(lib.syscall(Sys.unlink, @intFromPtr(name), 0, 0) == 0, 133);
    expect(rmdir(sub) == 0 and rmdir(dir_rw) == 0, 134);
    expect(umount(rw) == 0 and rmdir(rw) == 0 and rmdir(ro) == 0, 135);
}

const AT_FDCWD: u64 = @bitCast(@as(i64, -100));
