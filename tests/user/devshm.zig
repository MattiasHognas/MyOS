//! `/test/devshm [<command line>]`: POSIX shared memory's place and three
//! files of `/proc` that programs read about the machine.
//!
//! `/dev/shm` is a directory of mode 1777, root's, a `tmpfs` of its own
//! (`statfs`'s magic, `nosuid` and `nodev` in its flags and in
//! `/proc/self/mounts`). What glibc's `shm_open` does, by hand: a name
//! made with `O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC` (a second such
//! open is `EEXIST`), cut to two pages with `ftruncate`, mapped
//! `MAP_SHARED`; a child opens it by its name and maps it too, and each
//! sees what the other wrote; `shm_unlink` (`unlink`) takes the name
//! away (`ENOENT` after) while the mappings keep the memory. An ordinary
//! user (1000) makes a file there and removes it, opens root's file of
//! mode 0666 and cannot remove it (the sticky bit: `EPERM`). A child in
//! a view of its own, with a mount table of its own (it mounts a `tmpfs`
//! of its own), still has `/dev/shm`, the same one: the parent's file
//! is in it.
//!
//! `/proc/cmdline` is the kernel's command line, which the kernel's case
//! gives as the argument, and a newline; `/proc/sys/kernel/pid_max` is
//! 4194304 (Linux's `PID_MAX_LIMIT`), read only; `/proc/sys/kernel/tainted`
//! is `0`.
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
const MAP = abi.MAP;
const ST = abi.ST;

const PAGE: u64 = 4096;
const PROT_RW = 3;
const SHM_FLAGS = O.RDWR | O.CREAT | O.EXCL | O.NOFOLLOW | O.CLOEXEC;

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

fn openMode(path: [*:0]const u8, flags: u64, mode: u64) u64 {
    return lib.syscall(Sys.open, @intFromPtr(path), flags, mode);
}

fn unlink(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0);
}

fn stat(path: [*:0]const u8) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0) == 0) st else null;
}

fn statfs(path: [*:0]const u8) ?abi.StatFs {
    var fs: abi.StatFs = undefined;
    return if (lib.syscall(Sys.statfs, @intFromPtr(path), @intFromPtr(&fs), 0) == 0) fs else null;
}

fn mapShared(fd: u64, len: u64) ?[*]u8 {
    const a = lib.syscall6(Sys.mmap, 0, len, PROT_RW, MAP.SHARED, fd, 0);
    return if (lib.isError(a)) null else @ptrFromInt(a);
}

fn fork() u64 {
    return lib.syscall(Sys.fork, 0, 0, 0);
}

/// The child's exit code; 200 if it was killed.
fn waitFor(child: u64) u64 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    if (status & 0x7f != 0) return 200;
    return @intCast((status >> 8) & 0xff);
}

fn pipe() [2]u64 {
    var fds: [2]i32 = undefined;
    if (lib.syscall(Sys.pipe2, @intFromPtr(&fds), 0, 0) != 0) lib.exit(250);
    return .{ @intCast(fds[0]), @intCast(fds[1]) };
}

fn say(fd: u64) void {
    _ = lib.syscall(Sys.write, fd, @intFromPtr("x"), 1);
}

fn hear(fd: u64) bool {
    var b: [1]u8 = undefined;
    return lib.read(fd, &b) == 1;
}

var text: [16384]u8 = undefined;

/// The whole of the file at `path`, "" if it does not open.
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

/// The line of `/proc/self/mounts` for the mount at `at`; "" if none.
fn mountLine(at: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, slurp("/proc/self/mounts"), '\n');
    while (it.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next() orelse continue;
        if (std.mem.eql(u8, fields.next() orelse continue, at)) return line;
    }
    return "";
}

var names: [6][64:0]u8 = undefined;

/// A path of this process's: `<dir>/devshm-<pid><rest>`.
fn own(slot: usize, dir: []const u8, rest: []const u8) [*:0]const u8 {
    return (std.fmt.bufPrintSentinel(&names[slot], "{s}/devshm-{d}{s}", .{ dir, pid, rest }, 0) catch unreachable).ptr;
}

var pid: u64 = 0;

