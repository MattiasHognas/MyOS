//! `/test/dirobj`: an open directory and a working directory are the
//! directory itself, not the path it was opened by; and the links of
//! `/proc` that lead to an object open the object.
//!
//! A descriptor of a directory and a working directory there follow a
//! `rename` of the directory and of the one above it (`openat`,
//! `newfstatat`, `getdents64`, `fchdir`, `getcwd`, `fstat`,
//! `/proc/self/fd/<n>`, `/proc/self/cwd`), in a child made by `fork`
//! before the rename too; `..` from them is the directory they are in
//! now. Processes that look names up from them and open them, on other
//! CPUs, while the directory above is renamed back and forth, miss
//! nothing, and what they open is the directory, wherever it is after.
//! A removed working directory says `ENOENT` (`getcwd`, a name in
//! it, its listing), is shown with " (deleted)", and is left by `..`;
//! `stat(".")`, `fstat` and `openat(fd, ".")` are the directory itself,
//! with no link left; a directory made at its old path is another. A
//! filesystem with a directory of it open, or worked in, is not
//! unmounted (`EBUSY`). `/proc/self/fd/<n>` opens
//! the open file: a pipe (either end), a file removed since, a file
//! opened for reading, a directory, with no more than the descriptor's
//! rights; `/dev/fd/<n>` is the same; `/proc/self/cwd` is the working
//! directory and `/proc/self/root` the root.
//!
//! With three arguments, the second is a directory only a read-only
//! layer of an overlay has and the third a file in it: held while it is
//! copied to the writable layer, it is the same directory (`layered`).
//!
//! With `held` and a directory, names given from held directories at
//! three depths are checked against their whole paths (`heldObjects`).
//!
//! With an argument, the directory to work in (default `/tmp`). Its names
//! are its process's, and are removed again, after a failed check too
//! (`fail`). Exits with 0, or with the number of the first failing check.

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

fn expect(ok: bool, check: u64) void {
    if (!ok) fail(check);
}

/// The process this program started as (`main`'s), the one that cleans up.
var main_pid: u64 = 0;

/// The racers running (`racer`), 0 for none: stopped by a failed check.
var racing: [RACERS]u64 = @splat(0);

/// A failed check: said, and the process exits with its number. In the
/// program's own process, what it made is taken away first (the racers
/// stopped, the filesystem mounted under its directory unmounted, the
/// directory removed with all in it), so that a run that fails leaves
/// nothing behind for what runs after it.
fn fail(check: u64) noreturn {
    lib.print("dirobj: check {d} failed\n", .{check});
    if (main_pid != 0 and lib.syscall(Sys.getpid, 0, 0, 0) == main_pid) cleanUp();
    lib.exit(check);
}

/// What `fail` takes away; each step as far as it goes.
fn cleanUp() void {
    for (&racing) |*r| if (r.* != 0) {
        _ = lib.syscall(Sys.kill, r.*, 9, 0); // SIGKILL
        _ = waitFor(r.*);
        r.* = 0;
    };
    _ = chdir("/");
    _ = umount(at(7, "/mp"));
    removeTree(CWD, at(7, ""), 0);
}

/// `name` from `dirfd` removed, and all in it if it is a directory,
/// `depth` directories below the program's own.
fn removeTree(dirfd: u64, name: [*:0]const u8, depth: usize) void {
    if (lib.syscall(Sys.unlinkat, dirfd, @intFromPtr(name), 0) == 0 or depth > 8) return;
    const fd = openAt(dirfd, name, O.RDONLY | O.DIRECTORY);
    if (lib.isError(fd)) return;
    defer _ = lib.close(fd);
    var buf: [1024]u8 align(8) = undefined;
    // Listed again from the start after each batch: what was listed is
    // gone by then (a few times at most: what cannot be removed stays).
    for (0..16) |_| {
        _ = lib.syscall(Sys.lseek, fd, 0, 0);
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&buf), buf.len);
        if (lib.isError(n) or n == 0) break;
        var removed = false;
        var pos: usize = 0;
        while (pos < n) {
            const reclen = std.mem.readInt(u16, buf[pos + 16 ..][0..2], .little);
            const entry: [*:0]const u8 = @ptrCast(buf[pos + 19 ..].ptr);
            const entry_name = std.mem.span(entry);
            if (!std.mem.eql(u8, entry_name, ".") and !std.mem.eql(u8, entry_name, "..")) {
                removeTree(fd, entry, depth + 1);
                removed = true;
            }
            pos += reclen;
        }
        if (!removed) break;
    }
    _ = lib.syscall(Sys.unlinkat, dirfd, @intFromPtr(name), abi.AT_REMOVEDIR);
}

var names: [8][200:0]u8 = undefined;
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

fn rmdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.rmdir, @intFromPtr(path), 0, 0);
}

fn unlink(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0);
}

fn rename(old: [*:0]const u8, new: [*:0]const u8) u64 {
    return lib.syscall(Sys.rename, @intFromPtr(old), @intFromPtr(new), 0);
}

fn chdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.chdir, @intFromPtr(path), 0, 0);
}

fn openDir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.open, @intFromPtr(path), O.RDONLY | O.DIRECTORY, 0);
}

fn openAt(dirfd: u64, path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall6(Sys.openat, dirfd, @intFromPtr(path), flags, 0o644, 0, 0);
}

fn statAt(dirfd: u64, path: [*:0]const u8, flags: u64) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall6(Sys.newfstatat, dirfd, @intFromPtr(path), @intFromPtr(&st), flags, 0, 0) == 0) st else null;
}

fn stat(path: [*:0]const u8) ?abi.Stat {
    return statAt(CWD, path, 0);
}

fn statErr(path: [*:0]const u8) u64 {
    var st: abi.Stat = undefined;
    return lib.syscall6(Sys.newfstatat, CWD, @intFromPtr(path), @intFromPtr(&st), 0, 0, 0);
}

fn fstat(fd: u64) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall(Sys.fstat, fd, @intFromPtr(&st), 0) == 0) st else null;
}

var cwd_buf: [512]u8 = undefined;

/// `getcwd`: the path, or "" with the error in `cwd_err`.
var cwd_err: u64 = 0;
fn getcwd() []const u8 {
    const n = lib.syscall(Sys.getcwd, @intFromPtr(&cwd_buf), cwd_buf.len, 0);
    if (lib.isError(n)) {
        cwd_err = n;
        return "";
    }
    return cwd_buf[0 .. n - 1];
}

var link_buf: [512]u8 = undefined;

fn readlink(path: [*:0]const u8) []const u8 {
    const n = lib.syscall(Sys.readlink, @intFromPtr(path), @intFromPtr(&link_buf), link_buf.len);
    return if (lib.isError(n)) "" else link_buf[0..n];
}

var data_buf: [64]u8 = undefined;

/// What a read of `fd` gives, from where it stands.
fn readSome(fd: u64) []const u8 {
    const n = lib.read(fd, &data_buf);
    return if (lib.isError(n)) "<error>" else data_buf[0..n];
}

/// The contents of the file `path` names from `dirfd`; "<none>" if it
/// cannot be opened.
fn contents(dirfd: u64, path: [*:0]const u8) []const u8 {
    const fd = openAt(dirfd, path, O.RDONLY);
    if (lib.isError(fd)) return "<none>";
    defer _ = lib.close(fd);
    return readSome(fd);
}

fn writeFile(path: [*:0]const u8, data: []const u8) void {
    const fd = openAt(CWD, path, O.WRONLY | O.CREAT | O.TRUNC);
    expect(!lib.isError(fd), 1);
    expect(lib.syscall(Sys.write, fd, @intFromPtr(data.ptr), data.len) == data.len, 1);
    _ = lib.close(fd);
}

var dents: [2048]u8 align(8) = undefined;
var list_buf: [1024]u8 = undefined;

