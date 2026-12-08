//! `/test/fatwrite`: the test disk's FAT32 volume mounted read-write with
//! `mount(2)` and written with the ordinary calls. FAT cannot run all of
//! `/test/tmp` (no links, no modes beyond the read-only attribute, no
//! owners, no FIFOs, times to two seconds), so this is its own: files
//! made, written, read back, cut short and grown, appended to, renamed
//! over, removed while open; long names found in any case; directories;
//! `EPERM` for what FAT cannot hold; `chmod` as the read-only attribute;
//! times; `fsync`, `fdatasync`, `syncfs`; `statfs` with the room taken
//! and given back; a private mapping; a program copied there and run;
//! then everything removed, the volume unmounted and mounted again
//! read-only, where every change is `EROFS`.
//!
//! Everything it makes is under a directory named after its process, and
//! is removed again, so the volume is as it was for the cases after it.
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
/// Linux's `MSDOS_SUPER_MAGIC`.
const MSDOS_MAGIC = 0x4d44;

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

fn write(fd: u64, data: []const u8) u64 {
    return lib.syscall(Sys.write, fd, @intFromPtr(data.ptr), data.len);
}

fn stat(path: [*:0]const u8) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0) == 0) st else null;
}

fn call1(nr: u64, path: [*:0]const u8) u64 {
    return lib.syscall(nr, @intFromPtr(path), 0o755, 0);
}

fn rename(old: [*:0]const u8, new: [*:0]const u8) u64 {
    return lib.syscall(Sys.rename, @intFromPtr(old), @intFromPtr(new), 0);
}

fn freeBlocks(path: [*:0]const u8) u64 {
    var sf: abi.StatFs = undefined;
    if (lib.syscall(Sys.statfs, @intFromPtr(path), @intFromPtr(&sf), 0) != 0) lib.exit(240);
    if (sf.type != MSDOS_MAGIC) lib.exit(241);
    return sf.bfree;
}

var buf: [8192]u8 = undefined;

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

fn put(path: [*:0]const u8, text: []const u8) void {
    const fd = open(path, O.WRONLY | O.CREAT | O.TRUNC);
    if (lib.isError(fd) or write(fd, text) != text.len) lib.exit(250);
    _ = lib.close(fd);
}

var dents: [2048]u8 align(8) = undefined;
var list_buf: [1024]u8 = undefined;

/// The names in the directory at `path` without "." and "..", in the
/// order the directory has them, joined with spaces.
fn listing(path: [*:0]const u8) []const u8 {
    const fd = open(path, O.RDONLY | O.DIRECTORY);
    if (lib.isError(fd)) return "<cannot open>";
    defer _ = lib.close(fd);
    var len: usize = 0;
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), dents.len);
        if (lib.isError(n) or n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(dents[at + 19 .. at + reclen], 0);
            at += reclen;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (len != 0) {
                list_buf[len] = ' ';
                len += 1;
            }
            @memcpy(list_buf[len..][0..name.len], name);
            len += name.len;
        }
    }
    return list_buf[0..len];
}

fn byteAt(i: usize) u8 {
    return @truncate(i *% 31 >> 3);
}

