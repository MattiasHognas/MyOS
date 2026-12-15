//! What the filesystems on block devices share once they are mounted
//! (FAT32, `fatfs.zig`; EROFS, `erofsfs.zig`; myfs, `myfsfs.zig`): one table of the volumes
//! `mount(2)` has put at directories, mounting and unmounting, and the
//! counting of the files of a volume that nodes hold, which is what makes
//! a volume busy; and, for those that read and write through the page
//! cache (myfs, FAT32), a partition's cached pages as a block device
//! (`Cached`, whose disk waits are the cache's I/O threads'); and the
//! thread that gives up mappings' holds on files
//! where the region that held one could not (`releaseLater`), and takes
//! apart the mounts no table holds any more (`reapSoon`).
//!
//! Mounts and unmounts are made one at a time (`table_lock`: opening a
//! volume reads the disk, so a mutex); paths are walked meanwhile (the VFS
//! pins a mount while a call uses it). A device holds one volume at a
//! time, whatever its format, and a directory one mount.
//!
//! A filesystem keeps a `Mounted` in its volume and gives `mount` the
//! function that opens a volume on a device (allocating it, logging what
//! it found or why it found nothing) and the one that makes its `vfs.Fs`,
//! whose `ctx` is the `Mounted`. A file a node holds is a small block of
//! the heap with `mounted` and `refs` fields; `Files` counts them.

const std = @import("std");
const vfs = @import("../vfs.zig");
const blk = @import("../block/device.zig");
const registry = @import("../block/registry.zig");
const Partition = @import("../block/partition.zig").Partition;
const heap = @import("../heap.zig");
const Mutex = @import("../sync/mutex.zig").Mutex;
const SpinLock = @import("../sync/spinlock.zig").SpinLock;
const WaitQueue = @import("../sync/wait_queue.zig").WaitQueue;
const pagecache = @import("../pagecache.zig");
const thread = @import("../thread.zig");
const timer = @import("../timer.zig");
const build_options = @import("build_options");

const log = std.log.scoped(.mount);

/// A volume, mounted: what every filesystem on a block device has.
pub const Mounted = struct {
    /// Around the filesystem's reader: one call in it at a time (its
    /// buffers are the volume's, and reading the disk sleeps).
    lock: Mutex = .{},
    /// Files of it held by nodes.
    open: std.atomic.Value(u32) = .init(0),
    dev: *const blk.Device,
    /// Where it is mounted (the VFS keeps a pointer to it); this module's.
    path: []u8 = &.{},
    /// Free the volume this is in, once nothing reaches it.
    destroy: *const fn (m: *Mounted) void,
    /// Let go of what the volume holds only to have it at hand (the
    /// page-cache objects of files that were read, `filemap.zig`), each
    /// of which holds a file: before it is unmounted, so that they do not
    /// make it busy.
    uncache: ?*const fn (m: *Mounted) void = null,
    /// The volume was found busy after `uncache`, and stays mounted: what
    /// `uncache` stopped (the committer's write-back of its files, which
    /// holds them) goes on.
    kept: ?*const fn (m: *Mounted) void = null,
};

pub const MountError = error{
    /// No block device of that name.
    NoDevice,
    /// The device, or the directory, has a filesystem mounted already.
    Busy,
    /// Not a volume of the format asked for, or a damaged one (logged).
    Unrecognized,
    /// The device failed a read.
    Io,
    OutOfMemory,
    /// The mount table is full.
    TooManyMounts,
    /// Read-write asked of a device that cannot be written.
    ReadOnly,
};

/// Open a volume on `dev` (called `name`), allocated with its `Mounted`
/// (whose `dev` and `destroy` it sets): the filesystem's part of `mount`.
pub const Open = *const fn (dev: *const blk.Device, name: []const u8, read_only: bool) MountError!*Mounted;

/// The volumes mounted, and the lock that makes one mount or unmount at
/// a time.
var table_lock: Mutex = .{};
var volumes: [vfs.MAX_MOUNTS]?*Mounted = @splat(null);

/// Mount the volume `open` finds on the block device `device` at `path`
/// (an absolute, normalized path of a directory: the caller has checked),
/// with the filesystem `fsOf` makes of it; `read_only` unless the
/// filesystem can be written and is asked to be.
pub fn mount(device: []const u8, path: []const u8, read_only: bool, open: Open, fsOf: *const fn (m: *Mounted) vfs.Fs) MountError!void {
    return mountWith(device, path, read_only, .{}, open, fsOf);
}

