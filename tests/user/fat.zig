//! `/test/fat`: a FAT32 volume mounted with `mount(2)` and walked with the
//! ordinary calls. The volume is the second partition of the test disk,
//! which `zig build` makes with `tools/mkfat` (from `tests/fixtures/fat`
//! and a generated file, `data/pattern.bin`): names long, short, in lower
//! case and not ASCII, sizes, contents at offsets, `getdents64`, `openat`
//! below one of its directories, a private mapping, `EROFS` for every change of a
//! read-only mount (`/test/fatwrite` writes one), and `EBUSY`
//! while a file of it is open; then `umount2`, after which the directory
//! is empty again; owners and modes from the options `uid=`, `gid=`,
//! `umask=`, `fmask=` and `dmask=` (the mounter's real IDs and umask for
//! what they do not give), checked as on any filesystem, and `EINVAL` for
//! an option `vfat` does not take; and `EPERM` for a process that is not
//! user 0.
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
const O = abi.O;
const S = abi.S;

const CWD: u64 = @bitCast(@as(i64, abi.AT_FDCWD));
/// 2026-01-01 00:00 UTC: every time `tools/mkfat` puts on the volume.
const MKFAT_TIME = 1_767_225_600;
const PATTERN_SIZE = 307200;

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

fn mount(source: [*:0]const u8, target: [*:0]const u8, fstype: [*:0]const u8, flags: u64) u64 {
    return lib.syscall6(Sys.mount, @intFromPtr(source), @intFromPtr(target), @intFromPtr(fstype), flags, 0, 0);
}

fn umount(target: [*:0]const u8) u64 {
    return lib.syscall(Sys.umount2, @intFromPtr(target), 0, 0);
}

/// `mount` with the options `data`.
fn mountWith(source: [*:0]const u8, target: [*:0]const u8, flags: u64, data: [*:0]const u8) u64 {
    return lib.syscall6(Sys.mount, @intFromPtr(source), @intFromPtr(target), @intFromPtr("vfat"), flags, @intFromPtr(data), 0);
}

/// Whether `stat` of `path` says the owner `uid`, the group `gid` and
/// the mode `mode`.
fn owned(path: [*:0]const u8, uid: u32, gid: u32, mode: u32) bool {
    const st = stat(path) orelse return false;
    if (st.uid == uid and st.gid == gid and st.mode == mode) return true;
    lib.print("fat: {s}: {d}:{d} {o}\n", .{ path, st.uid, st.gid, st.mode });
    return false;
}

/// `open` of `path` for reading in a child that became user `uid` and
/// group `gid`: 0, or the error.
fn opensAs(uid: u64, gid: u64, path: [*:0]const u8) u64 {
    var fds: [2]i32 = undefined;
    if (lib.syscall(Sys.pipe, @intFromPtr(&fds), 0, 0) != 0) return lib.err(.NOMEM);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        _ = lib.syscall(Sys.setgroups, 0, 0, 0);
        _ = lib.syscall(Sys.setresgid, gid, gid, gid);
        _ = lib.syscall(Sys.setresuid, uid, uid, uid);
        const fd = open(path, O.RDONLY);
        const r: u64 = if (lib.isError(fd)) fd else 0;
        _ = lib.syscall(Sys.write, @intCast(fds[1]), @intFromPtr(&r), 8);
        lib.exit(0);
    }
    _ = lib.close(@intCast(fds[1]));
    var status: i32 = 0;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    var r: u64 = lib.err(.NOMEM);
    _ = lib.read(@intCast(fds[0]), std.mem.asBytes(&r));
    _ = lib.close(@intCast(fds[0]));
    return r;
}

fn open(path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall(Sys.open, @intFromPtr(path), flags, 0o644);
}

fn stat(path: [*:0]const u8) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0) == 0) st else null;
}

