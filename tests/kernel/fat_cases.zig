//! The kernel cases of FAT32 written (`src/kernel/fs/fatfs.zig`), on a
//! disk in memory that fails on command and on the test disk's FAT32
//! partition through NVMe: through the VFS, with the committer, a failing
//! disk, and files removed and replaced while they are held. Each returns
//! 0 or the number of its first failing check, and leaves the kernel's
//! memory as it found it (the page cache emptied with `dropAll`). They
//! run on a thread of their own (`myfs_cases.onThread`).

const std = @import("std");
const helpers = @import("helpers.zig");
const kernel_root = @import("root");
const heap = kernel_root.kernel.heap;
const timer = kernel_root.kernel.timer;
const pagecache = kernel_root.kernel.pagecache;
const vfs = kernel_root.kernel.vfs;
const block_device = kernel_root.kernel.block.device;
const BlockDevice = block_device.Device;
const Atomic = std.atomic.Value;

pub const fatfs = kernel_root.kernel.fs.fatfs;

/// A disk in memory with only the 4 KiB pieces written held (a FAT32
/// volume is at least 32 MiB, nearly all zeros), which fails its writes
/// and flushes on command.
const Sparse = struct {
    chunks: []?*[4096]u8 = &.{},
    fail: Atomic(bool) = .init(false),
    flushes: Atomic(u64) = .init(0),

    const ops: block_device.Ops = .{ .read = read, .write = write, .flush = flush };

    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) block_device.Error!void {
        const d: *Sparse = @ptrCast(@alignCast(ctx));
        for (0..count) |i| {
            const at = (lba + i) * 512;
            const out = buf[i * 512 ..][0..512];
            if (@atomicLoad(?*[4096]u8, &d.chunks[@intCast(at / 4096)], .acquire)) |c| @memcpy(out, c[@intCast(at % 4096)..][0..512]) else @memset(out, 0);
        }
    }

    fn write(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) block_device.Error!void {
        const d: *Sparse = @ptrCast(@alignCast(ctx));
        if (d.fail.load(.monotonic)) return error.Io;
        for (0..count) |i| {
            const at = (lba + i) * 512;
            const slot = &d.chunks[@intCast(at / 4096)];
            const c = @atomicLoad(?*[4096]u8, slot, .acquire) orelse blk: {
                const made = heap.allocator.create([4096]u8) catch return error.Io;
                @memset(made, 0);
                @atomicStore(?*[4096]u8, slot, made, .release);
                break :blk made;
            };
            @memcpy(c[@intCast(at % 4096)..][0..512], data[i * 512 ..][0..512]);
        }
    }

    fn flush(ctx: *anyopaque) block_device.Error!void {
        const d: *Sparse = @ptrCast(@alignCast(ctx));
        if (d.fail.load(.monotonic)) return error.Io;
        _ = d.flushes.fetchAdd(1, .monotonic);
    }
};

const DISK_BYTES = 36 << 20;
var disk: Sparse = .{};
var dev: BlockDevice = undefined;

/// A disk in memory with a new FAT32 volume on it; false without memory.
fn openDisk() bool {
    const chunks = heap.allocator.alloc(?*[4096]u8, DISK_BYTES / 4096) catch return false;
    @memset(chunks, null);
    disk = .{ .chunks = chunks };
    dev = .{ .name = "fattest", .block_size = 512, .blocks = DISK_BYTES / 512, .ctx = &disk, .ops = &Sparse.ops };
    fatfs.makeVolume(&dev, true) catch {
        closeDisk();
        return false;
    };
    return true;
}

fn closeDisk() void {
    for (disk.chunks) |c| if (c) |p| heap.allocator.destroy(p);
    if (disk.chunks.len != 0) heap.allocator.free(disk.chunks);
    disk.chunks = &.{};
}

fn memoryBack(before: helpers.Footprint) bool {
    closeDisk();
    const left = pagecache.dropAll();
    if (left == 0 and helpers.untilFootprint(before)) return true;
    const now = helpers.footprint();
    kernel_root.print("  fat: {d} cached pages left; pages {d} -> {d}, heap bytes {d} -> {d}\n", .{ left, before.pages, now.pages, before.heap_bytes, now.heap_bytes });
    return false;
}

