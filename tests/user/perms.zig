//! `/test/perms [<directory>]`: who may read, write, run and search what,
//! from ring 3, at `/tmp` or on the filesystem mounted at the directory
//! given (`permission.zig`, `cred.permission`: Linux's
//! `generic_permission`). The parent stays user 0 and makes the files
//! and directories, with their owners and bits; each part runs in a child
//! that became user 1000 (group 100) or 1001 (group 101), or stayed user
//! 0 with some of its capabilities taken away:
//!
//! - Reading and writing by the owner's, the group's (a supplementary
//!   group too) or the others' bits alone, `O_TRUNC` as a write.
//! - A directory without search permission: nothing below it is opened,
//!   looked at, made or entered (`EACCES`, from the walk), though it can
//!   be listed; nothing made below a directory that is not there
//!   (`ENOENT`) or below a file (`ENOTDIR`), unless the way there may
//!   not be searched; one without write permission: nothing made in it or
//!   removed from it (`open`'s `O_CREAT`, `mkdir`, `symlink`, `mknod`,
//!   `link`, `unlink`, `rmdir`, `rename`), and its write bit taken away
//!   and given back between two calls is seen by each; a directory moved
//!   to another only if it may be written itself.
//! - A sticky directory: another's name not removed or renamed away
//!   (`EPERM`), one's own is, and the directory's owner removes any.
//! - A directory's bits and owner changed (`chmod`, `fchmod`, `chown`,
//!   `fchown`) while threads that are user 1000 walk through it, by its
//!   path and from it as their working directory: a walk that no change
//!   ran beside is decided by what the directory has, every walk by what
//!   it had before a change or has after it.
//! - The working directory changed, and a directory opened and closed,
//!   by one thread while threads that are user 1000 walk from them: a
//!   walk is decided by the bits of the directory it began at, which
//!   its process may have let go of meanwhile, never by another's.
//! - `execve` needs an execute bit for the caller, and user 0 one of the
//!   three; `truncate` writing; `utimensat` the owner for times named and
//!   writing for the time now.
//! - `access` by the real user, `faccessat2` with `AT_EACCESS` by the
//!   effective one, `open` by the effective one, both ways.
//! - User 0 without `CAP_DAC_OVERRIDE` and `CAP_DAC_READ_SEARCH` is
//!   anyone; with `CAP_DAC_READ_SEARCH` alone it reads and searches but
//!   does not write.
//! - `fchdir` searches the directory, as `chdir` does.
//! - A path that goes up by `..` from the working directory or a
//!   descriptor's searches the directory above by the bits it has now.
//! - A descriptor opened again by its link (`/proc/self/fd/<n>`,
//!   `/dev/fd/<n>`) is any `open` of what it is open on, by who asks now.
//! - A Unix-domain socket's path: `bind` makes a name as any call does,
//!   `connect` writes what the path names.
//!
//! What only an owner may do, and what Debian's protections add, are
//! `/test/protect`'s, which shares these helpers.
//!
//! Everything it makes is under a directory named after its process and
//! is removed again. Exits with 0, or with the number of the first
//! failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const O = abi.O;

pub const CWD: u64 = @bitCast(@as(i64, abi.AT_FDCWD));
pub const EACCES = lib.err(.ACCES);
pub const EPERM = lib.err(.PERM);
const ENOENT = lib.err(.NOENT);
const ENOTDIR = lib.err(.NOTDIR);
const AT_EACCESS = 0x200;
const R_OK = 4;
const W_OK = 2;
const X_OK = 1;
const CAP_DAC_OVERRIDE = 1;
const CAP_DAC_READ_SEARCH = 2;

pub fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

/// The program's name, in what `is` says.
pub var program: []const u8 = "perms";

/// A call's result `got` is `want` (0, or an error); else what it was is
/// said, and the program ends with `check`.
pub fn is(got: u64, want: u64, check: u64) void {
    if (got == want) return;
    const e: i64 = @bitCast(got);
    lib.print("{s}: check {d}: {d}, not {d}\n", .{ program, check, e, @as(i64, @bitCast(want)) });
    lib.exit(check);
}

pub fn wait(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

/// Wait for `child`; its failing check is this program's, and `check`
/// if it was killed.
pub fn waitOk(child: u64, check: u64) void {
    const status = wait(child);
    if (status & 0x7F != 0) lib.exit(check);
    const code: u64 = @intCast((status >> 8) & 0xFF);
    if (code != 0) lib.exit(code);
}

/// The first failing check of a part (`run`), or 0.
pub var failed: u64 = 0;

/// Run `part` in a child; its failing check is this program's (the parts
/// after it run all the same, and what they made is removed).
pub fn run(part: *const fn () noreturn) void {
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) part();
    const status = wait(child);
    const code: u64 = if (status & 0x7F != 0) 200 else @intCast((status >> 8) & 0xFF);
    if (failed == 0) failed = code;
}

/// Whether there is a disk, `/dev/nvme0n1`, as user 0 sees it.
pub var disk = false;

/// The paths, made of the directory the test works in.
pub var base_buf: [128:0]u8 = @splat(0);
pub var base_len: usize = 0;

/// The buffers `at` makes paths in, used in turn: a path stays as it is
/// until seven more were made.
var at_bufs: [8][192:0]u8 = @splat(@splat(0));
var at_next: usize = 0;

/// `name` under the test's directory.
pub fn at(name: []const u8) [*:0]const u8 {
    const buf = &at_bufs[at_next];
    at_next = (at_next + 1) % at_bufs.len;
    const s = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}/{s}", .{ base_buf[0..base_len], name }) catch lib.exit(190);
    buf[s.len] = 0;
    return @ptrCast(buf);
}

pub fn open(path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall(Sys.open, @intFromPtr(path), flags, 0o644);
}

/// `open`'s result, the descriptor closed: 0 or the error.
pub fn tryOpen(path: [*:0]const u8, flags: u64) u64 {
    const fd = open(path, flags);
    if (lib.isError(fd)) return fd;
    _ = lib.close(fd);
    return 0;
}

pub fn mkdir(path: [*:0]const u8, mode: u64) u64 {
    return lib.syscall(Sys.mkdir, @intFromPtr(path), mode, 0);
}

pub fn chmod(path: [*:0]const u8, mode: u64) u64 {
    return lib.syscall(Sys.chmod, @intFromPtr(path), mode, 0);
}

pub fn chown(path: [*:0]const u8, uid: u64, gid: u64) u64 {
    return lib.syscall(Sys.chown, @intFromPtr(path), uid, gid);
}

