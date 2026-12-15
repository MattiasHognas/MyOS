//! `/test/posixtimer`: POSIX timers as a program sees them
//! (`timer_create`, `timer_settime`, `timer_gettime`, `timer_getoverrun`,
//! `timer_delete`): what is refused and with which error; the IDs, given
//! on from the last; a timer with no `sigevent` (`SIGALRM`, its ID as its
//! value); one-shot timers on the monotonic and the real-time clock, with
//! `TIMER_ABSTIME` too, never early; a repeating one on the real-time
//! clock, each expiration at its time; overruns counted while the signal
//! is blocked, one signal queued, `timer_getoverrun` telling the same;
//! `SIGEV_NONE` asked with `timer_gettime`; `SIGEV_THREAD_ID` to a second
//! thread; the signal read from a signalfd; timers on the process's and
//! the thread's CPU-time clocks, which expire in a busy loop and not in a
//! sleep; a pending signal taken back when the timer is set again or
//! deleted; timers deleted while armed, and by two threads while they
//! fire every 20 µs; a child that ends with timers firing on several
//! CPUs; `fork` gives none, `execve` deletes them; `RLIMIT_SIGPENDING`
//! counts them; `/proc/self/timers`.
//!
//! The bounds on lateness are checked under KVM only, as in
//! `/test/hrtimer`: under the emulator a virtual CPU is held up for any
//! time. Never early, and the counts, are checked everywhere.
//!
//! Exits with 0 if every check passes, otherwise with the number of the
//! first failing check.

const std = @import("std");

const lib = @import("lib");
/// A panic ends the whole process (with 199), not the thread alone as
/// `lib.panic` does: some cases leave threads running.
pub const panic = std.debug.FullPanic(onPanic);

fn onPanic(msg: []const u8, _: ?usize) noreturn {
    lib.print("panic: {s}\n", .{msg});
    exitAll(199);
}
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const err = lib.err;

const US: u64 = 1_000;
const MS: u64 = 1_000_000;
const SIGALRM = 14;
const SIG_A = 34; // the real-time signals the cases use
const SIG_B = 35;
const SIG_C = 36;
const SIG_D = 37;
const SIG_STORM = 38;
const SA_SIGINFO = 0x4;
const SA_RESTORER = 0x0400_0000;
const SI_TIMER: i32 = -2;
const SIG_BLOCK = 0;
const SIG_UNBLOCK = 1;

comptime {
    asm (
        \\.section .text
        \\.global ptimer_restorer
        \\ptimer_restorer:
        \\  mov $15, %eax
        \\  syscall
        \\  ud2
    );
}
extern fn ptimer_restorer() callconv(.c) void;