/// What `/dev/shm` is: a `tmpfs` of mode 1777, root's, `nosuid` and
/// `nodev`. `base` numbers the checks (for the view's child too).
fn checkDir(base: u64) void {
    const st = stat("/dev/shm") orelse lib.exit(base);
    expect(st.mode & S.IFMT == S.IFDIR and st.mode & 0o7777 == 0o1777 and st.uid == 0 and st.gid == 0, base + 1);
    const fs = statfs("/dev/shm") orelse lib.exit(base + 2);
    expect(fs.type == abi.TMPFS_MAGIC, base + 3);
    expect(fs.flags & ST.NOSUID != 0 and fs.flags & ST.NODEV != 0 and fs.flags & ST.RDONLY == 0, base + 4);
    // A filesystem of its own: not `/dev`'s, nor `/tmp`'s.
    const dev = stat("/dev") orelse lib.exit(base + 5);
    const tmp = stat("/tmp") orelse lib.exit(base + 5);
    expect(st.dev != dev.dev and st.dev != tmp.dev, base + 6);
    expect(std.mem.startsWith(u8, mountLine("/dev/shm"), "tmpfs /dev/shm tmpfs rw,nosuid,nodev"), base + 7);
}

pub fn main() noreturn {
    pid = lib.syscall(Sys.getpid, 0, 0, 0);
    checkDir(1);

    // shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600), by hand.
    const name = own(0, "/dev/shm", "");
    const fd = openMode(name, SHM_FLAGS, 0o600);
    expect(!lib.isError(fd), 10);
    expect(openMode(name, SHM_FLAGS, 0o600) == lib.err(.EXIST), 11);
    expect(lib.syscall(Sys.ftruncate, fd, 2 * PAGE, 0) == 0, 12);
    const st = stat(name) orelse lib.exit(13);
    expect(st.size == 2 * PAGE and st.mode & 0o777 == 0o600 and st.mode & S.IFMT == S.IFREG, 13);
    const mine = mapShared(fd, 2 * PAGE) orelse lib.exit(14);
    @memcpy(mine[0..6], "parent");

    // A child opens it by its name and maps it (a mapping of its own, not
    // the one `fork` copied); each sees the other's writes.
    const to_child = pipe();
    const to_parent = pipe();
    const child = fork();
    if (child == 0) {
        const cfd = openMode(name, O.RDWR | O.NOFOLLOW | O.CLOEXEC, 0);
        if (lib.isError(cfd)) lib.exit(1);
        const theirs = mapShared(cfd, 2 * PAGE) orelse lib.exit(2);
        if (!std.mem.eql(u8, theirs[0..6], "parent")) lib.exit(3);
        @memcpy(theirs[PAGE..][0..5], "child");
        say(to_parent[1]);
        if (!hear(to_child[0])) lib.exit(4);
        if (!std.mem.eql(u8, theirs[0..5], "again")) lib.exit(5);
        lib.exit(0);
    }
    expect(child < (1 << 32), 15);
    expect(hear(to_parent[0]), 16);
    expect(std.mem.eql(u8, mine[PAGE..][0..5], "child"), 17);
    @memcpy(mine[0..5], "again");
    say(to_child[1]);
    expect(waitFor(child) == 0, 18);

    // shm_unlink: the name goes, the memory stays while it is mapped.
    expect(unlink(name) == 0, 19);
    expect(openMode(name, O.RDWR, 0) == lib.err(.NOENT), 20);
    expect(std.mem.eql(u8, mine[PAGE..][0..5], "child"), 21);
    expect(lib.munmap(@intFromPtr(mine), 2 * PAGE) == 0 and lib.close(fd) == 0, 22);

    // The sticky bit: an ordinary user makes and removes its own file,
    // uses root's, and cannot remove it.
    const roots = own(1, "/dev/shm", "-root");
    const rfd = openMode(roots, SHM_FLAGS, 0o666);
    expect(!lib.isError(rfd), 30);
    // (The mode as asked, whatever the umask: a test's own.)
    expect(lib.syscall(Sys.fchmod, rfd, 0o666, 0) == 0 and lib.close(rfd) == 0, 31);
    const users = own(2, "/dev/shm", "-user");
    const user = fork();
    if (user == 0) {
        if (lib.syscall(Sys.setresgid, 100, 100, 100) != 0 or lib.syscall(Sys.setresuid, 1000, 1000, 1000) != 0) lib.exit(1);
        const ufd = openMode(users, SHM_FLAGS, 0o600);
        if (lib.isError(ufd)) lib.exit(2);
        const ust = stat(users) orelse lib.exit(3);
        if (ust.uid != 1000) lib.exit(3);
        if (lib.syscall(Sys.ftruncate, ufd, PAGE, 0) != 0 or mapShared(ufd, PAGE) == null) lib.exit(4);
        const other = openMode(roots, O.RDWR, 0);
        if (lib.isError(other)) lib.exit(5);
        if (unlink(roots) != lib.err(.PERM)) lib.exit(6);
        if (unlink(users) != 0) lib.exit(7);
        lib.exit(0);
    }
    expect(waitFor(user) == 0, 32);
    expect(stat(roots) != null and stat(users) == null, 33);

    // A view with a mount table of its own: the same `/dev/shm` (root's
    // file is there), as the view's other mounts.
    const mnt = own(3, "/tmp", "-mnt");
    expect(lib.syscall(Sys.mkdir, @intFromPtr(mnt), 0o755, 0) == 0, 40);
    const viewed = fork();
    if (viewed == 0) {
        const paths = [_][*:0]const u8{"/"};
        if (lib.syscall(Sys.myos_view, @intFromPtr(&paths), paths.len, 0) != 0) lib.exit(1);
        if (lib.syscall6(Sys.mount, @intFromPtr("tmpfs"), @intFromPtr(mnt), @intFromPtr("tmpfs"), 0, 0, 0) != 0) lib.exit(2);
        checkDir(10);
        if (stat(roots) == null) lib.exit(3);
        const vname = own(4, "/dev/shm", "-view");
        const vfd = openMode(vname, SHM_FLAGS, 0o600);
        if (lib.isError(vfd)) lib.exit(4);
        if (lib.syscall(Sys.ftruncate, vfd, PAGE, 0) != 0) lib.exit(5);
        const m = mapShared(vfd, PAGE) orelse lib.exit(6);
        m[0] = 'v';
        if (unlink(vname) != 0) lib.exit(7);
        if (lib.syscall(Sys.umount2, @intFromPtr(mnt), 0, 0) != 0) lib.exit(8);
        lib.exit(0);
    }
    expect(waitFor(viewed) == 0, 41);
    expect(lib.syscall(Sys.rmdir, @intFromPtr(mnt), 0, 0) == 0, 42);
    expect(unlink(roots) == 0, 43);

    // `/proc/cmdline`: the command line the kernel's case gives, and a
    // newline.
    const args = lib.argv();
    const line = slurp("/proc/cmdline");
    expect(line.len > 0 and line[line.len - 1] == '\n' and std.mem.indexOfScalar(u8, line, 0) == null, 50);
    if (args.len > 1) expect(std.mem.eql(u8, line[0 .. line.len - 1], std.mem.span(args[1])), 51);
    const pm = stat("/proc/sys/kernel/pid_max") orelse lib.exit(52);
    expect(pm.mode & 0o777 == 0o444, 52);
    expect(std.mem.eql(u8, slurp("/proc/sys/kernel/pid_max"), "4194304\n"), 53);
    // Not to be raised: a write goes nowhere, whoever tries.
    const wfd = openMode("/proc/sys/kernel/pid_max", O.WRONLY, 0);
    if (!lib.isError(wfd)) {
        expect(lib.isError(lib.syscall(Sys.write, wfd, @intFromPtr("32768\n"), 6)), 54);
        _ = lib.close(wfd);
    }
    expect(std.mem.eql(u8, slurp("/proc/sys/kernel/pid_max"), "4194304\n"), 54);
    expect(std.mem.eql(u8, slurp("/proc/sys/kernel/tainted"), "0\n"), 55);
    // Listed where they are.
    expect(listed("/proc", "cmdline") and listed("/proc/sys/kernel", "pid_max") and listed("/proc/sys/kernel", "tainted"), 56);
    expect(listed("/dev", "shm"), 57);
    lib.exit(0);
}

var dents: [8192]u8 align(8) = undefined;

/// Whether the directory `dir` lists `name`.
fn listed(dir: [*:0]const u8, name: []const u8) bool {
    const fd = openMode(dir, O.RDONLY | O.DIRECTORY, 0);
    if (lib.isError(fd)) return false;
    defer _ = lib.close(fd);
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), dents.len);
        if (lib.isError(n) or n == 0) return false;
        var off: usize = 0;
        while (off < n) {
            const reclen = std.mem.readInt(u16, dents[off + 16 ..][0..2], .little);
            const entry = std.mem.sliceTo(dents[off + 19 .. off + reclen], 0);
            if (std.mem.eql(u8, entry, name)) return true;
            off += reclen;
        }
    }
}
