//! `/test/creds`: Linux's credentials from ring 3 (`cred.zig`), each part
//! in a child of its own, the parent staying user 0:
//!
//! - A process drops user 0 for good and tries every way back: each of
//!   the `set*id` calls, `setgroups`, `setfsuid` and `setfsgid` are
//!   refused or change nothing; it is no longer dumpable (`/proc/self` is
//!   user 0's) until it says so or runs a program, which keeps its IDs;
//!   it may not signal its parent (but may continue it: one session).
//! - The filesystem user and group: what a file is made with, and what
//!   `chown` is decided by; set by `setfsuid` within the IDs held, reset
//!   by every change of the effective one, but not by a `setresgid` that
//!   asks for nothing new.
//! - Each thread's own: a thread that drops (by the system call itself,
//!   as no C library would) leaves its process's other threads, and what
//!   `/proc/<pid>/status` says, as they were (`/proc/<pid>/task/<tid>/
//!   status` shows each thread's own); it may not signal them, and a
//!   child it forks is its user.
//! - Who may signal whom: a process of user 1000 signals another of
//!   user 1000 (which reads 1000 as the sender's user), not one of user
//!   2000, by `kill`, by group or by `rt_sigqueueinfo`, but may continue
//!   it.
//! - Supplementary groups: sorted, up to 65536, -1 and more refused.
//! - Permission bits: only the owner changes them, by path, by descriptor
//!   and by a directory's descriptor; set-group-ID dropped outside the
//!   file's group; what `mkdir` and `open` make in a set-group-ID
//!   directory (its group, a directory its bit), and `mkdir` never makes
//!   a set-user-ID directory.
//! - `kill(-1)` leaves the caller out.
//!
//! Exits with 0, or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

const NONE: u64 = 0xFFFF_FFFF;
const EPERM = lib.err(.PERM);
const EINVAL = lib.err(.INVAL);
const PR_GET_DUMPABLE = 3;
const PR_SET_DUMPABLE = 4;
const SIGUSR1 = 10;
const SIGKILL = 9;
const SIGTERM = 15;
const SIGCONT = 18;
const SI_QUEUE = -1;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn ids(nr: u64) [3]u32 {
    var v: [3]u32 = .{ 9, 9, 9 };
    _ = lib.syscall(nr, @intFromPtr(&v[0]), @intFromPtr(&v[1]), @intFromPtr(&v[2]));
    return v;
}

fn idsAre(nr: u64, want: [3]u32) bool {
    return std.mem.eql(u32, &ids(nr), &want);
}

fn wait(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

fn statOf(path: [*:0]const u8) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0) == 0) st else null;
}

var status_buf: [4096]u8 = undefined;

/// Whether `/proc/self/status` has the line `line` (with its newlines).
fn statusHas(line: []const u8) bool {
    return fileHas("/proc/self/status", line);
}

/// `/proc/self/task/<tid>/status`, in `buf`.
fn taskStatus(buf: *[64]u8, tid: u64) [*:0]const u8 {
    const s = std.fmt.bufPrint(buf, "/proc/self/task/{d}/status\x00", .{tid}) catch unreachable;
    return @ptrCast(s.ptr);
}

/// Whether the file `path` holds `line`.
fn fileHas(path: [*:0]const u8, line: []const u8) bool {
    const fd = lib.open(path);
    if (lib.isError(fd)) return false;
    defer _ = lib.close(fd);
    const n = lib.read(fd, &status_buf);
    if (lib.isError(n)) return false;
    return std.mem.indexOf(u8, status_buf[0..n], line) != null;
}

fn dumpable() u64 {
    return lib.syscall(Sys.prctl, PR_GET_DUMPABLE, 0, 0);
}

/// Run `part` in a child; its failing check is this program's.
fn run(part: *const fn () noreturn) void {
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) part();
    const status = wait(child);
    if (status & 0x7F != 0) lib.exit(200); // killed
    const code: u64 = @intCast((status >> 8) & 0xFF);
    if (code != 0) lib.exit(code);
}