// clone_raw(flags: rdi, stack: rsi, ptid: rdx, ctid: rcx, tls: r8) -> tid.
// The new thread finds its argument and its function at the top of its
// stack, calls the function, and exits (itself only).
comptime {
    asm (
        \\.section .text
        \\.global ptimer_clone
        \\ptimer_clone:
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
extern fn ptimer_clone(flags: u64, stack: u64, ptid: u64, ctid: u64, tls: u64) callconv(.c) u64;

/// End the whole process (`exit_group`) with `code`: `lib.exit` ends the
/// calling thread alone, and some cases leave threads running.
fn exitAll(code: u64) noreturn {
    _ = lib.syscall(Sys.exit_group, code, 0, 0);
    unreachable;
}

var check_no: u64 = 0;

/// Record check number `check_no + 1`; exit with that number if `ok` is false.
fn expect(ok: bool) void {
    check_no += 1;
    if (!ok) _ = lib.syscall(Sys.exit_group, check_no, 0, 0);
}

/// Under KVM (CPUID's hypervisor leaf says so), where a bound on how late
/// a timer ends is checked.
fn underKvm() bool {
    var a: u32 = 1;
    var b: u32 = undefined;
    var c: u32 = 0;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [a] "+{eax}" (a),
          [b] "={ebx}" (b),
          [c] "+{ecx}" (c),
          [d] "={edx}" (d),
    );
    if (c & (1 << 31) == 0) return false;
    a = 0x4000_0000;
    c = 0;
    asm volatile ("cpuid"
        : [a] "+{eax}" (a),
          [b] "={ebx}" (b),
          [c] "+{ecx}" (c),
          [d] "={edx}" (d),
    );
    return b == 0x4b4d_564b and c == 0x564b_4d56 and d == 0x4d; // "KVMKVMKVM\0\0\0"
}

/// How late a timer may end under KVM: far more than the interrupt takes,
/// far less than a tick.
const LATE_MOST: u64 = 5 * MS;

fn nsOf(ts: abi.TimeSpec) u64 {
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn clockNs(id: i64) u64 {
    var ts: abi.TimeSpec = undefined;
    if (lib.syscall(Sys.clock_gettime, @bitCast(id), @intFromPtr(&ts), 0) != 0) exitAll(250);
    return nsOf(ts);
}

fn mono() u64 {
    return clockNs(abi.CLOCK.MONOTONIC);
}

fn timeSpec(ns: u64) abi.TimeSpec {
    return .{ .sec = @intCast(ns / 1_000_000_000), .nsec = @intCast(ns % 1_000_000_000) };
}

fn sleepNs(ns: u64) void {
    const ts = timeSpec(ns);
    _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
}

var sink: u64 = 0;

/// Work in the program, no system call: each step through memory the
/// compiler may not leave out.
fn spinABit() void {
    const s: *volatile u64 = &sink;
    for (0..20_000) |i| s.* +%= i *% 2654435761;
}

fn bit(sig: u64) u64 {
    return @as(u64, 1) << @intCast(sig - 1);
}

fn mask(how: u64, set: u64) void {
    if (lib.syscall6(Sys.rt_sigprocmask, how, @intFromPtr(&set), 0, abi.SIGSET_SIZE, 0, 0) != 0) exitAll(251);
}

fn pendingSet() u64 {
    var set: u64 = 0;
    _ = lib.syscall(Sys.rt_sigpending, @intFromPtr(&set), abi.SIGSET_SIZE, 0);
    return set;
}

/// What `siginfo` says of a timer's signal.
const Info = struct { signo: i32, code: i32, timer: i32, overrun: i32, value: u64 };

fn infoOf(raw: *const [128]u8) Info {
    return .{
        .signo = std.mem.readInt(i32, raw[0..4], .little),
        .code = std.mem.readInt(i32, raw[8..12], .little),
        .timer = std.mem.readInt(i32, raw[16..20], .little),
        .overrun = std.mem.readInt(i32, raw[20..24], .little),
        .value = std.mem.readInt(u64, raw[24..32], .little),
    };
}

/// Take `sig` (blocked) with `rt_sigtimedwait`, waiting up to `wait_ns`
/// (0: not at all); null if it did not come.
fn take(sig: u64, wait_ns: u64) ?Info {
    var raw: [128]u8 align(8) = @splat(0);
    const set = bit(sig);
    const ts = timeSpec(wait_ns);
    const r = lib.syscall6(Sys.rt_sigtimedwait, @intFromPtr(&set), @intFromPtr(&raw), @intFromPtr(&ts), abi.SIGSET_SIZE, 0, 0);
    if (r != sig) return null;
    return infoOf(&raw);
}

fn sigEvent(notify: i32, signo: i32, value: u64, tid: u64) abi.SigEvent {
    return .{ .value = value, .signo = signo, .notify = notify, .tid = @intCast(tid) };
}

fn create(clock: i64, sev: ?*const abi.SigEvent, id: *i32) u64 {
    return lib.syscall(Sys.timer_create, @bitCast(clock), if (sev) |s| @intFromPtr(s) else 0, @intFromPtr(id));
}

/// A timer on `clock` that tells `sev`; exits if it cannot be made.
fn make(clock: i64, sev: abi.SigEvent) i32 {
    var id: i32 = -1;
    if (create(clock, &sev, &id) != 0) exitAll(252);
    return id;
}

fn settime(id: i32, flags: u64, value: u64, interval: u64, old: ?*abi.ITimerSpec) u64 {
    const spec: abi.ITimerSpec = .{ .value = timeSpec(value), .interval = timeSpec(interval) };
    return lib.syscall6(Sys.timer_settime, @as(u32, @bitCast(id)), flags, @intFromPtr(&spec), if (old) |o| @intFromPtr(o) else 0, 0, 0);
}

fn arm(id: i32, value: u64, interval: u64) void {
    if (settime(id, 0, value, interval, null) != 0) exitAll(253);
}

fn gettime(id: i32) ?abi.ITimerSpec {
    var s: abi.ITimerSpec = undefined;
    if (lib.syscall(Sys.timer_gettime, @as(u32, @bitCast(id)), @intFromPtr(&s), 0) != 0) return null;
    return s;
}

fn delete(id: i32) u64 {
    return lib.syscall(Sys.timer_delete, @as(u32, @bitCast(id)), 0, 0);
}

fn overrunOf(id: i32) u64 {
    return lib.syscall(Sys.timer_getoverrun, @as(u32, @bitCast(id)), 0, 0);
}

/// `/proc/self/timers`, into `buf`.
fn timersFile(buf: []u8) []const u8 {
    const fd = lib.open("/proc/self/timers");
    if (lib.isError(fd)) exitAll(254);
    defer _ = lib.close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const r = lib.read(fd, buf[n..]);
        if (lib.isError(r) or r == 0) break;
        n += r;
    }
    return buf[0..n];
}

var alarm_info: [128]u8 align(8) = @splat(0);
var alarms: u64 = 0;
var storms: std.atomic.Value(u64) = .init(0);

fn onSignal(sig: i32, info: *const [128]u8, ctx: *const anyopaque) callconv(.c) void {
    _ = ctx;
    switch (sig) {
        SIGALRM => {
            alarm_info = info.*;
            alarms += 1;
        },
        SIG_STORM => _ = storms.fetchAdd(1, .monotonic),
        else => {},
    }
}

fn catchSignal(sig: u64) void {
    const act = abi.SigAction{
        .handler = @intFromPtr(&onSignal),
        .flags = SA_SIGINFO | SA_RESTORER,
        .restorer = @intFromPtr(&ptimer_restorer),
        .mask = 0,
    };
    if (lib.syscall6(Sys.rt_sigaction, sig, @intFromPtr(&act), 0, abi.SIGSET_SIZE, 0, 0) != 0) exitAll(249);
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len > 1) execChild();
    mask(SIG_BLOCK, bit(SIG_A) | bit(SIG_B) | bit(SIG_C) | bit(SIG_D));
    refused();
    ids();
    noSigevent();
    oneShot();
    repeating();
    overruns();
    none();
    toThread();
    fromSignalfd();
    cpuTime();
    takenBack();
    deleted();
    storm();
    endsFiring();
    forkAndExec();
    limit();
    procFile();
    exitAll(0);
}

