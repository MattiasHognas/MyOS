//! `/test/opath`: descriptors of a name only (`O_PATH`), from ring 3, as
//! Linux's (open(2)). User 0 makes a directory in `/tmp` with a file
//! only it may read, a link, a FIFO and directories, and checks:
//!
//! - Nothing is opened: the other flags of the `open` are ignored (a file
//!   is not emptied, nothing is made), a FIFO is not waited for and gets
//!   no reader, a device's node opens no device (the display's first
//!   real opener is still its master).
//! - What works on one: `fstat`, `fstatfs`, `dup` and `dup3`, `fcntl`
//!   for the descriptor's flag and `F_GETFL` (which says `O_PATH`, and
//!   `O_DIRECTORY` and `O_NOFOLLOW` as given), `fchdir` for a directory,
//!   paths from a directory's, `AT_EMPTY_PATH` (`newfstatat`,
//!   `fchownat`, `fchmodat2`, `utimensat`, `linkat` for who has
//!   `CAP_DAC_READ_SEARCH`), passing it over a socket, its link in
//!   `/proc/self/fd` read and opened (the thing itself, by who asks).
//! - What does not (`EBADF`): `read`, `write`, `pread64`, `lseek`,
//!   `ioctl`, `mmap`, `fchmod`, `fchown`, `ftruncate`, `fsync`,
//!   `fdatasync`, `flock`, `getdents64`, `fallocate`, `fgetxattr`,
//!   `epoll_ctl`, `sendfile`, `utimensat` with no path, the other
//!   commands of `fcntl`; `poll` says `POLLNVAL`.
//! - With `O_NOFOLLOW`, a link itself: `fstat` says a link,
//!   `readlinkat` with an empty path reads it, its own owner is changed
//!   through it, an `open` through `/proc/self/fd` is `ELOOP`; with
//!   `O_DIRECTORY` too, `ENOTDIR`.
//! - It is no way around a permission, a right or a view: user 1000 gets
//!   one of a file it may not read, and may not open the file through
//!   it; what lies below a directory it may not search is not reached,
//!   by a path or from a descriptor of that directory; a descriptor's
//!   rights go to one made of it; a view hides from it what it hides.
//!
//! Everything it makes is under a directory named after its process and
//! is removed again. Exits with 0, or with the number of the first
//! failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const O = abi.O;

const CWD: u64 = @bitCast(@as(i64, abi.AT_FDCWD));
const EBADF = lib.err(.BADF);
const EACCES = lib.err(.ACCES);
const AT_EMPTY_PATH: u64 = abi.AT_EMPTY_PATH;
const AT_SYMLINK_NOFOLLOW: u64 = abi.AT_SYMLINK_NOFOLLOW;

/// A call's result `got` is `want`; else what it was is said, and the
/// program ends with `check`.
fn is(got: u64, want: u64, check: u64) void {
    if (got == want) return;
    lib.print("opath: check {d}: {d}, not {d}\n", .{ check, @as(i64, @bitCast(got)), @as(i64, @bitCast(want)) });
    lib.exit(@min(check, 254));
}

fn expect(ok: bool, check: u64) void {
    if (!ok) {
        lib.print("opath: check {d}\n", .{check});
        lib.exit(@min(check, 254));
    }
}

/// A descriptor, or the program ends with `check`.
fn fdOf(got: u64, check: u64) u64 {
    if (lib.isError(got)) is(got, 0, check);
    return got;
}

var base_buf: [64:0]u8 = @splat(0);
var base_len: usize = 0;
var at_bufs: [8][128:0]u8 = @splat(@splat(0));
var at_next: usize = 0;

/// `name` under the test's directory (the directory itself for "").
fn at(name: []const u8) [*:0]const u8 {
    const buf = &at_bufs[at_next];
    at_next = (at_next + 1) % at_bufs.len;
    const s = (if (name.len == 0)
        std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}", .{base_buf[0..base_len]})
    else
        std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}/{s}", .{ base_buf[0..base_len], name })) catch lib.exit(250);
    buf[s.len] = 0;
    return @ptrCast(buf);
}

fn open(path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall(Sys.open, @intFromPtr(path), flags, 0o644);
}

fn openat(dirfd: u64, path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall6(Sys.openat, dirfd, @intFromPtr(path), flags, 0o644, 0, 0);
}

fn fstat(fd: u64, st: *abi.Stat) u64 {
    return lib.syscall(Sys.fstat, fd, @intFromPtr(st), 0);
}

