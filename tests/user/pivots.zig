//! `/test/pivots`: `pivot_root` is the mount table's, as on Linux: every
//! process and thread that sees the caller's table and had its root has
//! the new one after (`process.pivotBegin`, `vfs.pivotBind`).
//!
//! Under a directory of `/tmp` a small tree is made, a mount point by a
//! bind onto itself in a table of the first process's own
//! (`unshare(CLONE_NEWNS)`). Processes made from it without
//! `CLONE_NEWNS` share that table: one as it is; one that then narrowed
//! what it may do (`myos_names`), which has a view of its own made from
//! the table's (there is no `setns` here: a process is in a table by the
//! view it has, and this is the one other way into a table but being made
//! in it); one that took a root of its own in the tree (`chroot`); one
//! with three threads, of which one took a table of its own and one a
//! root and working directory of its own in the same table. One more
//! process took a table of its own. Then the first pivots, and each
//! looks: the ones that had the old root have the new one, in every call
//! that takes or gives back a path (`getcwd`, a relative path, `..` at
//! the root, `/proc/self/mountinfo`, `/proc/self/cwd`), with the old
//! root at `put_old`; the one with a root of its own keeps it; the
//! thread and the process with tables of their own see what they saw. A
//! mount the first makes after is seen by the others, and the old root
//! is taken away by one of them, for all.
//!
//! `pivot_root(".", ".")` and `umount2(".", MNT_DETACH)` as container
//! runtimes call them, with a second process in the table: it has the
//! new root too, and the old root on top of it is taken away once, by
//! whichever of them asks first.
//!
//! The machine's table is never pivoted: a process that sees it gets a
//! copy of its own, and one beside it sees what it saw.
//!
//! A process that ended has given up its table when its parent is
//! told, before it is collected: what was a mount point in it is
//! removed by `rmdir`.
//!
//! A race, a bounded number of rounds: a pivot beside two processes of
//! the table that walk paths without end, one that makes children and
//! narrows itself, and their ends. Every walk is in the old root or in
//! the new one, never in neither, and none goes back to the old one.
//!
//! Each part in processes of its own, which end with their mounts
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
const THREAD_FLAGS = CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD;
const AT_FDCWD: u64 = @bitCast(@as(i64, -100));
const NOENT = lib.err(.NOENT);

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

const Handle = struct {
    /// The thread's ID, set to 0 by the kernel when it has exited.
    tid: std.atomic.Value(u32) = .init(0),
    stack: u64 = 0,
    tls: [4]u64 = .{ 0, 0, 0, 0 },
};

fn start(h: *Handle, func: ThreadFn) u64 {
    h.stack = lib.mmap(0, STACK_SIZE, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.STACK);
    if (lib.isError(h.stack)) lib.exit(250);
    const sp: [*]u64 = @ptrFromInt(h.stack + STACK_SIZE);
    (sp - 1)[0] = @intFromPtr(func);
    (sp - 2)[0] = 0;
    return clone_raw(
        THREAD_FLAGS | CLONE_SETTLS | CLONE_PARENT_SETTID | CLONE_CHILD_CLEARTID,
        @intFromPtr(sp - 2),
        @intFromPtr(&h.tid),
        @intFromPtr(&h.tid),
        @intFromPtr(&h.tls),
    );
}

fn join(h: *Handle) void {
    while (true) {
        const tid = h.tid.load(.acquire);
        if (tid == 0) break;
        _ = lib.syscall6(Sys.futex, @intFromPtr(&h.tid), FUTEX.WAIT, tid, 0, 0, 0);
    }
    _ = lib.munmap(h.stack, STACK_SIZE);
}

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn stat(path: [*:0]const u8) u64 {
    var st: abi.Stat = undefined;
    return lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0);
}

fn there(path: [*:0]const u8) bool {
    return stat(path) == 0;
}

fn openAt(dir: u64, path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall6(Sys.openat, dir, @intFromPtr(path), flags, 0o644, 0, 0);
}

fn wait(pid: u64) u64 {
    var status: u32 = 0xffff;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    // The exit code, or 255 for a child that did not exit.
    return if (status & 0x7f == 0) (status >> 8) & 0xff else 255;
}

fn fork() u64 {
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child), 240);
    return child;
}

