//! `/test/protect [<directory>]`: what only an owner may do, and the
//! protections Debian turns on beyond the bits, from ring 3, at `/tmp` or
//! on the filesystem mounted at the directory given (`permission.zig`,
//! `cred.zig`), with `/test/perms`'s helpers:
//!
//! - `O_NOATIME` (open(2)): the owner's alone, or with `CAP_FOWNER`
//!   (`EPERM`, once the bits allowed the open); `F_SETFL` the same.
//! - `fs.protected_hardlinks` (proc(5)): a hard link to another's file
//!   only if the caller may read and write it, and never to a set-user-ID
//!   program or a set-group-ID one its group runs (`EPERM`).
//! - `fs.protected_symlinks` (proc(5)): a link at a path's end, in a
//!   sticky directory others may write, followed only by its owner, or by
//!   anyone if the directory's owner owns it (`EACCES`), user 0 too.
//! - `/proc/<pid>` (proc(5)): owned by the process's effective user and
//!   group, user 0's while it is not dumpable; its own `fd` listed all the
//!   same; another's `maps`, `environ`, `fd`, `exe`, `cwd` and `root`
//!   there, and read only by who may trace it (ptrace(2)'s
//!   access mode check); the bits asked at `open`.
//! - `execve` (execve(2)): a script's or a program's interpreter the
//!   caller may not run, or not reach, is `EACCES`; one that is not there
//!   `ENOENT`.
//!
//! `/test/protect race <directory>` is run by the kernel's tests with the
//! next `open` calls with `O_CREAT` told to lose their race to another
//! that made the file first (`syscall.force_lost_creates`): the file
//! another made is opened with what any open of it asks.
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
const t = @import("perms.zig");
const at = t.at;
const is = t.is;
const expect = t.expect;
const tryOpen = t.tryOpen;
const become = t.become;
const EACCES = t.EACCES;
const EPERM = t.EPERM;
const ENOENT = lib.err(.NOENT);
const CAP_FOWNER = 3;
const ALL_CAPS: u64 = (1 << 41) - 1;
const F_SETFL = 4;

pub fn main() noreturn {
    const av = lib.argv();
    // Run by `runs`, directly or as an interpreter: nothing more.
    for (av[1..]) |a| if (std.mem.eql(u8, std.mem.span(a), "ran")) lib.exit(0);
    if (av.len > 1 and std.mem.eql(u8, std.mem.span(av[1]), "hold")) hold();
    t.program = "protect";
    _ = lib.syscall(Sys.umask, 0, 0, 0);
    if (av.len > 2 and std.mem.eql(u8, std.mem.span(av[1]), "race")) race(std.mem.span(av[2]));
    const where: []const u8 = if (av.len > 1) std.mem.span(av[1]) else "/tmp";
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    const s = std.fmt.bufPrint(t.base_buf[0 .. t.base_buf.len - 1], "{s}/protect-{d}", .{ where, pid }) catch lib.exit(191);
    t.base_len = s.len;
    is(t.mkdir(@ptrCast(&t.base_buf), 0o755), 0, 1);

    // What the parts look at, made by user 0.
    t.file(at("mine"), 1000, 100, 0o600, 2); // user 1000's alone
    t.file(at("readable"), 0, 0, 0o644, 3);
    t.file(at("everyones"), 0, 0, 0o666, 4);
    t.file(at("root-only"), 0, 0, 0o600, 5);
    t.file(at("suid"), 0, 0, 0o4666, 6); // set-user-ID, anyone's to write
    t.file(at("suid-other"), 1000, 100, 0o4666, 26); // the same, user 1000's
    t.file(at("sgid-x"), 0, 0, 0o2676, 7); // set-group-ID, run by its group
    t.file(at("sgid"), 0, 0, 0o2666, 8); // set-group-ID alone: a plain file
    t.dir(at("private"), 1000, 100, 0o700, 9); // user 1000's alone
    t.dir(at("listable"), 0, 0, 0o744, 10); // listed by anyone, searched by none
    t.dir(at("locked"), 0, 0, 0o755, 11); // nothing made by others
    t.file(at("locked/f"), 1000, 100, 0o666, 12);
    t.dir(at("shared"), 0, 0, 0o777, 13); // anyone makes and removes
    t.dir(at("sticky"), 0, 0, 0o1777, 14); // as /tmp
    t.dir(at("owned-sticky"), 1001, 101, 0o1777, 15); // as /tmp, of user 1001
    t.copySelf(at("run-all"), 0o755, 16);
    t.copySelf(at("run-none"), 0o644, 17);
    t.copySelf(at("private/run"), 0o755, 18);
    script(at("script-ok"), "run-all", 19);
    script(at("script-hidden"), "private/run", 20);
    script(at("script-noexec"), "run-none", 21);
    script(at("script-missing"), "none", 22);
    elf(at("elf-hidden"), "private/run", 23);
    elf(at("elf-noexec"), "run-none", 24);
    elf(at("elf-missing"), "none", 25);

    t.run(noatime);
    t.run(hardlinks);
    t.run(protectedSymlinks);
    t.run(procOwners);
    t.run(procOthers);
    t.run(interpreters);

    // Everything goes again, whatever a part left.
    const fd = t.open(@ptrCast(&t.base_buf), O.RDONLY | O.DIRECTORY);
    const removed = !lib.isError(fd) and t.removeIn(fd, 0);
    if (!lib.isError(fd)) _ = lib.close(fd);
    expect(t.rmdir(@ptrCast(&t.base_buf)) == 0 and removed, if (t.failed != 0) t.failed else 197);
    lib.exit(t.failed);
}

