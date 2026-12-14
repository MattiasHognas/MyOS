//! The kernel cases of myfs mounted (`src/kernel/fs/myfsfs.zig`), on a
//! disk in memory that fails on command and on the test disk's NVMe
//! partition: through the VFS, with the committer, a failing disk and
//! its errors that stick, and threads on several CPUs. Each returns 0 or
//! the number of its first failing check, and leaves the kernel's memory
//! as it found it (the page cache emptied with `dropAll`).

const std = @import("std");
const helpers = @import("helpers.zig");
const kernel_root = @import("root");
const heap = kernel_root.kernel.heap;
const thread = kernel_root.kernel.thread;
const timer = kernel_root.kernel.timer;
const pagecache = kernel_root.kernel.pagecache;
const vfs = kernel_root.kernel.vfs;
const block_device = kernel_root.kernel.block.device;
const BlockDevice = block_device.Device;
const Atomic = std.atomic.Value;

/// myfs volumes in the VFS.
pub const myfsfs = kernel_root.kernel.fs.myfsfs;

/// A disk in memory for myfs's cases, which fails its writes and flushes
/// on command (what a disk that dies does).
const MyfsDisk = struct {
    bytes: []u8 = &.{},
    fail: Atomic(bool) = .init(false),
    writes: Atomic(u64) = .init(0),
    flushes: Atomic(u64) = .init(0),
    /// Writes with Force Unit Access (`fua_ops`), and the number of the
    /// last of them and of the last flush among all its writes and
    /// flushes.
    fua_writes: Atomic(u64) = .init(0),
    calls: Atomic(u64) = .init(0),
    last_fua: Atomic(u64) = .init(0),
    last_flush: Atomic(u64) = .init(0),

    const ops: block_device.Ops = .{ .read = read, .write = write, .flush = flush };
    /// The same disk, writing with Force Unit Access as NVMe does.
    const fua_ops: block_device.Ops = .{ .read = read, .write = write, .flush = flush, .write_fua = writeFua, .write_pages_fua = writePagesFua };

    fn writeFua(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) block_device.Error!void {
        const d: *MyfsDisk = @ptrCast(@alignCast(ctx));
        try write(ctx, lba, count, data);
        _ = d.fua_writes.fetchAdd(1, .monotonic);
        d.last_fua.store(d.calls.fetchAdd(1, .monotonic) + 1, .monotonic);
    }

    fn writePagesFua(ctx: *anyopaque, lba: u64, count: u32, pages: []const *const block_device.Page) block_device.Error!void {
        const d: *MyfsDisk = @ptrCast(@alignCast(ctx));
        for (pages, 0..) |p, i| {
            const k: u32 = @intCast(@min(8, @as(usize, count) - i * 8));
            try write(ctx, lba + i * 8, k, p[0 .. @as(usize, k) * 512]);
        }
        _ = d.fua_writes.fetchAdd(1, .monotonic);
        d.last_fua.store(d.calls.fetchAdd(1, .monotonic) + 1, .monotonic);
    }

    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) block_device.Error!void {
        const d: *MyfsDisk = @ptrCast(@alignCast(ctx));
        @memcpy(buf, d.bytes[@intCast(lba * 512)..][0 .. @as(usize, count) * 512]);
    }

    fn write(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) block_device.Error!void {
        const d: *MyfsDisk = @ptrCast(@alignCast(ctx));
        if (d.fail.load(.monotonic)) return error.Io;
        _ = d.writes.fetchAdd(1, .monotonic);
        @memcpy(d.bytes[@intCast(lba * 512)..][0 .. @as(usize, count) * 512], data);
    }

    fn flush(ctx: *anyopaque) block_device.Error!void {
        const d: *MyfsDisk = @ptrCast(@alignCast(ctx));
        if (d.fail.load(.monotonic)) return error.Io;
        _ = d.flushes.fetchAdd(1, .monotonic);
        d.last_flush.store(d.calls.fetchAdd(1, .monotonic) + 1, .monotonic);
    }
};

var disk: MyfsDisk = .{};
/// (Also `image_cases.zig`'s, for the top layer of an overlay.)
pub var dev: BlockDevice = undefined;

/// A disk in memory of `mib` MiB with a new myfs volume on it; false if
/// there is no memory.
pub fn openDisk(mib: usize) bool {
    const bytes = heap.allocator.alloc(u8, mib << 20) catch return false;
    @memset(bytes, 0);
    disk = .{ .bytes = bytes };
    dev = .{ .name = "myfstest", .block_size = 512, .blocks = bytes.len / 512, .ctx = &disk, .ops = &MyfsDisk.ops };
    myfsfs.makeVolume(&dev) catch {
        heap.allocator.free(bytes);
        return false;
    };
    return true;
}

pub fn closeDisk() void {
    heap.allocator.free(disk.bytes);
    disk.bytes = &.{};
}

/// The disk in memory freed, the page cache emptied, and the kernel's
/// memory as `before`.
fn memoryBack(before: helpers.Footprint) bool {
    closeDisk(); // (again in the caller's `defer`: nothing then)
    const left = pagecache.dropAll();
    if (left == 0 and helpers.untilFootprint(before)) return true;
    const now = helpers.footprint();
    kernel_root.print("  myfs: {d} cached pages left; pages {d} -> {d}, heap bytes {d} -> {d}, stacks {d} -> {d}\n", .{ left, before.pages, now.pages, before.heap_bytes, now.heap_bytes, before.stacks, now.stacks });
    return false;
}

/// Make (or empty) the file at `path` and write `data` to it through the
/// VFS.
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
var names: [512]u8 = undefined;

fn has(path: []const u8, want: []const u8) bool {
    const got = helpers.vfsContents(path, &read_buf, 4096) orelse return false;
    return std.mem.eql(u8, got, want);
}

/// myfs on a disk in memory, mounted at /mnt and used through the VFS:
/// files written and read, directories, a rename over a file, both kinds
/// of links, metadata with nanoseconds, listings with inode numbers; a
/// file whose last name goes while it is held, which reads on and gives
/// its room back when let go; busy while a node is held; unmounted (a
/// commit), mounted again read-only with everything there and nothing
/// to be changed; then the kernel's memory as before.
pub fn memory() u32 {
    const before = helpers.footprint();
    if (!openDisk(8)) return 1;
    defer closeDisk();
    const r = memoryMounted();
    myfsfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    return if (memoryBack(before)) 0 else 99;
}

/// (In steps, each a function of its own: the directory of many names
/// goes deep into the volume's tree, and is not made under what the
/// other steps keep.)
fn memoryMounted() u32 {
    const first = memoryFirst();
    if (first != 0) return first;
    const many = manyListed();
    if (many != 0) return 300 + many;
    return memoryRest();
}

fn memoryFirst() u32 {
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 2;
    if (myfsfs.mountDevice(&dev, "/media", false) != error.Busy) return 3;
    if (!std.mem.eql(u8, helpers.vfsListing("/mnt", &names), "")) return 4;
    vfs.mkdir("/mnt/d") catch return 5;
    if (vfs.mkdir("/mnt/d") != error.Exists or !vfs.isDirectory("/mnt/d")) return 6;
    if (!put("/mnt/d/f", "hello, myfs")) return 7;
    if (!has("/mnt/d/f", "hello, myfs")) return 8;
    if (!put("/mnt/d/g", "old")) return 9;
    // A rename over a file: the new name, whole, and no old one.
    vfs.rename("/mnt/d/g", "/mnt/d/h") catch return 10;
    vfs.link("/mnt/d/f", "/mnt/d/g") catch return 11;
    vfs.rename("/mnt/d/h", "/mnt/d/g") catch return 12;
    if (!has("/mnt/d/g", "old") or vfs.lookup("/mnt/d/h") != null) return 13;
    if (!has("/mnt/d/f", "hello, myfs")) return 14;
    vfs.link("/mnt/d/f", "/mnt/d/f2") catch return 15;
    vfs.symlink("/mnt/l", "d/f") catch return 16;
    var target: [16]u8 = undefined;
    if (vfs.readLink("/mnt/l", &target) != 3 or !std.mem.eql(u8, target[0..3], "d/f")) return 17;
    if (std.mem.count(u8, helpers.vfsListing("/mnt/d", &names), "|") != 2) return 18;
    // Metadata: the two names are one inode; times with nanoseconds.
    {
        const a = vfs.lookup("/mnt/d/f") orelse return 19;
        defer vfs.release(&a);
        const b = vfs.lookup("/mnt/d/f2") orelse return 20;
        defer vfs.release(&b);
        if (vfs.inoOf(&a) != vfs.inoOf(&b)) return 21;
        const m = vfs.metaOf(&a) orelse return 22;
        if (m.nlink != 2 or m.mode != 0o644 or m.ino != vfs.inoOf(&a)) return 23;
        vfs.setTimes(&a, 1_000_000_007, 2_000_000_009) catch return 24;
        const t = vfs.metaOf(&b) orelse return 25;
        if (t.atime != 1_000_000_007 or t.mtime != 2_000_000_009) return 26;
        vfs.setNodeMode(&a, 0o4750) catch return 27;
        vfs.setNodeOwner(&a, 1000, 50, false) catch return 28;
        const u = vfs.metaOf(&b) orelse return 29;
        if (u.mode != 0o4750 or u.uid != 1000 or u.gid != 50) return 30;
        // As `fchown` makes it: the bit goes in the same change.
        vfs.setNodeOwner(&a, 1001, null, true) catch return 28;
        const k = vfs.metaOf(&b) orelse return 29;
        if (k.mode != 0o750 or k.uid != 1001 or k.gid != 50) return 30;
        vfs.setNodeMode(&a, 0o4750) catch return 27;
        vfs.setNodeOwner(&a, 1000, null, false) catch return 28;
    }
    // The inode cache: one for every volume, of the size the machine's
    // memory gives (one for all volumes), the inodes just made
    // and looked at in it.
    {
        const ic = myfsfs.icacheOf("/mnt") orelse return 56;
        if (ic.slots != ic.want or ic.held == 0 or ic.held > ic.slots) return 57;
    }
    var dm: vfs.Meta = undefined;
    if (!vfs.metaAt("/mnt/d", &dm) or dm.nlink != 2 or dm.mode != 0o755 or dm.ino == 0) return 31;
    if (!vfs.metaAt("/mnt", &dm) or dm.nlink != 3) return 32;
    // Listed with their inode numbers.
    {
        var cookie: u64 = 0;
        var found: usize = 0;
        while (vfs.next("/mnt/d", &cookie, &names)) |e| {
            if (e.ino == 0) return 33;
            found += 1;
        }
        if (found != 3) return 34;
    }
    return 0;
}

fn memoryRest() u32 {
    if (orphan() != 0) return orphan();
    // Paths looked up before follow what changes (`myfsfs.resolveCached`).
    const followed = helpers.namesFollowChanges();
    if (followed != 0) return 200 + followed;
    const made_as = createdAs("/mnt/made-as");
    if (made_as != 0) return 400 + made_as;
    const made_after = createdAs("/tmp/myfs-made-as"); // tmpfs: made, then given them
    if (made_after != 0) return 410 + made_after;
    const made_dir = madeDir("/mnt/made-dir");
    if (made_dir != 0) return 420 + made_dir;
    const made_dir_after = madeDir("/tmp/myfs-made-dir"); // tmpfs: made with them
    if (made_dir_after != 0) return 430 + made_dir_after;
    const made_node = madeNode("/mnt/made-node");
    if (made_node != 0) return 440 + made_node;
    const made_node_after = madeNode("/tmp/myfs-made-node"); // tmpfs: made with them
    if (made_node_after != 0) return 450 + made_node_after;
    vfs.unlink("/mnt/l") catch return 46;
    // Unmounted: committed. Mounted again read-only: all there, nothing
    // can be changed.
    myfsfs.unmount("/mnt") catch return 47;
    if (vfs.lookup("/mnt/d/f") != null) return 48;
    myfsfs.mountDevice(&dev, "/mnt", true) catch return 49;
    if (!has("/mnt/d/g", "old") or !has("/mnt/d/f2", "hello, myfs")) return 50;
    if (vfs.lookup("/mnt/l") != null or vfs.lookup("/mnt/big") != null) return 51;
    if (vfs.create("/mnt/new")) |n| {
        vfs.release(&n);
        return 52;
    } else |e| if (e != error.ReadOnly) return 52;
    if (vfs.mkdir("/mnt/x") != error.ReadOnly) return 53;
    const f = vfs.lookup("/mnt/d/g") orelse return 54;
    defer vfs.release(&f);
    if (vfs.write(&f, 0, "x") != error.ReadOnly) return 55;
    return 0;
}