/// What `timer_create` and the rest refuse, and with which error.
fn refused() void {
    var id: i32 = -1;
    const good = sigEvent(abi.SIGEV.SIGNAL, SIG_A, 0, 0);
    expect(create(abi.CLOCK.MONOTONIC_RAW, &good, &id) == err(.OPNOTSUPP)); // 1: no timers on the raw clock
    expect(create(abi.CLOCK.MONOTONIC_COARSE, &good, &id) == err(.OPNOTSUPP)); // 2
    expect(create(10, &good, &id) == err(.INVAL)); // 3: no such clock
    expect(create(99, &good, &id) == err(.INVAL)); // 4
    expect(create(-1, &good, &id) == err(.INVAL)); // 5: a CPU-time clock that counts nothing
    expect(create(abi.CLOCK.MONOTONIC, @ptrFromInt(8), &id) == err(.FAULT)); // 6
    const bad_signals = [_]abi.SigEvent{
        sigEvent(abi.SIGEV.SIGNAL, 0, 0, 0),
        sigEvent(abi.SIGEV.SIGNAL, 65, 0, 0),
        sigEvent(3, SIG_A, 0, 0),
        sigEvent(abi.SIGEV.THREAD_ID, SIG_A, 0, 1), // not a thread of this process
        sigEvent(abi.SIGEV.THREAD_ID, SIG_A, 0, 0),
        sigEvent(abi.SIGEV.THREAD_ID, 0, 0, lib.gettid()),
    };
    var all_refused = true;
    for (&bad_signals) |*sev| {
        if (create(abi.CLOCK.MONOTONIC, sev, &id) != err(.INVAL)) all_refused = false;
    }
    expect(all_refused); // 7
    // The ID cannot be stored: EFAULT, and no timer is left.
    expect(create(abi.CLOCK.MONOTONIC, &good, @ptrFromInt(8)) == err(.FAULT)); // 8
    var buf: [256]u8 = undefined;
    expect(timersFile(&buf).len == 0); // 9
    // The calls on a timer there is not.
    var s: abi.ITimerSpec = undefined;
    expect(settime(12345, 0, MS, 0, null) == err(.INVAL)); // 10
    expect(lib.syscall(Sys.timer_gettime, 12345, @intFromPtr(&s), 0) == err(.INVAL)); // 11
    expect(overrunOf(12345) == err(.INVAL)); // 12
    expect(delete(12345) == err(.INVAL)); // 13
    // On one there is: a time that is not one, no setting, bad pointers.
    const t = make(abi.CLOCK.MONOTONIC, good);
    const bad_time: abi.ITimerSpec = .{ .value = .{ .sec = 0, .nsec = 1_000_000_000 }, .interval = .{ .sec = 0, .nsec = 0 } };
    expect(lib.syscall6(Sys.timer_settime, @as(u32, @bitCast(t)), 0, @intFromPtr(&bad_time), 0, 0, 0) == err(.INVAL)); // 14
    const neg: abi.ITimerSpec = .{ .value = .{ .sec = -1, .nsec = 0 }, .interval = .{ .sec = 0, .nsec = 0 } };
    expect(lib.syscall6(Sys.timer_settime, @as(u32, @bitCast(t)), 0, @intFromPtr(&neg), 0, 0, 0) == err(.INVAL)); // 15
    expect(lib.syscall6(Sys.timer_settime, @as(u32, @bitCast(t)), 0, 0, 0, 0, 0) == err(.INVAL)); // 16
    expect(lib.syscall6(Sys.timer_settime, @as(u32, @bitCast(t)), 0, 8, 0, 0, 0) == err(.FAULT)); // 17
    expect(lib.syscall(Sys.timer_gettime, @as(u32, @bitCast(t)), 8, 0) == err(.FAULT)); // 18
    // The old setting cannot be stored: EFAULT, the new one made.
    const spec: abi.ITimerSpec = .{ .value = timeSpec(10 * 1_000_000_000), .interval = timeSpec(0) };
    expect(lib.syscall6(Sys.timer_settime, @as(u32, @bitCast(t)), 0, @intFromPtr(&spec), 8, 0, 0) == err(.FAULT)); // 19
    const now = gettime(t) orelse abi.ITimerSpec{};
    expect(now.value.sec >= 9 and now.value.sec <= 10); // 20
    expect(delete(t) == 0); // 21
    expect(delete(t) == err(.INVAL)); // 22: gone
}