/// Whether the file at `path` is the tree's own.
fn inside(path: [*:0]const u8) bool {
    var buf: [16]u8 = undefined;
    const fd = openAt(AT_FDCWD, path, abi.O.RDONLY);
    if (lib.isError(fd)) return false;
    defer _ = lib.close(fd);
    const n = lib.read(fd, &buf);
    return !lib.isError(n) and std.mem.eql(u8, buf[0..n], "inside\n");
}

fn cwdIs(want: []const u8) bool {
    var buf: [128]u8 = undefined;
    const n = lib.syscall(Sys.getcwd, @intFromPtr(&buf), buf.len, 0);
    if (lib.isError(n) or n == 0) return false;
    return std.mem.eql(u8, buf[0 .. n - 1], want);
}

fn procCwdIs(want: []const u8) bool {
    var buf: [128]u8 = undefined;
    const n = lib.syscall(Sys.readlink, @intFromPtr("/proc/self/cwd"), @intFromPtr(&buf), buf.len);
    return !lib.isError(n) and std.mem.eql(u8, buf[0..n], want);
}

var info: [8192]u8 = undefined;

/// Whether `/proc/self/mountinfo` has a mount at `at`.
fn mountedAt(at: []const u8) bool {
    const fd = lib.open("/proc/self/mountinfo");
    if (lib.isError(fd)) return false;
    var len: usize = 0;
    while (len < info.len) {
        const n = lib.read(fd, info[len..]);
        if (lib.isError(n) or n == 0) break;
        len += n;
    }
    _ = lib.close(fd);
    var needle_buf: [128]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, " {s} ", .{at}) catch return false;
    return std.mem.indexOf(u8, info[0..len], needle) != null;
}

fn z(out: []u8, comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    const t = std.fmt.bufPrint(out[0 .. out.len - 1], fmt, args) catch unreachable;
    out[t.len] = 0;
    return @ptrCast(out.ptr);
}

fn mkdir(path: [*:0]const u8) bool {
    return lib.syscall(Sys.mkdir, @intFromPtr(path), 0o755, 0) == 0;
}

fn write(path: [*:0]const u8, text: []const u8) bool {
    const fd = openAt(AT_FDCWD, path, abi.O.WRONLY | abi.O.CREAT | abi.O.TRUNC);
    if (lib.isError(fd)) return false;
    defer _ = lib.close(fd);
    return lib.syscall(Sys.write, fd, @intFromPtr(text.ptr), text.len) == text.len;
}

fn chdir(path: [*:0]const u8) bool {
    return lib.syscall(Sys.chdir, @intFromPtr(path), 0, 0) == 0;
}

/// How often a mount or a pivot is asked again while the table of all
/// mounts is full: the mounts of the processes that ended just before
/// are taken apart by a thread of the kernel's, a moment after.
const PATIENCE = 20_000;

fn bind(from: [*:0]const u8, to: [*:0]const u8) bool {
    for (0..PATIENCE) |_| {
        const said = lib.syscall6(Sys.mount, @intFromPtr(from), @intFromPtr(to), 0, abi.MS.BIND, 0, 0);
        if (said != lib.err(.NOSPC)) return said == 0;
        lib.yield();
    }
    return false;
}

fn pivot(new: [*:0]const u8, put_old: [*:0]const u8) u64 {
    // (One that could not be made changed nothing: asked again.)
    for (0..PATIENCE) |_| {
        const said = lib.syscall(Sys.pivot_root, @intFromPtr(new), @intFromPtr(put_old), 0);
        if (said != lib.err(.NOSPC)) return said;
        lib.yield();
    }
    return lib.err(.NOSPC);
}

fn detach(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.umount2, @intFromPtr(path), abi.UMOUNT.DETACH, 0);
}

/// A way for one process to hold others until it says: a pipe, a byte
/// for each that waits.
const Bell = struct {
    fds: [2]i32 = .{ -1, -1 },

    fn make() Bell {
        var b: Bell = .{};
        expect(lib.syscall(Sys.pipe, @intFromPtr(&b.fds), 0, 0) == 0, 241);
        return b;
    }

    fn ring(b: *const Bell, times: usize) void {
        const bytes: [16]u8 = @splat(1);
        expect(lib.syscall(Sys.write, @intCast(b.fds[1]), @intFromPtr(&bytes), times) == times, 242);
    }

    fn hear(b: *const Bell) void {
        var byte: [1]u8 = undefined;
        expect(lib.read(@intCast(b.fds[0]), &byte) == 1, 243);
    }

    fn hearAll(b: *const Bell, times: usize) void {
        for (0..times) |_| b.hear();
    }
};

