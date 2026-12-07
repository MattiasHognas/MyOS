//! `/test/erofs`: an EROFS volume mounted with `mount(2)` and walked with
//! the ordinary calls. The volume is the third partition of the test disk,
//! which `zig build` makes with `tools/mkerofs` (from
//! `tests/fixtures/erofs`, a generated file `data/pattern.bin`, and
//! `/test/hello` as `bin/hello`, and files compressed with LZ4 under
//! `data/z`): names long and not ASCII, sizes,
//! contents at offsets, modes, owners and times in `stat`, symbolic links
//! read and followed (one out of the volume, to `/etc/motd`),
//! `getdents64` with types, `openat` below one of its directories, a
//! program run from it, a private `mmap` filled as it is touched,
//! `EROFS` for every change, `EBUSY` while a file of it is open; then
//! `umount2`, after which the directory is empty again; and `EPERM` for a
//! process that is not user 0. With the argument `readers`, two
//! processes reading at once (`readers`).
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
/// 2026-01-01 00:00 UTC: the time `tools/mkerofs` gives everything.
const MKEROFS_TIME = 1_767_225_600;
const PATTERN_SIZE = 307200;
const DEVICE = "/dev/nvme0n1p3";

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

fn mount(source: [*:0]const u8, target: [*:0]const u8, fstype: [*:0]const u8, flags: u64) u64 {
    return lib.syscall6(Sys.mount, @intFromPtr(source), @intFromPtr(target), @intFromPtr(fstype), flags, 0, 0);
}

fn umount(target: [*:0]const u8) u64 {
    return lib.syscall(Sys.umount2, @intFromPtr(target), 0, 0);
}

fn open(path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall(Sys.open, @intFromPtr(path), flags, 0o644);
}

fn stat(path: [*:0]const u8) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0) == 0) st else null;
}

fn lstat(path: [*:0]const u8) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall(Sys.lstat, @intFromPtr(path), @intFromPtr(&st), 0) == 0) st else null;
}

fn pread(fd: u64, out: []u8, offset: u64) u64 {
    return lib.syscall6(Sys.pread64, fd, @intFromPtr(out.ptr), out.len, offset, 0, 0);
}

/// The byte at `offset` of a file `--pattern` makes
/// (`tools/mkerofs/image.zig`, `patternByte`).
fn patternByte(offset: u64) u8 {
    const x = offset *% 0x9E37_79B1;
    return @truncate((x >> 24) ^ (offset >> 9));
}

/// The byte at `offset` of a file `--text` makes (`textByte` there).
fn textByte(offset: u64) u8 {
    const words = "the quick brown fox jumps over the lazy dog; ";
    const line = offset / 64;
    const col = offset % 64;
    if (col == 63) return '\n';
    if (col == 7) return ' ';
    if (col < 7) {
        var d = line;
        for (0..6 - col) |_| d /= 10;
        return '0' + @as(u8, @intCast(d % 10));
    }
    return words[@intCast((col + line) % words.len)];
}

fn isText(data: []const u8, offset: u64) bool {
    for (data, 0..) |b, i| {
        if (b != textByte(offset + i)) return false;
    }
    return true;
}

fn isPattern(data: []const u8, offset: u64) bool {
    for (data, 0..) |b, i| {
        if (b != patternByte(offset + i)) return false;
    }
    return true;
}

var buf: [8192]u8 = undefined;
var other: [8192]u8 = undefined;

/// The whole of the file at `path`, as far as `into` holds it.
fn contentsInto(path: [*:0]const u8, into: []u8) []const u8 {
    const fd = open(path, O.RDONLY);
    if (lib.isError(fd)) return "<cannot open>";
    defer _ = lib.close(fd);
    var len: usize = 0;
    while (len < into.len) {
        const n = lib.read(fd, into[len..]);
        if (lib.isError(n) or n == 0) break;
        len += n;
    }
    return into[0..len];
}

fn contents(path: [*:0]const u8) []const u8 {
    return contentsInto(path, &buf);
}

var dents: [2048]u8 align(8) = undefined;
var names: [2048]u8 = undefined;

/// The names `getdents64` gives for `fd`, joined with '|', each with its
/// type after a ':' ('d', 'f' or 'l').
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
                abi.DT.LNK => 'l',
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