pub fn unlink(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0);
}

pub fn rmdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.rmdir, @intFromPtr(path), 0, 0);
}

fn rename(from: [*:0]const u8, to: [*:0]const u8) u64 {
    return lib.syscall(Sys.rename, @intFromPtr(from), @intFromPtr(to), 0);
}

fn access(path: [*:0]const u8, mode: u64) u64 {
    return lib.syscall(Sys.access, @intFromPtr(path), mode, 0);
}

fn eaccess(path: [*:0]const u8, mode: u64) u64 {
    return lib.syscall6(Sys.faccessat2, CWD, @intFromPtr(path), mode, AT_EACCESS, 0, 0);
}

pub fn statOf(path: [*:0]const u8) u64 {
    var st: abi.Stat = undefined;
    return lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0);
}

/// A file at `path` holding "text", owned by `uid` and `gid`, of `mode`.
pub fn file(path: [*:0]const u8, uid: u64, gid: u64, mode: u64, check: u64) void {
    const fd = open(path, O.WRONLY | O.CREAT | O.TRUNC);
    expect(!lib.isError(fd), check);
    expect(lib.syscall(Sys.write, fd, @intFromPtr("text"), 4) == 4, check);
    _ = lib.close(fd);
    expect(chown(path, uid, gid) == 0 and chmod(path, mode) == 0, check);
}

/// A directory at `path`, owned by `uid` and `gid`, of `mode`.
pub fn dir(path: [*:0]const u8, uid: u64, gid: u64, mode: u64, check: u64) void {
    expect(mkdir(path, 0o700) == 0, check);
    expect(chown(path, uid, gid) == 0 and chmod(path, mode) == 0, check);
}

/// Copy this program to `to`, owned by user 0, of `mode`.
pub fn copySelf(to: [*:0]const u8, mode: u64, check: u64) void {
    const in = lib.open(lib.argv()[0]);
    expect(!lib.isError(in), check);
    defer _ = lib.close(in);
    const out = open(to, O.WRONLY | O.CREAT | O.TRUNC);
    expect(!lib.isError(out), check);
    defer _ = lib.close(out);
    while (true) {
        const n = lib.syscall6(Sys.copy_file_range, in, 0, out, 0, 1 << 20, 0);
        expect(!lib.isError(n), check);
        if (n == 0) break;
    }
    expect(chmod(to, mode) == 0, check);
}

/// Down to `uid` and `gid` (real, effective and saved), with the
/// supplementary groups `groups`.
pub fn become(uid: u64, gid: u64, groups: []const u32) void {
    is(lib.syscall(Sys.setgroups, groups.len, @intFromPtr(groups.ptr), 0), 0, 180);
    is(lib.syscall(Sys.setresgid, gid, gid, gid), 0, 181);
    is(lib.syscall(Sys.setresuid, uid, uid, uid), 0, 182);
}

/// The calling thread's effective capabilities made `effective` (within
/// the permitted ones, which stay).
pub fn setEffective(effective: u64) void {
    var h: abi.CapHeader = .{ .version = abi.CAP_VERSION.V3, .pid = 0 };
    var d: [2]abi.CapData = undefined;
    is(lib.syscall(Sys.capget, @intFromPtr(&h), @intFromPtr(&d), 0), 0, 183);
    d[0].effective = @truncate(effective);
    d[1].effective = @truncate(effective >> 32);
    is(lib.syscall(Sys.capset, @intFromPtr(&h), @intFromPtr(&d), 0), 0, 184);
}

/// `execve` of `path` in a child, which exits with 0 if it runs (this
/// program, asked to say nothing more): 0, or the error `execve` gave.
pub fn runs(path: [*:0]const u8) u64 {
    var fds: [2]i32 = undefined;
    is(lib.syscall(Sys.pipe, @intFromPtr(&fds), 0, 0), 0, 185);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        const arg_list = [_:null]?[*:0]const u8{ path, "ran" };
        const r = lib.syscall(Sys.execve, @intFromPtr(path), @intFromPtr(&arg_list), @intFromPtr(lib.environPointers()));
        _ = lib.syscall(Sys.write, @intCast(fds[1]), @intFromPtr(&r), 8);
        lib.exit(1);
    }
    _ = lib.close(@intCast(fds[1]));
    const status = wait(child);
    var r: u64 = 0;
    const n = lib.read(@intCast(fds[0]), std.mem.asBytes(&r));
    _ = lib.close(@intCast(fds[0]));
    if (n == 8) return r; // `execve` failed and said why
    return if (status == 0) 0 else 0xdead;
}

pub fn main() noreturn {
    const av = lib.argv();
    if (av.len > 1 and std.mem.eql(u8, std.mem.span(av[1]), "ran")) lib.exit(0);
    const where: []const u8 = if (av.len > 1) std.mem.span(av[1]) else "/tmp";
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    const s = std.fmt.bufPrint(base_buf[0 .. base_buf.len - 1], "{s}/perms-{d}", .{ where, pid }) catch lib.exit(191);
    base_len = s.len;
    _ = lib.syscall(Sys.umask, 0, 0, 0);
    is(mkdir(@ptrCast(&base_buf), 0o755), 0, 1);
    disk = statOf("/dev/nvme0n1") == 0;

    // What the parts look at, made by user 0.
    file(at("mine"), 1000, 100, 0o600, 2); // user 1000's alone
    file(at("not-owner"), 1000, 100, 0o077, 3); // everyone's but its owner's
    file(at("group"), 0, 100, 0o640, 4); // group 100 reads it
    file(at("readable"), 0, 0, 0o644, 5);
    file(at("everyones"), 0, 0, 0o666, 6);
    file(at("root-only"), 0, 0, 0o600, 7);
    dir(at("private"), 1000, 100, 0o700, 8); // user 1000's alone
    file(at("private/f"), 1000, 100, 0o644, 9);
    dir(at("listable"), 0, 0, 0o744, 10); // listed by anyone, searched by none
    file(at("listable/f"), 0, 0, 0o644, 11);
    dir(at("locked"), 0, 0, 0o755, 12); // nothing made or removed by others
    file(at("locked/f"), 1000, 100, 0o666, 13);
    dir(at("locked/d"), 1000, 100, 0o777, 14);
    dir(at("shared"), 0, 0, 0o777, 15); // anyone makes and removes
    dir(at("sticky"), 0, 0, 0o1777, 16); // anyone makes, the owner removes
    dir(at("owned-sticky"), 1001, 101, 0o1777, 17); // as /tmp, of user 1001
    copySelf(at("run-all"), 0o755, 18);
    copySelf(at("run-owner"), 0o700, 19);
    copySelf(at("run-none"), 0o644, 20);
    copySelf(at("run-other"), 0o001, 21);

    run(readWrite);
    run(byGroups);
    run(search);
    run(searchWhileChanged);
    run(searchWhileLeft);
    run(makeAndRemove);
    run(sticky);
    run(execute);
    run(truncateAndTimes);
    run(accessRealIds);
    run(effectiveRoot);
    run(capabilities);
    run(fchdirSearch);
    run(searchAbove);
    run(reopenChecked);
    run(unixPaths);

    // Everything goes again, whatever a part left (user 0 searches and
    // removes anywhere): the cases after this one start with nothing of
    // it.
    const fd = open(@ptrCast(&base_buf), O.RDONLY | O.DIRECTORY);
    const removed = !lib.isError(fd) and removeIn(fd, 0);
    if (!lib.isError(fd)) _ = lib.close(fd);
    expect(rmdir(@ptrCast(&base_buf)) == 0 and removed, if (failed != 0) failed else 197);
    lib.exit(failed);
}