pub fn main() noreturn {
    expect(mount("/dev/nvme0n1p2", "/mnt", "vfat", 0) == 0, 1);
    expect(mount("/dev/nvme0n1p2", "/media", "vfat", 0) == lib.err(.BUSY), 2);
    expect(std.mem.eql(u8, contents("/mnt/README.TXT"), "Hello from a FAT32 volume.\n"), 3);
    const free0 = freeBlocks("/mnt");

    var dir_buf: [32]u8 = undefined;
    const dir = std.fmt.bufPrint(&dir_buf, "/mnt/w{d}\x00", .{lib.syscall(Sys.getpid, 0, 0, 0)}) catch unreachable;
    const dir_z: [*:0]const u8 = @ptrCast(dir.ptr);
    expect(call1(Sys.mkdir, dir_z) == 0 and call1(Sys.mkdir, dir_z) == lib.err(.EXIST), 10);
    expect(lib.syscall(Sys.chdir, @intFromPtr(dir_z), 0, 0) == 0, 11);
    expect(std.mem.eql(u8, listing("."), ""), 12);

    // --- A file with a long name: made, written, read back in any case.
    const fd = open("A Note with a Long Name.txt", O.RDWR | O.CREAT | O.EXCL);
    expect(!lib.isError(fd), 20);
    expect(open("a note with a long name.TXT", O.WRONLY | O.CREAT | O.EXCL) == lib.err(.EXIST), 21);
    expect(write(fd, "hello, ") == 7 and write(fd, "FAT") == 3, 22);
    var st: abi.Stat = undefined;
    expect(lib.syscall(Sys.fstat, fd, @intFromPtr(&st), 0) == 0 and st.size == 10 and st.mode == S.IFREG | 0o755 and st.nlink == 1, 23);
    expect(std.mem.eql(u8, contents("A NOTE WITH A LONG NAME.TXT"), "hello, FAT"), 24);
    expect(std.mem.eql(u8, contents("ANOTEW~1.TXT"), "hello, FAT"), 25); // its short alias
    // Offsets: past the end (zeros between), in place, always at the end.
    expect(lib.syscall6(Sys.pwrite64, fd, @intFromPtr("!"), 1, 2000, 0, 0) == 1, 26);
    const grown = contents("A Note with a Long Name.txt");
    expect(grown.len == 2001 and std.mem.allEqual(u8, grown[10..2000], 0) and grown[2000] == '!', 27);
    expect(lib.syscall6(Sys.pwrite64, fd, @intFromPtr("J"), 1, 0, 0, 0) == 1, 28);
    const ap = open("A Note with a Long Name.txt", O.WRONLY | O.APPEND);
    expect(write(ap, "++") == 2, 29);
    _ = lib.close(ap);
    expect(stat("A Note with a Long Name.txt").?.size == 2003, 30);
    // Cut short, grown with zeros.
    expect(lib.syscall(Sys.ftruncate, fd, 5, 0) == 0 and std.mem.eql(u8, contents("A Note with a Long Name.txt"), "Jello"), 31);
    expect(lib.syscall(Sys.ftruncate, fd, 8, 0) == 0 and std.mem.eql(u8, contents("A Note with a Long Name.txt"), "Jello\x00\x00\x00"), 32);
    expect(lib.syscall(Sys.ftruncate, fd, 1 << 32, 0) == lib.err(.FBIG), 33); // FAT's largest file is 4 GiB less a byte
    expect(lib.syscall(Sys.fsync, fd, 0, 0) == 0 and lib.syscall(Sys.fdatasync, fd, 0, 0) == 0 and lib.syscall(Sys.syncfs, fd, 0, 0) == 0, 34);
    _ = lib.close(fd);

    // --- 300 KiB in pieces that do not match the clusters, read back;
    // the room it takes is in statfs, and comes back.
    const big = open("big.bin", O.RDWR | O.CREAT);
    var piece: [1000]u8 = undefined;
    var total: usize = 0;
    while (total < 300 * 1024) {
        for (&piece, 0..) |*b, i| b.* = byteAt(total + i);
        expect(write(big, &piece) == piece.len, 40);
        total += piece.len;
    }
    expect(freeBlocks("/mnt") + total / 512 <= free0, 41);
    expect(lib.syscall(Sys.lseek, big, 0, abi.SEEK.SET) == 0, 42);
    var at: usize = 0;
    while (at < total) {
        const n = lib.read(big, piece[0..777]);
        expect(n == @min(777, total - at), 43);
        for (piece[0..n], 0..) |b, i| expect(b == byteAt(at + i), 44);
        at += n;
    }
    // A private mapping reads what is there.
    const mapped = lib.syscall6(Sys.mmap, 0, 8192, abi.PROT.READ, abi.MAP.PRIVATE, big, 4096);
    expect(!lib.isError(mapped) and @as(*const u8, @ptrFromInt(mapped + 5)).* == byteAt(4096 + 5), 45);
    _ = lib.syscall(Sys.munmap, mapped, 8192, 0);
    _ = lib.close(big);
    // Removed while open: it reads on, and its room comes back at the close.
    const held = open("big.bin", O.RDONLY);
    expect(call1(Sys.unlink, "big.bin") == 0 and call1(Sys.unlink, "big.bin") == lib.err(.NOENT), 46);
    expect(stat("big.bin") == null, 47);
    expect(lib.syscall6(Sys.pread64, held, @intFromPtr(&piece), 4, 200_000, 0, 0) == 4 and piece[0] == byteAt(200_000), 48);
    expect(umount("/mnt") == lib.err(.BUSY), 49);
    _ = lib.close(held);

    // --- Directories.
    expect(call1(Sys.mkdir, "Sub Directory") == 0 and call1(Sys.mkdir, "sub directory/deeper") == 0, 50);
    put("Sub Directory/deeper/b", "B");
    expect(std.mem.eql(u8, contents("SUB DIRECTORY/./deeper/../deeper/B"), "B"), 51);
    expect(call1(Sys.rmdir, "Sub Directory") == lib.err(.NOTEMPTY) and call1(Sys.unlink, "Sub Directory") == lib.err(.ISDIR), 52);
    expect(call1(Sys.rmdir, "A Note with a Long Name.txt") == lib.err(.NOTDIR), 53);
    const sub = open("Sub Directory", O.RDONLY | O.DIRECTORY);
    const made = lib.syscall6(Sys.openat, sub, @intFromPtr("c"), O.WRONLY | O.CREAT, 0o644, 0, 0);
    expect(!lib.isError(made) and write(made, "C") == 1 and lib.close(made) == 0, 54);
    expect(lib.syscall(Sys.unlinkat, sub, @intFromPtr("c"), 0) == 0, 55);
    _ = lib.close(sub);

    // --- Renaming: a new name, over a file, a directory moved.
    expect(rename("A Note with a Long Name.txt", "note.txt") == 0 and std.mem.eql(u8, contents("NOTE.TXT"), "Jello\x00\x00\x00"), 60);
    put("other", "old contents");
    expect(rename("note.txt", "other") == 0 and std.mem.eql(u8, contents("other"), "Jello\x00\x00\x00") and stat("note.txt") == null, 61);
    expect(rename("Sub Directory", "moved") == 0 and std.mem.eql(u8, contents("moved/deeper/b"), "B"), 62);
    expect(rename("moved", "moved/deeper/again") == lib.err(.INVAL), 63);
    expect(rename("other", "moved") == lib.err(.ISDIR) and rename("moved", "other") == lib.err(.NOTDIR), 64);
    expect(rename("other", "/etc/other") == lib.err(.XDEV), 65);
    expect(std.mem.eql(u8, listing("."), "other moved"), 66);

    // --- What FAT cannot hold: EPERM, as Linux's vfat says.
    expect(lib.syscall(Sys.link, @intFromPtr("other"), @intFromPtr("hard"), 0) == lib.err(.PERM), 70);
    expect(lib.syscall(Sys.symlink, @intFromPtr("other"), @intFromPtr("soft"), 0) == lib.err(.PERM), 71);
    expect(lib.syscall6(Sys.mknodat, CWD, @intFromPtr("fifo"), S.IFIFO | 0o600, 0, 0, 0) == lib.err(.PERM), 72);
    expect(lib.syscall6(Sys.mknodat, CWD, @intFromPtr("null"), S.IFCHR | 0o600, 0x103, 0, 0) == lib.err(.PERM), 72);
    expect(lib.syscall(Sys.chown, @intFromPtr("other"), 1000, 1000) == lib.err(.PERM), 73);
    expect(lib.syscall(Sys.chown, @intFromPtr("other"), 0, 0) == 0, 74); // what it is already
    expect(lib.syscall(Sys.chmod, @intFromPtr("other"), 0o644, 0) == lib.err(.PERM), 75);
    // chmod as the read-only attribute.
    expect(lib.syscall(Sys.chmod, @intFromPtr("other"), 0o555, 0) == 0 and stat("other").?.mode == S.IFREG | 0o555, 76);
    expect(lib.syscall(Sys.chmod, @intFromPtr("other"), 0o755, 0) == 0 and stat("other").?.mode == S.IFREG | 0o755, 77);
    expect(stat("moved").?.mode == S.IFDIR | 0o755, 78);
    // Times: the last change to two seconds.
    const times = [2]abi.TimeSpec{ .{ .sec = 1_796_042_000, .nsec = 0 }, .{ .sec = 1_796_042_097, .nsec = 5 } };
    expect(lib.syscall6(Sys.utimensat, CWD, @intFromPtr("other"), @intFromPtr(&times), 0, 0, 0) == 0, 79);
    expect(stat("other").?.mtime.sec == 1_796_042_096, 80);
    put("timed", "x");
    expect(stat("timed").?.mtime.sec > 1_700_000_000, 81); // the wall clock
    expect(call1(Sys.unlink, "timed") == 0, 82);

    // --- A program copied here runs from here (FAT files are 0755).
    const src = open("/test/hello", O.RDONLY);
    const dst = open("hello", O.WRONLY | O.CREAT);
    while (true) {
        const n = lib.read(src, &buf);
        expect(!lib.isError(n), 90);
        if (n == 0) break;
        expect(write(dst, buf[0..n]) == n, 91);
    }
    _ = lib.close(src);
    _ = lib.close(dst);
    expect(stat("hello").?.size == stat("/test/hello").?.size, 92);
    expect(lib.run("hello") == 0, 93);

    // --- And away with all of it: the room is back.
    expect(call1(Sys.unlink, "hello") == 0 and call1(Sys.unlink, "other") == 0, 100);
    expect(call1(Sys.unlink, "moved/deeper/b") == 0 and call1(Sys.rmdir, "moved/deeper") == 0 and call1(Sys.rmdir, "moved") == 0, 101);
    expect(lib.syscall(Sys.chdir, @intFromPtr("/"), 0, 0) == 0 and call1(Sys.rmdir, dir_z) == 0 and stat(dir_z) == null, 102);
    expect(freeBlocks("/mnt") == free0, 103);
    expect(lib.syscall(Sys.sync, 0, 0, 0) == 0, 104);
    expect(umount("/mnt") == 0, 105);

    // --- Read-only: every change refused; what was there is there.
    expect(mount("/dev/nvme0n1p2", "/mnt", "vfat", abi.MS.RDONLY) == 0, 110);
    expect(open("/mnt/new.txt", O.WRONLY | O.CREAT) == lib.err(.ROFS) and open("/mnt/README.TXT", O.RDWR) == lib.err(.ROFS), 111);
    expect(call1(Sys.mkdir, "/mnt/dir") == lib.err(.ROFS) and call1(Sys.unlink, "/mnt/README.TXT") == lib.err(.ROFS), 112);
    var sf: abi.StatFs = undefined;
    expect(lib.syscall(Sys.statfs, @intFromPtr("/mnt"), @intFromPtr(&sf), 0) == 0 and sf.flags & 1 != 0 and sf.bfree == free0, 113);
    expect(std.mem.eql(u8, contents("/mnt/README.TXT"), "Hello from a FAT32 volume.\n") and stat(dir_z) == null, 114);
    expect(umount("/mnt") == 0, 115);
    lib.exit(0);
}
