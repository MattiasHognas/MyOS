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
//! Then what `bwrap` does, whole: `MS_SLAVE | MS_REC` on `/`, a
//! filesystem in memory (`mount -t tmpfs`) as its base, the new root a
//! directory of it bound onto itself, `pivot_root` to the base with the
//! old root below it, directories of the old root bound into the new
//! one with `MS_BIND | MS_REC`, each made read-only, `nosuid` and `nodev`
//! by a second call (`/dev` with `/dev/pts` below it among them), a
//! `/proc` and a `/tmp` of its own, the old root detached
//! (`umount2(MNT_DETACH)`), and `pivot_root(".", ".")` onto the new root
//! with the base detached through a directory held: the new root alone
//! is left, which `/proc/self/mountinfo` and `/proc/self/root` say.
//!
//! `unshare -m` and `chroot` into a filesystem in memory with a bind and
//! a `/proc` in it: a root that is no mount, the mounts below it shown
//! from it, a working directory outside it "(unreachable)".
//!
//! `mount -t tmpfs` with Linux's options: `size=` and `nr_inodes=` hold
//! (`ENOSPC`), `mode=`, `uid=` and `gid=` are its own directory's, an
//! option it does not know is `EINVAL`, `statfs` says its limits, its
//! own directory's times, owner and bits change as another's do (by
//! `.` from inside it too, as `tar` sets them), and two processes that
//! each mount one at the same place see their own.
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

/// `mount` of a filesystem of the type `kind`, with its options.
fn mountFs(source: [*:0]const u8, target: [*:0]const u8, kind: [*:0]const u8, flags: u64, data: ?[*:0]const u8) u64 {
    return lib.syscall6(Sys.mount, @intFromPtr(source), @intFromPtr(target), @intFromPtr(kind), flags, if (data) |d| @intFromPtr(d) else 0, 0);
}

fn pivot(new: [*:0]const u8, put_old: [*:0]const u8) u64 {
    return lib.syscall(Sys.pivot_root, @intFromPtr(new), @intFromPtr(put_old), 0);
}

fn linkOf(path: [*:0]const u8, buf: []u8) []const u8 {
    const n = lib.syscall(Sys.readlink, @intFromPtr(path), @intFromPtr(buf.ptr), buf.len);
    if (lib.isError(n)) return "";
    return buf[0..n];
}

fn modeOf(path: [*:0]const u8) u32 {
    var st: abi.Stat = undefined;
    if (lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0) != 0) return 0;
    return st.mode & 0o7777;
}

/// `/proc/self/mountinfo`, whole.
fn infoText() []const u8 {
    const fd = lib.open("/proc/self/mountinfo");
    if (lib.isError(fd)) return "";
    var len: usize = 0;
    while (len < text.len) {
        const n = lib.read(fd, text[len..]);
        if (lib.isError(n) or n == 0) break;
        len += n;
    }
    _ = lib.close(fd);
    return text[0..len];
}

/// The line of `/proc/self/mountinfo` whose mount point (its fifth
/// field) is `at`; "" if there is none.
fn infoAt(at: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, infoText(), '\n');
    while (it.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ' ');
        for (0..4) |_| _ = fields.next();
        const point = fields.next() orelse continue;
        if (std.mem.eql(u8, point, at)) return line;
    }
    return "";
}

/// How many mounts `/proc/self/mountinfo` lists.
fn mountCount() usize {
    return std.mem.count(u8, infoText(), "\n");
}

var names: [64][96:0]u8 = undefined;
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

