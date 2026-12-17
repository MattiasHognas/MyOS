//! `/test/cputime`: CPU time as a program sees it, each against a loop of
//! known length: the two CPU-time clocks (a busy loop makes them advance
//! by about its time, a sleep by almost nothing), the clock of another
//! thread and of a process by its ID (`pthread_getcpuclockid`,
//! `clock_getcpuclockid`), user and system time apart (`getrusage`,
//! `times`, `/proc/self/stat`) and a child's after `wait4`, the timers
//! that count CPU time (`ITIMER_VIRTUAL`, `ITIMER_PROF`) and
//! `RLIMIT_CPU` (`SIGXCPU`, then `SIGKILL` at the hard limit).
//!
//! The bounds are wide: a host that holds a virtual CPU up makes its wall
//! time longer, never its CPU time shorter than what the kernel counted.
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

const SIGKILL = 9;
const SIGXCPU = 24;
const SIGVTALRM = 26;
const SIGPROF = 27;
const SA_SIGINFO = 0x4;
const SA_RESTORER = 0x0400_0000;
const RLIMIT_CPU = 0;
const MS: u64 = 1_000_000;

comptime {
    asm (
        \\.section .text
        \\.global cputime_restorer
        \\cputime_restorer:
        \\  mov $15, %eax
        \\  syscall
        \\  ud2
    );
}
extern fn cputime_restorer() callconv(.c) void;

// clone_raw(flags: rdi, stack: rsi, ptid: rdx, ctid: rcx, tls: r8) -> tid.
// The new thread finds its argument and its function at the top of its
// stack, calls the function, and exits (itself only).
comptime {
    asm (
        \\.section .text
        \\.global cputime_clone
        \\cputime_clone:
        \\  mov %rcx, %r10
        \\  mov $56, %eax
        \\  syscall
        \\  test %rax, %rax
        \\  jnz 1f
        \\  pop %rdi
        \\  pop %rax
        \\  call *%rax
        \\  mov %eax, %edi
        \\  mov $60, %eax
        \\  syscall
        \\  ud2
        \\1:
        \\  ret
    );
}
extern fn cputime_clone(flags: u64, stack: u64, ptid: u64, ctid: u64, tls: u64) callconv(.c) u64;

var check_no: u64 = 0;

/// Record check number `check_no + 1`; exit with that number if `ok` is false.
fn expect(ok: bool) void {
    check_no += 1;
    if (!ok) _ = lib.syscall(Sys.exit_group, check_no, 0, 0);
}

fn nsOf(ts: abi.TimeSpec) u64 {
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

/// `clock_gettime(clock)` in nanoseconds; null for an error.
fn clockNs(clock: i64) ?u64 {
    var ts: abi.TimeSpec = undefined;
    if (lib.syscall(Sys.clock_gettime, @bitCast(clock), @intFromPtr(&ts), 0) != 0) return null;
    return nsOf(ts);
}

fn mono() u64 {
    return clockNs(abi.CLOCK.MONOTONIC).?;
}

fn processCpu() u64 {
    return clockNs(abi.CLOCK.PROCESS_CPUTIME_ID).?;
}

fn threadCpu() u64 {
    return clockNs(abi.CLOCK.THREAD_CPUTIME_ID).?;
}

/// The clock ID `clock_getcpuclockid` (`thread` false) or
/// `pthread_getcpuclockid` makes for `id`.
fn cpuClockOf(id: u64, thread: bool) i64 {
    const pid: i32 = @intCast(id);
    return (~pid << 3) | (if (thread) @as(i32, 4) else 0) | 2;
}

fn sleepMs(ms: u64) u64 {
    const ts: abi.TimeSpec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(ms % 1000 * MS) };
    return lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
}

var sink: u64 = 0;