fn statAt(dirfd: u64, path: [*:0]const u8, st: *abi.Stat, flags: u64) u64 {
    return lib.syscall6(Sys.newfstatat, dirfd, @intFromPtr(path), @intFromPtr(st), flags, 0, 0);
}

fn fcntl(fd: u64, command: u64, arg: u64) u64 {
    return lib.syscall(Sys.fcntl, fd, command, arg);
}

/// The link `/proc/self/fd/<fd>`.
var link_buf: [40:0]u8 = @splat(0);
fn linkOf(fd: u64) [*:0]const u8 {
    const s = std.fmt.bufPrint(link_buf[0 .. link_buf.len - 1], "/proc/self/fd/{d}", .{fd}) catch lib.exit(251);
    link_buf[s.len] = 0;
    return @ptrCast(&link_buf);
}

fn wait(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

var failed: u64 = 0;

/// Run `part` in a child; its failing check is this program's (what was
/// made is removed all the same).
fn run(part: *const fn () noreturn) void {
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) part();
    const status = wait(child);
    const code: u64 = if (status & 0x7F != 0) 249 else @intCast((status >> 8) & 0xFF);
    if (failed == 0) failed = code;
}

const F_GETFD = 1;
const F_SETFD = 2;
const F_GETFL = 3;
const F_SETFL = 4;
const F_GETLK = 5;
const F_DUPFD_CLOEXEC = 1030;

/// Every call that reads, writes or changes through a descriptor says
/// `EBADF` of `fd`, one of a name only; checks from `n`.
fn nothingThrough(fd: u64, n: u64) void {
    var buf: [64]u8 = undefined;
    is(lib.syscall(Sys.read, fd, @intFromPtr(&buf), buf.len), EBADF, n);
    is(lib.syscall(Sys.write, fd, @intFromPtr("x"), 1), EBADF, n + 1);
    is(lib.syscall6(Sys.pread64, fd, @intFromPtr(&buf), buf.len, 0, 0, 0), EBADF, n + 2);
    is(lib.syscall(Sys.lseek, fd, 0, 0), EBADF, n + 3);
    is(lib.syscall(Sys.ioctl, fd, abi.TIOC.TCGETS, @intFromPtr(&buf)), EBADF, n + 4);
    is(lib.syscall6(Sys.mmap, 0, 4096, 1, 2, fd, 0), EBADF, n + 5);
    is(lib.syscall(Sys.fchmod, fd, 0o600, 0), EBADF, n + 6);
    is(lib.syscall(Sys.fchown, fd, 0, 0), EBADF, n + 7);
    is(lib.syscall(Sys.ftruncate, fd, 0, 0), EBADF, n + 8);
    is(lib.syscall(Sys.fsync, fd, 0, 0), EBADF, n + 9);
    is(lib.syscall(Sys.fdatasync, fd, 0, 0), EBADF, n + 10);
    is(lib.syscall(Sys.flock, fd, 1, 0), EBADF, n + 11);
    is(lib.syscall(Sys.getdents64, fd, @intFromPtr(&buf), buf.len), EBADF, n + 12);
    is(lib.syscall6(Sys.fallocate, fd, 0, 0, 16, 0, 0), EBADF, n + 13);
    is(lib.syscall6(Sys.fgetxattr, fd, @intFromPtr("user.x"), @intFromPtr(&buf), buf.len, 0, 0), EBADF, n + 14);
    const ep = fdOf(lib.syscall(Sys.epoll_create1, 0, 0, 0), n + 15);
    const ev: abi.EpollEvent = .{ .events = abi.EPOLL.IN, .data = 0 };
    is(lib.syscall6(Sys.epoll_ctl, ep, abi.EPOLL.CTL_ADD, fd, @intFromPtr(&ev), 0, 0), EBADF, n + 16);
    _ = lib.close(ep);
    is(lib.syscall6(Sys.sendfile, 1, fd, 0, 1, 0, 0), EBADF, n + 17);
    // `futimens`: a null path (with an empty one and `AT_EMPTY_PATH` it works).
    is(lib.syscall6(Sys.utimensat, fd, 0, 0, 0, 0, 0), EBADF, n + 18);
    is(fcntl(fd, F_SETFL, O.NONBLOCK), EBADF, n + 19);
    var lock: [32]u8 = @splat(0);
    is(fcntl(fd, F_GETLK, @intFromPtr(&lock)), EBADF, n + 20);
    var pfd = [1]abi.PollFd{.{ .fd = @intCast(fd), .events = abi.POLL.IN, .revents = 0 }};
    expect(lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, 0) == 1 and pfd[0].revents == abi.POLL.NVAL, n + 21);
}