/// IDs are given on from the last one, not the lowest free, as Linux
/// gives them now.
fn ids() void {
    const sev = sigEvent(abi.SIGEV.NONE, 0, 0, 0);
    const a = make(abi.CLOCK.MONOTONIC, sev);
    const b = make(abi.CLOCK.MONOTONIC, sev);
    expect(b == a + 1); // 23
    expect(delete(a) == 0); // 24
    const c = make(abi.CLOCK.MONOTONIC, sev);
    expect(c == b + 1); // 25: not `a` again
    expect(delete(b) == 0 and delete(c) == 0); // 26
}

/// No `sigevent`: `SIGALRM` to the process, with the timer's ID as its
/// value, `si_code` `SI_TIMER`.
fn noSigevent() void {
    catchSignal(SIGALRM);
    var id: i32 = -1;
    expect(create(abi.CLOCK.MONOTONIC, null, &id) == 0); // 27
    arm(id, 2 * MS, 0);
    const from = mono();
    while (alarms == 0 and mono() - from < 5_000 * MS) sleepNs(MS);
    expect(alarms == 1); // 28
    const info = infoOf(&alarm_info);
    expect(info.signo == SIGALRM and info.code == SI_TIMER); // 29
    expect(info.timer == id and info.value == @as(u32, @bitCast(id)) and info.overrun == 0); // 30
    // Expired, once: nothing left.
    const left = gettime(id) orelse abi.ITimerSpec{ .value = timeSpec(1) };
    expect(nsOf(left.value) == 0 and nsOf(left.interval) == 0); // 31
    expect(delete(id) == 0); // 32
}

/// One-shot timers, relative and absolute, on the monotonic and the
/// real-time clock: never early, late by little under KVM.
fn oneShot() void {
    const kvm = underKvm();
    const sev = sigEvent(abi.SIGEV.SIGNAL, SIG_A, 77, 0);
    const clocks = [_]i64{ abi.CLOCK.MONOTONIC, abi.CLOCK.REALTIME, abi.CLOCK.BOOTTIME, abi.CLOCK.TAI };
    var early = false;
    var late = false;
    var wrong = false;
    for (clocks) |clock| {
        const id = make(clock, sev);
        for ([_]bool{ false, true }) |absolute| {
            const asked = 15 * MS;
            const at_clock = clockNs(clock) + asked;
            const before = mono();
            if (absolute) {
                if (settime(id, abi.SIGEV.TIMER_ABSTIME, at_clock, 0, null) != 0) wrong = true;
            } else arm(id, asked, 0);
            const after = mono();
            // Some time left, no more than asked.
            const left = gettime(id) orelse abi.ITimerSpec{};
            if (nsOf(left.value) == 0 or nsOf(left.value) > asked) wrong = true;
            const info = take(SIG_A, 5_000 * MS) orelse {
                wrong = true;
                continue;
            };
            const got = mono();
            if (info.code != SI_TIMER or info.value != 77 or info.timer != id) wrong = true;
            if (absolute) {
                if (clockNs(clock) < at_clock) early = true;
            } else if (got < before + asked) early = true;
            if (kvm and got > after + asked + LATE_MOST) late = true;
        }
        expect(delete(id) == 0); // 33 to 36
    }
    expect(!wrong); // 37
    expect(!early); // 38
    expect(!late); // 39
}

/// A repeating timer on the real-time clock, every 5 ms: each signal
/// comes no earlier than the expirations it tells of (its own and its
/// overruns), and twenty of them tell of about as many expirations as
/// the time allows.
fn repeating() void {
    const sev = sigEvent(abi.SIGEV.SIGNAL, SIG_B, 0, 0);
    const id = make(abi.CLOCK.REALTIME, sev);
    const every = 5 * MS;
    const before = mono();
    arm(id, every, every);
    var expirations: u64 = 0;
    var early = false;
    var missing = false;
    for (0..20) |_| {
        const info = take(SIG_B, 5_000 * MS) orelse {
            missing = true;
            break;
        };
        const got = mono();
        expirations += 1 + @as(u64, @intCast(@max(info.overrun, 0)));
        if (got < before + expirations * every) early = true;
    }
    const last = mono();
    expect(!missing); // 40
    expect(!early); // 41
    // No more expirations told than there were: from the first, one an
    // interval.
    expect(expirations <= (last - before) / every); // 42
    expect(expirations >= 20); // 43
    const now = gettime(id) orelse abi.ITimerSpec{};
    expect(nsOf(now.interval) == every and nsOf(now.value) > 0 and nsOf(now.value) <= every); // 44
    // Its setting given back as it is stopped.
    var old: abi.ITimerSpec = undefined;
    expect(settime(id, 0, 0, 0, &old) == 0 and nsOf(old.interval) == every and nsOf(old.value) <= every); // 45
    expect(delete(id) == 0); // 46
}