/// `mount` with the mount's `flags` (`vfs.MountFlags`).
pub fn mountWith(device: []const u8, path: []const u8, read_only: bool, flags: vfs.MountFlags, open: Open, fsOf: *const fn (m: *Mounted) vfs.Fs) MountError!void {
    const dev = registry.find(device) orelse return error.NoDevice;
    return mountDeviceWith(dev, device, path, read_only, flags, open, fsOf);
}

/// `mount` of a device that need not be in the registry (a test's, or
/// one recorded): it must stay where it is while it is mounted.
pub fn mountDevice(dev: *const blk.Device, device: []const u8, path: []const u8, read_only: bool, open: Open, fsOf: *const fn (m: *Mounted) vfs.Fs) MountError!void {
    return mountDeviceWith(dev, device, path, read_only, .{}, open, fsOf);
}

fn mountDeviceWith(dev: *const blk.Device, device: []const u8, path: []const u8, read_only: bool, flags: vfs.MountFlags, open: Open, fsOf: *const fn (m: *Mounted) vfs.Fs) MountError!void {
    startReleaser();
    table_lock.lock();
    defer table_lock.unlock();
    if (vfs.isMountPoint(path)) return error.Busy;
    const o = try openInto(dev, device, path, read_only, open);
    install(o.slot, o.m, fsOf, device, read_only, flags) catch |e| {
        undo(o.m);
        return e;
    };
}

/// The volume on `dev` as the root filesystem, in place of the one there
/// is (the archive the kernel was started with): the system's image on
/// the disk (`sysdisk.zig`). It stays for good.
pub fn mountRoot(dev: *const blk.Device, device: []const u8, read_only: bool, open: Open, fsOf: *const fn (m: *Mounted) vfs.Fs) MountError!void {
    startReleaser();
    table_lock.lock();
    defer table_lock.unlock();
    const o = try openInto(dev, device, "/", read_only, open);
    installRoot(o.slot, o.m, fsOf, device, read_only);
}

/// The volume on `dev` opened and kept, in no place of the VFS: its
/// `vfs.Fs` in `out`, for the caller to put where it wants (a layer of an
/// overlay: `overlay.zig`). It stays for good.
pub fn attach(dev: *const blk.Device, device: []const u8, read_only: bool, open: Open, fsOf: *const fn (m: *Mounted) vfs.Fs, out: *vfs.Fs) MountError!void {
    startReleaser();
    table_lock.lock();
    defer table_lock.unlock();
    const o = try openInto(dev, device, "", read_only, open);
    installNowhere(o.slot, o.m, fsOf, out);
}

/// Whether a volume is open on `dev`: mounted, the root, or laid under
/// it (`attach`).
pub fn holds(dev: *const blk.Device) bool {
    table_lock.lock();
    defer table_lock.unlock();
    for (volumes) |slot| {
        if (slot) |m| if (m.dev == dev) return true;
    }
    return false;
}

// A block device written as a whole (`block/devnode.zig`) and a volume
// on it exclude each other, both ways: a device, its disk or a partition
// of it that has a volume open on it is not opened for writing, and one
// open for writing has no volume opened on it, its disk or a partition
// of it (`error.Busy`). As Linux built without `BLK_DEV_WRITE_MOUNTED`
// (a writer and a mount each refuse the other with `EBUSY`). Claimed and
// checked under `table_lock`; given back without it.

/// The opens for writing of each device of the registry, by its place
/// there (a place is never another device's).
var writers: [registry.CAPACITY]std.atomic.Value(u32) = @splat(.init(0));

/// `dev`'s place in the registry, or null if it is not there.
fn placeOf(dev: *const blk.Device) ?usize {
    var it = registry.iterator();
    var i: usize = 0;
    while (it.next()) |one| : (i += 1) {
        if (one == dev) return i;
    }
    return null;
}

/// Whether `a` and `b` share blocks: one device, or a disk and a
/// partition of it.
fn overlaps(a: *const blk.Device, b: *const blk.Device) bool {
    return a == b or Partition.diskOf(a) == b or Partition.diskOf(b) == a;
}

/// Whether a device that shares blocks with `dev` is open for writing.
/// Under `table_lock`.
fn written(dev: *const blk.Device) bool {
    var it = registry.iterator();
    var i: usize = 0;
    while (it.next()) |one| : (i += 1) {
        if (writers[i].load(.acquire) != 0 and overlaps(one, dev)) return true;
    }
    return false;
}