/// A file: nothing of it opened, and what a descriptor of its name does.
fn file() void {
    var st: abi.Stat = undefined;
    var named: abi.Stat = undefined;
    is(statAt(CWD, at("f"), &named, 0), 0, 1);
    // Every flag but the three is ignored: nothing emptied, no error for
    // `O_EXCL` of what is there, nothing made of what is not.
    const fd = fdOf(open(at("f"), O.PATH | O.RDWR | O.CREAT | O.EXCL | O.TRUNC | O.APPEND | O.NONBLOCK), 2);
    is(open(at("none"), O.PATH | O.CREAT), lib.err(.NOENT), 3);
    is(fstat(fd, &st), 0, 4);
    expect(st.mode & abi.S.IFMT == abi.S.IFREG and st.size == 5 and st.ino == named.ino and st.dev == named.dev, 5);
    is(fcntl(fd, F_GETFL, 0), O.PATH, 6);
    is(fcntl(fd, F_GETFD, 0), 0, 7);
    is(fcntl(fd, F_SETFD, 1), 0, 8);
    is(fcntl(fd, F_GETFD, 0), 1, 9);
    const cloexec = fdOf(open(at("f"), O.PATH | O.CLOEXEC), 10);
    is(fcntl(cloexec, F_GETFD, 0), 1, 11);
    is(fcntl(cloexec, F_GETFL, 0), O.PATH, 12);
    _ = lib.close(cloexec);
    nothingThrough(fd, 20);

    // Copies are of the same kind.
    const copy = fdOf(lib.syscall(Sys.dup, fd, 0, 0), 50);
    is(fcntl(copy, F_GETFL, 0), O.PATH, 51);
    is(lib.syscall(Sys.read, copy, @intFromPtr(&st), 1), EBADF, 52);
    const high = fdOf(lib.syscall(Sys.dup3, fd, 40, O.CLOEXEC), 53);
    expect(high == 40 and fcntl(high, F_GETFD, 0) == 1 and fstat(high, &st) == 0, 54);
    const third = fdOf(fcntl(fd, F_DUPFD_CLOEXEC, 50), 55);
    expect(third >= 50 and fstat(third, &st) == 0 and st.ino == named.ino, 56);
    _ = lib.close(copy);
    _ = lib.close(high);
    _ = lib.close(third);

    var fs: abi.StatFs = undefined;
    is(lib.syscall(Sys.fstatfs, fd, @intFromPtr(&fs), 0), 0, 57);

    // The descriptor itself, by an empty path.
    st = std.mem.zeroes(abi.Stat);
    is(statAt(fd, "", &st, AT_EMPTY_PATH), 0, 60);
    expect(st.ino == named.ino and st.size == 5, 61);
    is(lib.syscall6(Sys.fchownat, fd, @intFromPtr(""), 7, 8, AT_EMPTY_PATH, 0), 0, 62);
    is(fstat(fd, &st), 0, 63);
    expect(st.uid == 7 and st.gid == 8, 64);
    is(lib.syscall6(Sys.fchownat, fd, @intFromPtr(""), 0, 0, AT_EMPTY_PATH, 0), 0, 65);
    is(lib.syscall6(Sys.fchmodat2, fd, @intFromPtr(""), 0o640, AT_EMPTY_PATH, 0, 0), 0, 66);
    is(fstat(fd, &st), 0, 67);
    expect(st.mode & 0o7777 == 0o640, 68);
    is(lib.syscall6(Sys.fchmodat2, fd, @intFromPtr(""), 0o600, AT_EMPTY_PATH, 0, 0), 0, 69);
    const times = [2]abi.TimeSpec{ .{ .sec = 1000, .nsec = 0 }, .{ .sec = 2000, .nsec = 0 } };
    is(lib.syscall6(Sys.utimensat, fd, @intFromPtr(""), @intFromPtr(&times), AT_EMPTY_PATH, 0, 0), 0, 70);
    is(fstat(fd, &st), 0, 71);
    expect(st.mtime.sec == 2000, 72);
    // A second name for it, by who has `CAP_DAC_READ_SEARCH`.
    is(lib.syscall6(Sys.linkat, fd, @intFromPtr(""), CWD, @intFromPtr(at("f2")), AT_EMPTY_PATH, 0), 0, 73);
    is(statAt(CWD, at("f2"), &st, 0), 0, 74);
    expect(st.ino == named.ino and st.nlink == 2, 75);
    is(lib.syscall(Sys.unlink, @intFromPtr(at("f2")), 0, 0), 0, 76);
    // No link is read through what is none.
    var buf: [64]u8 = undefined;
    is(lib.syscall6(Sys.readlinkat, fd, @intFromPtr(""), @intFromPtr(&buf), buf.len, 0, 0), lib.err(.NOENT), 77);
    // No directory to start a path at.
    is(openat(fd, "x", O.RDONLY), lib.err(.NOTDIR), 78);
    is(lib.syscall(Sys.fchdir, fd, 0, 0), lib.err(.NOTDIR), 79);
    is(open(at("f"), O.PATH | O.DIRECTORY), lib.err(.NOTDIR), 80);

    // Its link: read, and opened as the file itself.
    const n = lib.syscall(Sys.readlink, @intFromPtr(linkOf(fd)), @intFromPtr(&buf), buf.len);
    expect(!lib.isError(n) and std.mem.eql(u8, buf[0..n], std.mem.span(at("f"))), 81);
    const real = fdOf(open(linkOf(fd), O.RDONLY), 82);
    expect(lib.syscall(Sys.read, real, @intFromPtr(&buf), buf.len) == 5 and std.mem.eql(u8, buf[0..5], "hello"), 83);
    expect(fcntl(real, F_GETFL, 0) & O.PATH == 0, 84);
    _ = lib.close(real);
    const written = fdOf(open(linkOf(fd), O.WRONLY), 85);
    is(lib.syscall(Sys.write, written, @intFromPtr("H"), 1), 1, 86);
    _ = lib.close(written);
    is(lib.syscall(Sys.write, written, @intFromPtr("h"), 1), EBADF, 87);
    const again = fdOf(open(at("f"), O.WRONLY), 88);
    is(lib.syscall(Sys.write, again, @intFromPtr("h"), 1), 1, 89);
    _ = lib.close(again);
    // A descriptor of the name only made through the link: of the same file.
    const through = fdOf(open(linkOf(fd), O.PATH), 90);
    is(fstat(through, &st), 0, 91);
    expect(st.ino == named.ino and fcntl(through, F_GETFL, 0) == O.PATH, 92);
    is(lib.syscall(Sys.read, through, @intFromPtr(&buf), 1), EBADF, 93);
    _ = lib.close(through);

    // To another process, over a socket.
    var pair: [2]i32 = undefined;
    is(lib.syscall6(Sys.socketpair, abi.AF.UNIX, abi.SOCK.STREAM, 0, @intFromPtr(&pair), 0, 0), 0, 94);
    is(sendFd(@intCast(pair[0]), fd), 1, 95);
    const got = recvFd(@intCast(pair[1])) orelse lib.exit(96);
    is(fstat(got, &st), 0, 97);
    expect(st.ino == named.ino and fcntl(got, F_GETFL, 0) == O.PATH, 98);
    is(lib.syscall(Sys.read, got, @intFromPtr(&buf), 1), EBADF, 99);
    for ([_]u64{ got, @intCast(pair[0]), @intCast(pair[1]), fd }) |one| _ = lib.close(one);
    is(fstat(fd, &st), EBADF, 100);

    // Closing one gives up none of the process's record locks on the
    // file (closing any other descriptor of it does): another process
    // still finds the lock in its way.
    const Flock = extern struct { type: i16, whence: i16 = 0, _pad: u32 = 0, start: i64 = 0, len: i64 = 0, pid: i32 = 0, _pad2: u32 = 0 };
    const F_WRLCK = 1;
    const locked = fdOf(open(at("f"), O.RDWR), 101);
    var fl: Flock = .{ .type = F_WRLCK };
    is(fcntl(locked, 6, @intFromPtr(&fl)), 0, 102); // F_SETLK
    _ = lib.close(fdOf(open(at("f"), O.PATH), 103));
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        var asked: Flock = .{ .type = F_WRLCK };
        is(fcntl(locked, F_GETLK, @intFromPtr(&asked)), 0, 104);
        expect(asked.type == F_WRLCK, 105);
        lib.exit(0);
    }
    const status = wait(child);
    if (status != 0) lib.exit(@intCast((status >> 8) & 0xFF));
    _ = lib.close(locked);
}

