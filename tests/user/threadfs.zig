//! `/test/threadfs`: a mount table, a root, a working directory and a
//! creation mask of one thread's own, beside the other threads of its
//! process (`unshare` with `CLONE_NEWNS` and `CLONE_FS`, and `clone` of
//! a thread without `CLONE_FS`), as Linux has them.
//!
//! What a Go program does on a thread it keeps (`runtime.LockOSThread`,
//! then `unshare(CLONE_NEWNS)`): the thread has a mount table of its own
//! and, as `CLONE_NEWNS` implies `CLONE_FS`, a working directory and a
//! mask of its own; what it mounts and where it goes is not its
//! siblings', and what they mount and where they go is not its. The
//! other way too: the first thread unshares beside it. `/proc/self` is
//! the process, which is its main thread: its mounts and its directory,
//! from whichever thread reads. A thread made by the one that unshared
//! shares all of it with `CLONE_FS`, and has a copy of the directory and
//! the mask without (in the same table); with `CLONE_NEWNS` a table of
//! its own from its first instruction. A child made by `fork` starts
//! from the forking thread's, and `execve` from the thread makes them
//! the process's: the new program runs in the thread's table and
//! directory, with its mask, and `/proc/self` says so.
//!
//! `unshare(CLONE_FS)` alone: a directory and a root of its own
//! (`chroot` by one thread), in the table the process has, where each
//! sees what the other mounts.
//!
//! A view narrowed by one thread (`myos_view`) is narrowed for a thread
//! that has its own too.
//!
//! The errors: `EPERM` for a table without `CAP_SYS_ADMIN` (a directory
//! of its own is for anyone), `EINVAL` for a flag that is not there and
//! for `CLONE_NEWNS` with `CLONE_FS` in `clone`; and `EINVAL` for
//! `CLONE_FILES` beside other threads, where Linux gives the caller a
//! copy of the descriptor table: the descriptors are the process's here.
//!
//! Each part in a process of its own, which ends with its mounts
//! mounted: the kernel's case counts that nothing is left. Exits with 0,
//! or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const MS = abi.MS;
const FUTEX = abi.FUTEX;

const CLONE_VM = 0x100;
const CLONE_FS = 0x200;
const CLONE_FILES = 0x400;
const CLONE_SIGHAND = 0x800;
const CLONE_THREAD = 0x10000;
const CLONE_NEWNS = 0x20000;
const CLONE_SETTLS = 0x80000;
const CLONE_PARENT_SETTID = 0x100000;
const CLONE_CHILD_CLEARTID = 0x200000;
/// A thread as a C library makes one.
const THREAD_FLAGS = CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD;
/// One with a root, working directory and mask of its own.
const APART_FLAGS = THREAD_FLAGS & ~@as(u64, CLONE_FS);
const AT_FDCWD: u64 = @bitCast(@as(i64, -100));

