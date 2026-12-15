//! `/test/pdeathsig`: `PR_SET_PDEATHSIG` from ring 3. A process that
//! asks for a signal gets it when its parent ends, as on Linux; it is
//! not inherited by a child, and a change of identity clears it.
//!
//! This process (A) adopts what its descendants leave
//! (`PR_SET_CHILD_SUBREAPER`), so it can collect C: its child B starts C,
//! C asks for `SIGTERM` and says so, B ends, and C must end by `SIGTERM`.
//! With the argument `orphan`, what a child of a process without a
//! parent gets (`orphan`). Exits with 0, or with the number of the first
//! failing check.

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const PR = abi.PR;

const SIGTERM = 15;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn prctl(option: u64, arg: u64) u64 {
    return lib.syscall(Sys.prctl, option, arg, 0);
}

fn deathSignal() i32 {
    var v: i32 = -1;
    if (prctl(PR.GET_PDEATHSIG, @intFromPtr(&v)) != 0) return -1;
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

/// `orphan`: this process, which has no parent (the kernel's test
/// started it), starts C, which asks for `SIGKILL` and then waits
/// forever; this one ends once C has asked. The kernel's test looks for
/// C to be gone.
fn orphan() noreturn {
    var pfd: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&pfd), 0, 0) == 0, 30);
    const c = fork();
    expect(!lib.isError(c), 31);
    if (c == 0) {
        if (prctl(PR.SET_PDEATHSIG, 9) != 0) lib.exit(1);
        _ = lib.syscall(Sys.write, @intCast(pfd[1]), @intFromPtr("c"), 1);
        while (true) sleepMs(1000);
    }
    var b: [1]u8 = undefined;
    expect(lib.read(@intCast(pfd[0]), &b) == 1, 32);
    lib.exit(0);
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len == 2 and args[1][0] == 'o') orphan();
    expect(deathSignal() == 0, 1);
    expect(prctl(PR.GET_PDEATHSIG, 8) == lib.err(.FAULT), 2);
    expect(prctl(PR.SET_PDEATHSIG, 65) == lib.err(.INVAL), 3);
    expect(prctl(PR.SET_PDEATHSIG, SIGTERM) == 0 and deathSignal() == SIGTERM, 4);

    // Not inherited.
    var status: i32 = 0;
    const plain = fork();
    if (plain == 0) lib.exit(if (deathSignal() == 0) 0 else 1);
    expect(wait(plain, &status, 0) == plain and status == 0, 5);

    // A change of identity clears it.
    const changer = fork();
    if (changer == 0) {
        if (prctl(PR.SET_PDEATHSIG, SIGTERM) != 0) lib.exit(1);
        if (lib.syscall(Sys.setresuid, 1000, 1000, 1000) != 0) lib.exit(2);
        lib.exit(if (deathSignal() == 0) 0 else 3);
    }
    expect(wait(changer, &status, 0) == changer, 6);
    expect(status == 0, 10 + (@as(u32, @bitCast(status)) >> 8));
    expect(prctl(PR.SET_PDEATHSIG, 0) == 0 and deathSignal() == 0, 7);

    // The parent ends: the child gets its signal.
    expect(prctl(PR.SET_CHILD_SUBREAPER, 1) == 0, 20);
    var pfd: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&pfd), 0, 0) == 0, 21);
    const b = fork();
    if (b == 0) {
        const c = fork();
        if (lib.isError(c)) lib.exit(1);
        if (c == 0) {
            if (prctl(PR.SET_PDEATHSIG, SIGTERM) != 0) lib.exit(2);
            // Its ID twice: once for B, once for A.
            const pid: u32 = @intCast(lib.syscall(Sys.getpid, 0, 0, 0));
            const both = [2]u32{ pid, pid };
            _ = lib.syscall(Sys.write, @intCast(pfd[1]), @intFromPtr(&both), 8);
            // Waits to be ended; ends with 3 if the signal never comes.
            for (0..5000) |_| sleepMs(1);
            lib.exit(3);
        }
        var pid: u32 = 0;
        if (lib.read(@intCast(pfd[0]), @as([*]u8, @ptrCast(&pid))[0..4]) != 4) lib.exit(4);
        lib.exit(0); // C asked: now its parent ends
    }
    _ = lib.close(@intCast(pfd[1]));
    expect(wait(b, &status, 0) == b and status == 0, 22);
    var c_pid: u32 = 0;
    expect(lib.read(@intCast(pfd[0]), @as([*]u8, @ptrCast(&c_pid))[0..4]) == 4, 23);
    expect(wait(c_pid, &status, 0) == c_pid, 24);
    // Ended by SIGTERM, not by its own exit.
    expect(status & 0x7f == SIGTERM, 25);
    _ = lib.close(@intCast(pfd[0]));
    lib.exit(0);
}