/// `vfs.createAs` gives a new file its mode and owner, as `open` with
/// `O_CREAT` does: in the same change where the filesystem makes it so
/// (myfs), else after; never to a file that is there. 0, else what failed.
fn createdAs(path: []const u8) u32 {
    const as: vfs.Made = .{ .mode = 0o640, .uid = 1234, .gid = 567 };
    const node = vfs.createAs(path, null, as) catch return 1;
    vfs.release(&node);
    if (vfs.modeOf(path) != 0o640) return 2;
    const owner = vfs.ownerOf(path) orelse return 3;
    if (owner[0] != 1234 or owner[1] != 567) return 4;
    if (vfs.createAs(path, null, .{ .mode = 0o600, .uid = 1, .gid = 1 })) |again| {
        vfs.release(&again);
        return 5;
    } else |e| if (e != error.Exists) return 5;
    if (vfs.modeOf(path) != 0o640) return 6; // what is there is left as it is
    vfs.unlink(path) catch return 7;
    return 0;
}

/// `vfs.mkdirWalked` gives a new directory its mode and owner, in the
/// one change where the filesystem makes it, as Linux makes an inode
/// with them; never to a directory that is there. 0, else what failed.
fn madeDir(path: []const u8) u32 {
    vfs.mkdirWalked(path, null, 0o750, 1234, 567) catch return 1;
    if (vfs.modeOf(path) != 0o750) return 2;
    const owner = vfs.ownerOf(path) orelse return 3;
    if (owner[0] != 1234 or owner[1] != 567) return 4;
    // It is there: making it again is refused, and what is there is left.
    if (vfs.mkdirWalked(path, null, 0o600, 1, 1) != error.Exists) return 5;
    if (vfs.modeOf(path) != 0o750) return 6;
    vfs.rmdir(path) catch return 7;
    return 0;
}

/// `vfs.makeFifoWalked` gives a new FIFO its mode and owner and group,
/// in the one change where the filesystem makes it, as Linux makes an
/// inode with them; never to a FIFO that is there. `id` is a test pipe
/// number, below `devices.Special`'s limit and never opened. 0, else what
/// failed.
fn madeNode(path: []const u8) u32 {
    const id: u64 = 0x1234_5678;
    vfs.makeFifoWalked(path, null, id, 0o620, 1234, 567) catch return 1;
    if (vfs.modeOf(path) != 0o620) return 2;
    const owner = vfs.ownerOf(path) orelse return 3;
    if (owner[0] != 1234 or owner[1] != 567) return 4;
    // It is there: making it again is refused, and what is there is left.
    if (vfs.makeFifoWalked(path, null, id, 0o600, 1, 1) != error.Exists) return 5;
    if (vfs.modeOf(path) != 0o620) return 6;
    vfs.unlink(path) catch return 7;
    return 0;
}

/// A directory of 400 names, over several leaves of the volume's tree,
/// listed by myfs's own `list` in batches and stages of each size as
/// `next` lists it (`helpers.listsInBatches`); then taken away again.
/// 0, else what failed.
fn manyListed() u32 {
    vfs.mkdir("/mnt/many") catch return 1;
    var path: [32]u8 = undefined;
    for (0..400) |i| {
        const p = std.fmt.bufPrint(&path, "/mnt/many/entry-{d:0>4}", .{i}) catch return 2;
        const n = vfs.create(p) catch return 3;
        vfs.release(&n);
    }
    var count: usize = 0;
    const r = helpers.listsInBatches("/mnt/many", &count);
    if (r != 0) return 10 + r;
    if (count != 400) return 4;
    for (0..400) |i| {
        const p = std.fmt.bufPrint(&path, "/mnt/many/entry-{d:0>4}", .{i}) catch return 5;
        vfs.unlink(p) catch return 6;
    }
    vfs.rmdir("/mnt/many") catch return 7;
    return 0;
}

/// A link's target is kept in the volume's tree where it is short
/// enough (`myfs.format.INLINE_LINK_MAX`), and in a block where it is
/// not: links of 1, 255 and 256 bytes made, the volume mounted again,
/// and each read with nothing of the volume in memory but what a look
/// at a file beside them brought: the short ones ask the disk for
/// nothing, the long one for its block. Then the shortest and the
/// longest changed for each other by `unlink` and `symlink`, and the
/// same of them after another mount. Then the kernel's memory as
/// before.
pub fn linkTargets() u32 {
    const before = helpers.footprint();
    if (!openDisk(8)) return 1;
    defer closeDisk();
    const r = linkTargetsMounted();
    myfsfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    return if (memoryBack(before)) 0 else 99;
}

/// The longest target kept in the tree (myfs's `format.INLINE_LINK_MAX`).
const LINK_EDGE = 255;
var link_long: [LINK_EDGE + 1]u8 = undefined;
var link_back: [LINK_EDGE + 2]u8 = undefined;

/// (In steps with the mounts between them, as `cachedReadsMounted`.)
fn linkTargetsMounted() u32 {
    if (!mountMnt()) return 2;
    if (!linksMake()) return 3;
    if (!unmountOk()) return 4;
    if (!mountMnt()) return 5;
    const first = linksRead("/mnt/s", "/mnt/l");
    if (first != 0) return 10 + first;
    if (!linksSwap()) return 6;
    if (!unmountOk()) return 7;
    if (!mountMnt()) return 8;
    const second = linksRead("/mnt/l", "/mnt/s");
    return if (second != 0) 20 + second else 0;
}

noinline fn linksMake() bool {
    for (&link_long, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));
    if (!put("/mnt/f", "x")) return false;
    // A file of 400 KiB, on the volume before the links are made: the
    // long link's block then lies past what the device reads ahead of
    // the mount's first reads (the superblocks and the maps, one after
    // the other), and just before the tree's leaf, not after it.
    if (!put("/mnt/pad", &big)) return false;
    vfs.syncAt("/mnt") catch return false;
    vfs.symlink("/mnt/s", "f") catch return false;
    vfs.symlink("/mnt/m", link_long[0..LINK_EDGE]) catch return false;
    vfs.symlink("/mnt/l", &link_long) catch return false;
    return true;
}

noinline fn linksSwap() bool {
    vfs.unlink("/mnt/s") catch return false;
    vfs.unlink("/mnt/l") catch return false;
    vfs.symlink("/mnt/s", &link_long) catch return false;
    vfs.symlink("/mnt/l", "f") catch return false;
    return true;
}

/// The links read from a volume just mounted: `short` (to "f") and
/// "/mnt/m" (255 bytes) without a read of the disk, `long` (256 bytes)
/// with one. 0, or the check that failed.
noinline fn linksRead(short: []const u8, long: []const u8) u32 {
    // The file beside them looked at: the leaf of the tree with their
    // inodes is in memory from here on (the volume is a few items).
    const node = vfs.lookup("/mnt/f") orelse return 1;
    defer vfs.release(&node);
    const obj = myfsfs.deviceObjectOfNode(&node);
    const asked = pagecache.askedOf(obj);
    if (vfs.readLink(short, &link_back) != 1 or link_back[0] != 'f') return 2;
    if (vfs.readLink("/mnt/m", &link_back) != LINK_EDGE) return 3;
    if (!std.mem.eql(u8, link_back[0..LINK_EDGE], link_long[0..LINK_EDGE])) return 4;
    if (pagecache.askedOf(obj) != asked) return 5;
    if (vfs.readLink(long, &link_back) != LINK_EDGE + 1) return 6;
    if (!std.mem.eql(u8, link_back[0 .. LINK_EDGE + 1], &link_long)) return 7;
    if (pagecache.askedOf(obj) == asked) return 8;
    return 0;
}

/// A file that is read has its pages in the cache, as the file's own
/// (`filemap.zig`, "Files that are only read"): the first read fills
/// them from the volume, once each, and the volume's blocks they came
/// from are not kept as the device's pages too; a second read reads
/// nothing from anywhere; a write shows in the next read and is on the
/// volume after a remount; a file cut short reads short; a file removed
/// takes its pages with it. Then the kernel's memory as before.
pub fn cachedReads() u32 {
    const before = helpers.footprint();
    if (!openDisk(8)) return 1;
    defer closeDisk();
    const r = cachedReadsMounted();
    myfsfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    return if (memoryBack(before)) 0 else 99;
}

/// The file at `path` read whole, `chunk` bytes a call, into `out`; how
/// many bytes, or null.
fn readWhole(path: []const u8, out: []u8, chunk: usize) ?usize {
    const node = vfs.lookup(path) orelse return null;
    defer vfs.release(&node);
    var done: usize = 0;
    while (done < out.len) {
        const n = vfs.read(&node, done, out[done..][0..@min(chunk, out.len - done)]);
        if (n == 0) break;
        done += n;
    }
    return done;
}

var big_back: [40 * 4096 + 512]u8 = undefined;

const CACHED_PAGES = 40;
const CACHED_SIZE = CACHED_PAGES * 4096 + 100; // (a last page in part)

noinline fn mountMnt() bool {
    myfsfs.mountDevice(&dev, "/mnt", false) catch return false;
    return true;
}

noinline fn unmountOk() bool {
    myfsfs.unmount("/mnt") catch return false;
    return true;
}

/// (In steps, each a function of its own, with the mounts between them
/// made from here: a mount is among the deepest paths of a kernel stack,
/// and a step's frame is not to lie under it.)
fn cachedReadsMounted() u32 {
    if (!mountMnt()) return 2;
    if (!cachedMake()) return 3;
    // Mounted again: nothing of it is in memory.
    if (!unmountOk()) return 4;
    if (!mountMnt()) return 5;
    const first = cachedFirstReads();
    if (first != 0) return first;
    if (!unmountOk()) return 18;
    if (!mountMnt()) return 19;
    return cachedAfterRemount();
}

noinline fn cachedMake() bool {
    for (big[0..CACHED_SIZE], 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 11));
    return put("/mnt/big", big[0..CACHED_SIZE]);
}

/// The pages of the file object of `node` (a file of a myfs volume) and
/// of its volume's device, in the cache, and how many of each were asked
/// of their backing (`pagecache.askedOf`): the case's own objects,
/// whatever other objects the cache fills or drops meanwhile (its
/// counts in `pagecache.stats` are every object's).
const OwnPages = struct { file: usize, file_asked: u64, device: usize, device_asked: u64 };

fn ownPages(node: *const vfs.Node) ?OwnPages {
    const dev_obj = myfsfs.deviceObjectOfNode(node);
    var own: OwnPages = .{ .file = 0, .file_asked = 0, .device = pagecache.pagesOf(dev_obj), .device_asked = pagecache.askedOf(dev_obj) };
    if (myfsfs.objectPagesOf(node)) |o| {
        own.file = o.pages;
        own.file_asked = o.asked;
    }
    return own;
}

noinline fn cachedFirstReads() u32 {
    const SIZE = CACHED_SIZE;
    const node = vfs.lookup("/mnt/big") orelse return 6;
    defer vfs.release(&node);
    const s0 = ownPages(&node) orelse return 6;
    // The first read, 3000 bytes a call: every page of the file filled
    // once, and the file's pages are what stays (41 of them); the
    // volume's data blocks do not stay as the device's pages as well
    // (some of its tree and maps do).
    if (readWhole("/mnt/big", &big_back, 3000) != SIZE) return 6;
    if (!std.mem.eql(u8, big_back[0..SIZE], big[0..SIZE])) return 7;
    const s1 = ownPages(&node) orelse return 8;
    if (s0.file != 0 or s1.file != CACHED_PAGES + 1) return 8;
    if (s1.file_asked == s0.file_asked) return 9;
    if (s1.device -| s0.device >= 2 * CACHED_PAGES) return 10;

    // Again, other sizes: nothing is read from the volume or the disk.
    @memset(&big_back, 0);
    if (readWhole("/mnt/big", &big_back, 64 * 1024) != SIZE) return 11;
    if (!std.mem.eql(u8, big_back[0..SIZE], big[0..SIZE])) return 12;
    const s2 = ownPages(&node) orelse return 13;
    if (s2.file_asked != s1.file_asked or s2.device_asked != s1.device_asked) return 13;

    // A write shows in the next read, and reaches the volume (looked at
    // after the remount).
    {
        const opened = vfs.lookup("/mnt/big") orelse return 14;
        defer vfs.release(&opened);
        if ((vfs.write(&opened, 3 * 4096 + 7, "written over") catch return 15) != 12) return 15;
    }
    @memcpy(big[3 * 4096 + 7 ..][0..12], "written over");
    if (readWhole("/mnt/big", &big_back, 4096) != SIZE) return 16;
    if (!std.mem.eql(u8, big_back[0..SIZE], big[0..SIZE])) return 17;
    return 0;
}