/// A file at `path`, user 0's, of `mode`, holding `bytes`.
fn put(path: [*:0]const u8, bytes: []const u8, mode: u64, check: u64) void {
    const fd = t.open(path, O.WRONLY | O.CREAT | O.TRUNC);
    expect(!lib.isError(fd), check);
    expect(lib.syscall(Sys.write, fd, @intFromPtr(bytes.ptr), bytes.len) == bytes.len, check);
    _ = lib.close(fd);
    expect(t.chmod(path, mode) == 0, check);
}

/// A script at `path`, 0755, whose interpreter is `name` under the
/// test's directory.
fn script(path: [*:0]const u8, name: []const u8, check: u64) void {
    var text: [200]u8 = undefined;
    const s = std.fmt.bufPrint(&text, "#!{s}/{s}\n", .{ t.base_buf[0..t.base_len], name }) catch lib.exit(check);
    put(path, s, 0o755, check);
}

/// A program at `path`, 0755, whose interpreter (`PT_INTERP`) is `name`
/// under the test's directory: an ELF header, a segment of the file
/// itself, and the interpreter's path. It is never run: only its
/// interpreter is looked for.
fn elf(path: [*:0]const u8, name: []const u8, check: u64) void {
    var img: [512]u8 = @splat(0);
    const interp = std.fmt.bufPrint(img[384..511], "{s}/{s}", .{ t.base_buf[0..t.base_len], name }) catch lib.exit(check);
    @memcpy(img[0..4], "\x7fELF");
    img[4] = 2; // 64-bit
    img[5] = 1; // little endian
    img[6] = 1;
    w(&img, 16, 2, 3); // ET_DYN
    w(&img, 18, 2, 0x3E); // x86-64
    w(&img, 20, 4, 1);
    w(&img, 24, 8, 0x100); // entry
    w(&img, 32, 8, 64); // program headers
    w(&img, 52, 2, 64);
    w(&img, 54, 2, 56);
    w(&img, 56, 2, 2);
    // PT_LOAD: the file, readable and executable.
    w(&img, 64, 4, 1);
    w(&img, 68, 4, 5);
    w(&img, 64 + 32, 8, img.len);
    w(&img, 64 + 40, 8, img.len);
    w(&img, 64 + 48, 8, 0x1000);
    // PT_INTERP: the path and its NUL.
    w(&img, 120, 4, 3);
    w(&img, 124, 4, 4);
    w(&img, 120 + 8, 8, 384);
    w(&img, 120 + 32, 8, interp.len + 1);
    w(&img, 120 + 40, 8, interp.len + 1);
    w(&img, 120 + 48, 8, 1);
    put(path, &img, 0o755, check);
}

