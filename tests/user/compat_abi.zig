//! `/test/compat_abi`: what real programs found missing (Debian's busybox,
//! `script` and tmux, `tests/compat`), each checked on its own, as Linux
//! does it:
//!
//!   - a descriptor argument is an `int`: the upper half of the register
//!     is not looked at (glibc passes `AT_FDCWD` zero-extended);
//!   - `/dev/zero` reads as zeros;
//!   - `close_range` closes, or marks close-on-exec, a range;
//!   - a signal whose action is to be ignored stays pending while it is
//!     blocked, so a signalfd sees it; `SIGCHLD` says how the child ended
//!     (`CLD_EXITED` with its status, `CLD_KILLED` with the signal).
//!
//! Exits with 0 if every check passes, otherwise with the number of the
//! first failing check.

const std = @import("std");
const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const err = lib.err;

var check_no: u64 = 0;

/// Record check number `check_no + 1`; exit with that number if `ok` is false.
fn expect(ok: bool) void {
    check_no += 1;
    if (!ok) lib.exit(check_no);
}

const MOTD = "Welcome to MyOS!\n";
/// `AT_FDCWD` as glibc puts it in: a 32-bit move, the upper half zero.
const CWD_32: u64 = 0xffff_ff9c;
const SIGTERM = 15;
const SIGCHLD = 17;

pub fn main() noreturn {
    descriptorArguments();
    devZero();
    closeRange();
    childSignals();
    lib.exit(0);
}

fn descriptorArguments() void {
    var st: abi.Stat = .{};
    expect(lib.syscall6(Sys.newfstatat, CWD_32, @intFromPtr("/etc/motd"), @intFromPtr(&st), 0, 0, 0) == 0); // 1
    expect(st.size == MOTD.len); // 2
    expect(lib.syscall(Sys.chdir, @intFromPtr("/etc"), 0, 0) == 0); // 3
    // Relative to the working directory, by a dirfd with its upper half zero.
    expect(lib.syscall6(Sys.newfstatat, CWD_32, @intFromPtr("motd"), @intFromPtr(&st), abi.AT_SYMLINK_NOFOLLOW, 0, 0) == 0); // 4
    const fd = lib.syscall6(Sys.openat, CWD_32, @intFromPtr("motd"), 0, 0, 0, 0);
    expect(fd < 100); // 5
    // A descriptor with garbage above its 32 bits is the same descriptor.
    var buf: [64]u8 = undefined;
    expect(lib.syscall(Sys.read, fd | 0xdead_beef_0000_0000, @intFromPtr(&buf), buf.len) == MOTD.len); // 6
    expect(std.mem.eql(u8, buf[0..MOTD.len], MOTD)); // 7
    // -1 in 32 bits is no descriptor, relative paths fail with EBADF.
    expect(lib.syscall6(Sys.newfstatat, 0xffff_ffff, @intFromPtr("motd"), @intFromPtr(&st), 0, 0, 0) == err(.BADF)); // 8
    expect(lib.close(fd) == 0); // 9
    expect(lib.syscall(Sys.chdir, @intFromPtr("/"), 0, 0) == 0); // 10
}

fn devZero() void {
    const fd = lib.syscall6(Sys.openat, CWD_32, @intFromPtr("/dev/zero"), abi.O.RDWR, 0, 0, 0);
    expect(fd < 100); // 11
    var buf: [5000]u8 = @splat(0xa5);
    expect(lib.syscall(Sys.read, fd, @intFromPtr(&buf), buf.len) == buf.len); // 12
    expect(std.mem.allEqual(u8, &buf, 0)); // 13
    expect(lib.syscall(Sys.write, fd, @intFromPtr(&buf), 100) == 100); // 14: thrown away
    var st: abi.Stat = .{};
    expect(lib.syscall(Sys.fstat, fd, @intFromPtr(&st), 0) == 0 and st.mode & abi.S.IFMT == abi.S.IFCHR); // 15
    expect(lib.syscall(Sys.read, fd, 0xffff_8000_0000_0000, 8) == err(.FAULT)); // 16
    expect(lib.close(fd) == 0); // 17
}