// clone_raw(flags: rdi, stack: rsi, ptid: rdx, ctid: rcx, tls: r8) -> tid.
// The new thread finds its argument and its function at the top of its
// stack, calls the function, and exits (itself only) with what it returns.
comptime {
    asm (
        \\.section .text
        \\.global clone_raw
        \\.type clone_raw, @function
        \\clone_raw:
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
extern fn clone_raw(flags: u64, stack: u64, ptid: u64, ctid: u64, tls: u64) callconv(.c) u64;

const ThreadFn = *const fn (usize) callconv(.c) u32;
const STACK_SIZE = 64 * 1024;

/// What a thread keeps about one it started.
const Handle = struct {
    /// The thread's ID, set to 0 by the kernel when it has exited.
    tid: std.atomic.Value(u32) = .init(0),
    stack: u64 = 0,
    tls: [4]u64 = .{ 0, 0, 0, 0 },
};

/// Start a thread with `flags`; the system call's answer.
fn start(h: *Handle, func: ThreadFn, flags: u64) u64 {
    h.stack = lib.mmap(0, STACK_SIZE, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.STACK);
    if (lib.isError(h.stack)) lib.exit(250);
    const top: [*]u64 = @ptrFromInt(h.stack + STACK_SIZE);
    (top - 1)[0] = @intFromPtr(func);
    (top - 2)[0] = 0;
    return clone_raw(
        flags | CLONE_SETTLS | CLONE_PARENT_SETTID | CLONE_CHILD_CLEARTID,
        @intFromPtr(top - 2),
        @intFromPtr(&h.tid),
        @intFromPtr(&h.tid),
        @intFromPtr(&h.tls),
    );
}

/// Wait until the thread has exited, as `pthread_join` does.
fn join(h: *Handle) void {
    while (true) {
        const tid = h.tid.load(.acquire);
        if (tid == 0) break;
        _ = lib.syscall6(Sys.futex, @intFromPtr(&h.tid), FUTEX.WAIT, tid, 0, 0, 0);
    }
    _ = lib.munmap(h.stack, STACK_SIZE);
}

/// How far the threads of one part have come: each waits for the other.
var stage: std.atomic.Value(u32) = .init(0);

fn reach(n: u32) void {
    stage.store(n, .release);
}

fn awaitStage(n: u32) void {
    while (stage.load(.acquire) < n) lib.yield();
}

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn unshare(flags: u64) u64 {
    return lib.syscall(Sys.unshare, flags, 0, 0);
}

fn mountOf(source: ?[*:0]const u8, target: [*:0]const u8, flags: u64) u64 {
    return lib.syscall6(Sys.mount, if (source) |s| @intFromPtr(s) else 0, @intFromPtr(target), 0, flags, 0, 0);
}

fn mkdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.mkdir, @intFromPtr(path), 0o755, 0);
}

fn rmdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.rmdir, @intFromPtr(path), 0, 0);
}

fn chdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.chdir, @intFromPtr(path), 0, 0);
}

fn umask(mask: u64) u64 {
    return lib.syscall(Sys.umask, mask, 0, 0);
}

/// Whether `path` names something.
fn there(path: [*:0]const u8) bool {
    return lib.syscall(Sys.access, @intFromPtr(path), 0, 0) == 0;
}

fn waitFor(child: u64) u64 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    if (status & 0x7f != 0) return 200;
    return @intCast((status >> 8) & 0xff);
}

fn cwdIs(want: [*:0]const u8) bool {
    var buf: [256]u8 = undefined;
    const n = lib.syscall(Sys.getcwd, @intFromPtr(&buf), buf.len, 0);
    if (lib.isError(n) or n == 0) return false;
    return std.mem.eql(u8, buf[0 .. n - 1], std.mem.span(want));
}

/// Whether `/proc/self/cwd` leads to `want`.
fn procCwdIs(want: [*:0]const u8) bool {
    var buf: [256]u8 = undefined;
    const n = lib.syscall(Sys.readlink, @intFromPtr("/proc/self/cwd"), @intFromPtr(&buf), buf.len);
    if (lib.isError(n)) return false;
    return std.mem.eql(u8, buf[0..n], std.mem.span(want));
}

/// Whether `/proc/self/mountinfo` has a mount at `at`. (Into a buffer of
/// the caller's: two threads ask.)
fn mountedAt(at: [*:0]const u8, text: []u8) bool {
    const fd = lib.open("/proc/self/mountinfo");
    if (lib.isError(fd)) return false;
    var len: usize = 0;
    while (len < text.len) {
        const n = lib.read(fd, text[len..]);
        if (lib.isError(n) or n == 0) break;
        len += n;
    }
    _ = lib.close(fd);
    var needle_buf: [128]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, " {s} ", .{std.mem.span(at)}) catch return false;
    return std.mem.indexOf(u8, text[0..len], needle) != null;
}

var text_main: [8192]u8 = undefined;
var text_thread: [8192]u8 = undefined;

/// The paths of this program, below `/tmp/threadfs-<pid>`: made once,
/// before any thread is.
const Names = struct {
    top: [96:0]u8 = undefined,
    src: [96:0]u8 = undefined,
    src_file: [96:0]u8 = undefined,
    dir: [96:0]u8 = undefined,
    /// Where each part binds `src`, and the file seen through it.
    new: [4][96:0]u8 = undefined,
    new_file: [4][96:0]u8 = undefined,
};
var names: Names = .{};

fn name(out: *[96:0]u8, comptime fmt: []const u8, args: anytype) void {
    _ = std.fmt.bufPrintSentinel(out, fmt, args, 0) catch unreachable;
}