fn pread(fd: u64, out: []u8, offset: u64) u64 {
    return lib.syscall6(Sys.pread64, fd, @intFromPtr(out.ptr), out.len, offset, 0, 0);
}

/// The byte at `offset` of a file `mkfat --pattern` makes
/// (`tools/mkfat/image.zig`, `patternByte`).
fn patternByte(offset: u64) u8 {
    const x = offset *% 0x9E37_79B1;
    return @truncate((x >> 24) ^ (offset >> 9));
}

fn isPattern(data: []const u8, offset: u64) bool {
    for (data, 0..) |b, i| {
        if (b != patternByte(offset + i)) return false;
    }
    return true;
}

var buf: [8192]u8 = undefined;

/// The whole of the file at `path`, as far as `buf` holds it.
fn contents(path: [*:0]const u8) []const u8 {
    const fd = open(path, O.RDONLY);
    if (lib.isError(fd)) return "<cannot open>";
    defer _ = lib.close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const n = lib.read(fd, buf[len..]);
        if (lib.isError(n) or n == 0) break;
        len += n;
    }
    return buf[0..len];
}

var dents: [2048]u8 align(8) = undefined;
var names: [2048]u8 = undefined;

/// The names `getdents64` gives for `fd`, joined with '|', each with its
/// type after a ':' ('d' or 'f').
fn listing(fd: u64) []const u8 {
    var len: usize = 0;
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), dents.len);
        if (lib.isError(n)) lib.exit(190);
        if (n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            if (reclen < 20 or reclen % 8 != 0 or at + reclen > n) lib.exit(191);
            if (std.mem.readInt(u64, dents[at..][0..8], .little) == 0) lib.exit(192);
            const name = std.mem.sliceTo(dents[at + 19 .. at + reclen], 0);
            const kind: u8 = switch (dents[at + 18]) {
                abi.DT.DIR => 'd',
                abi.DT.REG => 'f',
                abi.DT.BLK => 'b',
                abi.DT.CHR => 'c',
                else => '?',
            };
            if (len + name.len + 3 > names.len) lib.exit(193);
            if (len != 0) {
                names[len] = '|';
                len += 1;
            }
            @memcpy(names[len..][0..name.len], name);
            len += name.len;
            names[len] = ':';
            names[len + 1] = kind;
            len += 2;
            at += reclen;
        }
    }
    return names[0..len];
}