fn w(img: []u8, off: usize, comptime size: usize, value: u64) void {
    std.mem.writeInt(@Int(.unsigned, size * 8), img[off..][0..size], @truncate(value), .little);
}

/// `O_NOATIME` (open(2)): only by the owner of what is opened, or with
/// `CAP_FOWNER` (`EPERM`), and only once the bits allowed the open;
/// `fcntl`'s `F_SETFL` asks the same.
fn noatime() noreturn {
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        // User 0 opens anything so; without `CAP_FOWNER` only its own.
        is(tryOpen(at("mine"), O.RDONLY | O.NOATIME), 0, 30);
        t.setEffective(ALL_CAPS & ~@as(u64, 1 << CAP_FOWNER));
        is(tryOpen(at("mine"), O.RDONLY | O.NOATIME), EPERM, 31);
        is(tryOpen(at("readable"), O.RDONLY | O.NOATIME), 0, 32);
        lib.exit(0);
    }
    t.waitOk(child, 33);
    become(1000, 100, &.{});
    is(tryOpen(at("mine"), O.RDWR | O.NOATIME), 0, 34);
    is(tryOpen(at("readable"), O.RDONLY | O.NOATIME), EPERM, 35);
    is(tryOpen(at("root-only"), O.RDONLY | O.NOATIME), EACCES, 36);
    is(tryOpen(at("listable"), O.RDONLY | O.DIRECTORY | O.NOATIME), EPERM, 37);
    is(tryOpen(at("private"), O.RDONLY | O.DIRECTORY | O.NOATIME), 0, 38);
    // A file `O_CREAT` makes is the caller's.
    is(tryOpen(at("shared/noatime"), O.WRONLY | O.CREAT | O.NOATIME), 0, 39);
    is(t.unlink(at("shared/noatime")), 0, 40);
    const fd = t.open(at("readable"), O.RDONLY);
    expect(!lib.isError(fd), 41);
    is(lib.syscall(Sys.fcntl, fd, F_SETFL, O.NOATIME), EPERM, 42);
    _ = lib.close(fd);
    const own = t.open(at("mine"), O.RDONLY);
    expect(!lib.isError(own), 43);
    is(lib.syscall(Sys.fcntl, own, F_SETFL, O.NOATIME), 0, 44);
    _ = lib.close(own);
    lib.exit(0);
}

/// Hard links as Debian's `fs.protected_hardlinks` (1) has them: to
/// another's file only if the caller may read and write it and it is not
/// set-user-ID, nor set-group-ID and run by its group (`EPERM`, before
/// the directory is asked); to its own anything; `CAP_FOWNER` to any.
fn hardlinks() noreturn {
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        // User 0 without `CAP_FOWNER` reads and writes anything, so links
        // anything but another's set-ID program.
        t.setEffective(ALL_CAPS & ~@as(u64, 1 << CAP_FOWNER));
        is(link(at("suid-other"), at("shared/h")), EPERM, 50);
        is(link(at("suid"), at("shared/h")), 0, 46); // its own
        is(t.unlink(at("shared/h")), 0, 47);
        is(link(at("mine"), at("shared/h")), 0, 51);
        is(t.unlink(at("shared/h")), 0, 52);
        t.setEffective(ALL_CAPS);
        is(link(at("suid-other"), at("shared/h")), 0, 53);
        is(t.unlink(at("shared/h")), 0, 54);
        lib.exit(0);
    }
    t.waitOk(child, 55);
    become(1001, 101, &.{});
    is(link(at("readable"), at("shared/h")), EPERM, 56);
    is(link(at("root-only"), at("shared/h")), EPERM, 57);
    // Asked before the directory (which it may not write).
    is(link(at("readable"), at("locked/h")), EPERM, 58);
    is(link(at("everyones"), at("shared/h")), 0, 59);
    is(t.unlink(at("shared/h")), 0, 60);
    is(link(at("suid"), at("shared/h")), EPERM, 61);
    is(link(at("sgid-x"), at("shared/h")), EPERM, 62);
    is(link(at("sgid"), at("shared/h")), 0, 63);
    is(t.unlink(at("shared/h")), 0, 64);
    // Its own, whatever its bits.
    is(tryOpen(at("shared/own"), O.WRONLY | O.CREAT), 0, 65);
    is(t.chmod(at("shared/own"), 0o4000), 0, 66);
    is(link(at("shared/own"), at("shared/h")), 0, 67);
    is(t.unlink(at("shared/h")), 0, 68);
    is(t.unlink(at("shared/own")), 0, 69);
    lib.exit(0);
}

