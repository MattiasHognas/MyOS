//! `/test/binds`: `mount` with `MS_BIND`, `MS_REMOUNT`, `MS_MOVE` and the
//! propagation flags, and `unshare(CLONE_NEWNS)`, as the tools make them.
//!
//! What `unshare -m` and `mount` of util-linux call, in their order:
//! `unshare(CLONE_NEWNS)`, `mount("none", "/", NULL, MS_REC | MS_PRIVATE,
//! NULL)`, then `mount --bind`, `mount -o remount,bind,ro`, `mount
//! --move` with a working directory in the mount, and `umount -l`. The
//! binds are seen by the process that made them and its children, in
//! their walks and in `/proc/self/mountinfo` (with the directory each
//! shows, and its flags), and by no one else; a name made through a bind
//! is there through the directory it shows, and the other way; a bind
//! made read-only refuses a change (`EROFS`) while the directory it shows
//! takes it.
//!
//! Then what `bwrap` does up to its `pivot_root`: `MS_SLAVE | MS_REC` on
//! `/`, the new root bound onto itself, directories of the old root
//! bound into it with `MS_BIND | MS_REC`, each made read-only, `nosuid`
//! and `nodev` by a second call, `/proc` and `/dev` (with `/dev/pts`
//! below it) among them.
//!
//! A process with a table of its own is confined by nothing new: user 0
//! makes a device's node still.
//!
//! And `clone` with `CLONE_NEWNS`, and the refusals: without
//! `CAP_SYS_ADMIN` (`EPERM`), and Linux's `EINVAL`, `ELOOP` and
//! `ENOTDIR` in their places.
//!
//! What it mounted is left mounted when its processes end: the kernel's
//! case counts that nothing of it is left then. Exits with 0, or with
//! the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const MS = abi.MS;

const CLONE_NEWNS = 0x20000;
const CLONE_FS = 0x200;
const SIGCHLD = 17;
const MNT_DETACH = 2;
const AT_FDCWD: u64 = @bitCast(@as(i64, -100));

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

fn mountOf(source: ?[*:0]const u8, target: [*:0]const u8, flags: u64) u64 {
    return lib.syscall6(Sys.mount, if (source) |s| @intFromPtr(s) else 0, @intFromPtr(target), 0, flags, 0, 0);
}

fn umount(target: [*:0]const u8, flags: u64) u64 {
    return lib.syscall(Sys.umount2, @intFromPtr(target), flags, 0);
}

fn mkdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.mkdir, @intFromPtr(path), 0o755, 0);
}

fn rmdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.rmdir, @intFromPtr(path), 0, 0);
}

fn unlink(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0);
}

fn chdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.chdir, @intFromPtr(path), 0, 0);
}

fn openMode(path: [*:0]const u8, flags: u64, mode: u64) u64 {
    return lib.syscall6(Sys.openat, AT_FDCWD, @intFromPtr(path), flags, mode, 0, 0);
}

/// Whether `path` names something.
fn there(path: [*:0]const u8) bool {
    return lib.syscall(Sys.access, @intFromPtr(path), 0, 0) == 0;
}

fn make(path: [*:0]const u8) u64 {
    const fd = openMode(path, abi.O.CREAT | abi.O.WRONLY, 0o644);
    if (lib.isError(fd)) return fd;
    _ = lib.close(fd);
    return 0;
}

fn waitFor(child: u64) u64 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    if (status & 0x7f != 0) return 200;
    return @intCast((status >> 8) & 0xff);
}

fn pipe() [2]u64 {
    var fds: [2]i32 = undefined;
    if (lib.syscall(Sys.pipe2, @intFromPtr(&fds), 0, 0) != 0) lib.exit(201);
    return .{ @intCast(fds[0]), @intCast(fds[1]) };
}

fn say(fd: u64) void {
    _ = lib.syscall(Sys.write, fd, @intFromPtr("x"), 1);
}

fn hear(fd: u64) void {
    var b: [1]u8 = undefined;
    _ = lib.read(fd, &b);
}

var text: [16384]u8 = undefined;

/// The line of `file` (`/proc/self/mounts` or `mountinfo`) for the mount
/// at `at`; "" if it has none.
fn lineOf(file: [*:0]const u8, at: [*:0]const u8) []const u8 {
    const fd = lib.open(file);
    if (lib.isError(fd)) return "";
    var len: usize = 0;
    while (len < text.len) {
        const n = lib.read(fd, text[len..]);
        if (lib.isError(n) or n == 0) break;
        len += n;
    }
    _ = lib.close(fd);
    var needle_buf: [128]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, " {s} ", .{std.mem.span(at)}) catch return "";
    var it = std.mem.splitScalar(u8, text[0..len], '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) return line;
    }
    return "";
}