const OneFd = extern struct {
    head: abi.CmsgHdr = .{ .len = @sizeOf(abi.CmsgHdr) + 4, .level = abi.SOL.SOCKET, .type = abi.SCM.RIGHTS },
    fd: i32 = -1,
    pad: [4]u8 = @splat(0),
};

fn sendFd(sock: u64, fd: u64) u64 {
    var control: OneFd = .{ .fd = @intCast(fd) };
    const one = [_]abi.IoVec{.{ .base = @intFromPtr("f"), .len = 1 }};
    const msg: abi.MsgHdr = .{ .iov = @intFromPtr(&one), .iov_len = 1, .control = @intFromPtr(&control), .control_len = @sizeOf(abi.CmsgHdr) + 4 };
    return lib.syscall(Sys.sendmsg, sock, @intFromPtr(&msg), 0);
}

fn recvFd(sock: u64) ?u64 {
    var byte: [1]u8 = undefined;
    var control: OneFd = .{};
    const one = [_]abi.IoVec{.{ .base = @intFromPtr(&byte), .len = 1 }};
    var msg: abi.MsgHdr = .{ .iov = @intFromPtr(&one), .iov_len = 1, .control = @intFromPtr(&control), .control_len = @sizeOf(OneFd) };
    if (lib.syscall(Sys.recvmsg, sock, @intFromPtr(&msg), 0) != 1 or control.fd < 0) return null;
    return @intCast(control.fd);
}