fn makeNames(pid: u64) void {
    name(&names.top, "/tmp/threadfs-{d}", .{pid});
    name(&names.src, "/tmp/threadfs-{d}/src", .{pid});
    name(&names.src_file, "/tmp/threadfs-{d}/src/file", .{pid});
    name(&names.dir, "/tmp/threadfs-{d}/dir", .{pid});
    for (0..4) |i| {
        name(&names.new[i], "/tmp/threadfs-{d}/new{d}", .{ pid, i });
        name(&names.new_file[i], "/tmp/threadfs-{d}/new{d}/file", .{ pid, i });
    }
}

const INVAL = lib.err(.INVAL);
const PERM = lib.err(.PERM);

/// The first thread of the Go pattern's process: the other one unshares
/// beside it, and then it does beside the other.
fn asGo() noreturn {
    expect(chdir(&names.top) == 0 and umask(0o022) == 0o022, 10);
    var h: Handle = .{};
    expect(!lib.isError(start(&h, goThread, THREAD_FLAGS)), 11);
    awaitStage(1);
    // The other has a table of its own with `src` bound in it, went
    // nowhere yet and set its mask: none of it is this thread's, nor
    // the process's as `/proc/self` tells it.
    expect(!there(&names.new_file[0]) and cwdIs(&names.top), 12);
    expect(!mountedAt(&names.new[0], &text_main), 13);
    expect(umask(0o022) == 0o022, 14);
    // This thread goes elsewhere and takes a table of its own, beside
    // the other: a bind the other is not to see.
    expect(chdir(&names.dir) == 0, 15);
    expect(unshare(CLONE_NEWNS) == 0 and mountOf("none", "/", MS.REC | MS.PRIVATE) == 0, 16);
    expect(mountOf(&names.src, &names.new[1], MS.BIND) == 0 and there(&names.new_file[1]), 17);
    expect(mountedAt(&names.new[1], &text_main) and procCwdIs(&names.dir), 18);
    reach(2);
    awaitStage(3);
    // Whatever the other did since: this one is where it was.
    expect(cwdIs(&names.dir) and !there(&names.new_file[0]) and there(&names.new_file[1]) and !there(&names.new_file[2]), 19);
    expect(umask(0o022) == 0o022, 20);
    reach(4);
    // The other calls `execve`, which ends this thread.
    while (true) lib.yield();
}

/// The thread a Go program keeps: `unshare(CLONE_NEWNS)` on it.
fn goThread(_: usize) callconv(.c) u32 {
    expect(unshare(0x4000_0000) == INVAL, 30);
    // (The descriptors are the process's here: Linux gives a copy.)
    expect(unshare(CLONE_FILES) == INVAL and unshare(CLONE_NEWNS | CLONE_FILES) == INVAL, 31);
    expect(unshare(CLONE_NEWNS) == 0 and mountOf("none", "/", MS.REC | MS.PRIVATE) == 0, 32);
    expect(mountOf(&names.src, &names.new[0], MS.BIND) == 0 and there(&names.new_file[0]), 33);
    // `/proc/self` is the process, its main thread: not this one's mounts.
    expect(!mountedAt(&names.new[0], &text_thread), 34);
    expect(cwdIs(&names.top), 35);
    expect(umask(0o077) == 0o022, 36);
    reach(1);
    awaitStage(2);
    // The first thread went elsewhere and bound in a table of its own.
    expect(cwdIs(&names.top) and !there(&names.new_file[1]) and there(&names.new_file[0]), 37);
    expect(chdir(&names.new[0]) == 0 and cwdIs(&names.new[0]) and there("file"), 38);
    expect(procCwdIs(&names.dir) and mountedAt(&names.new[1], &text_thread) and !mountedAt(&names.new[0], &text_thread), 39);

    // A thread it makes as a C library does shares all of it.
    var h: Handle = .{};
    expect(!lib.isError(start(&h, sharing, THREAD_FLAGS)), 40);
    join(&h);
    expect(cwdIs(&names.src) and umask(0o077) == 0o027, 41);
    // One made without `CLONE_FS` has copies, in the same table.
    h = .{};
    expect(!lib.isError(start(&h, copying, APART_FLAGS)), 42);
    join(&h);
    expect(cwdIs(&names.src) and umask(0o077) == 0o077 and there(&names.new_file[2]), 43);
    // One made with `CLONE_NEWNS` has a table of its own at once.
    h = .{};
    expect(!lib.isError(start(&h, apart, APART_FLAGS | CLONE_NEWNS)), 44);
    join(&h);
    expect(!there(&names.new_file[3]), 45);
    expect(clone_raw(THREAD_FLAGS | CLONE_NEWNS, 0, 0, 0, 0) == INVAL, 46);

    // A child starts from the forking thread's.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child), 47);
    if (child == 0) {
        const ok = there(&names.new_file[0]) and !there(&names.new_file[1]) and cwdIs(&names.src) and umask(0) == 0o077;
        _ = lib.syscall(Sys.exit_group, if (ok) @as(u64, 0) else 1, 0, 0);
    }
    expect(waitFor(child) == 0, 48);
    reach(3);
    awaitStage(4);

    // `execve` from this thread: its table, directory and mask are the
    // new program's (`afterExec`).
    expect(chdir(&names.new[0]) == 0, 49);
    const argv = [_:null]?[*:0]const u8{ "/test/threadfs", "after", &names.new[0], &names.new[1] };
    const envp = [_:null]?[*:0]const u8{};
    _ = lib.syscall(Sys.execve, @intFromPtr("/test/threadfs"), @intFromPtr(&argv), @intFromPtr(&envp));
    expect(false, 50);
    return 0;
}