/// Work in the program, no system call: a few microseconds of it. Each
/// step goes through memory the compiler may not leave out: a sum it
/// can work out is folded to its value in an optimized build, and the
/// loops around this were then loops of system calls.
fn spinABit() void {
    const s: *volatile u64 = &sink;
    for (0..20_000) |i| s.* +%= i *% 2654435761;
}

/// Loop in the program until `ns` of wall time have passed. The clock is
/// looked at between bursts that grow until one takes 5 ms: reading it is
/// a system call, and a slow one where the clock is an emulated device
/// (the HPET under an emulator), which would otherwise be a good part of
/// the loop's time, and rightly counted as system time.
fn spinWall(ns: u64) void {
    const from = mono();
    var last = from;
    var burst: usize = 1;
    while (true) {
        for (0..burst) |_| spinABit();
        const now = mono();
        if (now - from >= ns) return;
        if (now - last < 5 * MS and burst < 1 << 16) burst *= 2;
        last = now;
    }
}

/// Loop in the program until `clock` has advanced by `ns`, or exit with
/// `code` after `cap_ms` of wall time without that.
fn spinCpu(clock: i64, ns: u64, cap_ms: u64, code: u64) void {
    const from = clockNs(clock).?;
    const wall = mono();
    while (clockNs(clock).? - from < ns) {
        spinABit();
        if (mono() - wall > cap_ms * MS) _ = lib.syscall(Sys.exit_group, code, 0, 0);
    }
}

const Usage = struct { user: u64, sys: u64 };

/// `getrusage(who)`'s user and system time, in nanoseconds.
fn usage(who: i64) Usage {
    var ru: abi.RUsage = .{};
    if (lib.syscall(Sys.getrusage, @bitCast(who), @intFromPtr(&ru), 0) != 0) lib.exit(250);
    return usageOf(ru);
}

fn usageOf(ru: abi.RUsage) Usage {
    const us = struct {
        fn f(tv: abi.TimeVal) u64 {
            return @as(u64, @intCast(tv.sec)) * 1_000_000 + @as(u64, @intCast(tv.usec));
        }
    }.f;
    return .{ .user = us(ru.utime) * 1000, .sys = us(ru.stime) * 1000 };
}

/// `times`: user, system, children's user and system time, in clock ticks.
fn times() [4]i64 {
    var t: [4]i64 = undefined;
    const r = lib.syscall(Sys.times, @intFromPtr(&t), 0, 0);
    if (lib.isError(r)) lib.exit(251);
    return t;
}

var vtalrms: u64 = 0;
var profs: u64 = 0;
var xcpu_pipe: u64 = 0;

fn onSignal(sig: i32, info: *const anyopaque, ctx: *const anyopaque) callconv(.c) void {
    _ = info;
    _ = ctx;
    switch (sig) {
        SIGVTALRM => vtalrms += 1,
        SIGPROF => profs += 1,
        SIGXCPU => {
            // The CPU time it came at, and the soft limit after it.
            var rl: abi.RLimit = undefined;
            _ = lib.syscall(Sys.getrlimit, RLIMIT_CPU, @intFromPtr(&rl), 0);
            const rec = [2]u64{ processCpu(), rl.cur };
            _ = lib.syscall(Sys.write, xcpu_pipe, @intFromPtr(&rec), @sizeOf(@TypeOf(rec)));
        },
        else => {},
    }
}

fn catchSignal(sig: u64) void {
    const act = abi.SigAction{
        .handler = @intFromPtr(&onSignal),
        .flags = SA_SIGINFO | SA_RESTORER,
        .restorer = @intFromPtr(&cputime_restorer),
        .mask = 0,
    };
    if (lib.syscall6(Sys.rt_sigaction, sig, @intFromPtr(&act), 0, abi.SIGSET_SIZE, 0, 0) != 0) lib.exit(252);
}

pub fn main() noreturn {
    clocks();
    otherThread();
    userAndSystem();
    agreement();
    child();
    procStat();
    timers();
    cpuLimit();
    lib.exit(0);
}