/// A link: followed without `O_NOFOLLOW`, itself with it.
fn link() void {
    var st: abi.Stat = undefined;
    var buf: [64]u8 = undefined;
    const followed = fdOf(open(at("l"), O.PATH), 110);
    is(fstat(followed, &st), 0, 111);
    expect(st.mode & abi.S.IFMT == abi.S.IFREG, 112);
    _ = lib.close(followed);

    const fd = fdOf(open(at("l"), O.PATH | O.NOFOLLOW), 113);
    is(fstat(fd, &st), 0, 114);
    expect(st.mode & abi.S.IFMT == abi.S.IFLNK and st.size == 1, 115);
    is(fcntl(fd, F_GETFL, 0), O.PATH | O.NOFOLLOW, 116);
    const n = lib.syscall6(Sys.readlinkat, fd, @intFromPtr(""), @intFromPtr(&buf), buf.len, 0, 0);
    expect(n == 1 and buf[0] == 'f', 117);
    is(lib.syscall6(Sys.readlinkat, fd, @intFromPtr(""), @intFromPtr(&buf), 0, 0, 0), lib.err(.INVAL), 118);
    is(statAt(fd, "", &st, AT_EMPTY_PATH), 0, 119);
    expect(st.mode & abi.S.IFMT == abi.S.IFLNK, 120);
    // The link's own owner, not the file's.
    is(lib.syscall6(Sys.fchownat, fd, @intFromPtr(""), 5, 6, AT_EMPTY_PATH, 0), 0, 121);
    is(statAt(CWD, at("l"), &st, AT_SYMLINK_NOFOLLOW), 0, 122);
    expect(st.uid == 5 and st.gid == 6, 123);
    is(statAt(CWD, at("f"), &st, 0), 0, 124);
    expect(st.uid == 0 and st.gid == 0, 125);
    // A link's bits are not changed (Linux's answer).
    is(lib.syscall6(Sys.fchmodat2, fd, @intFromPtr(""), 0o600, AT_EMPTY_PATH, 0, 0), lib.err(.OPNOTSUPP), 126);
    // Opened through its descriptor's link: a link, not followed.
    is(open(linkOf(fd), O.RDONLY), lib.err(.LOOP), 127);
    is(lib.syscall6(Sys.linkat, fd, @intFromPtr(""), CWD, @intFromPtr(at("l2")), AT_EMPTY_PATH, 0), lib.err(.PERM), 128);
    nothingThrough(fd, 130);
    _ = lib.close(fd);

    is(open(at("l"), O.PATH | O.NOFOLLOW | O.DIRECTORY), lib.err(.NOTDIR), 160);
    // An ordinary open of a link not followed is still refused.
    is(open(at("l"), O.RDONLY | O.NOFOLLOW), lib.err(.LOOP), 161);
    // A link to a directory with a slash after it is followed.
    const dir = fdOf(open(at("ld/"), O.PATH | O.NOFOLLOW), 162);
    is(fstat(dir, &st), 0, 163);
    expect(st.mode & abi.S.IFMT == abi.S.IFDIR, 164);
    _ = lib.close(dir);
}