noinline fn cachedAfterRemount() u32 {
    const SIZE = CACHED_SIZE;
    if (readWhole("/mnt/big", &big_back, 5000) != SIZE) return 20;
    if (!std.mem.eql(u8, big_back[0..SIZE], big[0..SIZE])) return 21;

    // Cut short: it reads short, and grown again the rest is zeroes, not
    // what the pages held.
    {
        const node = vfs.lookup("/mnt/big") orelse return 22;
        defer vfs.release(&node);
        vfs.truncate(&node, 5 * 4096 + 10) catch return 23;
        if (readWhole("/mnt/big", &big_back, 4096) != 5 * 4096 + 10) return 24;
        vfs.truncate(&node, 7 * 4096) catch return 25;
    }
    if (readWhole("/mnt/big", &big_back, 4096) != 7 * 4096) return 26;
    if (!std.mem.eql(u8, big_back[0 .. 5 * 4096 + 10], big[0 .. 5 * 4096 + 10])) return 27;
    for (big_back[5 * 4096 + 10 .. 7 * 4096]) |b| if (b != 0) return 28;

    // Removed: its object goes, its pages with it (counted as the
    // volume's files' pages, `myfsfs.filePagesOf`, which a page left in
    // the cache by an object that has gone stays in; the cache's count of
    // files' pages is every file's).
    const with = blk: {
        const node = vfs.lookup("/mnt/big") orelse return 31;
        defer vfs.release(&node);
        const own = ownPages(&node) orelse return 31;
        if (own.file < 7) return 31;
        const objects = myfsfs.objectCountOf("/mnt") orelse return 31;
        const pages = myfsfs.filePagesOf("/mnt") orelse return 31;
        if (pages < own.file) return 31;
        break :blk .{ .objects = objects, .pages = pages, .own = own.file };
    };
    vfs.unlink("/mnt/big") catch return 29;
    if (vfs.lookup("/mnt/big") != null) return 30;
    // (Let go of by the releaser thread, a moment later.)
    var tries: usize = 0;
    while ((myfsfs.objectCountOf("/mnt") orelse return 32) + 1 > with.objects) : (tries += 1) {
        if (tries == 200) return 32;
        timer.sleepTicks(1);
    }
    // (Its pages go after it is off the volume's list.)
    tries = 0;
    while ((myfsfs.filePagesOf("/mnt") orelse return 33) + with.own > with.pages) : (tries += 1) {
        if (tries == 200) return 33;
        timer.sleepTicks(1);
    }
    return 0;
}

var big: [100 * 4096]u8 = undefined;

/// The last name of a held file goes: an orphan, read on, committed so,
/// and freed when let go.
fn orphan() u32 {
    var sp: vfs.Space = undefined;
    if (!vfs.spaceAt("/mnt", &sp) or sp.magic != myfsfs.MAGIC or sp.read_only) return 35;
    const free0 = sp.free;
    for (&big, 0..) |*x, i| x.* = @truncate(i *% 7);
    if (!put("/mnt/big", &big)) return 37;
    const held = vfs.lookup("/mnt/big") orelse return 38;
    var holding = true;
    defer if (holding) vfs.release(&held);
    vfs.unlink("/mnt/big") catch return 39;
    if (vfs.lookup("/mnt/big") != null) return 40;
    var piece: [8]u8 = undefined;
    if ((vfs.readChecked(&held, 300_000, &piece) catch 0) != 8 or piece[0] != @as(u8, @truncate(300_000 *% 7))) return 41;
    _ = vfs.spaceAt("/mnt", &sp);
    if (sp.free + 90 > free0) return 42; // still held
    if (myfsfs.unmount("/mnt") != error.Busy) return 43;
    vfs.sync(&held, false) catch return 44; // committed as an orphan
    holding = false;
    vfs.release(&held);
    _ = vfs.spaceAt("/mnt", &sp);
    if (sp.free + 4 < free0) return 45; // its room is back
    return 0;
}

/// Files held open with no name when the power goes, enough that
/// freeing them empties leaves of the tree and merges what is left.
const LEFT = 240;
var left_nodes: [LEFT]vfs.Node = undefined;
const LEFT_BYTES = 2 * 4096;

/// What a crash leaves on the orphan list is freed by the next mount: a
/// volume with `LEFT` files open and unlinked, committed so, its disk
/// kept as it is then (the power cut), and mounted from that with
/// nothing of it in a cache. The mount has the committer free them
/// (`myfsfs.orphansAtMount`) and waits: the room is back when it
/// returns. Freeing goes deep (blocks dropped, nodes merged and read
/// cold); the suite's check of the kernel stack's peak covers the
/// committer's stack too. For `onThread`: 0, or the check that failed.
pub fn crashOrphans() u32 {
    if (!openDisk(8)) return 1;
    left_mounted = false;
    const code = crashOrphansOn();
    // Whatever failed, nothing of the volume is left behind: a volume
    // still mounted has pages to write and a committer's round to come,
    // and its disk is this case's memory. If it cannot be unmounted, the
    // disk stays (lost to the run, which has failed).
    if (left_mounted) {
        myfsfs.unmount("/mnt") catch return if (code != 0) code else 28;
    }
    closeDisk();
    return code;
}

/// Whether `crashOrphansOn` has its volume mounted at /mnt.
var left_mounted = false;

fn leftMount() bool {
    myfsfs.mountDevice(&dev, "/mnt", false) catch return false;
    left_mounted = true;
    return true;
}

fn leftUnmount() bool {
    myfsfs.unmount("/mnt") catch return false;
    left_mounted = false;
    return true;
}

noinline fn crashOrphansOn() u32 {
    if (!leftMount()) return 2;
    var sp: vfs.Space = undefined;
    if (!vfs.spaceAt("/mnt", &sp)) return 3;
    const free0 = sp.free;
    var code: u32 = 0;
    const cut = leaveOrphans(&code) orelse return code;
    defer heap.allocator.free(cut);
    // The orderly way: closed, so freed, by the last close itself.
    _ = vfs.spaceAt("/mnt", &sp);
    if (sp.free + LEFT < free0) return 20;
    if (!leftUnmount()) return 21;
    // The power cut: the disk as the commit with the orphans left it.
    @memcpy(disk.bytes, cut);
    _ = pagecache.dropAll();
    if (!leftMount()) return 22;
    const ok = vfs.spaceAt("/mnt", &sp);
    const free1 = sp.free;
    if (!leftUnmount()) return 23;
    if (!ok or free1 + 32 < free0) return 24; // their room is back
    // And nothing is left of them for the next mount.
    _ = pagecache.dropAll();
    if (!leftMount()) return 25;
    _ = vfs.spaceAt("/mnt", &sp);
    if (!leftUnmount()) return 26;
    if (sp.free + 32 < free0) return 27;
    return 0;
}

/// For `crashOrphans`: the files made, opened and unlinked on `/mnt`,
/// that committed, and the disk's bytes then (the caller's to free);
/// the files closed again. Null, and the check that failed in `code`.
noinline fn leaveOrphans(code: *u32) ?[]u8 {
    var n: usize = 0;
    defer for (left_nodes[0..n]) |*node| vfs.release(node);
    for (0..LEFT) |i| {
        var name: [24]u8 = undefined;
        const path = std.fmt.bufPrint(&name, "/mnt/left{d}", .{i}) catch unreachable;
        if (!put(path, big[0..LEFT_BYTES])) return leftFailed(code, 10);
        left_nodes[n] = vfs.lookup(path) orelse return leftFailed(code, 11);
        n += 1;
        vfs.unlink(path) catch return leftFailed(code, 12);
    }
    vfs.syncAt("/mnt") catch return leftFailed(code, 13);
    return heap.allocator.dupe(u8, disk.bytes) catch leftFailed(code, 14);
}

fn leftFailed(code: *u32, check: u32) ?[]u8 {
    code.* = check;
    return null;
}

/// Files unlinked while open, closed in a row: enough of them that the
/// volume has no room for `ROOM_FILL` while they are held.
const CLOSED = 100;
const CLOSED_BYTES = 12 * 4096;
/// What is written once they are closed, in blocks: more than the
/// volume has free while they are held.
const ROOM_FILL = 1000;

/// A file unlinked while open gives its room back at its last close, not
/// some time after it: `statfs` shows the room when the close returns,
/// and a write can use it. Whatever the descriptors did: only looked the
/// file up (the file's pages are then the volume's alone, let go of at
/// the unlink and on their way out through the releaser, which on one
/// CPU has not run by the close), read through it before the unlink, or
/// after it. Nothing here waits for the releaser between the closes and
/// the count. For `onThread`: 0, or the check that failed (and 100 for
/// each way of holding before the one that failed).
pub fn roomAtClose() u32 {
    const before = helpers.footprint();
    if (!openDisk(8)) return 1;
    defer closeDisk();
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 2;
    var r: u32 = 0;
    for ([_]Held{ .looked_up, .read_before, .read_after }, 0..) |how, round| {
        r = roomAtCloseOf(how);
        if (r != 0) {
            r += 100 * @as(u32, @intCast(round));
            break;
        }
    }
    myfsfs.unmount("/mnt") catch return if (r != 0) r else 98;
    if (r != 0) return r;
    return if (memoryBack(before)) 0 else 99;
}

/// What a descriptor of `roomAtClose` did with its file.
const Held = enum { looked_up, read_before, read_after };

noinline fn roomAtCloseOf(how: Held) u32 {
    var sp: vfs.Space = undefined;
    if (!vfs.spaceAt("/mnt", &sp)) return 3;
    const free0 = sp.free;
    @memset(big[0..CLOSED_BYTES], 0x6B);
    var n: usize = 0;
    var failed: u32 = 0;
    for (0..CLOSED) |i| {
        var name: [24]u8 = undefined;
        const path = std.fmt.bufPrint(&name, "/mnt/held{d}", .{i}) catch unreachable;
        if (!put(path, big[0..CLOSED_BYTES])) {
            failed = 4;
            break;
        }
        left_nodes[n] = vfs.lookup(path) orelse {
            failed = 5;
            break;
        };
        n += 1;
    }
    // In the volume, so that their room is blocks of it (not pages yet
    // to be written back).
    if (failed == 0) vfs.syncAt("/mnt") catch {
        failed = 6;
    };
    var piece: [8]u8 = undefined;
    if (failed == 0) for (left_nodes[0..n], 0..) |*node, i| {
        var name: [24]u8 = undefined;
        const path = std.fmt.bufPrint(&name, "/mnt/held{d}", .{i}) catch unreachable;
        if (how == .read_before and vfs.read(node, 4096, &piece) != piece.len) failed = 7;
        vfs.unlink(path) catch {
            failed = 8;
        };
        if (how == .read_after and vfs.read(node, 4096, &piece) != piece.len) failed = 9;
        if (failed != 0) break;
    };
    if (failed == 0) {
        _ = vfs.spaceAt("/mnt", &sp);
        if (sp.free >= ROOM_FILL or sp.free + CLOSED * (CLOSED_BYTES / 4096) > free0 + 32) failed = 10; // held
    }
    // The last closes, and at once:
    for (left_nodes[0..n]) |*node| vfs.release(node);
    if (failed != 0) return failed;
    _ = vfs.spaceAt("/mnt", &sp);
    if (sp.free + 32 < free0) return 11; // the room is back
    // And a write can use it.
    const fill = vfs.create("/mnt/fill") catch return 12;
    var written: usize = 0;
    while (written < ROOM_FILL * 4096) : (written += big.len) {
        if ((vfs.write(&fill, written, &big) catch 0) != big.len) break;
    }
    const synced = vfs.sync(&fill, false);
    vfs.release(&fill);
    if (written < ROOM_FILL * 4096) return 13;
    synced catch return 14;
    vfs.unlink("/mnt/fill") catch return 15;
    _ = vfs.spaceAt("/mnt", &sp);
    if (sp.free + 32 < free0) return 16;
    return 0;
}

/// The committer: a change is committed by itself, after `commit_ticks`
/// (shortened for the test), and at once when much is waiting
/// (`much_blocks`, lowered).
pub fn committer() u32 {
    // Mounted once first, so that the threads the first mount of all
    // starts (the committer's) are not counted as this case's, run alone.
    if (!openDisk(8)) return 1;
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 2;
    myfsfs.unmount("/mnt") catch return 2;
    closeDisk();
    const before = helpers.footprint();
    if (!openDisk(8)) return 1;
    defer closeDisk();
    const ticks = myfsfs.commit_ticks;
    const much = myfsfs.much_blocks;
    defer {
        myfsfs.commit_ticks = ticks;
        myfsfs.much_blocks = much;
    }
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 2;
    // 20 ticks from the next change, which is this case's own write: a
    // round of the committer run and waited for first (the mount's
    // changes, and a wait begun with the time there was before). The
    // commit's timer ran from before the mount, and "not before 10 ticks
    // after the write" then assumed the mount and the write took less
    // than 10 ticks.
    myfsfs.quietCommitter(20);
    const r = committerMounted();
    myfsfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    return if (memoryBack(before)) 0 else 99;
}

/// `fsync` on a disk that writes with Force Unit Access: the file's data
/// and the tree, one flush, and after it the superblock written with
/// Force Unit Access, with no second flush (`Volume.commit`, through the
/// page cache's `syncDurable`).
pub fn fuaCommit() u32 {
    const before = helpers.footprint();
    if (!openDisk(8)) return 1;
    defer closeDisk();
    dev.ops = &MyfsDisk.fua_ops;
    // No commit by the committer in the middle.
    const ticks = myfsfs.commit_ticks;
    defer myfsfs.commit_ticks = ticks;
    myfsfs.setCommitTicks(100 * timer.HZ);
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 2;
    const r = fuaCommitMounted();
    myfsfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    return if (memoryBack(before)) 0 else 99;
}

