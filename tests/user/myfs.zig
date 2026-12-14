//! `/test/myfs`: what only a filesystem on a disk has, on the test disk's
//! myfs volume (its fourth partition, `tools/mkfs-myfs` from
//! `tests/fixtures/myfs`), mounted read-write with `mount(2)`: `statfs`
//! says how large and full it is; `fsync`, `fdatasync` of files and
//! directories, `sync` and `syncfs` return 0; many files in a directory,
//! listed with stable inode numbers, and removed; paths 40 directories
//! deep; a sparse file of a gigabyte; a file renamed over one that is
//! open, and one removed while open (the open one reads on, and its room
//! comes back when it is closed); the volume filled to `ENOSPC`, still
//! whole, and emptied again; `EBUSY` while a file of it is open; then
//! `umount2`, and the volume mounted read-only, where it cannot be
//! changed (`EROFS`). (What any writable filesystem does, `/test/tmp`
//! checks on this volume too.) Everything made is removed.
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

const DEVICE = "/dev/nvme0n1p4";
/// `statfs`'s `f_type` for myfs ("myfs").
const MYFS_MAGIC = 0x6d79_6673;
/// The volume's blocks: 65503 of 512 bytes, in blocks of 4096.
const VOLUME_BLOCKS = 8187;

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

fn statfs(path: [*:0]const u8) abi.StatFs {
    var st: abi.StatFs = undefined;
    if (lib.syscall(Sys.statfs, @intFromPtr(path), @intFromPtr(&st), 0) != 0) lib.exit(240);
    return st;
}

fn write(fd: u64, data: []const u8) u64 {
    return lib.syscall(Sys.write, fd, @intFromPtr(data.ptr), data.len);
}

fn pread(fd: u64, out: []u8, offset: u64) u64 {
    return lib.syscall6(Sys.pread64, fd, @intFromPtr(out.ptr), out.len, offset, 0, 0);
}

fn call1(nr: u64, path: [*:0]const u8) u64 {
    return lib.syscall(nr, @intFromPtr(path), 0o755, 0);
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

var path_buf: [600]u8 = undefined;

fn pathf(comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    const s = std.fmt.bufPrint(&path_buf, fmt ++ "\x00", args) catch lib.exit(251);
    return @ptrCast(s.ptr);
}

var dents: [4096]u8 align(8) = undefined;

/// The entries of the directory open as `fd` (not "." and ".."): how
/// many, and whether each one's inode number is what `stat` says
/// (`dir` is its path).
fn countEntries(fd: u64, dir: []const u8) struct { count: usize, inos_right: bool } {
    _ = lib.syscall(Sys.lseek, fd, 0, abi.SEEK.SET);
    var count: usize = 0;
    var right = true;
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), dents.len);
        if (lib.isError(n)) lib.exit(241);
        if (n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const ino = std.mem.readInt(u64, dents[at..][0..8], .little);
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(dents[at + 19 .. at + reclen], 0);
            at += reclen;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            count += 1;
            var b: [300]u8 = undefined;
            const p = std.fmt.bufPrint(&b, "{s}/{s}\x00", .{ dir, name }) catch lib.exit(242);
            const st = stat(@ptrCast(p.ptr)) orelse lib.exit(243);
            if (st.ino != ino) right = false;
        }
    }
    return .{ .count = count, .inos_right = right };
}