/// What is in the directory `parent`, removed, directories with what is in
/// them (`depth` deep already); false if something could not be.
pub fn removeIn(parent: u64, depth: usize) bool {
    if (depth > 4) return false;
    var block: [1024]u8 align(8) = undefined;
    var ok = true;
    while (true) {
        const n = lib.syscall(Sys.getdents64, parent, @intFromPtr(&block), block.len);
        if (lib.isError(n)) return false;
        if (n == 0) return ok;
        var removed_one = false;
        var pos: usize = 0;
        while (pos < n) {
            const reclen = std.mem.readInt(u16, block[pos + 16 ..][0..2], .little);
            if (reclen < 20 or pos + reclen > n) return false;
            const kind = block[pos + 18];
            const name: [*:0]const u8 = @ptrCast(&block[pos + 19]);
            pos += reclen;
            const plain = std.mem.span(name);
            if (std.mem.eql(u8, plain, ".") or std.mem.eql(u8, plain, "..")) continue;
            if (kind == 4) { // DT_DIR
                const sub = lib.syscall6(Sys.openat, parent, @intFromPtr(name), O.RDONLY | O.DIRECTORY, 0, 0, 0);
                if (lib.isError(sub)) return false;
                ok = removeIn(sub, depth + 1) and ok;
                _ = lib.close(sub);
            }
            const flags: u64 = if (kind == 4) abi.AT_REMOVEDIR else 0;
            if (lib.syscall(Sys.unlinkat, parent, @intFromPtr(name), flags) == 0) removed_one = true else ok = false;
        }
        // Listed again from the start: names were removed under the
        // listing's position.
        if (!removed_one) return ok;
        _ = lib.syscall(Sys.lseek, parent, 0, 0);
    }
}

/// The owner's, the group's and the others' bits: each class by its own
/// alone; `O_TRUNC` writes.
fn readWrite() noreturn {
    become(1000, 100, &.{});
    is(tryOpen(at("mine"), O.RDWR), 0, 30);
    // The owner by the owner's bits, though the others' allow more.
    is(tryOpen(at("not-owner"), O.RDONLY), EACCES, 31);
    is(tryOpen(at("readable"), O.RDONLY), 0, 32);
    is(tryOpen(at("readable"), O.WRONLY), EACCES, 33);
    is(tryOpen(at("readable"), O.RDWR), EACCES, 34);
    is(tryOpen(at("readable"), O.RDONLY | O.TRUNC), EACCES, 35);
    is(tryOpen(at("everyones"), O.RDWR | O.TRUNC), 0, 36);
    is(tryOpen(at("root-only"), O.RDONLY), EACCES, 37);
    // A directory is opened for reading by its read bit.
    is(tryOpen(at("listable"), O.RDONLY | O.DIRECTORY), 0, 38);
    is(tryOpen(at("private"), O.RDONLY | O.DIRECTORY), 0, 39);
    // Devices by their nodes' modes: /dev/null anyone's (0666), a disk
    // user 0's alone (0600, as Linux's devtmpfs makes it).
    is(tryOpen("/dev/null", O.RDWR), 0, 23);
    if (disk) expect(tryOpen("/dev/nvme0n1", O.RDONLY) == EACCES, 24);
    lib.exit(0);
}

/// The group's bits: by the filesystem group, or a supplementary one.
fn byGroups() noreturn {
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        become(1001, 101, &.{});
        is(tryOpen(at("group"), O.RDONLY), EACCES, 40);
        // The others' bits for user 1001, everyone's but the owner's.
        is(tryOpen(at("not-owner"), O.RDWR), 0, 41);
        lib.exit(0);
    }
    waitOk(child, 42);
    become(1001, 101, &.{ 7, 100 });
    is(tryOpen(at("group"), O.RDONLY), 0, 43);
    is(tryOpen(at("group"), O.WRONLY), EACCES, 44);
    lib.exit(0);
}

/// A directory without search permission: what is in it is out of
/// reach to every call that walks to it, though it is listed.
fn search() noreturn {
    // Its owner reaches all of it.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        // In user 1001's group: the owner's bits decide.
        become(1000, 101, &.{});
        is(tryOpen(at("private/f"), O.RDONLY), 0, 59);
        is(lib.syscall(Sys.chdir, @intFromPtr(at("private")), 0, 0), 0, 60);
        is(tryOpen("f", O.RDONLY), 0, 61);
        lib.exit(0);
    }
    waitOk(child, 62);
    become(1001, 101, &.{});
    is(tryOpen(at("private/f"), O.RDONLY), EACCES, 50);
    is(statOf(at("private/f")), EACCES, 51);
    is(tryOpen(at("private"), O.RDONLY | O.DIRECTORY), EACCES, 52);
    is(lib.syscall(Sys.chdir, @intFromPtr(at("private")), 0, 0), EACCES, 53);
    is(tryOpen(at("private/new"), O.WRONLY | O.CREAT), EACCES, 54);
    is(mkdir(at("private/none/d"), 0o755), EACCES, 259); // not ENOENT: not searched
    // Read, not searched: listed, nothing in it reached.
    const fd = open(at("listable"), O.RDONLY | O.DIRECTORY);
    expect(!lib.isError(fd), 55);
    var buf: [512]u8 align(8) = undefined;
    const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&buf), buf.len);
    expect(!lib.isError(n) and n > 0, 56);
    _ = lib.close(fd);
    is(tryOpen(at("listable/f"), O.RDONLY), EACCES, 57);
    is(lib.syscall(Sys.chdir, @intFromPtr(at("listable")), 0, 0), EACCES, 58);
    lib.exit(0);
}