fn link(from: [*:0]const u8, to: [*:0]const u8) u64 {
    return lib.syscall(Sys.link, @intFromPtr(from), @intFromPtr(to), 0);
}

fn symlink(target: [*:0]const u8, path: [*:0]const u8) u64 {
    return lib.syscall(Sys.symlink, @intFromPtr(target), @intFromPtr(path), 0);
}

/// Links at the end of a path, as Debian's `fs.protected_symlinks` (1)
/// has them: in a sticky directory others may write, followed only by
/// the link's owner, or by anyone if the directory's owner owns it too
/// (`EACCES`); user 0 included. A link on the way is followed; the link
/// itself is there to `lstat` and `readlink`.
fn protectedSymlinks() noreturn {
    const maker = lib.syscall(Sys.fork, 0, 0, 0);
    if (maker == 0) {
        become(1000, 100, &.{});
        is(symlink("../readable", at("sticky/l")), 0, 70);
        is(symlink("../locked", at("sticky/ld")), 0, 71);
        is(symlink("../readable", at("owned-sticky/l1000")), 0, 72);
        is(symlink("../readable", at("shared/l")), 0, 73);
        is(tryOpen(at("sticky/l"), O.RDONLY), 0, 74); // its own
        lib.exit(0);
    }
    t.waitOk(maker, 75);
    const other = lib.syscall(Sys.fork, 0, 0, 0);
    if (other == 0) {
        become(1001, 101, &.{});
        is(symlink("../readable", at("owned-sticky/l1001")), 0, 76);
        is(tryOpen(at("sticky/l"), O.RDONLY), EACCES, 77);
        is(t.statOf(at("sticky/l")), EACCES, 78);
        var st: abi.Stat = undefined;
        is(lib.syscall(Sys.lstat, @intFromPtr(at("sticky/l")), @intFromPtr(&st), 0), 0, 79);
        expect(st.uid == 1000 and st.mode & abi.S.IFMT == abi.S.IFLNK, 80);
        var target: [32]u8 = undefined;
        is(lib.syscall(Sys.readlink, @intFromPtr(at("sticky/l")), @intFromPtr(&target), target.len), 11, 81);
        is(tryOpen(at("sticky/l"), O.RDONLY | O.NOFOLLOW), lib.err(.LOOP), 82);
        is(tryOpen(at("sticky/ld/f"), O.RDONLY), 0, 83); // on the way
        is(tryOpen(at("shared/l"), O.RDONLY), 0, 84); // not sticky
        // The directory's owner is no follower of another's link.
        is(tryOpen(at("owned-sticky/l1000"), O.RDONLY), EACCES, 85);
        lib.exit(0);
    }
    t.waitOk(other, 86);
    const third = lib.syscall(Sys.fork, 0, 0, 0);
    if (third == 0) {
        become(1000, 100, &.{});
        // The directory's owner's link: anyone's to follow.
        is(tryOpen(at("owned-sticky/l1001"), O.RDONLY), 0, 87);
        lib.exit(0);
    }
    t.waitOk(third, 88);
    // User 0 with every capability: refused all the same.
    is(tryOpen(at("sticky/l"), O.RDONLY), EACCES, 89);
    is(tryOpen(at("sticky/ld/f"), O.RDONLY), 0, 90);
    lib.exit(0);
}