fn has(line: []const u8, what: []const u8) bool {
    return std.mem.indexOf(u8, line, what) != null;
}

/// How many names the directory `path` lists, `.` and `..` left out.
fn listed(path: [*:0]const u8) usize {
    const fd = openMode(path, abi.O.RDONLY | abi.O.DIRECTORY, 0);
    if (lib.isError(fd)) return 999;
    defer _ = lib.close(fd);
    var dents: [1024]u8 align(8) = undefined;
    var count: usize = 0;
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), dents.len);
        if (lib.isError(n) or n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(dents[at + 19 .. at + reclen], 0);
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) count += 1;
            at += reclen;
        }
    }
    return count;
}

var names: [48][96:0]u8 = undefined;
var pid: u64 = 0;

/// A path of this program's: `/tmp/binds-<pid><rest>`.
fn own(slot: usize, comptime rest: []const u8) [*:0]const u8 {
    return (std.fmt.bufPrintSentinel(&names[slot], "/tmp/binds-{d}" ++ rest, .{pid}, 0) catch unreachable).ptr;
}

fn cwdIs(want: [*:0]const u8) bool {
    var buf: [256]u8 = undefined;
    const n = lib.syscall(Sys.getcwd, @intFromPtr(&buf), buf.len, 0);
    if (lib.isError(n) or n == 0) return false;
    return std.mem.eql(u8, buf[0 .. n - 1], std.mem.span(want));
}

/// `unshare -m`, then `mount --make-rprivate /`, `mount --bind`, `mount
/// -o remount,bind,ro`, `mount --move` and `umount -l`. `seen` and `go`:
/// the parent looks from outside once the bind is made.
fn asTools(seen: u64, go: u64) noreturn {
    const src = own(1, "/src");
    const new = own(2, "/new");
    const put = own(3, "/put");
    const INVAL = lib.err(.INVAL);

    expect(lib.syscall(Sys.unshare, CLONE_NEWNS, 0, 0) == 0, 10);
    expect(mountOf("none", "/", MS.REC | MS.PRIVATE) == 0, 11);
    // A table of its own confines nothing: what user 0 may do outside
    // a view (a device's node made) it may do still.
    expect(lib.syscall6(Sys.mknodat, AT_FDCWD, @intFromPtr(own(6, "/src/node")), 0o020600, 0x103, 0, 0) == 0 and unlink(own(6, "/src/node")) == 0, 55);
    // The other propagation flags are taken too, one at a time, at a
    // mount point.
    expect(mountOf("none", "/", MS.REC | MS.SLAVE) == 0 and mountOf("none", "/", MS.SHARED) == 0 and mountOf(null, "/", MS.UNBINDABLE | MS.SILENT) == 0, 12);
    expect(mountOf("none", "/", MS.PRIVATE | MS.SHARED) == INVAL and mountOf("none", "/", MS.PRIVATE | MS.RDONLY) == INVAL and mountOf("none", src, MS.PRIVATE) == INVAL, 13);

    // `mount --bind`: the directory is at the other place too, with what
    // is in it; the flags of the call are not the mount's.
    expect(mountOf(src, new, MS.BIND | MS.RDONLY) == 0, 14);
    expect(there(own(4, "/new/file")) and there(own(5, "/new/sub")) and listed(new) == 2, 15);
    const info = lineOf("/proc/self/mountinfo", new);
    var root_buf: [64]u8 = undefined;
    const root = std.fmt.bufPrint(&root_buf, " /binds-{d}/src ", .{pid}) catch unreachable;
    expect(has(info, root) and has(info, " rw,") and has(info, " - tmpfs "), 16);
    expect(has(lineOf("/proc/self/mounts", new), " rw,"), 17);
    // A name made through one is there through the other, and one
    // removed is gone, whichever was asked before.
    expect(!there(own(6, "/src/made")) and make(own(7, "/new/made")) == 0 and there(own(6, "/src/made")), 18);
    expect(unlink(own(6, "/src/made")) == 0 and !there(own(7, "/new/made")), 19);
    expect(!there(own(7, "/new/back")) and make(own(6, "/src/back")) == 0 and there(own(7, "/new/back")), 20);
    expect(lib.syscall(Sys.rename, @intFromPtr(own(7, "/new/back")), @intFromPtr(own(6, "/src/back2")), 0) == lib.err(.XDEV), 21);
    expect(unlink(own(7, "/new/back")) == 0 and !there(own(6, "/src/back")), 22);
    // Bound twice at one place: not laid over each other here.
    expect(mountOf(src, new, MS.BIND) == lib.err(.BUSY), 23);
    // A file is not bound; a directory goes on a directory.
    expect(mountOf(own(6, "/src/file"), new, MS.BIND) == lib.err(.NOTDIR) and mountOf(src, own(7, "/src/file"), MS.BIND) == lib.err(.NOTDIR), 24);
    expect(mountOf(null, new, MS.BIND) == INVAL and mountOf(own(6, "/none"), new, MS.BIND) == lib.err(.NOENT), 25);

    // The parent looks now: it sees none of it.
    say(seen);
    hear(go);

    // `mount -o remount,bind,ro`: that mount's flags, and no other's.
    expect(mountOf("none", new, MS.REMOUNT | MS.BIND | MS.RDONLY | MS.NOSUID) == 0, 30);
    expect(make(own(7, "/new/no")) == lib.err(.ROFS) and mkdir(own(7, "/new/nodir")) == lib.err(.ROFS), 31);
    expect(make(own(6, "/src/yes")) == 0 and there(own(7, "/new/yes")) and unlink(own(7, "/new/yes")) == lib.err(.ROFS), 32);
    expect(unlink(own(6, "/src/yes")) == 0, 33);
    expect(has(lineOf("/proc/self/mounts", new), " ro,nosuid,relatime"), 34);
    expect(has(lineOf("/proc/self/mountinfo", new), " ro,nosuid,relatime - tmpfs tmpfs rw"), 35);
    // Only a mount point is remounted; a filesystem is not made
    // read-only while it is mounted, and its other flags are taken.
    expect(mountOf("none", src, MS.REMOUNT | MS.BIND | MS.RDONLY) == INVAL, 36);
    expect(mountOf("none", new, MS.REMOUNT | MS.RDONLY) == lib.err(.BUSY), 37);
    expect(mountOf("none", new, MS.REMOUNT | MS.NODEV) == 0 and has(lineOf("/proc/self/mounts", new), " rw,nodev,relatime"), 38);
    expect(mountOf("none", new, MS.REMOUNT | MS.BIND | MS.RDONLY) == 0, 39);

    // `mount --move`, with the working directory in the mount: it is at
    // the new place, read-only still, and the working directory with it.
    expect(chdir(own(5, "/new/sub")) == 0, 40);
    expect(mountOf(src, put, MS.MOVE) == INVAL and mountOf("/", put, MS.MOVE) == INVAL, 41);
    expect(mountOf(new, own(5, "/new/sub"), MS.MOVE) == lib.err(.LOOP), 42);
    expect(mountOf(new, put, MS.MOVE) == 0, 43);
    expect(there(own(4, "/put/file")) and !there(own(5, "/new/file")), 44);
    expect(cwdIs(own(5, "/put/sub")) and there("../file"), 45);
    expect(mkdir(own(5, "/put/nodir")) == lib.err(.ROFS), 46);
    expect(has(lineOf("/proc/self/mountinfo", put), root) and lineOf("/proc/self/mountinfo", new).len == 0, 47);

    // `umount`, busy under the working directory; `umount -l` takes it
    // out at once, and it goes when the directory is let go of.
    expect(umount(put, 0) == lib.err(.BUSY), 50);
    expect(umount(put, MNT_DETACH) == 0, 51);
    expect(!there(own(4, "/put/file")) and lineOf("/proc/self/mounts", put).len == 0, 52);
    expect(umount(put, MNT_DETACH) == INVAL, 53);
    expect(chdir("/") == 0, 54);
    lib.exit(0);
}