/// `bwrap`'s whole sequence: a filesystem in memory as the base, the new
/// root a directory of it bound onto itself, `pivot_root` to the base
/// with the old root below it, directories of the old root bound into
/// the new one (each made read-only, `nosuid` and `nodev` by a second
/// call), a `/proc` and a `/tmp` of its own, the old root detached, and
/// a second `pivot_root` onto the new root itself, which drops the
/// base. (`bwrap`'s base is `/tmp`; a mount is not laid over a mount
/// point here, so it is a directory below it.)
fn asBwrap() noreturn {
    const base = own(1, "/root");
    expect(lib.syscall(Sys.unshare, CLONE_NEWNS | CLONE_FS, 0, 0) == 0, 60);
    expect(mountOf(null, "/", MS.SLAVE | MS.REC) == 0, 61);
    expect(mountFs("tmpfs", base, "tmpfs", MS.NODEV | MS.NOSUID, null) == 0 and chdir(base) == 0, 62);
    // The new root onto itself, so that it is a mount.
    expect(mkdir("newroot") == 0 and mountOf("newroot", "newroot", MS.SILENT | MS.MGC_VAL | MS.BIND | MS.REC) == 0 and mkdir("oldroot") == 0, 63);
    expect(pivot(base, "oldroot") == 0, 64);
    expect(chdir("/") == 0 and cwdIs("/") and there("/newroot") and !there("/test"), 65);
    // The old root, with what was mounted in it, below the base.
    var src_buf: [96]u8 = undefined;
    const src = (std.fmt.bufPrintSentinel(&src_buf, "/oldroot/tmp/binds-{d}/src", .{pid}, 0) catch unreachable).ptr;
    expect(there("/oldroot/test/binds") and there(src) and there("/oldroot/proc/self/stat"), 66);

    // Directories of the old root into the new one, each with the
    // mounts below it, then read-only, `nosuid` and `nodev` by a second
    // call.
    expect(mkdir("/newroot/data") == 0 and mountOf(src, "/newroot/data", MS.SILENT | MS.BIND | MS.REC) == 0, 67);
    expect(mountOf("none", "/newroot/data", MS.SILENT | MS.BIND | MS.REMOUNT | MS.RDONLY | MS.NOSUID | MS.NODEV) == 0, 68);
    expect(there("/newroot/data/file") and make("/newroot/data/no") == lib.err(.ROFS), 69);
    expect(mkdir("/newroot/dev") == 0 and mountOf("/oldroot/dev", "/newroot/dev", MS.SILENT | MS.BIND | MS.REC) == 0, 70);
    expect(mountOf("none", "/newroot/dev", MS.SILENT | MS.BIND | MS.REMOUNT | MS.NOSUID) == 0, 71);
    // A `/proc` and a `/tmp` of its own.
    expect(mkdir("/newroot/proc") == 0 and mountFs("proc", "/newroot/proc", "proc", MS.NOSUID | MS.NOEXEC | MS.NODEV, null) == 0, 72);
    expect(mkdir("/newroot/tmp") == 0 and mountFs("tmpfs", "/newroot/tmp", "tmpfs", MS.NOSUID | MS.NODEV, "mode=0755") == 0, 73);

    // The old root let go of, then the base: the new root onto itself,
    // and the base, on top of it, detached through the directory held.
    expect(mountOf("oldroot", "oldroot", MS.REC | MS.SILENT | MS.PRIVATE) == 0 and umount("oldroot", MNT_DETACH) == 0, 74);
    expect(there("/oldroot") and !there("/oldroot/test") and !there("/oldroot/proc/self/stat") and there("/newroot/data/file"), 75);
    const old_fd = openMode("/", abi.O.RDONLY | abi.O.DIRECTORY, 0);
    expect(!lib.isError(old_fd) and chdir("/newroot") == 0, 76);
    expect(pivot(".", ".") == 0, 77);
    expect(lib.syscall(Sys.fchdir, old_fd, 0, 0) == 0 and umount(".", MNT_DETACH) == 0 and chdir("/") == 0, 78);
    _ = lib.close(old_fd);

    // The new root alone, with what was mounted in it.
    expect(cwdIs("/") and there("/data/file") and !there("/newroot") and !there("/oldroot") and there("/../data/file"), 79);
    expect(make("/data/no") == lib.err(.ROFS) and there("/proc/self/stat") and make("/tmp/own") == 0, 80);
    const null_fd = openMode("/dev/null", abi.O.RDWR, 0);
    expect(!lib.isError(null_fd), 81);
    _ = lib.close(null_fd);
    var link: [64]u8 = undefined;
    expect(std.mem.eql(u8, linkOf("/proc/self/root", &link), "/") and std.mem.eql(u8, linkOf("/proc/self/cwd", &link), "/"), 82);
    // The table, as the new root shows it: itself at `/` (a directory of
    // the base's filesystem), and each mount in it where it is now.
    var root_buf: [64]u8 = undefined;
    const root = std.fmt.bufPrint(&root_buf, " /binds-{d}/src ", .{pid}) catch unreachable;
    expect(has(infoAt("/"), " /newroot / ") and has(infoAt("/"), " - tmpfs "), 83);
    expect(has(infoAt("/data"), root) and has(infoAt("/data"), " ro,nosuid,nodev,relatime"), 84);
    expect(has(infoAt("/proc"), " - proc ") and has(infoAt("/tmp"), " - tmpfs ") and has(infoAt("/dev"), " rw,nosuid,") and has(infoAt("/dev/pts"), " - devpts "), 85);
    // Nothing of the old root or the base is in it.
    expect(infoAt("/oldroot").len == 0 and infoAt("/test").len == 0 and infoAt("/sys").len == 0 and infoAt("/newroot").len == 0, 86);
    expect(modeOf("/tmp") == 0o755 and modeOf("/") != 0, 87);
    lib.exit(0);
}