pub fn main() noreturn {
    const av = lib.argv();
    if (av.len > 1 and std.mem.eql(u8, std.mem.span(av[1]), "after-exec")) afterExec();
    expect(idsAre(Sys.getresuid, .{ 0, 0, 0 }), 1);
    run(dropForGood);
    run(filesystemIds);
    run(eachThread);
    run(signals);
    run(groupLists);
    run(modes);
    run(killEveryone);
    lib.exit(0);
}

// Dropped for good, and every way back refused.

fn dropForGood() noreturn {
    const groups = [_]u32{10};
    expect(lib.syscall(Sys.setgroups, 1, @intFromPtr(&groups), 0) == 0, 10);
    expect(lib.syscall(Sys.setresgid, 100, 100, 100) == 0, 11);
    expect(lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0, 12);
    expect(idsAre(Sys.getresuid, .{ 1000, 1000, 1000 }) and idsAre(Sys.getresgid, .{ 100, 100, 100 }), 13);
    // Every way back to user 0.
    expect(lib.syscall(Sys.setuid, 0, 0, 0) == EPERM, 14);
    expect(lib.syscall(Sys.setreuid, 0, NONE, 0) == EPERM and lib.syscall(Sys.setreuid, NONE, 0, 0) == EPERM and lib.syscall(Sys.setreuid, 0, 0, 0) == EPERM, 15);
    expect(lib.syscall(Sys.setresuid, 0, NONE, NONE) == EPERM and lib.syscall(Sys.setresuid, NONE, 0, NONE) == EPERM and lib.syscall(Sys.setresuid, NONE, NONE, 0) == EPERM, 16);
    expect(lib.syscall(Sys.setgid, 0, 0, 0) == EPERM and lib.syscall(Sys.setregid, 0, NONE, 0) == EPERM and lib.syscall(Sys.setregid, NONE, 0, 0) == EPERM, 17);
    expect(lib.syscall(Sys.setresgid, NONE, 0, NONE) == EPERM and lib.syscall(Sys.setresgid, NONE, NONE, 0) == EPERM, 18);
    // Groups: not even the list it has.
    expect(lib.syscall(Sys.setgroups, 1, @intFromPtr(&groups), 0) == EPERM and lib.syscall(Sys.setgroups, 0, 0, 0) == EPERM, 19);
    // The filesystem's: the old one back, nothing changed.
    expect(lib.syscall(Sys.setfsuid, 0, 0, 0) == 1000 and lib.syscall(Sys.setfsuid, NONE, 0, 0) == 1000, 20);
    expect(lib.syscall(Sys.setfsgid, 0, 0, 0) == 100 and lib.syscall(Sys.setfsgid, NONE, 0, 0) == 100, 21);
    // Not another user either.
    expect(lib.syscall(Sys.setuid, 2000, 0, 0) == EPERM and lib.syscall(Sys.setresuid, NONE, 2000, NONE) == EPERM, 22);
    expect(idsAre(Sys.getresuid, .{ 1000, 1000, 1000 }) and idsAre(Sys.getresgid, .{ 100, 100, 100 }), 23);
    expect(statusHas("\nUid:\t1000\t1000\t1000\t1000\n") and statusHas("\nGid:\t100\t100\t100\t100\n") and statusHas("\nGroups:\t10 \n"), 24);
    // What it holds it may set; -1 is no change.
    expect(lib.syscall(Sys.setuid, 1000, 0, 0) == 0 and lib.syscall(Sys.setresuid, NONE, NONE, NONE) == 0, 25);
    expect(lib.syscall(Sys.setuid, NONE, 0, 0) == EINVAL, 26);
    // Not dumpable since it changed: /proc/self is user 0's, until it says.
    expect(dumpable() == 0 and statOf("/proc/self").?.uid == 0, 27);
    expect(lib.syscall(Sys.prctl, PR_SET_DUMPABLE, 2, 0) == EINVAL, 28);
    expect(lib.syscall(Sys.prctl, PR_SET_DUMPABLE, 1, 0) == 0 and dumpable() == 1, 29);
    const st30 = statOf("/proc/self").?; // its directory
    expect(st30.uid == 1000 and st30.gid == 100, 30);
    expect(lib.syscall(Sys.prctl, PR_SET_DUMPABLE, 0, 0) == 0 and dumpable() == 0, 31);
    // Its parent is user 0's: no signal, not even 0; but it may continue
    // it, in the same session.
    const parent = lib.syscall(Sys.getppid, 0, 0, 0);
    expect(lib.syscall(Sys.kill, parent, 0, 0) == EPERM and lib.syscall(Sys.kill, parent, SIGTERM, 0) == EPERM, 32);
    expect(lib.syscall(Sys.kill, parent, SIGCONT, 0) == 0, 33);
    // A program it runs is the same user, dumpable again.
    const name = lib.argv()[0];
    const arg_list = [_:null]?[*:0]const u8{ name, "after-exec" };
    _ = lib.syscall(Sys.execve, @intFromPtr(name), @intFromPtr(&arg_list), @intFromPtr(lib.environPointers()));
    lib.exit(34);
}