/// Make (or empty) the file at `path` and write `data` to it.
fn put(path: []const u8, data: []const u8) bool {
    const node = vfs.create(path) catch |e| blk: {
        if (e != error.Exists) return false;
        const n = vfs.lookup(path) orelse return false;
        vfs.truncate(&n, 0) catch {
            vfs.release(&n);
            return false;
        };
        break :blk n;
    };
    defer vfs.release(&node);
    return (vfs.write(&node, 0, data) catch return false) == data.len;
}

var read_buf: [64 * 1024]u8 = undefined;
var names: [1024]u8 = undefined;
var big: [100 * 1024]u8 = undefined;

fn has(path: []const u8, want: []const u8) bool {
    const got = helpers.vfsContents(path, &read_buf, 4096) orelse return false;
    return std.mem.eql(u8, got, want);
}

fn freeAt(path: []const u8) ?u64 {
    var sp: vfs.Space = undefined;
    if (!vfs.spaceAt(path, &sp)) return null;
    return sp.free;
}

/// FAT32 on a disk in memory, mounted read-write at /mnt and used through
/// the VFS: files and directories made, written, read, renamed over and
/// removed, with long names found in any case; what FAT cannot hold
/// refused (`EPERM`); the read-only attribute by `chmod`; a file removed
/// and one replaced while held, which read on and give their room back
/// when let go; a directory large enough to be indexed; changes by the
/// directory their walk found (`byNumbers`); `statfs`; then unmounted,
/// mounted again read-only with
/// everything there and nothing to be changed; the kernel's memory as
/// before.
pub fn memory() u32 {
    const before = helpers.footprint();
    if (!openDisk()) return 1;
    defer closeDisk();
    const r = memoryMounted();
    fatfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    return if (memoryBack(before)) 0 else 99;
}