/// `dev` (of the registry) taken for writing as a whole, once more:
/// false, and nothing taken, while a volume is open on it, on its disk
/// or on a partition of it. Given back with `releaseWrite`.
pub fn claimWrite(dev: *const blk.Device) bool {
    table_lock.lock();
    defer table_lock.unlock();
    for (volumes) |slot| {
        if (slot) |m| if (overlaps(m.dev, dev)) return false;
    }
    const i = placeOf(dev) orelse return false;
    _ = writers[i].fetchAdd(1, .acq_rel);
    return true;
}

/// One more holder of a claim `claimWrite` gave (a second holder of the
/// open file's node), given back with `releaseWrite` as well.
pub fn retainWrite(dev: *const blk.Device) void {
    const i = placeOf(dev) orelse return;
    _ = writers[i].fetchAdd(1, .acq_rel);
}

/// A claim of `claimWrite` (or `retainWrite`) given back.
pub fn releaseWrite(dev: *const blk.Device) void {
    const i = placeOf(dev) orelse return;
    _ = writers[i].fetchSub(1, .acq_rel);
}

const Opened = struct { slot: *?*Mounted, m: *Mounted };

/// The volume on `dev` opened, with a slot of the table for it (not yet
/// in it) and `path` as its own: "/" for the root and "" for a volume in
/// no place, at which nothing is mounted or unmounted by this module.
/// Under `table_lock`. Its frame, and its callers', are small: the
/// volume is read under them (deep, on a kernel stack), so what is done
/// with its `vfs.Fs` is done by functions of their own, after.
fn openInto(dev: *const blk.Device, device: []const u8, path: []const u8, read_only: bool, open: Open) MountError!Opened {
    if (written(dev)) return error.Busy;
    var free: ?*?*Mounted = null;
    for (&volumes) |*slot| {
        if (slot.*) |m| {
            if (m.dev == dev) return error.Busy;
        } else if (free == null) free = slot;
    }
    const slot = free orelse return error.TooManyMounts;
    const own_path = try heap.allocator.dupe(u8, path);
    errdefer heap.allocator.free(own_path);
    const m = try open(dev, device, read_only);
    m.path = own_path;
    return .{ .slot = slot, .m = m };
}

/// A volume `openInto` gave, let go of.
noinline fn undo(m: *Mounted) void {
    const path = m.path;
    m.destroy(m);
    heap.allocator.free(path);
}

/// The volume `m`, opened, put in the VFS and the table. Not inlined: its
/// `vfs.Fs` and its log line would be in `mountDevice`'s frame, under
/// which the volume is read (deep, on a kernel stack).
noinline fn install(slot: *?*Mounted, m: *Mounted, fsOf: *const fn (m: *Mounted) vfs.Fs, device: []const u8, read_only: bool, flags: vfs.MountFlags) MountError!void {
    try vfs.mountOwned(m.path, onDevice(m, fsOf), flags, &gone);
    slot.* = m;
    log.info("{s}: mounted {s} at {s}", .{ device, if (read_only) "read-only" else "read-write", m.path });
}

noinline fn installRoot(slot: *?*Mounted, m: *Mounted, fsOf: *const fn (m: *Mounted) vfs.Fs, device: []const u8, read_only: bool) void {
    vfs.mountRoot(onDevice(m, fsOf));
    slot.* = m;
    log.info("{s}: the root, {s}", .{ device, if (read_only) "read-only" else "read-write" });
}

noinline fn installNowhere(slot: *?*Mounted, m: *Mounted, fsOf: *const fn (m: *Mounted) vfs.Fs, out: *vfs.Fs) void {
    out.* = onDevice(m, fsOf);
    slot.* = m;
}

/// The filesystem `fsOf` makes of the volume `m`, with the device it is on
/// (`vfs.Fs.device`, for `/proc/mounts`).
fn onDevice(m: *Mounted, fsOf: *const fn (m: *Mounted) vfs.Fs) vfs.Fs {
    var fs = fsOf(m);
    fs.device = m.dev.name;
    return fs;
}

pub const UnmountError = error{ NotMounted, Busy };