/// The names the directory `fd` lists from its start, without "." and
/// "..", sorted, with a space after each; "<E>" and the error for one
/// that cannot be listed.
var list_err: u64 = 0;
fn listing(fd: u64) []const u8 {
    _ = lib.syscall(Sys.lseek, fd, 0, 0);
    var found: [16][]const u8 = undefined;
    var count: usize = 0;
    var len: usize = 0;
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), dents.len);
        if (lib.isError(n)) {
            list_err = n;
            return "<E>";
        }
        if (n == 0) break;
        var pos: usize = 0;
        while (pos < n) {
            const reclen = std.mem.readInt(u16, dents[pos + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(dents[pos + 19 .. pos + reclen], 0);
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..") and count < found.len) {
                // (Kept apart from `dents`, which the next call fills again.)
                @memcpy(list_buf[512 + len ..][0..name.len], name);
                found[count] = list_buf[512 + len ..][0..name.len];
                len += name.len;
                count += 1;
            }
            pos += reclen;
        }
    }
    std.mem.sort([]const u8, found[0..count], {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var out: usize = 0;
    for (found[0..count]) |name| {
        @memcpy(list_buf[out..][0..name.len], name);
        list_buf[out + name.len] = ' ';
        out += name.len + 1;
    }
    return list_buf[0..out];
}

var fd_paths: [4][48:0]u8 = undefined;

/// The inode numbers `getdents64` of the directory `fd` gives for "."
/// and "..", read from its start; null if either is not listed.
fn dotNumbers(fd: u64) ?[2]u64 {
    _ = lib.syscall(Sys.lseek, fd, 0, 0);
    var found: [2]?u64 = .{ null, null };
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), dents.len);
        if (lib.isError(n)) return null;
        if (n == 0) break;
        var pos: usize = 0;
        while (pos < n) {
            const reclen = std.mem.readInt(u16, dents[pos + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(dents[pos + 19 .. pos + reclen], 0);
            const ino = std.mem.readInt(u64, dents[pos..][0..8], .little);
            if (std.mem.eql(u8, name, ".")) found[0] = ino;
            if (std.mem.eql(u8, name, "..")) found[1] = ino;
            pos += reclen;
        }
    }
    return .{ found[0] orelse return null, found[1] orelse return null };
}

/// `/proc/self/fd/<fd><rest>` (or under `/dev/fd`).
fn fdPath(slot: usize, comptime dir: []const u8, fd: u64, rest: []const u8) [*:0]const u8 {
    return (std.fmt.bufPrintSentinel(&fd_paths[slot], dir ++ "/{d}{s}", .{ fd, rest }, 0) catch unreachable).ptr;
}

fn mount(source: [*:0]const u8, target: [*:0]const u8, kind: [*:0]const u8) u64 {
    return lib.syscall6(Sys.mount, @intFromPtr(source), @intFromPtr(target), @intFromPtr(kind), 0, 0, 0);
}

fn umount(target: [*:0]const u8) u64 {
    return lib.syscall(Sys.umount2, @intFromPtr(target), 0, 0);
}

const RACERS = 3;
/// Renames enough that an open from the working directory is turned
/// back by a move four times in a row now and then, and made the last
/// time with the moves held off (with 200, that last try was seldom
/// reached), or as many as fit in `RACE_MS` where the machine is slow
/// (an emulator with one CPU does far fewer in that time).
const RACE_ROUNDS = 20000;
const RACE_MS = 3000;

fn nowMs() u64 {
    var ts: abi.TimeSpec = undefined;
    _ = lib.syscall(Sys.clock_gettime, abi.CLOCK.MONOTONIC, @intFromPtr(&ts), 0);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

/// A process whose working directory, and the directory `dfd`, is
/// `<base>/b/e`, while `<base>/b` is renamed to `<base>/b-longer-name`
/// and back, until `<base>/stop` is there: every name looked up from the
/// two is found, every time; a directory opened by a path from the root
/// may not be there right now, but one that was opened is that
/// directory. When the renames are over, what it holds says where the
/// directory is. Exits with 0, or with what failed.
fn racer(dfd: u64, ready: u64) noreturn {
    _ = lib.syscall(Sys.write, ready, @intFromPtr("r"), 1);
    var kept: ?u64 = null;
    var kept_abs: ?u64 = null;
    var round: usize = 0;
    while (true) : (round += 1) {
        if (round % 16 == 0 and stat(at(3, "/stop")) != null) break;
        if (statAt(CWD, "f", 0) == null) lib.exit(1);
        if (statAt(dfd, "sub/inner", 0) == null) lib.exit(2);
        const file = openAt(CWD, "f", O.RDONLY);
        if (lib.isError(file)) lib.exit(3);
        _ = lib.close(file);
        const sub = openAt(dfd, "sub", O.RDONLY | O.DIRECTORY);
        if (lib.isError(sub)) lib.exit(4);
        if (statAt(sub, "inner", 0) == null) lib.exit(5);
        if (kept) |old| _ = lib.close(old);
        kept = sub;
        if (chdir("sub") != 0) lib.exit(6);
        if (statAt(CWD, "inner", 0) == null) lib.exit(7);
        if (chdir("..") != 0) lib.exit(8);
        const abs = openDir(at(3, if (round % 2 == 0) "/b/e/sub" else "/b-longer-name/e/sub"));
        if (!lib.isError(abs)) {
            if (statAt(abs, "inner", 0) == null) lib.exit(9);
            if (kept_abs) |old| _ = lib.close(old);
            kept_abs = abs;
        }
    }
    if (!std.mem.eql(u8, getcwd(), text(3, "/b/e"))) lib.exit(10);
    if (kept) |fd| if (!std.mem.eql(u8, readlink(fdPath(1, "/proc/self/fd", fd, "")), text(3, "/b/e/sub"))) lib.exit(11);
    if (kept_abs) |fd| if (!std.mem.eql(u8, readlink(fdPath(1, "/proc/self/fd", fd, "")), text(3, "/b/e/sub"))) lib.exit(12);
    if (!std.mem.eql(u8, contents(CWD, "f"), "data")) lib.exit(13);
    lib.exit(0);
}

fn waitFor(pid: u64) u64 {
    var status: i32 = 0;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return @intCast((status >> 8) & 0xff);
}

/// `dir` is a directory only a read-only layer of an overlay has, with
/// the file `name` in it: held by a descriptor and as the working
/// directory while something is made in it (which copies it to the
/// writable layer), it is the same directory before and after: the
/// names in it are found from both, the new one and the layer's, and
/// its number is what it was. A directory made in it and renamed there
/// is followed. What was made is removed again.
var whole: [8192]u8 align(8) = undefined;
var parts: [8192]u8 align(8) = undefined;

/// The records the directory `fd` lists from its start, `size` bytes a
/// call at most, one after another into `out`; their length.
fn records(fd: u64, size: usize, out: []u8) usize {
    expect(lib.syscall(Sys.lseek, fd, 0, 0) == 0, 160);
    var len: usize = 0;
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), size);
        expect(!lib.isError(n) and n <= size, 161);
        if (n == 0) return len;
        expect(len + n <= out.len, 161);
        @memcpy(out[len..][0..n], dents[0..n]);
        len += n;
    }
}

/// `getdents64` of the directory `fd` (a few entries, through an
/// overlay's layers) gives the same records, positions too, with a
/// buffer of room for one or two as with a large one (each call goes on
/// from the position the last record of the one before says); and with
/// a buffer too small for the first, `EINVAL`.
fn sameInBatches(fd: u64) void {
    const all = records(fd, dents.len, &whole);
    expect(all > 0, 162);
    for ([_]usize{ 280, 64 }) |size| {
        const got = records(fd, size, &parts);
        expect(got == all and std.mem.eql(u8, whole[0..all], parts[0..got]), 163);
    }
    expect(lib.syscall(Sys.lseek, fd, 0, 0) == 0, 166);
    expect(lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), 8) == lib.err(.INVAL), 166);
}