fn sharing(_: usize) callconv(.c) u32 {
    expect(there(&names.new_file[0]) and cwdIs(&names.new[0]), 60);
    expect(umask(0o027) == 0o077 and chdir(&names.src) == 0, 61);
    return 0;
}

fn copying(_: usize) callconv(.c) u32 {
    expect(there(&names.new_file[0]) and cwdIs(&names.src) and umask(0) == 0o077, 62);
    expect(chdir(&names.new[0]) == 0 and cwdIs(&names.new[0]), 63);
    expect(mountOf(&names.src, &names.new[2], MS.BIND) == 0, 64);
    return 0;
}

fn apart(_: usize) callconv(.c) u32 {
    expect(there(&names.new_file[0]) and there(&names.new_file[2]), 65);
    expect(mountOf(&names.src, &names.new[3], MS.BIND) == 0 and there(&names.new_file[3]), 66);
    return 0;
}

/// The program `goThread` ran: the process is what that thread was. The
/// directory `here` is a mount of its table and its working directory;
/// `other`, the first thread's bind, is not there.
fn afterExec(here: [*:0]const u8, other: [*:0]const u8) noreturn {
    var file_buf: [128:0]u8 = undefined;
    const other_file = (std.fmt.bufPrintSentinel(&file_buf, "{s}/file", .{std.mem.span(other)}, 0) catch lib.exit(70)).ptr;
    expect(cwdIs(here) and there("file") and !there(other_file), 71);
    expect(procCwdIs(here) and mountedAt(here, &text_main) and !mountedAt(other, &text_main), 72);
    expect(umask(0) == 0o077, 73);
    // One thread: a table of its own again is the process's.
    expect(unshare(CLONE_NEWNS | CLONE_FS | CLONE_FILES) == 0 and there("file"), 74);
    lib.exit(0);
}

/// `unshare(CLONE_FS)` by one thread: a directory and a root of its own
/// in the table the process has.
fn asFsOnly() noreturn {
    expect(unshare(CLONE_NEWNS) == 0 and mountOf("none", "/", MS.REC | MS.PRIVATE) == 0, 80);
    expect(chdir(&names.top) == 0, 81);
    var h: Handle = .{};
    expect(!lib.isError(start(&h, fsThread, THREAD_FLAGS)), 82);
    awaitStage(1);
    // Where the other went is its own; what it mounted is in the table
    // both have.
    expect(cwdIs(&names.top) and there(&names.new_file[0]), 83);
    expect(mountOf(&names.src, &names.new[1], MS.BIND) == 0 and chdir(&names.src) == 0, 84);
    reach(2);
    join(&h);
    // Its root was its own too.
    expect(there(&names.top) and cwdIs(&names.src), 85);
    lib.exit(0);
}