var top_buf: [48]u8 = undefined;
var root_buf: [64]u8 = undefined;
var old_buf: [72]u8 = undefined;
var sub_buf: [72]u8 = undefined;
var proc_buf: [72]u8 = undefined;
var path_buf: [128]u8 = undefined;

/// The tree, as the paths they are before a pivot.
var top: [*:0]const u8 = undefined;
var root: [*:0]const u8 = undefined;
var old: [*:0]const u8 = undefined;
var sub: [*:0]const u8 = undefined;
var proc_at: [*:0]const u8 = undefined;

/// A table of the caller's own, with the tree a mount point in it and
/// `/proc` in the tree.
fn ownTable() bool {
    if (lib.syscall(Sys.unshare, CLONE_NEWNS, 0, 0) != 0) return false;
    return bind(root, root) and bind("/proc", proc_at);
}

/// What a process that had the old root sees once the table was pivoted
/// to the tree, with the old root at `/old` if `put_old`.
fn checkFollowed(base: u64, put_old: bool) void {
    // The new root, and nothing of the old one at its old names.
    expect(inside("/etc/motd") and stat("/test/pivots") == NOENT, base + 1);
    // The working directory was the old root: it is the new one.
    expect(cwdIs("/") and procCwdIs("/"), base + 2);
    expect(inside("etc/motd") and stat("test/pivots") == NOENT, base + 3);
    // `..` at the root stays there.
    expect(inside("/../../etc/motd") and inside("../etc/motd"), base + 4);
    // The mounts, as the new root shows them.
    expect(mountedAt("/") and mountedAt("/proc") and !mountedAt(std.mem.span(root)), base + 5);
    expect(mountedAt("/old") == put_old and there("/old/test/pivots") == put_old, base + 6);
}

var ready: Bell = .{};
var first: Bell = .{};
var second: Bell = .{};

/// A process of the table, made without `CLONE_NEWNS`.
fn follower() noreturn {
    expect(cwdIs("/") and there("/test/pivots") and mountedAt(std.mem.span(root)), 20);
    ready.ring(1);
    first.hear();
    checkFollowed(20, true);
    ready.ring(1);
    second.hear();
    // A mount the pivoting process made after is the table's.
    expect(inside("/sub/motd"), 28);
    // And so is what this one takes away: the old root, for all.
    expect(detach("/old") == 0 and !there("/old/test/pivots"), 29);
    lib.exit(0);
}

/// One with a view of its own made from the table's: what stands in for
/// a process that joined.
fn joined() noreturn {
    const names = [_]abi.IoVec{.{ .base = @intFromPtr("pivots"), .len = 6 }};
    expect(lib.syscall(Sys.myos_names, @intFromPtr(&names), names.len, 0) == 0, 30);
    expect(cwdIs("/") and there("/test/pivots"), 30);
    ready.ring(1);
    first.hear();
    checkFollowed(30, true);
    ready.ring(1);
    second.hear();
    expect(inside("/sub/motd"), 38);
    lib.exit(0);
}

/// One with a root of its own in the tree: it keeps it.
fn keeper() noreturn {
    expect(lib.syscall(Sys.chroot, @intFromPtr(sub), 0, 0) == 0 and chdir("/"), 40);
    expect(there("/here") and stat("/etc/motd") == NOENT and cwdIs("/"), 41);
    ready.ring(1);
    first.hear();
    expect(there("/here") and there("here") and there("/../here"), 42);
    expect(stat("/etc/motd") == NOENT and stat("/old") == NOENT and cwdIs("/"), 43);
    ready.ring(1);
    second.hear();
    lib.exit(0);
}