fn layered(dir: [*:0]const u8, name: [*:0]const u8) void {
    const fd = openDir(dir);
    expect(!lib.isError(fd), 140);
    expect(chdir(dir) == 0, 140);
    const before = fstat(fd) orelse fail(141);
    expect(statAt(fd, name, 0) != null and stat(name) != null, 142);
    expect(statAt(fd, "dirobj-new", 0) == null and stat("dirobj-new") == null, 143);
    const made = openAt(fd, "dirobj-new", O.WRONLY | O.CREAT);
    expect(!lib.isError(made), 144);
    expect(lib.syscall(Sys.write, made, @intFromPtr("new"), 3) == 3, 144);
    _ = lib.close(made);
    expect(std.mem.eql(u8, contents(fd, "dirobj-new"), "new") and std.mem.eql(u8, contents(CWD, "dirobj-new"), "new"), 145);
    expect(statAt(fd, name, 0) != null and stat(name) != null, 146);
    const after = fstat(fd) orelse fail(147);
    expect(after.ino == before.ino and after.dev == before.dev, 147);
    expect((stat(".") orelse fail(147)).ino == before.ino, 147);
    expect(std.mem.indexOf(u8, listing(fd), "dirobj-new ") != null, 148);
    expect(std.mem.indexOf(u8, listing(fd), std.mem.span(name)) != null, 148);
    // Its listing, over both layers now, the same record for record
    // however small the buffer; a buffer too small for one is refused.
    sameInBatches(fd);
    // A directory made in it, held, and renamed there.
    expect(mkdir("dirobj-sub") == 0, 149);
    const sub = openAt(fd, "dirobj-sub", O.RDONLY | O.DIRECTORY);
    expect(!lib.isError(sub), 149);
    expect(rename("dirobj-sub", "dirobj-moved") == 0, 150);
    const in_sub = openAt(sub, "f", O.WRONLY | O.CREAT);
    expect(!lib.isError(in_sub), 151);
    _ = lib.close(in_sub);
    expect(statAt(fd, "dirobj-moved/f", 0) != null and stat("dirobj-sub") == null and statAt(sub, "f", 0) != null, 152);
    expect(lib.syscall(Sys.unlinkat, sub, @intFromPtr("f"), 0) == 0 and statAt(sub, "f", 0) == null, 153);
    _ = lib.close(sub);
    expect(rmdir("dirobj-moved") == 0, 154);
    expect(lib.syscall(Sys.unlinkat, fd, @intFromPtr("dirobj-new"), 0) == 0, 155);
    expect(statAt(fd, "dirobj-new", 0) == null and stat("dirobj-new") == null and statAt(fd, name, 0) != null, 156);
    _ = lib.close(fd);
}

/// `dirobj locked <dir>`: from the working directory `dir`, a file opened
/// and one made by `openat`, whose tries the kernel test turns back but
/// the last, made with the moves of directories held off: the file
/// `dir/f` holds "data", and `g` is made there.
fn lockedTries(dir: [*:0]const u8) noreturn {
    expect(chdir(dir) == 0, 210);
    expect(std.mem.eql(u8, contents(CWD, "f"), "data"), 211);
    const fd = openAt(CWD, "g", O.WRONLY | O.CREAT | O.EXCL);
    expect(!lib.isError(fd), 212);
    _ = lib.close(fd);
    lib.exit(0);
}

/// `<base><dir><rest>`, in the name's slot `slot`.
fn below(slot: usize, dir: []const u8, rest: []const u8) [*:0]const u8 {
    return (std.fmt.bufPrintSentinel(&names[slot], "{s}{s}{s}", .{ base, dir, rest }, 0) catch unreachable).ptr;
}

/// Whether two answers of `stat` are of one thing as it is.
fn sameStat(a: abi.Stat, b: abi.Stat) bool {
    return a.ino == b.ino and a.dev == b.dev and a.mode == b.mode and a.size == b.size and a.nlink == b.nlink and
        a.uid == b.uid and a.gid == b.gid and a.mtime.sec == b.mtime.sec and a.mtime.nsec == b.mtime.nsec;
}

/// Names given from a directory's descriptor and from the working
/// directory, one, four and eight directories deep, say what the whole
/// path says, each time they are asked: a file and a directory (`stat`,
/// `open`, a listing, the path `/proc/self/fd/<n>` shows), a name that is
/// nothing's, a link, a path of two names, through `.` and `..`, through
/// a file. What changes is seen by the next call: a file removed and made
/// again, a directory renamed, a filesystem mounted on a directory below
/// and taken away again. (The kernel answers what it can of these from
/// the directory's object, with no path made: its test counts that.)
fn heldObjects() noreturn {
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    expect(mkdir(at(0, "")) == 0, 300);
    main_pid = pid;
    var way: [64]u8 = undefined;
    var len: usize = 0;
    for (1..9) |depth| {
        len += (std.fmt.bufPrint(way[len..], "/d{d}", .{depth}) catch unreachable).len;
        const dir = way[0..len];
        expect(mkdir(below(0, dir, "")) == 0, 301);
        if (depth != 1 and depth != 4 and depth != 8) continue;
        expect(mkdir(below(0, dir, "/s")) == 0, 302);
        writeFile(below(0, dir, "/s/x"), "");
        writeFile(below(0, dir, "/f"), "data");
        expect(lib.syscall(Sys.symlink, @intFromPtr("f"), @intFromPtr(below(0, dir, "/l")), 0) == 0, 303);
        const dfd = openDir(below(0, dir, ""));
        expect(!lib.isError(dfd), 304);
        // Asked many times over, the same each time. (Enough of them for
        // the kernel's test to count on: the kernel leaves a directory
        // alone for up to 64 calls after names it had to ask for.)
        const first_f = stat(below(0, dir, "/f")) orelse fail(306);
        const first_s = stat(below(0, dir, "/s")) orelse fail(306);
        for (0..200) |_| {
            expect(sameStat(statAt(dfd, "f", 0) orelse fail(307), first_f), 307);
            expect(sameStat(statAt(dfd, "s", 0) orelse fail(308), first_s), 308);
        }
        for (0..4) |round| {
            // The working directory on the last two rounds.
            const from = if (round < 2) dfd else CWD;
            if (round == 2) expect(chdir(below(0, dir, "")) == 0, 305);
            const f = statAt(from, "f", 0) orelse fail(310);
            expect(f.size == 4 and f.mode & S.IFMT == S.IFREG, 311);
            expect(sameStat(f, stat(below(0, dir, "/f")) orelse fail(312)), 312);
            const s = statAt(from, "s", 0) orelse fail(313);
            expect(s.mode & S.IFMT == S.IFDIR, 314);
            expect(sameStat(s, stat(below(0, dir, "/s")) orelse fail(315)), 315);
            expect(std.mem.eql(u8, contents(from, "f"), "data"), 316);
            const sfd = openAt(from, "s", O.RDONLY | O.DIRECTORY);
            expect(!lib.isError(sfd), 317);
            expect(std.mem.eql(u8, listing(sfd), "x "), 318);
            expect(std.mem.eql(u8, readlink(fdPath(0, "/proc/self/fd", sfd, "")), std.mem.span(below(1, dir, "/s"))), 319);
            expect(sameStat(fstat(sfd) orelse fail(320), s), 320);
            expect((statAt(sfd, "x", 0) orelse fail(321)).size == 0, 321);
            _ = lib.close(sfd);
            expect(statErrAt(from, "none") == lib.err(.NOENT), 322);
            expect(lib.isError(openAt(from, "none", O.RDONLY)), 323);
            expect((statAt(from, "l", 0) orelse fail(324)).ino == f.ino, 324);
            expect((statAt(from, "l", abi.AT_SYMLINK_NOFOLLOW) orelse fail(325)).mode & S.IFMT == S.IFLNK, 325);
            expect((statAt(from, "s/x", 0) orelse fail(326)).size == 0, 326);
            expect((statAt(from, "s/../f", 0) orelse fail(327)).ino == f.ino, 327);
            expect((statAt(from, "./f", 0) orelse fail(328)).ino == f.ino, 328);
            expect(statErrAt(from, "f/x") == lib.err(.NOTDIR), 329);
            expect(statErrAt(from, "f/") == lib.err(.NOTDIR), 330);
            expect((statAt(from, "s/", 0) orelse fail(331)).ino == s.ino, 331);
            expect(openAt(from, "f", O.RDONLY | O.DIRECTORY) == lib.err(.NOTDIR), 332);
            expect(openAt(from, "s", O.WRONLY) == lib.err(.ISDIR), 333);
        }
        // Removed, and made again: the next call says so.
        expect(unlink(below(0, dir, "/f")) == 0, 340);
        expect(statErrAt(dfd, "f") == lib.err(.NOENT) and statErr("f") == lib.err(.NOENT), 341);
        expect(std.mem.eql(u8, contents(dfd, "f"), "<none>"), 342);
        expect(statErrAt(dfd, "l") == lib.err(.NOENT), 343);
        writeFile(below(0, dir, "/f"), "more!");
        expect((statAt(dfd, "f", 0) orelse fail(344)).size == 5, 344);
        expect(std.mem.eql(u8, contents(CWD, "f"), "more!"), 345);
        // A directory renamed: by its new name, the same.
        const was = statAt(dfd, "s", 0) orelse fail(346);
        expect(rename(below(0, dir, "/s"), below(1, dir, "/t")) == 0, 347);
        expect(statErrAt(dfd, "s") == lib.err(.NOENT) and statErrAt(dfd, "s/x") == lib.err(.NOENT), 348);
        // (The same directory: numbered by its path where its
        // filesystem keeps no number for it.)
        const now = statAt(dfd, "t", 0) orelse fail(349);
        expect(sameStat(now, stat(below(0, dir, "/t")) orelse fail(349)) and now.mode == was.mode and now.dev == was.dev, 349);
        expect((statAt(CWD, "t/x", 0) orelse fail(350)).size == 0, 350);
        // A filesystem mounted on it: what is found there is the mount's,
        // and the directory's own again once it is taken away.
        expect(chdir("/") == 0, 351);
        if (depth == 1) {
            expect(rename(below(0, dir, "/t"), at(1, "/mp")) == 0, 352);
            const top = openDir(at(0, ""));
            expect(!lib.isError(top), 353);
            const under = stat(at(0, "/mp")) orelse fail(354);
            for (0..2) |_| expect(sameStat(statAt(top, "mp", 0) orelse fail(354), under), 354);
            for (0..2) |_| expect((statAt(top, "mp/x", 0) orelse fail(355)).size == 0, 355);
            expect(mount("devtmpfs", at(0, "/mp"), "devtmpfs") == 0, 356);
            const over = statAt(top, "mp", 0) orelse fail(357);
            expect(over.dev != was.dev and over.mode & S.IFMT == S.IFDIR, 357);
            expect(statErrAt(top, "mp/x") == lib.err(.NOENT), 358);
            const mfd = openAt(top, "mp", O.RDONLY | O.DIRECTORY);
            expect(!lib.isError(mfd), 359);
            expect(!std.mem.eql(u8, listing(mfd), "x "), 360);
            expect((statAt(mfd, "null", 0) orelse fail(360)).mode & S.IFMT == S.IFCHR, 360);
            expect((statAt(top, "mp/null", 0) orelse fail(360)).mode & S.IFMT == S.IFCHR, 360);
            _ = lib.close(mfd);
            expect(umount(at(0, "/mp")) == 0, 361);
            for (0..2) |_| expect(sameStat(statAt(top, "mp", 0) orelse fail(362), under), 362);
            expect((statAt(top, "mp/x", 0) orelse fail(363)).size == 0, 363);
            _ = lib.close(top);
            expect(rename(at(0, "/mp"), below(1, dir, "/t")) == 0, 364);
        }
        // (Taken away here: `removeTree` goes eight directories deep.)
        expect(unlink(below(0, dir, "/t/x")) == 0 and rmdir(below(0, dir, "/t")) == 0, 365);
        expect(unlink(below(0, dir, "/f")) == 0 and unlink(below(0, dir, "/l")) == 0, 366);
        expect(statErrAt(dfd, "f") == lib.err(.NOENT) and statErrAt(dfd, "t") == lib.err(.NOENT), 367);
        _ = lib.close(dfd);
    }
    removeTree(CWD, at(7, ""), 0);
    lib.exit(0);
}