/// A directory: paths start at it, it is entered, and not listed.
fn directory() void {
    var st: abi.Stat = undefined;
    var buf: [256]u8 = undefined;
    const fd = fdOf(open(at(""), O.PATH | O.DIRECTORY), 170);
    is(fcntl(fd, F_GETFL, 0), O.PATH | O.DIRECTORY, 171);
    is(fstat(fd, &st), 0, 172);
    expect(st.mode & abi.S.IFMT == abi.S.IFDIR, 173);
    nothingThrough(fd, 180);

    const f = fdOf(openat(fd, "f", O.RDONLY), 210);
    expect(lib.syscall(Sys.read, f, @intFromPtr(&buf), buf.len) == 5, 211);
    _ = lib.close(f);
    is(statAt(fd, "sub/x", &st, 0), 0, 212);
    const below = fdOf(openat(fd, "sub/x", O.PATH), 213);
    _ = lib.close(below);
    is(lib.syscall(Sys.mkdirat, fd, @intFromPtr("made"), 0o755), 0, 214);
    is(lib.syscall(Sys.unlinkat, fd, @intFromPtr("made"), abi.AT_REMOVEDIR), 0, 215);
    is(statAt(fd, "", &st, AT_EMPTY_PATH), 0, 216);
    expect(st.mode & abi.S.IFMT == abi.S.IFDIR, 217);

    // Entered.
    const before = fdOf(open(".", O.RDONLY | O.DIRECTORY), 218);
    is(lib.syscall(Sys.fchdir, fd, 0, 0), 0, 219);
    const n = lib.syscall(Sys.getcwd, @intFromPtr(&buf), buf.len, 0);
    expect(!lib.isError(n) and std.mem.eql(u8, std.mem.sliceTo(&buf, 0), std.mem.span(at(""))), 220);
    is(statAt(CWD, "sub/x", &st, 0), 0, 221);
    is(lib.syscall(Sys.fchdir, before, 0, 0), 0, 222);
    _ = lib.close(before);

    // Through its link: the directory, which is then listed.
    const listed = fdOf(open(linkOf(fd), O.RDONLY | O.DIRECTORY), 223);
    expect(!lib.isError(lib.syscall(Sys.getdents64, listed, @intFromPtr(&buf), buf.len)), 224);
    expect(fcntl(listed, F_GETFL, 0) & O.PATH == 0, 225);
    _ = lib.close(listed);
    const through = fdOf(open(linkOf(fd), O.PATH), 226);
    is(statAt(through, "f", &st, 0), 0, 227);
    is(lib.syscall(Sys.getdents64, through, @intFromPtr(&buf), buf.len), EBADF, 228);
    _ = lib.close(through);
    _ = lib.close(fd);
}

/// A FIFO and devices' nodes: named, not opened.
fn special() void {
    var st: abi.Stat = undefined;
    // A FIFO opened for reading waits for a writer: this does not, and
    // is no reader either (a writer that does not wait finds none).
    const fifo = fdOf(open(at("p"), O.PATH), 230);
    is(fstat(fifo, &st), 0, 231);
    expect(st.mode & abi.S.IFMT == abi.S.IFIFO, 232);
    is(open(at("p"), O.WRONLY | O.NONBLOCK), lib.err(.NXIO), 233);
    nothingThrough(fifo, 240);
    // Opened through its link: the FIFO, for real (both ends at once).
    const both = fdOf(open(linkOf(fifo), O.RDWR), 265);
    is(lib.syscall(Sys.write, both, @intFromPtr("z"), 1), 1, 266);
    _ = lib.close(both);
    _ = lib.close(fifo);

    var named: abi.Stat = undefined;
    is(statAt(CWD, "/dev/null", &named, 0), 0, 270);
    const null_fd = fdOf(open("/dev/null", O.PATH | O.WRONLY), 271);
    is(fstat(null_fd, &st), 0, 272);
    expect(st.mode & abi.S.IFMT == abi.S.IFCHR and st.rdev == named.rdev and st.ino == named.ino, 273);
    is(lib.syscall(Sys.write, null_fd, @intFromPtr("x"), 1), EBADF, 274);
    const real = fdOf(open(linkOf(null_fd), O.WRONLY), 275);
    is(lib.syscall(Sys.write, real, @intFromPtr("x"), 1), 1, 276);
    _ = lib.close(real);
    _ = lib.close(null_fd);

    // The display: a descriptor of its node's name is no open of it, so
    // the first that opens it after is its master (and can stop being).
    const card = open("/dev/dri/card0", O.PATH | O.RDWR);
    if (card == lib.err(.NOENT)) return;
    _ = fdOf(card, 280);
    const DROP_MASTER = 0x641f;
    const SET_MASTER = 0x641e;
    is(lib.syscall(Sys.ioctl, card, SET_MASTER, 0), EBADF, 281);
    is(fstat(card, &st), 0, 282);
    expect(st.mode & abi.S.IFMT == abi.S.IFCHR and st.rdev == (226 << 8), 283);
    const first = fdOf(open("/dev/dri/card0", O.RDWR), 284);
    is(lib.syscall(Sys.ioctl, first, DROP_MASTER, 0), 0, 285);
    _ = lib.close(first);
    // Through the link, the device is opened: master again as the first.
    const opened = fdOf(open(linkOf(card), O.RDWR), 286);
    is(lib.syscall(Sys.ioctl, opened, DROP_MASTER, 0), 0, 287);
    _ = lib.close(opened);
    _ = lib.close(card);
}