fn memoryMounted() u32 {
    fatfs.mountDevice(&dev, "/mnt", false) catch return 2;
    if (fatfs.mountDevice(&dev, "/media", false) != error.Busy) return 3;
    if (!std.mem.eql(u8, helpers.vfsListing("/mnt", &names), "")) return 4;
    var sp: vfs.Space = undefined;
    if (!vfs.spaceAt("/mnt", &sp) or sp.magic != fatfs.MAGIC or sp.read_only or sp.block_size != 512 or sp.free + 1 != sp.blocks) return 5;
    vfs.mkdir("/mnt/A Directory") catch return 6;
    if (vfs.mkdir("/mnt/a directory") != error.Exists or !vfs.isDirectory("/mnt/A DIRECTORY")) return 7;
    if (!put("/mnt/A Directory/a file with a long name.txt", "hello, FAT")) return 8;
    if (!has("/mnt/a directory/A FILE WITH A LONG NAME.TXT", "hello, FAT")) return 9;
    if (!has("/mnt/A Directory/AFILEW~1.TXT", "hello, FAT")) return 10;
    if (!put("/mnt/old.txt", "old")) return 11;
    // A rename over a file: the new name, and no old one.
    vfs.rename("/mnt/A Directory/a file with a long name.txt", "/mnt/old.txt") catch return 12;
    if (!has("/mnt/old.txt", "hello, FAT") or vfs.lookup("/mnt/A Directory/a file with a long name.txt") != null) return 13;
    vfs.rename("/mnt/old.txt", "/mnt/A Directory/back.txt") catch return 14;
    if (!std.mem.eql(u8, helpers.vfsListing("/mnt/A Directory", &names), "back.txt")) return 15;
    // Paths looked up before follow what changes (`fatfs.lookupCached`).
    const followed = helpers.namesFollowChanges();
    if (followed != 0) return 200 + followed;
    // What FAT cannot hold.
    if (vfs.link("/mnt/A Directory/back.txt", "/mnt/hard") != error.NotPermitted) return 16;
    if (vfs.symlink("/mnt/soft", "back.txt") != error.NotPermitted) return 17;
    if (vfs.setMode("/mnt/A Directory/back.txt", 0o644) != error.NotPermitted) return 18;
    // The read-only attribute.
    vfs.setMode("/mnt/A Directory/back.txt", 0o555) catch return 19;
    if (vfs.modeOf("/mnt/A Directory/back.txt") != 0o555) return 20;
    vfs.setMode("/mnt/A Directory/back.txt", 0o755) catch return 21;
    if (vfs.modeOf("/mnt/A Directory/back.txt") != 0o755 or vfs.modeOf("/mnt/A Directory") != 0o755) return 22;
    // Times, as FAT keeps them: to two seconds.
    {
        const n = vfs.lookup("/mnt/A Directory/back.txt") orelse return 23;
        defer vfs.release(&n);
        vfs.setTimes(&n, null, 1_796_042_097 * std.time.ns_per_s + 5) catch return 24;
        const m = vfs.metaOf(&n) orelse return 25;
        if (m.mtime != 1_796_042_096 * std.time.ns_per_s or m.nlink != 1 or m.mode != 0o755 or m.ino == 0) return 26;
    }
    if (heldFiles() != 0) return heldFiles();
    const large = largeDirectory();
    if (large != 0) return large;
    const numbered = byNumbers();
    if (numbered != 0) return numbered;
    if (vfs.rmdir("/mnt/A Directory") != error.NotEmpty) return 40;
    vfs.unlink("/mnt/A Directory/back.txt") catch return 41;
    vfs.rmdir("/mnt/A Directory") catch return 42;
    if (!put("/mnt/kept", "kept")) return 43;
    // Unmounted, mounted again read-only: all there, nothing can change.
    fatfs.unmount("/mnt") catch return 44;
    if (vfs.lookup("/mnt/kept") != null) return 45;
    fatfs.mountDevice(&dev, "/mnt", true) catch return 46;
    if (!has("/mnt/kept", "kept") or !has("/mnt/held", "") or vfs.isDirectory("/mnt/A Directory")) return 47;
    if (vfs.create("/mnt/new")) |n| {
        vfs.release(&n);
        return 48;
    } else |e| if (e != error.ReadOnly) return 48;
    if (vfs.mkdir("/mnt/x") != error.ReadOnly or vfs.unlink("/mnt/kept") != error.ReadOnly) return 49;
    const f = vfs.lookup("/mnt/kept") orelse return 50;
    defer vfs.release(&f);
    if (vfs.write(&f, 0, "x") != error.ReadOnly) return 51;
    if (!vfs.spaceAt("/mnt", &sp) or !sp.read_only) return 52;
    return 0;
}

/// `/test/dirobj` on FAT32 (`onFat`: directories held while they are
/// renamed and removed), on a disk in memory mounted at /mnt. 0, 1 to 3
/// for the disk, or 1000 and the program's failing check.
pub fn dirObjects() u32 {
    if (!openDisk()) return 1;
    defer closeDisk();
    fatfs.mountDevice(&dev, "/mnt", false) catch return 2;
    const code = helpers.runProgramArgs("/test/dirobj", &.{ "/test/dirobj", "/mnt", "fat" }, &.{}) orelse 255;
    fatfs.unmount("/mnt") catch return 3;
    return if (code == 0) 0 else 1000 + @as(u32, @truncate(code));
}

var walk_out: [256]u8 = undefined;
var walk_scratch: [256]u8 = undefined;

/// `path` walked, what it found into `w` (the directory the last name is
/// in by its number, `fatfs.DirNumbers`).
fn walked(path: []const u8, w: *vfs.Walked) bool {
    _ = vfs.walk(&walk_out, &walk_scratch, path, false, null, w, false, null) catch return false;
    return w.dir != 0;
}