fn fsThread(_: usize) callconv(.c) u32 {
    expect(unshare(CLONE_FS) == 0, 90);
    expect(chdir(&names.dir) == 0 and mountOf(&names.src, &names.new[0], MS.BIND) == 0, 91);
    reach(1);
    awaitStage(2);
    expect(cwdIs(&names.dir) and there(&names.new_file[1]), 92);
    expect(lib.syscall(Sys.chroot, @intFromPtr(&names.top), 0, 0) == 0 and chdir("/") == 0, 93);
    expect(there("/src/file") and there("/new1/file") and !there(&names.top) and cwdIs("/"), 94);
    return 0;
}

/// Without `CAP_SYS_ADMIN`: no table of its own, a directory of its own.
fn asUser() noreturn {
    expect(chdir(&names.top) == 0, 100);
    expect(lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0, 101);
    var h: Handle = .{};
    expect(!lib.isError(start(&h, userThread, THREAD_FLAGS)), 102);
    join(&h);
    expect(cwdIs(&names.top), 103);
    lib.exit(0);
}

fn userThread(_: usize) callconv(.c) u32 {
    expect(unshare(CLONE_NEWNS) == PERM and unshare(CLONE_NEWNS | CLONE_FS) == PERM, 110);
    // (Refused whole: the directory is the process's still.)
    expect(chdir(&names.src) == 0 and chdir(&names.top) == 0, 111);
    expect(clone_raw(APART_FLAGS | CLONE_NEWNS, 0, 0, 0, 0) == PERM, 112);
    expect(unshare(CLONE_FS) == 0 and chdir(&names.dir) == 0 and cwdIs(&names.dir), 113);
    return 0;
}

/// A view narrowed by the first thread while another has a view of its
/// own: that one is narrowed with it.
fn asNarrowed() noreturn {
    var h: Handle = .{};
    expect(!lib.isError(start(&h, narrowedThread, THREAD_FLAGS)), 120);
    awaitStage(1);
    const paths = [_][*:0]const u8{&names.top};
    expect(lib.syscall(Sys.myos_view, @intFromPtr(&paths), paths.len, 0) == 0, 121);
    expect(!there("/test/hello") and there(&names.src_file), 122);
    reach(2);
    join(&h);
    lib.exit(0);
}

fn narrowedThread(_: usize) callconv(.c) u32 {
    expect(unshare(CLONE_NEWNS) == 0 and there("/test/hello"), 130);
    reach(1);
    awaitStage(2);
    expect(!there("/test/hello") and there(&names.src_file), 131);
    return 0;
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len == 4 and std.mem.eql(u8, std.mem.span(args[1]), "after")) afterExec(args[2], args[3]);

    makeNames(lib.syscall(Sys.getpid, 0, 0, 0));
    expect(mkdir(&names.top) == 0 and mkdir(&names.src) == 0 and mkdir(&names.dir) == 0, 1);
    for (&names.new) |*n| expect(mkdir(n) == 0, 2);
    const fd = lib.syscall6(Sys.openat, AT_FDCWD, @intFromPtr(&names.src_file), abi.O.CREAT | abi.O.WRONLY, 0o644, 0, 0);
    expect(!lib.isError(fd) and lib.close(fd) == 0, 3);

    for ([_]*const fn () noreturn{ asGo, asFsOnly, asUser, asNarrowed }) |f| {
        const child = lib.syscall(Sys.fork, 0, 0, 0);
        expect(!lib.isError(child), 4);
        if (child == 0) f();
        const code = waitFor(child);
        expect(code == 0, code);
        // None of its mounts is seen from here.
        for (&names.new_file) |*n| expect(!there(n), 5);
    }

    // Its names are gone again: nothing of the binds is in the way.
    expect(lib.syscall(Sys.unlink, @intFromPtr(&names.src_file), 0, 0) == 0, 6);
    for (&names.new) |*n| expect(rmdir(n) == 0, 7);
    expect(rmdir(&names.dir) == 0 and rmdir(&names.src) == 0 and rmdir(&names.top) == 0, 8);
    lib.exit(0);
}