/// The error of `newfstatat` of `path` from `dirfd`; 0 if it succeeds.
fn statErrAt(dirfd: u64, path: [*:0]const u8) u64 {
    var st: abi.Stat = undefined;
    return lib.syscall6(Sys.newfstatat, dirfd, @intFromPtr(path), @intFromPtr(&st), 0, 0, 0);
}

var proc_paths: [3][64:0]u8 = undefined;

/// `/proc/<pid>` of a child, and its thread's directory, held by
/// descriptors and worked in: names are found from them, `..` is the
/// directory above, `getcwd` says where. Once the child has ended and
/// been waited for, nothing is found in them and their listings are
/// `ENOENT`, as Linux's; a process made after it has another ID, and is
/// never shown through them; `..` is `/proc` still.
fn procHeld() void {
    var gate: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe, @intFromPtr(&gate), 0, 0) == 0, 230);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        var byte: [1]u8 = undefined;
        _ = lib.close(@intCast(gate[1]));
        _ = lib.read(@intCast(gate[0]), &byte);
        lib.exit(0);
    }
    expect(!lib.isError(child), 230);
    _ = lib.close(@intCast(gate[0]));
    const pdir = std.fmt.bufPrintSentinel(&proc_paths[0], "/proc/{d}", .{child}, 0) catch unreachable;
    const pfd = openDir(pdir.ptr);
    expect(!lib.isError(pfd), 231);
    const tdir = std.fmt.bufPrintSentinel(&proc_paths[1], "task/{d}", .{child}, 0) catch unreachable;
    const tfd = openAt(pfd, tdir.ptr, O.RDONLY | O.DIRECTORY);
    expect(!lib.isError(tfd), 232);
    expect(statAt(pfd, "stat", 0) != null and statAt(tfd, "comm", 0) != null, 233);
    expect((statAt(tfd, "../../stat", 0) orelse fail(234)).ino == (statAt(pfd, "stat", 0) orelse fail(234)).ino, 234);
    const proc_ino = (stat("/proc") orelse fail(235)).ino;
    expect((statAt(pfd, "..", 0) orelse fail(235)).ino == proc_ino, 235);
    expect(std.mem.indexOf(u8, listing(pfd), "stat ") != null and std.mem.indexOf(u8, listing(tfd), "comm ") != null, 236);
    // Worked in: `getcwd` and `/proc/self/cwd` say where, and names are
    // found from it, `..` too.
    expect(lib.syscall(Sys.fchdir, tfd, 0, 0) == 0, 237);
    const want = std.fmt.bufPrint(&proc_paths[2], "/proc/{d}/task/{d}", .{ child, child }) catch unreachable;
    expect(std.mem.eql(u8, getcwd(), want) and std.mem.eql(u8, readlink("/proc/self/cwd"), want), 237);
    expect(statAt(CWD, "comm", 0) != null and statAt(CWD, "../../stat", 0) != null, 238);
    expect(chdir("/") == 0, 238);

    // The child ends and is waited for. A pidfd keeps the kernel's own
    // record of it past that: `/proc` must not show it by that.
    const held = lib.syscall(Sys.pidfd_open, child, 0, 0);
    expect(!lib.isError(held), 239);
    _ = lib.close(@intCast(gate[1]));
    expect(waitFor(child) == 0, 239);
    expect(statErrAt(pfd, "stat") == lib.err(.NOENT) and statErrAt(tfd, "comm") == lib.err(.NOENT), 240);
    expect(statErrAt(pfd, "task") == lib.err(.NOENT), 240);
    expect(statErr(pdir.ptr) == lib.err(.NOENT), 244);
    expect(std.mem.eql(u8, listing(pfd), "<E>") and list_err == lib.err(.NOENT), 241);
    expect(std.mem.eql(u8, listing(tfd), "<E>") and list_err == lib.err(.NOENT), 241);
    // Another process, made after: not the one its directory was of.
    const after = lib.syscall(Sys.fork, 0, 0, 0);
    if (after == 0) lib.exit(0);
    expect(!lib.isError(after) and after != child, 242);
    expect(statErrAt(pfd, "stat") == lib.err(.NOENT), 242);
    expect(waitFor(after) == 0, 242);
    expect((statAt(pfd, "..", 0) orelse fail(243)).ino == proc_ino, 243);
    expect(statAt(pfd, "../self/stat", 0) != null, 243);
    _ = lib.close(held);
    _ = lib.close(tfd);
    _ = lib.close(pfd);
}

var sys_name: [64:0]u8 = undefined;

/// Directories of `/sys` held: of the tree the kernel is built with
/// (`/sys/devices/system/cpu`), worked in, `..` from it; and one the
/// kernel adds (a disk's in `/sys/block`), names found in it and `..`.
fn sysHeld() void {
    const cpu = openDir("/sys/devices/system/cpu");
    expect(!lib.isError(cpu), 250);
    expect(statAt(cpu, "online", 0) != null and statAt(cpu, "../node/online", 0) != null, 251);
    expect((statAt(cpu, "../../..", 0) orelse fail(252)).ino == (stat("/sys") orelse fail(252)).ino, 252);
    expect(lib.syscall(Sys.fchdir, cpu, 0, 0) == 0, 253);
    expect(std.mem.eql(u8, getcwd(), "/sys/devices/system/cpu") and std.mem.eql(u8, readlink("/proc/self/cwd"), "/sys/devices/system/cpu"), 253);
    expect(stat("cpu0/cache/index0/size") != null and stat("../node/node0/cpulist") != null, 254);
    expect(chdir("/") == 0, 254);
    _ = lib.close(cpu);

    const block = openDir("/sys/block");
    expect(!lib.isError(block), 255);
    const disks = listing(block);
    if (disks.len != 0) {
        const first = disks[0 .. std.mem.indexOfScalar(u8, disks, ' ') orelse disks.len];
        const name = std.fmt.bufPrintSentinel(&sys_name, "{s}", .{first}, 0) catch fail(256);
        const disk = openAt(block, name.ptr, O.RDONLY | O.DIRECTORY);
        expect(!lib.isError(disk), 256);
        expect(statAt(disk, "size", 0) != null and statAt(disk, "device/model", 0) != null, 256);
        const device = openAt(disk, "device", O.RDONLY | O.DIRECTORY);
        expect(!lib.isError(device), 257);
        expect(statAt(device, "model", 0) != null and statAt(device, "../size", 0) != null, 257);
        expect((statAt(device, "../..", 0) orelse fail(258)).ino == (fstat(block) orelse fail(258)).ino, 258);
        _ = lib.close(device);
        _ = lib.close(disk);
    }
    _ = lib.close(block);
    const class = openDir("/sys/class/input");
    expect(!lib.isError(class), 259);
    expect((statAt(class, "..", 0) orelse fail(259)).ino == (stat("/sys/class") orelse fail(259)).ino, 259);
    _ = lib.close(class);
}