/// 4 KiB reads each of two processes makes in `readers`.
const READER_ROUNDS = 64;

/// `/test/erofs readers`: two processes read 4 KiB blocks of
/// `data/pattern.bin` at once, `READER_ROUNDS` each, each its own blocks;
/// the kernel case counts the reads the disk was asked for (one a block:
/// `erofsfs.zig`, where a read in 256-byte pieces made one a piece).
fn readers() noreturn {
    expect(mount(DEVICE, "/mnt", "erofs", abi.MS.RDONLY) == 0, 200);
    const fd = open("/mnt/data/pattern.bin", O.RDONLY);
    expect(!lib.isError(fd), 201);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child), 202);
    const first: u64 = if (child == 0) 1 else 0;
    for (0..READER_ROUNDS) |i| {
        // Blocks 0..73 (the 75th holds the tail), the child's odd and
        // the parent's even, so that no two reads in a row are of one.
        const block = (2 * i + first) % 74;
        const off = block * 4096;
        expect(pread(fd, buf[0..4096], off) == 4096 and isPattern(buf[0..4096], off), 203);
    }
    if (child == 0) lib.exit(0);
    var status: u32 = 0;
    expect(lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0) == child and status == 0, 204);
    _ = lib.close(fd);
    expect(umount("/mnt") == 0, 205);
    lib.exit(0);
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len > 1 and std.mem.eql(u8, std.mem.span(args[1]), "readers")) readers();
    const RO = abi.MS.RDONLY;
    // Refused before anything is mounted.
    expect(mount(DEVICE, "/mnt", "erofs", 0) == lib.err(.ROFS), 1);
    expect(mount(DEVICE, "/mnt", "erofs", RO | 32) == lib.err(.INVAL), 2); // MS_REMOUNT
    expect(mount("/dev/nvme9n9", "/mnt", "erofs", RO) == lib.err(.NOENT), 3);
    expect(mount("/dev/nvme0n1p2", "/mnt", "erofs", RO) == lib.err(.INVAL), 4); // FAT32 there
    expect(mount("/dev/nvme0n1p1", "/mnt", "erofs", RO) == lib.err(.INVAL), 5); // nothing there
    expect(mount(DEVICE, "/mnt", "vfat", RO) == lib.err(.INVAL), 6); // not FAT32
    expect(mount(DEVICE, "/mnt", "squashfs", RO) == lib.err(.NODEV), 7);
    expect(mount(DEVICE, "/etc/motd", "erofs", RO) == lib.err(.NOTDIR), 8);

    expect(mount(DEVICE, "/mnt", "erofs", RO) == 0, 11);
    expect(mount(DEVICE, "/media", "erofs", RO) == lib.err(.BUSY), 12);
    expect(mount("/dev/nvme0n1p2", "/mnt", "vfat", RO) == lib.err(.BUSY), 13);

    // Files: names long, short, not ASCII; empty.
    expect(std.mem.eql(u8, contents("/mnt/README.txt"), "Hello from an EROFS volume.\n"), 20);
    expect(std.mem.eql(u8, contents("/mnt/a file with a rather long name that goes on and on.txt"), "long names work\n"), 21);
    expect(std.mem.eql(u8, contents("/mnt/Ünïcödé ñame.txt"), "non-ASCII names work\n"), 22);
    expect(std.mem.eql(u8, contents("/mnt/docs/guide/deep/nested file.md"), "three levels down\n"), 23);
    expect(std.mem.eql(u8, contents("/mnt/empty.dat"), ""), 24);
    expect(std.mem.eql(u8, contents("/mnt/etc/os-release"), "NAME=MyOS\n"), 25);
    expect(open("/mnt/readme.txt", O.RDONLY) == lib.err(.NOENT), 26); // names are as they are
    expect(open("/mnt/missing", O.RDONLY) == lib.err(.NOENT), 27);
    expect(open("/mnt/README.txt/x", O.RDONLY) == lib.err(.NOTDIR), 28);

    // Symbolic links: read, followed, and one out of the volume.
    var target: [64]u8 = undefined;
    expect(lib.syscall(Sys.readlink, @intFromPtr("/mnt/link-to-readme"), @intFromPtr(&target), target.len) == 10 and std.mem.eql(u8, target[0..10], "README.txt"), 30);
    expect(lib.syscall(Sys.readlink, @intFromPtr("/mnt/docs/up"), @intFromPtr(&target), target.len) == 13 and std.mem.eql(u8, target[0..13], "../README.txt"), 31);
    expect(std.mem.eql(u8, contents("/mnt/link-to-readme"), "Hello from an EROFS volume.\n"), 32);
    expect(std.mem.eql(u8, contents("/mnt/docs/up"), "Hello from an EROFS volume.\n"), 33);
    expect(std.mem.eql(u8, contents("/mnt/motd"), contentsInto("/etc/motd", &other)), 34);
    expect(lib.syscall(Sys.readlink, @intFromPtr("/mnt/README.txt"), @intFromPtr(&target), target.len) == lib.err(.INVAL), 35);
    const link = lstat("/mnt/link-to-readme") orelse lib.exit(36);
    expect(link.mode == S.IFLNK | 0o777 and link.size == 10 and link.mtime.sec == MKEROFS_TIME and link.uid == 0, 37);

    // What stat says: modes, owners, times, links, inode numbers.
    const readme = stat("/mnt/README.txt") orelse lib.exit(40);
    expect(readme.mode == S.IFREG | 0o644 and readme.size == 28 and readme.nlink == 1 and readme.uid == 0 and readme.gid == 0, 41);
    expect(readme.mtime.sec == MKEROFS_TIME and readme.mtime.nsec == 0 and readme.ctime.sec == MKEROFS_TIME and readme.atime.sec == MKEROFS_TIME, 42);
    const again = stat("/mnt/link-to-readme") orelse lib.exit(43);
    const nested = stat("/mnt/docs/guide/deep/nested file.md") orelse lib.exit(44);
    expect(readme.ino != 0 and again.ino == readme.ino and nested.ino != readme.ino, 45);
    const secret = stat("/mnt/etc/secret") orelse lib.exit(46);
    expect(secret.mode == S.IFREG | 0o600 and secret.uid == 1000 and secret.gid == 1000, 47);
    const docs = stat("/mnt/docs") orelse lib.exit(48);
    expect(docs.mode == S.IFDIR | 0o755 and docs.nlink == 3 and docs.mtime.sec == MKEROFS_TIME and docs.ino != 0 and docs.ino != readme.ino, 49);
    const mnt = stat("/mnt") orelse lib.exit(50);
    expect(mnt.mode == S.IFDIR | 0o755 and mnt.nlink == 7 and mnt.ino != docs.ino, 51); // ., .., and 5 directories
    const hello = stat("/mnt/bin/hello") orelse lib.exit(52);
    expect(hello.mode == S.IFREG | 0o755 and hello.size > 1000, 53);

    // A file of 75 blocks, at offsets and in pieces.
    const fd = open("/mnt/data/pattern.bin", O.RDONLY);
    expect(!lib.isError(fd), 60);
    var st: abi.Stat = undefined;
    expect(lib.syscall(Sys.fstat, fd, @intFromPtr(&st), 0) == 0 and st.size == PATTERN_SIZE and st.ino != 0, 61);
    for ([_]u64{ 0, 1, 511, 512, 513, 4095, 4096, 65536, 100_000, 300_000 }) |off| {
        expect(pread(fd, buf[0..4096], off) == 4096 and isPattern(buf[0..4096], off), 62);
    }
    expect(pread(fd, buf[0..100], PATTERN_SIZE - 10) == 10 and isPattern(buf[0..10], PATTERN_SIZE - 10), 63);
    expect(pread(fd, buf[0..100], PATTERN_SIZE) == 0 and pread(fd, buf[0..100], PATTERN_SIZE + 5000) == 0, 64);
    expect(lib.syscall(Sys.lseek, fd, 0, abi.SEEK.END) == PATTERN_SIZE, 65);
    expect(lib.syscall(Sys.lseek, fd, 1000, abi.SEEK.SET) == 1000, 66);
    var at: u64 = 1000;
    while (at < PATTERN_SIZE) {
        const n = lib.read(fd, buf[0..7000]);
        expect(!lib.isError(n) and n > 0 and isPattern(buf[0..n], at), 67);
        at += n;
    }
    expect(at == PATTERN_SIZE, 68);

    // Read-only: every change refused.
    expect(open("/mnt/new.txt", O.WRONLY | O.CREAT) == lib.err(.ROFS), 70);
    expect(open("/mnt/README.txt", O.WRONLY) == lib.err(.ROFS) and open("/mnt/README.txt", O.RDWR) == lib.err(.ROFS), 71);
    expect(lib.syscall(Sys.mkdir, @intFromPtr("/mnt/dir"), 0o755, 0) == lib.err(.ROFS), 72);
    expect(lib.syscall(Sys.unlink, @intFromPtr("/mnt/README.txt"), 0, 0) == lib.err(.ROFS), 73);
    expect(lib.syscall(Sys.unlink, @intFromPtr("/mnt/link-to-readme"), 0, 0) == lib.err(.ROFS), 74);
    expect(lib.syscall(Sys.rmdir, @intFromPtr("/mnt/docs"), 0, 0) == lib.err(.ROFS), 75);
    expect(lib.syscall(Sys.rename, @intFromPtr("/mnt/README.txt"), @intFromPtr("/mnt/other"), 0) == lib.err(.ROFS), 76);
    expect(lib.syscall(Sys.truncate, @intFromPtr("/mnt/README.txt"), 0, 0) == lib.err(.ROFS), 77);
    expect(lib.syscall(Sys.chmod, @intFromPtr("/mnt/README.txt"), 0o600, 0) == lib.err(.ROFS), 78);
    expect(lib.syscall(Sys.chown, @intFromPtr("/mnt/README.txt"), 1, 1) == lib.err(.ROFS), 79);
    expect(lib.syscall(Sys.symlink, @intFromPtr("x"), @intFromPtr("/mnt/link"), 0) == lib.err(.ROFS), 80);
    expect(lib.syscall(Sys.link, @intFromPtr("/mnt/README.txt"), @intFromPtr("/mnt/hard"), 0) == lib.err(.ROFS), 81);
    // A private mapping, filled as it is touched; past the file's end
    // within its last page, zeroes. One that may write is refused for a
    // shared mapping (the file is read-only) and is its own when private.
    {
        const len = std.mem.alignForward(u64, PATTERN_SIZE, 4096);
        const mapped = lib.syscall6(Sys.mmap, 0, len, abi.PROT.READ, abi.MAP.PRIVATE, fd, 0);
        expect(!lib.isError(mapped), 82);
        const bytes: [*]const u8 = @ptrFromInt(mapped);
        // Backwards, so that no page is read ahead of its fault.
        var page_at: u64 = len;
        while (page_at > 0) {
            page_at -= 4096;
            const n = @min(4096, PATTERN_SIZE -| page_at);
            expect(isPattern(bytes[page_at..][0..n], page_at) and std.mem.allEqual(u8, bytes[page_at + n .. page_at + 4096], 0), 83);
        }
        expect(lib.syscall(Sys.munmap, mapped, len, 0) == 0, 84);
        expect(lib.syscall6(Sys.mmap, 0, 4096, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.SHARED, fd, 0) == lib.err(.ACCES), 85);
        const own = lib.syscall6(Sys.mmap, 0, 4096, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.PRIVATE, fd, 0);
        expect(!lib.isError(own), 86);
        @as(*volatile u8, @ptrFromInt(own)).* ^= 0xFF;
        expect(pread(fd, buf[0..1], 0) == 1 and isPattern(buf[0..1], 0), 87);
        expect(lib.syscall(Sys.munmap, own, 4096, 0) == 0, 88);
    }

    // Reads copied straight from the cache's pages into the program's
    // memory (`syscall.readAt`), where that memory is not there yet, is a
    // private mapping of the file itself, is shared after a `fork`, runs
    // out or cannot be written: every byte where it belongs, as on Linux.
    {
        const PAGE = 4096;
        const RW = abi.PROT.READ | abi.PROT.WRITE;
        // Never touched, from a byte before a page's end: every byte.
        const fresh = lib.mmap(0, 5 * PAGE, RW, 0);
        expect(!lib.isError(fresh), 140);
        const out: [*]u8 = @ptrFromInt(fresh);
        expect(pread(fd, out[PAGE - 1 ..][0 .. 3 * PAGE], 777) == 3 * PAGE and isPattern(out[PAGE - 1 ..][0 .. 3 * PAGE], 777), 141);
        // Its last two pages given back: a read running into them stops
        // at the first byte it cannot write.
        expect(lib.syscall(Sys.munmap, fresh + 3 * PAGE, 2 * PAGE, 0) == 0, 142);
        @memset(out[0 .. 3 * PAGE], 0);
        expect(pread(fd, out[100..][0 .. 4 * PAGE], 5) == 3 * PAGE - 100 and isPattern(out[100 .. 3 * PAGE], 5), 143);
        // Read-only: `EFAULT`, and the offset stays.
        expect(lib.syscall(Sys.mprotect, fresh, 3 * PAGE, abi.PROT.READ) == 0, 144);
        expect(lib.syscall(Sys.lseek, fd, 5000, abi.SEEK.SET) == 5000, 145);
        expect(lib.syscall(Sys.read, fd, fresh + 10, 2 * PAGE) == lib.err(.FAULT), 146);
        expect(lib.syscall(Sys.lseek, fd, 0, abi.SEEK.CUR) == 5000, 147);
        expect(lib.syscall(Sys.munmap, fresh, 3 * PAGE, 0) == 0, 148);
        // A private mapping of the file itself, untouched: its pages come
        // from the file as they are written into, then hold what was read.
        const own = lib.syscall6(Sys.mmap, 0, 3 * PAGE, RW, abi.MAP.PRIVATE, fd, 0);
        expect(!lib.isError(own), 149);
        const mine: [*]u8 = @ptrFromInt(own);
        expect(pread(fd, mine[50..][0 .. 2 * PAGE], 3 * PAGE) == 2 * PAGE, 150);
        expect(isPattern(mine[0..50], 0) and isPattern(mine[50..][0 .. 2 * PAGE], 3 * PAGE) and isPattern(mine[50 + 2 * PAGE .. 3 * PAGE], 50 + 2 * PAGE), 151);
        expect(lib.syscall(Sys.munmap, own, 3 * PAGE, 0) == 0, 152);
        // Written before a `fork`, so shared copy-on-write after it: the
        // child's read goes into a copy of its own, the parent's stays.
        const shared = lib.mmap(0, 2 * PAGE, RW, 0);
        expect(!lib.isError(shared), 153);
        const both: [*]u8 = @ptrFromInt(shared);
        @memset(both[0 .. 2 * PAGE], 0x5A);
        const child = lib.syscall(Sys.fork, 0, 0, 0);
        expect(!lib.isError(child), 154);
        if (child == 0) {
            expect(pread(fd, both[0 .. 2 * PAGE], 9000) == 2 * PAGE and isPattern(both[0 .. 2 * PAGE], 9000), 155);
            lib.exit(0);
        }
        var status: u32 = 0;
        expect(lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0) == child and status == 0, 156);
        expect(std.mem.allEqual(u8, both[0 .. 2 * PAGE], 0x5A), 157);
        expect(lib.syscall(Sys.munmap, shared, 2 * PAGE, 0) == 0, 158);
    }

    // Files compressed with LZ4 (`data/z/full`, `data/z/compact`): read
    // with `pread` and `read`, and mapped privately, filled as each page
    // is touched, out of order.
    for ([_][*:0]const u8{ "/mnt/data/z/full/text.txt", "/mnt/data/z/compact/text.txt" }) |path| {
        const TEXT_SIZE = 1 << 20;
        const zfd = open(path, O.RDONLY);
        expect(!lib.isError(zfd), 170);
        var zst: abi.Stat = undefined;
        expect(lib.syscall(Sys.fstat, zfd, @intFromPtr(&zst), 0) == 0 and zst.size == TEXT_SIZE, 171);
        for ([_]u64{ 700_001, 0, 4095, 65_536 * 3 + 5, TEXT_SIZE - 4096 }) |off| {
            expect(pread(zfd, buf[0..4096], off) == 4096 and isText(buf[0..4096], off), 172);
        }
        var zat: u64 = 0;
        while (zat < TEXT_SIZE) {
            const n = lib.read(zfd, buf[0..7000]);
            expect(!lib.isError(n) and n > 0 and isText(buf[0..n], zat), 173);
            zat += n;
        }
        const mapped = lib.syscall6(Sys.mmap, 0, TEXT_SIZE, abi.PROT.READ, abi.MAP.PRIVATE, zfd, 0);
        expect(!lib.isError(mapped), 174);
        const bytes: [*]const u8 = @ptrFromInt(mapped);
        // Every seventh page first, from the end, then all of them.
        var page_at: u64 = TEXT_SIZE;
        while (page_at >= 7 * 4096) {
            page_at -= 7 * 4096;
            expect(isText(bytes[page_at..][0..4096], page_at), 175);
        }
        expect(isText(bytes[0..TEXT_SIZE], 0), 176);
        expect(lib.syscall(Sys.munmap, mapped, TEXT_SIZE, 0) == 0, 177);
        _ = lib.close(zfd);
    }
    {
        // Zeros: about a megabyte in each pcluster.
        const zfd = open("/mnt/data/z/compact/zeros.bin", O.RDONLY);
        expect(!lib.isError(zfd), 178);
        const mapped = lib.syscall6(Sys.mmap, 0, 2 << 20, abi.PROT.READ, abi.MAP.PRIVATE, zfd, 0);
        expect(!lib.isError(mapped), 179);
        const bytes: [*]const u8 = @ptrFromInt(mapped);
        expect(std.mem.allEqual(u8, bytes[0 .. 2 << 20], 0), 180);
        expect(lib.syscall(Sys.munmap, mapped, 2 << 20, 0) == 0, 181);
        expect(pread(zfd, buf[0..100], (2 << 20) - 50) == 50 and std.mem.allEqual(u8, buf[0..50], 0), 182);
        _ = lib.close(zfd);
    }

    // Directories: getdents64 with types, and openat below one.
    const root = open("/mnt", O.RDONLY | O.DIRECTORY);
    expect(!lib.isError(root), 90);
    const list = listing(root);
    const want = ".:d|..:d|README.txt:f|a file with a rather long name that goes on and on.txt:f|bin:d|data:d|docs:d|empty.dat:f|etc:d|link-to-readme:l|motd:l|usr:d|Ünïcödé ñame.txt:f";
    if (!std.mem.eql(u8, list, want)) {
        lib.print("erofs: /mnt lists {s}\n", .{list});
        lib.exit(91);
    }
    _ = lib.close(root);
    const sub = open("/mnt/docs", O.RDONLY | O.DIRECTORY);
    expect(!lib.isError(sub), 92);
    expect(std.mem.eql(u8, listing(sub), ".:d|..:d|guide:d|up:l"), 93);
    const nested_fd = lib.syscall6(Sys.openat, sub, @intFromPtr("guide/deep/nested file.md"), O.RDONLY, 0, 0, 0);
    expect(!lib.isError(nested_fd), 94);
    expect(lib.read(nested_fd, &buf) == 18 and std.mem.eql(u8, buf[0..18], "three levels down\n"), 95);
    _ = lib.close(nested_fd);
    expect(lib.syscall6(Sys.openat, sub, @intFromPtr("guide/new"), O.WRONLY | O.CREAT, 0o644, 0, 0) == lib.err(.ROFS), 96);
    _ = lib.close(sub);

    // A program on the volume runs: `execve` reads it whole.
    expect(lib.run("/mnt/bin/hello") == 0, 100);

    // Busy while a file of it is open; then unmounted, and /mnt is empty.
    expect(umount("/mnt") == lib.err(.BUSY), 110);
    _ = lib.close(fd);
    expect(umount("/mnt") == 0, 111);
    expect(open("/mnt/README.txt", O.RDONLY) == lib.err(.NOENT), 112);
    const empty = open("/mnt", O.RDONLY | O.DIRECTORY);
    expect(std.mem.eql(u8, listing(empty), ".:d|..:d"), 113);
    _ = lib.close(empty);
    expect(umount("/mnt") == lib.err(.INVAL), 114);
    // Again, and away again: nothing stays behind.
    expect(mount(DEVICE, "/mnt", "erofs", RO | abi.MS.NOATIME) == 0, 115);
    expect(std.mem.eql(u8, contents("/mnt/docs/../README.txt"), "Hello from an EROFS volume.\n"), 116);
    expect(umount("/mnt") == 0, 117);

    // Only user 0 may mount.
    expect(lib.syscall(Sys.setuid, 1000, 0, 0) == 0, 120);
    expect(mount(DEVICE, "/mnt", "erofs", RO) == lib.err(.PERM), 121);
    lib.exit(0);
}
