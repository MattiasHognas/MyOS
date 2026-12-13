//! `/test/pidfd`: descriptors that refer to a process, as Linux 6.1's.
//! `pidfd_open` and its errors (a thread that is not a process's first,
//! no such process, flags); the descriptor close-on-exec, readable and
//! writable, `anon_inode:[pidfd]` in `/proc/self/fd`, nothing to read or
//! write; `poll` and `epoll` see it readable once the child has ended,
//! and a `poll` that waits is woken by the end; `waitid(P_PIDFD)` with
//! `WNOHANG`, `WNOWAIT`, `PIDFD_NONBLOCK` (`EAGAIN`), and `ECHILD` for
//! what is not a child or was collected; `pidfd_send_signal` with and
//! without a `siginfo`, its rules for one, `kill`'s rule of who may
//! signal whom, a zombie taking it, `ESRCH` once collected while a later
//! child goes on; `CLONE_PIDFD` through `clone` and `clone3` (with
//! `CLONE_VFORK` on a stack of its own, as glibc's `pidfd_spawn`), the
//! child without that descriptor, `EFAULT` making no child, and what is
//! refused. Exits with 0, or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

const P_PIDFD = 3;
const W_EXITED = 4;
const W_NOHANG = 1;
const W_NOWAIT = 0x0100_0000;
const SIGTERM = 15;
const SIGKILL = 9;
const SIGCHLD = 17;
const CLONE_PIDFD = 0x1000;
const CLONE_PARENT_SETTID = 0x100000;
const CLONE_DETACHED = 0x400000;
const CLONE_VM = 0x100;
const CLONE_VFORK = 0x4000;
const CLONE_SIGHAND = 0x800;
const CLONE_THREAD = 0x10000;
const SI_QUEUE = -1;

/// `siginfo_t`: what `pidfd_send_signal` takes (128 bytes).
const SigInfo = extern struct {
    signo: i32 = 0,
    errno: i32 = 0,
    code: i32 = 0,
    _pad: i32 = 0,
    rest: [112]u8 = @splat(0),
};

fn pidfdOpen(pid: u64, flags: u64) u64 {
    return lib.syscall(Sys.pidfd_open, pid, flags, 0);
}

fn send(fd: u64, sig: u64, info: ?*const SigInfo, flags: u64) u64 {
    return lib.syscall6(Sys.pidfd_send_signal, fd, sig, if (info) |i| @intFromPtr(i) else 0, flags, 0, 0);
}

fn waitid(fd: u64, info: *[128]u8, options: u64) u64 {
    return lib.syscall6(Sys.waitid, P_PIDFD, fd, @intFromPtr(info), options, 0, 0);
}

fn field(info: *const [128]u8, off: usize) i32 {
    return std.mem.readInt(i32, info[off..][0..4], .little);
}

fn pollIn(fd: u64, timeout_ms: i64) struct { n: u64, revents: i16 } {
    var pfd = [_]abi.PollFd{.{ .fd = @intCast(fd), .events = abi.POLL.IN | abi.POLL.OUT, .revents = 0 }};
    const n = lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, @bitCast(timeout_ms));
    return .{ .n = n, .revents = pfd[0].revents };
}

/// A child that waits until a byte comes on `pipe_r` (or the pipe is
/// closed), then ends with `code`.
fn waitingChild(pipe_r: i32, code: u64) u64 {
    const c = lib.syscall(Sys.fork, 0, 0, 0);
    if (c == 0) {
        var b: [1]u8 = undefined;
        _ = lib.read(@intCast(pipe_r), &b);
        lib.exit(code);
    }
    return c;
}

fn sleepMs(ms: u64) void {
    var ts: abi.TimeSpec = .{ .sec = 0, .nsec = @intCast(ms * 1_000_000) };
    _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
}

var thread_stack: [4096]u8 align(16) = undefined;
var vfork_stack: [4096]u8 align(16) = undefined;

