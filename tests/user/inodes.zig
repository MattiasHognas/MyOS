//! `/test/inodes`: what `stat` says of every name in the tree, as the
//! programs that tell files apart by it need (`tar`, `cp -a` and `du`
//! take two names with one device and inode number for one file; the
//! dynamic loader a library it has already; `find -xdev` and
//! `mountpoint` a mount point by its device):
//!
//! - the whole tree walked from `/` (links not followed), `/proc`, `/sys`
//!   and `/dev` with it: no two names of files with one name each, or of
//!   directories, have the same device and inode number;
//! - every entry `getdents64` lists has the inode number `lstat` gives
//!   (but a mount point, whose listed number is the directory under it,
//!   as on Linux), "." and ".." too;
//! - a mount point's device is not its parent's, and
//!   `/proc/self/mountinfo` says it;
//! - `fstat` of what is open says what `stat` of its path does;
//! - no inode number, of a name in the tree or of a file of none (a
//!   memory file, a pipe, a socket, an `eventfd`), is or looks like an
//!   address of the kernel's: each is below `MOST`, and a file's of `/tmp`
//!   or of the image is small (numbers given out in order, or a block of
//!   the archive), the same by `stat`, `fstat` and a listing, and one for
//!   both names of a file of `/tmp`.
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
const S = abi.S;

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

fn lstatOf(path: [*:0]const u8) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall(Sys.lstat, @intFromPtr(path), @intFromPtr(&st), 0) == 0) st else null;
}

fn statOf(path: [*:0]const u8) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0) == 0) st else null;
}

/// Above every inode number: a lower layer's of the tree has the layer in
/// its top byte (`overlay.inoIn`, at most 4 layers), every other is below
/// 2^56. The kernel's addresses start at 0xffff_8000_0000_0000, far above.
const MOST: u64 = 1 << 60;

/// Smaller than this: a number given out in order, or a block of the
/// image's archive (`tar.inoOf`), not an address.
const SMALL: u64 = 1 << 32;

fn fstatOf(fd: u64) abi.Stat {
    var st: abi.Stat = undefined;
    expect(lib.syscall(Sys.fstat, fd, @intFromPtr(&st), 0) == 0, 70);
    return st;
}

/// The inode number a listing of `dir` gives `name`, or null.
fn listedIno(dir: [*:0]const u8, name: []const u8) ?u64 {
    const fd = lib.syscall(Sys.open, @intFromPtr(dir), abi.O.DIRECTORY, 0);
    if (lib.isError(fd)) return null;
    defer _ = lib.close(fd);
    var dents: [1024]u8 align(8) = undefined;
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), dents.len);
        if (lib.isError(n) or n == 0) return null;
        var at: usize = 0;
        while (at < n) {
            const ino = std.mem.readInt(u64, dents[at..][0..8], .little);
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            if (std.mem.eql(u8, std.mem.sliceTo(dents[at + 19 .. at + reclen], 0), name)) return ino;
            at += reclen;
        }
    }
}

/// A file or directory seen: its device and inode number.
const Seen = struct { dev: u64, ino: u64 };

/// Every one seen (more than the test's tree has).
var seen: [16384]Seen = undefined;
var seen_count: usize = 0;

/// The deepest the walk goes (the test's tree is far less deep).
const MAX_DEPTH = 24;

var path_buf: [4096]u8 = undefined;

/// The directory at `path_buf[0..len]` and everything below it: each
/// entry against `lstat` of it, and each directory walked in turn.
fn walk(len: usize, depth: usize) void {
    expect(depth < MAX_DEPTH, 1);
    path_buf[len] = 0;
    const dir: [*:0]const u8 = @ptrCast(&path_buf);
    const fd = lib.syscall(Sys.open, @intFromPtr(dir), abi.O.DIRECTORY, 0);
    // (A process of `/proc` that ended meanwhile.)
    if (lib.isError(fd)) return;
    defer _ = lib.close(fd);
    const dir_st = lstatOf(dir) orelse return;
    var dents: [1024]u8 align(8) = undefined;
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), dents.len);
        expect(!lib.isError(n), 2);
        if (n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const ino = std.mem.readInt(u64, dents[at..][0..8], .little);
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(dents[at + 19 .. at + reclen], 0);
            at += reclen;
            expect(ino != 0, 3);
            expect(ino < MOST, 10);
            if (std.mem.eql(u8, name, ".")) {
                expect(ino == dir_st.ino, 4);
                continue;
            }
            if (std.mem.eql(u8, name, "..")) {
                // `/..` is `/`; the parent's path is the directory's with
                // its last name cut.
                const parent = parentOf(len);
                const kept = path_buf[parent];
                path_buf[parent] = 0;
                const up = lstatOf(@ptrCast(&path_buf)) orelse lib.exit(5);
                path_buf[parent] = kept;
                expect(ino == up.ino, 6);
                continue;
            }
            const child = join(len, name);
            const st = lstatOf(@ptrCast(&path_buf)) orelse {
                path_buf[len] = 0;
                continue; // gone meanwhile (a process's)
            };
            const kind = st.mode & S.IFMT;
            expect(st.ino != 0 and st.ino < MOST, 11);
            const mount_point = kind == S.IFDIR and st.dev != dir_st.dev;
            if (!mount_point) expect(ino == st.ino, 7);
            // A file with several names is one file under each.
            if (kind == S.IFDIR or st.nlink <= 1) {
                expect(seen_count < seen.len, 8);
                seen[seen_count] = .{ .dev = st.dev, .ino = st.ino };
                seen_count += 1;
            }
            if (kind == S.IFDIR) walk(child, depth + 1);
            path_buf[len] = 0;
        }
    }
}

