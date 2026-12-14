//! `/test/paths`: what a path a program gives comes to, as
//! path_resolution(7) says it, and what the program is told of it after.
//!
//! `.` and empty names are passed over; `..` is the directory above (the
//! root's is the root), across a mount point too, and after a link the
//! directory above what the link leads to; a link's target is walked
//! from the directory the link is in; a path that ends in `/.` or in a
//! slash names the directory, through a link too, for `lstat` as well.
//! `.` and `..` are of a directory: `ENOTDIR` after a file, `ENOENT`
//! after what is not there, and nothing is made by a path that goes
//! through a name that is not there. `ENOENT` for an empty path,
//! `ENOTDIR` for a file named with a slash at its end, `ELOOP` after
//! forty links, `ENAMETOOLONG` for a name of more than 255 bytes and a
//! path of more than 4095. A view is not left by `..`.
//!
//! Whatever a file or directory was named by, its path is told plain:
//! `getcwd`, `/proc/self/cwd`, `/proc/self/fd/<n>` of a directory.
//!
//! With an argument, the directory to work in (default `/tmp`). Exits
//! with 0, or with the number of the first failing check; what it made
//! is removed either way.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const O = abi.O;
const S = abi.S;

const CWD: u64 = @bitCast(@as(i64, abi.AT_FDCWD));

var main_pid: u64 = 0;

fn expect(ok: bool, check: u64) void {
    if (ok) return;
    lib.print("paths: check {d} failed\n", .{check});
    if (lib.syscall(Sys.getpid, 0, 0, 0) == main_pid) cleanUp();
    lib.exit(check);
}

var names: [6][400:0]u8 = undefined;
var base_buf: [120]u8 = undefined;
var base: []const u8 = "";

/// A path of this process's: `<base><rest>`.
fn at(slot: usize, rest: []const u8) [*:0]const u8 {
    return (std.fmt.bufPrintSentinel(&names[slot], "{s}{s}", .{ base, rest }, 0) catch unreachable).ptr;
}

fn text(slot: usize, rest: []const u8) []const u8 {
    return std.mem.span(at(slot, rest));
}

fn mkdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.mkdir, @intFromPtr(path), 0o755, 0);
}

fn symlink(target: [*:0]const u8, path: [*:0]const u8) u64 {
    return lib.syscall(Sys.symlink, @intFromPtr(target), @intFromPtr(path), 0);
}

fn chdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.chdir, @intFromPtr(path), 0, 0);
}

fn openAt(dirfd: u64, path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall6(Sys.openat, dirfd, @intFromPtr(path), flags, 0o644, 0, 0);
}

fn statAt(dirfd: u64, path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall6(Sys.newfstatat, dirfd, @intFromPtr(path), @intFromPtr(&st), flags, 0, 0);
}

var st: abi.Stat = undefined;

/// The inode number of what `path` names, links followed; 0 if nothing.
fn ino(path: [*:0]const u8) u64 {
    return if (statAt(CWD, path, 0) == 0) st.ino else 0;
}

fn stat(path: [*:0]const u8) u64 {
    return statAt(CWD, path, 0);
}

fn lstat(path: [*:0]const u8) u64 {
    return statAt(CWD, path, abi.AT_SYMLINK_NOFOLLOW);
}

var cwd_buf: [512]u8 = undefined;

fn getcwd() []const u8 {
    const n = lib.syscall(Sys.getcwd, @intFromPtr(&cwd_buf), cwd_buf.len, 0);
    return if (lib.isError(n)) "" else cwd_buf[0 .. n - 1];
}

var link_buf: [512]u8 = undefined;

fn readlink(path: [*:0]const u8) []const u8 {
    const n = lib.syscall(Sys.readlink, @intFromPtr(path), @intFromPtr(&link_buf), link_buf.len);
    return if (lib.isError(n)) "" else link_buf[0..n];
}