/// The two clocks against a busy loop and a sleep; the clock IDs.
fn clocks() void {
    var res: abi.TimeSpec = undefined;
    expect(lib.syscall(Sys.clock_getres, abi.CLOCK.PROCESS_CPUTIME_ID, @intFromPtr(&res), 0) == 0 and res.sec == 0 and res.nsec == 1); // 1
    expect(lib.syscall(Sys.clock_getres, abi.CLOCK.THREAD_CPUTIME_ID, @intFromPtr(&res), 0) == 0 and res.sec == 0 and res.nsec == 1); // 2

    // A busy loop of 200 ms: both clocks advance by about as much, and
    // never by more. The best of three, as a third thread may have had
    // this CPU for a while.
    var best: u64 = 0;
    var over = false;
    for (0..3) |_| {
        // The wall time is read around the CPU time, so that it holds all of
        // it. CPU time is TSC cycles turned into time by the rate measured
        // at boot, which is not the monotonic clock where the TSC is not
        // invariant (the HPET's, under TCG): a fiftieth more is allowed.
        const m0 = mono();
        const p0 = processCpu();
        const t0 = threadCpu();
        spinWall(200 * MS);
        const t1 = threadCpu();
        const p1 = processCpu();
        const wall = mono() - m0;
        if (t1 - t0 > wall + wall / 50 or p1 - p0 < t1 - t0) over = true;
        best = @max(best, (t1 - t0) * 100 / wall);
        if (best >= 75) break;
    }
    expect(!over); // 3: no more than the time it took, the process's at least the thread's
    expect(best >= 75); // 4: at least three quarters of it

    // A sleep of 200 ms: almost nothing.
    const p0 = processCpu();
    const t0 = threadCpu();
    expect(sleepMs(200) == 0); // 5
    expect(threadCpu() - t0 < 20 * MS and processCpu() - p0 < 20 * MS); // 6

    // The process's clock by its ID, and by ID 0; the thread's by its ID.
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    const a = processCpu();
    const b = clockNs(cpuClockOf(pid, false)) orelse 0;
    const c = clockNs(-6) orelse 0; // ID 0: its own
    const d = processCpu();
    expect(a <= b and b <= c and c <= d); // 7
    const tid = lib.gettid();
    const e = threadCpu();
    const f = clockNs(cpuClockOf(tid, true)) orelse 0;
    expect(e <= f and f <= threadCpu()); // 8
    expect(lib.syscall(Sys.clock_getres, @bitCast(cpuClockOf(pid, false)), @intFromPtr(&res), 0) == 0 and res.nsec == 1); // 9
    // No such process; a clock that counts nothing (low bits 3).
    expect(lib.syscall(Sys.clock_gettime, @bitCast(cpuClockOf(4_000_000, false)), @intFromPtr(&res), 0) == err(.INVAL)); // 10
    expect(lib.syscall(Sys.clock_getres, @bitCast(cpuClockOf(4_000_000, false)), @intFromPtr(&res), 0) == err(.INVAL)); // 11
    expect(lib.syscall(Sys.clock_gettime, @bitCast(cpuClockOf(pid, false) | 3), @intFromPtr(&res), 0) == err(.INVAL)); // 12
    // The user and the profiling clock of the process (low bits 1 and 0)
    // are there too, and tell no more than the whole.
    const virt = clockNs(cpuClockOf(pid, false) & ~@as(i64, 3) | 1) orelse std.math.maxInt(u64);
    const prof = clockNs(cpuClockOf(pid, false) & ~@as(i64, 3)) orelse std.math.maxInt(u64);
    expect(virt <= prof and prof <= processCpu()); // 13

    // Sleeping on a thread's CPU clock: EINVAL, as Linux. On the
    // process's, until a time it has had already: at once.
    const ten_ms: abi.TimeSpec = .{ .sec = 0, .nsec = 10 * MS };
    expect(lib.syscall6(Sys.clock_nanosleep, abi.CLOCK.THREAD_CPUTIME_ID, 0, @intFromPtr(&ten_ms), 0, 0, 0) == err(.INVAL)); // 14
    expect(lib.syscall6(Sys.clock_nanosleep, abi.CLOCK.PROCESS_CPUTIME_ID, 1, @intFromPtr(&ten_ms), 0, 0, 0) == 0); // 15: TIMER_ABSTIME, passed
}