/// Where the path of the directory `path_buf[0..len]` ends at its parent.
fn parentOf(len: usize) usize {
    const cut = std.mem.lastIndexOfScalar(u8, path_buf[0..len], '/') orelse 0;
    return if (cut == 0) 1 else cut;
}

/// `name` put after the directory `path_buf[0..len]`; the new length.
fn join(len: usize, name: []const u8) usize {
    var at = len;
    if (len != 1) {
        path_buf[at] = '/';
        at += 1;
    }
    expect(at + name.len < path_buf.len, 9);
    @memcpy(path_buf[at..][0..name.len], name);
    at += name.len;
    path_buf[at] = 0;
    return at;
}

fn lessThan(_: void, a: Seen, b: Seen) bool {
    return a.dev < b.dev or (a.dev == b.dev and a.ino < b.ino);
}

var text: [8192]u8 = undefined;

fn slurp(path: [*:0]const u8) []const u8 {
    const fd = lib.open(path);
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

/// The device `/proc/self/mountinfo` gives the mount at `path`, as `stat`
/// encodes it (major 0: the minor), or null.
fn mountinfoDev(path: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, slurp("/proc/self/mountinfo"), '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next() orelse continue; // id
        _ = fields.next() orelse continue; // parent
        const numbers = fields.next() orelse continue;
        _ = fields.next() orelse continue; // root
        const at = fields.next() orelse continue;
        if (!std.mem.eql(u8, at, path)) continue;
        const colon = std.mem.indexOfScalar(u8, numbers, ':') orelse return null;
        const major = std.fmt.parseInt(u64, numbers[0..colon], 10) catch return null;
        const minor = std.fmt.parseInt(u64, numbers[colon + 1 ..], 10) catch return null;
        return major << 8 | minor;
    }
    return null;
}