/// The disk and its partitions are there in `/dev`, as block devices:
/// `stat` and `fstat` say so, with a number each of its own; a listing of
/// `/dev` has them; one opens to be read, at any offset (the FAT32
/// partition's boot sector ends in 55 AA, and says "FAT32" where FAT32
/// says it), and says how large it is; a descriptor opened to be read is
/// not written through; a name
/// no device has is not there.
fn blockDevices() void {
    const disk = stat("/dev/nvme0n1") orelse lib.exit(90);
    const part = stat("/dev/nvme0n1p2") orelse lib.exit(91);
    expect(disk.mode & abi.S.IFMT == abi.S.IFBLK and part.mode & abi.S.IFMT == abi.S.IFBLK, 92);
    expect(disk.rdev != part.rdev and part.rdev >> 8 == 259 and disk.ino != part.ino, 93);
    expect(stat("/dev/nvme9n9") == null and stat("/dev/nvme0n1p2/x") == null, 94);
    const dev = open("/dev", abi.O.RDONLY | abi.O.DIRECTORY);
    expect(!lib.isError(dev), 95);
    const all = listing(dev);
    _ = lib.close(dev);
    expect(std.mem.indexOf(u8, all, "nvme0n1:b") != null and std.mem.indexOf(u8, all, "nvme0n1p2:b") != null and std.mem.indexOf(u8, all, "null:c") != null, 96);
    // User 0 may open it to be written while nothing is mounted on it or
    // its disk (`/test/devnodes` has the refusals); nothing is written.
    const to_write = open("/dev/nvme0n1p2", abi.O.RDWR);
    expect(!lib.isError(to_write), 97);
    _ = lib.close(to_write);
    const fd = open("/dev/nvme0n1p2", abi.O.RDONLY);
    expect(!lib.isError(fd), 98);
    var st: abi.Stat = undefined;
    expect(lib.syscall(Sys.fstat, fd, @intFromPtr(&st), 0) == 0 and st.mode & abi.S.IFMT == abi.S.IFBLK and st.rdev == part.rdev, 99);
    var sector: [512]u8 = undefined;
    expect(pread(fd, &sector, 0) == 512 and sector[510] == 0x55 and sector[511] == 0xAA, 100);
    expect(std.mem.eql(u8, sector[82..87], "FAT32"), 101);
    // A piece that begins and ends inside sectors, across two of them.
    var piece: [300]u8 = undefined;
    expect(pread(fd, &piece, 400) == 300 and std.mem.eql(u8, piece[0..112], sector[400..512]), 102);
    var size: u64 = 0;
    var block: u32 = 0;
    expect(lib.syscall(Sys.ioctl, fd, 0x8008_1272, @intFromPtr(&size)) == 0 and size == 106496 * 512, 103);
    expect(lib.syscall(Sys.ioctl, fd, 0x1268, @intFromPtr(&block)) == 0 and block == 512, 104);
    // Past its end: nothing; and it is no terminal.
    expect(pread(fd, &sector, size) == 0 and pread(fd, &sector, size - 100) == 100, 105);
    expect(lib.syscall(Sys.ioctl, fd, abi.TIOC.TCGETS, @intFromPtr(&sector)) == lib.err(.NOTTY), 106);
    expect(lib.syscall(Sys.write, fd, @intFromPtr("x"), 1) == lib.err(.BADF), 107);
    _ = lib.close(fd);
}