const STACK_SIZE = 64 * 1024;
var worker_tid: std.atomic.Value(u32) = .init(0);

fn worker(arg: usize) callconv(.c) u32 {
    _ = arg;
    spinCpu(abi.CLOCK.THREAD_CPUTIME_ID, 200 * MS, 10_000, 240);
    return 0;
}

/// A thread's clock counts that thread alone; another thread reads it by
/// its ID; the process's counts both.
fn otherThread() void {
    const stack = lib.mmap(0, STACK_SIZE, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.STACK);
    expect(!lib.isError(stack)); // 16
    const top: [*]u64 = @ptrFromInt(stack + STACK_SIZE);
    (top - 1)[0] = @intFromPtr(&worker);
    (top - 2)[0] = 0;
    const p0 = processCpu();
    const t0 = threadCpu();
    // CLONE_VM | FS | FILES | SIGHAND | THREAD | PARENT_SETTID | CHILD_CLEARTID
    const flags: u64 = 0x100 | 0x200 | 0x400 | 0x800 | 0x10000 | 0x100000 | 0x200000;
    const tid = cputime_clone(flags, @intFromPtr(top - 2), @intFromPtr(&worker_tid), @intFromPtr(&worker_tid), 0);
    expect(!lib.isError(tid) and tid != 0); // 17
    // Its clock, read from here while it runs, until it has had 50 ms.
    var seen: u64 = 0;
    var read_ok = true;
    const wall = mono();
    while (worker_tid.load(.acquire) != 0 and seen < 50 * MS and mono() - wall < 10_000 * MS) {
        if (clockNs(cpuClockOf(tid, true))) |ns| {
            if (ns < seen) read_ok = false; // never back
            seen = ns;
        } else if (worker_tid.load(.acquire) != 0) read_ok = false;
        _ = sleepMs(5);
    }
    expect(read_ok); // 18
    // Wait for it to end (its ID cleared by the kernel).
    while (true) {
        const t = worker_tid.load(.acquire);
        if (t == 0) break;
        _ = lib.syscall6(Sys.futex, @intFromPtr(&worker_tid), 0, t, 0, 0, 0);
    }
    expect(threadCpu() - t0 < 100 * MS); // 19: this one waited
    expect(processCpu() - p0 >= 200 * MS); // 20: the process's has the other's 200 ms
    // An ended thread's clock: there is none, once the thread is gone. The
    // kernel clears its ID and wakes the waiter before it takes the thread
    // off the process's list (Linux too: `mm_release` before
    // `release_task`), so the clock may still be read for a moment.
    var ts: abi.TimeSpec = undefined;
    const gone_wall = mono();
    while (lib.syscall(Sys.clock_gettime, @bitCast(cpuClockOf(tid, true)), @intFromPtr(&ts), 0) != err(.INVAL) and mono() - gone_wall < 1_000 * MS) _ = sleepMs(1);
    expect(lib.syscall(Sys.clock_gettime, @bitCast(cpuClockOf(tid, true)), @intFromPtr(&ts), 0) == err(.INVAL)); // 21
    _ = lib.munmap(stack, STACK_SIZE);
}