/// One with a table of its own: not touched.
fn apart() noreturn {
    expect(lib.syscall(Sys.unshare, CLONE_NEWNS, 0, 0) == 0, 50);
    ready.ring(1);
    first.hear();
    expect(there("/test/pivots") and there("test/pivots") and cwdIs("/"), 51);
    expect(inside(z(&path_buf, "{s}/etc/motd", .{std.mem.span(root)})) and stat("/etc/pivots-mark") == NOENT, 52);
    expect(mountedAt(std.mem.span(root)) and !mountedAt("/old"), 53);
    ready.ring(1);
    second.hear();
    lib.exit(0);
}

/// How far the threads of `threaded` have come, and what each found (0:
/// all as it should be).
var stage: std.atomic.Value(u32) = .init(0);
var found: [2]std.atomic.Value(u32) = .{ .init(0), .init(0) };

fn awaitStage(n: u32) void {
    while (stage.load(.acquire) < n) lib.yield();
}

/// A thread with a mount table of its own: the pivot is not its.
fn tableThread(_: usize) callconv(.c) u32 {
    if (lib.syscall(Sys.unshare, CLONE_NEWNS, 0, 0) != 0) found[0].store(1, .release);
    _ = stage.fetchAdd(1, .acq_rel);
    awaitStage(3);
    var buf: [128]u8 = undefined;
    if (!there("/test/pivots") or !there("test/pivots") or !cwdIs("/")) found[0].store(2, .release);
    if (!inside(z(&buf, "{s}/etc/motd", .{std.mem.span(root)})) or stat("/etc/pivots-mark") != NOENT) found[0].store(3, .release);
    return 0;
}

/// A thread with a root and working directory of its own, in the
/// process's table: it had the old root, and has the new one.
fn fsThread(_: usize) callconv(.c) u32 {
    if (lib.syscall(Sys.unshare, CLONE_FS, 0, 0) != 0) found[1].store(1, .release);
    _ = stage.fetchAdd(1, .acq_rel);
    awaitStage(3);
    if (!inside("/etc/motd") or !inside("etc/motd") or !inside("/../etc/motd")) found[1].store(2, .release);
    if (stat("/test/pivots") != NOENT or !cwdIs("/") or !there("/old/test/pivots")) found[1].store(3, .release);
    return 0;
}

/// One with three threads.
fn threaded() noreturn {
    var a: Handle = .{};
    var b: Handle = .{};
    expect(!lib.isError(start(&a, tableThread)) and !lib.isError(start(&b, fsThread)), 60);
    awaitStage(2);
    ready.ring(1);
    first.hear();
    checkFollowed(60, true);
    stage.store(3, .release);
    join(&a);
    join(&b);
    expect(found[0].load(.acquire) == 0, 67 + @as(u64, found[0].load(.acquire)));
    expect(found[1].load(.acquire) == 0, 70 + @as(u64, found[1].load(.acquire)));
    ready.ring(1);
    second.hear();
    lib.exit(0);
}

/// The table pivoted by one of five processes in it, with one beside.
fn shared() noreturn {
    expect(ownTable() and chdir("/"), 10);
    ready = Bell.make();
    first = Bell.make();
    second = Bell.make();
    const parts = [_]*const fn () noreturn{ follower, joined, keeper, threaded, apart };
    var pids: [parts.len]u64 = undefined;
    for (parts, 0..) |f, i| {
        pids[i] = fork();
        if (pids[i] == 0) f();
    }
    ready.hearAll(parts.len);
    expect(pivot(root, old) == 0, 11);
    checkFollowed(11, true);
    first.ring(parts.len);
    ready.hearAll(parts.len);
    // A mount made after, in the table as it is now.
    expect(bind("/etc", "/sub") and inside("/sub/motd"), 18);
    second.ring(parts.len);
    for (pids, 0..) |pid, i| {
        const code = wait(pid);
        if (code != 0) lib.exit(code);
        // (The follower took the old root away.)
        if (i == 0) expect(!there("/old/test/pivots") and !mountedAt("/old"), 19);
    }
    lib.exit(0);
}

