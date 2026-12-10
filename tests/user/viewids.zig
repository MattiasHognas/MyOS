//! `/test/viewids`: identities bound to a view (`viewids.zig`,
//! `myos_ids`). A child, user 0, has another of its threads narrow the
//! users and groups its view allows to 0 and 1000; then not even its
//! effective user 0 can take another (`setuid`, `setreuid`, `setresuid`,
//! the group forms and `setgroups`: `EPERM`), on this thread, on another,
//! in its child, in a child that narrows its view's paths, and in the
//! program run again by `execve`; the IDs it is allowed it can take. The
//! lists are only narrowed, and never leave out an ID the process holds.
//! It cannot give a file to a user or group the view leaves out either
//! (`chown`, VIEW-7). A server's launcher's case last: down to its one
//! user and group, then bound to them. The parent is not touched. Exits with 0, or with the
//! number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

const NONE: u64 = 0xFFFF_FFFF;

const CLONE_VM = 0x100;
const CLONE_FS = 0x200;
const CLONE_FILES = 0x400;
const CLONE_SIGHAND = 0x800;
const CLONE_THREAD = 0x10000;
const CLONE_CHILD_CLEARTID = 0x200000;

// viewids_clone_raw(flags: rdi, stack: rsi, ptid: rdx, ctid: rcx, tls: r8)
// -> tid. The new thread finds its argument and its function at the top
// of its stack, calls the function, and exits (itself only).
comptime {
    asm (
        \\.section .text
        \\.global viewids_clone_raw
        \\.type viewids_clone_raw, @function
        \\viewids_clone_raw:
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
extern fn viewids_clone_raw(flags: u64, stack: u64, ptid: u64, ctid: u64, tls: u64) callconv(.c) u64;

const STACK_SIZE = 64 * 1024;

var thread_result: std.atomic.Value(u64) = .init(0);

/// Run `func` on a thread of this process and wait for it; what it left
/// in `thread_result`.
fn onThread(func: *const fn (usize) callconv(.c) u32) u64 {
    const stack = lib.mmap(0, STACK_SIZE, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.STACK);
    expect(!lib.isError(stack), 90);
    const top: [*]u64 = @ptrFromInt(stack + STACK_SIZE);
    (top - 1)[0] = @intFromPtr(func);
    (top - 2)[0] = 0;
    var tid: std.atomic.Value(u32) = .init(1);
    thread_result.store(0xFFFF, .release);
    const flags = CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD | CLONE_CHILD_CLEARTID;
    expect(!lib.isError(viewids_clone_raw(flags, @intFromPtr(top - 2), 0, @intFromPtr(&tid), 0)), 91);
    while (tid.load(.acquire) != 0) {
        _ = lib.syscall6(Sys.futex, @intFromPtr(&tid), abi.FUTEX.WAIT, 1, 0, 0, 0);
    }
    _ = lib.munmap(stack, STACK_SIZE);
    return thread_result.load(.acquire);
}

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn wait(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

fn statusOf(status: i32, signal: u64) u64 {
    return if (status & 0x7F == 0) @intCast((status >> 8) & 0xFF) else signal;
}

fn bindIds(users: []const u32, groups: []const u32) u64 {
    return lib.syscall6(Sys.myos_ids, @intFromPtr(users.ptr), users.len, @intFromPtr(groups.ptr), groups.len, 0, 0);
}

fn setgroups(groups: []const u32) u64 {
    return lib.syscall(Sys.setgroups, groups.len, @intFromPtr(groups.ptr), 0);
}

fn stat(path: [*:0]const u8) u64 {
    var st: abi.Stat = undefined;
    return lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0);
}

const EPERM = lib.err(.PERM);

fn bindOnThread(_: usize) callconv(.c) u32 {
    thread_result.store(bindIds(&.{ 0, 1000 }, &.{ 0, 1000 }), .release);
    return 0;
}

fn takeOnThread(_: usize) callconv(.c) u32 {
    thread_result.store(lib.syscall(Sys.setuid, 2000, 0, 0), .release);
    return 0;
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len == 2 and std.mem.eql(u8, std.mem.span(args[1]), "exec-check")) execCheck();
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) bound();
    var status = wait(child);
    expect(status == 0, statusOf(status, 50));
    // The parent is not touched: another child may take any user.
    const other = lib.syscall(Sys.fork, 0, 0, 0);
    if (other == 0) lib.exit(if (lib.syscall(Sys.setuid, 2000, 0, 0) == 0 and lib.syscall(Sys.getuid, 0, 0, 0) == 2000) 0 else 1);
    status = wait(other);
    expect(status == 0, 51);
    lib.exit(0);
}