fn closeRange() void {
    const a = lib.open("/etc/motd");
    const b = lib.syscall(Sys.dup, a, 0, 0);
    const c = lib.syscall(Sys.dup, a, 0, 0);
    expect(a < 100 and b == a + 1 and c == a + 2); // 18
    // Wrong flags, or first after last.
    expect(lib.syscall(Sys.close_range, a, c, 1) == err(.INVAL)); // 19
    expect(lib.syscall(Sys.close_range, c, a, 0) == err(.INVAL)); // 20
    // Close-on-exec, the descriptors stay.
    expect(lib.syscall(Sys.close_range, b, c, abi.CLOSE_RANGE.CLOEXEC) == 0); // 21
    expect(lib.syscall(Sys.fcntl, a, 1, 0) == 0 and lib.syscall(Sys.fcntl, b, 1, 0) == 1 and lib.syscall(Sys.fcntl, c, 1, 0) == 1); // 22: F_GETFD
    // Everything from `b` on (`~0U`), with the upper half of `last` not looked at.
    expect(lib.syscall(Sys.close_range, b, 0xffff_ffff_ffff_ffff, 0) == 0); // 23
    expect(lib.syscall(Sys.fcntl, b, 1, 0) == err(.BADF) and lib.syscall(Sys.fcntl, c, 1, 0) == err(.BADF)); // 24
    expect(lib.syscall(Sys.fcntl, a, 1, 0) == 0); // 25
    // UNSHARE: the table is this one-threaded process's own already.
    expect(lib.syscall(Sys.close_range, a, a, abi.CLOSE_RANGE.UNSHARE) == 0); // 26
    expect(lib.syscall(Sys.fcntl, a, 1, 0) == err(.BADF)); // 27
}

/// `wait4` of `pid`; its status.
fn waitFor(pid: u64) u32 {
    var status: u32 = 0;
    if (lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0) != pid) lib.exit(200);
    return status;
}

fn childSignals() void {
    // Unblocked, SIGCHLD's default (ignore) throws it away: nothing pending.
    const quiet = lib.syscall(Sys.fork, 0, 0, 0);
    if (quiet == 0) lib.exit(3);
    _ = waitFor(quiet);
    var pending: u64 = 0;
    expect(lib.syscall(Sys.rt_sigpending, @intFromPtr(&pending), 8, 0) == 0 and pending & (1 << (SIGCHLD - 1)) == 0); // 28

    // Blocked, it stays pending, and a signalfd reads it with its details.
    const set: u64 = 1 << (SIGCHLD - 1);
    expect(lib.syscall6(Sys.rt_sigprocmask, 0, @intFromPtr(&set), 0, 8, 0, 0) == 0); // 29: SIG_BLOCK
    const sfd = lib.syscall6(Sys.signalfd4, 0xffff_ffff_ffff_ffff, @intFromPtr(&set), 8, 0, 0, 0);
    expect(sfd < 100); // 30
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) lib.exit(7);
    var info: abi.SignalfdSiginfo = .{};
    expect(lib.syscall(Sys.read, sfd, @intFromPtr(&info), @sizeOf(abi.SignalfdSiginfo)) == @sizeOf(abi.SignalfdSiginfo)); // 31
    expect(info.signo == SIGCHLD and info.code == abi.CLD.EXITED); // 32
    expect(info.pid == child and info.status == 7 and info.uid == 0); // 33
    expect(waitFor(child) == 7 << 8); // 34

    // One killed by a signal: CLD_KILLED, the signal as its status.
    const doomed = lib.syscall(Sys.fork, 0, 0, 0);
    if (doomed == 0) {
        _ = lib.syscall(Sys.kill, lib.syscall(Sys.getpid, 0, 0, 0), SIGTERM, 0);
        lib.exit(99);
    }
    expect(lib.syscall(Sys.read, sfd, @intFromPtr(&info), @sizeOf(abi.SignalfdSiginfo)) == @sizeOf(abi.SignalfdSiginfo)); // 35
    expect(info.signo == SIGCHLD and info.code == abi.CLD.KILLED and info.pid == doomed and info.status == SIGTERM); // 36
    expect(waitFor(doomed) == SIGTERM); // 37
    expect(lib.close(sfd) == 0); // 38
    expect(lib.syscall6(Sys.rt_sigprocmask, 1, @intFromPtr(&set), 0, 8, 0, 0) == 0); // 39: SIG_UNBLOCK
}