/// A change is given the directory its walk found by the volume's number
/// of it: made in it where it is after a rename of it and of the one
/// above it; nothing made in one removed, though another directory has
/// its first cluster since, or its path; a file's handle, the place of
/// its entry, not another's once that is taken by a file made after; a
/// directory replaced by a rename is no more.
fn byNumbers() u32 {
    var w: vfs.Walked = undefined;
    var w2: vfs.Walked = undefined;
    vfs.mkdir("/mnt/a") catch return 150;
    vfs.mkdir("/mnt/a/b") catch return 150;
    if (!walked("/mnt/a/b/x", &w) or w.kind != .none) return 151;
    vfs.rename("/mnt/a", "/mnt/c") catch return 152;
    vfs.mkdirWalked("/mnt/a/b/x", &w, 0o755, 0, 0) catch return 153;
    if (!vfs.isDirectory("/mnt/c/b/x") or vfs.isDirectory("/mnt/a/b/x")) return 154;
    vfs.rmdir("/mnt/c/b/x") catch return 155;
    // Removed: a directory made after it has its first cluster (the first
    // free one), another its path; nothing is made through the old one.
    if (!walked("/mnt/c/b/y", &w) or w.kind != .none) return 156;
    vfs.rmdir("/mnt/c/b") catch return 157;
    vfs.mkdir("/mnt/c/reused") catch return 158;
    vfs.mkdir("/mnt/c/b") catch return 158;
    if (vfs.mkdirWalked("/mnt/c/b/y", &w, 0o755, 0, 0) != error.NotFound) return 159;
    if (vfs.isDirectory("/mnt/c/b/y") or vfs.isDirectory("/mnt/c/reused/y")) return 160;
    // A file's place taken by a file made after it was removed: the old
    // handle is not the new file's.
    if (!put("/mnt/c/b/f", "first")) return 161;
    if (!walked("/mnt/c/b/f", &w) or w.kind != .file) return 162;
    vfs.unlink("/mnt/c/b/f") catch return 163;
    if (!put("/mnt/c/b/f", "second")) return 164;
    if (vfs.unlinkWalked("/mnt/c/b/f", &w) != error.Stale) return 165;
    if (!has("/mnt/c/b/f", "second")) return 165;
    // A directory renamed over an empty one: that one is no more.
    if (!walked("/mnt/c/reused/z", &w) or !walked("/mnt/c/b/z", &w2)) return 166;
    vfs.unlink("/mnt/c/b/f") catch return 167;
    vfs.rename("/mnt/c/reused", "/mnt/c/b") catch return 167;
    if (vfs.mkdirWalked("/mnt/c/b/z", &w2, 0o755, 0, 0) != error.NotFound) return 168;
    vfs.mkdirWalked("/mnt/c/reused/z", &w, 0o755, 0, 0) catch return 169;
    if (!vfs.isDirectory("/mnt/c/b/z")) return 169;
    vfs.rmdir("/mnt/c/b/z") catch return 170;
    vfs.rmdir("/mnt/c/b") catch return 170;
    vfs.rmdir("/mnt/c") catch return 170;
    return 0;
}

/// A directory large enough to be indexed (`fat32.Index`): 300 files made
/// and found, in another case too; names not there not found; half of
/// them removed, their room back at once and their names gone; the rest
/// removed and the directory with them (its index given back at the
/// unmount, which `memoryBack` sees).
fn largeDirectory() u32 {
    var path_buf: [64]u8 = undefined;
    vfs.mkdir("/mnt/many") catch return 60;
    for (0..300) |i| if (!put(std.fmt.bufPrint(&path_buf, "/mnt/many/F{d:0>7}.TXT", .{i}) catch return 61, "f")) return 61;
    for (0..300) |i| if (!has(std.fmt.bufPrint(&path_buf, "/mnt/many/f{d:0>7}.txt", .{i}) catch return 62, "f")) return 62;
    if (vfs.lookup("/mnt/many/F0000300.TXT") != null or vfs.lookup("/mnt/many/nothing") != null) return 63;
    const free0 = freeAt("/mnt") orelse return 64;
    for (0..150) |i| vfs.unlink(std.fmt.bufPrint(&path_buf, "/mnt/many/F{d:0>7}.TXT", .{2 * i}) catch return 65) catch return 65;
    if (freeAt("/mnt") != free0 + 150) return 66; // a cluster each, free at once
    for (0..300) |i| {
        const found = vfs.lookup(std.fmt.bufPrint(&path_buf, "/mnt/many/F{d:0>7}.TXT", .{i}) catch return 67);
        if (found) |n| vfs.release(&n);
        if ((found != null) != (i % 2 == 1)) return 67;
    }
    for (0..150) |i| vfs.unlink(std.fmt.bufPrint(&path_buf, "/mnt/many/F{d:0>7}.TXT", .{2 * i + 1}) catch return 68) catch return 68;
    vfs.rmdir("/mnt/many") catch return 69;
    return 0;
}