fn fuaCommitMounted() u32 {
    if (!put("/mnt/a", "synced")) return 3;
    const node = vfs.lookup("/mnt/a") orelse return 4;
    defer vfs.release(&node);
    for (0..3) |round| {
        const flushes = disk.flushes.load(.monotonic);
        const fua = disk.fua_writes.load(.monotonic);
        if ((vfs.write(&node, 6 + round, "x") catch return 5) != 1) return 5;
        vfs.sync(&node, false) catch return 6;
        if (disk.flushes.load(.monotonic) != flushes + 1) return 7;
        if (disk.fua_writes.load(.monotonic) != fua + 1) return 8;
        if (disk.last_fua.load(.monotonic) < disk.last_flush.load(.monotonic)) return 9;
    }
    // Nothing changed since: nothing written, nothing flushed.
    const flushes = disk.flushes.load(.monotonic);
    vfs.sync(&node, false) catch return 10;
    if (disk.flushes.load(.monotonic) != flushes) return 11;
    return fsyncsOfDpkg();
}

/// A commit lets changes in once it has written the tree: a
/// change made while it flushes, from its own thread (`flight_hook`,
/// which would wait forever if the commit held `change`), is the next
/// commit's. While it is made the commit is not yet over (its count has
/// not moved); after it, the file it changed is changed again and its
/// `fsync` commits, while a file only the first commit had commits
/// nothing.
pub fn commitLetsIn() u32 {
    // Mounted once first, so that the threads the first mount of all
    // starts (the committer's) are not counted as this case's, run alone.
    if (!openDisk(8)) return 1;
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 2;
    myfsfs.unmount("/mnt") catch return 2;
    closeDisk();
    const before = helpers.footprint();
    if (!openDisk(8)) return 1;
    defer closeDisk();
    // No commit by the committer in the middle.
    const ticks = myfsfs.commit_ticks;
    defer myfsfs.setCommitTicks(ticks);
    myfsfs.setCommitTicks(100 * timer.HZ);
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 2;
    const r = commitLetsInMounted();
    myfsfs.flight_hook = null;
    myfsfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    return if (memoryBack(before)) 0 else 99;
}

/// What the hook saw: 0, or the number of what was wrong.
var flight_seen: u32 = 0;
var flight_ran = false;
var flight_commits: u64 = 0;

fn flightHook() void {
    flight_ran = true;
    flight_seen = flightChanges();
}

fn flightChanges() u32 {
    // The commit is between its halves: not counted yet.
    const now = myfsfs.commitsOf("/mnt") orelse return 50;
    if (now.commits != flight_commits) return 51;
    // A change of a file the commit has, and a new one, each written
    // into the volume (blocks allocated while the commit flushes).
    if (!put("/mnt/in", "in the commit, then written again")) return 52;
    if (!put("/mnt/late", "made while the commit flushed")) return 53;
    for ([_][]const u8{ "/mnt/in", "/mnt/late" }) |p| {
        const node = vfs.lookup(p) orelse return 54;
        defer vfs.release(&node);
        myfsfs.writeBackNode(&node);
    }
    vfs.rename("/mnt/other", "/mnt/other2") catch return 55;
    return 0;
}

fn commitLetsInMounted() u32 {
    if (!put("/mnt/in", "in the commit")) return 3;
    if (!put("/mnt/kept", "in the commit, and not changed after")) return 4;
    if (!put("/mnt/other", "renamed while the commit flushes")) return 5;
    const in = vfs.lookup("/mnt/in") orelse return 6;
    defer vfs.release(&in);
    const kept = vfs.lookup("/mnt/kept") orelse return 7;
    defer vfs.release(&kept);
    flight_commits = (myfsfs.commitsOf("/mnt") orelse return 8).commits;
    flight_ran = false;
    flight_seen = 0;
    myfsfs.flight_hook = flightHook;
    vfs.sync(&in, false) catch return 9;
    if (!flight_ran) return 10;
    if (flight_seen != 0) return flight_seen;
    const after = (myfsfs.commitsOf("/mnt") orelse return 11).commits;
    if (after != flight_commits + 1) return 12;
    // `kept`: in that commit, nothing changed since (unless it shares its
    // bit with a file changed meanwhile): no commit.
    const kept_ino = (vfs.metaOf(&kept) orelse return 13).ino;
    // (The volume's root, inode 1, changed too.)
    var shares = myfsfs.Touched.sameBit(kept_ino, 1);
    for ([_][]const u8{ "/mnt/in", "/mnt/late", "/mnt/other2" }) |p| {
        const n = vfs.lookup(p) orelse return 14;
        defer vfs.release(&n);
        if (myfsfs.Touched.sameBit(kept_ino, (vfs.metaOf(&n) orelse return 14).ino)) shares = true;
    }
    vfs.sync(&kept, false) catch return 15;
    const after_kept = (myfsfs.commitsOf("/mnt") orelse return 16).commits;
    if (!shares and after_kept != after) return 17;
    // `in`, changed while the commit flushed: committed again, with the
    // rest of what came in.
    vfs.sync(&in, false) catch return 18;
    if ((myfsfs.commitsOf("/mnt") orelse return 19).commits != after_kept + 1) return 20;
    var buf: [64]u8 = undefined;
    const n = vfs.read(&in, 0, &buf);
    if (!std.mem.eql(u8, buf[0..n], "in the commit, then written again")) return 21;
    const late = vfs.lookup("/mnt/late") orelse return 22;
    vfs.release(&late);
    if (vfs.lookup("/mnt/other")) |o| {
        vfs.release(&o);
        return 23;
    }
    return 0;
}

/// Several `fsync`s share one commit: three threads each write a file of
/// their own and `fsync` it while a commit flushes, and wait for that
/// commit. Once it is on the medium the first of them to go on commits
/// what all three wrote, and the other two commit nothing: that commit
/// began after their writes, and a change made while it flushed is left
/// to the next. After a power cut then, each file is there as written.
pub fn groupCommit() u32 {
    // Mounted once first, so that the threads the first mount of all
    // starts (the committer's) are not counted as this case's, run alone.
    if (!openDisk(8)) return 1;
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 2;
    myfsfs.unmount("/mnt") catch return 2;
    closeDisk();
    const before = helpers.footprint();
    if (!openDisk(8)) return 1;
    defer closeDisk();
    // No commit by the committer in the middle.
    const ticks = myfsfs.commit_ticks;
    defer myfsfs.setCommitTicks(ticks);
    myfsfs.setCommitTicks(100 * timer.HZ);
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 2;
    const r = groupCommitMounted();
    myfsfs.flight_hook = null;
    myfsfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    return if (memoryBack(before)) 0 else 99;
}

const SYNCERS = 3;
var syncer_next: Atomic(usize) = .init(0);
var syncers_done: Atomic(usize) = .init(0);
var syncer_errors: Atomic(u32) = .init(0);
var syncers_started: usize = 0;

fn syncerPath(buf: []u8, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, "/mnt/g{d}", .{i}) catch unreachable;
}

/// One of `groupCommit`'s threads: its file written and synced.
fn groupSyncer() void {
    defer _ = syncers_done.fetchAdd(1, .release);
    const me = syncer_next.fetchAdd(1, .monotonic);
    var buf: [16]u8 = undefined;
    const p = syncerPath(&buf, me);
    if (!put(p, p)) {
        _ = syncer_errors.cmpxchgStrong(0, 1, .monotonic, .monotonic);
        return;
    }
    const n = vfs.lookup(p) orelse return;
    defer vfs.release(&n);
    vfs.sync(&n, false) catch {
        _ = syncer_errors.cmpxchgStrong(0, 2, .monotonic, .monotonic);
    };
}

/// In the commit's flush: the three started, and waited for until each
/// waits for the commit (`commitsOf(...).waiting`). The next commit, the
/// one the first of them makes, gets `laterHook`.
fn groupHook() void {
    flight_ran = true;
    myfsfs.flight_hook = laterHook;
    while (syncers_started < SYNCERS) : (syncers_started += 1) {
        _ = thread.spawn(groupSyncer, null) catch break;
    }
    var waited: usize = 0;
    while ((myfsfs.commitsOf("/mnt") orelse return).waiting < syncers_started) : (waited += 1) {
        if (waited > 3000) {
            flight_seen = 50;
            return;
        }
        timer.sleepTicks(1);
    }
}

/// In the commit the first of the three makes: a change, the next
/// commit's. The other two find their files in that commit and commit
/// nothing; they do not commit this change too.
fn laterHook() void {
    if (!put("/mnt/later", "changed while the shared commit flushed")) flight_seen = 51;
}

fn groupCommitMounted() u32 {
    if (!put("/mnt/first", "the commit the others wait for")) return 3;
    const c0 = myfsfs.commitsOf("/mnt") orelse return 5;
    syncer_next.store(0, .monotonic);
    syncers_done.store(0, .monotonic);
    syncer_errors.store(0, .monotonic);
    syncers_started = 0;
    flight_ran = false;
    flight_seen = 0;
    {
        const first = vfs.lookup("/mnt/first") orelse return 4;
        defer vfs.release(&first);
        myfsfs.flight_hook = groupHook;
        vfs.sync(&first, false) catch return 6;
    }
    var waited: usize = 0;
    while (syncers_done.load(.acquire) < syncers_started) : (waited += 1) {
        if (waited > 6000) return 7;
        timer.sleepTicks(1);
    }
    helpers.quiesce();
    if (!flight_ran) return 8;
    if (flight_seen != 0) return flight_seen;
    if (syncers_started != SYNCERS) return 9;
    if (syncer_errors.load(.monotonic) != 0) return 10 + syncer_errors.load(.monotonic);
    // The first `fsync`'s commit and one more for the three.
    const c1 = myfsfs.commitsOf("/mnt") orelse return 13;
    if (c1.commits != c0.commits + 2) return 14;
    if (c1.shared != c0.shared + SYNCERS - 1) return 15;
    const later = vfs.lookup("/mnt/later") orelse return 21;
    vfs.release(&later);
    // The power cut: the disk as it was when the last `fsync` returned.
    const cut = heap.allocator.dupe(u8, disk.bytes) catch return 16;
    defer heap.allocator.free(cut);
    myfsfs.unmount("/mnt") catch return 17;
    @memcpy(disk.bytes, cut);
    _ = pagecache.dropAll();
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 18;
    var buf: [16]u8 = undefined;
    for (0..SYNCERS) |i| {
        const p = syncerPath(&buf, i);
        if (!has(p, p)) return 19;
    }
    // The change made while that commit flushed was left to the next.
    if (vfs.lookup("/mnt/later")) |n| {
        vfs.release(&n);
        return 20;
    }
    return 0;
}

/// dpkg's way: files written, then each synced and renamed, one
/// after another. The first `fsync` commits them all; the others find
/// their file in that commit and commit nothing, though the volume has
/// changed since (the renames); a file changed since (renamed, written,
/// its time set) is committed again.
fn fsyncsOfDpkg() u32 {
    const fresh = [_][]const u8{ "/mnt/d0.new", "/mnt/d1.new", "/mnt/d2.new" };
    const done = [_][]const u8{ "/mnt/d0", "/mnt/d1", "/mnt/d2" };
    for (fresh) |n| if (!put(n, "unpacked")) return 20;
    for (fresh, done, 0..) |n, d, i| {
        const node = vfs.lookup(n) orelse return 21;
        defer vfs.release(&node);
        const flushes = disk.flushes.load(.monotonic);
        vfs.sync(&node, false) catch return 22;
        const made = disk.flushes.load(.monotonic) - flushes;
        if (made != @intFromBool(i == 0)) return 23;
        vfs.rename(n, d) catch return 24;
    }
    // Renamed since the last commit: committed.
    const renamed = vfs.lookup("/mnt/d2") orelse return 25;
    defer vfs.release(&renamed);
    var flushes = disk.flushes.load(.monotonic);
    vfs.sync(&renamed, false) catch return 26;
    if (disk.flushes.load(.monotonic) != flushes + 1) return 27;
    // In that commit: nothing; written to (in its pages only), or its
    // time set: committed.
    flushes = disk.flushes.load(.monotonic);
    vfs.sync(&renamed, false) catch return 28;
    if (disk.flushes.load(.monotonic) != flushes) return 29;
    if ((vfs.write(&renamed, 8, "+") catch return 30) != 1) return 30;
    vfs.sync(&renamed, false) catch return 31;
    if (disk.flushes.load(.monotonic) != flushes + 1) return 32;
    vfs.setTimes(&renamed, null, 1_000_000_000) catch return 33;
    vfs.sync(&renamed, false) catch return 34;
    if (disk.flushes.load(.monotonic) != flushes + 2) return 35;
    var buf: [16]u8 = undefined;
    const n = vfs.read(&renamed, 0, &buf);
    if (!std.mem.eql(u8, buf[0..n], "unpacked+")) return 36;
    return 0;
}