/// `/proc/<pid>` (proc(5)): a process's things owned by its effective
/// user and group, user 0's while it is not dumpable; its own `fd`
/// listed all the same; another's `maps` read only by who may trace it
/// (ptrace(2), "Ptrace access mode checking"); the bits asked at `open`.
fn procOwners() noreturn {
    const parent = lib.syscall(Sys.getppid, 0, 0, 0); // user 0's
    become(1000, 100, &.{});
    // Not dumpable since its users changed: user 0's.
    statIs("/proc/self/status", 0, 0, abi.S.IFREG | 0o444, 100);
    const fds = t.open("/proc/self/fd", O.RDONLY | O.DIRECTORY);
    expect(!lib.isError(fds), 101);
    var block: [512]u8 align(8) = undefined;
    const n = lib.syscall(Sys.getdents64, fds, @intFromPtr(&block), block.len);
    expect(!lib.isError(n) and n > 0, 102);
    _ = lib.close(fds);
    is(lib.syscall(Sys.prctl, abi.PR.SET_DUMPABLE, 1, 0), 0, 103);
    statIs("/proc/self/status", 1000, 100, abi.S.IFREG | 0o444, 104);
    statIs("/proc/self/comm", 1000, 100, abi.S.IFREG | 0o644, 105);
    statIs("/proc/self/fd", 1000, 100, abi.S.IFDIR | 0o500, 106);
    var buf: [64:0]u8 = @splat(0);
    // User 0's process: status read, comm not written, maps not read.
    statIs(procPath(&buf, parent, ""), 0, 0, abi.S.IFDIR | 0o555, 107);
    is(tryOpen(procPath(&buf, parent, "status"), O.RDONLY), 0, 108);
    is(tryOpen(procPath(&buf, parent, "comm"), O.WRONLY), EACCES, 109);
    is(tryOpen(procPath(&buf, parent, "maps"), O.RDONLY), EACCES, 110);
    // Two of its own user's: the dumpable one's maps read, the other's
    // not, and the other's things user 0's.
    var ready: [2]i32 = undefined;
    var go: [2]i32 = undefined;
    is(lib.syscall(Sys.pipe, @intFromPtr(&ready), 0, 0), 0, 111);
    is(lib.syscall(Sys.pipe, @intFromPtr(&go), 0, 0), 0, 112);
    var kids: [2]u64 = undefined;
    for (&kids, 0..) |*kid, k| {
        kid.* = lib.syscall(Sys.fork, 0, 0, 0);
        if (kid.* == 0) {
            _ = lib.syscall(Sys.prctl, abi.PR.SET_DUMPABLE, 1 - k, 0);
            _ = lib.close(@intCast(go[1]));
            _ = lib.syscall(Sys.write, @intCast(ready[1]), @intFromPtr("r"), 1);
            var b: [1]u8 = undefined;
            _ = lib.read(@intCast(go[0]), &b); // until the end is closed
            lib.exit(0);
        }
    }
    _ = lib.close(@intCast(go[0]));
    _ = lib.close(@intCast(ready[1]));
    var got: [2]u8 = undefined;
    var have: usize = 0;
    while (have < 2) {
        const r = lib.read(@intCast(ready[0]), got[have..]);
        expect(!lib.isError(r) and r > 0, 113);
        have += r;
    }
    const maps_ok = tryOpen(procPath(&buf, kids[0], "maps"), O.RDONLY);
    const maps_not = tryOpen(procPath(&buf, kids[1], "maps"), O.RDONLY);
    var st: abi.Stat = undefined;
    const stat_not = lib.syscall(Sys.stat, @intFromPtr(procPath(&buf, kids[1], "status")), @intFromPtr(&st), 0);
    _ = lib.close(@intCast(go[1]));
    for (kids) |kid| _ = t.wait(kid);
    is(maps_ok, 0, 114);
    is(maps_not, EACCES, 115);
    is(stat_not, 0, 116);
    expect(st.uid == 0, 117);
    lib.exit(0);
}

/// The environment `procOthers` gives the program it holds (`hold`).
const held_env = [_:null]?[*:0]const u8{ "PROC_OTHERS=one", "SECOND=two words" };
/// The descriptor that program keeps open on `everyones`, for writing
/// (a file open for writing keeps the path it was opened by).
const HELD_FD = 10;
/// Where it has its pipes: the end it says it runs on, and the one it
/// waits on (above every descriptor `procOthers` has open).
const READY_FD = 11;
const GO_FD = 12;