/// A file removed while held, and one replaced by a rename while held:
/// both read on, the volume is busy, and their room comes back when they
/// are let go.
fn heldFiles() u32 {
    const free0 = freeAt("/mnt") orelse return 30;
    for (&big, 0..) |*x, i| x.* = @truncate(i *% 7);
    if (!put("/mnt/big", &big)) return 31;
    if (!put("/mnt/held", &big)) return 31;
    if (!put("/mnt/new", "")) return 31;
    const gone = vfs.lookup("/mnt/big") orelse return 32;
    var holding_gone = true;
    defer if (holding_gone) vfs.release(&gone);
    const replaced = vfs.lookup("/mnt/held") orelse return 32;
    var holding_replaced = true;
    defer if (holding_replaced) vfs.release(&replaced);
    vfs.unlink("/mnt/big") catch return 33;
    vfs.rename("/mnt/new", "/mnt/held") catch return 33;
    if (vfs.lookup("/mnt/big") != null or !has("/mnt/held", "")) return 34;
    var piece: [8]u8 = undefined;
    for ([_]*const vfs.Node{ &gone, &replaced }) |n| {
        if ((vfs.readChecked(n, 90_000, &piece) catch 0) != 8 or piece[0] != @as(u8, @truncate(90_000 *% 7))) return 35;
        if ((vfs.metaOf(n) orelse return 35).nlink != 0) return 35;
    }
    if ((freeAt("/mnt") orelse 0) + 2 * 200 > free0) return 36; // still held
    if (fatfs.unmount("/mnt") != error.Busy) return 37;
    holding_gone = false;
    vfs.release(&gone);
    holding_replaced = false;
    vfs.release(&replaced);
    if (freeAt("/mnt") != free0) return 38; // their room is back
    return 0;
}

/// The committer writes a file's entry by itself, after `commit_ticks`
/// (shortened for the test), and syncs.
pub fn committer() u32 {
    // Mounted once first, so that the thread the first mount of all
    // starts (the committer) is not counted as this case's, run alone.
    if (!openDisk()) return 1;
    fatfs.mountDevice(&dev, "/mnt", false) catch return 2;
    fatfs.unmount("/mnt") catch return 2;
    closeDisk();
    const before = helpers.footprint();
    if (!openDisk()) return 1;
    defer closeDisk();
    const ticks = fatfs.commit_ticks;
    defer fatfs.commit_ticks = ticks;
    fatfs.mountDevice(&dev, "/mnt", false) catch return 2;
    // 20 ticks from the next change, which is this case's own write: a
    // round of the committer run and waited for first, so that a change
    // or a wait from before is committed now, not after the write. (The
    // commit's timer ran from before the mount, and "not before 10 ticks
    // after the write" then assumed the mount and the write took less
    // than 10 ticks.)
    fatfs.quietCommitter(20);
    const r = committerMounted();
    fatfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    return if (memoryBack(before)) 0 else 99;
}

fn committerMounted() u32 {
    const flushes = disk.flushes.load(.monotonic);
    const t0 = timer.now();
    if (!put("/mnt/a", "by the timer")) return 3;
    var waited: usize = 0;
    while (disk.flushes.load(.monotonic) < flushes + 2) : (waited += 1) {
        if (waited > 300) return 4;
        timer.sleepTicks(1);
    }
    // Not before its time: 20 ticks from the write's change, by the
    // clock. (The loop's count of sleeps is not time.)
    if (timer.now() - t0 < 20) return 5;
    return 0;
}