fn afterExec() noreturn {
    expect(idsAre(Sys.getresuid, .{ 1000, 1000, 1000 }) and idsAre(Sys.getresgid, .{ 100, 100, 100 }), 40);
    expect(lib.auxValue(abi.AT.SECURE).? == 0, 41);
    expect(dumpable() == 1 and statOf("/proc/self").?.uid == 1000, 42);
    expect(lib.syscall(Sys.setuid, 0, 0, 0) == EPERM and statusHas("\nGroups:\t10 \n"), 43);
    lib.exit(0);
}

// The filesystem user and group.

var path_buf: [40]u8 = undefined;

fn filesystemIds() noreturn {
    const text = std.fmt.bufPrint(path_buf[0..39], "/tmp/creds-{d}", .{lib.syscall(Sys.getpid, 0, 0, 0)}) catch unreachable;
    path_buf[text.len] = 0;
    const path: [*:0]const u8 = @ptrCast(&path_buf);
    // User 0 takes another filesystem user: what it makes is that user's.
    expect(lib.syscall(Sys.setfsuid, 1000, 0, 0) == 0 and lib.syscall(Sys.setfsuid, NONE, 0, 0) == 1000, 50);
    expect(statusHas("\nUid:\t0\t0\t0\t1000\n") and dumpable() == 0, 51);
    const f = lib.syscall(Sys.open, @intFromPtr(path), abi.O.WRONLY | abi.O.CREAT, 0o644);
    expect(!lib.isError(f), 52);
    _ = lib.close(f);
    expect(statOf(path).?.uid == 1000 and statOf(path).?.gid == 0, 53);
    // Without user 0 as its filesystem user it may not give the file away
    // (Linux takes `CAP_CHOWN` with it), but as the owner may change its
    // group to its filesystem group.
    expect(lib.syscall(Sys.chown, @intFromPtr(path), 0, NONE) == EPERM, 54);
    expect(lib.syscall(Sys.chown, @intFromPtr(path), NONE, 0) == 0, 55);
    expect(lib.syscall(Sys.setfsuid, 0, 0, 0) == 1000 and lib.syscall(Sys.chown, @intFromPtr(path), 0, 0) == 0, 56);
    // The group's, apart.
    expect(lib.syscall(Sys.setfsgid, 500, 0, 0) == 0 and statusHas("\nGid:\t0\t0\t0\t500\n"), 57);
    // A change of the effective user resets the filesystem user, not the group.
    expect(lib.syscall(Sys.setfsuid, 7, 0, 0) == 0 and lib.syscall(Sys.setuid, 0, 0, 0) == 0, 58);
    expect(statusHas("\nUid:\t0\t0\t0\t0\n") and statusHas("\nGid:\t0\t0\t0\t500\n"), 59);
    // setresgid asking for nothing new changes nothing (Linux returns
    // before); asking for the effective one it has resets it.
    expect(lib.syscall(Sys.setresgid, NONE, NONE, NONE) == 0 and statusHas("\nGid:\t0\t0\t0\t500\n"), 60);
    expect(lib.syscall(Sys.setresgid, NONE, 0, NONE) == 0 and statusHas("\nGid:\t0\t0\t0\t0\n"), 61);
    // Dropped for a while, user 0 kept as the saved one: the filesystem
    // user may be 0 again, and is then allowed what user 0's files are.
    expect(lib.syscall(Sys.setresuid, 1000, 1000, 0) == 0 and statusHas("\nUid:\t1000\t1000\t0\t1000\n"), 62);
    expect(lib.syscall(Sys.chown, @intFromPtr(path), 5, NONE) == EPERM, 63);
    expect(lib.syscall(Sys.setfsuid, 0, 0, 0) == 1000 and statusHas("\nUid:\t1000\t1000\t0\t0\n"), 64);
    expect(lib.syscall(Sys.chown, @intFromPtr(path), 5, NONE) == 0 and statOf(path).?.uid == 5, 65);
    // An ID it does not hold, without the privilege: nothing changes.
    expect(lib.syscall(Sys.setfsuid, 2000, 0, 0) == 0 and statusHas("\nUid:\t1000\t1000\t0\t0\n"), 66);
    // Back to user 0 by the saved one, and the file goes.
    expect(lib.syscall(Sys.setuid, 0, 0, 0) == 0 and idsAre(Sys.getresuid, .{ 1000, 0, 0 }), 67);
    expect(lib.syscall(Sys.setuid, 0, 0, 0) == 0 and idsAre(Sys.getresuid, .{ 0, 0, 0 }), 68);
    expect(lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0) == 0, 69);
    lib.exit(0);
}