fn committerMounted() u32 {
    const c0 = myfsfs.commitsOf("/mnt") orelse return 3;
    const flushes = disk.flushes.load(.monotonic);
    const t0 = timer.now();
    if (!put("/mnt/a", "by the timer")) return 4;
    var waited: usize = 0;
    while ((myfsfs.commitsOf("/mnt") orelse return 5).commits == c0.commits) : (waited += 1) {
        if (waited > 300) return 6;
        timer.sleepTicks(1);
    }
    // Not before its time: 20 ticks from the write's change, by the
    // clock. (The loop's count of sleeps is not time.)
    if (timer.now() - t0 < 20) return 7;
    if (disk.flushes.load(.monotonic) < flushes + 2) return 8; // tree, flush, superblock, flush
    // Much waiting: at once, long before the timer.
    myfsfs.commit_ticks = 100 * timer.HZ;
    myfsfs.much_blocks = 32;
    const c1 = myfsfs.commitsOf("/mnt") orelse return 9;
    @memset(big[0 .. 64 * 4096], 0x5A);
    if (!put("/mnt/b", big[0 .. 64 * 4096])) return 11;
    waited = 0;
    while ((myfsfs.commitsOf("/mnt") orelse return 12).commits == c1.commits) : (waited += 1) {
        if (waited > 300) return 13;
        timer.sleepTicks(1);
    }
    return 0;
}

/// The writing side (`myfsfs.write`): a write goes into the file's pages
/// only, and the volume is told at write-back. Before it, the file's size
/// and time are what was written (the volume has neither, and no commit
/// was made for it); a time set after a write is not changed by its
/// write-back; `fsync` writes back and commits; a full volume is
/// `ENOSPC` to the write that fills it, never an error at write-back
/// (nothing fails, and everything written before is there after a mount
/// again); a write-back that fails is told to `close` once, and to every
/// `fsync`.
pub fn delayed() u32 {
    const before = helpers.footprint();
    if (!openDisk(8)) return 1;
    defer closeDisk();
    const ticks = myfsfs.commit_ticks;
    defer myfsfs.setCommitTicks(ticks);
    myfsfs.setCommitTicks(100 * timer.HZ); // (no commit by the timer meanwhile)
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 2;
    const r = delayedMounted();
    disk.fail.store(false, .monotonic);
    myfsfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    // Mounted again: what was written before the volume filled is there.
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 40;
    const again = delayedAgain();
    myfsfs.unmount("/mnt") catch return 41;
    if (again != 0) return again;
    return if (memoryBack(before)) 0 else 99;
}

/// How much of `/mnt/full` was written before the volume filled.
var full_len: u64 = 0;

fn delayedMounted() u32 {
    const c0 = myfsfs.commitsOf("/mnt") orelse return 3;
    const node = vfs.create("/mnt/late") catch return 4;
    defer vfs.release(&node);
    const writes = disk.writes.load(.monotonic);
    @memset(big[0 .. 5 * 4096 + 100], 0x3C);
    if ((vfs.write(&node, 0, big[0 .. 5 * 4096 + 100]) catch return 5) != 5 * 4096 + 100) return 5;
    // In the pages only: the size and the time are the write's, nothing
    // reached the disk, no commit was made.
    if (vfs.sizeOf(&node) != 5 * 4096 + 100) return 6;
    const other = vfs.lookup("/mnt/late") orelse return 7;
    defer vfs.release(&other);
    if (vfs.sizeOf(&other) != 5 * 4096 + 100) return 8;
    const m = vfs.metaOf(&node) orelse return 9;
    if (m.mtime < @as(i64, @intCast(kernel_root.kernel.clock.wallNanos())) - 10 * std.time.ns_per_s) return 10;
    if (disk.writes.load(.monotonic) != writes) return 11;
    if ((myfsfs.commitsOf("/mnt") orelse return 12).commits != c0.commits) return 12;
    // A time set after the write stays through its write-back.
    const set: i64 = 1_000_000_000 * 1_000_000_000;
    vfs.setTimes(&node, null, set) catch return 13;
    vfs.sync(&node, false) catch return 14;
    if ((myfsfs.commitsOf("/mnt") orelse return 15).commits == c0.commits) return 15;
    if ((vfs.metaOf(&node) orelse return 16).mtime != set) return 16;
    if (!hasLen("/mnt/late", 5 * 4096 + 100, 0x3C)) return 17;
    // Full: the write that fills the volume is told so (short, or
    // `ENOSPC`), and nothing fails after it.
    const full = vfs.create("/mnt/full") catch return 20;
    defer vfs.release(&full);
    @memset(big[0..65536], 0x5D);
    full_len = 0;
    var told = false;
    while (full_len < 64 << 20) {
        const n = vfs.write(&full, full_len, big[0..65536]) catch |e| {
            if (e != error.NoSpace) return 21;
            told = true;
            break;
        };
        full_len += n;
        if (n != 65536) {
            told = true;
            break;
        }
    }
    if (!told or full_len == 0) return 22;
    vfs.sync(&full, false) catch return 23;
    if ((myfsfs.errorsOf("/mnt") orelse return 24) != 0) return 24;
    if (vfs.flush(&full)) |_| {} else |_| return 25;
    // Room comes back as it is given back.
    vfs.truncate(&full, 0) catch return 26;
    vfs.sync(&full, false) catch return 27;
    if ((vfs.write(&full, 0, big[0..65536]) catch return 28) != 65536) return 28;
    vfs.truncate(&full, full_len) catch return 29;
    if ((vfs.write(&full, 0, big[0..65536]) catch return 30) != 65536) return 30;
    vfs.sync(&full, false) catch return 31;
    // A commit that fails after the write returned (the disk does, under
    // the committer, a `sync`): told to `close` once, to `fsync` always.
    const bad = vfs.create("/mnt/bad") catch return 32;
    defer vfs.release(&bad);
    if ((vfs.write(&bad, 0, "lost") catch return 33) != 4) return 33;
    disk.fail.store(true, .monotonic);
    if (vfs.syncAt("/mnt") != error.Io) return 34;
    if (vfs.flush(&bad) != error.Io) return 35;
    if (vfs.flush(&bad)) |_| {} else |_| return 36;
    if (vfs.sync(&bad, false) != error.Io) return 37;
    if (vfs.sync(&bad, false) != error.Io) return 38;
    return 0;
}

fn delayedAgain() u32 {
    if (!hasLen("/mnt/late", 5 * 4096 + 100, 0x3C)) return 42;
    const node = vfs.lookup("/mnt/full") orelse return 43;
    defer vfs.release(&node);
    if (vfs.sizeOf(&node) != full_len) return 44;
    if (vfs.lookup("/mnt/bad")) |n| {
        vfs.release(&n);
        return 45; // made after the last commit
    }
    return 0;
}

/// Whether the file at `path` is `len` bytes of `byte`.
fn hasLen(path: []const u8, len: usize, byte: u8) bool {
    const node = vfs.lookup(path) orelse return false;
    defer vfs.release(&node);
    if (vfs.sizeOf(&node) != len) return false;
    var at: usize = 0;
    while (at < len) {
        const n = vfs.readChecked(&node, at, read_buf[0..@min(read_buf.len, len - at)]) catch return false;
        if (n == 0) return false;
        for (read_buf[0..n]) |b| if (b != byte) return false;
        at += n;
    }
    return true;
}

/// A disk that fails: the commit fails, and so does every `fsync` after
/// it, of every file and of the volume, however often asked, and every
/// operation; the failures are counted; unmounting still works, and
/// mounting again (the disk working again) gives the last commit.
pub fn failing() u32 {
    const before = helpers.footprint();
    if (!openDisk(8)) return 1;
    defer closeDisk();
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 2;
    const r = failingMounted();
    disk.fail.store(false, .monotonic);
    myfsfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    // Mounted again, the disk working: the last commit.
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 30;
    const again = if (!has("/mnt/kept", "committed")) @as(u32, 31) else if (vfs.lookup("/mnt/lost") != null) @as(u32, 32) else if (myfsfs.errorsOf("/mnt") != 0) @as(u32, 33) else 0;
    myfsfs.unmount("/mnt") catch return 34;
    if (again != 0) return again;
    return if (memoryBack(before)) 0 else 99;
}

fn failingMounted() u32 {
    if (!put("/mnt/kept", "committed")) return 3;
    vfs.syncAt("/mnt") catch return 4;
    if (myfsfs.errorsOf("/mnt") != 0) return 5;
    if (!put("/mnt/lost", "not committed")) return 6;
    const a = vfs.lookup("/mnt/kept") orelse return 7;
    defer vfs.release(&a);
    const b = vfs.lookup("/mnt/lost") orelse return 8;
    defer vfs.release(&b);
    disk.fail.store(true, .monotonic);
    if (vfs.sync(&b, false) != error.Io) return 9;
    disk.fail.store(false, .monotonic);
    // It sticks: the disk works again, but the volume says so still, to
    // every descriptor, every time.
    for (0..3) |_| {
        if (vfs.sync(&b, true) != error.Io) return 10;
        if (vfs.sync(&a, false) != error.Io) return 11;
        if (vfs.syncAt("/mnt") != error.Io) return 12;
    }
    if (vfs.write(&a, 0, "x") != error.Io) return 13;
    // What the file's pages in the cache have is read from there still
    // (the volume is not asked); what they have not, the volume refuses.
    var piece: [4]u8 = undefined;
    const got = vfs.readChecked(&a, 0, &piece) catch return 14;
    if (got != 4 or !std.mem.eql(u8, &piece, "comm")) return 14;
    if (vfs.lookup("/mnt/never") != null) return 17;
    if ((myfsfs.errorsOf("/mnt") orelse 0) < 4) return 15;
    if (vfs.syncAll()) return 16;
    return 0;
}

// Threads

const WORKERS = 4;
const FILES = 24;
var next_worker: Atomic(usize) = .init(0);
var worker_errors: Atomic(u32) = .init(0);
var workers_done: Atomic(usize) = .init(0);

/// Worker `me`: in a directory of its own and in one they share, files
/// made, written, read back, renamed, half removed; a `fsync` now and
/// then.
/// Each worker's buffers: not on its stack, which a filesystem on a disk
/// below a system call already makes deep.
var worker_data: [WORKERS][600]u8 = undefined;
var worker_got: [WORKERS][600]u8 = undefined;

/// (What a worker does is in functions of their own, `workOne` and
/// `moveAway`, with their paths formatted in their frames: this one is
/// under all of them, which go deep into myfs.)
fn worker() void {
    defer _ = workers_done.fetchAdd(1, .release);
    const me = next_worker.fetchAdd(1, .monotonic);
    if (me >= WORKERS) return fail(1);
    if (ownDirectory(me)) |code| return fail(code);
    for (0..FILES) |i| {
        for (&worker_data[me], 0..) |*x, j| x.* = @truncate(me * 31 + i * 7 + j);
        if (workOne(me, i, false)) |code| return fail(code);
        if (workOne(me, i, true)) |code| return fail(code);
        if (i % 2 == 1) {
            if (moveAway(me, i)) |code| return fail(code);
        }
    }
}

/// Worker `me`'s directory, made. Null, or a failing check.
noinline fn ownDirectory(me: usize) ?u32 {
    var path: [64]u8 = undefined;
    const own = std.fmt.bufPrint(&path, "/mnt/w{d}", .{me}) catch return 1;
    vfs.mkdir(own) catch return 2;
    return null;
}

/// File `i` of worker `me` in the shared directory moved into its own,
/// and its own file `i` removed. Null, or a failing check.
noinline fn moveAway(me: usize, i: usize) ?u32 {
    var path: [64]u8 = undefined;
    var other: [64]u8 = undefined;
    const from = std.fmt.bufPrint(&other, "/mnt/shared/w{d}-f{d}", .{ me, i }) catch return 9;
    const to = std.fmt.bufPrint(&path, "/mnt/w{d}/moved{d}", .{ me, i }) catch return 10;
    vfs.rename(from, to) catch return 11;
    const gone = std.fmt.bufPrint(&other, "/mnt/w{d}/f{d}", .{ me, i }) catch return 12;
    vfs.unlink(gone) catch return 13;
    return null;
}

/// File `i` of worker `me`, in its own directory or the shared one:
/// written, read back, now and then synced. Null, or a failing check.
noinline fn workOne(me: usize, i: usize, shared: bool) ?u32 {
    var path: [64]u8 = undefined;
    const p = (if (shared) std.fmt.bufPrint(&path, "/mnt/shared/w{d}-f{d}", .{ me, i }) else std.fmt.bufPrint(&path, "/mnt/w{d}/f{d}", .{ me, i })) catch return 3;
    const data = &worker_data[me];
    if (!put(p, data)) return 4;
    const n = vfs.lookup(p) orelse return 5;
    defer vfs.release(&n);
    const got = &worker_got[me];
    if ((vfs.readChecked(&n, 0, got) catch return 6) != data.len or !std.mem.eql(u8, got, data)) return 7;
    if (i % 8 == 7) vfs.sync(&n, false) catch return 8;
    return null;
}