/// Unmount the volume `mount` put at `path`: `error.Busy` while a file of
/// it is open or a call is in it. Filesystems the kernel mounted itself
/// (the root, `/tmp`) are not this module's: `error.NotMounted`.
pub fn unmount(path: []const u8) UnmountError!void {
    // (The root stays, and a volume in no place has no path: `mountRoot`,
    // `attach`.)
    if (path.len <= 1) return error.NotMounted;
    {
        table_lock.lock();
        defer table_lock.unlock();
        for (volumes) |slot| {
            const m = slot orelse continue;
            if (!std.mem.eql(u8, m.path, path)) continue;
            if (m.uncache) |f| f(m);
        }
    }
    // Mappings gone a moment ago, and what was cached, hold their files
    // no longer.
    drainLater();
    table_lock.lock();
    defer table_lock.unlock();
    // The caller's table's mount at the path (another view's may be at
    // the same path), if it is a volume: out of that table, and taken
    // apart if no other holds it.
    const at = vfs.mountTextAt(path) orelse return error.NotMounted;
    const mine = for (volumes) |slot| {
        if (slot) |m| if (m.path.ptr == at) break true;
    } else false;
    if (!mine) return error.NotMounted;
    const u = vfs.unmountFrom(path) catch |e| {
        for (volumes) |slot| {
            const m = slot orelse continue;
            if (std.mem.eql(u8, m.path, path)) if (m.kept) |f| f(m);
        }
        return switch (e) {
            error.Busy => error.Busy,
            error.NotMounted => error.NotMounted,
        };
    };
    for (&volumes) |*slot| {
        const m = slot.* orelse continue;
        if (m.path.ptr != u.path.ptr) continue;
        // Still in another table: it goes when the last lets it go
        // (`gone`); what `uncache` stopped goes on meanwhile.
        if (!u.last) {
            if (m.kept) |f| f(m);
            return;
        }
        slot.* = null;
        log.info("{s}: unmounted from {s}", .{ m.dev.name, m.path });
        heap.allocator.free(m.path);
        m.destroy(m);
        return;
    }
    return;
}

/// A volume no mount table holds any more, taken apart by the VFS
/// (`vfs.reapGone`, from the releaser: `reapSoon`): what `unmount` does,
/// for a mount whose last table went with the last process of a view.
const gone: vfs.Release = .{ .prepare = goneUncache, .kept = goneKept, .free = goneFree };

fn goneUncache(fs: *const vfs.Fs) void {
    {
        table_lock.lock();
        defer table_lock.unlock();
        const m = mountedOf(fs.ctx);
        if (m.uncache) |f| f(m);
    }
    drainLater();
}

fn goneKept(fs: *const vfs.Fs) void {
    const m = mountedOf(fs.ctx);
    if (m.kept) |f| f(m);
}

fn goneFree(_: []const u8, fs: *const vfs.Fs) void {
    table_lock.lock();
    defer table_lock.unlock();
    const m = mountedOf(fs.ctx);
    for (&volumes) |*slot| {
        if (slot.* != m) continue;
        slot.* = null;
        log.info("{s}: unmounted from {s}, with the last view that had it", .{ m.dev.name, m.path });
        heap.allocator.free(m.path);
        m.destroy(m);
        return;
    }
}

/// How many volumes are mounted: for tests.
pub fn mountedCount() usize {
    var n: usize = 0;
    for (volumes) |v| n += @intFromBool(v != null);
    return n;
}

/// The `Mounted` a filesystem's `Fs.ctx` is.
pub fn mountedOf(ctx: *anyopaque) *Mounted {
    return @ptrCast(@alignCast(ctx));
}

/// `vfs.Fs.busy`: a file of the volume is held.
pub fn busy(ctx: *anyopaque) bool {
    return mountedOf(ctx).open.load(.acquire) != 0;
}

/// A disk's reads for a reader (`fat32.Disk.read`, `erofs.Disk.read`,
/// whose `ctx` is the device): any failure is `error.Io`.
pub fn diskRead(ctx: *const anyopaque, lba: u64, count: u32, buf: []u8) error{Io}!void {
    const dev: *const blk.Device = @ptrCast(@alignCast(ctx));
    dev.read(lba, count, buf) catch return error.Io;
}

/// `diskRead`'s writes and flushes (`fat32.Disk.write`, `.flush`).
pub fn diskWrite(ctx: *const anyopaque, lba: u64, count: u32, data: []const u8) error{Io}!void {
    const dev: *const blk.Device = @ptrCast(@alignCast(ctx));
    dev.write(lba, count, data) catch return error.Io;
}

/// `diskRead`'s flush: the device's volatile cache written out.
pub fn diskFlush(ctx: *const anyopaque) error{Io}!void {
    const dev: *const blk.Device = @ptrCast(@alignCast(ctx));
    dev.flush() catch return error.Io;
}

// A partition through the page cache