fn bound() noreturn {
    expect(onThread(bindOnThread) == 0, 10);
    // Even with an effective user 0: no other user or group.
    expect(lib.syscall(Sys.setuid, 2000, 0, 0) == EPERM, 11);
    expect(lib.syscall(Sys.setresuid, NONE, 2000, NONE) == EPERM, 12);
    expect(lib.syscall(Sys.setreuid, 2000, NONE, 0) == EPERM, 13);
    expect(lib.syscall(Sys.setgid, 2000, 0, 0) == EPERM, 14);
    expect(lib.syscall(Sys.setresgid, 2000, NONE, NONE) == EPERM, 15);
    expect(setgroups(&.{2000}) == EPERM and setgroups(&.{ 1000, 2000 }) == EPERM, 16);
    // Nothing changed by what was refused.
    expect(lib.syscall(Sys.getuid, 0, 0, 0) == 0 and lib.syscall(Sys.geteuid, 0, 0, 0) == 0 and lib.syscall(Sys.getgroups, 0, 0, 0) == 0, 17);
    // What it is allowed, it takes; and it is still where it was.
    expect(setgroups(&.{1000}) == 0 and setgroups(&.{}) == 0, 18);
    expect(lib.syscall(Sys.setresuid, NONE, 1000, NONE) == 0 and lib.syscall(Sys.geteuid, 0, 0, 0) == 1000, 19);
    expect(lib.syscall(Sys.setresuid, NONE, 0, NONE) == 0, 20);
    expect(stat("/etc/motd") == 0, 21); // the paths are the old view's
    // Only narrowed, and never without an ID it holds.
    expect(bindIds(&.{ 0, 1000, 3000 }, &.{0}) == EPERM and bindIds(&.{0}, &.{ 0, 3000 }) == EPERM, 22);
    expect(bindIds(&.{1000}, &.{ 0, 1000 }) == lib.err(.INVAL) and bindIds(&.{ 0, 1000 }, &.{1000}) == lib.err(.INVAL), 23);
    expect(bindIds(&.{}, &.{0}) == lib.err(.INVAL), 24);
    const many: [17]u32 = @splat(0);
    expect(bindIds(&many, &.{0}) == lib.err(.INVAL), 25);
    // Nor may it give a file to a user or group the view does not list,
    // though it has CAP_CHOWN; to one it lists, and to the one the file
    // has, it may.
    chownChecks();
    // Another thread is bound too.
    expect(onThread(takeOnThread) == EPERM, 26);
    // A child is, and one that narrows its view's paths keeps the lists.
    const same = lib.syscall(Sys.fork, 0, 0, 0);
    if (same == 0) {
        expect(lib.syscall(Sys.setuid, 2000, 0, 0) == EPERM and lib.syscall(Sys.setgid, 2000, 0, 0) == EPERM, 40);
        const paths = [_][*:0]const u8{"/test"};
        expect(lib.syscall(Sys.myos_view, @intFromPtr(&paths), 1, 0) == 0, 41);
        expect(lib.syscall(Sys.setuid, 2000, 0, 0) == EPERM, 42);
        // Down to user 1000 (all three, as user 0 does), and no way back.
        expect(lib.syscall(Sys.setuid, 1000, 0, 0) == 0 and lib.syscall(Sys.setuid, 0, 0, 0) == EPERM, 43);
        lib.exit(0);
    }
    const status = wait(same);
    expect(status == 0, statusOf(status, 27));
    // The program run by `execve` is.
    const argv = [_:null]?[*:0]const u8{ "viewids", "exec-check" };
    expect(lib.runArgs("/test/viewids", &argv, null) == 0, 28);
    // A server's launcher: down to the one user and group, then bound to
    // them alone.
    expect(lib.syscall(Sys.setresgid, 1000, 1000, 1000) == 0 and lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0, 29);
    expect(bindIds(&.{1000}, &.{1000}) == 0, 30);
    expect(lib.syscall(Sys.setuid, 1000, 0, 0) == 0 and lib.syscall(Sys.setuid, 0, 0, 0) == EPERM, 31);
    lib.exit(0);
}

/// `chown` in a view bound to users and groups 0 and 1000 (VIEW-7).
fn chownChecks() void {
    var buf: [64]u8 = undefined;
    const s = std.fmt.bufPrint(buf[0..63], "/tmp/viewids-{d}", .{lib.syscall(Sys.getpid, 0, 0, 0)}) catch lib.exit(80);
    buf[s.len] = 0;
    const path: [*:0]const u8 = @ptrCast(&buf);
    const fd = lib.syscall(Sys.open, @intFromPtr(path), abi.O.WRONLY | abi.O.CREAT, 0o644);
    expect(!lib.isError(fd), 80);
    _ = lib.close(fd);
    defer _ = lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0);
    const chown = struct {
        fn f(p: [*:0]const u8, u: u64, g: u64) u64 {
            return lib.syscall(Sys.chown, @intFromPtr(p), u, g);
        }
    }.f;
    expect(chown(path, 2000, NONE) == EPERM and chown(path, NONE, 2000) == EPERM, 81);
    expect(chown(path, 1000, 1000) == 0, 82);
    expect(chown(path, 1000, NONE) == 0 and chown(path, 0, 0) == 0, 83);
    var st: abi.Stat = undefined;
    expect(lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0) == 0 and st.uid == 0 and st.gid == 0, 84);
}

/// `/test/viewids exec-check`: run through `execve` by the bound child,
/// user 0 still.
fn execCheck() noreturn {
    expect(lib.syscall(Sys.geteuid, 0, 0, 0) == 0, 60);
    expect(lib.syscall(Sys.setuid, 2000, 0, 0) == EPERM and lib.syscall(Sys.setgid, 2000, 0, 0) == EPERM, 61);
    expect(lib.syscall(Sys.setuid, 1000, 0, 0) == 0 and lib.syscall(Sys.getuid, 0, 0, 0) == 1000, 62);
    lib.exit(0);
}