/// With its signal blocked for 300 ms, a timer every 20 ms queues one
/// signal, which tells of the expirations it missed (`si_overrun`), and
/// `timer_getoverrun` tells the same.
fn overruns() void {
    const sev = sigEvent(abi.SIGEV.SIGNAL, SIG_C, 5, 0);
    const id = make(abi.CLOCK.MONOTONIC, sev);
    const every = 20 * MS;
    const t0 = mono();
    arm(id, every, every);
    const t1 = mono();
    sleepNs(300 * MS);
    const t2 = mono();
    const info = take(SIG_C, 0) orelse Info{ .signo = 0, .code = 0, .timer = 0, .overrun = -1, .value = 0 };
    const t3 = mono();
    expect(info.signo == SIG_C and info.code == SI_TIMER); // 47
    // The first expiration sent the signal; the rest until it was taken
    // are its overruns: between what the times around allow.
    const least = (t2 - (t1 + every)) / every;
    const most = (t3 - (t0 + every)) / every;
    expect(info.overrun >= 0 and @as(u64, @intCast(info.overrun)) >= least and @as(u64, @intCast(info.overrun)) <= most); // 48
    expect(least >= 10); // 49: the sleep was as long as asked
    expect(overrunOf(id) == @as(u64, @intCast(info.overrun))); // 50
    // The timer goes on from where it is: its next signal tells of none
    // missed, if taken at once.
    const next = take(SIG_C, 5_000 * MS);
    expect(next != null); // 51
    expect(delete(id) == 0); // 52
    // Deleted, its pending signal goes with it.
    expect(pendingSet() & bit(SIG_C) == 0); // 53
}

/// `SIGEV_NONE`: no signal, only what `timer_gettime` says.
fn none() void {
    const sev = sigEvent(abi.SIGEV.NONE, SIG_D, 0, 0);
    const id = make(abi.CLOCK.MONOTONIC, sev);
    arm(id, 30 * MS, 0);
    const a = gettime(id) orelse abi.ITimerSpec{};
    expect(nsOf(a.value) > 0 and nsOf(a.value) <= 30 * MS and nsOf(a.interval) == 0); // 54
    sleepNs(10 * MS);
    const b = gettime(id) orelse abi.ITimerSpec{};
    expect(nsOf(b.value) < nsOf(a.value)); // 55: it counts down
    sleepNs(30 * MS);
    const c = gettime(id) orelse abi.ITimerSpec{ .value = timeSpec(1) };
    expect(nsOf(c.value) == 0); // 56: expired
    expect(pendingSet() & bit(SIG_D) == 0); // 57: and sent nothing
    // Repeating: always some of its interval left.
    arm(id, 5 * MS, 7 * MS);
    sleepNs(40 * MS);
    const d = gettime(id) orelse abi.ITimerSpec{};
    expect(nsOf(d.value) > 0 and nsOf(d.value) <= 7 * MS and nsOf(d.interval) == 7 * MS); // 58
    expect(pendingSet() & bit(SIG_D) == 0); // 59
    expect(delete(id) == 0); // 60
}

const STACK_SIZE = 64 * 1024;

/// A thread made with `ptimer_clone` running `func(arg)`; its ID, cleared
/// in `tid_word` when it ends.
fn spawn(func: *const fn (usize) callconv(.c) u32, arg: usize, tid_word: *std.atomic.Value(u32)) u64 {
    const stack = lib.mmap(0, STACK_SIZE, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.STACK);
    if (lib.isError(stack)) exitAll(248);
    const top: [*]u64 = @ptrFromInt(stack + STACK_SIZE);
    (top - 1)[0] = @intFromPtr(func);
    (top - 2)[0] = arg;
    // CLONE_VM | FS | FILES | SIGHAND | THREAD | SYSVSEM | PARENT_SETTID | CHILD_CLEARTID
    const flags: u64 = 0x100 | 0x200 | 0x400 | 0x800 | 0x10000 | 0x40000 | 0x100000 | 0x200000;
    const tid = ptimer_clone(flags, @intFromPtr(top - 2), @intFromPtr(tid_word), @intFromPtr(tid_word), 0);
    if (lib.isError(tid) or tid == 0) exitAll(247);
    return tid;
}

/// Wait for a thread made by `spawn` to end.
fn join(tid_word: *std.atomic.Value(u32)) void {
    while (true) {
        const t = tid_word.load(.acquire);
        if (t == 0) return;
        _ = lib.syscall6(Sys.futex, @intFromPtr(tid_word), 0, t, 0, 0, 0);
    }
}

var helper_tid: std.atomic.Value(u32) = .init(0);
var helper_ready: std.atomic.Value(u32) = .init(0);
var helper_got: std.atomic.Value(u32) = .init(0);
var helper_bad: std.atomic.Value(u32) = .init(0);

/// The second thread: takes three of its timer's signals.
fn helper(arg: usize) callconv(.c) u32 {
    _ = arg;
    helper_ready.store(1, .release);
    for (0..3) |_| {
        const info = take(SIG_D, 5_000 * MS) orelse break;
        if (info.code != SI_TIMER or info.value != 0xfeed) _ = helper_bad.fetchAdd(1, .monotonic);
        _ = helper_got.fetchAdd(1, .release);
    }
    return 0;
}