/// `/test/protect hold`, run by `procOthers` with its pipes at `READY_FD`
/// (to say it runs) and `GO_FD` (closed when it is to end): it says so,
/// and waits.
fn hold() noreturn {
    _ = lib.syscall(Sys.write, READY_FD, @intFromPtr("r"), 1);
    var b: [1]u8 = undefined;
    _ = lib.read(GO_FD, &b); // until the end is closed
    lib.exit(0);
}

/// Another process's `/proc/<pid>` (proc(5)): its `fd`, `exe`, `cwd`,
/// `root` and `environ` there for anyone; read by who may trace it (the
/// same user here, ptrace(2)'s access mode check), `EACCES` to the rest
/// (Linux's `proc_fd_access_allowed` and `mm_access`); its `fd` listed
/// by its owner alone (0500).
fn procOthers() noreturn {
    var ready: [2]i32 = undefined;
    var go: [2]i32 = undefined;
    is(lib.syscall(Sys.pipe, @intFromPtr(&ready), 0, 0), 0, 153);
    is(lib.syscall(Sys.pipe, @intFromPtr(&go), 0, 0), 0, 153);
    var self_exe: [256]u8 = undefined;
    const exe_n = lib.syscall(Sys.readlink, @intFromPtr("/proc/self/exe"), @intFromPtr(&self_exe), self_exe.len);
    expect(!lib.isError(exe_n), 154);
    var exe_path: [257:0]u8 = @splat(0);
    @memcpy(exe_path[0..exe_n], self_exe[0..exe_n]);
    const target = lib.syscall(Sys.fork, 0, 0, 0);
    if (target == 0) {
        become(1001, 101, &.{});
        const f = t.open(at("everyones"), O.WRONLY);
        if (lib.isError(f)) lib.exit(1);
        if (lib.syscall(Sys.dup2, f, HELD_FD, 0) != HELD_FD) lib.exit(1);
        if (lib.syscall(Sys.dup2, @intCast(ready[1]), READY_FD, 0) != READY_FD) lib.exit(1);
        if (lib.syscall(Sys.dup2, @intCast(go[0]), GO_FD, 0) != GO_FD) lib.exit(1);
        _ = lib.close(@intCast(go[1])); // its end is the parent's alone
        if (lib.syscall(Sys.chdir, @intFromPtr(&t.base_buf), 0, 0) != 0) lib.exit(1);
        const args = [_:null]?[*:0]const u8{ "protect", "hold" };
        _ = lib.syscall(Sys.execve, @intFromPtr(&exe_path), @intFromPtr(&args), @intFromPtr(&held_env));
        lib.exit(1);
    }
    _ = lib.close(@intCast(ready[1]));
    _ = lib.close(@intCast(go[0]));
    var b: [1]u8 = undefined;
    expect(lib.read(@intCast(ready[0]), &b) == 1, 155);
    var buf: [64:0]u8 = @splat(0);
    var st: abi.Stat = undefined;
    const names = [_][]const u8{ "fdd", "exel", "cwdl", "rootl", "environf", "mapsf" };
    // Its own user's: everything there, and read.
    const same = lib.syscall(Sys.fork, 0, 0, 0);
    if (same == 0) {
        become(1001, 101, &.{});
        sameUser(target, self_exe[0..exe_n]);
    }
    t.waitOk(same, 223);
    // Another user's: the names there, nothing read.
    const other = lib.syscall(Sys.fork, 0, 0, 0);
    if (other == 0) {
        become(1000, 100, &.{});
        for (names) |n| expect(lists(procPath(&buf, target, ""), n), 179);
        is(tryOpen(procPath(&buf, target, "fd"), O.RDONLY | O.DIRECTORY), EACCES, 186);
        var refused_text: [64]u8 = undefined;
        for ([_][]const u8{ "cwd", "exe", "root" }) |n| {
            is(lib.syscall(Sys.readlink, @intFromPtr(procPath(&buf, target, n)), @intFromPtr(&refused_text), refused_text.len), EACCES, 187);
        }
        is(lib.syscall(Sys.readlink, @intFromPtr(procPath(&buf, target, std.fmt.comptimePrint("fd/{d}", .{HELD_FD}))), @intFromPtr(&refused_text), refused_text.len), EACCES, 188);
        is(lib.syscall(Sys.stat, @intFromPtr(procPath(&buf, target, "cwd")), @intFromPtr(&st), 0), EACCES, 189);
        is(lib.syscall(Sys.lstat, @intFromPtr(procPath(&buf, target, "cwd")), @intFromPtr(&st), 0), 0, 196);
        expect(st.mode & abi.S.IFMT == abi.S.IFLNK, 196);
        is(tryOpen(procPath(&buf, target, "environ"), O.RDONLY), EACCES, 197);
        lib.exit(0);
    }
    t.waitOk(other, 198);
    _ = lib.close(@intCast(go[1]));
    expect(t.wait(target) == 0, 199);
    lib.exit(0);
}

