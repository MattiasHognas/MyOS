//! `/test/fork`: new processes as Linux makes them. `fork` gives a child
//! with a copy of the memory (shared copy-on-write until one side writes)
//! and the same open files; `wait4` collects it
//! with its status, by process ID or any, waiting or not; a child that a
//! signal ended is reported as such; `vfork` holds the parent until the
//! child is gone; `clone` without `CLONE_THREAD` with a stack of its own;
//! the descendant limit. Exits with 0, or with the number of the first
//! failing check.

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

fn wait4(pid: i64, status: *i32, options: u64) u64 {
    return lib.syscall6(Sys.wait4, @bitCast(pid), @intFromPtr(status), options, 0, 0, 0);
}

fn exited(status: i32) ?u8 {
    return if (status & 0x7F == 0) @intCast((status >> 8) & 0xFF) else null;
}

fn signaled(status: i32) ?u8 {
    const sig = status & 0x7F;
    return if (sig != 0 and sig != 0x7F) @intCast(sig) else null;
}

var shared: u64 = 1;
var stack: [16 * 1024]u8 align(16) = undefined;

pub fn main() noreturn {
    const me = lib.syscall(Sys.getpid, 0, 0, 0);
    var status: i32 = 0;
    expect(wait4(-1, &status, 0) == lib.err(.CHILD), 1); // no children yet

    // fork: a copy of the memory; the parent's stays as it was.
    var pfd: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&pfd), 0, 0) == 0, 2);
    shared = 42;
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        // In the child: its own copy, the same pipe.
        if (shared != 42) lib.exit(100);
        shared = 7;
        if (lib.syscall(Sys.getppid, 0, 0, 0) != me) lib.exit(101);
        if (lib.syscall(Sys.getpid, 0, 0, 0) == me) lib.exit(102);
        _ = lib.syscall(Sys.write, @intCast(pfd[1]), @intFromPtr("hi"), 2);
        lib.exit(23);
    }
    expect(!lib.isError(child) and child != me, 3);
    var buf: [4]u8 = undefined;
    expect(lib.read(@intCast(pfd[0]), &buf) == 2 and buf[0] == 'h', 4); // through the shared pipe
    expect(wait4(@intCast(child), &status, 0) == child and exited(status) == 23, 5);
    expect(shared == 42, 6); // what the child wrote was its own
    expect(wait4(@intCast(child), &status, 0) == lib.err(.CHILD), 7); // collected once

    // One open file, one offset: what the child reads, the parent does
    // not read again.
    const motd = lib.open("/etc/motd");
    expect(!lib.isError(motd), 22);
    const reader = lib.syscall(Sys.fork, 0, 0, 0);
    if (reader == 0) {
        var three: [3]u8 = undefined;
        lib.exit(if (lib.read(motd, &three) == 3 and three[0] == 'W') 0 else 1);
    }
    expect(wait4(@intCast(reader), &status, 0) == reader and exited(status) == 0, 23);
    var rest: [4]u8 = undefined;
    expect(lib.read(motd, &rest) == 4 and std.mem.eql(u8, &rest, "come"), 24);
    expect(lib.syscall(Sys.lseek, motd, 0, 1) == 7, 25);
    _ = lib.close(motd);

    // WNOHANG, and "any child".
    const slow = lib.syscall(Sys.fork, 0, 0, 0);
    if (slow == 0) {
        _ = lib.read(@intCast(pfd[0]), &buf); // until the parent writes
        lib.exit(5);
    }
    expect(wait4(-1, &status, abi.WNOHANG) == 0, 8); // there, not ended
    _ = lib.syscall(Sys.write, @intCast(pfd[1]), @intFromPtr("go"), 1);
    expect(wait4(-1, &status, 0) == slow and exited(status) == 5, 9);

    // A child a signal ends; one the kernel kills for a fault.
    const victim = lib.syscall(Sys.fork, 0, 0, 0);
    if (victim == 0) {
        _ = lib.read(@intCast(pfd[0]), &buf); // waits for ever
        lib.exit(1);
    }
    expect(lib.syscall(Sys.kill, victim, 15, 0) == 0, 10); // SIGTERM
    expect(wait4(@intCast(victim), &status, 0) == victim and signaled(status) == 15, 11);
    const crash = lib.syscall(Sys.fork, 0, 0, 0);
    if (crash == 0) {
        @as(*volatile u8, @ptrFromInt(0x10)).* = 1;
        lib.exit(1);
    }
    expect(wait4(@intCast(crash), &status, 0) == crash and signaled(status) == 11, 12); // SIGSEGV

    // vfork: the parent goes on only once the child is gone.
    shared = 0;
    const vchild = lib.syscall(Sys.vfork, 0, 0, 0);
    if (vchild == 0) {
        // (Its own copy of memory here, unlike Linux: only the end shows.)
        for (0..20) |_| lib.yield();
        _ = lib.syscall(Sys.exit, 9, 0, 0);
        unreachable;
    }
    // Ended already: collected without waiting.
    expect(wait4(@intCast(vchild), &status, abi.WNOHANG) == vchild and exited(status) == 9, 13);

    // clone without CLONE_THREAD, on a stack of its own, with a signal
    // of choice on exit (ignored by default: SIGCHLD and SIGURG are).
    const top = @intFromPtr(&stack) + stack.len;
    // (In assembly: the child starts on the empty stack, so it must not
    // return from anything; it ends with status 4 at once.)
    const cloned = asm volatile (
        \\ mov $56, %%eax
        \\ syscall
        \\ test %%rax, %%rax
        \\ jnz 1f
        \\ mov $60, %%eax
        \\ mov $4, %%edi
        \\ syscall
        \\ ud2
        \\1:
        : [ret] "={rax}" (-> u64),
        : [flags] "{rdi}" (@as(u64, 23)), // SIGURG when it ends
          [stack] "{rsi}" (top),
          [ptid] "{rdx}" (@as(u64, 0)),
          [ctid] "{r10}" (@as(u64, 0)),
          [tls] "{r8}" (@as(u64, 0)),
        : .{ .rcx = true, .r11 = true, .memory = true });
    expect(!lib.isError(cloned), 14);
    expect(wait4(@intCast(cloned), &status, 0) == cloned and exited(status) == 4, 15);

    // What is refused.
    expect(lib.syscall6(Sys.clone, 0x400, 0, 0, 0, 0, 0) == lib.err(.INVAL), 16); // CLONE_FILES: not between processes
    expect(wait4(-1, &status, 0x100) == lib.err(.INVAL), 17);
    expect(lib.syscall6(Sys.wait4, @bitCast(@as(i64, -1)), 8, 0, 0, 0, 0) == lib.err(.CHILD), 18); // no child: before any write

    // Many children at once, collected in any order.
    var pids: [6]u64 = undefined;
    for (&pids, 0..) |*pid, i| {
        pid.* = lib.syscall(Sys.fork, 0, 0, 0);
        if (pid.* == 0) lib.exit(@intCast(30 + i));
        expect(!lib.isError(pid.*), 19);
    }
    var seen: u64 = 0;
    for (pids) |_| {
        const got = wait4(-1, &status, 0);
        for (pids, 0..) |pid, i| {
            if (pid == got and exited(status) == @as(u8, @intCast(30 + i))) seen |= @as(u64, 1) << @intCast(i);
        }
    }
    expect(seen == 0x3F, 20);
    expect(wait4(-1, &status, 0) == lib.err(.CHILD), 21);

    // An orphan: a child that ends before its own child goes to this
    // process (there is no init in the kernel's tests), which collects it.
    var opfd: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&opfd), 0, 0) == 0, 26);
    const middle = lib.syscall(Sys.fork, 0, 0, 0);
    if (middle == 0) {
        const grandchild = lib.syscall(Sys.fork, 0, 0, 0);
        if (grandchild == 0) {
            _ = lib.close(@intCast(opfd[1]));
            var b: [1]u8 = undefined;
            _ = lib.read(@intCast(opfd[0]), &b); // until the grandparent says
            // Adopted by now: its parent is the grandparent.
            lib.exit(if (lib.syscall(Sys.getppid, 0, 0, 0) == me) 60 else 61);
        }
        lib.exit(if (lib.isError(grandchild)) 1 else 0);
    }
    expect(wait4(@intCast(middle), &status, 0) == middle and exited(status) == 0, 27);
    _ = lib.syscall(Sys.write, @intCast(opfd[1]), @intFromPtr("x"), 1);
    _ = lib.close(@intCast(opfd[1]));
    _ = lib.close(@intCast(opfd[0]));
    expect(wait4(-1, &status, 0) != lib.err(.CHILD) and exited(status) == 60, 28); // the orphan, collected here

    // Process groups and sessions. Started by the kernel, this program
    // leads a session and a group of its own.
    expect(lib.syscall(Sys.getpgrp, 0, 0, 0) == me and lib.syscall(Sys.getpgid, 0, 0, 0) == me, 30);
    expect(lib.syscall(Sys.getsid, 0, 0, 0) == me, 31);
    expect(lib.syscall(Sys.setsid, 0, 0, 0) == lib.err(.PERM), 32); // leads a group already
    expect(lib.syscall(Sys.setpgid, 0, 0, 0) == lib.err(.PERM), 33); // a session leader stays where it is
    // A child moved into a group of its own, and ended through it.
    const g = lib.syscall(Sys.fork, 0, 0, 0);
    if (g == 0) {
        _ = lib.read(@intCast(pfd[0]), &buf); // waits for ever
        lib.exit(1);
    }
    expect(lib.syscall(Sys.getpgid, g, 0, 0) == me, 34); // inherited
    expect(lib.syscall(Sys.setpgid, g, 0, 0) == 0 and lib.syscall(Sys.getpgid, g, 0, 0) == g, 35);
    expect(lib.syscall(Sys.getsid, g, 0, 0) == me, 36); // the same session
    expect(lib.syscall(Sys.setpgid, g, 99999, 0) == lib.err(.PERM), 37); // no such group
    expect(lib.syscall(Sys.setpgid, 99999, 0, 0) == lib.err(.SRCH), 38); // not a child
    expect(wait4(0, &status, abi.WNOHANG) == lib.err(.CHILD), 39); // none in this group now
    expect(lib.syscall(Sys.kill, @bitCast(-@as(i64, @intCast(g))), 15, 0) == 0, 40);
    expect(wait4(-@as(i64, @intCast(g)), &status, 0) == g and signaled(status) == 15, 41);
    expect(lib.syscall(Sys.kill, @bitCast(-@as(i64, @intCast(g))), 15, 0) == lib.err(.SRCH), 42); // the group is gone
    // A child that starts a session of its own.
    const s1 = lib.syscall(Sys.fork, 0, 0, 0);
    if (s1 == 0) {
        const mine = lib.syscall(Sys.getpid, 0, 0, 0);
        if (lib.syscall(Sys.setsid, 0, 0, 0) != mine) lib.exit(50);
        if (lib.syscall(Sys.getsid, 0, 0, 0) != mine or lib.syscall(Sys.getpgrp, 0, 0, 0) != mine) lib.exit(51);
        lib.exit(52);
    }
    expect(wait4(@intCast(s1), &status, 0) == s1 and exited(status) == 52, 43);
    // The terminal's foreground group: this program's, as nobody set one.
    var fg: i32 = 0;
    expect(lib.syscall(Sys.ioctl, 0, 0x540F, @intFromPtr(&fg)) == 0 and fg == @as(i32, @intCast(me)), 44); // TIOCGPGRP

    // Copy-on-write: after a fork both share the pages until one of
    // them writes, and a write is never seen by the other.
    {
        const PAGE = 4096;
        const len = 3 * PAGE;
        const m = lib.syscall6(Sys.mmap, 0, len, 3, 0x22, @bitCast(@as(i64, -1)), 0); // rw, private anonymous
        expect(!lib.isError(m), 70);
        const pages: [*]volatile u64 = @ptrFromInt(m);
        for (0..3) |i| pages[i * PAGE / 8] = 0xA0 + i;
        // A page of a region that cannot be written, shared as well.
        const ro = lib.syscall6(Sys.mmap, 0, PAGE, 3, 0x22, @bitCast(@as(i64, -1)), 0);
        expect(!lib.isError(ro), 71);
        @as(*volatile u64, @ptrFromInt(ro)).* = 0x5A;
        expect(lib.syscall(Sys.mprotect, ro, PAGE, 1) == 0, 72);
        var sync: [2]i32 = undefined;
        expect(lib.syscall(Sys.pipe2, @intFromPtr(&sync), 0, 0) == 0, 73);
        const c = lib.syscall(Sys.fork, 0, 0, 0);
        if (c == 0) {
            if (pages[0] != 0xA0 or pages[PAGE / 8] != 0xA1) lib.exit(110);
            pages[0] = 0xB0; // its own copy
            if (pages[0] != 0xB0 or pages[PAGE / 8] != 0xA1) lib.exit(111);
            // Made writable after the fork: still not the parent's page.
            if (lib.syscall(Sys.mprotect, ro, PAGE, 3) != 0) lib.exit(112);
            @as(*volatile u64, @ptrFromInt(ro)).* = 0x5B;
            // The kernel writing into a shared page (read into it).
            if (lib.syscall(Sys.write, @intCast(sync[1]), @intFromPtr("xyz"), 3) != 3) lib.exit(113);
            var into: [*]u8 = @ptrFromInt(m + 2 * PAGE);
            if (lib.read(@intCast(sync[0]), into[0..3]) != 3 or into[0] != 'x') lib.exit(114);
            // The parent's write after the fork is not seen here.
            var go: [1]u8 = undefined;
            if (lib.read(@intCast(sync[0]), &go) != 1) lib.exit(115);
            if (pages[PAGE / 8] != 0xA1) lib.exit(116);
            lib.exit(0);
        }
        expect(!lib.isError(c), 74);
        pages[PAGE / 8] = 0xC1; // the parent writes one the child has not
        // Let the child read its own three bytes first, then tell it.
        var settle: lib.abi.TimeSpec = .{ .sec = 0, .nsec = 20_000_000 };
        _ = lib.syscall(Sys.nanosleep, @intFromPtr(&settle), 0, 0);
        expect(lib.syscall(Sys.write, @intCast(sync[1]), @intFromPtr("g"), 1) == 1, 75);
        expect(wait4(@intCast(c), &status, 0) == c and exited(status) == 0, 76);
        expect(pages[0] == 0xA0 and pages[PAGE / 8] == 0xC1, 77); // the child's writes stay its own
        expect(@as(u32, @truncate(pages[2 * PAGE / 8])) == 0xA2, 78);
        expect(@as(*volatile u64, @ptrFromInt(ro)).* == 0x5A, 79);
        // Alone with the pages now: a write keeps working.
        pages[0] = 0xD0;
        expect(pages[0] == 0xD0, 80);
        _ = lib.syscall(Sys.close, @intCast(sync[0]), 0, 0);
        _ = lib.syscall(Sys.close, @intCast(sync[1]), 0, 0);
        _ = lib.syscall(Sys.munmap, m, len, 0);
        _ = lib.syscall(Sys.munmap, ro, PAGE, 0);

        // CLONE_CHILD_SETTID writes into the child's copy only.
        const settid = struct {
            var tid: u32 = 0;
        };
        settid.tid = 0;
        const c2 = lib.syscall6(Sys.clone, 0x1000000 | 17, 0, 0, @intFromPtr(&settid.tid), 0, 0); // CHILD_SETTID | SIGCHLD
        if (c2 == 0) lib.exit(if (settid.tid == @as(u32, @truncate(lib.syscall(Sys.gettid, 0, 0, 0)))) 0 else 117);
        expect(!lib.isError(c2), 81);
        expect(wait4(@intCast(c2), &status, 0) == c2 and exited(status) == 0, 82);
        expect(settid.tid == 0, 83);
    }

    // waitid: what wait4 says, in a siginfo; WNOWAIT leaves it there.
    {
        var info: [128]u8 = undefined;
        const W_EXITED = 4;
        const W_NOWAIT = 0x0100_0000;
        const W_NOHANG = 1;
        const field = struct {
            fn at(siginfo: *const [128]u8, off: usize) i32 {
                return std.mem.readInt(i32, siginfo[off..][0..4], .little);
            }
        }.at;
        expect(lib.syscall6(Sys.waitid, 0, 0, @intFromPtr(&info), 0, 0, 0) == lib.err(.INVAL), 84); // nothing asked for
        expect(lib.syscall6(Sys.waitid, 3, 0, @intFromPtr(&info), W_EXITED, 0, 0) == lib.err(.BADF), 85); // P_PIDFD of what is no pidfd
        const c = lib.syscall(Sys.fork, 0, 0, 0);
        if (c == 0) lib.exit(5);
        expect(lib.syscall6(Sys.waitid, 1, c, @intFromPtr(&info), W_EXITED | W_NOWAIT, 0, 0) == 0, 86);
        expect(field(&info, 0) == 17 and field(&info, 8) == 1 and field(&info, 16) == @as(i32, @intCast(c)) and field(&info, 24) == 5, 87); // SIGCHLD, CLD_EXITED
        @memset(&info, 0xAA);
        expect(lib.syscall6(Sys.waitid, 0, 0, @intFromPtr(&info), W_EXITED, 0, 0) == 0 and field(&info, 16) == @as(i32, @intCast(c)), 88); // still there: collected now
        expect(wait4(@intCast(c), &status, 0) == lib.err(.CHILD), 89);
        // A running child: WNOHANG says nothing is ready with si_pid 0.
        const spinner = lib.syscall(Sys.fork, 0, 0, 0);
        if (spinner == 0) while (true) {
            _ = lib.syscall(Sys.sched_yield, 0, 0, 0);
        };
        @memset(&info, 0xAA);
        expect(lib.syscall6(Sys.waitid, 1, spinner, @intFromPtr(&info), W_EXITED | W_NOHANG, 0, 0) == 0 and field(&info, 16) == 0, 90);
        _ = lib.syscall(Sys.kill, spinner, 9, 0);
        expect(lib.syscall6(Sys.waitid, 1, spinner, @intFromPtr(&info), W_EXITED, 0, 0) == 0, 91);
        expect(field(&info, 8) == 2 and field(&info, 24) == 9, 92); // CLD_KILLED by SIGKILL
        // `__WALL` (children of every kind, as `sudo` waits for its
        // command): the same children here, by both calls.
        const all1 = lib.syscall(Sys.fork, 0, 0, 0);
        if (all1 == 0) lib.exit(6);
        expect(wait4(@intCast(all1), &status, abi.WALL | abi.WUNTRACED) == all1 and status == 6 << 8, 240);
        const all2 = lib.syscall(Sys.fork, 0, 0, 0);
        if (all2 == 0) lib.exit(7);
        expect(lib.syscall6(Sys.waitid, 1, all2, @intFromPtr(&info), W_EXITED | abi.WALL, 0, 0) == 0 and field(&info, 24) == 7, 241);
        expect(wait4(-1, &status, 0x8000_0000) == lib.err(.INVAL), 242); // `__WCLONE`: no such children
    }

    // getrusage: CPU time and memory, its own and its children's (user
    // and system time together: they are apart in `/test/cputime`).
    {
        var ru: abi.RUsage = .{};
        // Until the process has run for `n` ms more by the kernel's own
        // count, which is what the checks below go by: by the clock, a
        // process that shares its CPU (two copies at once, a busy host)
        // has run for less than the time that passed.
        const burn = struct {
            fn micros() i64 {
                var u: abi.RUsage = .{};
                _ = lib.syscall(Sys.getrusage, 0, @intFromPtr(&u), 0);
                return u.utime.sec * 1_000_000 + u.utime.usec + u.stime.sec * 1_000_000 + u.stime.usec;
            }
            fn ms(n: i64) void {
                const from = micros();
                while (micros() - from < n * 1000) {}
            }
        };
        burn.ms(30);
        expect(lib.syscall(Sys.getrusage, 0, @intFromPtr(&ru), 0) == 0, 93);
        expect(ru.utime.sec * 1_000_000 + ru.utime.usec + ru.stime.sec * 1_000_000 + ru.stime.usec >= 20_000 and ru.maxrss > 0, 94);
        expect(lib.syscall(Sys.getrusage, 1, @intFromPtr(&ru), 0) == 0, 95); // RUSAGE_THREAD
        expect(lib.syscall(Sys.getrusage, 5, @intFromPtr(&ru), 0) == lib.err(.INVAL), 96);
        const before_children = blk: {
            _ = lib.syscall(Sys.getrusage, @bitCast(@as(i64, -1)), @intFromPtr(&ru), 0);
            break :blk ru.utime.sec * 1_000_000 + ru.utime.usec + ru.stime.sec * 1_000_000 + ru.stime.usec;
        };
        const worker = lib.syscall(Sys.fork, 0, 0, 0);
        if (worker == 0) {
            burn.ms(30);
            lib.exit(0);
        }
        expect(wait4(@intCast(worker), &status, 0) == worker, 97);
        expect(lib.syscall(Sys.getrusage, @bitCast(@as(i64, -1)), @intFromPtr(&ru), 0) == 0, 98);
        expect(ru.utime.sec * 1_000_000 + ru.utime.usec + ru.stime.sec * 1_000_000 + ru.stime.usec >= before_children + 20_000, 99);
    }

    // Nice values: kept and told, not used by the scheduler.
    expect(lib.syscall(Sys.getpriority, 0, 0, 0) == 20, 100); // nice 0, in the call's form
    expect(lib.syscall(Sys.setpriority, 0, 0, 5) == 0 and lib.syscall(Sys.getpriority, 0, 0, 0) == 15, 101);
    expect(lib.syscall(Sys.setpriority, 0, 0, 100) == 0 and lib.syscall(Sys.getpriority, 0, me, 0) == 1, 102); // clamped to 19
    expect(lib.syscall(Sys.getpriority, 0, 999_999, 0) == lib.err(.SRCH), 103);
    expect(lib.syscall(Sys.getpriority, 2, 0, 0) == lib.err(.INVAL), 104); // PRIO_USER
    _ = lib.syscall(Sys.setpriority, 0, 0, 0);

    // Limits (prlimit64, getrlimit, setrlimit), in a child so that
    // this process keeps its own; the child's are inherited.
    const RLIMIT_DATA = 2;
    const RLIMIT_CORE = 4;
    const RLIMIT_NOFILE = 7;
    const INF = lib.abi.RLIM_INFINITY;
    var mine: lib.abi.RLimit = undefined;
    expect(lib.syscall(Sys.getrlimit, RLIMIT_DATA, @intFromPtr(&mine), 0) == 0, 60);
    expect(mine.cur != 0 and mine.cur % 4096 == 0 and mine.cur <= mine.max, 61);
    const lim = lib.syscall(Sys.fork, 0, 0, 0);
    if (lim == 0) {
        var r: lib.abi.RLimit = undefined;
        // Inherited.
        if (lib.syscall(Sys.getrlimit, RLIMIT_DATA, @intFromPtr(&r), 0) != 0 or r.cur != mine.cur) lib.exit(70);
        // Without CAP_SYS_RESOURCE (user 0 has it, and raises a ceiling
        // with it), as any other user is: out of the effective set.
        var h: lib.abi.CapHeader = .{ .version = lib.abi.CAP_VERSION.V3, .pid = 0 };
        const all: u64 = (1 << 41) - 1;
        const eff = all & ~(@as(u64, 1) << 24);
        const d = [2]lib.abi.CapData{
            .{ .effective = @truncate(eff), .permitted = @truncate(all), .inheritable = 0 },
            .{ .effective = @truncate(eff >> 32), .permitted = @truncate(all >> 32), .inheritable = 0 },
        };
        if (lib.syscall(Sys.capset, @intFromPtr(&h), @intFromPtr(&d), 0) != 0) lib.exit(86);
        // Descriptors: lowered, then up to the ceiling, never above it.
        var nofile: lib.abi.RLimit = .{ .cur = 8, .max = 32 };
        if (lib.syscall(Sys.setrlimit, RLIMIT_NOFILE, @intFromPtr(&nofile), 0) != 0) lib.exit(71);
        var opened: u64 = 0;
        while (opened < 20) : (opened += 1) {
            if (lib.isError(lib.open("/etc/motd"))) break;
        }
        if (lib.open("/etc/motd") != lib.err(.MFILE) or opened >= 8) lib.exit(72); // at most 8 descriptors
        nofile = .{ .cur = 32, .max = 32 };
        if (lib.syscall(Sys.setrlimit, RLIMIT_NOFILE, @intFromPtr(&nofile), 0) != 0) lib.exit(73);
        if (lib.isError(lib.open("/etc/motd"))) lib.exit(74);
        nofile = .{ .cur = 32, .max = 64 };
        if (lib.syscall(Sys.setrlimit, RLIMIT_NOFILE, @intFromPtr(&nofile), 0) != lib.err(.PERM)) lib.exit(75); // above the ceiling
        nofile = .{ .cur = 33, .max = 32 };
        if (lib.syscall(Sys.setrlimit, RLIMIT_NOFILE, @intFromPtr(&nofile), 0) != lib.err(.INVAL)) lib.exit(76);
        // Old and new in one call.
        var before: lib.abi.RLimit = undefined;
        nofile = .{ .cur = 16, .max = 32 };
        if (lib.syscall6(Sys.prlimit64, 0, RLIMIT_NOFILE, @intFromPtr(&nofile), @intFromPtr(&before), 0, 0) != 0 or before.cur != 32) lib.exit(77);
        // A resource that is not enforced is kept as set.
        var core: lib.abi.RLimit = .{ .cur = 0, .max = 0 };
        if (lib.syscall(Sys.setrlimit, RLIMIT_CORE, @intFromPtr(&core), 0) != 0) lib.exit(78);
        core = .{ .cur = 1, .max = 1 };
        if (lib.syscall(Sys.getrlimit, RLIMIT_CORE, @intFromPtr(&core), 0) != 0 or core.cur != 0 or core.max != 0) lib.exit(79);
        if (lib.syscall(Sys.getrlimit, 16, @intFromPtr(&core), 0) != lib.err(.INVAL)) lib.exit(80);
        if (lib.syscall6(Sys.prlimit64, 99999, RLIMIT_CORE, 0, @intFromPtr(&core), 0, 0) != lib.err(.SRCH)) lib.exit(81);
        // Memory: 4 MiB, and then a 16 MiB mapping touched page by page
        // is this process's end.
        var data: lib.abi.RLimit = .{ .cur = 4 << 20, .max = 4 << 20 };
        if (lib.syscall(Sys.setrlimit, RLIMIT_DATA, @intFromPtr(&data), 0) != 0) lib.exit(82);
        data = .{ .cur = INF, .max = INF };
        if (lib.syscall(Sys.setrlimit, RLIMIT_DATA, @intFromPtr(&data), 0) != lib.err(.PERM)) lib.exit(83);
        const big = lib.mmap(0, 16 << 20, lib.abi.PROT.READ | lib.abi.PROT.WRITE, lib.abi.MAP.PRIVATE | lib.abi.MAP.ANONYMOUS);
        if (lib.isError(big)) lib.exit(84);
        var at: u64 = 0;
        while (at < 16 << 20) : (at += 4096) @as(*volatile u8, @ptrFromInt(big + at)).* = 1;
        lib.exit(85); // not reached
    }
    expect(wait4(@intCast(lim), &status, 0) == lim and signaled(status) == 11, 62); // killed at its memory limit (a fault it cannot handle)
    var after: lib.abi.RLimit = undefined;
    expect(lib.syscall(Sys.getrlimit, RLIMIT_DATA, @intFromPtr(&after), 0) == 0 and after.cur == mine.cur, 63); // its own are as they were

    _ = lib.close(@intCast(pfd[0]));
    _ = lib.close(@intCast(pfd[1]));
    lib.exit(0);
}