/// A partition's cached pages as a block device for a filesystem (myfs,
/// FAT32): its blocks are the cache's pages of the partition
/// (`pagecache.openDevice`), and its flush the cache's `sync` of it,
/// which writes back every page dirtied before it and then flushes the
/// device. A block the cache does not have is read with the missing
/// blocks after it as one request, and sequential reads are read ahead
/// (`pagecache_core`'s runs and `Readahead`); the requests, the write-
/// backs of a `sync` and its flush are done by the cache's I/O threads
/// (`pagecache.ioThread`), on stacks of their own: a filesystem reaches
/// here below a path walk, the VFS and its own structures, and the
/// driver's wait below that is more than a kernel stack has room for.
/// The caller only waits for a page's state, as shallow as a mutex.
pub const Cached = struct {
    inner: *const blk.Device,
    obj: *pagecache.Object,
    /// The reads now are of blocks a file's read-ahead has had made ready
    /// (`filemap.Fs.ahead`): not looked at for a sequence on the device,
    /// which would read on past the file's piece; or a write-back's tree
    /// nodes. The volume's, set around such reads by a caller alone in
    /// the volume (FAT32: under its lock; myfs: in a change); readers in
    /// parallel read such blocks through `quietDevice` instead.
    quiet: bool = false,

    const dev_ops: blk.Ops = .{ .read = devRead, .write = devWrite, .flush = devFlush, .write_fua = devWriteFua };
    const read_only_ops: blk.Ops = .{ .read = devRead, .flush = devFlush };
    const quiet_ops: blk.Ops = .{ .read = devReadQuiet, .flush = devFlush };

    /// The cached blocks as a device of their own, to give a filesystem's
    /// reader in place of the disk; read-only if asked.
    pub fn device(c: *Cached, read_only: bool) blk.Device {
        return .{ .name = c.inner.name, .block_size = c.inner.block_size, .blocks = c.inner.blocks, .ctx = c, .ops = if (read_only) &read_only_ops else &dev_ops };
    }

    /// The cached blocks as a device that only reads, by a way the
    /// device's look for sequences does not see: for blocks a file's
    /// read-ahead had made ready, read by readers in parallel (where
    /// `quiet`, one flag of the volume's, would be one reader's for
    /// all).
    pub fn quietDevice(c: *Cached) blk.Device {
        return .{ .name = c.inner.name, .block_size = c.inner.block_size, .blocks = c.inner.blocks, .ctx = c, .ops = &quiet_ops };
    }

    fn of(ctx: *anyopaque) *Cached {
        return @ptrCast(@alignCast(ctx));
    }

    /// Through the cache: from memory as far as it has the pages, the
    /// rest read (and read ahead) by the I/O threads.
    fn devRead(ctx: *anyopaque, lba: u64, _: u32, buf: []u8) blk.Error!void {
        const c = of(ctx);
        // (One read, the read-ahead before it where it is wanted: `read`
        // and `readPlain` side by side were two reads' temporaries in a
        // frame that is under every block a filesystem reads.)
        const offset = lba * c.inner.block_size;
        if (!c.quiet) pagecache.ahead(c.obj, offset, buf.len);
        const n = pagecache.readPlain(c.obj, offset, buf) catch return error.Io;
        if (n != buf.len) return error.Io;
    }

    fn devReadQuiet(ctx: *anyopaque, lba: u64, _: u32, buf: []u8) blk.Error!void {
        const c = of(ctx);
        const n = pagecache.readPlain(c.obj, lba * c.inner.block_size, buf) catch return error.Io;
        if (n != buf.len) return error.Io;
    }

    /// Into the cache's pages; a page written in part is read first (by
    /// the I/O threads).
    fn devWrite(ctx: *anyopaque, lba: u64, _: u32, data: []const u8) blk.Error!void {
        const c = of(ctx);
        const n = pagecache.write(c.obj, lba * c.inner.block_size, data) catch return error.Io;
        if (n != data.len) return error.Io;
    }

    /// Into the cache's pages, and on the medium when it returns: the
    /// cache's `syncDurable`, whose writes have Force Unit Access where
    /// the disk has it, and which flushes only for pages written back
    /// without it since the last flush. A filesystem's commit block,
    /// written after a flush of what it points to: one request where a
    /// write and a `flush` would be two, and two waits for the disk's
    /// cache. Anything else written to the device and not yet written
    /// back goes with it, with Force Unit Access too: in a commit, the
    /// blocks of the changes it lets in while it waits for the device
    /// (`docs/persistence.md`, "Changes while a commit flushes"), so the
    /// commit's wait grows with what other writers wrote meanwhile.
    fn devWriteFua(ctx: *anyopaque, lba: u64, _: u32, data: []const u8) blk.Error!void {
        const c = of(ctx);
        const n = pagecache.write(c.obj, lba * c.inner.block_size, data) catch return error.Io;
        if (n != data.len) return error.Io;
        pagecache.syncDurable(c.obj) catch return error.Io;
    }

    /// Everything written before is on the medium: the cache's `sync`,
    /// which also says `error.Io` while the object has a sticky error (a
    /// page whose write-back failed, a flush that failed).
    fn devFlush(ctx: *anyopaque) blk.Error!void {
        const c = of(ctx);
        pagecache.sync(c.obj) catch return error.Io;
    }
};