const CLONE_VM = 0x100;
const CLONE_FS = 0x200;
const CLONE_FILES = 0x400;
const CLONE_SIGHAND = 0x800;
const CLONE_THREAD = 0x10000;
const CLONE_CHILD_CLEARTID = 0x200000;

// perms_clone_raw(flags: rdi, stack: rsi, ptid: rdx, ctid: rcx, tls: r8)
// -> tid. The new thread finds its argument and its function at the top
// of its stack, calls the function, and exits (itself only).
comptime {
    asm (
        \\.section .text
        \\.global perms_clone_raw
        \\.type perms_clone_raw, @function
        \\perms_clone_raw:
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
extern fn perms_clone_raw(flags: u64, stack: u64, ptid: u64, ctid: u64, tls: u64) callconv(.c) u64;

const STACK_SIZE = 64 * 1024;
const WALKERS = 3;

/// What the directory `gate` has in turn, each one call from the one
/// before (and the first from the last), and whether user 1000 of group
/// 100 may search it then.
const Gate = struct { mode: u64, uid: u64, gid: u64, open: bool };
const gates = [_]Gate{
    .{ .mode = 0o755, .uid = 0, .gid = 0, .open = true }, // the others' bit
    .{ .mode = 0o700, .uid = 0, .gid = 0, .open = false },
    .{ .mode = 0o700, .uid = 1000, .gid = 0, .open = true }, // its owner's
    .{ .mode = 0o070, .uid = 1000, .gid = 0, .open = false }, // its owner's alone decides
    .{ .mode = 0o070, .uid = 0, .gid = 100, .open = true }, // its group's
    .{ .mode = 0o070, .uid = 0, .gid = 0, .open = false },
};

/// Twice the number of changes made, and one more while one is being
/// made: a walk that read the same even number before and after ran
/// beside no change.
var gate_phase: std.atomic.Value(u64) = .init(0);
/// The last phase each walking thread saw a walk through, both ways.
var gate_seen: [WALKERS]std.atomic.Value(u64) = @splat(.init(1));
/// The first check a walking thread failed, or 0.
var gate_bad: std.atomic.Value(u64) = .init(0);
var gate_stop: std.atomic.Value(bool) = .init(false);
/// `gate/in/f` by its whole path.
var gate_path: [192:0]u8 = @splat(0);

/// What a walk through `gate` said: right for the phase it ran in?
fn gateWalk(path: [*:0]const u8) bool {
    const before = gate_phase.load(.seq_cst);
    const r = tryOpen(path, O.RDONLY);
    const after = gate_phase.load(.seq_cst);
    if (r != 0 and r != EACCES) return false;
    if (before != after or before & 1 != 0) return true; // beside a change: either
    return (r == 0) == gates[(before / 2) % gates.len].open;
}

fn walkingThread(n: usize) callconv(.c) u32 {
    // By the system calls themselves: this thread alone.
    if (lib.syscall(Sys.setresgid, 100, 100, 100) != 0 or lib.syscall(Sys.setresuid, 1000, 1000, 1000) != 0) {
        _ = gate_bad.cmpxchgStrong(0, 171, .seq_cst, .seq_cst);
        return 0;
    }
    while (!gate_stop.load(.seq_cst)) {
        const phase = gate_phase.load(.seq_cst);
        // By its name, and from it: the threads' working directory.
        if (!gateWalk(@ptrCast(&gate_path))) {
            _ = gate_bad.cmpxchgStrong(0, 172, .seq_cst, .seq_cst);
            return 0;
        }
        if (!gateWalk("in/f")) {
            _ = gate_bad.cmpxchgStrong(0, 173, .seq_cst, .seq_cst);
            return 0;
        }
        if (phase & 1 == 0 and gate_phase.load(.seq_cst) == phase) gate_seen[n].store(phase, .seq_cst);
    }
    return 0;
}

/// A directory's bits and owner changed while threads that are user
/// 1000 walk through it: every state it is given is seen by each of
/// them, and no walk is decided by anything else.
fn searchWhileChanged() noreturn {
    dir(at("gate"), 0, 0, 0o755, 174);
    dir(at("gate/in"), 0, 0, 0o755, 174);
    file(at("gate/in/f"), 0, 0, 0o644, 174);
    const whole = std.mem.span(at("gate/in/f"));
    @memcpy(gate_path[0..whole.len], whole);
    const gate = at("gate");
    is(lib.syscall(Sys.chdir, @intFromPtr(gate), 0, 0), 0, 175);
    const fd = open(gate, O.RDONLY | O.DIRECTORY);
    expect(!lib.isError(fd), 175);

    var tids: [WALKERS]std.atomic.Value(u32) = @splat(.init(1));
    for (&tids, 0..) |*tid, n| {
        const stack = lib.mmap(0, STACK_SIZE, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.STACK);
        expect(!lib.isError(stack), 176);
        const top: [*]u64 = @ptrFromInt(stack + STACK_SIZE);
        (top - 1)[0] = @intFromPtr(&walkingThread);
        (top - 2)[0] = n;
        const flags = CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD | CLONE_CHILD_CLEARTID;
        expect(!lib.isError(perms_clone_raw(flags, @intFromPtr(top - 2), 0, @intFromPtr(tid), 0)), 176);
    }

    // Each state in turn, several times round, by the path and by the
    // descriptor in turn; the next only when every thread has walked
    // through this one.
    var bad: u64 = 0;
    var change: usize = 0;
    rounds: while (change < 8 * gates.len) : (change += 1) {
        const phase = gate_phase.load(.seq_cst);
        while (true) {
            if (gate_bad.load(.seq_cst) != 0) break :rounds;
            var all = true;
            for (&gate_seen) |*seen| all = all and seen.load(.seq_cst) == phase;
            if (all) break;
            lib.yield();
        }
        const was = gates[change % gates.len];
        const to = gates[(change + 1) % gates.len];
        _ = gate_phase.fetchAdd(1, .seq_cst);
        const by_path = (change / gates.len) & 1 == 0;
        const r = if (to.mode != was.mode)
            (if (by_path) chmod(gate, to.mode) else lib.syscall(Sys.fchmod, fd, to.mode, 0))
        else if (by_path) chown(gate, to.uid, to.gid) else lib.syscall(Sys.fchown, fd, to.uid, to.gid);
        _ = gate_phase.fetchAdd(1, .seq_cst);
        if (r != 0) {
            bad = 177;
            break;
        }
    }
    gate_stop.store(true, .seq_cst);
    for (&tids) |*tid| {
        while (tid.load(.acquire) != 0) _ = lib.syscall6(Sys.futex, @intFromPtr(tid), abi.FUTEX.WAIT, 1, 0, 0, 0);
    }
    _ = lib.close(fd);
    expect(bad == 0, bad);
    const walked = gate_bad.load(.seq_cst);
    expect(walked == 0, walked);
    lib.exit(0);
}

/// How often the working directory is changed and a directory opened
/// and closed beside the walks of `searchWhileLeft`.
const LEFT_ROUNDS = 3000;
/// The number the directory opened in turn has (the lowest free one,
/// each time: the walking threads open nothing).
var left_fd: std.atomic.Value(u64) = .init(0);
/// How often each walking thread was refused, and found nothing.
var left_refused: [WALKERS]std.atomic.Value(u64) = @splat(.init(0));
var left_missing: [WALKERS]std.atomic.Value(u64) = @splat(.init(0));
var left_bad: std.atomic.Value(u64) = .init(0);
var left_stop: std.atomic.Value(bool) = .init(false);

fn leavingThread(n: usize) callconv(.c) u32 {
    if (lib.syscall(Sys.setresgid, 100, 100, 100) != 0 or lib.syscall(Sys.setresuid, 1000, 1000, 1000) != 0) {
        _ = left_bad.cmpxchgStrong(0, 251, .seq_cst, .seq_cst);
        return 0;
    }
    while (!left_stop.load(.seq_cst)) {
        // From the working directory, then from the descriptor: `x` is
        // in the closed directory alone, so it is never found.
        const by_cwd = statOf("x");
        const by_fd = lib.syscall6(Sys.faccessat, left_fd.load(.seq_cst), @intFromPtr("x"), 0, 0, 0, 0);
        if (by_cwd == 0 or by_fd == 0) {
            _ = left_bad.cmpxchgStrong(0, 252, .seq_cst, .seq_cst);
            return 0;
        }
        if (by_cwd != EACCES and by_cwd != ENOENT) {
            _ = left_bad.cmpxchgStrong(0, 253, .seq_cst, .seq_cst);
            return 0;
        }
        const count = if (by_cwd == EACCES) &left_refused[n] else &left_missing[n];
        _ = count.fetchAdd(1, .seq_cst);
    }
    return 0;
}

/// The working directory changed, and a directory opened and closed,
/// by one thread while threads that are user 1000 walk from them: a
/// walk begins at a directory its process may have let go of by the
/// time it searches it, and is decided by that directory's bits all the
/// same, never by what is kept of another. Of three directories one is
/// closed to user 1000, and that one alone has the name the threads
/// ask for.
fn searchWhileLeft() noreturn {
    dir(at("left"), 0, 0, 0o755, 254);
    dir(at("left/closed"), 0, 0, 0o700, 254);
    file(at("left/closed/x"), 0, 0, 0o644, 254);
    dir(at("left/b"), 0, 0, 0o755, 254);
    dir(at("left/c"), 0, 0, 0o755, 254);
    var names: [3][192:0]u8 = undefined;
    for ([_][]const u8{ "left/closed", "left/b", "left/c" }, &names) |name, *to| {
        const whole = std.mem.span(at(name));
        @memcpy(to[0..whole.len], whole);
        to[whole.len] = 0;
    }
    is(lib.syscall(Sys.chdir, @intFromPtr(&names[0]), 0, 0), 0, 254);
    const first = open(@ptrCast(&names[0]), O.RDONLY | O.DIRECTORY);
    expect(!lib.isError(first), 254);
    left_fd.store(first, .seq_cst);

    var tids: [WALKERS]std.atomic.Value(u32) = @splat(.init(1));
    for (&tids, 0..) |*tid, n| {
        const stack = lib.mmap(0, STACK_SIZE, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.STACK);
        expect(!lib.isError(stack), 254);
        const top: [*]u64 = @ptrFromInt(stack + STACK_SIZE);
        (top - 1)[0] = @intFromPtr(&leavingThread);
        (top - 2)[0] = n;
        const flags = CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD | CLONE_CHILD_CLEARTID;
        expect(!lib.isError(perms_clone_raw(flags, @intFromPtr(top - 2), 0, @intFromPtr(tid), 0)), 254);
    }

    // Each directory in turn the working directory, and the one after
    // it open at the descriptor: what the one before was held by is let
    // go of with every call.
    var bad: u64 = 0;
    var fd = first;
    var round: usize = 0;
    while (round < LEFT_ROUNDS and bad == 0 and left_bad.load(.seq_cst) == 0) : (round += 1) {
        if (lib.syscall(Sys.chdir, @intFromPtr(&names[round % 3]), 0, 0) != 0) bad = 254;
        if (lib.close(fd) != 0) bad = 254;
        fd = open(@ptrCast(&names[(round + 1) % 3]), O.RDONLY | O.DIRECTORY);
        if (fd != first) bad = 254;
    }
    // Every thread has walked from the closed directory and from an
    // open one before the end.
    for ([_]usize{ 0, 1 }) |which| {
        if (bad != 0 or lib.syscall(Sys.chdir, @intFromPtr(&names[which]), 0, 0) != 0) break;
        const counts = if (which == 0) &left_refused else &left_missing;
        var before: [WALKERS]u64 = undefined;
        for (counts, &before) |*c, *b| b.* = c.load(.seq_cst);
        while (left_bad.load(.seq_cst) == 0) {
            var all = true;
            for (counts, before) |*c, b| all = all and c.load(.seq_cst) > b;
            if (all) break;
            lib.yield();
        }
    }
    left_stop.store(true, .seq_cst);
    for (&tids) |*tid| {
        while (tid.load(.acquire) != 0) _ = lib.syscall6(Sys.futex, @intFromPtr(tid), abi.FUTEX.WAIT, 1, 0, 0, 0);
    }
    if (!lib.isError(fd)) _ = lib.close(fd);
    expect(bad == 0, bad);
    const walked = left_bad.load(.seq_cst);
    expect(walked == 0, walked);
    lib.exit(0);
}

/// A directory without write permission: nothing made in it or removed
/// from it, even what the caller owns; one with: anything.
fn makeAndRemove() noreturn {
    become(1000, 100, &.{});
    is(tryOpen(at("locked/new"), O.WRONLY | O.CREAT), EACCES, 70);
    is(mkdir(at("locked/new"), 0o755), EACCES, 71);
    is(lib.syscall(Sys.symlink, @intFromPtr("f"), @intFromPtr(at("locked/new")), 0), EACCES, 72);
    is(lib.syscall(Sys.mknod, @intFromPtr(at("locked/new")), abi.S.IFIFO | 0o644, 0), EACCES, 73);
    is(lib.syscall(Sys.link, @intFromPtr(at("locked/f")), @intFromPtr(at("locked/new")), 0), EACCES, 74);
    is(unlink(at("locked/f")), EACCES, 75);
    is(rmdir(at("locked/d")), EACCES, 76);
    is(rename(at("locked/f"), at("shared/f")), EACCES, 77);
    is(rename(at("mine"), at("locked/g")), EACCES, 78);
    // An existing name opened with O_CREAT is opened, not made.
    is(tryOpen(at("locked/f"), O.RDWR | O.CREAT), 0, 79);
    // In a directory anyone may write: made, renamed and removed; a file
    // made is opened as asked, whatever bits it is made with.
    const fd = lib.syscall(Sys.open, @intFromPtr(at("shared/f")), O.RDWR | O.CREAT, 0o444);
    expect(!lib.isError(fd), 80);
    _ = lib.close(fd);
    is(mkdir(at("shared/d"), 0o755), 0, 81);
    // Under a directory that is not there, or under something that is no
    // directory: what the walk says (Rust's `create_dir_all` makes the
    // directories above on `ENOENT`), whether or not the directory above
    // may be written.
    is(mkdir(at("shared/none/d"), 0o755), ENOENT, 255);
    is(mkdir(at("locked/none/d"), 0o755), ENOENT, 256);
    is(lib.syscall(Sys.symlink, @intFromPtr("f"), @intFromPtr(at("shared/none/l")), 0), ENOENT, 257);
    is(mkdir(at("locked/f/d"), 0o755), ENOTDIR, 258);
    is(tryOpen(at("shared/none/f"), O.WRONLY | O.CREAT), ENOENT, 260);
    is(rename(at("shared/f"), at("shared/g")), 0, 82);
    is(unlink(at("shared/g")), 0, 83);
    // A directory moved to another directory is written itself (its
    // `..`): not one the caller may not write.
    is(chmod(at("shared/d"), 0o555), 0, 84);
    is(rename(at("shared/d"), at("sticky/d")), EACCES, 85);
    is(rename(at("shared/d"), at("shared/e")), 0, 86);
    is(chmod(at("shared/e"), 0o755), 0, 87);
    is(rename(at("shared/e"), at("sticky/d")), 0, 88);
    is(rmdir(at("sticky/d")), 0, 89);
    // The caller's own directory, its write bit taken away and given
    // back between calls: each name is made or removed by the bits the
    // directory has when the call is made, whatever the walks before
    // the change read of it.
    is(mkdir(at("shared/own"), 0o755), 0, 230);
    is(tryOpen(at("shared/own/a"), O.WRONLY | O.CREAT), 0, 231);
    is(chmod(at("shared/own"), 0o555), 0, 232);
    is(tryOpen(at("shared/own/b"), O.WRONLY | O.CREAT), EACCES, 233);
    is(unlink(at("shared/own/a")), EACCES, 234);
    is(mkdir(at("shared/own/d"), 0o755), EACCES, 235);
    is(chmod(at("shared/own"), 0o755), 0, 236);
    is(tryOpen(at("shared/own/b"), O.WRONLY | O.CREAT), 0, 237);
    is(unlink(at("shared/own/a")), 0, 238);
    is(unlink(at("shared/own/b")), 0, 239);
    is(rmdir(at("shared/own")), 0, 240);
    lib.exit(0);
}

/// A sticky directory: names made by anyone, removed or renamed away by
/// their owner or the directory's only (`EPERM`).
fn sticky() noreturn {
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        become(1000, 100, &.{});
        is(tryOpen(at("sticky/a"), O.WRONLY | O.CREAT), 0, 90);
        is(mkdir(at("sticky/ad"), 0o777), 0, 91);
        is(tryOpen(at("owned-sticky/a"), O.WRONLY | O.CREAT), 0, 92);
        is(chmod(at("sticky/a"), 0o666), 0, 93);
        lib.exit(0);
    }
    waitOk(child, 94);
    const other = lib.syscall(Sys.fork, 0, 0, 0);
    if (other == 0) {
        become(1001, 101, &.{});
        is(unlink(at("sticky/a")), EPERM, 95);
        is(rmdir(at("sticky/ad")), EPERM, 96);
        is(rename(at("sticky/a"), at("sticky/b")), EPERM, 97);
        // Replacing another's name is removing it too.
        is(tryOpen(at("sticky/c"), O.WRONLY | O.CREAT), 0, 98);
        is(rename(at("sticky/c"), at("sticky/a")), EPERM, 99);
        // Writing it is the file's bits' business, not the directory's.
        is(tryOpen(at("sticky/a"), O.WRONLY), 0, 100);
        is(unlink(at("sticky/c")), 0, 101);
        // The directory's owner removes anyone's name.
        is(unlink(at("owned-sticky/a")), 0, 102);
        lib.exit(0);
    }
    waitOk(other, 106);
    // And the name's owner its own.
    become(1000, 100, &.{});
    is(unlink(at("sticky/a")), 0, 103);
    is(rmdir(at("sticky/ad")), 0, 104);
    lib.exit(0);
}

/// `execve`: an execute bit for the caller's class; user 0 one of the
/// three.
fn execute() noreturn {
    // User 0: any execute bit, not none.
    is(runs(at("run-other")), 0, 110);
    is(runs(at("run-none")), EACCES, 111);
    become(1000, 100, &.{});
    is(runs(at("run-all")), 0, 112);
    is(runs(at("run-owner")), EACCES, 113);
    is(runs(at("run-none")), EACCES, 114);
    is(runs(at("run-other")), 0, 115);
    // Not below a directory it may not search.
    is(runs(at("listable/f")), EACCES, 116);
    lib.exit(0);
}

/// `truncate` writes; `utimensat`'s times named only by the owner
/// (`EPERM`), the time now by whoever may write too (`EACCES`).
fn truncateAndTimes() noreturn {
    become(1001, 101, &.{});
    is(lib.syscall(Sys.truncate, @intFromPtr(at("readable")), 0, 0), EACCES, 120);
    is(lib.syscall(Sys.truncate, @intFromPtr(at("everyones")), 0, 0), 0, 121);
    const times = [2]abi.TimeSpec{ .{ .sec = 1, .nsec = 0 }, .{ .sec = 2, .nsec = 0 } };
    const now = [2]abi.TimeSpec{ .{ .sec = 0, .nsec = abi.UTIME_NOW }, .{ .sec = 0, .nsec = abi.UTIME_NOW } };
    is(lib.syscall6(Sys.utimensat, CWD, @intFromPtr(at("everyones")), @intFromPtr(&times), 0, 0, 0), EPERM, 122);
    is(lib.syscall6(Sys.utimensat, CWD, @intFromPtr(at("everyones")), 0, 0, 0, 0), 0, 123);
    is(lib.syscall6(Sys.utimensat, CWD, @intFromPtr(at("everyones")), @intFromPtr(&now), 0, 0, 0), 0, 124);
    is(lib.syscall6(Sys.utimensat, CWD, @intFromPtr(at("readable")), 0, 0, 0, 0), EACCES, 125);
    // Its own file: any times.
    is(tryOpen(at("shared/t"), O.WRONLY | O.CREAT), 0, 126);
    is(chmod(at("shared/t"), 0o444), 0, 127);
    is(lib.syscall6(Sys.utimensat, CWD, @intFromPtr(at("shared/t")), @intFromPtr(&times), 0, 0, 0), 0, 128);
    is(unlink(at("shared/t")), 0, 129);
    lib.exit(0);
}

/// `access` asks by the real user, `faccessat2` with `AT_EACCESS` and
/// `open` by the effective one: a set-user-ID root program run by user
/// 1000, and user 0 that took user 1000 as its effective user.
fn accessRealIds() noreturn {
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        // Real 1000, effective 0: as a set-user-ID root program.
        is(lib.syscall(Sys.setresgid, 100, 100, 100), 0, 130);
        is(lib.syscall(Sys.setresuid, 1000, 0, 0), 0, 131);
        is(access(at("root-only"), R_OK), EACCES, 132);
        is(eaccess(at("root-only"), R_OK), 0, 133);
        is(tryOpen(at("root-only"), O.RDONLY), 0, 134);
        is(access(at("mine"), R_OK | W_OK), 0, 135);
        // The walk too goes by the real user.
        is(access(at("listable/f"), 0), EACCES, 136);
        is(eaccess(at("listable/f"), R_OK), 0, 137);
        lib.exit(0);
    }
    waitOk(child, 138);
    // Real 0, effective 1000 (and group 100: group 0 would be the
    // files' group): the other way round.
    is(lib.syscall(Sys.setresgid, 0, 100, 0), 0, 147);
    is(lib.syscall(Sys.setresuid, 0, 1000, 0), 0, 139);
    is(tryOpen(at("root-only"), O.RDONLY), EACCES, 140);
    is(access(at("root-only"), R_OK | W_OK), 0, 141);
    is(eaccess(at("root-only"), R_OK), EACCES, 142);
    is(access(at("run-none"), X_OK), EACCES, 143);
    is(access(at("run-other"), X_OK), 0, 144);
    is(eaccess(at("run-other"), X_OK), 0, 145);
    is(eaccess(at("run-owner"), X_OK), EACCES, 146);
    lib.exit(0);
}