/// `unshare -m`, a filesystem in memory with a bind and a `/proc` in it,
/// and `chroot` into it: the process's root, and no mount.
fn asChroot() noreturn {
    const at = own(2, "/new");
    expect(lib.syscall(Sys.unshare, CLONE_NEWNS, 0, 0) == 0 and mountOf("none", "/", MS.REC | MS.PRIVATE) == 0, 100);
    expect(mountFs("tmpfs", at, "tmpfs", 0, "size=64k,mode=755") == 0, 101);
    expect(mkdir(own(3, "/new/data")) == 0 and mkdir(own(4, "/new/proc")) == 0, 102);
    expect(mountOf(own(5, "/src"), own(3, "/new/data"), MS.BIND) == 0 and mountFs("proc", own(4, "/new/proc"), "proc", 0, null) == 0, 103);
    // The working directory stays where it is, outside the new root:
    // said as Linux says it.
    expect(chdir(own(6, "/src/sub")) == 0 and lib.syscall(Sys.chroot, @intFromPtr(at), 0, 0) == 0, 104);
    var cwd_buf: [128]u8 = undefined;
    const outside = std.fmt.bufPrintSentinel(&cwd_buf, "(unreachable)/tmp/binds-{d}/src/sub", .{pid}, 0) catch unreachable;
    expect(cwdIs(outside.ptr), 105);
    expect(chdir("/") == 0 and cwdIs("/"), 106);
    expect(there("/data/file") and there("/../data/sub") and !there("/tmp") and !there("/test"), 107);
    var link: [64]u8 = undefined;
    expect(std.mem.eql(u8, linkOf("/proc/self/root", &link), "/") and std.mem.eql(u8, linkOf("/proc/self/cwd", &link), "/"), 108);
    // The mounts below the root, from the root; the others not at all.
    expect(has(infoAt("/"), " / / ") and has(infoAt("/"), " - tmpfs ") and has(infoAt("/proc"), " - proc "), 109);
    var root_buf: [64]u8 = undefined;
    const root = std.fmt.bufPrint(&root_buf, " /binds-{d}/src ", .{pid}) catch unreachable;
    expect(has(infoAt("/data"), root) and infoAt("/tmp").len == 0 and infoAt("/dev").len == 0 and mountCount() == 3, 110);
    // What `size=` allows, and not a block more.
    const fd = openMode("/big", abi.O.CREAT | abi.O.WRONLY, 0o644);
    expect(!lib.isError(fd), 111);
    var block: [4096]u8 = @splat(7);
    for (0..16) |_| expect(lib.syscall(Sys.write, fd, @intFromPtr(&block), block.len) == block.len, 112);
    expect(lib.syscall(Sys.write, fd, @intFromPtr(&block), 1) == lib.err(.NOSPC), 113);
    _ = lib.close(fd);
    // Again, deeper, into the bind.
    expect(lib.syscall(Sys.chroot, @intFromPtr("/data"), 0, 0) == 0 and there("/file") and !there("/data") and !there("/big"), 114);
    lib.exit(0);
}