/// What `bwrap` makes before its `pivot_root`.
fn asBwrap() noreturn {
    const base = own(1, "/root");
    expect(lib.syscall(Sys.unshare, CLONE_NEWNS | CLONE_FS, 0, 0) == 0, 60);
    expect(mountOf(null, "/", MS.SLAVE | MS.REC) == 0, 61);
    // The new root onto itself, so that it is a mount.
    expect(mountOf(base, base, MS.SILENT | MS.MGC_VAL | MS.BIND | MS.REC) == 0, 62);
    expect(has(lineOf("/proc/self/mountinfo", base), " rw,"), 63);
    const data = own(2, "/root/data");
    const proc = own(3, "/root/proc");
    const dev = own(4, "/root/dev");
    expect(mkdir(data) == 0 and mkdir(proc) == 0 and mkdir(dev) == 0 and mkdir(own(5, "/root/oldroot")) == 0, 64);
    // Directories of the old root into it, each with the mounts below
    // it, then read-only, `nosuid` and `nodev` by a second call.
    expect(mountOf(own(5, "/src"), data, MS.SILENT | MS.BIND | MS.REC) == 0, 65);
    expect(mountOf("none", data, MS.SILENT | MS.BIND | MS.REMOUNT | MS.RDONLY | MS.NOSUID | MS.NODEV) == 0, 66);
    expect(there(own(6, "/root/data/file")) and make(own(7, "/root/data/no")) == lib.err(.ROFS), 67);
    expect(has(lineOf("/proc/self/mounts", data), " ro,nosuid,nodev,relatime"), 68);
    expect(mountOf("/proc", proc, MS.SILENT | MS.BIND | MS.REC) == 0, 69);
    expect(there(own(6, "/root/proc/self/stat")) and has(lineOf("/proc/self/mounts", proc), " proc "), 70);
    expect(mountOf("/dev", dev, MS.SILENT | MS.BIND | MS.REC) == 0, 71);
    const null_fd = openMode(own(6, "/root/dev/null"), abi.O.RDWR, 0);
    expect(!lib.isError(null_fd), 72);
    _ = lib.close(null_fd);
    // `/dev/pts`, a mount below `/dev`, came with it.
    expect(has(lineOf("/proc/self/mounts", own(6, "/root/dev/pts")), " devpts "), 73);
    expect(mountOf("none", dev, MS.SILENT | MS.BIND | MS.REMOUNT | MS.NOSUID) == 0, 74);
    // Through the new root, the tree is the one outside it.
    expect(make(own(6, "/root/made")) == 0 and unlink(own(6, "/root/made")) == 0, 75);
    lib.exit(0);
}