fn fail(code: u32) void {
    _ = worker_errors.cmpxchgStrong(0, code, .monotonic, .monotonic);
}

/// Four threads on several CPUs at once, each in a directory of its own
/// and all in one they share; then everything is there as each left it,
/// across an unmount and a mount, and the volume is checked by being
/// used again.
pub fn parallel() u32 {
    const before = helpers.footprint();
    if (!openDisk(16)) return 1;
    defer closeDisk();
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 2;
    const r = parallelMounted();
    myfsfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    return if (memoryBack(before)) 0 else 99;
}

fn parallelMounted() u32 {
    vfs.mkdir("/mnt/shared") catch return 3;
    next_worker.store(0, .monotonic);
    worker_errors.store(0, .monotonic);
    workers_done.store(0, .monotonic);
    var started: usize = 0;
    while (started < WORKERS) : (started += 1) {
        _ = thread.spawn(worker, null) catch break;
    }
    var waited: usize = 0;
    while (workers_done.load(.acquire) < started) : (waited += 1) {
        if (waited > 6000) return 4;
        timer.sleepTicks(1);
    }
    helpers.quiesce();
    if (started != WORKERS) return 5;
    if (worker_errors.load(.monotonic) != 0) return 100 + worker_errors.load(.monotonic);
    // Each one's: half its files, the moved ones; in the shared one, the
    // other half.
    myfsfs.unmount("/mnt") catch return 6;
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 7;
    var path: [64]u8 = undefined;
    for (0..WORKERS) |me| {
        const own = std.fmt.bufPrint(&path, "/mnt/w{d}", .{me}) catch return 8;
        if (std.mem.count(u8, helpers.vfsListing(own, &names), "|") + 1 != FILES) return 9;
    }
    if (std.mem.count(u8, helpers.vfsListing("/mnt/shared", &names), "|") + 1 != WORKERS * FILES / 2) return 10;
    return 0;
}

/// The test disk's myfs partition through NVMe: mounted, its file read, a
/// file of 300 KiB written, synced, there again after an unmount and a
/// mount, and removed; the volume left as it was found.
pub fn nvme() u32 {
    const before = helpers.footprint();
    myfsfs.mount("nvme0n1p4", "/mnt", false) catch return 1;
    const r = nvmeMounted();
    myfsfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    return if (memoryBack(before)) 0 else 99;
}

fn nvmeMounted() u32 {
    if (!has("/mnt/README.txt", "Hello from a myfs volume.\n")) return 2;
    const data = big[0 .. 75 * 4096];
    for (data, 0..) |*x, i| x.* = @truncate(i *% 11 + 3);
    if (!put("/mnt/written", data)) return 3;
    vfs.syncAt("/mnt") catch return 4;
    myfsfs.unmount("/mnt") catch return 5;
    if (pagecache.dropAll() != 0) return 6; // read again from the disk
    myfsfs.mount("nvme0n1p4", "/mnt", false) catch return 7;
    const n = vfs.lookup("/mnt/written") orelse return 8;
    defer vfs.release(&n);
    const piece = read_buf[0..4096]; // not on the stack: a disk's read goes deep
    var at: usize = 0;
    while (at < data.len) : (at += piece.len) {
        if ((vfs.readChecked(&n, at, piece) catch return 9) != piece.len) return 10;
        if (!std.mem.eql(u8, piece, data[at..][0..piece.len])) return 11;
    }
    vfs.unlink("/mnt/written") catch return 12;
    return 0;
}

// Readers and changes at once (`docs/locking.md`, "The locks of a
// myfs volume")

const KEPT = 48;
const ROUNDS = 150;
var lock_errors: Atomic(u32) = .init(0);
var lock_done: Atomic(usize) = .init(0);
var lock_next: Atomic(usize) = .init(0);
var lock_stats: Atomic(u64) = .init(0);
/// Each worker's buffers (not on its stack).
var lock_got: [4][700]u8 = undefined;

fn lockFail(code: u32) void {
    _ = lock_errors.cmpxchgStrong(0, code, .monotonic, .monotonic);
}

/// The bytes of kept file `i`.
fn keptData(i: usize, out: []u8) void {
    for (out, 0..) |*x, j| x.* = @truncate(i * 13 + j * 3 + 1);
}

/// On several CPUs at once: two threads look at the kept files without
/// end (`stat` by the handle the cache of names kept, and by a node, and
/// read them), while a third makes and removes files and moves a
/// directory from `/mnt/a` to `/mnt/b` and back, and a fourth moves
/// another from `/mnt/b` to `/mnt/a` and back (the two renames of
/// directories in opposite directions, which with a lock per directory
/// would be taken in opposite orders) and commits now and then (readers
/// go on beside a commit). Then every kept file is whole, and is again
/// after an unmount and a mount; the kernel's memory as before.
pub fn readersAndChanges() u32 {
    const before = helpers.footprint();
    if (!openDisk(16)) return 1;
    defer closeDisk();
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 2;
    const r = readersAndChangesMounted();
    myfsfs.unmount("/mnt") catch {};
    if (r != 0) return r;
    return if (memoryBack(before)) 0 else 99;
}

fn readersAndChangesMounted() u32 {
    if (keptFiles()) |code| return code;
    vfs.syncAt("/mnt") catch return 4;
    // Nothing of the tree in memory: the readers read it in, at once.
    if (!myfsfs.dropTreeOf("/mnt")) return 5;
    lock_errors.store(0, .monotonic);
    lock_done.store(0, .monotonic);
    lock_next.store(0, .monotonic);
    lock_stats.store(0, .monotonic);
    var started: usize = 0;
    while (started < 4) : (started += 1) {
        _ = thread.spawn(lockWorker, null) catch break;
    }
    var waited: usize = 0;
    while (lock_done.load(.acquire) < started) : (waited += 1) {
        if (waited > 6000) return 6;
        timer.sleepTicks(1);
    }
    helpers.quiesce();
    if (started != 4) return 7;
    if (lock_errors.load(.monotonic) != 0) return 100 + lock_errors.load(.monotonic);
    if (lock_stats.load(.monotonic) < 2 * ROUNDS * KEPT / 4) return 8;
    // The directories moved are back where they were.
    if (!vfs.isDirectory("/mnt/a/x") or !vfs.isDirectory("/mnt/b/y")) return 9;
    myfsfs.unmount("/mnt") catch return 10;
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 11;
    return keptWhole();
}

/// `/mnt/kept`'s files, `/mnt/a/x` and `/mnt/b/y`. Null, or a failing
/// check.
noinline fn keptFiles() ?u32 {
    for ([_][]const u8{ "/mnt/kept", "/mnt/a", "/mnt/b", "/mnt/a/x", "/mnt/b/y", "/mnt/churn" }) |d| vfs.mkdir(d) catch return 3;
    var path: [64]u8 = undefined;
    for (0..KEPT) |i| {
        const p = std.fmt.bufPrint(&path, "/mnt/kept/k{d}", .{i}) catch return 3;
        keptData(i, read_buf[0 .. 600 + i]);
        if (!put(p, read_buf[0 .. 600 + i])) return 3;
    }
    return null;
}

/// Every kept file there, with what was written to it.
noinline fn keptWhole() u32 {
    var path: [64]u8 = undefined;
    var want: [700]u8 = undefined;
    for (0..KEPT) |i| {
        const p = std.fmt.bufPrint(&path, "/mnt/kept/k{d}", .{i}) catch return 12;
        keptData(i, want[0 .. 600 + i]);
        if (!has(p, want[0 .. 600 + i])) return 13;
    }
    return 0;
}

fn lockWorker() void {
    defer _ = lock_done.fetchAdd(1, .release);
    const me = lock_next.fetchAdd(1, .monotonic);
    for (0..ROUNDS) |round| {
        const code: ?u32 = switch (me) {
            0, 1 => lookAtKept(me, round),
            2 => churn(round, "/mnt/a/x", "/mnt/b/x"),
            else => churn(round, "/mnt/b/y", "/mnt/a/y"),
        };
        if (code) |c| return lockFail(c + @as(u32, @intCast(me)) * 20);
    }
}

/// A round of a reader: every kept file's `stat`, by its handle and by
/// its node, and one of them read.
noinline fn lookAtKept(me: usize, round: usize) ?u32 {
    var path: [64]u8 = undefined;
    for (0..KEPT) |k| {
        const i = (k + round * 7 + me * 11) % KEPT;
        const p = std.fmt.bufPrint(&path, "/mnt/kept/k{d}", .{i}) catch return 1;
        var fm: vfs.FileMeta = undefined;
        switch (vfs.statFile(p, null, &fm)) {
            .none, .stale => return 2,
            .meta => if (fm.size != 600 + i or fm.meta.nlink != 1) return 2,
            .node => |n| vfs.release(&n),
        }
        const n = vfs.lookup(p) orelse return 3;
        defer vfs.release(&n);
        if (vfs.sizeOf(&n) != 600 + i) return 4;
        const m = vfs.metaOf(&n) orelse return 5;
        if (m.nlink != 1 or m.mode != 0o644) return 6;
        if (k == round % KEPT) {
            const got = lock_got[me][0 .. 600 + i];
            if ((vfs.readChecked(&n, 0, got) catch return 7) != got.len) return 8;
            var want: [700]u8 = undefined;
            keptData(i, want[0..got.len]);
            if (!std.mem.eql(u8, got, want[0..got.len])) return 9;
        }
        _ = lock_stats.fetchAdd(1, .monotonic);
    }
    return null;
}

/// A round of a changer: a file made, written and another removed, the
/// directory `from` moved to `to` and back; and every tenth round a
/// commit.
noinline fn churn(round: usize, from: []const u8, to: []const u8) ?u32 {
    var path: [64]u8 = undefined;
    const p = std.fmt.bufPrint(&path, "/mnt/churn/{s}{d}", .{ from[5..6], round }) catch return 1;
    if (!put(p, "churn")) return 2;
    if (round > 0) {
        const q = std.fmt.bufPrint(&path, "/mnt/churn/{s}{d}", .{ from[5..6], round - 1 }) catch return 3;
        vfs.unlink(q) catch return 4;
    }
    vfs.rename(from, to) catch return 5;
    vfs.rename(to, from) catch return 6;
    if (round % 10 == 9) vfs.syncAt("/mnt") catch return 7;
    return null;
}
/// A file made on myfs by a walk's answer (as `open` with `O_CREAT`
/// makes one) is in the cache of names at once, as the file it is
/// (`vfs.Fs.ino_handles`); a `stat` by its handle while it is written
/// and not yet written back (its object in a chain) says the size
/// written; every change of the name after is seen; the kernel's memory
/// as before.
///
/// Twice, the memory measured around the second: the first myfs mount of
/// a boot starts the threads kept after it (myfs's committer, `blockfs`'s
/// releaser of mappings' holds), and the heap's caches grow to what a
/// round takes; run alone, the first round left them as two stacks and
/// some 1.5 KiB of the heap more, none of them the case's.
pub fn madeKept() u32 {
    const warm = madeKeptRound();
    if (warm != 0) return warm;
    const before = helpers.footprint();
    const r = madeKeptRound();
    if (r != 0) return r;
    return if (memoryBack(before)) 0 else 99;
}

/// A round of `madeKept`: a disk, mounted, the checks, unmounted.
fn madeKeptRound() u32 {
    if (!openDisk(8)) return 1;
    defer closeDisk();
    myfsfs.mountDevice(&dev, "/mnt", false) catch return 2;
    const r = madeKeptMounted();
    myfsfs.unmount("/mnt") catch {};
    return r;
}

var walk_out: [256]u8 = undefined;
var walk_scratch: [256]u8 = undefined;

/// What `path` names, by a walk, into `w`; false if the walk failed.
fn walkTo(path: []const u8, w: *vfs.Walked) bool {
    _ = vfs.walk(&walk_out, &walk_scratch, path, false, null, w, false, null) catch return false;
    return true;
}

/// The size `stat` gives the file `path` by its walk; null: none.
fn statSize(path: []const u8) ?u64 {
    var w: vfs.Walked = undefined;
    if (!walkTo(path, &w)) return null;
    var fm: vfs.FileMeta = undefined;
    switch (vfs.statFile(path, &w, &fm)) {
        .none, .stale => return null,
        .meta => return fm.size,
        .node => |n| {
            defer vfs.release(&n);
            return vfs.sizeOf(&n);
        },
    }
}