/// `procOthers`' checks by a process of the user of the process `target`,
/// which runs `exe`.
fn sameUser(target: u64, exe: []const u8) noreturn {
    var buf: [64:0]u8 = @splat(0);
    var st: abi.Stat = undefined;
    const names = [_][]const u8{ "fdd", "exel", "cwdl", "rootl", "environf", "mapsf" };
    for (names) |n| expect(lists(procPath(&buf, target, ""), n), 156);
    expect(lists(procPath(&buf, target, "fd"), std.fmt.comptimePrint("{d}l", .{HELD_FD})), 157);
    expect(std.mem.eql(u8, linkOf(procPath(&buf, target, std.fmt.comptimePrint("fd/{d}", .{HELD_FD}))), std.mem.span(at("everyones"))), 158);
    expect(std.mem.eql(u8, linkOf(procPath(&buf, target, "cwd")), t.base_buf[0..t.base_len]), 159);
    expect(std.mem.eql(u8, linkOf(procPath(&buf, target, "exe")), exe), 171);
    expect(std.mem.eql(u8, linkOf(procPath(&buf, target, "root")), "/"), 172);
    is(lib.syscall(Sys.stat, @intFromPtr(procPath(&buf, target, "cwd")), @intFromPtr(&st), 0), 0, 173);
    expect(st.mode & abi.S.IFMT == abi.S.IFDIR, 173);
    // User 0's (the parent's): refused.
    const root_pid = lib.syscall(Sys.getppid, 0, 0, 0);
    var text: [64]u8 = undefined;
    is(lib.syscall(Sys.readlink, @intFromPtr(procPath(&buf, root_pid, "cwd")), @intFromPtr(&text), text.len), EACCES, 200);
    is(tryOpen(procPath(&buf, root_pid, "environ"), O.RDONLY), EACCES, 200);
    statIs(procPath(&buf, target, "environ"), 1001, 101, abi.S.IFREG | 0o400, 177);
    expect(std.mem.eql(u8, contents(procPath(&buf, target, "environ")), "PROC_OTHERS=one\x00SECOND=two words\x00"), 178);
    lib.exit(0);
}

/// Whether the directory `dir` lists `entry` (its name and a letter for
/// its type: `d`, `f`, `l`).
fn lists(dir: [*:0]const u8, entry: []const u8) bool {
    const fd = t.open(dir, O.RDONLY | O.DIRECTORY);
    if (lib.isError(fd)) return false;
    defer _ = lib.close(fd);
    var block: [2048]u8 align(8) = undefined;
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&block), block.len);
        if (lib.isError(n) or n == 0) return false;
        var off: usize = 0;
        while (off < n) {
            const reclen = std.mem.readInt(u16, block[off + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(block[off + 19 .. off + reclen], 0);
            const kind: u8 = switch (block[off + 18]) {
                abi.DT.DIR => 'd',
                abi.DT.REG => 'f',
                abi.DT.LNK => 'l',
                else => '?',
            };
            if (name.len + 1 == entry.len and std.mem.eql(u8, name, entry[0..name.len]) and entry[name.len] == kind) return true;
            off += reclen;
        }
    }
}