// Paths looked up before

/// A volume's cache of paths looked up: what each named when it was last
/// asked (`V`, the filesystem's own: an inode, a directory entry), or
/// that it named nothing. Before the VFS had its cache of names, it asked
/// a filesystem by whole paths, several times a system call
/// (`syscall.named`: does it exist, is it a directory, its mode, then
/// the call itself), and each time the filesystem walked the path from
/// its root, through every directory on the way: a `stat` of a name in a
/// directory of 10 000 took 70 times Linux's time on myfs, 1600 on FAT32
/// and 5000 on EROFS (measured 2026-11-30). With this cache, 10, 370 and 7
/// times (measured 2026-12-01): random names in a directory of 10 000 are
/// mostly not among the `SLOTS` kept, and a name not kept is walked as
/// before. Since the VFS's cache of names (`names_core.zig`) a filesystem
/// is asked about a path only when the VFS does not have it, a name at a
/// time (`vfs.Fs.what`), and for a file's node by its handle; this cache
/// still serves those questions and the calls the VFS does not keep
/// (`meta_of`, `mode_of`, a listing's directory).
///
/// By the path's bytes as given (normalized by the VFS, links followed
/// before it asks), so two spellings of one FAT name are two entries of
/// the cache. `SLOTS` entries, one for each hash: a new path takes the
/// place of the one there. A path longer than `PATH_MAX` is not kept.
///
/// What is kept holds until the volume changes: a filesystem that can
/// change calls `changed` at every change (of anything at all: a name,
/// a size, a time), which forgets everything at once, in constant time.
/// The volume's lock is the cache's.
pub fn Names(comptime V: type) type {
    return struct {
        const Self = @This();
        pub const SLOTS = 256;
        pub const PATH_MAX = 119;

        const Slot = struct {
            /// The generation it was put in (0: never).
            gen: u32 = 0,
            hash: u32 = 0,
            len: u8 = 0,
            found: bool = false,
            path: [PATH_MAX]u8 = undefined,
            value: V = undefined,
        };

        /// From the heap (some 60 KiB): null without memory, and then
        /// nothing is kept.
        slots: ?*[SLOTS]Slot = null,
        gen: u32 = 1,
        /// Looked for, and of those found (named something or nothing):
        /// for tests.
        asked: u64 = 0,
        hits: u64 = 0,

        /// Ready to keep names: its slots from the heap (without memory it keeps
        /// nothing, and every lookup asks the filesystem).
        pub fn init(self: *Self) void {
            self.* = .{};
            const slots = heap.allocator.create([SLOTS]Slot) catch return;
            for (slots) |*s| s.gen = 0;
            self.slots = slots;
        }

        /// Give the slots back.
        pub fn deinit(self: *Self) void {
            if (self.slots) |s| heap.allocator.destroy(s);
            self.slots = null;
        }

        /// The volume changed: nothing kept is known any more.
        pub fn changed(self: *Self) void {
            self.gen +%= 1;
            if (self.gen == 0) {
                // Wrapped: a slot of four thousand million changes ago
                // would look current.
                if (self.slots) |slots| for (slots) |*s| {
                    s.gen = 0;
                };
                self.gen = 1;
            }
        }

        /// FNV-1a, folded: the standard library's hashes take kilobytes
        /// of stack unoptimized, and this is under every path looked up.
        fn hashOf(path: []const u8) u32 {
            var h: u64 = 0xcbf29ce484222325;
            for (path) |c| h = (h ^ c) *% 0x100000001b3;
            return @truncate(h ^ (h >> 32));
        }

        /// What `get` knows of a path.
        pub const Found = union(enum) {
            /// Not kept: the filesystem is to be asked.
            unknown,
            /// It named nothing when last asked.
            nothing,
            /// What it named.
            value: *const V,
        };

        /// What was kept for `path`, if anything.
        pub fn get(self: *Self, path: []const u8) Found {
            self.asked += 1;
            const slots = self.slots orelse return .unknown;
            if (path.len == 0 or path.len > PATH_MAX) return .unknown;
            const h = hashOf(path);
            const s = &slots[h % SLOTS];
            if (s.gen != self.gen or s.hash != h or s.len != path.len or !std.mem.eql(u8, s.path[0..s.len], path)) return .unknown;
            self.hits += 1;
            return if (s.found) .{ .value = &s.value } else .nothing;
        }

        /// `path` names `value` now (null: nothing).
        pub fn put(self: *Self, path: []const u8, value: ?*const V) void {
            const slots = self.slots orelse return;
            if (path.len == 0 or path.len > PATH_MAX) return;
            const h = hashOf(path);
            const s = &slots[h % SLOTS];
            s.gen = self.gen;
            s.hash = h;
            s.len = @intCast(path.len);
            @memcpy(s.path[0..path.len], path);
            s.found = value != null;
            if (value) |x| s.value = x.*;
        }
    };
}