/// An effective user 0 by `setfsuid`'s other side: the filesystem user
/// decides, not the effective one.
fn effectiveRoot() noreturn {
    _ = lib.syscall(Sys.setfsuid, 1000, 0, 0);
    is(tryOpen(at("mine"), O.RDWR), 0, 150);
    is(tryOpen(at("root-only"), O.RDONLY), EACCES, 151);
    _ = lib.syscall(Sys.setfsuid, 0, 0, 0);
    is(tryOpen(at("root-only"), O.RDONLY), 0, 152);
    lib.exit(0);
}

/// User 0 is what its capabilities make it: without `CAP_DAC_OVERRIDE`
/// and `CAP_DAC_READ_SEARCH`, anyone; with `CAP_DAC_READ_SEARCH` alone,
/// it reads and searches everything and writes nothing more.
fn capabilities() noreturn {
    const all: u64 = (1 << 41) - 1;
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        setEffective(all & ~@as(u64, 1 << CAP_DAC_OVERRIDE | 1 << CAP_DAC_READ_SEARCH));
        is(tryOpen(at("mine"), O.RDONLY), EACCES, 160);
        is(tryOpen(at("private/f"), O.RDONLY), EACCES, 161);
        expect(tryOpen(at("root-only"), O.RDWR) == 0, 162); // its own
        expect(tryOpen(at("locked/new"), O.WRONLY | O.CREAT) == 0, 163); // its own directory
        is(unlink(at("locked/new")), 0, 164);
        lib.exit(0);
    }
    waitOk(child, 165);
    setEffective(all & ~@as(u64, 1 << CAP_DAC_OVERRIDE));
    is(tryOpen(at("mine"), O.RDONLY), 0, 166);
    is(tryOpen(at("mine"), O.WRONLY), EACCES, 167);
    is(tryOpen(at("private/f"), O.RDONLY), 0, 168);
    is(tryOpen(at("private/new"), O.WRONLY | O.CREAT), EACCES, 169);
    // Back: everything again.
    setEffective(all);
    is(tryOpen(at("mine"), O.RDWR), 0, 170);
    lib.exit(0);
}