/// `SIGEV_THREAD_ID`: the signal goes to that thread, not to the process.
fn toThread() void {
    const tid = spawn(&helper, 0, &helper_tid);
    while (helper_ready.load(.acquire) == 0) lib.yield();
    const id = make(abi.CLOCK.MONOTONIC, sigEvent(abi.SIGEV.THREAD_ID, SIG_D, 0xfeed, tid));
    arm(id, 5 * MS, 5 * MS);
    join(&helper_tid);
    expect(helper_got.load(.acquire) == 3 and helper_bad.load(.acquire) == 0); // 61
    // None of it came to this thread or to the process.
    expect(pendingSet() & bit(SIG_D) == 0); // 62
    // Its thread gone, the timer stops; it is still there to delete.
    expect(gettime(id) != null); // 63
    expect(delete(id) == 0); // 64
}

/// A timer's signal read from a signalfd: which timer, its value and its
/// overruns.
fn fromSignalfd() void {
    const set = bit(SIG_A);
    const fd = lib.syscall6(Sys.signalfd4, @bitCast(@as(i64, -1)), @intFromPtr(&set), abi.SIGSET_SIZE, 0, 0, 0);
    expect(!lib.isError(fd)); // 65
    const id = make(abi.CLOCK.MONOTONIC, sigEvent(abi.SIGEV.SIGNAL, SIG_A, 0x55, 0));
    arm(id, 2 * MS, 2 * MS);
    sleepNs(30 * MS);
    var rec: abi.SignalfdSiginfo = undefined;
    const r = lib.read(fd, std.mem.asBytes(&rec));
    expect(r == @sizeOf(abi.SignalfdSiginfo)); // 66
    expect(rec.signo == SIG_A and rec.code == SI_TIMER and rec.tid == @as(u32, @bitCast(id)) and rec.int == 0x55 and rec.ptr == 0x55); // 67
    expect(rec.overrun >= 5); // 68
    expect(delete(id) == 0); // 69
    _ = lib.close(fd);
}

/// Loop in the program until `sig` is pending or `cap` of wall time has
/// passed; whether it came.
fn spinUntilPending(sig: u64, cap: u64) bool {
    const from = mono();
    while (pendingSet() & bit(sig) == 0) {
        if (mono() - from > cap) return false;
        spinABit();
    }
    return true;
}

/// Timers on the process's and the thread's CPU-time clocks expire as
/// the CPU time is had: in a busy loop, not in a sleep, never before the
/// clock reads their time.
fn cpuTime() void {
    const proc_id = make(abi.CLOCK.PROCESS_CPUTIME_ID, sigEvent(abi.SIGEV.SIGNAL, SIG_A, 1, 0));
    const start = clockNs(abi.CLOCK.PROCESS_CPUTIME_ID);
    arm(proc_id, 50 * MS, 0);
    sleepNs(200 * MS);
    expect(pendingSet() & bit(SIG_A) == 0); // 70: no CPU time had, no signal
    const left = gettime(proc_id) orelse abi.ITimerSpec{};
    expect(nsOf(left.value) > 0 and nsOf(left.value) <= 50 * MS); // 71
    expect(spinUntilPending(SIG_A, 10_000 * MS)); // 72
    expect(clockNs(abi.CLOCK.PROCESS_CPUTIME_ID) >= start + 50 * MS); // 73: not before its time
    const info = take(SIG_A, 0);
    expect(info != null and info.?.code == SI_TIMER and info.?.value == 1); // 74
    // Absolute, and repeating: every 20 ms of CPU time from a time 40 ms
    // on, for 200 ms of it.
    const begin = clockNs(abi.CLOCK.PROCESS_CPUTIME_ID);
    expect(settime(proc_id, abi.SIGEV.TIMER_ABSTIME, begin + 40 * MS, 20 * MS, null) == 0); // 75
    var expirations: u64 = 0;
    const wall = mono();
    while (clockNs(abi.CLOCK.PROCESS_CPUTIME_ID) < begin + 240 * MS and mono() - wall < 20_000 * MS) {
        spinABit();
        if (take(SIG_A, 0)) |i| expirations += 1 + @as(u64, @intCast(@max(i.overrun, 0)));
    }
    if (take(SIG_A, 0)) |i| expirations += 1 + @as(u64, @intCast(@max(i.overrun, 0)));
    const had = clockNs(abi.CLOCK.PROCESS_CPUTIME_ID) - begin;
    // From 40 ms, one every 20 ms: as many as the time had, give or take
    // the last (its signal may come a tick later).
    expect(expirations + 2 >= (had - 40 * MS) / (20 * MS) + 1 and expirations <= (had - 40 * MS) / (20 * MS) + 1); // 76
    expect(delete(proc_id) == 0); // 77

    // The thread's own clock, its signal to itself.
    const thread_id = make(abi.CLOCK.THREAD_CPUTIME_ID, sigEvent(abi.SIGEV.THREAD_ID, SIG_B, 2, lib.gettid()));
    const t0 = clockNs(abi.CLOCK.THREAD_CPUTIME_ID);
    arm(thread_id, 30 * MS, 0);
    sleepNs(100 * MS);
    expect(pendingSet() & bit(SIG_B) == 0); // 78
    expect(spinUntilPending(SIG_B, 10_000 * MS)); // 79
    expect(clockNs(abi.CLOCK.THREAD_CPUTIME_ID) >= t0 + 30 * MS); // 80
    expect(take(SIG_B, 0) != null); // 81
    expect(delete(thread_id) == 0); // 82
}

