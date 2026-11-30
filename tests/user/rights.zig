//! `/test/rights`: rights on descriptors (`process.Rights`). Each right
//! taken off a descriptor stops what it is for, with a clean error
//! (`EBADF` for reading and writing, as a descriptor not open for it;
//! `ENOTTY` for `ioctl`; `POLLNVAL` from `poll`; `EACCES` from `mmap`;
//! `EPERM` for the rest), and nothing else; a `dup` (`dup2`,
//! `F_DUPFD_CLOEXEC`), a child after `fork`, the program after `execve`
//! and another process the descriptor is passed to (`SCM_RIGHTS`) have
//! the same rights, narrower if narrowed on the way and never wider;
//! asking for more gives nothing back; narrowing one descriptor narrows
//! no other of the same open file.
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
    const args = lib.argv();
    if (args.len == 3 and std.mem.eql(u8, std.mem.span(args[1]), "exec-check")) execCheck(std.mem.span(args[2]));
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
    passedOn();
    lib.exit(0);
}

/// A control buffer for one descriptor (`SCM_RIGHTS`).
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

fn reap(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

/// Rights go along, never wider, wherever a descriptor goes: `dup2` and
/// `F_DUPFD_CLOEXEC`, another process (`SCM_RIGHTS`, to a child that
/// cannot widen them either), `execve`; and narrowing one descriptor
/// narrows no other, not even the same open file in a child.
fn passedOn() void {
    var buf: [16]u8 = undefined;
    const motd = lib.open("/etc/motd");
    expect(!lib.isError(motd), 60);
    const narrow = lib.syscall(Sys.dup, motd, 0, 0);
    expect(without(narrow, READ | SEEK) == ALL & ~(READ | SEEK), 61);
    expect(lib.syscall(Sys.dup2, narrow, 60, 0) == 60 and rights(60, 0xFFFF) == ALL & ~(READ | SEEK), 62);
    const cloexec = lib.syscall(Sys.fcntl, narrow, 1030, 70); // F_DUPFD_CLOEXEC
    expect(cloexec >= 70 and rights(cloexec, 0xFFFF) == ALL & ~(READ | SEEK), 63);
    _ = lib.close(60);
    _ = lib.close(cloexec);

    // To a child over a Unix-domain socket: the same rights there.
    var sv: [2]i32 = undefined;
    expect(lib.syscall6(Sys.socketpair, abi.AF.UNIX, abi.SOCK.STREAM, 0, @intFromPtr(&sv), 0, 0) == 0, 64);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        _ = lib.close(@intCast(sv[0]));
        _ = lib.close(narrow);
        _ = lib.close(motd);
        const got = recvFd(@intCast(sv[1])) orelse lib.exit(1);
        if (rights(got, 0xFFFF) != ALL & ~(READ | SEEK)) lib.exit(2);
        if (lib.read(got, &buf) != lib.err(.BADF)) lib.exit(3);
        if (lib.syscall(Sys.lseek, got, 0, abi.SEEK.SET) != lib.err(.PERM)) lib.exit(4);
        if (rights(got, ALL) != ALL & ~(READ | SEEK)) lib.exit(5); // asking for all gives nothing back
        // And passed on again, narrower still, back to the parent.
        if (without(got, STAT) != ALL & ~(READ | SEEK | STAT)) lib.exit(6);
        if (sendFd(@intCast(sv[1]), got) != 1) lib.exit(7);
        lib.exit(0);
    }
    _ = lib.close(@intCast(sv[1]));
    expect(sendFd(@intCast(sv[0]), narrow) == 1, 65);
    const back = recvFd(@intCast(sv[0]));
    expect(reap(child) == 0, 66);
    expect(back != null and rights(back.?, 0xFFFF) == ALL & ~(READ | SEEK | STAT), 67);
    expect(rights(narrow, 0xFFFF) == ALL & ~(READ | SEEK), 68); // the sender's own is as it was
    _ = lib.close(back.?);
    _ = lib.close(@intCast(sv[0]));

    // Across execve: the program run again, told which descriptor to
    // look at and what it should have.
    var fd_text: [8:0]u8 = @splat(0);
    _ = std.fmt.bufPrint(&fd_text, "{d}", .{narrow}) catch unreachable;
    const argv = [_:null]?[*:0]const u8{ "rights", "exec-check", &fd_text, null };
    expect(lib.runArgs("/test/rights", &argv, null) == 0, 69);

    // Narrowed after a fork: the child's descriptor of the same open file
    // keeps what it had.
    const both = lib.syscall(Sys.dup, motd, 0, 0);
    var go: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&go), 0, 0) == 0, 70);
    const other = lib.syscall(Sys.fork, 0, 0, 0);
    if (other == 0) {
        _ = lib.close(@intCast(go[1]));
        _ = lib.read(@intCast(go[0]), &buf); // until the parent has narrowed its own
        lib.exit(if (rights(both, 0xFFFF) == ALL and lib.read(both, &buf) > 0) 0 else 1);
    }
    _ = lib.close(@intCast(go[0]));
    expect(without(both, READ) == ALL & ~READ, 71);
    _ = lib.syscall(Sys.write, @intCast(go[1]), @intFromPtr("g"), 1);
    expect(reap(other) == 0, 72);
    for ([_]u64{ both, @intCast(go[1]), narrow, motd }) |fd| _ = lib.close(fd);
}

/// `/test/rights exec-check <fd>`: run by `passedOn` through `execve`.
fn execCheck(fd_text: []const u8) noreturn {
    const fd = std.fmt.parseInt(u64, fd_text, 10) catch lib.exit(10);
    var buf: [4]u8 = undefined;
    if (rights(fd, 0xFFFF) != ALL & ~(READ | SEEK)) lib.exit(11);
    if (lib.read(fd, &buf) != lib.err(.BADF)) lib.exit(12);
    lib.exit(0);
}