/// A path that leaves the working directory, or a directory given by a
/// descriptor, by `..`: the directory above is searched as any the walk
/// goes through, by the bits it has now. User 1000 in a directory of its
/// own, which it closes to itself and opens again; the second look of
/// each kind is decided by what the first kept.
fn searchAbove() noreturn {
    dir(at("up"), 1000, 100, 0o755, 241);
    dir(at("up/in"), 1000, 100, 0o755, 242);
    file(at("up/x"), 1000, 100, 0o644, 243);
    become(1000, 100, &.{});
    is(lib.syscall(Sys.chdir, @intFromPtr(at("up/in")), 0, 0), 0, 244);
    const fd = open(".", O.RDONLY | O.DIRECTORY);
    expect(!lib.isError(fd), 245);
    var st: abi.Stat = undefined;
    for ([_]u64{ 0o755, 0o600, 0o711, 0o000, 0o700 }) |mode| {
        is(chmod(at("up"), mode), 0, 246);
        const want: u64 = if (mode & 0o100 != 0) 0 else EACCES;
        for (0..3) |_| {
            is(statOf("../x"), want, 247);
            is(lib.syscall6(Sys.newfstatat, fd, @intFromPtr("../x"), @intFromPtr(&st), 0, 0, 0), want, 248);
            is(tryOpen(".././x", O.RDONLY), want, 249);
        }
        // The directory itself is named with no search of it.
        is(statOf(".."), 0, 250);
    }
    lib.exit(0);
}

