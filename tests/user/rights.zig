//! `/test/rights`: rights on descriptors (`process.Rights`). Each right
//! taken off a descriptor stops what it is for, with a clean error
//! (`EBADF` for reading and writing, as a descriptor not open for it;
//! `ENOTTY` for `ioctl`; `POLLNVAL` from `poll`; `EACCES` from `mmap`;
//! `EPERM` for the rest), and nothing else; a `dup` and a child after
//! `fork` have the same rights; asking for more gives nothing back.
//! Exits with 0, or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

const READ: u64 = 1 << 0;
const WRITE: u64 = 1 << 1;
const SEEK: u64 = 1 << 2;
const MAP: u64 = 1 << 3;
const STAT: u64 = 1 << 4;
const LOOKUP: u64 = 1 << 5;
const IOCTL: u64 = 1 << 6;
const ATTRS: u64 = 1 << 7;
const LOCK: u64 = 1 << 8;
const POLL: u64 = 1 << 9;
const ALL: u64 = 0x3FF;
const AT_FDCWD: u64 = @bitCast(@as(i64, -100));

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

fn rights(fd: u64, mask: u64) u64 {
    return lib.syscall(Sys.myos_rights, fd, mask, 0);
}

fn without(fd: u64, right: u64) u64 {
    return rights(fd, ALL & ~right);
}