noinline fn madeKeptMounted() u32 {
    vfs.mkdir("/mnt/d") catch return 3;
    var w: vfs.Walked = undefined;
    if (!walkTo("/mnt/d/f", &w) or w.kind != .none or w.parent == 0) return 4;
    const node = vfs.createWalked("/mnt/d/f", &w) catch return 5;
    const code: u32 = written: {
        if (!walkTo("/mnt/d/f", &w) or w.kind != .file or w.handle != node.ino) break :written 6;
        const data = read_buf[0..300];
        @memset(data, 'm');
        if ((vfs.write(&node, 0, data) catch break :written 7) != data.len) break :written 7;
        if (statSize("/mnt/d/f") != 300) break :written 8;
        break :written 0;
    };
    vfs.release(&node);
    if (code != 0) return code;
    if (statSize("/mnt/d/f") != 300) return 9;
    // Removed, made again by a walk, moved, and another moved over it.
    vfs.unlink("/mnt/d/f") catch return 10;
    if (statSize("/mnt/d/f") != null) return 11;
    if (!walkTo("/mnt/d/f", &w)) return 12;
    const again = vfs.createWalked("/mnt/d/f", &w) catch return 12;
    vfs.release(&again);
    if (statSize("/mnt/d/f") != 0) return 13;
    if (!put("/mnt/d/g", "four")) return 14;
    vfs.rename("/mnt/d/g", "/mnt/d/f") catch return 15;
    if (statSize("/mnt/d/f") != 4 or statSize("/mnt/d/g") != null) return 16;
    vfs.rename("/mnt/d/f", "/mnt/d/h") catch return 17;
    if (statSize("/mnt/d/f") != null or statSize("/mnt/d/h") != 4) return 18;
    vfs.unlink("/mnt/d/h") catch return 19;
    return 0;
}

// On a thread of their own

var thread_fn: *const fn () u32 = undefined;
var thread_result: Atomic(u32) = .init(0);
var thread_done: Atomic(bool) = .init(false);

fn runner() void {
    thread_result.store(thread_fn(), .monotonic);
    thread_done.store(true, .release);
}

/// Run case `f` on a kernel thread of its own, as a system call runs on
/// its thread's stack: not below the test runner's frames, which are
/// deep already. 0, or `f`'s failing check (98: no thread, 97: it never
/// ended).
pub fn onThread(f: *const fn () u32) u32 {
    thread_fn = f;
    thread_done.store(false, .monotonic);
    _ = thread.spawn(runner, null) catch return 98;
    var waited: usize = 0;
    while (!thread_done.load(.acquire)) : (waited += 1) {
        if (waited > 60 * timer.HZ) return 97;
        timer.sleepTicks(1);
    }
    helpers.quiesce();
    return thread_result.load(.monotonic);
}

/// The test disk's volume mounted at /mnt (read-write), for a program
/// to use; and unmounted again (a commit). For `onThread`.
pub fn mountNvme() u32 {
    myfsfs.mount("nvme0n1p4", "/mnt", false) catch return 1;
    return 0;
}

pub fn unmountMnt() u32 {
    myfsfs.unmount("/mnt") catch return 1;
    return 0;
}

// The "persist" scenario's myfs part

const serial = kernel_root.drivers.serial;
const recorder = kernel_root.kernel.block.recorder;

/// Each block written to the myfs partition and each flush, for
/// `tools/crash-replay --myfs` (as `main.zig`'s `recordEvent` for the
/// disk's own record). The line is not on the stack: a commit writes
/// from deep in a system call.
fn recordEvent(_: *anyopaque, event: recorder.Event) void {
    helpers.printRecord("MYOS_MYFS_REC", event);
}

const NET_PROGRAM = "/fixtures/dotnet-persist-static";

var persist_recorder: recorder.Recorder = undefined;
var persist_dev: BlockDevice = undefined;
var persist_dummy: u8 = 0;

/// The first boot: the test disk's myfs volume mounted through a record
/// of its writes and flushes, and `/test/myfs_persist write` run on it
/// (which prints its marks); then the boot ends without an unmount, as a
/// power cut would end it: what was not synced may be lost, but nothing
/// may be damaged. Prints `MYOS_MYFS_PERSIST_WROTE <exit status>`.
pub fn persistWrite() void {
    const p4 = helpers.blockDevice("nvme0n1p4") orelse return serial.puts("MYOS_MYFS_PERSIST_WROTE nodisk\n");
    persist_recorder = .{ .inner = p4, .sink = recordEvent, .sink_ctx = &persist_dummy };
    persist_dev = persist_recorder.device("nvme0n1p4rec");
    serial.puts("MYOS_MYFS_REC BEGIN\n");
    myfsfs.mountDevice(&persist_dev, "/mnt", false) catch return serial.puts("MYOS_MYFS_REC END\nMYOS_MYFS_PERSIST_WROTE nomount\n");
    const code = helpers.runProgramArgs("/test/myfs_persist", &.{ "/test/myfs_persist", "write" }, &.{}) orelse 255;
    // And a .NET program that saves as .NET programs do, if it was built
    // (`tests/fixtures/src/dotnet-persist`): its writes are in the same
    // record, and its promises are checked with the others.
    const net: ?u64 = if (helpers.haveFixtures(&.{"dotnet-persist-static"})) helpers.runProgramArgs(NET_PROGRAM, &.{ "dotnet-persist", "write", "/mnt/n" }, &.{}) orelse 255 else null;
    // And a layer's operations, as an overlay does them (in the same
    // record: each one whole or not there in every crash state).
    const layers = persistLayers();
    const skips = if (layers == 0) persistSkips() else layers;
    serial.puts("MYOS_MYFS_REC END\n");
    var line: [64]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&line, "MYOS_MYFS_PERSIST_WROTE {d}\n", .{if (code == 0) skips else code}) catch unreachable);
    if (net) |n| serial.puts(std.fmt.bufPrint(&line, "MYOS_MYFS_PERSIST_NET_WROTE {d}\n", .{n}) catch unreachable);
}

/// The second boot: the volume mounted (orphans of the first freed, if
/// any), `/test/myfs_persist read` run on it, and unmounted. Prints
/// `MYOS_MYFS_PERSIST_READ <exit status>`.
pub fn persistRead() void {
    myfsfs.mount("nvme0n1p4", "/mnt", false) catch return serial.puts("MYOS_MYFS_PERSIST_READ nomount\n");
    const code = helpers.runProgramArgs("/test/myfs_persist", &.{ "/test/myfs_persist", "read" }, &.{}) orelse 255;
    const net: ?u64 = if (helpers.haveFixtures(&.{"dotnet-persist-static"})) helpers.runProgramArgs(NET_PROGRAM, &.{ "dotnet-persist", "read", "/mnt/n" }, &.{}) orelse 255 else null;
    const layers = layersRead();
    const skips = if (layers == 0) skipsRead() else layers;
    myfsfs.unmount("/mnt") catch return serial.puts("MYOS_MYFS_PERSIST_READ nounmount\n");
    var line: [64]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&line, "MYOS_MYFS_PERSIST_READ {d}\n", .{if (code == 0) skips else code}) catch unreachable);
    if (net) |n| serial.puts(std.fmt.bufPrint(&line, "MYOS_MYFS_PERSIST_NET_READ {d}\n", .{n}) catch unreachable);
}

// A layer's operations on the persist volume (`myfs_persist.zig`'s
// `LAYER_DIR`): the calls an overlay makes of its writable layer
// (`vfs.Fs.whiteout` and the rest), made of the filesystem itself, as an
// overlay makes them; nothing in the VFS looks at the names they change.

const plan = @import("myfs_persist.zig");

/// The bytes of the layer's files (not on the stack: 7000 of them).
var layer_buf: [plan.layer_u.len]u8 = undefined;
var layer_check_buf: [plan.BUF_LEN]u8 = undefined;

/// The layer's steps on `/mnt`, a sync and a mark after each. 0, or 200
/// and the step that failed (220 and it: its sync), or 230 if myfs does
/// not have the calls.
fn persistLayers() u32 {
    const fs = vfs.fsMountedAt("/mnt") orelse return 230;
    const whiteout = fs.whiteout orelse return 230;
    const rename_whiteout = fs.rename_whiteout orelse return 230;
    const rmdir_whiteout = fs.rmdir_whiteout orelse return 230;
    const mkdir_opaque = fs.mkdir_opaque orelse return 230;
    const create_unnamed = fs.create_unnamed orelse return 230;
    const link_unnamed = fs.link_unnamed orelse return 230;
    // 1: the names, by the ordinary calls.
    vfs.mkdir("/mnt" ++ plan.LAYER_DIR) catch return 201;
    vfs.mkdir("/mnt/l/d") catch return 201;
    for ([_]plan.File{ plan.layer_a, plan.layer_m, plan.layer_x }) |f| {
        var path: [32]u8 = undefined;
        const node = vfs.create(std.fmt.bufPrint(&path, "/mnt{s}", .{f.path}) catch return 201) catch return 201;
        defer vfs.release(&node);
        plan.fill(f, &layer_buf);
        if ((vfs.write(&node, 0, layer_buf[0..f.len]) catch return 201) != f.len) return 201;
    }
    if (!layerMark(1)) return 221;
    // 2 to 6: one call each.
    var at: vfs.Name = undefined;
    var to: vfs.Name = undefined;
    vfs.nameIn(&fs, "/l/a", 0, &at) catch return 202;
    whiteout(fs.ctx, &at) catch return 202;
    if (!layerMark(2)) return 222;
    vfs.nameIn(&fs, "/l/m", 0, &at) catch return 203;
    vfs.nameIn(&fs, "/l/n", 0, &to) catch return 203;
    rename_whiteout(fs.ctx, &at, &to) catch return 203;
    if (!layerMark(3)) return 223;
    vfs.nameIn(&fs, "/l/d/x", 0, &at) catch return 204;
    whiteout(fs.ctx, &at) catch return 204;
    if (!layerMark(4)) return 224;
    vfs.nameIn(&fs, "/l/d", 0, &at) catch return 205;
    rmdir_whiteout(fs.ctx, &at) catch return 205;
    if (!layerMark(5)) return 225;
    mkdir_opaque(fs.ctx, &at, 0o755, 0, 0) catch return 206;
    if (!layerMark(6)) return 226;
    // 7: a file with no name, half written and synced (on the orphan list
    // in that commit), the rest written, then named over the whiteout at
    // `/l/a` with one put at `/l/n` in the same call: a copy-up.
    const node = create_unnamed(fs.ctx, 0o644, 0, 0) catch return 207;
    defer vfs.release(&node);
    plan.fill(plan.layer_u, &layer_buf);
    const half = plan.layer_u.len / 2;
    if ((vfs.write(&node, 0, layer_buf[0..half]) catch return 207) != half) return 207;
    vfs.syncAt("/mnt") catch return 227;
    if ((vfs.write(&node, half, layer_buf[half..plan.layer_u.len]) catch return 207) != plan.layer_u.len - half) return 207;
    vfs.nameIn(&fs, "/l/a", 0, &at) catch return 207;
    vfs.nameIn(&fs, "/l/n", 0, &to) catch return 207;
    link_unnamed(fs.ctx, &node, &at, &to) catch return 207;
    if (!layerMark(7)) return 227;
    return 0;
}