/// `fchdir` searches the directory it is given, as `chdir` does
/// (`EACCES`): one opened for reading by whoever may read it is not
/// entered by one who may not search it.
fn fchdirSearch() noreturn {
    become(1001, 101, &.{});
    const fd = open(at("listable"), O.RDONLY | O.DIRECTORY);
    expect(!lib.isError(fd), 25);
    is(lib.syscall(Sys.fchdir, fd, 0, 0), EACCES, 26);
    _ = lib.close(fd);
    const own = open(at("shared"), O.RDONLY | O.DIRECTORY);
    expect(!lib.isError(own), 27);
    is(lib.syscall(Sys.fchdir, own, 0, 0), 0, 28);
    lib.exit(0);
}

/// `/proc/self/fd/<n>` and `/dev/fd/<n>`: opening a descriptor again by
/// its link is any `open` of what it is open on, by the caller's
/// credentials now: user 0 opened them, user 1000 opens them again.
fn reopenChecked() noreturn {
    const readable = open(at("readable"), O.RDONLY);
    const root_only = open(at("root-only"), O.RDONLY);
    const private = open(at("private"), O.RDONLY | O.DIRECTORY);
    const disk_fd = if (disk) open("/dev/nvme0n1", O.RDONLY) else 0;
    expect(!lib.isError(readable) and !lib.isError(root_only) and !lib.isError(private) and !lib.isError(disk_fd), 201);
    become(1001, 101, &.{});
    var buf: [64:0]u8 = @splat(0);
    is(tryOpen(fdPath(&buf, "/proc/self/fd", readable), O.RDONLY), 0, 202);
    is(tryOpen(fdPath(&buf, "/proc/self/fd", readable), O.RDWR), EACCES, 203);
    is(tryOpen(fdPath(&buf, "/dev/fd", readable), O.WRONLY), EACCES, 204);
    is(tryOpen(fdPath(&buf, "/dev/fd", readable), O.RDONLY | O.TRUNC), EACCES, 205);
    is(tryOpen(fdPath(&buf, "/proc/self/fd", root_only), O.RDONLY), EACCES, 206);
    // A directory by its read bit (user 1000's, 0700).
    is(tryOpen(fdPath(&buf, "/proc/self/fd", private), O.RDONLY | O.DIRECTORY), EACCES, 207);
    // `O_NOATIME` by the owner only, after the bits (`EPERM`).
    is(tryOpen(fdPath(&buf, "/dev/fd", readable), O.RDONLY | O.NOATIME), EPERM, 208);
    // A device by its node's bits.
    if (disk) is(tryOpen(fdPath(&buf, "/proc/self/fd", disk_fd), O.RDONLY), EACCES, 209);
    // What it holds stays as it was opened.
    var b: [4]u8 = undefined;
    expect(lib.read(root_only, &b) == 4, 210);
    lib.exit(0);
}