// Each thread's own.

const CLONE_VM = 0x100;
const CLONE_FS = 0x200;
const CLONE_FILES = 0x400;
const CLONE_SIGHAND = 0x800;
const CLONE_THREAD = 0x10000;
const CLONE_CHILD_CLEARTID = 0x200000;

// creds_clone_raw(flags: rdi, stack: rsi, ptid: rdx, ctid: rcx, tls: r8)
// -> tid. The new thread finds its argument and its function at the top
// of its stack, calls the function, and exits (itself only).
comptime {
    asm (
        \\.section .text
        \\.global creds_clone_raw
        \\.type creds_clone_raw, @function
        \\creds_clone_raw:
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
extern fn creds_clone_raw(flags: u64, stack: u64, ptid: u64, ctid: u64, tls: u64) callconv(.c) u64;

const STACK_SIZE = 64 * 1024;

/// What the thread found, each 0 when as expected.
var thread_checks: std.atomic.Value(u64) = .init(0xFFFF);
var main_tid: u64 = 0;

fn droppingThread(_: usize) callconv(.c) u32 {
    var bad: u64 = 0;
    // By the system call itself: this thread alone.
    if (lib.syscall(Sys.setresuid, 1000, 1000, 1000) != 0) bad |= 1;
    if (!idsAre(Sys.getresuid, .{ 1000, 1000, 1000 })) bad |= 2;
    // The main thread is user 0's: no signal to it.
    const me = lib.syscall(Sys.getpid, 0, 0, 0);
    if (lib.syscall(Sys.tgkill, me, main_tid, 0) != EPERM) bad |= 4;
    if (lib.syscall(Sys.tgkill, me, main_tid, SIGCONT) != 0) bad |= 8; // the session's
    // Its own: any.
    if (lib.syscall(Sys.tgkill, me, lib.gettid(), 0) != 0) bad |= 16;
    // A child it forks is its user.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) lib.exit(if (idsAre(Sys.getresuid, .{ 1000, 1000, 1000 })) 0 else 1);
    if (wait(child) != 0) bad |= 32;
    // It may not take user 0 back, though the process's other thread is.
    if (lib.syscall(Sys.setuid, 0, 0, 0) != EPERM) bad |= 64;
    // Each thread's own in `/proc/<pid>/task/<tid>/status`.
    var path: [64]u8 = undefined;
    const own = taskStatus(&path, lib.gettid());
    if (!fileHas(own, "\nUid:\t1000\t1000\t1000\t1000\n")) bad |= 128;
    const main_path = taskStatus(&path, main_tid);
    if (!fileHas(main_path, "\nUid:\t0\t0\t0\t0\n")) bad |= 256;
    thread_checks.store(bad, .release);
    return 0;
}

fn eachThread() noreturn {
    main_tid = lib.gettid();
    const stack = lib.mmap(0, STACK_SIZE, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.STACK);
    expect(!lib.isError(stack), 70);
    const top: [*]u64 = @ptrFromInt(stack + STACK_SIZE);
    (top - 1)[0] = @intFromPtr(&droppingThread);
    (top - 2)[0] = 0;
    var tid: std.atomic.Value(u32) = .init(1);
    const flags = CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD | CLONE_CHILD_CLEARTID;
    expect(!lib.isError(creds_clone_raw(flags, @intFromPtr(top - 2), 0, @intFromPtr(&tid), 0)), 71);
    while (tid.load(.acquire) != 0) {
        _ = lib.syscall6(Sys.futex, @intFromPtr(&tid), abi.FUTEX.WAIT, 1, 0, 0, 0);
    }
    const bad = thread_checks.load(.acquire);
    expect(bad != 0xFFFF, 72);
    expect(bad & 3 == 0, 73);
    expect(bad & 12 == 0, 74);
    expect(bad & 16 == 0, 75);
    expect(bad & 32 == 0, 76);
    expect(bad & 64 == 0, 77);
    expect(bad & 384 == 0, 115);
    // This thread is as it was, and so is what the process shows.
    expect(idsAre(Sys.getresuid, .{ 0, 0, 0 }) and statusHas("\nUid:\t0\t0\t0\t0\n"), 78);
    // But a thread changed its identity: no longer dumpable.
    expect(dumpable() == 0, 79);
    lib.exit(0);
}

// Who may signal whom.

/// `siginfo_t` as a signal with a value carries it.
const SigInfo = extern struct {
    signo: i32 = 0,
    errno: i32 = 0,
    code: i32 = 0,
    _pad: i32 = 0,
    pid: u32 = 0,
    uid: u32 = 0,
    value: u64 = 0,
    _rest: [96]u8 = @splat(0),
};

/// A child that becomes `uid` and says so on `ready`; then, if `wait_usr1`,
/// takes `SIGUSR1` and exits with 0 if its sender was user 1000, else
/// pauses until it is killed.
fn signalled(uid: u64, ready: u64, wait_usr1: bool) noreturn {
    const set: u64 = 1 << (SIGUSR1 - 1);
    expect(lib.syscall6(Sys.rt_sigprocmask, 0, @intFromPtr(&set), 0, 8, 0, 0) == 0, 80); // SIG_BLOCK
    expect(lib.syscall(Sys.setresuid, uid, uid, uid) == 0, 81);
    _ = lib.syscall(Sys.write, ready, @intFromPtr("r"), 1);
    if (wait_usr1) {
        var info: SigInfo = .{};
        const sig = lib.syscall6(Sys.rt_sigtimedwait, @intFromPtr(&set), @intFromPtr(&info), 0, 8, 0, 0);
        lib.exit(if (sig == SIGUSR1 and info.uid == 1000 and info.code == 0) 0 else 82);
    }
    while (true) _ = lib.syscall(Sys.pause, 0, 0, 0);
}

fn signals() noreturn {
    var fds: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe, @intFromPtr(&fds), 0, 0) == 0, 83);
    const ready: u64 = @intCast(fds[1]);
    const same = lib.syscall(Sys.fork, 0, 0, 0);
    if (same == 0) signalled(1000, ready, true);
    const other = lib.syscall(Sys.fork, 0, 0, 0);
    if (other == 0) signalled(2000, ready, false);
    var two: [2]u8 = undefined;
    var got: usize = 0;
    while (got < 2) got += lib.read(@intCast(fds[0]), two[got..]);
    // Each in a group of its own.
    expect(lib.syscall(Sys.setpgid, same, same, 0) == 0 and lib.syscall(Sys.setpgid, other, other, 0) == 0, 84);
    const sender = lib.syscall(Sys.fork, 0, 0, 0);
    if (sender == 0) {
        expect(lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0, 85);
        // User 2000's: no, by any way; continuing it: yes.
        expect(lib.syscall(Sys.kill, other, 0, 0) == EPERM and lib.syscall(Sys.kill, other, SIGTERM, 0) == EPERM, 86);
        expect(lib.syscall(Sys.kill, 0 -% other, 0, 0) == EPERM, 87);
        const info: SigInfo = .{ .signo = SIGUSR1, .code = SI_QUEUE, .pid = @intCast(lib.syscall(Sys.getpid, 0, 0, 0)) };
        expect(lib.syscall(Sys.rt_sigqueueinfo, other, SIGUSR1, @intFromPtr(&info)) == EPERM, 88);
        expect(lib.syscall(Sys.kill, other, SIGCONT, 0) == 0 and lib.syscall(Sys.kill, 0 -% other, SIGCONT, 0) == 0, 89);
        // User 1000's: yes, by its ID and by its group.
        expect(lib.syscall(Sys.kill, same, 0, 0) == 0 and lib.syscall(Sys.kill, 0 -% same, 0, 0) == 0, 90);
        expect(lib.syscall(Sys.kill, same, SIGUSR1, 0) == 0, 91);
        lib.exit(0);
    }
    var status = wait(sender);
    expect(status == 0, if (status & 0x7F == 0) @intCast((status >> 8) & 0xFF) else 92);
    status = wait(same);
    expect(status == 0, if (status & 0x7F == 0) @intCast((status >> 8) & 0xFF) else 93);
    // User 0 may signal anyone.
    expect(lib.syscall(Sys.kill, other, SIGKILL, 0) == 0, 94);
    expect(wait(other) & 0x7F == SIGKILL, 95);
    lib.exit(0);
}