/// User time grows in a loop without system calls, system time in a loop
/// of them.
fn userAndSystem() void {
    // The division is sampled: a sample may fall on the loop's look at
    // the clock, and while this runs alone the timer comes every 100 ms,
    // so one sample weighs a third of the loop. The best of three tries.
    var r0: Usage = undefined;
    var r1: Usage = undefined;
    var tries: usize = 0;
    while (true) : (tries += 1) {
        r0 = usage(0);
        spinWall(300 * MS);
        r1 = usage(0);
        const u = r1.user - r0.user;
        if ((u >= 100 * MS and r1.sys - r0.sys <= u / 4) or tries == 2) break;
    }
    const user = r1.user - r0.user;
    expect(user >= 100 * MS); // 22
    expect(r1.sys - r0.sys <= user / 4); // 23
    // `getppid` over and over until system time has grown by 20 ms (or 5 s).
    const wall = mono();
    var r2 = r1;
    while (r2.sys - r1.sys < 20 * MS and mono() - wall < 5_000 * MS) {
        for (0..1000) |_| _ = lib.syscall(Sys.getppid, 0, 0, 0);
        r2 = usage(0);
    }
    expect(r2.sys - r1.sys >= 20 * MS); // 24
    // This thread's alone: the same, as it is the only one now.
    const a = threadCpu();
    const t = usage(1); // RUSAGE_THREAD
    const b = threadCpu();
    expect(t.user + t.sys + 3000 >= a and t.user + t.sys <= b); // 25: each part cut to the microsecond
}

/// `times`, `getrusage` and the clock agree.
fn agreement() void {
    const a = processCpu();
    const r = usage(0);
    const t = times();
    const b = processCpu();
    // The parts add up to the clock's reading (each cut to the microsecond).
    expect(r.user + r.sys + 3000 >= a and r.user + r.sys <= b); // 26
    const ticks: u64 = @intCast(t[0] + t[1]);
    const r_ticks = (r.user + r.sys) / (10 * MS);
    expect(ticks + 2 >= r_ticks and ticks <= r_ticks + 2); // 27: in clock ticks (100 a second)
    // The time since boot, in ticks, grows; no structure is needed.
    const up0 = lib.syscall(Sys.times, 0, 0, 0);
    _ = sleepMs(30);
    const up1 = lib.syscall(Sys.times, 0, 0, 0);
    expect(!lib.isError(up0) and up1 >= up0 + 2); // 28
    expect(lib.syscall(Sys.times, 8, 0, 0) == err(.FAULT)); // 29
}

/// A child's time is its parent's after `wait4`, in `RUSAGE_CHILDREN` and
/// in `times`.
fn child() void {
    const before = usage(-1);
    const tb = times();
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        // Its own time starts at nothing.
        if (processCpu() > 100 * MS) lib.exit(1);
        spinCpu(abi.CLOCK.PROCESS_CPUTIME_ID, 200 * MS, 10_000, 2);
        lib.exit(0);
    }
    expect(!lib.isError(pid)); // 30
    // Not before it is waited for.
    _ = sleepMs(50);
    const mid = usage(-1);
    expect(mid.user + mid.sys == before.user + before.sys); // 31
    var status: i32 = 0;
    var ru: abi.RUsage = .{};
    expect(lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, @intFromPtr(&ru), 0, 0) == pid and status == 0); // 32
    const w = usageOf(ru);
    expect(w.user + w.sys >= 200 * MS); // 33: what wait4 says of it
    const after = usage(-1);
    expect(after.user + after.sys >= before.user + before.sys + 200 * MS); // 34
    const ta = times();
    expect(ta[2] + ta[3] >= tb[2] + tb[3] + 19); // 35
}

/// The `n`-th field (from 1) of a `stat` line of `/proc`.
fn statField(text: []const u8, n: usize) ?u64 {
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
    var i: usize = 3;
    while (it.next()) |word| : (i += 1) {
        if (i == n) return std.fmt.parseInt(u64, std.mem.trimEnd(u8, word, "\n"), 10) catch null;
    }
    return null;
}

fn readFile(path: [*:0]const u8, buf: []u8) []const u8 {
    const fd = lib.open(path);
    if (lib.isError(fd)) return "";
    defer _ = lib.close(fd);
    const n = lib.read(fd, buf);
    return if (lib.isError(n)) "" else buf[0..n];
}