// Holds given up where nothing may sleep

/// A mapping's hold on a file of a volume (`vfs.Ops.hold_map`), given up
/// later. A region of a mapping gives its hold up under the address-space
/// lock (a spinlock: `munmap`, `mremap`, a region cut in two) or with
/// interrupts off (the end of a process), and the last hold on a file
/// cannot be let go of there: it takes the volume's mutex, and may free an
/// orphan's blocks, which writes. So the hold is counted here (`count`,
/// the holds not yet given up) and the releaser thread gives it up soon
/// after; `drainLater` gives up every one waiting before a volume is
/// unmounted, so that a mapping gone a moment ago leaves no volume busy.
/// A file has one `Later`, in its own block, which it outlives: each hold
/// counted is one the file still has.
pub const Later = struct {
    node: vfs.Node = undefined,
    count: u32 = 0,
    next: ?*Later = null,
};

/// The holds waiting (`Later.next`), behind a spinlock taken under an
/// address-space lock (the default rank is after it); `later_mutex` makes
/// one batch at a time, so that `drainLater` returns only once a batch the
/// releaser took is done too.
var later_lock: SpinLock = .{};
var later_head: ?*Later = null;
var later_work: WaitQueue = .{};
var later_mutex: Mutex = .{};
var releaser_started = false;
var releaser_lock: Mutex = .{};

/// Give up one hold on `node` (whose file's `Later` is `l`) soon, from the
/// releaser: for a mapping's hold, from wherever it goes.
pub fn releaseLater(l: *Later, node: vfs.Node) void {
    const held = later_lock.acquire();
    defer later_lock.release(held);
    if (l.count == 0) {
        l.node = node;
        l.next = later_head;
        later_head = l;
    }
    l.count += 1;
    _ = later_work.wakeAll();
}

/// Give up every hold waiting now, and wait for those the releaser has
/// taken: before a volume is unmounted (and by tests that count memory).
pub fn drainLater() void {
    later_mutex.lock();
    defer later_mutex.unlock();
    releaseWaiting();
}

/// With `later_mutex` held: every hold waiting, given up.
fn releaseWaiting() void {
    while (true) {
        const one: struct { node: vfs.Node, count: u32 } = blk: {
            const held = later_lock.acquire();
            defer later_lock.release(held);
            const l = later_head orelse return;
            later_head = l.next;
            l.next = null;
            const n = l.count;
            l.count = 0; // counted anew from here (the file stays: we hold `n`)
            break :blk .{ .node = l.node, .count = n };
        };
        for (0..one.count) |_| vfs.release(&one.node);
    }
}

// Mounts no table holds, taken apart where sleeping is allowed

// A mount whose last table went with its view's last process (`vfs.dropTable`)
// is taken apart by the releaser too: the view ends where nothing may
// sleep (the process is freed from the scheduler, interrupts off), and a
// volume's way out takes this module's mutex and writes back (`gone`).
// The VFS tells the releaser (`reapSoon`, its `vfs.useReaper`) when such
// a mount is left, and again when the last directory of one held, or
// the last file of a volume, is let go of; one a call is still inside is
// looked at again a moment later (`REAP_TRIES`).

/// A take-apart of mounts no table holds is asked for (under
/// `later_lock`, as the holds are).
var reap_asked = false;

/// One more look for a mount no table holds that is still in use, a
/// moment apart: a call inside it ends soon (one reading the table of
/// mounts holds every mount for as long as it takes to print it).
const REAP_TRIES = 20;
const REAP_WAIT_MS = 10;

/// `vfs.useReaper`: the releaser woken to take apart the mounts no table
/// holds. Takes only `later_lock`, a spinlock: from wherever a view goes.
fn reapSoon() void {
    const held = later_lock.acquire();
    defer later_lock.release(held);
    reap_asked = true;
    _ = later_work.wakeAll();
}

