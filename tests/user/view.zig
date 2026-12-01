//! `/test/view`: views (`view.zig`). A child narrows its view to a
//! directory of `/tmp`, `/test` and `/dev/null`; then what is outside is
//! not there (not even to `stat`), the directories on the way are, and
//! list only what leads to the view; neither `..` nor a symbolic link
//! leads out; a directory opened before is a capability (what is beneath
//! it opens relative to it); the view cannot be widened again; a child of
//! the child has it too; programs outside it cannot be run; every call
//! that takes a path keeps to it (a Unix-domain socket's path, `mkdir`,
//! `rename`, `link`, `unlink`, `chdir`, an inotify watch), saying
//! `ENOENT` for what is outside. The parent is not touched. Exits with 0,
//! or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

const AT_FDCWD: u64 = @bitCast(@as(i64, -100));

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

fn stat(path: [*:0]const u8) u64 {
    var st: abi.Stat = undefined;
    return lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0);
}

/// `lstat`: the link itself.
fn lstat(path: [*:0]const u8) u64 {
    var st: abi.Stat = undefined;
    return lib.syscall6(Sys.newfstatat, AT_FDCWD, @intFromPtr(path), @intFromPtr(&st), abi.AT_SYMLINK_NOFOLLOW, 0, 0);
}

fn openAt(dir: u64, path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall6(Sys.openat, dir, @intFromPtr(path), flags, 0o644, 0, 0);
}

fn view(paths: []const [*:0]const u8) u64 {
    return lib.syscall(Sys.myos_view, @intFromPtr(paths.ptr), paths.len, 0);
}

fn wait(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

/// The names in directory `fd`, space-separated, `.` and `..` left out.
fn names(fd: u64, out: []u8) []const u8 {
    var buf: [1024]u8 align(8) = undefined;
    var len: usize = 0;
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&buf), buf.len);
        if (lib.isError(n) or n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const size = std.mem.readInt(u16, buf[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(buf[at + 19 ..], 0);
            at += size;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (len != 0 and len < out.len) {
                out[len] = ' ';
                len += 1;
            }
            const take = @min(name.len, out.len - len);
            @memcpy(out[len..][0..take], name[0..take]);
            len += take;
        }
    }
    return out[0..len];
}

var dir_buf: [48]u8 = undefined;
var inside_buf: [64]u8 = undefined;
var link_buf: [64]u8 = undefined;
var up_buf: [80]u8 = undefined;
var sock_out_buf: [48]u8 = undefined;
var sock_in_buf: [64]u8 = undefined;
var made_buf: [48]u8 = undefined;
var cold_buf: [64]u8 = undefined;
var late_buf: [64]u8 = undefined;

/// `call` (`bind` or `connect`) of the Unix-domain socket `fd` with the
/// path `path`.
fn unixName(fd: u64, call: u64, path: [*:0]const u8) u64 {
    var addr: abi.SockaddrUn = .{};
    const text = std.mem.span(path);
    @memcpy(addr.path[0..text.len], text);
    return lib.syscall(call, fd, @intFromPtr(&addr), 2 + text.len + 1);
}

fn z(out: []u8, comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    const t = std.fmt.bufPrint(out[0 .. out.len - 1], fmt, args) catch unreachable;
    out[t.len] = 0;
    return @ptrCast(out.ptr);
}

