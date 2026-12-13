//! `/test/subreaper`: `PR_SET_CHILD_SUBREAPER` from ring 3. A process
//! that asks for it adopts what its descendants leave when they end, as
//! on Linux: not its parent's parent nor `init`, but the nearest
//! ancestor that asked. It is not inherited by a child. The process
//! passed over (here the one between the subreaper and the process that
//! ended) no longer counts the adopted one among its descendants, so a
//! limit on its processes (`RLIMIT_NPROC`) is not used up by children
//! it no longer has.
//!
//! This process (A) is the subreaper. Its child B, held to two processes
//! below it, starts C four times, and each C starts D and ends at once:
//! D is adopted by A, past B. D says the parent it then has, which must
//! be A, and A collects all four. Exits with 0, or with the number of
//! the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const PR = abi.PR;

const ROUNDS = 4;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn prctl(option: u64, arg: u64) u64 {
    return lib.syscall(Sys.prctl, option, arg, 0);
}

fn isSubreaper() i32 {
    var v: i32 = -1;
    if (prctl(PR.GET_CHILD_SUBREAPER, @intFromPtr(&v)) != 0) return -1;
    return v;
}

fn fork() u64 {
    return lib.syscall(Sys.fork, 0, 0, 0);
}

fn wait(pid: u64, status: *i32, options: u64) u64 {
    return lib.syscall6(Sys.wait4, pid, @intFromPtr(status), options, 0, 0, 0);
}

fn sleepMs(ms: u64) void {
    const ts: abi.TimeSpec = .{ .sec = 0, .nsec = @intCast(ms * 1_000_000) };
    _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
}

pub fn main() noreturn {
    const me = lib.syscall(Sys.getpid, 0, 0, 0);
    expect(isSubreaper() == 0, 1);
    expect(prctl(PR.GET_CHILD_SUBREAPER, 8) == lib.err(.FAULT), 2);
    expect(prctl(PR.SET_CHILD_SUBREAPER, 1) == 0 and isSubreaper() == 1, 3);
    expect(prctl(PR.SET_CHILD_SUBREAPER, 0) == 0 and isSubreaper() == 0, 4);
    expect(prctl(PR.SET_CHILD_SUBREAPER, 1) == 0, 5);

    // Not inherited.
    var status: i32 = 0;
    const plain = fork();
    if (plain == 0) lib.exit(if (isSubreaper() == 0) 0 else 1);
    expect(wait(plain, &status, 0) == plain and status == 0, 6);

    var pfd: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&pfd), 0, 0) == 0, 7);
    const b = fork();
    if (b == 0) {
        // B: two processes below it at most.
        const r: abi.RLimit = .{ .cur = 2, .max = 2 };
        if (lib.syscall(Sys.setrlimit, abi.RLIMIT.NPROC, @intFromPtr(&r), 0) != 0) lib.exit(30);
        for (0..ROUNDS) |round| {
            const c = fork();
            if (lib.isError(c)) lib.exit(40 + round);
            if (c == 0) {
                const c_pid = lib.syscall(Sys.getpid, 0, 0, 0);
                const d = fork();
                // B's count still holds a D of a round before.
                if (lib.isError(d)) lib.exit(2);
                if (d == 0) {
                    // D: waits until C has ended and it is adopted.
                    var tries: usize = 0;
                    while (lib.syscall(Sys.getppid, 0, 0, 0) == c_pid and tries < 5000) : (tries += 1) sleepMs(1);
                    const ppid: u32 = @intCast(lib.syscall(Sys.getppid, 0, 0, 0));
                    _ = lib.syscall(Sys.write, @intCast(pfd[1]), @intFromPtr(&ppid), 4);
                    lib.exit(0);
                }
                lib.exit(0);
            }
            var c_status: i32 = 0;
            if (wait(c, &c_status, 0) != c) lib.exit(50 + round);
            if (c_status != 0) lib.exit(60 + 10 * round + (@as(u32, @bitCast(c_status)) >> 8));
        }
        lib.exit(0);
    }
    expect(wait(b, &status, 0) == b, 8);
    if (status != 0) lib.exit(@as(u32, @bitCast(status)) >> 8); // B's check
    _ = lib.close(@intCast(pfd[1]));
    for (0..ROUNDS) |round| {
        var ppid: u32 = 0;
        expect(lib.read(@intCast(pfd[0]), std.mem.asBytes(&ppid)) == 4, 10 + round);
        expect(ppid == me, 15 + round);
    }
    // All four are this process's children now, and collected here.
    for (0..ROUNDS) |round| {
        const d = wait(@bitCast(@as(i64, -1)), &status, 0);
        expect(!lib.isError(d) and d != 0 and status == 0, 20 + round);
    }
    expect(wait(@bitCast(@as(i64, -1)), &status, abi.WNOHANG) == lib.err(.CHILD), 25);
    _ = lib.close(@intCast(pfd[0]));
    lib.exit(0);
}