pub fn main() noreturn {
    var buf: [16]u8 = undefined;
    var st: abi.Stat = undefined;

    // All of them to begin with; asking (all ones) changes nothing.
    const motd = lib.open("/etc/motd");
    expect(!lib.isError(motd) and rights(motd, 0xFFFF) == ALL, 1);
    expect(rights(99, ALL) == lib.err(.BADF), 2);

    // Reading: EBADF, as for a descriptor not open for it; the rest works.
    const r = lib.syscall(Sys.dup, motd, 0, 0);
    expect(without(r, READ) == ALL & ~READ, 3);
    expect(lib.read(r, &buf) == lib.err(.BADF) and lib.syscall6(Sys.pread64, r, @intFromPtr(&buf), 4, 0, 0, 0) == lib.err(.BADF), 4);
    expect(lib.syscall(Sys.fstat, r, @intFromPtr(&st), 0) == 0 and lib.syscall(Sys.lseek, r, 0, abi.SEEK.SET) == 0, 5);
    expect(lib.read(motd, &buf) > 0, 6); // the other descriptor of the same open file keeps its own
    // Never more again; a dup has the same, and so has a child.
    expect(rights(r, 0xFFFF) == ALL & ~READ, 7);
    const r2 = lib.syscall(Sys.dup, r, 0, 0);
    const r3 = lib.syscall(Sys.dup3, r, 40, 0);
    const r4 = lib.syscall(Sys.fcntl, r, 0, 50); // F_DUPFD
    expect(rights(r2, 0xFFFF) == ALL & ~READ and rights(r3, 0xFFFF) == ALL & ~READ and rights(r4, 0xFFFF) == ALL & ~READ, 8);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) lib.exit(if (rights(r, 0xFFFF) == ALL & ~READ and lib.read(r, &buf) == lib.err(.BADF)) 0 else 1);
    var status: i32 = -1;
    expect(lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0) == child and status == 0, 9);

    // Each of the others, on a descriptor of its own.
    const s = lib.syscall(Sys.dup, motd, 0, 0);
    _ = without(s, STAT);
    expect(lib.syscall(Sys.fstat, s, @intFromPtr(&st), 0) == lib.err(.PERM) and lib.read(s, &buf) >= 0, 10);
    const k = lib.syscall(Sys.dup, motd, 0, 0);
    _ = without(k, SEEK);
    expect(lib.syscall(Sys.lseek, k, 0, abi.SEEK.SET) == lib.err(.PERM), 11);
    const m = lib.syscall(Sys.dup, motd, 0, 0);
    _ = without(m, MAP);
    expect(lib.syscall6(Sys.mmap, 0, 4096, abi.PROT.READ, abi.MAP.PRIVATE, m, 0) == lib.err(.ACCES), 12);
    const mapped = lib.syscall6(Sys.mmap, 0, 4096, abi.PROT.READ, abi.MAP.PRIVATE, motd, 0);
    expect(!lib.isError(mapped), 13);
    _ = lib.munmap(mapped, 4096);
    const l = lib.syscall(Sys.dup, motd, 0, 0);
    _ = without(l, LOCK);
    expect(lib.syscall(Sys.flock, l, 1 | 4, 0) == lib.err(.PERM), 14); // LOCK_SH | LOCK_NB

    // Writing, polling: a pipe.
    var pfd: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&pfd), 0, 0) == 0, 20);
    const w: u64 = @intCast(pfd[1]);
    const w2 = lib.syscall(Sys.dup, w, 0, 0);
    _ = without(w2, WRITE);
    expect(lib.syscall(Sys.write, w2, @intFromPtr("x"), 1) == lib.err(.BADF) and lib.syscall(Sys.write, w, @intFromPtr("x"), 1) == 1, 21);
    const rd: u64 = @intCast(pfd[0]);
    const rd2 = lib.syscall(Sys.dup, rd, 0, 0);
    _ = without(rd2, POLL);
    var pfds = [2]abi.PollFd{ .{ .fd = @intCast(rd), .events = abi.POLL.IN, .revents = 0 }, .{ .fd = @intCast(rd2), .events = abi.POLL.IN, .revents = 0 } };
    expect(lib.syscall(Sys.poll, @intFromPtr(&pfds), 2, 0) == 2 and pfds[0].revents == abi.POLL.IN and pfds[1].revents == abi.POLL.NVAL, 22);
    const ep = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    const ev: abi.EpollEvent = .{ .events = abi.EPOLL.IN, .data = 0 };
    expect(lib.syscall6(Sys.epoll_ctl, ep, abi.EPOLL.CTL_ADD, rd2, @intFromPtr(&ev), 0, 0) == lib.err(.PERM), 23);
    expect(lib.syscall6(Sys.epoll_ctl, ep, abi.EPOLL.CTL_ADD, rd, @intFromPtr(&ev), 0, 0) == 0, 24);

    // ioctl: as for what is no terminal.
    const tty = lib.syscall(Sys.dup, 1, 0, 0);
    var t: abi.Termios = undefined;
    expect(lib.syscall(Sys.ioctl, tty, abi.TIOC.TCGETS, @intFromPtr(&t)) == 0, 30);
    _ = without(tty, IOCTL);
    expect(lib.syscall(Sys.ioctl, tty, abi.TIOC.TCGETS, @intFromPtr(&t)) == lib.err(.NOTTY), 31);

    // A directory without lookup: neither listed nor a place to start from.
    const etc = lib.syscall6(Sys.openat, AT_FDCWD, @intFromPtr("/etc"), abi.O.RDONLY | abi.O.DIRECTORY, 0, 0, 0);
    expect(!lib.isError(lib.syscall6(Sys.openat, etc, @intFromPtr("motd"), abi.O.RDONLY, 0, 0, 0)), 40);
    _ = without(etc, LOOKUP);
    expect(lib.syscall6(Sys.openat, etc, @intFromPtr("motd"), abi.O.RDONLY, 0, 0, 0) == lib.err(.PERM), 41);
    expect(lib.syscall(Sys.getdents64, etc, @intFromPtr(&buf), buf.len) == lib.err(.PERM), 42);

    // Attributes: a file of /tmp.
    var name_buf: [32]u8 = undefined;
    const text = std.fmt.bufPrint(name_buf[0..31], "/tmp/rights-{d}", .{lib.syscall(Sys.getpid, 0, 0, 0)}) catch unreachable;
    name_buf[text.len] = 0;
    const name: [*:0]const u8 = @ptrCast(&name_buf);
    const f = lib.syscall(Sys.open, @intFromPtr(name), abi.O.RDWR | abi.O.CREAT, 0o644);
    expect(!lib.isError(f), 50);
    const a = lib.syscall(Sys.dup, f, 0, 0);
    _ = without(a, ATTRS);
    expect(lib.syscall(Sys.ftruncate, a, 10, 0) == lib.err(.PERM) and lib.syscall(Sys.fchmod, a, 0o600, 0) == lib.err(.PERM), 51);
    expect(lib.syscall(Sys.ftruncate, f, 10, 0) == 0 and lib.syscall(Sys.write, a, @intFromPtr("y"), 1) == 1, 52);
    expect(lib.syscall(Sys.unlink, @intFromPtr(name), 0, 0) == 0, 53);

    for ([_]u64{ motd, r, r2, r3, r4, s, k, m, l, w, w2, rd, rd2, ep, tty, etc, f, a }) |fd| _ = lib.close(fd);
    lib.exit(0);
}