pub fn main() noreturn {
    // Mounted read-write; not twice; types and devices that are not.
    expect(mount(DEVICE, "/mnt", "myfs", 0) == 0, 1);
    expect(mount(DEVICE, "/media", "myfs", 0) == lib.err(.BUSY), 2);
    expect(mount("/dev/nvme0n1p2", "/media", "myfs", 0) == lib.err(.INVAL), 3); // FAT32 there
    expect(std.mem.eql(u8, contents("/mnt/README.txt"), "Hello from a myfs volume.\n"), 4);
    const fs0 = statfs("/mnt");
    expect(fs0.type == MYFS_MAGIC and fs0.bsize == 4096 and fs0.blocks == VOLUME_BLOCKS and fs0.bfree > 7000 and fs0.bavail == fs0.bfree, 5);
    expect(fs0.namelen == 255 and fs0.flags & 1 == 0, 6);
    expect(stat("/mnt").?.mode & S.IFMT == S.IFDIR and stat("/mnt").?.mode & 0o777 == 0o755, 7);

    const dir_text = std.fmt.bufPrint(&buf, "/mnt/m{d}", .{lib.syscall(Sys.getpid, 0, 0, 0)}) catch unreachable;
    var dir_store: [32]u8 = undefined;
    @memcpy(dir_store[0..dir_text.len], dir_text);
    const dir = dir_store[0..dir_text.len];
    expect(call1(Sys.mkdir, pathf("{s}", .{dir})) == 0, 10);
    expect(lib.syscall(Sys.chdir, @intFromPtr(pathf("{s}", .{dir})), 0, 0) == 0, 11);

    // On the medium when they return.
    {
        put("synced", "kept");
        const fd = open("synced", O.RDWR);
        expect(lib.syscall(Sys.fsync, fd, 0, 0) == 0 and lib.syscall(Sys.fdatasync, fd, 0, 0) == 0, 20);
        expect(lib.syscall(Sys.syncfs, fd, 0, 0) == 0 and lib.syscall(Sys.sync, 0, 0, 0) == 0, 21);
        _ = lib.close(fd);
        const d = open(".", O.RDONLY | O.DIRECTORY);
        expect(lib.syscall(Sys.fsync, d, 0, 0) == 0, 22);
        // `sync_file_range`, as dpkg calls it for what it unpacks: asked
        // to start (nothing to see), asked to write and wait, asked of a
        // directory; the file is as it was written.
        put("ranged", "0123456789");
        const r = open("ranged", O.RDWR);
        expect(lib.syscall6(Sys.sync_file_range, r, 0, 0, 2, 0, 0) == 0, 24); // WRITE
        expect(lib.syscall6(Sys.sync_file_range, r, 0, 0, 1, 0, 0) == 0, 25); // WAIT_BEFORE
        expect(lib.syscall6(Sys.sync_file_range, r, 2, 4, 2 | 4, 0, 0) == 0, 26); // WRITE and WAIT_AFTER
        expect(lib.syscall6(Sys.sync_file_range, r, 0, 0, 1 | 2 | 4, 0, 0) == 0, 27);
        expect(lib.syscall6(Sys.sync_file_range, d, 0, 0, 2, 0, 0) == 0, 28);
        _ = lib.close(r);
        expect(std.mem.eql(u8, contents("ranged"), "0123456789"), 29);
        _ = lib.close(d);
        expect(call1(Sys.unlink, "synced") == 0 and call1(Sys.unlink, "ranged") == 0, 23);
    }

    // Many files in one directory: listed once each, with their inode
    // numbers, and removed.
    {
        expect(call1(Sys.mkdir, "many") == 0, 30);
        for (0..400) |i| put(pathf("many/file number {d}", .{i}), "x");
        const d = open("many", O.RDONLY | O.DIRECTORY);
        const c = countEntries(d, pathf("{s}/many", .{dir})[0 .. dir.len + 5]);
        expect(c.count == 400 and c.inos_right, 31);
        expect(stat("many").?.nlink == 2, 32);
        for (0..400) |i| expect(call1(Sys.unlink, pathf("many/file number {d}", .{i})) == 0, 33);
        expect(countEntries(d, "").count == 0, 34);
        _ = lib.close(d);
        expect(call1(Sys.rmdir, "many") == 0, 35);
    }

    // 40 directories deep, a file at the bottom.
    {
        var len: usize = 0;
        var deep: [200]u8 = undefined;
        for (0..40) |_| {
            if (len != 0) {
                deep[len] = '/';
                len += 1;
            }
            deep[len] = 'd';
            len += 1;
            expect(call1(Sys.mkdir, pathf("{s}", .{deep[0..len]})) == 0, 40);
        }
        put(pathf("{s}/bottom", .{deep[0..len]}), "down here");
        expect(std.mem.eql(u8, contents(pathf("{s}/{s}/bottom", .{ dir, deep[0..len] })), "down here"), 41);
        expect(call1(Sys.unlink, pathf("{s}/bottom", .{deep[0..len]})) == 0, 42);
        while (len > 0) {
            expect(call1(Sys.rmdir, pathf("{s}", .{deep[0..len]})) == 0, 43);
            len = if (std.mem.lastIndexOfScalar(u8, deep[0..len], '/')) |slash| slash else 0;
        }
    }

    // A sparse file of a gigabyte: holes are zeroes, and take no room.
    {
        const free = statfs("/mnt").bfree;
        const fd = open("sparse", O.RDWR | O.CREAT);
        expect(lib.syscall6(Sys.pwrite64, fd, @intFromPtr("end"), 3, 1 << 30, 0, 0) == 3, 50);
        expect(stat("sparse").?.size == (1 << 30) + 3, 51);
        var piece: [16]u8 = undefined;
        expect(pread(fd, &piece, 1 << 29) == 16 and std.mem.allEqual(u8, &piece, 0), 52);
        expect(pread(fd, piece[0..3], 1 << 30) == 3 and std.mem.eql(u8, piece[0..3], "end"), 53);
        // (Less than was free is the question: what was removed above comes
        // free at a commit, which may be now, and the count then goes up.)
        expect(free -| statfs("/mnt").bfree < 16, 54); // a block and the tree's, not a gigabyte
        _ = lib.close(fd);
        expect(call1(Sys.unlink, "sparse") == 0, 55);
    }

    // Removed with its pages not yet in the volume: the room they stood
    // for is back at once, not when the kernel has let the file go.
    {
        expect(lib.syscall(Sys.sync, 0, 0, 0) == 0, 111);
        const free = statfs("/mnt").bfree;
        const fd = open("unwritten", O.RDWR | O.CREAT);
        for (&buf, 0..) |*b, i| b.* = @truncate(i *% 17);
        for (0..50) |_| expect(write(fd, &buf) == buf.len, 112);
        expect(statfs("/mnt").bfree + 50 < free, 113); // counted while it is there
        _ = lib.close(fd);
        expect(call1(Sys.unlink, "unwritten") == 0, 114);
        expect(statfs("/mnt").bfree + 8 >= free, 115);
    }

    // Renamed over while open: the open file is the old one, until it
    // is closed; removed while open: the same.
    {
        put("x", "old contents");
        const held = open("x", O.RDONLY);
        put("y", "new contents");
        expect(lib.syscall(Sys.rename, @intFromPtr("y"), @intFromPtr("x"), 0) == 0, 60);
        var piece: [32]u8 = undefined;
        expect(pread(held, &piece, 0) == 12 and std.mem.eql(u8, piece[0..12], "old contents"), 61);
        expect(std.mem.eql(u8, contents("x"), "new contents"), 62);
        _ = lib.close(held);

        // 400 KiB, removed while open: its room comes back at the close.
        const big = open("big", O.RDWR | O.CREAT);
        for (&buf, 0..) |*b, i| b.* = @truncate(i *% 13);
        for (0..50) |_| expect(write(big, &buf) == buf.len, 63);
        expect(lib.syscall(Sys.fsync, big, 0, 0) == 0, 64);
        const before = statfs("/mnt").bfree;
        expect(call1(Sys.unlink, "big") == 0 and stat("big") == null, 65);
        expect(statfs("/mnt").bfree <= before + 8, 66); // still held (the tree nodes changed move at the commit)
        expect(pread(big, piece[0..8], 300_000) == 8 and piece[0] == @as(u8, @truncate((300_000 % buf.len) *% 13)), 67);
        // Into memory never touched, from the middle of a page (straight
        // from the cache's pages, each page of it brought in on the way).
        {
            const fresh = lib.mmap(0, 4 * 4096, abi.PROT.READ | abi.PROT.WRITE, 0);
            expect(!lib.isError(fresh), 103);
            const out: [*]u8 = @ptrFromInt(fresh);
            expect(pread(big, out[3000..][0 .. 3 * 4096], 200_001) == 3 * 4096, 104);
            for (out[3000..][0 .. 3 * 4096], 0..) |b, i| expect(b == @as(u8, @truncate(((200_001 + i) % buf.len) *% 13)), 105);
            expect(lib.munmap(fresh, 4 * 4096) == 0, 106);
        }
        // The volume is busy while it is open.
        expect(umount("/mnt") == lib.err(.BUSY), 68);
        _ = lib.close(big);
        expect(statfs("/mnt").bfree >= before + 100, 69);

        // Opened and neither read nor written, removed while open: their
        // room comes back at the close as well, with nothing waited for
        // (their pages are the volume's alone, let go of at the unlink
        // and still on their way out when the close comes).
        {
            var fds: [16]u64 = undefined;
            for (&fds, 0..) |*fd, i| {
                const w = open(pathf("unread {d}", .{i}), O.WRONLY | O.CREAT);
                for (0..10) |_| expect(write(w, &buf) == buf.len, 71);
                _ = lib.close(w);
                fd.* = open(pathf("unread {d}", .{i}), O.RDONLY);
                expect(!lib.isError(fd.*), 72);
            }
            expect(lib.syscall(Sys.sync, 0, 0, 0) == 0, 73);
            const free_held = statfs("/mnt").bfree;
            for (0..fds.len) |i| expect(call1(Sys.unlink, pathf("unread {d}", .{i})) == 0, 74);
            expect(statfs("/mnt").bfree <= free_held + 8, 75);
            for (fds) |fd| _ = lib.close(fd);
            expect(statfs("/mnt").bfree + 8 >= free_held + fds.len * 20, 76);
        }

        // Mapped shared once it has no name, the mapping outliving the
        // descriptor: the file is the mapping's then, and its room is
        // back when that is gone (a mapping's hold is given up by the
        // releaser, a moment after the `munmap`).
        {
            const w = open("mapped", O.WRONLY | O.CREAT);
            for (0..10) |_| expect(write(w, &buf) == buf.len, 77);
            _ = lib.close(w);
            const fd = open("mapped", O.RDONLY);
            expect(!lib.isError(fd) and lib.syscall(Sys.sync, 0, 0, 0) == 0, 78);
            const free_held = statfs("/mnt").bfree;
            expect(call1(Sys.unlink, "mapped") == 0, 79);
            const m = lib.syscall6(Sys.mmap, 0, 10 * buf.len, 1, 1, fd, 0); // PROT_READ, MAP_SHARED
            expect(!lib.isError(m), 107);
            _ = lib.close(fd);
            const bytes: [*]const u8 = @ptrFromInt(m);
            expect(bytes[5 * buf.len + 1] == buf[1] and statfs("/mnt").bfree <= free_held + 8, 108);
            expect(lib.munmap(m, 10 * buf.len) == 0, 109);
            var tries: usize = 0;
            while (statfs("/mnt").bfree + 8 < free_held + 20) : (tries += 1) {
                expect(tries < 10_000, 110);
                lib.yield();
            }
        }
        expect(call1(Sys.unlink, "x") == 0, 70);
    }

    // Filled to ENOSPC: what was written is there, the volume still
    // works, and the room comes back.
    {
        const free = statfs("/mnt").bfree;
        const fd = open("fill", O.WRONLY | O.CREAT);
        @memset(&buf, 0xA5);
        var total: u64 = 0;
        const last = while (true) {
            const n = write(fd, &buf);
            if (lib.isError(n)) break n;
            total += n; // (a short one: the next says why)
        };
        expect(last == lib.err(.NOSPC), 80);
        expect(total > (VOLUME_BLOCKS - 600) * 4096, 81);
        expect(lib.syscall(Sys.fsync, fd, 0, 0) == 0, 82);
        _ = lib.close(fd);
        expect(stat("fill").?.size == total, 83);
        // Removing works on a full volume, and the room comes back.
        expect(call1(Sys.unlink, "fill") == 0, 84);
        expect(statfs("/mnt").bfree + 4 >= free, 85);
        put("after", "fine");
        expect(std.mem.eql(u8, contents("after"), "fine") and call1(Sys.unlink, "after") == 0, 86);
    }

    // A private mapping of a terabyte (a file of a terabyte with
    // nothing in it costs nothing to make) costs nothing either: its pages
    // are read as they are touched (`/test/filemap` checks more).
    {
        const fd = open("huge", O.RDWR | O.CREAT);
        expect(!lib.isError(fd) and lib.syscall(Sys.ftruncate, fd, 1 << 40, 0) == 0, 87);
        const m = lib.syscall6(Sys.mmap, 0, 1 << 40, 1, 2, fd, 0); // PROT_READ, MAP_PRIVATE
        expect(!lib.isError(m), 88);
        const bytes: [*]const volatile u8 = @ptrFromInt(m);
        expect(bytes[0] == 0 and bytes[1 << 39] == 0 and bytes[(1 << 40) - 1] == 0, 89);
        expect(lib.munmap(m, 1 << 40) == 0, 101);
        expect(lib.close(fd) == 0 and call1(Sys.unlink, "huge") == 0, 102);
    }

    // Away with it, unmounted, mounted read-only.
    expect(lib.syscall(Sys.chdir, @intFromPtr("/"), 0, 0) == 0, 90);
    expect(call1(Sys.rmdir, pathf("{s}", .{dir})) == 0, 91);
    expect(umount("/mnt") == 0, 92);
    expect(stat("/mnt/README.txt") == null, 93);
    expect(mount(DEVICE, "/mnt", "myfs", abi.MS.RDONLY) == 0, 94);
    expect(std.mem.eql(u8, contents("/mnt/README.txt"), "Hello from a myfs volume.\n"), 95);
    expect(stat(pathf("{s}", .{dir})) == null, 96); // the removal was committed
    expect(open("/mnt/new", O.WRONLY | O.CREAT) == lib.err(.ROFS) and call1(Sys.mkdir, "/mnt/d") == lib.err(.ROFS), 97);
    expect(open("/mnt/README.txt", O.WRONLY) == lib.err(.ROFS), 98);
    expect(statfs("/mnt").flags & 1 != 0, 99);
    expect(umount("/mnt") == 0, 100);
    lib.exit(0);
}