/// `mount -t tmpfs` and its options, as Linux reads them: the limits
/// hold, the mount's own directory has the bits and owner asked for, and
/// what is in it goes with the mount.
fn asTmpfs() noreturn {
    const new = own(2, "/new");
    const INVAL = lib.err(.INVAL);
    const NOSPC = lib.err(.NOSPC);
    expect(lib.syscall(Sys.unshare, CLONE_NEWNS, 0, 0) == 0, 120);
    expect(mountFs("tmpfs", new, "tmpfs", 0, "bogus") == INVAL and mountFs("tmpfs", new, "tmpfs", 0, "size=1x") == INVAL, 121);
    expect(mountFs("tmpfs", new, "tmpfs", 0, "mode=9") == INVAL and mountFs("tmpfs", new, "tmpfs", 0, "uid=me") == INVAL and mountFs("tmpfs", new, "tmpfs", 0, "size=8k,nosuch=1") == INVAL, 122);
    expect(lineOf("/proc/self/mounts", new).len == 0, 123);
    expect(mountFs("tmpfs", new, "tmpfs", 0, "size=8k,nr_inodes=4,mode=0750,uid=1000,gid=100") == 0, 124);
    expect(mountFs("tmpfs", new, "tmpfs", 0, null) == lib.err(.BUSY), 125);
    var st: abi.Stat = undefined;
    expect(lib.syscall(Sys.stat, @intFromPtr(new), @intFromPtr(&st), 0) == 0 and st.mode & 0o7777 == 0o750 and st.uid == 1000 and st.gid == 100, 126);
    var sf: abi.StatFs = undefined;
    expect(lib.syscall(Sys.statfs, @intFromPtr(new), @intFromPtr(&sf), 0) == 0, 127);
    expect(sf.type == abi.TMPFS_MAGIC and sf.blocks == 2 and sf.bfree == 2 and sf.files == 4 and sf.ffree == 3 and sf.flags & 1 == 0, 128);
    expect(has(lineOf("/proc/self/mounts", new), " tmpfs rw,") and listed(new) == 0, 129);
    // `nr_inodes=4`: its own directory and three more, a hard link one
    // of them.
    const a = own(3, "/new/a");
    expect(make(a) == 0 and make(own(4, "/new/b")) == 0 and make(own(5, "/new/c")) == 0, 130);
    expect(make(own(6, "/new/d")) == NOSPC and mkdir(own(6, "/new/d")) == NOSPC, 131);
    expect(lib.syscall(Sys.symlink, @intFromPtr("a"), @intFromPtr(own(6, "/new/d")), 0) == NOSPC, 132);
    expect(lib.syscall(Sys.link, @intFromPtr(a), @intFromPtr(own(6, "/new/d")), 0) == NOSPC, 133);
    expect(unlink(own(5, "/new/c")) == 0 and lib.syscall(Sys.link, @intFromPtr(a), @intFromPtr(own(6, "/new/d")), 0) == 0, 134);
    expect(make(own(5, "/new/c")) == NOSPC and make(a) == 0, 135); // one that is there is opened
    expect(lib.syscall(Sys.statfs, @intFromPtr(new), @intFromPtr(&sf), 0) == 0 and sf.ffree == 0, 136);
    // `size=8k`: two blocks.
    const fd = openMode(a, abi.O.WRONLY, 0);
    expect(!lib.isError(fd), 137);
    var block: [4096]u8 = @splat(7);
    expect(lib.syscall(Sys.write, fd, @intFromPtr(&block), block.len) == block.len and lib.syscall(Sys.write, fd, @intFromPtr(&block), block.len) == block.len, 138);
    expect(lib.syscall(Sys.write, fd, @intFromPtr(&block), 1) == NOSPC, 139);
    expect(lib.syscall(Sys.statfs, @intFromPtr(new), @intFromPtr(&sf), 0) == 0 and sf.bfree == 0 and sf.blocks == 2, 140);
    // Not unmounted under an open file; then gone with what was in it.
    expect(umount(new, 0) == lib.err(.BUSY), 141);
    _ = lib.close(fd);
    expect(umount(new, 0) == 0 and !there(a) and lineOf("/proc/self/mounts", new).len == 0, 142);
    // With no options: Linux's defaults, and empty.
    expect(mountFs("none", new, "tmpfs", MS.NOSUID, null) == 0 and listed(new) == 0, 143);
    expect(lib.syscall(Sys.stat, @intFromPtr(new), @intFromPtr(&st), 0) == 0 and st.mode & 0o7777 == 0o1777 and st.uid == 0 and st.gid == 0, 144);
    expect(lib.syscall(Sys.statfs, @intFromPtr(new), @intFromPtr(&sf), 0) == 0 and sf.blocks != 0 and sf.files == sf.blocks and sf.bfree == sf.blocks, 145);
    expect(has(lineOf("/proc/self/mounts", new), " tmpfs rw,nosuid"), 146);
    // `size=0`: no limit, which `statfs` says with zeroes.
    expect(umount(new, 0) == 0 and mountFs("tmpfs", new, "tmpfs", 0, "size=0,nr_inodes=0") == 0, 147);
    expect(lib.syscall(Sys.statfs, @intFromPtr(new), @intFromPtr(&sf), 0) == 0 and sf.blocks == 0 and sf.files == 0, 148);
    // Its own directory's times, owner and bits changed as any other's:
    // as the working directory, by ".", as `tar` (`dpkg-deb -x`) does
    // after it unpacked into it, and by its path.
    expect(chdir(new) == 0, 151);
    const times = [2]abi.TimeSpec{ .{ .sec = 1000, .nsec = 0 }, .{ .sec = 2000, .nsec = 0 } };
    expect(lib.syscall6(Sys.utimensat, AT_FDCWD, @intFromPtr("."), @intFromPtr(&times), 0, 0, 0) == 0, 152);
    expect(lib.syscall6(Sys.fchownat, AT_FDCWD, @intFromPtr("."), 1000, 100, 0, 0) == 0, 153);
    expect(lib.syscall6(Sys.fchmodat, AT_FDCWD, @intFromPtr("."), 0o750, 0, 0, 0) == 0, 154);
    expect(lib.syscall(Sys.stat, @intFromPtr(new), @intFromPtr(&st), 0) == 0 and st.mode & 0o7777 == 0o750 and st.uid == 1000 and st.gid == 100 and st.mtime.sec == 2000 and st.atime.sec == 1000, 155);
    expect(lib.syscall6(Sys.fchmodat, AT_FDCWD, @intFromPtr(new), 0o1777, 0, 0, 0) == 0 and lib.syscall6(Sys.fchownat, AT_FDCWD, @intFromPtr(new), 0, 0, 0, 0) == 0, 156);
    expect(lib.syscall(Sys.stat, @intFromPtr("."), @intFromPtr(&st), 0) == 0 and st.mode & 0o7777 == 0o1777 and st.uid == 0 and st.gid == 0 and chdir("/") == 0, 157);
    // Left mounted, with a file's pages in it: gone with the process.
    const kept = openMode(a, abi.O.CREAT | abi.O.WRONLY, 0o644);
    expect(!lib.isError(kept), 149);
    for (0..32) |_| expect(lib.syscall(Sys.write, kept, @intFromPtr(&block), block.len) == block.len, 150);
    lib.exit(0);
}