/// Setting a timer again takes its pending signal back, as Linux since
/// 6.13; so does deleting it.
fn takenBack() void {
    const id = make(abi.CLOCK.MONOTONIC, sigEvent(abi.SIGEV.SIGNAL, SIG_C, 0, 0));
    arm(id, MS, 0);
    sleepNs(20 * MS);
    expect(pendingSet() & bit(SIG_C) != 0); // 83
    var old: abi.ITimerSpec = undefined;
    expect(settime(id, 0, 0, 0, &old) == 0 and nsOf(old.value) == 0); // 84: expired once, nothing left
    expect(pendingSet() & bit(SIG_C) == 0); // 85
    arm(id, MS, 0);
    sleepNs(20 * MS);
    expect(pendingSet() & bit(SIG_C) != 0); // 86
    expect(delete(id) == 0); // 87
    expect(pendingSet() & bit(SIG_C) == 0 and take(SIG_C, 0) == null); // 88
}

/// A timer deleted while armed sends nothing.
fn deleted() void {
    const id = make(abi.CLOCK.MONOTONIC, sigEvent(abi.SIGEV.SIGNAL, SIG_D, 0, 0));
    arm(id, 10 * MS, 10 * MS);
    expect(delete(id) == 0); // 89
    sleepNs(50 * MS);
    expect(pendingSet() & bit(SIG_D) == 0); // 90
    var buf: [256]u8 = undefined;
    expect(timersFile(&buf).len == 0); // 91: none left
}

var storm_tids: [2]std.atomic.Value(u32) = .{ .init(0), .init(0) };
var storm_bad: std.atomic.Value(u32) = .init(0);

/// One of two threads that make a timer first due in 20 µs, let it fire
/// a little, and delete it, over and over: the deletion meets the
/// timer's interrupt on another CPU now and then. It repeats every
/// 500 µs, not faster: on one slow CPU (TCG) a signal costs tens of
/// microseconds, and a faster one leaves the thread no time between
/// handlers to reach its `timer_delete`, as it would on Linux.
fn stormer(arg: usize) callconv(.c) u32 {
    _ = arg;
    for (0..300) |i| {
        var id: i32 = -1;
        const sev = sigEvent(abi.SIGEV.SIGNAL, SIG_STORM, i, 0);
        if (create(abi.CLOCK.MONOTONIC, &sev, &id) != 0) {
            _ = storm_bad.fetchAdd(1, .monotonic);
            continue;
        }
        if (settime(id, 0, 20 * US, 500 * US, null) != 0) _ = storm_bad.fetchAdd(1, .monotonic);
        for (0..i % 4) |_| spinABit();
        if (delete(id) != 0) _ = storm_bad.fetchAdd(1, .monotonic);
    }
    return 0;
}

fn storm() void {
    catchSignal(SIG_STORM);
    _ = spawn(&stormer, 0, &storm_tids[0]);
    _ = spawn(&stormer, 1, &storm_tids[1]);
    // This thread takes signals too meanwhile.
    while (storm_tids[0].load(.acquire) != 0 or storm_tids[1].load(.acquire) != 0) spinABit();
    join(&storm_tids[0]);
    join(&storm_tids[1]);
    expect(storm_bad.load(.acquire) == 0); // 92
    var buf: [256]u8 = undefined;
    expect(timersFile(&buf).len == 0); // 93
}

var firing_tids: [3]std.atomic.Value(u32) = .{ .init(0), .init(0), .init(0) };

/// A thread of the child that ends: a timer every millisecond to itself, then
/// a busy loop until the process ends.
fn firer(arg: usize) callconv(.c) u32 {
    _ = arg;
    var id: i32 = -1;
    const sev = sigEvent(abi.SIGEV.THREAD_ID, SIG_STORM, 0, lib.gettid());
    if (create(abi.CLOCK.MONOTONIC, &sev, &id) != 0) exitAll(3);
    if (settime(id, 0, 100 * US, MS, null) != 0) exitAll(4);
    while (true) spinABit();
}

/// A process that ends with timers firing on several CPUs: it ends, its
/// timers with it (the kernel's test looks that none is left).
fn endsFiring() void {
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        for (&firing_tids) |*w| _ = spawn(&firer, 0, w);
        var id: i32 = -1;
        const sev = sigEvent(abi.SIGEV.SIGNAL, SIG_STORM, 0, 0);
        if (create(abi.CLOCK.MONOTONIC, &sev, &id) != 0) exitAll(5);
        if (settime(id, 0, 50 * US, 500 * US, null) != 0) exitAll(6);
        sleepNs(30 * MS);
        exitAll(0);
    }
    expect(!lib.isError(pid)); // 94
    var status: u32 = 1;
    expect(lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0) == pid); // 95
    expect(status == 0); // 96
}