/// User 1000: no way around a permission.
fn other() noreturn {
    var st: abi.Stat = undefined;
    const groups = [_]u32{100};
    is(lib.syscall(Sys.setgroups, 1, @intFromPtr(&groups), 0), 0, 300);
    is(lib.syscall(Sys.setresgid, 100, 100, 100), 0, 301);
    is(lib.syscall(Sys.setresuid, 1000, 1000, 1000), 0, 302);
    // A file it may not read: named, and no more.
    is(open(at("f"), O.RDONLY), EACCES, 303);
    const fd = fdOf(open(at("f"), O.PATH), 304);
    is(fstat(fd, &st), 0, 305);
    expect(st.mode & 0o7777 == 0o600 and st.uid == 0, 306);
    is(open(linkOf(fd), O.RDONLY), EACCES, 307);
    is(open(linkOf(fd), O.WRONLY), EACCES, 308);
    // Not its own: nothing changed through it, and no name for it
    // without `CAP_DAC_READ_SEARCH`.
    is(lib.syscall6(Sys.fchownat, fd, @intFromPtr(""), 1000, 100, AT_EMPTY_PATH, 0), lib.err(.PERM), 309);
    is(lib.syscall6(Sys.fchmodat2, fd, @intFromPtr(""), 0o666, AT_EMPTY_PATH, 0, 0), lib.err(.PERM), 310);
    is(lib.syscall6(Sys.linkat, fd, @intFromPtr(""), CWD, @intFromPtr(at("open/mine")), AT_EMPTY_PATH, 0), lib.err(.NOENT), 311);
    _ = lib.close(fd);
    // Below a directory it may not search: nothing, by the path or from
    // a descriptor of the directory, which it may have.
    is(open(at("closed/y"), O.PATH), EACCES, 312);
    const closed = fdOf(open(at("closed"), O.PATH | O.DIRECTORY), 313);
    is(openat(closed, "y", O.PATH), EACCES, 314);
    is(openat(closed, "y", O.RDONLY), EACCES, 315);
    is(statAt(closed, "y", &st, 0), EACCES, 316);
    is(lib.syscall(Sys.fchdir, closed, 0, 0), EACCES, 317);
    is(open(linkOf(closed), O.RDONLY | O.DIRECTORY), EACCES, 318);
    _ = lib.close(closed);
    lib.exit(0);
}

const READ: u64 = 1 << 0;
const STAT: u64 = 1 << 4;
const LOOKUP: u64 = 1 << 5;
const ALL: u64 = 0x3FF;