/// `<dir>/<fd>` in `buf`.
pub fn fdPath(buf: *[64:0]u8, dir_path: []const u8, fd: u64) [*:0]const u8 {
    const s = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}/{d}", .{ dir_path, fd }) catch lib.exit(192);
    buf[s.len] = 0;
    return @ptrCast(buf);
}

/// A Unix-domain socket's path: `bind` makes it as any name is made
/// (its directory written and searched, `EACCES`; a name there already
/// is `EADDRINUSE` first); `connect` writes what the path names, asked
/// before whether it is a socket at all (unix(7), `EACCES`).
fn unixPaths() noreturn {
    const binder = lib.syscall(Sys.fork, 0, 0, 0);
    if (binder == 0) {
        become(1000, 100, &.{});
        is(bindTo(at("locked/sock")), EACCES, 211);
        is(bindTo(at("locked/f")), lib.err(.ADDRINUSE), 212);
        is(bindTo(at("shared/sock")), 0, 213);
        is(chmod(at("shared/sock"), 0o700), 0, 214);
        lib.exit(0);
    }
    waitOk(binder, 215);
    const other = lib.syscall(Sys.fork, 0, 0, 0);
    if (other == 0) {
        become(1001, 101, &.{});
        is(connectTo(at("shared/sock")), EACCES, 216);
        is(connectTo(at("readable")), EACCES, 217);
        // Written, but no socket, or none listening: refused.
        is(connectTo(at("everyones")), lib.err(.CONNREFUSED), 218);
        is(chmod(at("shared/sock"), 0o777), EPERM, 219);
        lib.exit(0);
    }
    waitOk(other, 220);
    is(chmod(at("shared/sock"), 0o777), 0, 221);
    become(1001, 101, &.{});
    is(connectTo(at("shared/sock")), lib.err(.CONNREFUSED), 222);
    lib.exit(0);
}

fn unixAddr(path: [*:0]const u8) abi.SockaddrUn {
    var a: abi.SockaddrUn = .{};
    const s = std.mem.span(path);
    @memcpy(a.path[0..s.len], s);
    return a;
}

/// `bind` of a new stream socket to `path`: 0 or the error.
fn bindTo(path: [*:0]const u8) u64 {
    const fd = lib.syscall(Sys.socket, abi.AF.UNIX, abi.SOCK.STREAM, 0);
    expect(!lib.isError(fd), 193);
    defer _ = lib.close(fd);
    const a = unixAddr(path);
    return lib.syscall(Sys.bind, fd, @intFromPtr(&a), @sizeOf(abi.SockaddrUn));
}

/// `connect` of a new stream socket to `path`: 0 or the error.
fn connectTo(path: [*:0]const u8) u64 {
    const fd = lib.syscall(Sys.socket, abi.AF.UNIX, abi.SOCK.STREAM, 0);
    expect(!lib.isError(fd), 194);
    defer _ = lib.close(fd);
    const a = unixAddr(path);
    return lib.syscall(Sys.connect, fd, @intFromPtr(&a), @sizeOf(abi.SockaddrUn));
}