/// The mounts no table holds taken apart (`vfs.reapGone`), and looked at
/// again a moment later while one is still in use, a few times; then it
/// waits until the last of it is let go of, which asks again.
fn reapGoneMounts() void {
    var tries: u32 = 0;
    while (vfs.reapGone() != 0 and tries < REAP_TRIES) : (tries += 1) timer.sleepMs(REAP_WAIT_MS);
}

/// The test kernel's only: whether the releaser takes apart the mounts
/// no table holds (false: they wait for a mount that needs their room,
/// `roomForMount`, or a test's `vfs.reapGone`, as if the releaser had
/// not run yet).
pub fn releaserReaps(on: bool) void {
    if (comptime !build_options.is_test) @compileError("releaserReaps is the test kernel's");
    reaper_off.store(!on, .release);
}

var reaper_off: std.atomic.Value(bool) = .init(false);

/// Room in the mount table for the mounts about to be made: the mounts
/// no table holds any more (those of processes that ended a moment ago)
/// taken apart here first, by the caller, as the releaser would, rather
/// than left for it. The releaser may not have run yet on a busy
/// machine, and a bind of a tree, several mounts at once, or one mount
/// into a table full of such slots would be `ENOSPC` then. One still in
/// use is looked at again a moment later, while the table is full, for
/// as long as the releaser would. Called before a mount is made, with no
/// mounter's lock held (taking a mount apart takes them).
pub fn roomForMount() void {
    if (!vfs.goneWaiting()) return;
    // The holds first: a mapping gone a moment ago keeps no volume busy.
    drainLater();
    var tries: u32 = 0;
    while (vfs.reapGone() != 0 and vfs.slotsInUse() >= vfs.MAX_MOUNTS and tries < REAP_TRIES) : (tries += 1) {
        timer.sleepMs(REAP_WAIT_MS);
    }
}

fn releaser() void {
    while (true) {
        {
            const held = later_lock.acquire();
            defer later_lock.release(held);
            while (later_head == null and !reap_asked) later_work.wait(&later_lock);
            reap_asked = false;
        }
        // The holds first: a mapping gone a moment ago keeps no volume busy.
        drainLater();
        const off = if (comptime build_options.is_test) reaper_off.load(.acquire) else false;
        if (vfs.goneWaiting() and !off) reapGoneMounts();
    }
}

/// The releaser, made with the first mount that can outlive its table (a
/// volume, or one of `devtmpfs.mountAt`'s) and kept. Without it (no
/// thread could be made) holds wait until an unmount gives them up, and
/// a mount whose last table went stays until the machine ends.
pub fn startReleaser() void {
    releaser_lock.lock();
    defer releaser_lock.unlock();
    if (releaser_started) return;
    releaser_started = true;
    if (thread.spawn(releaser, null)) |_| {
        vfs.useReaper(reapSoon);
    } else |_| log.warn("no releaser thread: mappings' holds on files are given up at unmount, and the mounts of views that ended stay", .{});
}

/// The files of type `F` that nodes hold, counted: `F` has a `mounted`
/// field (its volume's), `refs` (an atomic count, 1 when made) and
/// `later` (a `Later`, for `holdMap`).
pub fn Files(comptime F: type) type {
    return struct {
        /// A new file of the volume `m`, held once (by the node it is
        /// for); null without memory. The caller fills in the rest.
        pub fn make(m: *Mounted) ?*F {
            const f = heap.allocator.create(F) catch return null;
            f.mounted = m;
            f.refs = .init(1);
            f.later = .{};
            _ = m.open.fetchAdd(1, .monotonic);
            return f;
        }

        /// The file a node of the volume stands for.
        pub fn of(node: *const vfs.Node) *F {
            return @ptrFromInt(node.ctx);
        }

        /// `vfs.Ops.retain`.
        pub fn retain(node: *const vfs.Node) void {
            _ = of(node).refs.fetchAdd(1, .monotonic);
        }

        /// `vfs.Ops.release`: the last holder frees the file, and the
        /// volume holds one fewer.
        pub fn release(node: *const vfs.Node) void {
            const f = of(node);
            if (f.refs.fetchSub(1, .acq_rel) != 1) return;
            const m = f.mounted;
            heap.allocator.destroy(f);
            // The volume's last file: if its mount is no table's, it can
            // be taken apart now.
            if (m.open.fetchSub(1, .release) == 1 and vfs.goneWaiting()) reapSoon();
        }

        /// `vfs.Ops.hold_map`: a mapping holds the file as a node does;
        /// its hold is given up by the releaser (`releaseLater`).
        pub fn holdMap(node: *const vfs.Node, take: bool, _: bool) void {
            if (take) retain(node) else releaseLater(&of(node).later, node.*);
        }
    };
}