/// The path `/proc/self/fd/<fd>` says the open file has.
fn fdPath(fd: u64) []const u8 {
    var buf: [40:0]u8 = undefined;
    return readlink((std.fmt.bufPrintSentinel(&buf, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable).ptr);
}

/// The inode number of the open file `fd`; 0 if it cannot be asked.
fn fdIno(fd: u64) u64 {
    return if (lib.syscall(Sys.fstat, fd, @intFromPtr(&st), 0) == 0) st.ino else 0;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// What this program made, removed: each step as far as it goes.
fn cleanUp() void {
    _ = chdir("/");
    var buf: [64]u8 = undefined;
    for (0..42) |i| {
        _ = lib.syscall(Sys.unlink, @intFromPtr(at(5, std.fmt.bufPrint(&buf, "/c{d}", .{i}) catch unreachable)), 0, 0);
    }
    for ([_][]const u8{ "/d/f", "/d/g", "/f2", "/new", "/l", "/abs", "/lf", "/loop", "/dots" }) |name| {
        _ = lib.syscall(Sys.unlink, @intFromPtr(at(5, name)), 0, 0);
    }
    for ([_][]const u8{ "/d/x", "/d/e", "/d", "" }) |name| {
        _ = lib.syscall(Sys.rmdir, @intFromPtr(at(5, name)), 0, 0);
    }
}

pub fn main() noreturn {
    main_pid = lib.syscall(Sys.getpid, 0, 0, 0);
    const args = lib.argv();
    const where: []const u8 = if (args.len > 1) std.mem.span(args[1]) else "/tmp";
    base = std.fmt.bufPrint(&base_buf, "{s}/paths{d}", .{ where, main_pid }) catch unreachable;

    expect(mkdir(at(0, "")) == 0, 1);
    expect(mkdir(at(0, "/d")) == 0, 2);
    expect(mkdir(at(0, "/d/e")) == 0, 3);
    for ([_][]const u8{ "/d/f", "/f2" }) |name| {
        const fd = openAt(CWD, at(0, name), O.WRONLY | O.CREAT);
        expect(!lib.isError(fd), 4);
        _ = lib.syscall(Sys.write, fd, @intFromPtr(name.ptr), name.len);
        _ = lib.close(fd);
    }
    expect(symlink("d/e", at(0, "/l")) == 0, 5);
    expect(symlink(at(1, "/d/e"), at(0, "/abs")) == 0, 6);
    expect(symlink("d/f", at(0, "/lf")) == 0, 7);
    expect(symlink("loop", at(0, "/loop")) == 0, 8);
    expect(symlink("./d/.//e/../e", at(0, "/dots")) == 0, 9);

    const base_ino = ino(at(0, ""));
    const d_ino = ino(at(0, "/d"));
    const e_ino = ino(at(0, "/d/e"));
    const f_ino = ino(at(0, "/d/f"));
    expect(base_ino != 0 and d_ino != 0 and e_ino != 0 and f_ino != 0, 10);
    expect(d_ino != e_ino and d_ino != base_ino, 11);

    // `.` and empty names; `..`.
    expect(ino(at(0, "//d/./f")) == f_ino, 20);
    expect(ino(at(0, "/d/e/../f")) == f_ino, 21);
    expect(ino(at(0, "/d/e/../../d/e/./..")) == d_ino, 22);
    expect(ino(at(0, "/d/e/")) == e_ino, 23);
    // After a link, the directory above what the link leads to.
    expect(ino(at(0, "/l/..")) == d_ino, 24);
    expect(ino(at(0, "/abs/..")) == d_ino, 25);
    expect(ino(at(0, "/l/../f")) == f_ino, 26);
    expect(ino(at(0, "/dots/../f")) == f_ino, 27);
    expect(ino(at(0, "/l/../../f2")) != 0, 28);
    // A link's target from the directory the link is in.
    expect(ino(at(0, "/d/../lf")) == f_ino, 29);
    // The link itself; with `/.` or a slash after it, where it leads.
    expect(lstat(at(0, "/l")) == 0 and st.mode & S.IFMT == S.IFLNK, 30);
    expect(lstat(at(0, "/l/.")) == 0 and st.mode & S.IFMT == S.IFDIR and st.ino == e_ino, 31);
    expect(lstat(at(0, "/l/")) == 0 and st.mode & S.IFMT == S.IFDIR and st.ino == e_ino, 32);
    expect(lstat(at(0, "/abs/./.")) == 0 and st.ino == e_ino, 33);
    expect(lstat(at(0, "/l/..")) == 0 and st.ino == d_ino, 34);
    expect(eql(readlink(at(0, "/l")), "d/e"), 35);
    expect(readlink(at(0, "/l/.")).len == 0, 36); // `EINVAL`: a directory

    // `.` and `..` are of a directory.
    expect(stat(at(0, "/d/f/.")) == lib.err(.NOTDIR), 40);
    expect(stat(at(0, "/d/f/..")) == lib.err(.NOTDIR), 41);
    expect(stat(at(0, "/lf/..")) == lib.err(.NOTDIR), 42);
    expect(stat(at(0, "/d/none/.")) == lib.err(.NOENT), 43);
    expect(stat(at(0, "/d/none/..")) == lib.err(.NOENT), 44);
    expect(stat(at(0, "/d/none/../f")) == lib.err(.NOENT), 45);
    expect(stat(at(0, "/d/f/")) == lib.err(.NOTDIR), 46);
    expect(stat("") == lib.err(.NOENT), 47);
    // Nothing is made through a name that is not there.
    expect(openAt(CWD, at(0, "/none/../new"), O.WRONLY | O.CREAT) == lib.err(.NOENT), 48);
    expect(ino(at(0, "/new")) == 0, 49);
    expect(mkdir(at(0, "/d/x/.")) == lib.err(.NOENT), 50);
    expect(ino(at(0, "/d/x")) == 0, 51);
    expect(lib.syscall(Sys.rename, @intFromPtr(at(0, "/d/none/../f")), @intFromPtr(at(1, "/d/g")), 0) == lib.err(.NOENT), 52);
    // A name changed by a path that is not plain.
    expect(lib.syscall(Sys.rename, @intFromPtr(at(0, "/d/./f")), @intFromPtr(at(1, "/l/../g")), 0) == 0, 53);
    expect(ino(at(0, "/d/g")) == f_ino and ino(at(0, "/d/f")) == 0, 54);
    expect(lib.syscall(Sys.rename, @intFromPtr(at(0, "/abs/..//g")), @intFromPtr(at(1, "/d/e/../f")), 0) == 0, 55);
    expect(ino(at(0, "/d/f")) == f_ino and ino(at(0, "/d/g")) == 0, 56);

    // The root's `..`, and `..` across a mount point.
    const root_ino = ino("/");
    expect(root_ino != 0 and ino("/..") == root_ino and ino("/../..") == root_ino, 60);
    expect(ino("/proc/..") == root_ino and ino("/proc/self/../..") == root_ino, 61);
    expect(ino("/proc/../tmp") == ino("/tmp") and ino("/tmp") != 0, 62);
    expect(ino("/../proc/./self/..") == ino("/proc"), 63);

    // Forty links are followed, forty-one are not.
    var buf: [64]u8 = undefined;
    var target_buf: [64:0]u8 = undefined;
    for (0..42) |i| {
        const target: [*:0]const u8 = if (i == 0) "d" else (std.fmt.bufPrintSentinel(&target_buf, "c{d}", .{i - 1}, 0) catch unreachable).ptr;
        expect(symlink(target, at(0, std.fmt.bufPrint(&buf, "/c{d}", .{i}) catch unreachable)) == 0, 70);
    }
    expect(ino(at(0, "/c39")) == d_ino, 71);
    expect(ino(at(0, "/c39/e/../f")) == f_ino, 72);
    expect(stat(at(0, "/c40")) == lib.err(.LOOP), 73);
    expect(stat(at(0, "/c41/f")) == lib.err(.LOOP), 74);
    expect(lstat(at(0, "/c41")) == 0 and st.mode & S.IFMT == S.IFLNK, 75);
    expect(stat(at(0, "/loop")) == lib.err(.LOOP), 76);
    expect(stat(at(0, "/loop/..")) == lib.err(.LOOP), 77);

    // Names and paths too long.
    var long: [4200:0]u8 = undefined;
    var len = (std.fmt.bufPrint(&long, "{s}/d/", .{base}) catch unreachable).len;
    @memset(long[len..][0..256], 'n');
    long[len + 255] = 0;
    expect(stat(&long) == lib.err(.NOENT), 80);
    long[len + 255] = 'n';
    long[len + 256] = 0;
    expect(stat(&long) == lib.err(.NAMETOOLONG), 81);
    // (In a directory that is not there, nothing is; below a file, no
    // directory.)
    len = (std.fmt.bufPrint(&long, "{s}/none/", .{base}) catch unreachable).len;
    @memset(long[len..][0..256], 'n');
    long[len + 256] = 0;
    expect(stat(&long) == lib.err(.NOENT), 82);
    len = (std.fmt.bufPrint(&long, "{s}/d/f/", .{base}) catch unreachable).len;
    @memset(long[len..][0..256], 'n');
    long[len + 256] = 0;
    expect(stat(&long) == lib.err(.NOTDIR), 83);
    // A path of 4095 bytes is walked, whatever it comes to; one of 4096
    // is too long.
    const tail = text(0, "/d/f");
    for ([_]usize{ 4095, 4096 }) |whole| {
        const fill = whole - tail.len;
        var i: usize = 0;
        while (i + 2 <= fill) : (i += 2) @memcpy(long[i..][0..2], "/.");
        if (i < fill) {
            long[i] = '/';
            i += 1;
        }
        @memcpy(long[i..][0..tail.len], tail);
        long[whole] = 0;
        if (whole == 4095) {
            expect(stat(&long) == 0 and st.ino == f_ino, 84);
        } else expect(stat(&long) == lib.err(.NAMETOOLONG), 85);
    }

    // A path is told plain, whatever it was named by.
    expect(chdir(at(0, "/./d//e/..")) == 0, 90);
    expect(eql(getcwd(), text(0, "/d")), 91);
    expect(eql(readlink("/proc/self/cwd"), text(0, "/d")), 92);
    expect(chdir("../l") == 0, 93);
    expect(eql(getcwd(), text(0, "/d/e")), 94);
    expect(eql(readlink("/proc/self/cwd"), text(0, "/d/e")), 95);
    // From the working directory.
    expect(ino("../f") == f_ino and ino("./../../d/f") == f_ino, 96);
    expect(ino("..") == d_ino and ino(".") == e_ino and ino("./") == e_ino, 97);
    expect(ino("../../l/..") == d_ino and ino("../../lf") == f_ino, 98);
    expect(ino("../e/../../d/./e") == e_ino, 99);
    expect(stat("../f/..") == lib.err(.NOTDIR) and stat("none/..") == lib.err(.NOENT), 100);
    expect(chdir("..") == 0 and eql(getcwd(), text(0, "/d")), 101);
    expect(chdir(".//.") == 0 and eql(getcwd(), text(0, "/d")), 102);
    // An open file is the one named (its path is not told: a file opened
    // by a path says `anon_inode:[file]` there), and a directory's
    // descriptor says the path plain.
    var fd = openAt(CWD, at(0, "//d/./e/../f"), O.RDONLY);
    expect(!lib.isError(fd), 103);
    expect(fdIno(fd) == f_ino, 104);
    _ = lib.close(fd);
    fd = openAt(CWD, at(0, "/l/../f"), O.RDONLY);
    expect(!lib.isError(fd) and fdIno(fd) == f_ino, 105);
    _ = lib.close(fd);
    fd = openAt(CWD, "e/../../lf", O.RDONLY);
    expect(!lib.isError(fd) and fdIno(fd) == f_ino, 106);
    _ = lib.close(fd);
    const dir = openAt(CWD, at(0, "/abs/./"), O.RDONLY | O.DIRECTORY);
    expect(!lib.isError(dir) and eql(fdPath(dir), text(0, "/d/e")), 107);
    expect(statAt(dir, "../f", 0) == 0 and st.ino == f_ino, 108);
    expect(statAt(dir, "..//../l/./..", 0) == 0 and st.ino == d_ino, 109);
    expect(statAt(dir, ".", 0) == 0 and st.ino == e_ino, 110);
    fd = openAt(dir, "./../e/../f", O.RDONLY);
    expect(!lib.isError(fd) and fdIno(fd) == f_ino, 111);
    _ = lib.close(fd);
    // (A file open for writing keeps its path.)
    fd = openAt(CWD, at(0, "//d/./e/..//f"), O.WRONLY);
    expect(!lib.isError(fd) and eql(fdPath(fd), text(0, "/d/f")), 113);
    _ = lib.close(fd);
    fd = openAt(CWD, at(0, "/l/../../lf"), O.WRONLY);
    expect(!lib.isError(fd) and eql(fdPath(fd), text(0, "/d/f")), 114);
    _ = lib.close(fd);
    _ = lib.close(dir);
    expect(chdir("/") == 0, 112);

    // A view is not left by `..`, nor by a link: a child that sees `d`
    // alone finds what is in it, by any path that stays in it.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child), 120);
    if (child == 0) {
        const seen = [_][*:0]const u8{at(0, "/d")};
        if (lib.syscall(Sys.myos_view, @intFromPtr(&seen), seen.len, 0) != 0) lib.exit(1);
        if (ino(at(1, "/d/e/../f")) != f_ino) lib.exit(2);
        if (ino(at(1, "/d/./e/..")) != d_ino) lib.exit(3);
        // The directories on the way to it are named, and nothing else
        // in them.
        if (ino(at(1, "/d/..")) != base_ino) lib.exit(4);
        if (stat(at(1, "/d/../f2")) != lib.err(.NOENT)) lib.exit(5);
        if (stat(at(1, "/d/e/../../f2")) != lib.err(.NOENT)) lib.exit(6);
        if (stat(at(1, "/l/../f")) != lib.err(.NOENT)) lib.exit(7);
        if (chdir(at(1, "/d/e")) != 0) lib.exit(8);
        if (ino("../f") != f_ino) lib.exit(9);
        if (stat("../../f2") != lib.err(.NOENT)) lib.exit(10);
        lib.exit(0);
    }
    var status: u32 = 0;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    if (status != 0) lib.print("paths: the child in a view failed its check {d}\n", .{status >> 8});
    expect(status == 0, 121);

    cleanUp();
    expect(ino(at(0, "")) == 0, 130);
    lib.exit(0);
}