/// A descriptor's rights go to a descriptor of the name made of it.
fn rights() void {
    var st: abi.Stat = undefined;
    const fd = fdOf(open(at("f"), O.RDONLY), 320);
    expect(!lib.isError(lib.syscall(Sys.myos_rights, fd, ALL & ~READ, 0)), 321);
    is(open(linkOf(fd), O.RDONLY), lib.err(.PERM), 322);
    const named = fdOf(open(linkOf(fd), O.PATH), 323);
    is(lib.syscall(Sys.myos_rights, named, ALL, 0), ALL & ~READ, 324);
    is(open(linkOf(named), O.RDONLY), lib.err(.PERM), 325);
    is(fstat(named, &st), 0, 326);
    _ = lib.close(named);
    _ = lib.close(fd);

    // One made by a path has them all, and loses them as any.
    const dir = fdOf(open(at(""), O.PATH), 327);
    is(statAt(dir, "f", &st, 0), 0, 328);
    expect(!lib.isError(lib.syscall(Sys.myos_rights, dir, ALL & ~(LOOKUP | STAT), 0)), 329);
    is(statAt(dir, "f", &st, 0), lib.err(.PERM), 330);
    is(openat(dir, "f", O.PATH), lib.err(.PERM), 331);
    is(fstat(dir, &st), lib.err(.PERM), 332);
    _ = lib.close(dir);
}

/// In a view of `sub` alone: what the view hides is not named.
fn viewed() noreturn {
    const hidden = open(at("f"), O.RDONLY);
    expect(!lib.isError(hidden), 340);
    _ = lib.close(hidden);
    const sub = std.mem.span(at("sub"));
    const paths = [_][]const u8{sub};
    is(lib.syscall(Sys.myos_view, @intFromPtr(&paths), paths.len, 0), 0, 341);
    const refused = open(at("f"), O.RDONLY);
    expect(lib.isError(refused), 342);
    is(open(at("f"), O.PATH), refused, 343);
    is(open(at("l"), O.PATH | O.NOFOLLOW), refused, 344);
    is(open(at("p"), O.PATH), refused, 345);
    const shown = fdOf(open(at("sub/x"), O.PATH), 346);
    _ = lib.close(shown);
    // From a directory of the view, nothing above it.
    const dir = fdOf(open(at("sub"), O.PATH | O.DIRECTORY), 347);
    expect(lib.isError(openat(dir, "../f", O.PATH)), 348);
    _ = fdOf(openat(dir, "x", O.PATH), 349);
    lib.exit(0);
}

fn parts() noreturn {
    file();
    link();
    directory();
    special();
    rights();
    lib.exit(0);
}

pub fn main() noreturn {
    const s = std.fmt.bufPrint(base_buf[0 .. base_buf.len - 1], "/tmp/opath-{d}", .{lib.syscall(Sys.getpid, 0, 0, 0)}) catch lib.exit(252);
    base_len = s.len;
    is(lib.syscall(Sys.mkdir, @intFromPtr(at("")), 0o755, 0), 0, 440);
    const f = fdOf(lib.syscall(Sys.open, @intFromPtr(at("f")), O.WRONLY | O.CREAT, 0o600), 441);
    is(lib.syscall(Sys.write, f, @intFromPtr("hello"), 5), 5, 442);
    _ = lib.close(f);
    is(lib.syscall(Sys.symlink, @intFromPtr("f"), @intFromPtr(at("l")), 0), 0, 443);
    is(lib.syscall(Sys.symlink, @intFromPtr("sub"), @intFromPtr(at("ld")), 0), 0, 444);
    is(lib.syscall(Sys.mknod, @intFromPtr(at("p")), abi.S.IFIFO | 0o644, 0), 0, 445);
    is(lib.syscall(Sys.mkdir, @intFromPtr(at("sub")), 0o755, 0), 0, 446);
    is(lib.syscall(Sys.mkdir, @intFromPtr(at("open")), 0o777, 0), 0, 447);
    is(lib.syscall(Sys.mkdir, @intFromPtr(at("closed")), 0o700, 0), 0, 448);
    for ([_][]const u8{ "sub/x", "closed/y" }) |name| {
        const made = fdOf(lib.syscall(Sys.open, @intFromPtr(at(name)), O.WRONLY | O.CREAT, 0o644), 449);
        _ = lib.close(made);
    }
    is(lib.syscall(Sys.chmod, @intFromPtr(at("open")), 0o777, 0), 0, 439);

    run(parts);
    run(other);
    run(viewed);

    for ([_][]const u8{ "sub/x", "closed/y", "f", "l", "ld", "p" }) |name| _ = lib.syscall(Sys.unlink, @intFromPtr(at(name)), 0, 0);
    for ([_][]const u8{ "sub", "closed", "open", "" }) |name| _ = lib.syscall(Sys.rmdir, @intFromPtr(at(name)), 0, 0);
    lib.exit(failed);
}