/// `pivot_root(".", ".")` by one of two processes of a table.
fn onItself() noreturn {
    expect(ownTable() and chdir("/"), 80);
    ready = Bell.make();
    first = Bell.make();
    const other = fork();
    if (other == 0) {
        ready.ring(1);
        first.hear();
        checkFollowed(90, false);
        // The old root, on top of the new one, taken away from here.
        expect(lib.syscall(Sys.umount2, @intFromPtr("."), 0, 0) == lib.err(.BUSY), 97);
        expect(detach(".") == 0, 98);
        expect(cwdIs("/") and inside("etc/motd"), 99);
        lib.exit(0);
    }
    ready.hear();
    expect(chdir(root) and pivot(".", ".") == 0, 81);
    expect(cwdIs("/") and inside("/etc/motd") and inside("etc/motd") and stat("/test/pivots") == NOENT, 82);
    first.ring(1);
    expect(wait(other) == 0, 83);
    // Once, for the table: there is none to take away now.
    expect(detach(".") == lib.err(.BUSY), 84);
    expect(inside("/etc/motd") and mountedAt("/") and !mountedAt(std.mem.span(root)), 85);
    lib.exit(0);
}

/// A process that ended has let go of its mount table by the time its
/// parent is told, before it is collected (as on Linux, where a task
/// leaves its namespaces before its parent hears): its mounts are in
/// nobody's way and `/proc/<pid>/mountinfo` has none. By the first
/// process, in the machine's table.
fn endedGone() void {
    const child = fork();
    if (child == 0) {
        expect(ownTable() and mountedAt(std.mem.span(proc_at)), 140);
        lib.exit(0);
    }
    // Ended, and still there to be waited for (`WEXITED | WNOWAIT`).
    var said: [128]u8 align(8) = @splat(0);
    expect(lib.syscall6(Sys.waitid, 1, child, @intFromPtr(&said), 4 | 0x0100_0000, 0, 0) == 0, 141);
    var buf: [64]u8 = undefined;
    const fd = lib.open(z(&buf, "/proc/{d}/mountinfo", .{child}));
    if (!lib.isError(fd)) {
        expect(lib.read(fd, &info) == 0, 142);
        _ = lib.close(fd);
    }
    // (A mount point of its table a moment ago: `EBUSY` then.)
    expect(lib.syscall(Sys.rmdir, @intFromPtr(proc_at), 0, 0) == 0 and mkdir(proc_at), 143);
    expect(wait(child) == 0, 144);
}

/// A process that sees the machine's table pivots: a copy of its own.
fn ofMachine() noreturn {
    ready = Bell.make();
    first = Bell.make();
    const other = fork();
    if (other == 0) {
        ready.ring(1);
        first.hear();
        expect(there("/test/pivots") and cwdIs("/") and inside(z(&path_buf, "{s}/etc/motd", .{std.mem.span(root)})), 105);
        lib.exit(0);
    }
    ready.hear();
    var buf: [96]u8 = undefined;
    var tail_buf: [96]u8 = undefined;
    // (`/tmp` is a mount point of the machine's.)
    const tail = std.mem.span(top)["/tmp".len..];
    expect(pivot("/tmp", z(&buf, "{s}/po", .{std.mem.span(top)})) == 0, 100);
    expect(inside(z(&tail_buf, "{s}/root/etc/motd", .{tail})) and stat("/test/pivots") == NOENT, 101);
    expect(there(z(&tail_buf, "{s}/po/test/pivots", .{tail})) and cwdIs("/"), 102);
    first.ring(1);
    expect(wait(other) == 0, 103);
    lib.exit(0);
}

const ROUNDS = 12;
/// How often a walker looks before it gives up waiting for the pivot.
const LOOKS = 4_000_000;

/// Walks beside the pivot: each in the old root or in the new one, and
/// after the first in the new one all of them.
fn walker() noreturn {
    ready.ring(1);
    var new = false;
    var after: usize = 0;
    var i: usize = 0;
    while (i < LOOKS and after < 64) : (i += 1) {
        // A name there is in both.
        expect(there("/test"), 120);
        switch (i % 3) {
            0 => {
                const r = stat("/etc/pivots-mark");
                expect(r == 0 or r == NOENT, 121);
                expect(!new or r == 0, 122);
                if (r == 0) new = true;
            },
            1 => {
                const r = stat("/test/pivots");
                expect(r == 0 or r == NOENT, 123);
                expect(!new or r == NOENT, 124);
                if (r == NOENT) new = true;
            },
            else => {
                const r = stat("etc/pivots-mark");
                expect(r == 0 or r == NOENT, 125);
                expect(!new or r == 0, 126);
            },
        }
        if (new) after += 1;
    }
    expect(new, 127);
    expect(cwdIs("/") and inside("/etc/motd") and inside("etc/motd"), 128);
    lib.exit(0);
}