// Supplementary groups.

const MAX_GROUPS = 65536;

fn groupLists() noreturn {
    var small: [4]u32 = undefined;
    // getgroups' size is an int: negative is EINVAL.
    expect(lib.syscall(Sys.getgroups, 0xFFFF_FFFF, @intFromPtr(&small), 0) == EINVAL, 100);
    expect(lib.syscall(Sys.setgroups, MAX_GROUPS + 1, @intFromPtr(&small), 0) == EINVAL, 101);
    const minus_one = [_]u32{ 5, 0xFFFF_FFFF };
    expect(lib.syscall(Sys.setgroups, 2, @intFromPtr(&minus_one), 0) == EINVAL, 102);
    // Sorted, as Linux keeps them.
    const three = [_]u32{ 30, 10, 20 };
    expect(lib.syscall(Sys.setgroups, 3, @intFromPtr(&three), 0) == 0, 103);
    expect(lib.syscall(Sys.getgroups, 4, @intFromPtr(&small), 0) == 3 and small[0] == 10 and small[1] == 20 and small[2] == 30, 104);
    expect(lib.syscall(Sys.getgroups, 2, @intFromPtr(&small), 0) == EINVAL and statusHas("\nGroups:\t10 20 30 \n"), 105);
    // As many as Linux allows.
    const bytes = MAX_GROUPS * 4;
    const area = lib.mmap(0, bytes, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.PRIVATE | abi.MAP.ANONYMOUS);
    expect(!lib.isError(area), 106);
    const list: [*]u32 = @ptrFromInt(area);
    for (0..MAX_GROUPS) |i| list[i] = @intCast(MAX_GROUPS - i);
    expect(lib.syscall(Sys.setgroups, MAX_GROUPS, area, 0) == 0, 107);
    @memset(list[0..MAX_GROUPS], 0);
    expect(lib.syscall(Sys.getgroups, 0, 0, 0) == MAX_GROUPS and lib.syscall(Sys.getgroups, MAX_GROUPS, area, 0) == MAX_GROUPS, 108);
    for (0..MAX_GROUPS) |i| expect(list[i] == i + 1, 109);
    expect(statusHas("\nGroups:\t1 2 3 4 5 6 7 8 9 10 11 "), 110);
    // A child shares them.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) lib.exit(if (lib.syscall(Sys.getgroups, 0, 0, 0) == MAX_GROUPS) 0 else 1);
    expect(wait(child) == 0, 111);
    // Without the privilege: EPERM, too many or not (Linux asks
    // `may_setgroups` before the size).
    expect(lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0, 112);
    expect(lib.syscall(Sys.setgroups, MAX_GROUPS + 1, area, 0) == EPERM and lib.syscall(Sys.setgroups, 1, area, 0) == EPERM, 113);
    expect(lib.syscall(Sys.getgroups, 0, 0, 0) == MAX_GROUPS, 114);
    lib.exit(0);
}