/// Without `CAP_SYS_ADMIN`: none of it.
fn asUser() noreturn {
    expect(lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0, 80);
    const PERM = lib.err(.PERM);
    expect(lib.syscall(Sys.unshare, CLONE_NEWNS, 0, 0) == PERM, 81);
    expect(mountOf(own(1, "/src"), own(2, "/new"), MS.BIND) == PERM, 82);
    expect(mountOf("none", "/", MS.REC | MS.PRIVATE) == PERM and mountOf("none", "/tmp", MS.REMOUNT | MS.BIND | MS.RDONLY) == PERM, 83);
    expect(lib.syscall6(Sys.clone, CLONE_NEWNS | SIGCHLD, 0, 0, 0, 0, 0) == PERM, 84);
    // What asks for nothing new is taken.
    expect(lib.syscall(Sys.unshare, 0, 0, 0) == 0 and lib.syscall(Sys.unshare, CLONE_FS, 0, 0) == 0, 85);
    expect(lib.syscall(Sys.unshare, 0x4000_0000, 0, 0) == lib.err(.INVAL), 86);
    lib.exit(0);
}

pub fn main() noreturn {
    pid = lib.syscall(Sys.getpid, 0, 0, 0);
    const top = own(40, "");
    const src = own(41, "/src");
    const new = own(42, "/new");
    const file = own(43, "/src/file");
    expect(mkdir(top) == 0 and mkdir(src) == 0 and mkdir(own(44, "/src/sub")) == 0 and mkdir(new) == 0 and mkdir(own(44, "/put")) == 0 and mkdir(own(44, "/root")) == 0, 1);
    expect(make(file) == 0, 2);

    // The tools' calls in a process of its own; from here, none of its
    // mounts is seen, while they are there.
    const seen = pipe();
    const go = pipe();
    var child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) asTools(seen[1], go[0]);
    hear(seen[0]);
    expect(!there(own(44, "/new/file")) and lineOf("/proc/self/mounts", new).len == 0, 3);
    say(go[1]);
    var code = waitFor(child);
    expect(code == 0, code);
    expect(!there(own(44, "/new/file")) and !there(own(44, "/put/file")), 4);

    child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) asBwrap();
    code = waitFor(child);
    expect(code == 0, code);
    expect(!there(own(44, "/root/data/file")) and !there(own(44, "/root/proc/self")), 5);

    // `clone` with `CLONE_NEWNS`: the child's table is its own from its
    // first instruction.
    child = lib.syscall6(Sys.clone, CLONE_NEWNS | SIGCHLD, 0, 0, 0, 0, 0);
    expect(!lib.isError(child), 6);
    if (child == 0) {
        if (mountOf(src, new, MS.BIND) != 0) lib.exit(90);
        if (!there(own(45, "/new/file"))) lib.exit(91);
        lib.exit(0);
    }
    code = waitFor(child);
    expect(code == 0, code);
    expect(!there(own(44, "/new/file")), 7);
    expect(lib.syscall6(Sys.clone, CLONE_NEWNS | CLONE_FS | SIGCHLD, 0, 0, 0, 0, 0) == lib.err(.INVAL), 8);

    child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) asUser();
    code = waitFor(child);
    expect(code == 0, code);

    // Its names are gone again: nothing of the binds is in the way.
    expect(unlink(file) == 0, 9);
    for ([_][*:0]const u8{ own(44, "/src/sub"), own(45, "/root/data"), own(46, "/root/proc"), own(47, "/root/dev"), own(39, "/root/oldroot") }) |d| _ = rmdir(d);
    expect(rmdir(own(44, "/root")) == 0 and rmdir(own(44, "/put")) == 0 and rmdir(new) == 0 and rmdir(src) == 0 and rmdir(top) == 0, 95);
    lib.exit(0);
}