/// One of two processes that each mount a filesystem in memory at the
/// same place: it sees its own alone. `mine` is the name it makes,
/// `other` the one the other does; `seen` and `go` let the two be
/// mounted at once.
fn asOneOfTwo(mine: [*:0]const u8, other: [*:0]const u8, seen: u64, go: u64) noreturn {
    const new = own(2, "/new");
    expect(lib.syscall(Sys.unshare, CLONE_NEWNS, 0, 0) == 0, 160);
    expect(mountFs("tmpfs", new, "tmpfs", 0, "size=1m") == 0, 161);
    expect(listed(new) == 0 and make(mine) == 0, 162);
    say(seen);
    hear(go);
    expect(there(mine) and !there(other) and listed(new) == 1, 163);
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
    expect(mountFs("tmpfs", own(2, "/new"), "tmpfs", 0, null) == PERM and pivot(own(1, "/src"), own(1, "/src")) == PERM, 84);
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

    for ([_]*const fn () noreturn{ asBwrap, asChroot, asTmpfs }) |f| {
        child = lib.syscall(Sys.fork, 0, 0, 0);
        if (child == 0) f();
        code = waitFor(child);
        expect(code == 0, code);
        // None of it is here: no mount, and nothing in the directories
        // the filesystems in memory were mounted on.
        expect(listed(own(44, "/root")) == 0 and listed(new) == 0 and there("/test/binds"), 5);
        expect(lineOf("/proc/self/mounts", new).len == 0 and lineOf("/proc/self/mounts", own(44, "/root")).len == 0, 5);
    }

    // Two processes, each with a filesystem in memory at the same place,
    // both mounted at once: each sees its own, and this one neither.
    {
        const seen_a = pipe();
        const seen_b = pipe();
        const go_both = pipe();
        const a = lib.syscall(Sys.fork, 0, 0, 0);
        if (a == 0) asOneOfTwo(own(50, "/new/a"), own(51, "/new/b"), seen_a[1], go_both[0]);
        const b = lib.syscall(Sys.fork, 0, 0, 0);
        if (b == 0) asOneOfTwo(own(51, "/new/b"), own(50, "/new/a"), seen_b[1], go_both[0]);
        hear(seen_a[0]);
        hear(seen_b[0]);
        expect(listed(new) == 0, 96);
        say(go_both[1]);
        say(go_both[1]);
        code = waitFor(a);
        expect(code == 0, code);
        code = waitFor(b);
        expect(code == 0, code);
        expect(listed(new) == 0, 97);
    }

    // `clone` with `CLONE_NEWNS`: the child's table is its own from its
    // first instruction.
    child = lib.syscall6(Sys.clone, CLONE_NEWNS | SIGCHLD, 0, 0, 0, 0, 0);
    expect(!lib.isError(child), 6);
    if (child == 0) {
        const r = mountOf(src, new, MS.BIND);
        if (r != 0) {
            lib.print("  binds: the bind in the table clone made: error {d}\n", .{-%r});
            lib.exit(90);
        }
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
    expect(rmdir(own(44, "/src/sub")) == 0, 94);
    expect(rmdir(own(44, "/root")) == 0 and rmdir(own(44, "/put")) == 0 and rmdir(new) == 0 and rmdir(src) == 0 and rmdir(top) == 0, 95);
    lib.exit(0);
}