// Permission bits, and what is made in a set-group-ID directory.

var names_buf: [5][48]u8 = undefined;

/// `/tmp/creds-<pid>-<what>` in the `i`th buffer.
fn tmpName(i: usize, pid: u64, what: []const u8) [*:0]const u8 {
    const s = std.fmt.bufPrint(names_buf[i][0..47], "/tmp/creds-{d}-{s}", .{ pid, what }) catch unreachable;
    names_buf[i][s.len] = 0;
    return @ptrCast(&names_buf[i]);
}

fn modeOf(path: [*:0]const u8) u32 {
    const st = statOf(path) orelse return 0xFFFF_FFFF;
    return st.mode & 0o7777;
}

fn modes() noreturn {
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    const root_file = tmpName(0, pid, "root");
    const shared = tmpName(1, pid, "sgid");
    const mine = tmpName(2, pid, "mine");
    var in_buf: [64]u8 = undefined;
    const made = std.fmt.bufPrintSentinel(&in_buf, "{s}/made", .{std.mem.span(shared)}, 0) catch unreachable;
    var sub_buf: [64]u8 = undefined;
    const sub = std.fmt.bufPrintSentinel(&sub_buf, "{s}/sub", .{std.mem.span(shared)}, 0) catch unreachable;
    // User 0's file, and a set-group-ID directory of group 4322 anyone
    // may write in.
    const f = lib.syscall(Sys.open, @intFromPtr(root_file), abi.O.WRONLY | abi.O.CREAT, 0o644);
    expect(!lib.isError(f), 120);
    _ = lib.close(f);
    expect(lib.syscall(Sys.mkdir, @intFromPtr(shared), 0o777, 0) == 0, 121);
    expect(lib.syscall(Sys.chown, @intFromPtr(shared), 0, 4322) == 0 and lib.syscall(Sys.chmod, @intFromPtr(shared), 0o2777, 0) == 0, 122);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        expect(lib.syscall(Sys.setgroups, 0, 0, 0) == 0, 123);
        expect(lib.syscall(Sys.setresgid, 100, 100, 100) == 0 and lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0, 124);
        _ = lib.syscall(Sys.umask, 0o022, 0, 0);
        // Another's file: not by path, not by descriptor; nothing changed.
        expect(lib.syscall(Sys.chmod, @intFromPtr(root_file), 0o666, 0) == EPERM, 125);
        expect(lib.syscall6(Sys.fchmodat, @bitCast(@as(i64, abi.AT_FDCWD)), @intFromPtr(root_file), 0o666, 0, 0, 0) == EPERM, 126);
        const fd = lib.open(root_file);
        expect(!lib.isError(fd), 127);
        expect(lib.syscall(Sys.fchmod, fd, 0o666, 0) == EPERM, 128);
        _ = lib.close(fd);
        expect(modeOf(root_file) == 0o644, 129);
        // Another's directory, by its descriptor too.
        expect(lib.syscall(Sys.chmod, @intFromPtr(shared), 0o777, 0) == EPERM, 130);
        const dfd = lib.syscall(Sys.open, @intFromPtr(shared), abi.O.RDONLY | abi.O.DIRECTORY, 0);
        expect(!lib.isError(dfd), 131);
        expect(lib.syscall(Sys.fchmod, dfd, 0o777, 0) == EPERM, 132);
        _ = lib.close(dfd);
        expect(modeOf(shared) == 0o2777, 133);
        // Its own: any bits, set-group-ID within its group.
        const g = lib.syscall(Sys.open, @intFromPtr(mine), abi.O.WRONLY | abi.O.CREAT, 0o644);
        expect(!lib.isError(g), 134);
        expect(lib.syscall(Sys.fchmod, g, 0o6750, 0) == 0 and modeOf(mine) == 0o6750, 135);
        _ = lib.close(g);
        expect(lib.syscall(Sys.chmod, @intFromPtr(mine), 0o640, 0) == 0 and modeOf(mine) == 0o640, 136);
        // Made in the set-group-ID directory: its group. A file asking
        // for set-group-ID, its maker not in that group, has it dropped,
        // and a chmod of it later too.
        const h = lib.syscall(Sys.open, @intFromPtr(made.ptr), abi.O.WRONLY | abi.O.CREAT, 0o2755);
        expect(!lib.isError(h), 137);
        _ = lib.close(h);
        const st = statOf(made.ptr) orelse lib.exit(138);
        expect(st.gid == 4322 and st.mode & 0o7777 == 0o755, 139);
        expect(lib.syscall(Sys.chmod, @intFromPtr(made.ptr), 0o2755, 0) == 0 and modeOf(made.ptr) == 0o755, 140);
        // A directory made there: the group and the bit; never set-user-ID.
        expect(lib.syscall(Sys.mkdir, @intFromPtr(sub.ptr), 0o6777, 0) == 0, 141);
        const sd = statOf(sub.ptr) orelse lib.exit(142);
        expect(sd.gid == 4322 and sd.mode & 0o7777 == 0o2755, 143);
        expect(lib.syscall(Sys.rmdir, @intFromPtr(sub.ptr), 0, 0) == 0, 144);
        // Elsewhere mkdir keeps only 01777 of what it is asked.
        expect(lib.syscall(Sys.unlink, @intFromPtr(mine), 0, 0) == 0, 145);
        expect(lib.syscall(Sys.mkdir, @intFromPtr(mine), 0o7777, 0) == 0 and modeOf(mine) == 0o1755, 146);
        const st_mine = statOf(mine) orelse lib.exit(147);
        expect(st_mine.gid == 100, 148);
        expect(lib.syscall(Sys.rmdir, @intFromPtr(mine), 0, 0) == 0, 149);
        expect(lib.syscall(Sys.unlink, @intFromPtr(made.ptr), 0, 0) == 0, 150);
        lib.exit(0);
    }
    const status = wait(child);
    _ = lib.syscall(Sys.unlink, @intFromPtr(root_file), 0, 0);
    _ = lib.syscall(Sys.rmdir, @intFromPtr(shared), 0, 0);
    expect(status & 0x7F == 0, 151);
    if (status != 0) lib.exit(@intCast((status >> 8) & 0xFF));
    lib.exit(0);
}

// kill(-1).

fn killEveryone() noreturn {
    // A user no other process is (made of the process ID, so that two
    // copies of the test at once do not meet): no one may be signalled,
    // and the caller is left out (Linux's `kill_something_info`): 0,
    // nothing pending.
    const uid = 40000 + lib.syscall(Sys.getpid, 0, 0, 0) % 20000;
    expect(lib.syscall(Sys.setresuid, uid, uid, uid) == 0, 160);
    const set: u64 = 1 << (SIGUSR1 - 1);
    expect(lib.syscall6(Sys.rt_sigprocmask, 0, @intFromPtr(&set), 0, 8, 0, 0) == 0, 161); // SIG_BLOCK
    expect(lib.syscall(Sys.kill, @bitCast(@as(i64, -1)), SIGUSR1, 0) == 0, 162);
    var pending: u64 = 0xdead;
    expect(lib.syscall(Sys.rt_sigpending, @intFromPtr(&pending), 8, 0) == 0 and pending & set == 0, 163);
    expect(lib.syscall(Sys.kill, @bitCast(@as(i64, -1)), 0, 0) == 0, 164);
    lib.exit(0);
}