var dev_paths: [3][64:0]u8 = undefined;

/// Directories of `/dev` held: `/dev/pts` (another filesystem) worked in
/// and `..` from it; one made in `/dev`, held while the one above it is
/// renamed, followed; `/dev/input` where there is one.
fn devHeld(pid: u64) void {
    const dev_ino = (stat("/dev") orelse fail(260)).ino;
    const pts = openDir("/dev/pts");
    expect(!lib.isError(pts), 260);
    expect((statAt(pts, "..", 0) orelse fail(261)).ino == dev_ino, 261);
    expect(lib.syscall(Sys.fchdir, pts, 0, 0) == 0 and std.mem.eql(u8, getcwd(), "/dev/pts"), 262);
    expect((stat("..") orelse fail(262)).ino == dev_ino and stat("../null") != null, 262);
    expect(chdir("/") == 0, 262);
    _ = lib.close(pts);

    const top = std.fmt.bufPrintSentinel(&dev_paths[0], "/dev/dirobj-{d}", .{pid}, 0) catch unreachable;
    const moved = std.fmt.bufPrintSentinel(&dev_paths[1], "/dev/dirobj-{d}-moved", .{pid}, 0) catch unreachable;
    const in = std.fmt.bufPrintSentinel(&dev_paths[2], "/dev/dirobj-{d}/in", .{pid}, 0) catch unreachable;
    expect(mkdir(top.ptr) == 0 and mkdir(in.ptr) == 0, 263);
    const ifd = openDir(in.ptr);
    expect(!lib.isError(ifd), 263);
    expect(rename(top.ptr, moved.ptr) == 0, 264);
    const made = openAt(ifd, "f", O.WRONLY | O.CREAT);
    expect(!lib.isError(made), 265);
    _ = lib.close(made);
    var want: [80:0]u8 = undefined;
    const now = std.fmt.bufPrintSentinel(&want, "{s}/in", .{moved}, 0) catch unreachable;
    expect(std.mem.eql(u8, readlink(fdPath(0, "/proc/self/fd", ifd, "")), now), 266);
    expect((statAt(ifd, "..", 0) orelse fail(267)).ino == (stat(moved.ptr) orelse fail(267)).ino, 267);
    expect(lib.syscall(Sys.unlinkat, ifd, @intFromPtr("f"), 0) == 0, 268);
    _ = lib.close(ifd);
    expect(rmdir(now.ptr) == 0 and rmdir(moved.ptr) == 0, 268);
    if (stat("/dev/input") != null) {
        const input = openDir("/dev/input");
        expect(!lib.isError(input), 269);
        expect((statAt(input, "..", 0) orelse fail(269)).ino == dev_ino, 269);
        _ = lib.close(input);
    }
}