pub fn main() noreturn {
    const me = lib.syscall(Sys.getpid, 0, 0, 0);
    var info: [128]u8 = undefined;
    var status: i32 = 0;

    // pidfd_open's errors.
    expect(pidfdOpen(me, 1) == lib.err(.INVAL), 1); // a flag of none
    expect(pidfdOpen(0, 0) == lib.err(.INVAL), 2);
    expect(pidfdOpen(0xFFFF_FFFF, 0) == lib.err(.INVAL), 3); // -1
    expect(pidfdOpen(0x7FFF_FFF0, 0) == lib.err(.SRCH), 4);
    // A thread that is not the first: EINVAL. (It waits for a signal for
    // as long as the process lives.)
    var tid: u32 = 0;
    const made = asm volatile (
        \\ mov $56, %%eax
        \\ syscall
        \\ test %%rax, %%rax
        \\ jnz 1f
        \\2:
        \\ mov $34, %%eax
        \\ syscall
        \\ jmp 2b
        \\1:
        : [ret] "={rax}" (-> u64),
        : [flags] "{rdi}" (@as(u64, CLONE_VM | CLONE_SIGHAND | CLONE_THREAD | CLONE_PARENT_SETTID)),
          [stack] "{rsi}" (@intFromPtr(&thread_stack) + thread_stack.len),
          [ptid] "{rdx}" (@intFromPtr(&tid)),
          [ctid] "{r10}" (@as(u64, 0)),
          [tls] "{r8}" (@as(u64, 0)),
        : .{ .rcx = true, .r11 = true, .memory = true });
    expect(!lib.isError(made) and made == tid and tid != me, 5);
    expect(pidfdOpen(tid, 0) == lib.err(.INVAL), 6);

    // The caller's own: not a child to wait for, but one it may signal
    // with any siginfo (its first thread sends).
    const self_fd = pidfdOpen(me, 0);
    expect(!lib.isError(self_fd), 7);
    expect(waitid(self_fd, &info, W_EXITED | W_NOHANG) == lib.err(.CHILD), 8);
    var own: SigInfo = .{ .signo = 0, .code = 0 }; // SI_USER: what the kernel says
    expect(send(self_fd, 0, &own, 0) == 0, 9);
    _ = lib.close(self_fd);

    // A child, and a descriptor for it.
    var pipe: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&pipe), 0, 0) == 0, 10);
    const child = waitingChild(pipe[0], 7);
    expect(!lib.isError(child), 11);
    const fd = pidfdOpen(child, 0);
    expect(!lib.isError(fd), 12);
    expect(lib.syscall(Sys.fcntl, fd, 1, 0) == 1, 13); // F_GETFD: close-on-exec
    expect(lib.syscall(Sys.fcntl, fd, 3, 0) == abi.O.RDWR, 14); // F_GETFL
    var buf: [64]u8 = undefined;
    expect(lib.read(fd, &buf) == lib.err(.INVAL), 15);
    expect(lib.syscall(Sys.write, fd, @intFromPtr(&buf), 1) == lib.err(.INVAL), 16);
    var path_buf: [32]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/self/fd/{d}\x00", .{fd}) catch unreachable;
    const n = lib.syscall(Sys.readlink, @intFromPtr(path.ptr), @intFromPtr(&buf), buf.len);
    expect(!lib.isError(n) and std.mem.eql(u8, buf[0..n], "anon_inode:[pidfd]"), 17);
    // A second one, nonblocking; both refer to the one process.
    const nb = pidfdOpen(child, abi.PIDFD_NONBLOCK);
    expect(!lib.isError(nb) and nb != fd, 18);
    expect(lib.syscall(Sys.fcntl, nb, 3, 0) == abi.O.RDWR | abi.O.NONBLOCK, 19);

    // Alive: not readable, nothing to collect.
    const alive = pollIn(fd, 0);
    expect(alive.n == 0 and alive.revents == 0, 20);
    @memset(&info, 0xAA);
    expect(waitid(fd, &info, W_EXITED | W_NOHANG) == 0 and field(&info, 16) == 0, 21);
    expect(waitid(nb, &info, W_EXITED) == lib.err(.AGAIN), 22); // as if WNOHANG
    const ep = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    expect(!lib.isError(ep), 23);
    const ev: abi.EpollEvent = .{ .events = abi.EPOLL.IN, .data = 99 };
    expect(lib.syscall6(Sys.epoll_ctl, ep, abi.EPOLL.CTL_ADD, fd, @intFromPtr(&ev), 0, 0) == 0, 24);
    var evs: [2]abi.EpollEvent = undefined;
    expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&evs), 2, 0, 0, 0) == 0, 25);
    expect(send(fd, 0, null, 0) == 0, 26); // signal 0: only asks

    // It ends: readable to poll and epoll, a zombie a signal reaches.
    expect(lib.syscall(Sys.write, @intCast(pipe[1]), @intFromPtr("x"), 1) == 1, 27);
    const ended = pollIn(fd, 5000);
    expect(ended.n == 1 and ended.revents == abi.POLL.IN, 28); // no POLLOUT, no POLLHUP
    expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&evs), 2, 5000, 0, 0) == 1 and evs[0].data == 99 and evs[0].events == abi.EPOLL.IN, 29);
    expect(send(fd, SIGTERM, null, 0) == 0, 30); // a zombie: no error, nothing done
    // Collected through it, left first and then taken.
    @memset(&info, 0);
    expect(waitid(fd, &info, W_EXITED | W_NOWAIT) == 0, 31);
    expect(field(&info, 0) == SIGCHLD and field(&info, 8) == abi.CLD.EXITED and field(&info, 16) == @as(i32, @intCast(child)) and field(&info, 24) == 7, 32);
    expect(waitid(nb, &info, W_EXITED) == 0 and field(&info, 16) == @as(i32, @intCast(child)), 33);
    // Collected: gone for every call, readable still.
    expect(waitid(fd, &info, W_EXITED) == lib.err(.CHILD), 34);
    expect(send(fd, SIGTERM, null, 0) == lib.err(.SRCH), 35);
    expect(send(fd, 0, null, 0) == lib.err(.SRCH), 36);
    expect(pidfdOpen(child, 0) == lib.err(.SRCH), 37);
    expect(pollIn(fd, 0).revents == abi.POLL.IN, 39);
    // A later child: never the earlier one's descriptor's.
    var pipe2: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&pipe2), 0, 0) == 0, 40);
    const later = waitingChild(pipe2[0], 8);
    expect(!lib.isError(later) and later != child, 41);
    expect(send(fd, SIGKILL, null, 0) == lib.err(.SRCH), 42);
    const later_fd = pidfdOpen(later, 0);
    expect(!lib.isError(later_fd), 43);
    expect(pollIn(later_fd, 0).n == 0, 44); // still there
    _ = lib.close(fd);
    _ = lib.close(nb);
    _ = lib.close(ep);

    // pidfd_send_signal's errors, on a child that is there.
    expect(send(later_fd, SIGTERM, null, 1) == lib.err(.INVAL), 45); // flags
    expect(send(@intCast(pipe2[1]), SIGTERM, null, 0) == lib.err(.BADF), 46); // no pidfd
    expect(send(900, SIGTERM, null, 0) == lib.err(.BADF), 47); // not open
    expect(send(later_fd, 100, null, 0) == lib.err(.INVAL), 48); // no such signal
    expect(lib.syscall6(Sys.pidfd_send_signal, later_fd, SIGTERM, 8, 0, 0, 0) == lib.err(.FAULT), 49);
    var given: SigInfo = .{ .signo = SIGKILL, .code = SI_QUEUE };
    expect(send(later_fd, SIGTERM, &given, 0) == lib.err(.INVAL), 50); // si_signo is not sig
    given = .{ .signo = SIGTERM, .code = 0 }; // SI_USER, claimed for another
    expect(send(later_fd, SIGTERM, &given, 0) == lib.err(.PERM), 51);
    given.code = -6; // SI_TKILL
    expect(send(later_fd, SIGTERM, &given, 0) == lib.err(.PERM), 52);
    expect(pollIn(later_fd, 0).n == 0, 53); // none of those reached it
    // Who may signal whom: kill's rule. Another user's process refuses
    // (the descriptor inherited by a child that drops to user 1000).
    const dropper = lib.syscall(Sys.fork, 0, 0, 0);
    if (dropper == 0) {
        if (lib.syscall(Sys.setresuid, 1000, 1000, 1000) != 0) lib.exit(1);
        if (send(later_fd, SIGTERM, null, 0) != lib.err(.PERM)) lib.exit(2);
        if (send(later_fd, 0, null, 0) != lib.err(.PERM)) lib.exit(3);
        lib.exit(0);
    }
    expect(lib.syscall6(Sys.wait4, dropper, @intFromPtr(&status), 0, 0, 0, 0) == dropper and status == 0, 54);
    expect(pollIn(later_fd, 0).n == 0, 55);
    // With a siginfo a program may give (SI_QUEUE): it ends the child.
    given = .{ .signo = SIGTERM, .code = SI_QUEUE };
    expect(send(later_fd, SIGTERM, &given, 0) == 0, 56);
    expect(pollIn(later_fd, 5000).n == 1, 57);
    expect(waitid(later_fd, &info, W_EXITED) == 0 and field(&info, 8) == abi.CLD.KILLED and field(&info, 24) == SIGTERM, 58);
    _ = lib.close(later_fd);
    _ = lib.close(@intCast(pipe[0]));
    _ = lib.close(@intCast(pipe[1]));
    _ = lib.close(@intCast(pipe2[0]));
    _ = lib.close(@intCast(pipe2[1]));

    // A poll that waits is woken by the end, as GLib's child watch waits.
    const slow = lib.syscall(Sys.fork, 0, 0, 0);
    if (slow == 0) {
        sleepMs(30);
        lib.exit(5);
    }
    const slow_fd = pidfdOpen(slow, 0);
    expect(!lib.isError(slow_fd), 59);
    const woke = pollIn(slow_fd, 10_000);
    expect(woke.n == 1 and woke.revents == abi.POLL.IN, 60);
    expect(waitid(slow_fd, &info, W_EXITED | W_NOHANG) == 0 and field(&info, 16) == @as(i32, @intCast(slow)) and field(&info, 24) == 5, 61);
    _ = lib.close(slow_fd);
    // Signalled through it while it waits.
    const sleeper = lib.syscall(Sys.fork, 0, 0, 0);
    if (sleeper == 0) while (true) {
        _ = lib.syscall(Sys.pause, 0, 0, 0);
    };
    const sleeper_fd = pidfdOpen(sleeper, 0);
    expect(!lib.isError(sleeper_fd) and send(sleeper_fd, SIGKILL, null, 0) == 0, 62);
    expect(waitid(sleeper_fd, &info, W_EXITED) == 0 and field(&info, 8) == abi.CLD.KILLED and field(&info, 24) == SIGKILL, 63);
    _ = lib.close(sleeper_fd);

    // CLONE_PIDFD through clone: the number where the parent's thread ID
    // would go; the child does not have that descriptor.
    var pidfd_out: i32 = -1;
    const lowest = lib.syscall(Sys.dup, 0, 0, 0); // the lowest free descriptor
    expect(!lib.isError(lowest), 64);
    _ = lib.close(lowest);
    const c1 = lib.syscall6(Sys.clone, CLONE_PIDFD | SIGCHLD, 0, @intFromPtr(&pidfd_out), 0, 0, 0);
    if (c1 == 0) lib.exit(if (lib.syscall(Sys.fcntl, @intCast(pidfd_out), 1, 0) == lib.err(.BADF)) 11 else 12);
    expect(!lib.isError(c1) and pidfd_out == @as(i32, @intCast(lowest)), 65);
    const cfd: u64 = @intCast(pidfd_out);
    expect(lib.syscall(Sys.fcntl, cfd, 1, 0) == 1, 66);
    expect(pollIn(cfd, 5000).n == 1, 67);
    expect(waitid(cfd, &info, W_EXITED) == 0 and field(&info, 16) == @as(i32, @intCast(c1)) and field(&info, 24) == 11, 68);
    _ = lib.close(cfd);
    // Refused: with CLONE_PARENT_SETTID (the same argument), for a
    // thread, with CLONE_DETACHED; a bad address makes no child and keeps
    // no descriptor.
    expect(lib.syscall6(Sys.clone, CLONE_PIDFD | CLONE_PARENT_SETTID | SIGCHLD, 0, @intFromPtr(&pidfd_out), 0, 0, 0) == lib.err(.INVAL), 69);
    expect(lib.syscall6(Sys.clone, CLONE_PIDFD | CLONE_VM | CLONE_SIGHAND | CLONE_THREAD, @intFromPtr(&thread_stack) + 2048, @intFromPtr(&pidfd_out), 0, 0, 0) == lib.err(.INVAL), 70);
    expect(lib.syscall6(Sys.clone, CLONE_PIDFD | CLONE_DETACHED | SIGCHLD, 0, @intFromPtr(&pidfd_out), 0, 0, 0) == lib.err(.INVAL), 71);
    expect(lib.syscall6(Sys.clone, CLONE_PIDFD | SIGCHLD, 0, 8, 0, 0, 0) == lib.err(.FAULT), 72);
    expect(lib.syscall6(Sys.wait4, @bitCast(@as(i64, -1)), @intFromPtr(&status), W_NOHANG, 0, 0, 0) == lib.err(.CHILD), 73);
    const after = lib.syscall(Sys.dup, 0, 0, 0);
    expect(after == lowest, 74); // the descriptor it had was given back
    _ = lib.close(after);

    // clone3, as glibc's pidfd_spawn: CLONE_VM | CLONE_VFORK on a stack
    // of its own, the child ending at once (in assembly: it runs on that
    // stack, which it must not return on).
    pidfd_out = -1;
    const args: abi.CloneArgs = .{
        .flags = CLONE_PIDFD | CLONE_VM | CLONE_VFORK,
        .pidfd = @intFromPtr(&pidfd_out),
        .child_tid = 0,
        .parent_tid = 0,
        .exit_signal = SIGCHLD,
        .stack = @intFromPtr(&vfork_stack),
        .stack_size = vfork_stack.len,
        .tls = 0,
    };
    const c3 = asm volatile (
        \\ mov $435, %%eax
        \\ syscall
        \\ test %%rax, %%rax
        \\ jnz 1f
        \\ mov $60, %%eax
        \\ mov $13, %%edi
        \\ syscall
        \\ ud2
        \\1:
        : [ret] "={rax}" (-> u64),
        : [args] "{rdi}" (@intFromPtr(&args)),
          [size] "{rsi}" (@as(u64, @sizeOf(abi.CloneArgs))),
        : .{ .rcx = true, .r11 = true, .memory = true });
    expect(!lib.isError(c3) and pidfd_out >= 0, 75);
    const c3fd: u64 = @intCast(pidfd_out);
    expect(lib.syscall(Sys.fcntl, c3fd, 1, 0) == 1, 76);
    expect(pollIn(c3fd, 5000).n == 1, 77); // ended already: vfork waited
    expect(waitid(c3fd, &info, W_EXITED) == 0 and field(&info, 16) == @as(i32, @intCast(c3)) and field(&info, 24) == 13, 78);
    _ = lib.close(c3fd);
    // clone3 refuses CLONE_PARENT_SETTID at the same address, and a
    // pidfd for a thread.
    var bad = args;
    bad.flags = CLONE_PIDFD | CLONE_PARENT_SETTID;
    bad.parent_tid = bad.pidfd;
    expect(lib.syscall(Sys.clone3, @intFromPtr(&bad), @sizeOf(abi.CloneArgs), 0) == lib.err(.INVAL), 79);
    bad = args;
    bad.flags = CLONE_PIDFD | CLONE_VM | CLONE_SIGHAND | CLONE_THREAD;
    bad.exit_signal = 0;
    expect(lib.syscall(Sys.clone3, @intFromPtr(&bad), @sizeOf(abi.CloneArgs), 0) == lib.err(.INVAL), 80);
    expect(lib.syscall6(Sys.wait4, @bitCast(@as(i64, -1)), @intFromPtr(&status), W_NOHANG, 0, 0, 0) == lib.err(.CHILD), 81);

    // waitid(P_PIDFD) of what is no pidfd.
    expect(waitid(0, &info, W_EXITED) == lib.err(.BADF), 82);
    expect(waitid(900, &info, W_EXITED) == lib.err(.BADF), 83);
    expect(lib.syscall6(Sys.waitid, P_PIDFD, 0xFFFF_FFFF, @intFromPtr(&info), W_EXITED, 0, 0) == lib.err(.INVAL), 84);

    _ = lib.syscall(Sys.exit_group, 0, 0, 0); // the thread that waits ends with it
    unreachable;
}