pub fn main() noreturn {
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    const dir = z(&dir_buf, "/tmp/view-{d}", .{pid});
    const inside = z(&inside_buf, "/tmp/view-{d}/file", .{pid});
    const link = z(&link_buf, "/tmp/view-{d}/link", .{pid});
    const up = z(&up_buf, "/tmp/view-{d}/../view-other-{d}", .{ pid, pid });
    const sock_out = z(&sock_out_buf, "/tmp/view-sock-{d}", .{pid});
    const sock_in = z(&sock_in_buf, "/tmp/view-{d}/sock", .{pid});
    const made = z(&made_buf, "/tmp/view-made-{d}", .{pid});
    const cold = z(&cold_buf, "/tmp/view-{d}/cold", .{pid});
    const late = z(&late_buf, "/tmp/view-{d}/late", .{pid});
    expect(lib.syscall(Sys.mkdir, @intFromPtr(dir), 0o755, 0) == 0, 1);
    _ = lib.close(openAt(AT_FDCWD, inside, abi.O.WRONLY | abi.O.CREAT));
    expect(lib.syscall(Sys.symlink, @intFromPtr("/etc/motd"), @intFromPtr(link), 0) == 0, 2);
    // The link followed once here, so that the cache of names has it and
    // its target (warm); another into what the child will not see, never
    // followed (cold).
    expect(stat(link) == 0, 48);
    expect(lib.syscall(Sys.symlink, @intFromPtr("/bin/sh"), @intFromPtr(cold), 0) == 0, 49);
    // A directory opened before the view is narrowed: a capability.
    const etc = openAt(AT_FDCWD, "/etc", abi.O.RDONLY | abi.O.DIRECTORY);
    expect(!lib.isError(etc), 3);
    // A socket outside the view the child gets, listening.
    const listening = lib.syscall(Sys.socket, abi.AF.UNIX, abi.SOCK.STREAM, 0);
    expect(unixName(listening, Sys.bind, sock_out) == 0 and lib.syscall(Sys.listen, listening, 1, 0) == 0, 4);

    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        expect(view(&.{ dir, "/test", "/dev/null" }) == 0, 10);
        // Outside: not there at all.
        expect(stat("/etc/motd") == lib.err(.NOENT) and stat("/etc") == lib.err(.NOENT), 11);
        expect(openAt(AT_FDCWD, "/etc/motd", abi.O.RDONLY) == lib.err(.NOENT), 12);
        expect(stat("/bin/sh") == lib.err(.NOENT) and stat("/proc/self") == lib.err(.NOENT), 13);
        // Inside, and the directories on the way to it.
        expect(stat(inside) == 0 and stat(dir) == 0 and stat("/tmp") == 0 and stat("/") == 0, 14);
        expect(stat("/test/view") == 0 and stat("/dev/null") == 0 and stat("/dev/urandom") == lib.err(.NOENT), 15);
        // `/` lists only what leads to the view.
        var out: [256]u8 = undefined;
        const root = openAt(AT_FDCWD, "/", abi.O.RDONLY | abi.O.DIRECTORY);
        expect(!lib.isError(root), 16);
        const listed = names(root, &out);
        expect(std.mem.indexOf(u8, listed, "tmp") != null and std.mem.indexOf(u8, listed, "test") != null and std.mem.indexOf(u8, listed, "dev") != null, 17);
        expect(std.mem.indexOf(u8, listed, "etc") == null and std.mem.indexOf(u8, listed, "bin") == null, 18);
        _ = lib.close(root);
        // Neither a link nor `..` leads out.
        expect(openAt(AT_FDCWD, link, abi.O.RDONLY) == lib.err(.NOENT), 19);
        expect(openAt(AT_FDCWD, up, abi.O.RDONLY | abi.O.CREAT) == lib.err(.NOENT), 20);
        // The same, asked again and again, with the names in the cache:
        // the view is asked of the path the link leads to every time, the
        // cache only says what is there. The links themselves are inside.
        for (0..3) |_| {
            expect(openAt(AT_FDCWD, link, abi.O.RDONLY) == lib.err(.NOENT) and stat(link) == lib.err(.NOENT), 50);
            expect(openAt(AT_FDCWD, cold, abi.O.RDONLY) == lib.err(.NOENT) and stat(cold) == lib.err(.NOENT), 51);
            expect(lstat(link) == 0 and lstat(cold) == 0, 52);
        }
        // A name that is not there, kept as missing.
        expect(stat(late) == lib.err(.NOENT), 53);
        // The directory opened before: what is beneath it, and not above.
        const motd = openAt(etc, "motd", abi.O.RDONLY);
        expect(!lib.isError(motd), 21);
        _ = lib.close(motd);
        expect(openAt(etc, "../bin/sh", abi.O.RDONLY) == lib.err(.NOENT), 22);
        // Names of the filesystem are the view's in every call that takes
        // one: a socket's path, a directory to make, a rename's or a
        // link's other end, a file to remove, a directory to go to or to
        // watch. Outside: not there (never "refused", which would say
        // something is).
        const outside_sock = lib.syscall(Sys.socket, abi.AF.UNIX, abi.SOCK.STREAM, 0);
        expect(unixName(outside_sock, Sys.connect, sock_out) == lib.err(.NOENT), 34);
        expect(unixName(outside_sock, Sys.bind, made) == lib.err(.NOENT), 35);
        const inside_sock = lib.syscall(Sys.socket, abi.AF.UNIX, abi.SOCK.STREAM, 0);
        expect(unixName(inside_sock, Sys.bind, sock_in) == 0 and lib.syscall(Sys.listen, inside_sock, 1, 0) == 0, 36);
        expect(unixName(outside_sock, Sys.connect, sock_in) == 0, 37);
        expect(lib.syscall(Sys.unlink, @intFromPtr(sock_in), 0, 0) == 0, 38);
        expect(lib.syscall(Sys.mkdir, @intFromPtr(made), 0o755, 0) == lib.err(.NOENT), 39);
        expect(lib.syscall(Sys.rename, @intFromPtr(inside), @intFromPtr(made), 0) == lib.err(.NOENT) and stat(inside) == 0, 40);
        expect(lib.syscall(Sys.link, @intFromPtr(inside), @intFromPtr(made), 0) == lib.err(.NOENT), 41);
        expect(lib.syscall(Sys.unlink, @intFromPtr(sock_out), 0, 0) == lib.err(.NOENT), 42);
        expect(lib.syscall(Sys.chdir, @intFromPtr("/etc"), 0, 0) == lib.err(.NOENT) and lib.syscall(Sys.chdir, @intFromPtr(dir), 0, 0) == 0, 43);
        const watcher = lib.syscall(Sys.inotify_init1, 0, 0, 0);
        expect(lib.syscall(Sys.inotify_add_watch, watcher, @intFromPtr("/etc"), 2) == lib.err(.NOENT), 44);
        expect(!lib.isError(lib.syscall(Sys.inotify_add_watch, watcher, @intFromPtr(dir), 2)), 45);
        for ([_]u64{ outside_sock, inside_sock, watcher }) |one| _ = lib.close(one);
        // Never wider again; narrower is fine.
        expect(view(&.{"/etc"}) == lib.err(.PERM) and view(&.{"/"}) == lib.err(.PERM), 23);
        expect(view(&.{ dir, "/test" }) == 0 and stat("/dev/null") == lib.err(.NOENT), 24);
        expect(view(&.{"relative"}) == lib.err(.INVAL), 25);
        // A program outside it cannot be run; one inside can.
        expect(lib.run("/bin/true") == lib.err(.NOENT), 26);
        // A child of the child sees the same.
        const grandchild = lib.syscall(Sys.fork, 0, 0, 0);
        if (grandchild == 0) lib.exit(if (stat("/etc/motd") == lib.err(.NOENT) and stat(inside) == 0) 0 else 1);
        expect(wait(grandchild) == 0, 27);
        lib.exit(0);
    }
    // (A failing check of the child's is its exit status, said as ours.)
    const status = wait(child);
    expect(status == 0, if (status & 0x7F == 0) @as(u64, @intCast((status >> 8) & 0xFF)) else 30);
    // The parent is not touched.
    expect(stat("/etc/motd") == 0 and stat("/bin/sh") == 0, 31);
    // What the child was refused is there for the parent, through the
    // links too; and the name it found missing, once made, is there.
    expect(stat(link) == 0 and stat(cold) == 0, 54);
    _ = lib.close(openAt(AT_FDCWD, late, abi.O.WRONLY | abi.O.CREAT));
    expect(stat(late) == 0 and lib.syscall(Sys.unlink, @intFromPtr(late), 0, 0) == 0 and stat(late) == lib.err(.NOENT), 55);
    expect(lib.syscall(Sys.unlink, @intFromPtr(cold), 0, 0) == 0, 56);
    expect(stat(sock_out) == 0 and stat(made) == lib.err(.NOENT), 46);
    _ = lib.close(listening);
    expect(lib.syscall(Sys.unlink, @intFromPtr(sock_out), 0, 0) == 0, 47);
    _ = lib.close(etc);
    expect(lib.syscall(Sys.unlink, @intFromPtr(link), 0, 0) == 0 and lib.syscall(Sys.unlink, @intFromPtr(inside), 0, 0) == 0, 32);
    expect(lib.syscall(Sys.rmdir, @intFromPtr(dir), 0, 0) == 0, 33);
    lib.exit(0);
}