/// On a FAT32 volume (`/test/dirobj <dir> fat`), whose directories are
/// known by numbers of the volume's own, not by a place on the disk that
/// another has once one is removed (`fatfs.zig`): a descriptor and a
/// working directory follow a `rename` of the directory and of the one
/// above it, into another directory too, and what is made through them is
/// made where it is; one removed finds nothing, whether another is made
/// at its path or takes its clusters; one renamed onto is no more and
/// the one renamed is there.
fn onFat() noreturn {
    expect(mkdir(at(0, "/a")) == 0 and mkdir(at(0, "/a/d")) == 0, 300);
    writeFile(at(0, "/a/d/f"), "data");
    const dfd = openDir(at(0, "/a/d"));
    expect(!lib.isError(dfd), 301);
    expect(chdir(at(0, "/a/d")) == 0, 301);
    expect(rename(at(0, "/a/d"), at(1, "/a/e")) == 0, 302);
    expect(std.mem.eql(u8, getcwd(), text(0, "/a/e")), 303);
    expect(std.mem.eql(u8, contents(dfd, "f"), "data") and std.mem.eql(u8, contents(CWD, "f"), "data"), 304);
    expect(std.mem.eql(u8, listing(dfd), "f "), 305);
    // Made, renamed and taken away through the descriptor: where it is.
    const made = openAt(dfd, "made", O.WRONLY | O.CREAT);
    expect(!lib.isError(made), 306);
    _ = lib.close(made);
    expect(stat(at(0, "/a/e/made")) != null, 306);
    expect(lib.syscall6(Sys.renameat, dfd, @intFromPtr("made"), dfd, @intFromPtr("moved"), 0, 0) == 0, 307);
    expect(stat(at(0, "/a/e/moved")) != null and stat(at(0, "/a/e/made")) == null, 307);
    expect(lib.syscall(Sys.unlinkat, dfd, @intFromPtr("moved"), 0) == 0 and stat(at(0, "/a/e/moved")) == null, 308);
    expect(lib.syscall(Sys.mkdirat, dfd, @intFromPtr("sub"), 0o755) == 0 and (stat(at(0, "/a/e/sub")) orelse fail(309)).mode & S.IFMT == S.IFDIR, 309);
    expect(lib.syscall(Sys.unlinkat, dfd, @intFromPtr("sub"), abi.AT_REMOVEDIR) == 0, 309);
    // The directory above renamed, then the directory moved to another.
    expect(rename(at(0, "/a"), at(1, "/b")) == 0, 310);
    expect(std.mem.eql(u8, getcwd(), text(0, "/b/e")) and std.mem.eql(u8, contents(dfd, "f"), "data"), 311);
    expect(mkdir(at(0, "/other")) == 0 and rename(at(0, "/b/e"), at(1, "/other/e")) == 0, 312);
    expect(std.mem.eql(u8, getcwd(), text(0, "/other/e")), 313);
    expect((statAt(dfd, "..", 0) orelse fail(314)).ino == (stat(at(0, "/other")) orelse fail(314)).ino, 314);
    const again = openAt(dfd, "again", O.WRONLY | O.CREAT);
    expect(!lib.isError(again), 315);
    _ = lib.close(again);
    expect(stat(at(0, "/other/e/again")) != null, 315);
    expect(chdir("/") == 0, 316);
    _ = lib.close(dfd);

    // A directory removed: nothing is made through it, not in one made at
    // its path, and not in one made after it, which may have its
    // clusters.
    expect(mkdir(at(0, "/gone")) == 0, 320);
    const gfd = openDir(at(0, "/gone"));
    expect(!lib.isError(gfd), 320);
    expect(rmdir(at(0, "/gone")) == 0, 321);
    expect(openAt(gfd, "x", O.WRONLY | O.CREAT) == lib.err(.NOENT), 322);
    expect(lib.syscall(Sys.mkdirat, gfd, @intFromPtr("x"), 0o755) == lib.err(.NOENT), 322);
    expect(mkdir(at(0, "/gone")) == 0 and mkdir(at(0, "/next")) == 0, 323);
    expect(openAt(gfd, "x", O.WRONLY | O.CREAT) == lib.err(.NOENT), 324);
    expect(stat(at(0, "/gone/x")) == null and stat(at(0, "/next/x")) == null, 324);
    _ = lib.close(gfd);
    expect(rmdir(at(0, "/gone")) == 0 and rmdir(at(0, "/next")) == 0, 325);

    // A directory renamed onto an empty one: that one is no more, the
    // one renamed is there, and is made in through its descriptor.
    expect(mkdir(at(0, "/t1")) == 0 and mkdir(at(0, "/t2")) == 0, 330);
    const t1 = openDir(at(0, "/t1"));
    const t2 = openDir(at(0, "/t2"));
    expect(!lib.isError(t1) and !lib.isError(t2), 330);
    expect(rename(at(0, "/t1"), at(1, "/t2")) == 0, 331);
    expect(openAt(t2, "x", O.WRONLY | O.CREAT) == lib.err(.NOENT), 332);
    const in_t1 = openAt(t1, "y", O.WRONLY | O.CREAT);
    expect(!lib.isError(in_t1), 333);
    _ = lib.close(in_t1);
    expect(stat(at(0, "/t2/y")) != null and stat(at(0, "/t2/x")) == null, 333);
    _ = lib.close(t1);
    _ = lib.close(t2);
    expect(unlink(at(0, "/t2/y")) == 0 and rmdir(at(0, "/t2")) == 0, 334);

    expect(unlink(at(0, "/other/e/f")) == 0 and unlink(at(0, "/other/e/again")) == 0, 340);
    expect(rmdir(at(0, "/other/e")) == 0 and rmdir(at(0, "/other")) == 0 and rmdir(at(0, "/b")) == 0, 341);
    expect(rmdir(at(0, "")) == 0, 342);
    lib.exit(0);
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len > 2 and std.mem.eql(u8, std.mem.span(args[1]), "locked")) lockedTries(args[2]);
    const held = args.len > 2 and std.mem.eql(u8, std.mem.span(args[1]), "held");
    const where: []const u8 = if (held) std.mem.span(args[2]) else if (args.len > 1) std.mem.span(args[1]) else "/tmp";
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    base = std.fmt.bufPrint(&base_buf, "{s}/dirobj-{d}", .{ where, pid }) catch unreachable;
    if (held) heldObjects();
    if (args.len > 2 and std.mem.eql(u8, std.mem.span(args[2]), "fat")) {
        expect(mkdir(at(0, "")) == 0, 2);
        main_pid = pid;
        onFat();
    }

    expect(mkdir(at(0, "")) == 0, 2);
    main_pid = pid; // (what is in the directory is this run's from now)
    expect(mkdir(at(0, "/a")) == 0 and mkdir(at(0, "/a/d")) == 0 and mkdir(at(0, "/a/d/sub")) == 0, 2);
    writeFile(at(0, "/a/d/f"), "data");

    // A descriptor and a working directory in a directory renamed.
    const dfd = openDir(at(0, "/a/d"));
    expect(!lib.isError(dfd), 3);
    expect(chdir(at(0, "/a/d")) == 0, 3);
    expect(std.mem.eql(u8, getcwd(), text(0, "/a/d")), 4);

    expect(rename(at(0, "/a/d"), at(1, "/a/e")) == 0, 10);
    expect(std.mem.eql(u8, getcwd(), text(0, "/a/e")), 11);
    expect(std.mem.eql(u8, contents(dfd, "f"), "data"), 12); // `openat` from the descriptor
    expect(std.mem.eql(u8, contents(CWD, "f"), "data"), 13); // and from the working directory
    expect((statAt(dfd, "f", 0) orelse fail(14)).size == 4, 14);
    expect((stat("sub") orelse fail(15)).mode & S.IFMT == S.IFDIR, 15);
    expect(std.mem.eql(u8, listing(dfd), "f sub "), 16);
    expect(std.mem.eql(u8, readlink(fdPath(0, "/proc/self/fd", dfd, "")), text(0, "/a/e")), 17);
    expect(std.mem.eql(u8, readlink("/proc/self/cwd"), text(0, "/a/e")), 18);
    expect(stat(at(0, "/a/d")) == null and statErr(at(0, "/a/d/f")) == lib.err(.NOENT), 19);
    expect((fstat(dfd) orelse fail(20)).mode & S.IFMT == S.IFDIR, 20);
    expect((fstat(dfd) orelse fail(20)).ino == (stat(at(0, "/a/e")) orelse fail(20)).ino, 20);
    // Its listing's "." and ".." are the directory where it is now and
    // the one above it, as `stat` says them.
    const dots = dotNumbers(dfd) orelse fail(24);
    expect(dots[0] == (stat(at(0, "/a/e")) orelse fail(24)).ino and dots[1] == (stat(at(0, "/a")) orelse fail(24)).ino, 24);
    expect(dots[0] == (statAt(dfd, ".", 0) orelse fail(25)).ino and dots[1] == (statAt(dfd, "..", 0) orelse fail(25)).ino, 25);
    // What is made through them is made in the directory where it is now.
    const made = openAt(dfd, "made", O.WRONLY | O.CREAT);
    expect(!lib.isError(made), 22);
    _ = lib.close(made);
    expect(stat(at(0, "/a/e/made")) != null, 22);
    expect(lib.syscall(Sys.unlinkat, dfd, @intFromPtr("made"), 0) == 0 and stat(at(0, "/a/e/made")) == null, 23);

    // The directory above it renamed; a child made before sees it too.
    var gate: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe, @intFromPtr(&gate), 0, 0) == 0, 30);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        // Waits for the rename, then looks from the directory it got.
        var byte: [1]u8 = undefined;
        _ = lib.close(@intCast(gate[1]));
        if (lib.read(@intCast(gate[0]), &byte) != 1) lib.exit(1);
        if (!std.mem.eql(u8, getcwd(), text(2, "/b/e"))) lib.exit(2);
        if (!std.mem.eql(u8, contents(CWD, "f"), "data")) lib.exit(3);
        if (!std.mem.eql(u8, contents(dfd, "f"), "data")) lib.exit(4);
        lib.exit(0);
    }
    expect(!lib.isError(child), 30);
    expect(rename(at(0, "/a"), at(1, "/b")) == 0, 31);
    expect(lib.syscall(Sys.write, @intCast(gate[1]), @intFromPtr("g"), 1) == 1, 32);
    expect(waitFor(child) == 0, 33);
    _ = lib.close(@intCast(gate[0]));
    _ = lib.close(@intCast(gate[1]));
    expect(std.mem.eql(u8, getcwd(), text(0, "/b/e")), 34);
    expect(std.mem.eql(u8, contents(dfd, "f"), "data") and std.mem.eql(u8, contents(CWD, "sub/../f"), "data"), 35);
    expect(std.mem.eql(u8, listing(dfd), "f sub "), 36);
    expect(std.mem.eql(u8, readlink(fdPath(0, "/proc/self/fd", dfd, "")), text(0, "/b/e")), 37);
    // And with the directory above renamed.
    const dots_after = dotNumbers(dfd) orelse fail(39);
    expect((fstat(dfd) orelse fail(39)).ino == dots_after[0] and (stat(at(0, "/b")) orelse fail(39)).ino == dots_after[1], 39);
    // `fchdir` to the descriptor: the same directory.
    expect(chdir("/") == 0 and lib.syscall(Sys.fchdir, dfd, 0, 0) == 0, 38);
    expect(std.mem.eql(u8, getcwd(), text(0, "/b/e")), 38);

    // Others look names up from it while the directory above is
    // renamed back and forth: nothing is missed.
    writeFile(at(0, "/b/e/sub/inner"), "in");
    var ready: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe, @intFromPtr(&ready), 0, 0) == 0, 200);
    for (&racing) |*r| {
        const forked = lib.syscall(Sys.fork, 0, 0, 0);
        if (forked == 0) racer(dfd, @intCast(ready[1]));
        expect(!lib.isError(forked), 200);
        r.* = forked;
    }
    var up: usize = 0;
    while (up < RACERS) {
        var bytes: [RACERS]u8 = undefined;
        const n = lib.read(@intCast(ready[0]), &bytes);
        expect(!lib.isError(n) and n != 0, 201);
        up += n;
    }
    // Stops only after an even number of renames, with `b` in its place.
    const race_end = nowMs() + RACE_MS;
    for (0..RACE_ROUNDS) |round| {
        if (round % 64 == 0 and round != 0 and nowMs() >= race_end) break;
        const there = round % 2 == 0;
        expect(rename(at(0, if (there) "/b" else "/b-longer-name"), at(1, if (there) "/b-longer-name" else "/b")) == 0, 202);
        if (round % 8 == 0) _ = lib.syscall(Sys.sched_yield, 0, 0, 0);
    }
    writeFile(at(0, "/stop"), "");
    for (&racing) |*r| {
        const code = waitFor(r.*);
        r.* = 0;
        expect(code == 0, 210 + code);
    }
    _ = lib.close(@intCast(ready[0]));
    _ = lib.close(@intCast(ready[1]));
    expect(unlink(at(0, "/stop")) == 0 and unlink(at(0, "/b/e/sub/inner")) == 0, 203);
    expect(std.mem.eql(u8, getcwd(), text(0, "/b/e")) and std.mem.eql(u8, listing(dfd), "f sub "), 204);

    // `..` after a move to another directory: where it is now.
    expect(mkdir(at(0, "/other")) == 0, 40);
    expect(rename(at(0, "/b/e"), at(1, "/other/e")) == 0, 41);
    expect(std.mem.eql(u8, getcwd(), text(0, "/other/e")), 42);
    expect((stat("..") orelse fail(43)).ino == (stat(at(0, "/other")) orelse fail(43)).ino, 43);
    expect((statAt(dfd, "..", 0) orelse fail(44)).ino == (stat(at(0, "/other")) orelse fail(44)).ino, 44);
    expect(stat("../e/f") != null and statAt(dfd, "../../b/e", 0) == null, 45);
    expect(chdir("..") == 0 and std.mem.eql(u8, getcwd(), text(0, "/other")), 46);
    expect(chdir("e") == 0, 46);

    // A removed working directory.
    expect(mkdir(at(0, "/gone")) == 0 and chdir(at(0, "/gone")) == 0, 50);
    const gfd = openDir(".");
    expect(!lib.isError(gfd), 50);
    const was = stat(".") orelse fail(50);
    expect(was.nlink != 0, 50);
    expect(rmdir(at(0, "/gone")) == 0, 51);
    expect(getcwd().len == 0 and cwd_err == lib.err(.NOENT), 52);
    expect(statErr("x") == lib.err(.NOENT), 53);
    expect(openAt(CWD, "x", O.WRONLY | O.CREAT) == lib.err(.NOENT), 54);
    expect(openAt(gfd, "x", O.WRONLY | O.CREAT) == lib.err(.NOENT), 55);
    expect(std.mem.eql(u8, listing(gfd), "<E>") and list_err == lib.err(.NOENT), 56);
    expect(std.mem.endsWith(u8, readlink("/proc/self/cwd"), "/gone (deleted)"), 57);
    expect((fstat(gfd) orelse fail(58)).mode & S.IFMT == S.IFDIR and (fstat(gfd) orelse fail(58)).nlink == 0, 58);
    // The directory itself, by ".", by the descriptor and from it: what
    // it was, with no link left, as on Linux.
    const here = stat(".") orelse fail(64);
    expect(here.mode == was.mode and here.nlink == 0 and here.ino == was.ino and here.dev == was.dev, 64);
    const by_fd = fstat(gfd) orelse fail(65);
    expect(by_fd.ino == was.ino and by_fd.dev == was.dev and by_fd.mode == was.mode, 65);
    expect((statAt(gfd, ".", 0) orelse fail(66)).nlink == 0 and statAt(gfd, ".", 0).?.ino == was.ino, 66);
    expect(lib.syscall(Sys.access, @intFromPtr("."), 0, 0) == 0, 67);
    const dot = openAt(CWD, ".", O.RDONLY | O.DIRECTORY);
    const dot_fd = openAt(gfd, ".", O.RDONLY);
    expect(!lib.isError(dot) and !lib.isError(dot_fd), 68);
    expect((fstat(dot) orelse fail(69)).nlink == 0 and fstat(dot).?.ino == was.ino and (fstat(dot_fd) orelse fail(69)).ino == was.ino, 69);
    expect(std.mem.eql(u8, listing(dot), "<E>") and list_err == lib.err(.NOENT), 69);
    expect(std.mem.endsWith(u8, readlink(fdPath(0, "/proc/self/fd", dot, "")), "/gone (deleted)"), 69);
    expect(openAt(CWD, ".", O.WRONLY) == lib.err(.ISDIR) and openAt(dot, "x", O.WRONLY | O.CREAT) == lib.err(.NOENT), 69);
    _ = lib.close(dot);
    _ = lib.close(dot_fd);
    // Changed as Linux changes the inode of a removed directory: its mode,
    // owner and times, which `fstat` of it and `stat(".")` (the working
    // directory, another object of it) then say; and synced.
    expect(lib.syscall(Sys.fchmod, gfd, 0o700, 0) == 0, 75);
    expect((fstat(gfd) orelse fail(75)).mode == S.IFDIR | 0o700 and (stat(".") orelse fail(75)).mode == S.IFDIR | 0o700, 75);
    expect(lib.syscall(Sys.fchown, gfd, std.math.maxInt(u32), std.math.maxInt(u32)) == 0, 76);
    expect(lib.syscall(Sys.fchown, gfd, was.uid, was.gid) == 0 and (fstat(gfd) orelse fail(76)).uid == was.uid, 76);
    expect(lib.syscall(Sys.fsync, gfd, 0, 0) == 0, 77);
    const times = [2]abi.TimeSpec{ .{ .sec = 1000, .nsec = 5 }, .{ .sec = 2000, .nsec = 7 } };
    expect(lib.syscall6(Sys.utimensat, gfd, 0, @intFromPtr(&times), 0, 0, 0) == 0, 78);
    const timed = fstat(gfd) orelse fail(78);
    expect(timed.atime.sec == 1000 and timed.atime.nsec == 5 and timed.mtime.sec == 2000 and timed.mtime.nsec == 7, 78);
    expect((stat(".") orelse fail(78)).mtime.sec == 2000, 78);
    // An empty path with `AT_EMPTY_PATH` is the descriptor too: now.
    expect(lib.syscall6(Sys.utimensat, gfd, @intFromPtr(""), 0, abi.AT_EMPTY_PATH, 0, 0) == 0, 79);
    expect((fstat(gfd) orelse fail(79)).mtime.sec > 2000 and (fstat(gfd) orelse fail(79)).mode == S.IFDIR | 0o700, 79);
    // A directory made where it was is another: nothing is made in it
    // through the removed one.
    expect(mkdir(at(0, "/gone")) == 0, 59);
    expect(openAt(gfd, "x", O.WRONLY | O.CREAT) == lib.err(.NOENT) and stat(at(0, "/gone/x")) == null, 59);
    expect(getcwd().len == 0 and std.mem.eql(u8, listing(gfd), "<E>"), 60);
    expect((stat(".") orelse fail(60)).nlink == 0 and (stat(at(0, "/gone")) orelse fail(60)).nlink != 0, 60);
    // `..` leaves it; `fchdir` goes back to it, as on Linux.
    expect(chdir("..") == 0 and std.mem.eql(u8, getcwd(), base), 61);
    expect(lib.syscall(Sys.fchdir, gfd, 0, 0) == 0 and getcwd().len == 0, 62);
    expect(chdir(at(0, "")) == 0 and rmdir(at(0, "/gone")) == 0, 63);
    _ = lib.close(gfd);

    // A directory renamed onto an empty one: that one is no more.
    expect(mkdir(at(0, "/t1")) == 0 and mkdir(at(0, "/t2")) == 0, 70);
    const t1 = openDir(at(0, "/t1"));
    const t2 = openDir(at(0, "/t2"));
    expect(!lib.isError(t1) and !lib.isError(t2), 70);
    expect(rename(at(0, "/t1"), at(1, "/t2")) == 0, 71);
    expect(std.mem.eql(u8, listing(t2), "<E>") and list_err == lib.err(.NOENT), 72);
    expect((fstat(t2) orelse fail(72)).nlink == 0 and (fstat(t1) orelse fail(72)).nlink != 0, 72);
    expect(std.mem.eql(u8, listing(t1), "") and std.mem.eql(u8, readlink(fdPath(0, "/proc/self/fd", t1, "")), text(0, "/t2")), 73);
    _ = lib.close(t1);
    _ = lib.close(t2);
    expect(rmdir(at(0, "/t2")) == 0, 74);

    // `..` from a removed directory is the one it was in, as Linux's
    // `d_parent`: removed too, with another made at its path, nothing is
    // found through it, and the one above that is there. (On the overlay
    // over the image in memory, `/mnt`, too: the archive's directories
    // have handles that last, and so the overlay's.)
    expect(mkdir(at(0, "/p")) == 0 and mkdir(at(0, "/p/c")) == 0, 170);
    const pc = openDir(at(0, "/p/c"));
    expect(!lib.isError(pc), 170);
    expect(statAt(pc, "..", 0) != null, 171);
    expect(rmdir(at(0, "/p/c")) == 0 and rmdir(at(0, "/p")) == 0 and mkdir(at(0, "/p")) == 0, 172);
    writeFile(at(0, "/p/x"), "x");
    expect(statAt(pc, "../x", 0) == null, 173);
    expect(statAt(pc, "../../p/x", 0) != null, 174);
    _ = lib.close(pc);
    expect(unlink(at(0, "/p/x")) == 0 and rmdir(at(0, "/p")) == 0, 175);

    // `/proc/self/fd/<n>` of a pipe: the pipe itself, either end.
    var fds: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe, @intFromPtr(&fds), 0, 0) == 0, 80);
    const r: u64 = @intCast(fds[0]);
    const w: u64 = @intCast(fds[1]);
    expect(lib.syscall(Sys.write, w, @intFromPtr("x"), 1) == 1, 80);
    expect(std.mem.startsWith(u8, readlink(fdPath(0, "/proc/self/fd", r, "")), "pipe:["), 81);
    expect((statAt(CWD, fdPath(0, "/proc/self/fd", r, ""), abi.AT_SYMLINK_NOFOLLOW) orelse fail(82)).mode & S.IFMT == S.IFLNK, 82);
    expect((stat(fdPath(0, "/proc/self/fd", r, "")) orelse fail(83)).mode & S.IFMT == S.IFIFO, 83);
    expect(lib.syscall(Sys.access, @intFromPtr(fdPath(0, "/proc/self/fd", r, "")), 4, 0) == 0, 84);
    const again = openAt(CWD, fdPath(0, "/proc/self/fd", r, ""), O.RDONLY);
    expect(!lib.isError(again), 85);
    expect(std.mem.eql(u8, readSome(again), "x"), 85);
    // A writer opened by the reading end's link (what `<(...)`'s other
    // side would be): what it writes is read from the pipe.
    const writer = openAt(CWD, fdPath(0, "/dev/fd", r, ""), O.WRONLY);
    expect(!lib.isError(writer), 86);
    expect(lib.syscall(Sys.write, writer, @intFromPtr("yz"), 2) == 2, 86);
    expect(std.mem.eql(u8, readSome(r), "yz"), 87);
    // The ends are counted: with every writer closed, a reader finds the end.
    _ = lib.close(writer);
    _ = lib.close(w);
    expect(readSome(again).len == 0, 88);
    _ = lib.close(again);
    _ = lib.close(r);
    expect(openAt(CWD, fdPath(0, "/proc/self/fd", r, ""), O.RDONLY) == lib.err(.NOENT), 89); // closed: gone

    // Of a file removed since: the file, with an offset of its own.
    const kept = openAt(CWD, at(0, "/u"), O.RDWR | O.CREAT);
    expect(!lib.isError(kept), 90);
    expect(lib.syscall(Sys.write, kept, @intFromPtr("keep"), 4) == 4, 90);
    expect(unlink(at(0, "/u")) == 0 and stat(at(0, "/u")) == null, 91);
    const kept_again = openAt(CWD, fdPath(0, "/proc/self/fd", kept, ""), O.RDONLY);
    expect(!lib.isError(kept_again), 92);
    expect(std.mem.eql(u8, readSome(kept_again), "keep"), 92);
    expect(readSome(kept).len == 0, 93); // (the first stands at its end still)
    expect((stat(fdPath(0, "/proc/self/fd", kept, "")) orelse fail(94)).size == 4, 94);
    // Opened for writing so, what is written is the same file's.
    const kept_write = openAt(CWD, fdPath(0, "/proc/self/fd", kept, ""), O.WRONLY | O.APPEND);
    expect(!lib.isError(kept_write), 95);
    expect(lib.syscall(Sys.write, kept_write, @intFromPtr("!"), 1) == 1, 95);
    expect(std.mem.eql(u8, readSome(kept), "!"), 96);
    _ = lib.close(kept_write);
    _ = lib.close(kept_again);
    _ = lib.close(kept);

    // Of a file opened for reading, renamed since (no path is kept).
    writeFile(at(0, "/r1"), "read");
    const ro = openAt(CWD, at(0, "/r1"), O.RDONLY);
    expect(!lib.isError(ro), 100);
    expect(rename(at(0, "/r1"), at(1, "/r2")) == 0, 100);
    expect(std.mem.eql(u8, contents(CWD, fdPath(0, "/proc/self/fd", ro, "")), "read"), 101);
    // A descriptor that may not be read is not opened for reading so.
    expect(!lib.isError(lib.syscall(Sys.myos_rights, ro, 1 << 4, 0)), 102); // `stat` only
    expect(openAt(CWD, fdPath(0, "/proc/self/fd", ro, ""), O.RDONLY) == lib.err(.PERM), 102);
    expect(stat(fdPath(0, "/proc/self/fd", ro, "")) != null, 103);
    _ = lib.close(ro);
    expect(unlink(at(0, "/r2")) == 0, 104);

    // Of a directory, and the working directory's link.
    const dir_again = openAt(CWD, fdPath(0, "/proc/self/fd", dfd, ""), O.RDONLY | O.DIRECTORY);
    expect(!lib.isError(dir_again), 110);
    expect(std.mem.eql(u8, listing(dir_again), "f sub "), 110);
    expect(std.mem.eql(u8, contents(dir_again, "f"), "data"), 111);
    expect(std.mem.eql(u8, contents(CWD, fdPath(0, "/proc/self/fd", dfd, "/f")), "data"), 112); // a path on through it
    expect(openAt(CWD, fdPath(0, "/proc/self/fd", dfd, ""), O.WRONLY) == lib.err(.ISDIR), 113);
    _ = lib.close(dir_again);
    expect(lib.syscall(Sys.fchdir, dfd, 0, 0) == 0, 114);
    const cwd_fd = openDir("/proc/self/cwd");
    expect(!lib.isError(cwd_fd), 115);
    expect(std.mem.eql(u8, listing(cwd_fd), "f sub ") and std.mem.eql(u8, contents(CWD, "/proc/self/cwd/f"), "data"), 115);
    expect((stat("/proc/self/cwd") orelse fail(116)).ino == (fstat(dfd) orelse fail(116)).ino, 116);
    _ = lib.close(cwd_fd);
    expect(std.mem.eql(u8, readlink("/proc/self/root"), "/") and (stat("/proc/self/root") orelse fail(117)).ino == (stat("/") orelse fail(117)).ino, 117);
    // The standard streams by their names in `/dev`: what they are open on.
    expect((stat("/dev/stdout") orelse fail(118)).mode & S.IFMT == (fstat(1) orelse fail(118)).mode & S.IFMT, 118);
    const out = openAt(CWD, "/dev/stdout", O.WRONLY);
    expect(!lib.isError(out), 119);
    _ = lib.close(out);

    // A filesystem with a directory of it open, or worked in, is not
    // unmounted; one of the filesystem it is mounted on holds nothing.
    expect(mkdir(at(0, "/mp")) == 0, 130);
    const under = openDir(at(0, "/mp"));
    expect(!lib.isError(under), 130);
    expect(mount("devtmpfs", at(0, "/mp"), "devtmpfs") == 0, 131);
    const in_mount = openDir(at(0, "/mp"));
    expect(!lib.isError(in_mount), 132);
    expect(umount(at(0, "/mp")) == lib.err(.BUSY), 133);
    _ = lib.close(in_mount);
    expect(chdir(at(0, "/mp")) == 0 and umount(at(0, "/mp")) == lib.err(.BUSY), 134);
    expect(lib.syscall(Sys.fchdir, dfd, 0, 0) == 0, 135);
    expect(umount(at(0, "/mp")) == 0, 136);
    _ = lib.close(under);
    expect(rmdir(at(0, "/mp")) == 0, 137);

    // A directory a read-only layer has (the second argument).
    if (args.len > 3) layered(args[2], args[3]);

    // Away again.
    expect(chdir("/") == 0, 120);
    // The filesystems the kernel makes up (once, in the run on `/tmp`).
    if (args.len == 1) {
        procHeld();
        sysHeld();
        devHeld(pid);
    }
    _ = lib.close(dfd);
    expect(unlink(at(0, "/other/e/f")) == 0 and rmdir(at(0, "/other/e/sub")) == 0 and rmdir(at(0, "/other/e")) == 0, 121);
    expect(rmdir(at(0, "/other")) == 0 and rmdir(at(0, "/b")) == 0 and rmdir(at(0, "")) == 0, 122);
    lib.exit(0);
}