/// Makes children, and narrows itself, beside the pivot: each child, made
/// before, during or after, is in the old root or in the new one.
fn maker() noreturn {
    ready.ring(1);
    for (0..24) |i| {
        if (i % 8 == 3) {
            const names = [_]abi.IoVec{.{ .base = @intFromPtr("pivots"), .len = 6 }};
            expect(lib.syscall(Sys.myos_names, @intFromPtr(&names), names.len, 0) == 0, 130);
        }
        const child = fork();
        if (child == 0) {
            expect(there("/test"), 131);
            if (!there("/test/pivots")) expect(there("/etc/pivots-mark") and inside("etc/motd"), 132);
            lib.exit(0);
        }
        const code = wait(child);
        if (code != 0) lib.exit(code);
    }
    lib.exit(0);
}

fn raced(round: usize) noreturn {
    expect(ownTable() and chdir("/"), 110);
    ready = Bell.make();
    var pids: [3]u64 = undefined;
    for (&pids, 0..) |*pid, i| {
        pid.* = fork();
        if (pid.* == 0) if (i == 2) maker() else walker();
    }
    ready.hearAll(pids.len);
    for (0..round % 4) |_| lib.yield();
    if (round % 2 == 0) {
        expect(pivot(root, old) == 0, 111);
    } else {
        expect(chdir(root) and pivot(".", ".") == 0 and detach(".") == 0, 112);
    }
    for (pids) |pid| {
        const code = wait(pid);
        if (code != 0) lib.exit(code);
    }
    lib.exit(0);
}

fn inChild(f: *const fn () noreturn) u64 {
    const child = fork();
    if (child == 0) f();
    return wait(child);
}

pub fn main() noreturn {
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    top = z(&top_buf, "/tmp/pivots-{d}", .{pid});
    root = z(&root_buf, "/tmp/pivots-{d}/root", .{pid});
    old = z(&old_buf, "/tmp/pivots-{d}/root/old", .{pid});
    sub = z(&sub_buf, "/tmp/pivots-{d}/root/sub", .{pid});
    proc_at = z(&proc_buf, "/tmp/pivots-{d}/root/proc", .{pid});
    var buf: [96]u8 = undefined;
    const r = std.mem.span(root);
    expect(mkdir(top) and mkdir(root) and mkdir(z(&buf, "{s}/po", .{std.mem.span(top)})), 1);
    for ([_][]const u8{ "etc", "sub", "old", "proc", "test" }) |d| expect(mkdir(z(&buf, "{s}/{s}", .{ r, d })), 2);
    expect(write(z(&buf, "{s}/etc/motd", .{r}), "inside\n") and write(z(&buf, "{s}/etc/pivots-mark", .{r}), "inside\n"), 3);
    expect(write(z(&buf, "{s}/sub/here", .{r}), "inside\n"), 4);
    expect(chdir("/"), 5);

    for ([_]*const fn () noreturn{ shared, onItself, ofMachine }) |t| {
        const code = inChild(t);
        if (code != 0) lib.exit(code);
        // This process, in the machine's table, is where it was.
        expect(there("/test/pivots") and cwdIs("/") and inside(z(&buf, "{s}/etc/motd", .{r})), 6);
    }
    endedGone();
    for (0..ROUNDS) |round| {
        const child = fork();
        if (child == 0) raced(round);
        const code = wait(child);
        if (code != 0) lib.exit(code);
    }
    expect(there("/test/pivots") and cwdIs("/"), 7);

    // Nothing left behind.
    for ([_][]const u8{ "/root/etc/motd", "/root/etc/pivots-mark", "/root/sub/here" }) |f| {
        expect(lib.syscall(Sys.unlink, @intFromPtr(z(&buf, "{s}{s}", .{ std.mem.span(top), f })), 0, 0) == 0, 8);
    }
    for ([_][]const u8{ "/root/etc", "/root/sub", "/root/old", "/root/proc", "/root/test", "/root", "/po", "" }) |d| {
        expect(lib.syscall(Sys.rmdir, @intFromPtr(z(&buf, "{s}{s}", .{ std.mem.span(top), d })), 0, 0) == 0, 9);
    }
    lib.exit(0);
}