/// `/proc/self/stat` and the thread's: user, system and children's time
/// in clock ticks.
fn procStat() void {
    var buf: [512]u8 = undefined;
    const r = usage(0);
    const text = readFile("/proc/self/stat", &buf);
    const utime = statField(text, 14) orelse 0;
    const stime = statField(text, 15) orelse 0;
    const cutime = statField(text, 16) orelse 0;
    const cstime = statField(text, 17) orelse 0;
    const r_ticks = (r.user + r.sys) / (10 * MS);
    expect(utime > 0 and stime > 0); // 36: after the loops above, both
    expect(utime + stime + 2 >= r_ticks and utime + stime <= r_ticks + 5); // 37
    expect(cutime + cstime >= 19); // 38: the child's 200 ms
    var path_buf: [64]u8 = undefined;
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/self/task/{d}/stat", .{pid}, 0) catch unreachable;
    const task = readFile(path.ptr, &buf);
    expect((statField(task, 14) orelse 0) + (statField(task, 15) orelse 0) > 0); // 39
}

fn setitimer(which: u64, value_us: u64, interval_us: u64, old: ?*abi.ITimerVal) u64 {
    const tv = struct {
        fn f(us: u64) abi.TimeVal {
            return .{ .sec = @intCast(us / 1_000_000), .usec = @intCast(us % 1_000_000) };
        }
    }.f;
    const nv: abi.ITimerVal = .{ .value = tv(value_us), .interval = tv(interval_us) };
    return lib.syscall(Sys.setitimer, which, @intFromPtr(&nv), if (old) |o| @intFromPtr(o) else 0);
}

fn getitimer(which: u64) abi.ITimerVal {
    var v: abi.ITimerVal = undefined;
    if (lib.syscall(Sys.getitimer, which, @intFromPtr(&v), 0) != 0) lib.exit(253);
    return v;
}

/// `ITIMER_VIRTUAL` counts user time, `ITIMER_PROF` user and system time.
fn timers() void {
    catchSignal(SIGVTALRM);
    catchSignal(SIGPROF);
    var v = getitimer(1);
    expect(v.value.sec == 0 and v.value.usec == 0 and v.interval.usec == 0); // 40
    // 50 ms of user time, once.
    var old: abi.ITimerVal = undefined;
    expect(setitimer(1, 50_000, 0, &old) == 0 and old.value.usec == 0); // 41
    v = getitimer(1);
    expect(v.value.sec == 0 and v.value.usec > 0 and v.value.usec <= 50_000 and v.interval.usec == 0); // 42
    // A sleep uses none of it.
    expect(sleepMs(200) == 0 and vtalrms == 0); // 43
    // A loop does: the signal comes, after at least 40 ms of it.
    const t0 = threadCpu();
    const wall = mono();
    while (vtalrms == 0 and mono() - wall < 5_000 * MS) spinABit();
    expect(vtalrms == 1); // 44
    expect(threadCpu() - t0 >= 40 * MS); // 45
    v = getitimer(1);
    expect(v.value.sec == 0 and v.value.usec == 0); // 46: spent
    // A child made by fork does not have the parent's.
    expect(setitimer(1, 10_000_000, 0, null) == 0); // 47
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        const c = getitimer(1);
        lib.exit(if (c.value.sec == 0 and c.value.usec == 0) 0 else 1);
    }
    var status: i32 = 0;
    expect(lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0) == pid and status == 0); // 48
    expect(setitimer(1, 0, 0, &old) == 0 and old.value.sec >= 9); // 49: taken away; what was left
    // Every 20 ms of user and system time, in a loop of system calls.
    const p0 = processCpu();
    expect(setitimer(2, 20_000, 20_000, null) == 0); // 50
    const wall2 = mono();
    while (profs < 3 and mono() - wall2 < 5_000 * MS) {
        for (0..1000) |_| _ = lib.syscall(Sys.getppid, 0, 0, 0);
    }
    expect(profs >= 3); // 51
    expect(processCpu() - p0 >= 50 * MS); // 52: not before 60 ms of it, less what a tick takes
    v = getitimer(2);
    expect(v.interval.sec == 0 and v.interval.usec == 20_000); // 53
    expect(setitimer(2, 0, 0, null) == 0); // 54
    const after = profs;
    spinWall(100 * MS);
    expect(profs == after); // 55: no more
    expect(setitimer(3, 1000, 0, null) == err(.INVAL)); // 56
}