/// The steps of `plan.checkSkips` on `/mnt`, each ended by an `fsync`
/// of one file and its mark. 0, or 240 and the step that failed (250
/// and it: its `fsync` committed when it should not have, or did not
/// when it should have).
///
/// No commit by the committer's timer in the middle: a commit of it
/// between a change and the `fsync` that follows has the change, and
/// that `fsync` then rightly commits nothing. Step 7's window is wide: a
/// round of the committer that begins while step 7's commit flushes
/// waits for it, and then commits what was let in (`f` changed again),
/// before step 7 counts its commits (`commitsOf` waits for the round);
/// step 8 then has nothing to commit.
fn persistSkips() u32 {
    const ticks = myfsfs.commit_ticks;
    defer myfsfs.commit_ticks = ticks;
    myfsfs.quietCommitter(100 * timer.HZ);
    // 1: `a` and `b` written, and the file renamed in step 2; `a`
    // synced: a commit, `b` in it.
    vfs.mkdir("/mnt" ++ plan.SKIP_DIR) catch return 241;
    const other = vfs.create("/mnt" ++ plan.SKIP_OTHER) catch return 241;
    vfs.release(&other);
    const a = skipFile(plan.skip_a1) orelse return 241;
    defer vfs.release(&a);
    const b = skipFile(plan.skip_b) orelse return 241;
    defer vfs.release(&b);
    if (skipSync(&a, 1) != .committed) return 251;
    // 2: another file renamed; `b`, in the last commit, synced: nothing
    // committed.
    vfs.rename("/mnt" ++ plan.SKIP_OTHER, "/mnt" ++ plan.SKIP_OTHER_TO) catch return 242;
    if (skipSync(&b, 2) != .skipped) return 252;
    // 3: `c` written after that rename, and synced.
    const c = skipFile(plan.skip_c) orelse return 243;
    defer vfs.release(&c);
    if (skipSync(&c, 3) != .committed) return 253;
    // 4: `a` written again, the second version over the first.
    plan.fill(plan.skip_a2, &layer_buf);
    if ((vfs.write(&a, 0, layer_buf[0..plan.skip_a2.len]) catch return 244) != plan.skip_a2.len) return 244;
    if (skipSync(&a, 4) != .committed) return 254;
    // 5: `b` cut short.
    vfs.truncate(&b, plan.SKIP_B_CUT) catch return 245;
    if (skipSync(&b, 5) != .committed) return 255;
    // 6: `p` written and synced; then `q`, with `p`'s bit, made and
    // written (inode numbers are given in order and never again: those
    // between are made and taken away), and `p` synced: a commit.
    const p = skipFile(plan.skip_p) orelse return 246;
    defer vfs.release(&p);
    if (vfs.sync(&p, false)) |_| {} else |_| return 246;
    const p_ino = (vfs.metaOf(&p) orelse return 246).ino;
    var tries: usize = 0;
    while (true) : (tries += 1) {
        if (tries > 2 * myfsfs.Touched.BITS) return 246;
        const t = vfs.create("/mnt/s/t") catch return 246;
        const t_ino = (vfs.metaOf(&t) orelse return 246).ino;
        vfs.release(&t);
        vfs.unlink("/mnt/s/t") catch return 246;
        if (myfsfs.Touched.sameBit(p_ino, t_ino + 1)) break;
    }
    const q = skipFile(plan.skip_q) orelse return 246;
    defer vfs.release(&q);
    if (!myfsfs.Touched.sameBit(p_ino, (vfs.metaOf(&q) orelse return 246).ino)) return 246;
    if (skipSync(&p, 6) != .committed) return 256;
    // 7: `f` written and synced, and while that commit flushes (it lets
    // changes in), `f` written again, `g` made and written, both into the
    // volume, and the file of step 2 renamed again: the next commit's.
    const f = skipFile(plan.skip_f1) orelse return 247;
    defer vfs.release(&f);
    persist_flight = 1;
    myfsfs.flight_hook = persistFlightHook;
    const step7 = skipSync(&f, 7);
    myfsfs.flight_hook = null;
    if (persist_flight != 0) return persist_flight;
    if (step7 != .committed) return 257;
    // 8: `f`, changed while that commit flushed, synced: a commit.
    if (skipSync(&f, 8) != .committed) return 258;
    return 0;
}

/// What `persistFlightHook` found wrong (0: nothing, 1: it did not run).
var persist_flight: u32 = 1;

/// Step 7's changes, made while its commit flushes.
fn persistFlightHook() void {
    persist_flight = persistFlight();
}

fn persistFlight() u32 {
    const f = vfs.lookup("/mnt" ++ plan.skip_f1.path) orelse return 270;
    defer vfs.release(&f);
    plan.fill(plan.skip_f2, &layer_buf);
    if ((vfs.write(&f, 0, layer_buf[0..plan.skip_f2.len]) catch return 271) != plan.skip_f2.len) return 271;
    myfsfs.writeBackNode(&f);
    const g = skipFile(plan.skip_g) orelse return 272;
    defer vfs.release(&g);
    myfsfs.writeBackNode(&g);
    vfs.rename("/mnt" ++ plan.SKIP_OTHER_TO, "/mnt" ++ plan.SKIP_OTHER_LAST) catch return 273;
    return 0;
}

/// The file `f` made under `/mnt` and written whole; held.
fn skipFile(f: plan.File) ?vfs.Node {
    var path: [32]u8 = undefined;
    const node = vfs.create(std.fmt.bufPrint(&path, "/mnt{s}", .{f.path}) catch return null) catch return null;
    plan.fill(f, &layer_buf);
    if ((vfs.write(&node, 0, layer_buf[0..f.len]) catch 0) != f.len) {
        vfs.release(&node);
        return null;
    }
    return node;
}

/// `fsync` of `node`, then the mark of step `step`: whether it
/// committed.
fn skipSync(node: *const vfs.Node, step: u64) enum { committed, skipped, failed } {
    const before = (myfsfs.commitsOf("/mnt") orelse return .failed).commits;
    vfs.sync(node, false) catch return .failed;
    const after = (myfsfs.commitsOf("/mnt") orelse return .failed).commits;
    var line: [48]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&line, "MYOS_MYFS_REC S skip{d}\n", .{step}) catch unreachable);
    return if (after != before) .committed else .skipped;
}

/// The second boot: what the syncs promised. 0, or 100 and the promise
/// broken (`plan.checkSkips`), or 230 without the volume.
fn skipsRead() u32 {
    const fs = vfs.fsMountedAt("/mnt") orelse return 230;
    const broken = plan.checkSkips(LayerReader{ .fs = fs }, .{ .skips = plan.SKIP_STEPS }, &layer_check_buf);
    return if (broken == 0) 0 else 100 + broken;
}

/// Sync `/mnt`, then say the mark of step `step`.
fn layerMark(step: u64) bool {
    vfs.syncAt("/mnt") catch return false;
    var line: [48]u8 = undefined;
    serial.puts(std.fmt.bufPrint(&line, "MYOS_MYFS_REC S layer{d}\n", .{step}) catch unreachable);
    return true;
}

/// The volume through the mounted filesystem's calls, for
/// `plan.checkLayers`.
const LayerReader = struct {
    fs: vfs.Fs,

    pub fn entry(r: LayerReader, path: []const u8) plan.LayerKind {
        var what: vfs.What = .{};
        var target: [64]u8 = undefined;
        vfs.whatIn(&r.fs, path, &what, &target);
        if (what.whiteout) return .whiteout;
        return switch (what.kind) {
            .none => .none,
            .file => .file,
            .directory => if (what.opaque_dir) .opaque_dir else .directory,
            else => .other,
        };
    }

    pub fn contents(r: LayerReader, path: []const u8, buf: []u8) ?[]const u8 {
        const node = r.fs.lookup(r.fs.ctx, path) orelse return null;
        defer vfs.release(&node);
        var n: usize = 0;
        while (n < buf.len) {
            const got = vfs.readChecked(&node, n, buf[n..]) catch return null;
            if (got == 0) break;
            n += got;
        }
        return buf[0..n];
    }
};

/// The second boot: the layer as after its last step. 0, or 100 and the
/// promise broken (`plan.checkLayers`), or 230 without the volume.
fn layersRead() u32 {
    const fs = vfs.fsMountedAt("/mnt") orelse return 230;
    const broken = plan.checkLayers(LayerReader{ .fs = fs }, .{ .layers = plan.LAYER_STEPS }, &layer_check_buf);
    return if (broken == 0) 0 else 100 + broken;
}

// A file in pieces, read ahead by its extents (`myfsfs.objectAhead`) or
// by its chain (`fatfs.objectAhead`)

const PIECES_BLOCKS = 512;

const fatfs = kernel_root.kernel.fs.fatfs;

/// The volume the files in pieces are on: the test disk's myfs partition,
/// or its FAT32 one.
var pieces_on_fat = false;

noinline fn piecesMount() bool {
    if (pieces_on_fat) fatfs.mount("nvme0n1p2", "/mnt", false) catch return false else myfsfs.mount("nvme0n1p4", "/mnt", false) catch return false;
    return true;
}

noinline fn piecesUnmount() bool {
    if (pieces_on_fat) fatfs.unmount("/mnt") catch return false else myfsfs.unmount("/mnt") catch return false;
    return true;
}

/// What the disk was asked for a file read cold: requests, and blocks
/// read ahead. (Not locals of the functions below: a volume is mounted
/// and read under them, deep.)
const ColdRead = struct { requests: u64 = 0, ahead: u64 = 0 };
var cold_whole: ColdRead = .{};
var cold_pieces: ColdRead = .{};
var cold_odd: ColdRead = .{};

noinline fn diskAsked() ColdRead {
    const s = pagecache.stats();
    return .{ .requests = s.read_requests, .ahead = s.readahead_pages };
}

/// The file at `path` (`PIECES_BLOCKS` blocks, block `i` full of the byte
/// `i`) read from its start: whether it is as written; what the disk was
/// asked for it in `out`.
noinline fn readWhole512(path: []const u8, out: *ColdRead) bool {
    const n = vfs.lookup(path) orelse return false;
    defer vfs.release(&n);
    const before = diskAsked();
    const piece = big[0 .. 64 * 1024];
    var at: usize = 0;
    while (at < PIECES_BLOCKS * 4096) : (at += piece.len) {
        if ((vfs.readChecked(&n, at, piece) catch return false) != piece.len) return false;
        for (0..piece.len / 4096) |i| {
            const want: u8 = @truncate(at / 4096 + i);
            if (piece[i * 4096] != want or piece[i * 4096 + 4095] != want) return false;
        }
    }
    const after = diskAsked();
    out.* = .{ .requests = after.requests - before.requests, .ahead = after.ahead - before.ahead };
    return true;
}

/// `readWhole512` with nothing of the volume in memory.
fn coldRead(path: []const u8, out: *ColdRead) bool {
    if (!piecesUnmount()) return false;
    _ = pagecache.dropAll();
    if (!piecesMount()) return false;
    return readWhole512(path, out);
}

noinline fn writeBlocks(path: []const u8, first: usize, count: usize, fill: ?usize) bool {
    const node = vfs.lookup(path) orelse (vfs.create(path) catch return false);
    defer vfs.release(&node);
    const block = read_buf[0..4096];
    for (first..first + count) |i| {
        @memset(block, @truncate(fill orelse i));
        if ((vfs.write(&node, i * 4096, block) catch return false) != 4096) return false;
    }
    // Into the volume now, so that the files written in turns are in
    // pieces on it: written back later, each file's pages would go
    // together (what delayed allocation is for).
    if (pieces_on_fat) fatfs.writeBackNode(&node) else myfsfs.writeBackNode(&node);
    return true;
}

/// Three files of 2 MiB on the test disk's volume: one written in one go;
/// one in pieces of 16 blocks with 128 blocks of another file after each;
/// one block by block in turns with another, so it has every other block.
/// Each read from its start, cold: the one in pieces is read ahead as far
/// as the file goes and in a request or two a piece, where the device's
/// look for sequences read on past each piece (193 requests and 1920
/// blocks for its 512, measured before); the one of single blocks is not
/// read a request a block. For `onThread`.
pub fn readAheadByFile() u32 {
    pieces_on_fat = false;
    return readAheadChecks();
}

/// The same on the FAT32 volume, whose chains are what the extents are
/// there (`fatfs.objectAhead`); without the file of every other block
/// (its clusters are an eighth of a page: every page of the device holds
/// some of both files).
pub fn readAheadByFileFat() u32 {
    pieces_on_fat = true;
    defer pieces_on_fat = false;
    return readAheadChecks();
}

fn readAheadChecks() u32 {
    if (!piecesMount()) return 1;
    var failed = piecesMade();
    if (failed == 0) failed = piecesRead();
    piecesGone();
    if (!piecesUnmount()) return 60;
    _ = pagecache.dropAll();
    return failed;
}

noinline fn piecesGone() void {
    vfs.unlink("/mnt/whole") catch {};
    vfs.unlink("/mnt/pieces") catch {};
    vfs.unlink("/mnt/filler") catch {};
    vfs.unlink("/mnt/odd") catch {};
    vfs.unlink("/mnt/even") catch {};
}

fn piecesMade() u32 {
    if (!writeBlocks("/mnt/whole", 0, PIECES_BLOCKS, null)) return 3;
    for (0..PIECES_BLOCKS / 16) |p| {
        if (!writeBlocks("/mnt/pieces", p * 16, 16, null)) return 6;
        if (!writeBlocks("/mnt/filler", p * 128, 128, 0)) return 7;
    }
    if (!pieces_on_fat) {
        for (0..PIECES_BLOCKS) |i| {
            if (!writeBlocks("/mnt/odd", i, 1, null) or !writeBlocks("/mnt/even", i, 1, null)) return 10;
        }
    }
    vfs.syncAt("/mnt") catch return 11;
    return 0;
}

fn piecesRead() u32 {
    if (!coldRead("/mnt/whole", &cold_whole)) return 20;
    if (!coldRead("/mnt/pieces", &cold_pieces)) return 21;
    // (The volume's own blocks are read too: a FAT's table and its
    // directories are more of them.)
    const own: u64 = if (pieces_on_fat) 192 else 64;
    if (cold_whole.ahead > PIECES_BLOCKS + own or cold_whole.requests > 48 + own / 4) return 30;
    // In pieces: its blocks and no others, a request or two a piece.
    if (cold_pieces.ahead > PIECES_BLOCKS + own) return 31;
    if (cold_pieces.requests > 3 * (PIECES_BLOCKS / 16) + own / 4) return 32;
    if (pieces_on_fat) return 0;
    if (!coldRead("/mnt/odd", &cold_odd)) return 22;
    // Every other block: with the blocks between, in a few requests.
    if (cold_odd.ahead > 2 * PIECES_BLOCKS + 64) return 33;
    if (cold_odd.requests > PIECES_BLOCKS / 4) return 34;
    return 0;
}