var link_buf: [256]u8 = undefined;

/// What the link `path` says ("" if it cannot be read).
fn linkOf(path: [*:0]const u8) []const u8 {
    const n = lib.syscall(Sys.readlink, @intFromPtr(path), @intFromPtr(&link_buf), link_buf.len);
    return if (lib.isError(n)) "" else link_buf[0..n];
}

var contents_buf: [256]u8 = undefined;

/// What the file `path` holds, as far as it fits ("" if it cannot be read).
fn contents(path: [*:0]const u8) []const u8 {
    const fd = t.open(path, O.RDONLY);
    if (lib.isError(fd)) return "";
    defer _ = lib.close(fd);
    var len: usize = 0;
    while (len < contents_buf.len) {
        const n = lib.read(fd, contents_buf[len..]);
        if (lib.isError(n) or n == 0) break;
        len += n;
    }
    return contents_buf[0..len];
}

/// `/proc/<pid>/<name>` in `buf` (`/proc/<pid>` for no name).
fn procPath(buf: *[64:0]u8, pid: u64, name: []const u8) [*:0]const u8 {
    const s = (if (name.len == 0)
        std.fmt.bufPrint(buf[0 .. buf.len - 1], "/proc/{d}", .{pid})
    else
        std.fmt.bufPrint(buf[0 .. buf.len - 1], "/proc/{d}/{s}", .{ pid, name })) catch lib.exit(195);
    buf[s.len] = 0;
    return @ptrCast(buf);
}

/// `stat` of `path` says the owner `uid`, `gid` and the mode `mode`.
fn statIs(path: [*:0]const u8, uid: u32, gid: u32, mode: u32, check: u64) void {
    var st: abi.Stat = undefined;
    is(lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0), 0, check);
    if (st.uid == uid and st.gid == gid and st.mode == mode) return;
    lib.print("protect: check {d}: {d}:{d} {o}\n", .{ check, st.uid, st.gid, st.mode });
    lib.exit(check);
}

/// An interpreter, a script's (`#!`) or a program's (`PT_INTERP`), is
/// opened as the program is (Linux's `open_exec`): one the caller may not
/// run, or not reach, is `EACCES`; one that is not there `ENOENT`.
fn interpreters() noreturn {
    // User 0 runs anything with an execute bit, and nothing without.
    is(t.runs(at("script-ok")), 0, 120);
    is(t.runs(at("script-noexec")), EACCES, 121);
    is(t.runs(at("script-missing")), ENOENT, 122);
    is(t.runs(at("elf-noexec")), EACCES, 123);
    is(t.runs(at("elf-missing")), ENOENT, 124);
    is(t.runs(at("script-hidden")), 0, 125);
    become(1001, 101, &.{});
    is(t.runs(at("script-ok")), 0, 126);
    // Below a directory it may not search (user 1000's, 0700).
    is(t.runs(at("script-hidden")), EACCES, 127);
    is(t.runs(at("elf-hidden")), EACCES, 128);
    is(t.runs(at("script-noexec")), EACCES, 129);
    is(t.runs(at("elf-missing")), ENOENT, 130);
    lib.exit(0);
}

/// `/test/protect race <dir>`, as user 1000: `dir` (anyone's to write)
/// holds `readable` (user 0's, 0644) and `everyones` (0666), and each
/// `open` here with `O_CREAT` finds it made by another as it makes it.
/// What it opens is asked as any file there: written only by its bits
/// (`EACCES`), `O_NOATIME` only by its owner (`EPERM`).
fn race(dir_path: []const u8) noreturn {
    const s = std.fmt.bufPrint(t.base_buf[0 .. t.base_buf.len - 1], "{s}", .{dir_path}) catch lib.exit(191);
    t.base_len = s.len;
    become(1000, 100, &.{});
    is(tryOpen(at("readable"), O.RDWR | O.CREAT), EACCES, 140);
    is(tryOpen(at("readable"), O.RDONLY | O.CREAT | O.NOATIME), EPERM, 141);
    is(tryOpen(at("everyones"), O.RDWR | O.CREAT), 0, 142);
    lib.exit(0);
}