/// `RLIMIT_CPU` of 1 s, 2 s at the most: `SIGXCPU` after a second of
/// CPU time (and the soft limit a second on), `SIGKILL` at two.
///
/// Under an emulator the time-stamp counter, which CPU time is counted
/// in, goes on while the host holds the virtual CPU up: a stall between
/// the kernel sending `SIGXCPU` (at a second, always) and the handler
/// looking at the clock is counted as CPU time, and cannot be told from
/// inside. So a run whose times come past their upper bounds is made
/// again, up to three in all; a late signal of the kernel's own would
/// come late every time. The lower bounds are the kernel's, and hold in
/// every run.
fn cpuLimit() void {
    const first = check_no;
    var tries: usize = 0;
    while (true) : (tries += 1) {
        check_no = first;
        const r = cpuLimitOnce();
        if ((r.used < 3_000 * MS and r.xcpu_at < 1_500 * MS) or tries == 2) {
            check_no = first + 8; // the run's eight
            expectAt(first + 5, r.used >= 2_000 * MS and r.used < 3_000 * MS); // 61
            expectAt(first + 7, r.xcpu_at >= 1_000 * MS and r.xcpu_at < 1_500 * MS); // 63
            return;
        }
    }
}

/// One run of `cpuLimit`'s child: its CPU time when it was killed, and
/// when `SIGXCPU` came.
fn cpuLimitOnce() struct { used: u64, xcpu_at: u64 } {
    var fds: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&fds), 0, 0) == 0); // 57
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        xcpu_pipe = @intCast(fds[1]);
        catchSignal(SIGXCPU);
        // CPU time before the limit is set, most of it not yet sampled
        // (a program alone on its CPU is sampled every 100 ms): it is
        // counted once, not again from the sample before it.
        spinCpu(abi.CLOCK.PROCESS_CPUTIME_ID, 80 * MS, 60_000, 4);
        const rl: abi.RLimit = .{ .cur = 1, .max = 2 };
        if (lib.syscall(Sys.setrlimit, RLIMIT_CPU, @intFromPtr(&rl), 0) != 0) lib.exit(1);
        // Until the kernel ends it; 30 s is too long.
        spinCpu(abi.CLOCK.PROCESS_CPUTIME_ID, 30_000 * MS, 60_000, 2);
        lib.exit(3);
    }
    expect(!lib.isError(pid)); // 58
    _ = lib.close(@intCast(fds[1]));
    var status: i32 = 0;
    var ru: abi.RUsage = .{};
    expect(lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, @intFromPtr(&ru), 0, 0) == pid); // 59
    expect(status & 0x7F == SIGKILL); // 60: killed at the hard limit
    const used = usageOf(ru);
    check_no += 1; // 61, below
    // One SIGXCPU, at a second, the soft limit then 2.
    var rec: [4]u64 = undefined;
    const n = lib.read(@intCast(fds[0]), std.mem.asBytes(&rec));
    expect(n == 16); // 62
    check_no += 1; // 63, below
    expect(rec[1] == 2); // 64
    _ = lib.close(@intCast(fds[0]));
    return .{ .used = used.user + used.sys, .xcpu_at = rec[0] };
}

/// Exit with check number `no` if `ok` is false: a check counted in
/// `cpuLimitOnce` and decided after it.
fn expectAt(no: u64, ok: bool) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, no, 0, 0);
}