pub fn main() noreturn {
    const RO = abi.MS.RDONLY;
    blockDevices();
    // Refused before anything is mounted.
    expect(mount("/dev/nvme0n1p2", "/mnt", "ext4", RO) == lib.err(.NODEV), 1);
    expect(mount("/dev/nvme0n1p3", "/mnt", "erofs", 0) == lib.err(.ROFS), 2); // (a FAT32 volume can be written: /test/fatwrite)
    expect(mount("/dev/nvme0n1p2", "/mnt", "vfat", RO | 32) == lib.err(.INVAL), 3); // MS_REMOUNT
    expect(mount("/dev/nvme9n9", "/mnt", "vfat", RO) == lib.err(.NOENT), 4);
    // A source names a path, relative to the working directory, as on
    // Linux: nothing there is `ENOENT`, what is no block device `ENOTBLK`.
    expect(mount("nvme0n1p2", "/mnt", "vfat", RO) == lib.err(.NOENT), 5);
    expect(mount("/etc/motd", "/mnt", "vfat", RO) == lib.err(.NOTBLK), 175);
    expect(mount("/dev/null", "/mnt", "vfat", RO) == lib.err(.NOTBLK), 176);
    expect(mount("/dev/nvme0n1p2", "/mnt/nothing", "vfat", RO) == lib.err(.NOENT), 6);
    expect(mount("/dev/nvme0n1p2", "/etc/motd", "vfat", RO) == lib.err(.NOTDIR), 7);
    expect(mount("/dev/nvme0n1p1", "/mnt", "vfat", RO) == lib.err(.INVAL), 8); // no FAT32 there
    expect(umount("/mnt") == lib.err(.INVAL), 9);
    expect(umount("/tmp") == lib.err(.INVAL), 10); // the kernel's own

    expect(mount("/dev/nvme0n1p2", "/mnt", "vfat", RO) == 0, 11);
    expect(mount("/dev/nvme0n1p2", "/media", "vfat", RO) == lib.err(.BUSY), 12);

    // Files: names long and short, in any case.
    expect(std.mem.eql(u8, contents("/mnt/README.TXT"), "Hello from a FAT32 volume.\n"), 20);
    expect(std.mem.eql(u8, contents("/mnt/readme.txt"), "Hello from a FAT32 volume.\n"), 21);
    expect(std.mem.eql(u8, contents("/mnt/notes.txt"), "lower case, kept short\n"), 22);
    expect(std.mem.eql(u8, contents("/mnt/A file with a long name.txt"), "long names work\n"), 23);
    expect(std.mem.eql(u8, contents("/mnt/AFILEW~1.TXT"), "long names work\n"), 24);
    expect(std.mem.eql(u8, contents("/mnt/Ünïcödé ñame.txt"), "non-ASCII names work\n"), 25);
    expect(std.mem.eql(u8, contents("/mnt/docs/guide/deep/nested file.md"), "three levels down\n"), 26);
    expect(std.mem.eql(u8, contents("/mnt/empty.dat"), ""), 27);
    expect(open("/mnt/missing.txt", O.RDONLY) == lib.err(.NOENT), 28);
    expect(open("/mnt/README.TXT/x", O.RDONLY) == lib.err(.NOTDIR), 29);

    // What stat says.
    const readme = stat("/mnt/README.TXT") orelse lib.exit(30);
    expect(readme.mode == S.IFREG | 0o755 and readme.size == 27 and readme.nlink == 1, 31);
    expect(readme.mtime.sec == MKFAT_TIME and readme.ctime.sec == MKFAT_TIME and readme.atime.sec == MKFAT_TIME, 32);
    const again = stat("/mnt/readme.txt") orelse lib.exit(33);
    const notes = stat("/mnt/notes.txt") orelse lib.exit(34);
    expect(readme.ino != 0 and again.ino == readme.ino and notes.ino != readme.ino, 35);
    const docs = stat("/mnt/docs") orelse lib.exit(36);
    expect(docs.mode == S.IFDIR | 0o755, 37);
    const mnt = stat("/mnt") orelse lib.exit(38);
    expect(mnt.mode & S.IFMT == S.IFDIR, 39);

    // A file of 600 clusters, at offsets and in pieces.
    const fd = open("/mnt/data/pattern.bin", O.RDONLY);
    expect(!lib.isError(fd), 40);
    var st: abi.Stat = undefined;
    expect(lib.syscall(Sys.fstat, fd, @intFromPtr(&st), 0) == 0 and st.size == PATTERN_SIZE and st.ino != 0, 41);
    for ([_]u64{ 0, 1, 511, 512, 513, 4095, 65536, 100_000, 300_000 }) |off| {
        expect(pread(fd, buf[0..4096], off) == 4096 and isPattern(buf[0..4096], off), 42);
    }
    expect(pread(fd, buf[0..100], PATTERN_SIZE - 10) == 10 and isPattern(buf[0..10], PATTERN_SIZE - 10), 43);
    expect(pread(fd, buf[0..100], PATTERN_SIZE) == 0 and pread(fd, buf[0..100], PATTERN_SIZE + 5000) == 0, 44);
    expect(lib.syscall(Sys.lseek, fd, 0, abi.SEEK.END) == PATTERN_SIZE, 45);
    expect(lib.read(fd, &buf) == 0, 46);
    expect(lib.syscall(Sys.lseek, fd, 1000, abi.SEEK.SET) == 1000, 47);
    var at: u64 = 1000;
    while (at < PATTERN_SIZE) {
        const n = lib.read(fd, buf[0..7000]);
        expect(!lib.isError(n) and n > 0 and isPattern(buf[0..n], at), 48);
        at += n;
    }
    expect(at == PATTERN_SIZE, 49);
    // Into memory never touched, from the middle of a page (straight from
    // the cache's pages, each page of it brought in on the way), and on
    // into memory that is not there: what fits.
    {
        const fresh = lib.mmap(0, 4 * 4096, abi.PROT.READ | abi.PROT.WRITE, 0);
        expect(!lib.isError(fresh), 170);
        const out: [*]u8 = @ptrFromInt(fresh);
        expect(pread(fd, out[3000..][0 .. 3 * 4096], 70_001) == 3 * 4096 and isPattern(out[3000..][0 .. 3 * 4096], 70_001), 171);
        expect(lib.munmap(fresh + 2 * 4096, 2 * 4096) == 0, 172);
        expect(pread(fd, out[3000..][0 .. 3 * 4096], 9) == 2 * 4096 - 3000 and isPattern(out[3000 .. 2 * 4096], 9), 173);
        expect(lib.munmap(fresh, 2 * 4096) == 0, 174);
    }

    // Read-only: every change refused.
    expect(open("/mnt/new.txt", O.WRONLY | O.CREAT) == lib.err(.ROFS), 50);
    expect(open("/mnt/README.TXT", O.WRONLY) == lib.err(.ROFS) and open("/mnt/README.TXT", O.RDWR) == lib.err(.ROFS), 51);
    expect(lib.syscall(Sys.mkdir, @intFromPtr("/mnt/dir"), 0o755, 0) == lib.err(.ROFS), 52);
    expect(lib.syscall(Sys.unlink, @intFromPtr("/mnt/README.TXT"), 0, 0) == lib.err(.ROFS), 53);
    expect(lib.syscall(Sys.rmdir, @intFromPtr("/mnt/docs"), 0, 0) == lib.err(.ROFS), 54);
    expect(lib.syscall(Sys.rename, @intFromPtr("/mnt/README.TXT"), @intFromPtr("/mnt/other"), 0) == lib.err(.ROFS), 55);
    expect(lib.syscall(Sys.truncate, @intFromPtr("/mnt/README.TXT"), 0, 0) == lib.err(.ROFS), 56);
    expect(lib.syscall(Sys.chmod, @intFromPtr("/mnt/README.TXT"), 0o600, 0) == lib.err(.ROFS), 57);
    expect(lib.syscall(Sys.symlink, @intFromPtr("x"), @intFromPtr("/mnt/link"), 0) == lib.err(.ROFS), 58);
    // A private mapping, filled as it is touched.
    const mapped = lib.syscall6(Sys.mmap, 0, 8192, abi.PROT.READ, abi.MAP.PRIVATE, fd, 4096);
    expect(!lib.isError(mapped) and isPattern(@as([*]const u8, @ptrFromInt(mapped))[0..8192], 4096), 59);
    _ = lib.syscall(Sys.munmap, mapped, 8192, 0);

    // Directories: getdents64 and openat below one.
    const root = open("/mnt", O.RDONLY | O.DIRECTORY);
    expect(!lib.isError(root), 60);
    const list = listing(root);
    const want = ".:d|..:d|A file with a long name.txt:f|MixedCase.Txt:f|README.TXT:f|docs:d|empty.dat:f|notes.txt:f|Ünïcödé ñame.txt:f|data:d";
    if (!std.mem.eql(u8, list, want)) {
        lib.print("fat: /mnt lists {s}\n", .{list});
        lib.exit(61);
    }
    _ = lib.close(root);
    const sub = open("/mnt/docs", O.RDONLY | O.DIRECTORY);
    expect(!lib.isError(sub), 62);
    expect(std.mem.eql(u8, listing(sub), ".:d|..:d|guide:d"), 63);
    const nested = lib.syscall6(Sys.openat, sub, @intFromPtr("guide/deep/NESTED FILE.MD"), O.RDONLY, 0, 0, 0);
    expect(!lib.isError(nested), 64);
    expect(lib.read(nested, &buf) == 18 and std.mem.eql(u8, buf[0..18], "three levels down\n"), 65);
    _ = lib.close(nested);
    expect(lib.syscall6(Sys.openat, sub, @intFromPtr("guide/new"), O.WRONLY | O.CREAT, 0o644, 0, 0) == lib.err(.ROFS), 66);
    _ = lib.close(sub);

    // Busy while a file of it is open; then unmounted, and /mnt is empty.
    expect(umount("/mnt") == lib.err(.BUSY), 70);
    _ = lib.close(fd);
    expect(umount("/mnt") == 0, 71);
    expect(open("/mnt/README.TXT", O.RDONLY) == lib.err(.NOENT), 72);
    const empty = open("/mnt", O.RDONLY | O.DIRECTORY);
    expect(std.mem.eql(u8, listing(empty), ".:d|..:d"), 73);
    _ = lib.close(empty);
    expect(umount("/mnt") == lib.err(.INVAL), 74);
    // Again, and away again: nothing stays behind.
    expect(mount("/dev/nvme0n1p2", "/mnt", "vfat", RO | abi.MS.NOATIME) == 0, 75);
    expect(std.mem.eql(u8, contents("/mnt/docs/../README.TXT"), "Hello from a FAT32 volume.\n"), 76);
    expect(umount("/mnt") == 0, 77);

    // Owners and modes from the options, as mount(8) gives vfat's: uid=,
    // gid=, umask=, fmask=, dmask=, decided by them as on any
    // filesystem; Linux's other options taken.
    expect(mountWith("/dev/nvme0n1p2", "/mnt", RO, "uid=1000,gid=100,fmask=0137,dmask=027,utf8,shortname=mixed") == 0, 110);
    expect(owned("/mnt/README.TXT", 1000, 100, S.IFREG | 0o640), 111);
    expect(owned("/mnt/docs", 1000, 100, S.IFDIR | 0o750), 112);
    expect(owned("/mnt", 1000, 100, S.IFDIR | 0o750), 113);
    expect(opensAs(1000, 100, "/mnt/README.TXT") == 0, 114);
    expect(opensAs(2000, 100, "/mnt/README.TXT") == 0, 115); // the group reads
    expect(opensAs(2000, 100, "/mnt/docs/../README.TXT") == 0, 116);
    expect(opensAs(1001, 101, "/mnt/README.TXT") == lib.err(.ACCES), 117); // not searched
    expect(umount("/mnt") == 0, 118);
    // A mask the options do not give is the mounter's umask; the owner
    // the mounter's real user and group.
    const old = lib.syscall(Sys.umask, 0o077, 0, 0);
    expect(mountWith("/dev/nvme0n1p2", "/mnt", RO, "gid=5") == 0, 119);
    _ = lib.syscall(Sys.umask, old, 0, 0);
    expect(owned("/mnt/README.TXT", 0, 5, S.IFREG | 0o700), 120);
    expect(owned("/mnt/docs", 0, 5, S.IFDIR | 0o700), 121);
    expect(umount("/mnt") == 0, 122);
    expect(mountWith("/dev/nvme0n1p2", "/mnt", RO, "umask=002") == 0, 123);
    expect(owned("/mnt/README.TXT", 0, 0, S.IFREG | 0o775), 124);
    expect(umount("/mnt") == 0, 125);
    // What vfat does not take: `EINVAL`, nothing mounted.
    for ([_][*:0]const u8{ "uid=1000,nosuchoption", "uid=-1", "uid", "umask=9", "gid=x" }) |bad| {
        expect(mountWith("/dev/nvme0n1p2", "/mnt", RO, bad) == lib.err(.INVAL), 126);
    }
    expect(umount("/mnt") == lib.err(.INVAL), 127);

    // Only user 0 may mount.
    expect(lib.syscall(Sys.setuid, 1000, 0, 0) == 0, 80);
    expect(mount("/dev/nvme0n1p2", "/mnt", "vfat", RO) == lib.err(.PERM), 81);
    expect(umount("/mnt") == lib.err(.PERM), 82);
    lib.exit(0);
}