/// `fork` gives the child none of its parent's timers; `execve` deletes
/// a process's (a `SIGALRM` timer left armed would end the new program).
fn forkAndExec() void {
    const id = make(abi.CLOCK.MONOTONIC, sigEvent(abi.SIGEV.SIGNAL, SIG_A, 0, 0));
    arm(id, 10 * 1_000_000_000, 0);
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        if (gettime(id) != null) exitAll(1);
        var buf: [256]u8 = undefined;
        if (timersFile(&buf).len != 0) exitAll(2);
        // Its first is its own first.
        var mine: i32 = -1;
        if (create(abi.CLOCK.MONOTONIC, null, &mine) != 0 or mine != 0) exitAll(3);
        // Armed with SIGALRM, whose default ends the process, then execve.
        arm(mine, 20 * MS, 20 * MS);
        const argv = [_]?[*:0]const u8{ "/test/posixtimer", "exec_child", null };
        _ = lib.syscall6(Sys.execve, @intFromPtr("/test/posixtimer"), @intFromPtr(&argv), 0, 0, 0, 0);
        exitAll(4);
    }
    expect(!lib.isError(pid)); // 97
    var status: u32 = 1;
    expect(lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0) == pid); // 98
    expect(status == 0); // 99
    expect(gettime(id) != null); // 100: the parent's is still there
    expect(delete(id) == 0); // 101
}

/// The program `execve` ran: no timers, and nothing from the one armed
/// before it.
fn execChild() noreturn {
    var buf: [256]u8 = undefined;
    if (timersFile(&buf).len != 0) exitAll(10);
    if (gettime(0) != null) exitAll(11);
    sleepNs(100 * MS); // a SIGALRM would end it here
    exitAll(0);
}

/// Each timer counts against `RLIMIT_SIGPENDING` as long as it is there,
/// as a queued signal: `EAGAIN` beyond it.
fn limit() void {
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        const rl: abi.RLimit = .{ .cur = 4, .max = 4 };
        if (lib.syscall(Sys.setrlimit, abi.RLIMIT.SIGPENDING, @intFromPtr(&rl), 0) != 0) exitAll(1);
        const sev = sigEvent(abi.SIGEV.SIGNAL, SIG_A, 0, 0);
        var ids_made: [4]i32 = undefined;
        for (&ids_made) |*one| {
            if (create(abi.CLOCK.MONOTONIC, &sev, one) != 0) exitAll(2);
        }
        var extra: i32 = -1;
        if (create(abi.CLOCK.MONOTONIC, &sev, &extra) != err(.AGAIN)) exitAll(3);
        // A signal queued counts too: with one timer fewer, a queued
        // real-time signal takes its place.
        if (delete(ids_made[0]) != 0) exitAll(4);
        var info: [128]u8 = @splat(0);
        std.mem.writeInt(i32, info[0..4], SIG_B, .little);
        std.mem.writeInt(i32, info[8..12], -1, .little); // SI_QUEUE
        const me = lib.syscall(Sys.getpid, 0, 0, 0);
        if (lib.syscall(Sys.rt_sigqueueinfo, me, SIG_B, @intFromPtr(&info)) != 0) exitAll(5);
        if (create(abi.CLOCK.MONOTONIC, &sev, &extra) != err(.AGAIN)) exitAll(6);
        if (take(SIG_B, 0) == null) exitAll(7);
        if (create(abi.CLOCK.MONOTONIC, &sev, &extra) != 0) exitAll(8);
        exitAll(0);
    }
    expect(!lib.isError(pid)); // 102
    var status: u32 = 1;
    expect(lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0) == pid); // 103
    expect(status == 0); // 104
}

/// `/proc/self/timers`, as Linux writes it.
fn procFile() void {
    const a = make(abi.CLOCK.MONOTONIC, sigEvent(abi.SIGEV.SIGNAL, SIG_D, 0x1234, 0));
    const b = make(abi.CLOCK.REALTIME, sigEvent(abi.SIGEV.THREAD_ID, SIG_C, 0, lib.gettid()));
    const c = make(abi.CLOCK.PROCESS_CPUTIME_ID, sigEvent(abi.SIGEV.NONE, 0, 0, 0));
    var buf: [512]u8 = undefined;
    const text = timersFile(&buf);
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    var want: [512]u8 = undefined;
    const one = std.fmt.bufPrint(&want, "ID: {d}\nsignal: 37/0000000000001234\nnotify: signal/pid.{d}\nClockID: 1\n", .{ a, pid }) catch "";
    expect(std.mem.indexOf(u8, text, one) != null); // 105
    const two = std.fmt.bufPrint(&want, "ID: {d}\nsignal: 36/0000000000000000\nnotify: signal/tid.{d}\nClockID: 0\n", .{ b, lib.gettid() }) catch "";
    expect(std.mem.indexOf(u8, text, two) != null); // 106
    const three = std.fmt.bufPrint(&want, "ID: {d}\nsignal: 0/0000000000000000\nnotify: none/pid.{d}\nClockID: 2\n", .{ c, pid }) catch "";
    expect(std.mem.indexOf(u8, text, three) != null); // 107
    expect(delete(a) == 0 and delete(b) == 0 and delete(c) == 0); // 108
}