pub fn main() noreturn {
    // The whole tree, and no two the same.
    path_buf[0] = '/';
    walk(1, 0);
    expect(seen_count > 50, 20);
    std.mem.sort(Seen, seen[0..seen_count], {}, lessThan);
    for (seen[1..seen_count], seen[0 .. seen_count - 1]) |a, b| expect(a.dev != b.dev or a.ino != b.ino, 21);

    // Mount points: a device of their own, the one `mountinfo` gives.
    const root = statOf("/") orelse lib.exit(30);
    const tmp = statOf("/tmp") orelse lib.exit(31);
    const proc = statOf("/proc") orelse lib.exit(32);
    const dev = statOf("/dev") orelse lib.exit(33);
    const pts = statOf("/dev/pts") orelse lib.exit(34);
    expect(tmp.dev != root.dev and proc.dev != root.dev and dev.dev != root.dev and pts.dev != dev.dev, 35);
    expect(mountinfoDev("/") == root.dev, 36);
    expect(mountinfoDev("/tmp") == tmp.dev, 37);
    expect(mountinfoDev("/proc") == proc.dev, 38);
    expect(mountinfoDev("/dev/pts") == pts.dev, 39);
    // Within one filesystem, one device.
    const etc = statOf("/test") orelse lib.exit(40);
    expect(etc.dev == root.dev, 41);
    expect((statOf("/proc/self/maps") orelse lib.exit(42)).dev == proc.dev, 43);
    expect((statOf("/dev/null") orelse lib.exit(44)).dev == dev.dev, 45);
    const mounts = slurp("/proc/mounts");
    expect(std.mem.indexOf(u8, mounts, " / ") != null and std.mem.indexOf(u8, mounts, " /tmp tmpfs rw") != null, 46);

    // `fstat` of what is open, as `stat` of its path.
    inline for (.{ "/test/inodes", "/dev/null", "/tmp", "/", "/proc/self/status" }, 50..) |p, check| {
        const by_path = statOf(p) orelse lib.exit(check);
        const fd = lib.open(p);
        expect(!lib.isError(fd), check);
        var st: abi.Stat = undefined;
        expect(lib.syscall(Sys.fstat, fd, @intFromPtr(&st), 0) == 0, check);
        expect(st.dev == by_path.dev and st.ino == by_path.ino, check);
        _ = lib.close(fd);
    }
    // A file of the image: small (but the layer, under a state laid over
    // it: `overlay.inoIn`), and the listing's number.
    const image_file = statOf("/test/inodes") orelse lib.exit(56);
    expect(image_file.ino != 0 and image_file.ino % (1 << 56) < SMALL, 57);
    expect(listedIno("/test", "inodes") == image_file.ino, 58);
    // A file made in `/tmp` and a second name for it: one file.
    const made = lib.syscall(Sys.open, @intFromPtr("/tmp/inodes-a"), abi.O.CREAT | abi.O.WRONLY | abi.O.TRUNC, 0o644);
    expect(!lib.isError(made), 60);
    _ = lib.close(made);
    expect(lib.syscall(Sys.link, @intFromPtr("/tmp/inodes-a"), @intFromPtr("/tmp/inodes-b"), 0) == 0, 61);
    const a = statOf("/tmp/inodes-a") orelse lib.exit(62);
    const b = statOf("/tmp/inodes-b") orelse lib.exit(63);
    expect(a.dev == b.dev and a.ino == b.ino and a.nlink == 2, 64);
    const other = statOf("/proc/self/stat") orelse lib.exit(65);
    expect(other.dev != a.dev or other.ino != a.ino, 66);
    // Numbered in order, not by where the file is in memory: small; the
    // same by `fstat` and a listing (both names).
    expect(a.ino != 0 and a.ino < SMALL, 67);
    expect(listedIno("/tmp", "inodes-a") == a.ino and listedIno("/tmp", "inodes-b") == a.ino, 68);
    const opened = lib.open("/tmp/inodes-b");
    expect(!lib.isError(opened), 69);
    const by_fd = fstatOf(opened);
    expect(by_fd.dev == a.dev and by_fd.ino == a.ino, 71);
    _ = lib.close(opened);
    _ = lib.syscall(Sys.unlink, @intFromPtr("/tmp/inodes-a"), 0, 0);
    _ = lib.syscall(Sys.unlink, @intFromPtr("/tmp/inodes-b"), 0, 0);
    // A file made after it has a number of its own.
    const later = lib.syscall(Sys.open, @intFromPtr("/tmp/inodes-c"), abi.O.CREAT | abi.O.WRONLY | abi.O.TRUNC, 0o644);
    expect(!lib.isError(later), 72);
    const c = fstatOf(later);
    expect(c.ino != a.ino and c.ino != 0 and c.ino < SMALL, 73);
    _ = lib.close(later);
    _ = lib.syscall(Sys.unlink, @intFromPtr("/tmp/inodes-c"), 0, 0);

    // Files of no name: two memory files, numbered each, small, kept.
    const m1 = lib.syscall(Sys.memfd_create, @intFromPtr("inodes"), 0, 0);
    const m2 = lib.syscall(Sys.memfd_create, @intFromPtr("inodes"), 0, 0);
    expect(!lib.isError(m1) and !lib.isError(m2), 80);
    const s1 = fstatOf(m1);
    const s2 = fstatOf(m2);
    expect(s1.ino != 0 and s1.ino < SMALL and s2.ino != 0 and s2.ino < SMALL, 81);
    expect(s1.dev != s2.dev or s1.ino != s2.ino, 82);
    expect(fstatOf(m1).ino == s1.ino, 83);
    _ = lib.close(m1);
    _ = lib.close(m2);
    // A pipe, a socket, an `eventfd`: no address either.
    var pfd: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&pfd), 0, 0) == 0, 84);
    for (pfd) |fd| {
        expect(fstatOf(@intCast(fd)).ino < MOST, 85);
        _ = lib.close(@intCast(fd));
    }
    const sock = lib.syscall(Sys.socket, abi.AF.UNIX, abi.SOCK.STREAM, 0);
    expect(!lib.isError(sock), 86);
    expect(fstatOf(sock).ino < MOST, 87);
    _ = lib.close(sock);
    const efd = lib.syscall(Sys.eventfd2, 0, 0, 0);
    expect(!lib.isError(efd), 88);
    expect(fstatOf(efd).ino < MOST, 89);
    _ = lib.close(efd);
    lib.exit(0);
}