/// A disk that fails: the change that meets it fails, and every change
/// and sync after it, of every file, however often asked; reads go on;
/// unmounting still lets go, and mounting again (the disk working again)
/// finds what was synced.
pub fn failing() u32 {
    const before = helpers.footprint();
    if (!openDisk()) return 1;
    defer closeDisk();
    fatfs.mountDevice(&dev, "/mnt", false) catch return 2;
    const r = failingMounted();
    disk.fail.store(false, .monotonic);
    fatfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    fatfs.mountDevice(&dev, "/mnt", false) catch return 30;
    const again: u32 = if (!has("/mnt/kept", "synced")) 31 else 0;
    fatfs.unmount("/mnt") catch return 32;
    if (again != 0) return again;
    return if (memoryBack(before)) 0 else 99;
}

fn failingMounted() u32 {
    if (!put("/mnt/kept", "synced")) return 3;
    vfs.syncAt("/mnt") catch return 4;
    const a = vfs.lookup("/mnt/kept") orelse return 5;
    defer vfs.release(&a);
    disk.fail.store(true, .monotonic);
    if (put("/mnt/lost", "never synced") and vfs.syncAt("/mnt") != error.Io) return 6;
    disk.fail.store(false, .monotonic);
    for (0..3) |_| {
        if (vfs.sync(&a, false) != error.Io) return 7;
        if (vfs.syncAt("/mnt") != error.Io) return 8;
    }
    if (vfs.write(&a, 0, "x") != error.Io) return 9;
    if (vfs.mkdir("/mnt/d") != error.Io) return 10;
    if (!has("/mnt/kept", "synced")) return 11;
    if (vfs.syncAll()) return 12;
    return 0;
}

/// The test disk's FAT32 partition through NVMe, read-write: a file of
/// 300 KiB written, synced, there again after an unmount and a mount with
/// the cache emptied, and removed; the files that were there as they were.
pub fn nvme() u32 {
    const before = helpers.footprint();
    const r = nvmeMounted();
    fatfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    _ = pagecache.dropAll();
    return if (helpers.untilFootprint(before)) 0 else 99;
}

fn nvmeMounted() u32 {
    fatfs.mount("nvme0n1p2", "/mnt", false) catch return 1;
    if (!has("/mnt/README.TXT", "Hello from a FAT32 volume.\n")) return 2;
    const free0 = freeAt("/mnt") orelse return 3;
    const data = read_buf[0 .. 60 * 1024];
    for (data, 0..) |*x, i| x.* = @truncate(i *% 11 + 3);
    if (!put("/mnt/data/written by MyOS.bin", data)) return 4;
    vfs.syncAt("/mnt") catch return 5;
    fatfs.unmount("/mnt") catch return 6;
    if (pagecache.dropAll() != 0) return 7; // read again from the disk
    fatfs.mount("nvme0n1p2", "/mnt", false) catch return 8;
    {
        const n = vfs.lookup("/mnt/DATA/WRITTEN BY MYOS.BIN") orelse return 9;
        defer vfs.release(&n);
        if (n.size != data.len) return 10;
        const piece = big[0..4096]; // not on the stack: a disk's read goes deep
        var at: usize = 0;
        while (at < data.len) : (at += piece.len) {
            if ((vfs.readChecked(&n, at, piece) catch return 11) != piece.len) return 11;
            if (!std.mem.eql(u8, piece, data[at..][0..piece.len])) return 12;
        }
    }
    vfs.unlink("/mnt/data/written by MyOS.bin") catch return 13;
    if (freeAt("/mnt") != free0) return 14;
    if (!has("/mnt/notes.txt", "lower case, kept short\n")) return 15;
    return 0;
}

/// The test disk's FAT32 volume mounted at /mnt (read-write), for a
/// program to use; and unmounted again. For `onThread`.
pub fn mountMnt() u32 {
    fatfs.mount("nvme0n1p2", "/mnt", false) catch return 1;
    return 0;
}

pub fn unmountMnt() u32 {
    fatfs.unmount("/mnt") catch return 1;
    return 0;
}
