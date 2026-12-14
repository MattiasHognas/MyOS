//! FAT32 volumes mounted in the VFS, read-write or read-only: the volume
//! code of `fat32.zig` on a block device of the registry, behind a
//! `vfs.Fs`.
//!
//! `mount` opens the volume on a registered device (`nvme0n1p2`) and puts
//! it at a directory; `unmount` takes it away again when no file of it is
//! open. Both are what `mount(2)` and `umount2(2)` do (`syscall.zig`);
//! the table of mounted volumes, and the counting of the files of one
//! that are held (which is what makes it busy), are `blockfs.zig`'s,
//! shared with the other filesystems on block devices.
//!
//! **Through the page cache.** The volume is read and written through the
//! cache's pages of its partition (`blockfs.Cached`), and `fat32.zig`'s
//! barrier (`Disk.flush`) is the cache's `sync` of them: everything
//! written before it back on the medium and the device flushed. The write
//! order that keeps a crash to the file being changed is `fat32.zig`'s
//! (the rules at its top); it holds whatever write-back does between two
//! barriers, since the order only ever asks that something be on the
//! medium before something else is written at all: the cache's requests
//! of many pages, several in flight, are all ended before the flush that
//! is the barrier. Blocks
//! the cache does not have, read ahead or not, the write-backs of a sync
//! and its flush are done by the cache's I/O threads: they wait for the
//! disk below a path walk, deeper than a kernel stack holds.
//!
//! **Files.** A file looked up or made is a small block of the heap
//! (`File`) with what its entry says (`fat32.File`), one per file however
//! many nodes hold it, listed in its volume by the place of its entry
//! (`Volume.index`): its size and first cluster
//! change in memory as it is written and reach its entry when it is
//! committed (rule 4), so every node of it must see the same. A file
//! written and let go stays listed until it is committed. A file whose
//! name goes while it is held (`unlink`, a `rename` over it) keeps its
//! clusters until it is let go; a crash meanwhile leaves them lost
//! (`fsck.fat` frees them), as FAT has no list of such files.
//!
//! **Handles.** FAT has no inode numbers, and the place of an entry or a
//! cluster is another's once it is freed; so the VFS is given numbers of
//! the volume's own (`DirNumbers`): each directory a number when its
//! handle is first asked for, kept for as long as it is there (a rename
//! keeps its first cluster, and so its number) and never given again
//! while the volume is mounted; and each file the place of its entry with
//! how many times a file's entry there was taken away. So a directory's
//! handle lasts (`vfs.Fs.dirs_last`): a held one follows a `rename`, the
//! cache of names keeps its names by it, and a change is given the
//! directory's number and the name in it (`vfs.Name`), found by its first
//! cluster with no path walked (`entryOf`), in a directory that may have
//! been renamed since the caller found it; one removed since is
//! `error.NotFound`, and a name that is not what the caller found there
//! `error.Stale`. A name is looked up by the directory's number too
//! (`whatIn`). The calls that only read still go by the path
//! (`lookupCached`).
//!
//! **Writing** (delayed allocation, as on myfs: `myfsfs.zig`). `write`
//! copies into the file's pages in the cache only and keeps the clusters
//! the file will grow by (`keepRoom`: `ENOSPC` to the call that fills the
//! volume); the clusters are chosen when the pages are written back
//! (`objectWrite`), in `fat32.zig`'s order: the data and the FAT, the
//! entry at the commit (rules 1 and 4). Every commit (the committer,
//! `fsync`, `sync`, `syncfs`, unmounting) writes the pages back first.
//! A write-back that failed is told to every `fsync` and every `close` of
//! the file after it.
//!
//! **When it is on the medium.** `fsync` and `fdatasync` of a file write
//! its pages back, its entry, and sync the volume; `sync`, `syncfs`,
//! `fsync` of a directory and unmounting commit every file and sync; and
//! the committer thread
//! (`committer`) does the same 5 seconds after the first change since it
//! last did. Unmounting also marks the volume cleanly unmounted again.
//! A write or flush that fails makes the volume refuse every change and
//! every sync after it (`EIO`) until it is mounted again.
//!
//! **What FAT cannot do, it says.** No owners, no permission bits but the
//! read-only attribute, no links, no FIFOs or sockets: `EPERM`, as Linux's
//! `vfat` says. Everything is the owner's and group's the mount's options
//! name (`uid=`, `gid=`; user 0's by default), and a `chown` to another
//! is `EPERM`. Files are `rwxrwxrwx` without the mount's `fmask` (or
//! `umask`), and without the write bits when they have the read-only
//! attribute, which `chmod` sets and clears (a mode with other bits
//! changed is `EPERM`); directories `rwxrwxrwx` without its `dmask`. The
//! masks are the mounter's umask by default (`rwxr-xr-x` for 022), as
//! Linux's (`fat32.Owners`). Times are FAT's: the
//! last change to two seconds, the last access to the day, the creation
//! time as `ctime`. Names are found without regard to the case of ASCII
//! letters. A `rename` is not atomic (`fat32.zig`, rule 5). A private
//! `mmap` is filled page by page as it is touched (`vfs.Ops.on_disk`,
//! `user_memory.handleFault`); a shared one that may write is refused
//! (`EACCES`: not through the page cache, as myfs's are; a task in
//! `docs/todo.md`).
//!
//! **Locking.** One mutex per volume (`blockfs.Mounted.lock`) around every
//! call into `fat32.zig`. The committer takes `list_lock`, then each
//! volume's.

const std = @import("std");
const fat32 = @import("fat32.zig");
const vfs = @import("../vfs.zig");
const blk = @import("../block/device.zig");
const blockfs = @import("blockfs.zig");
const heap = @import("../heap.zig");
const pagecache = @import("../pagecache.zig");
const filemap = @import("../filemap.zig");
const clock = @import("../clock.zig");
const thread = @import("../thread.zig");
const timer = @import("../timer.zig");
const pmm = @import("../pmm.zig");
const Mutex = @import("../sync/mutex.zig").Mutex;
const SpinLock = @import("../sync/spinlock.zig").SpinLock;
const WaitQueue = @import("../sync/wait_queue.zig").WaitQueue;

const log = std.log.scoped(.fat);

/// `statfs`'s `f_type` for a FAT volume (Linux's `MSDOS_SUPER_MAGIC`).
pub const MAGIC: i64 = 0x4d44;

/// A volume, mounted.
const Volume = struct {
    common: blockfs.Mounted,
    cached: blockfs.Cached,
    /// What `fat32.zig` reads and writes: `cached`'s device.
    dev: blk.Device,
    read_only: bool,
    /// The files nodes hold, or held and not yet committed, chained by
    /// the place of their entry (`Entry.location`): a file's node is
    /// found without walking them all.
    index: [BUCKETS]?*File = @splat(null),
    /// Its first failure has been told (the volume refuses changes since).
    told: bool = false,
    /// The committer knows of a change since it last committed.
    noted: bool = false,
    /// In the committer's list.
    next: ?*Volume = null,
    /// How many of its files have their pages kept (`File.object`).
    object_count: usize = 0,
    /// Paths looked up before, and what they named (`lookupCached`).
    names: blockfs.Names(Named) = .{},
    /// Clusters kept for what was written to its files and not yet
    /// written back (`File.reserved`, `keepRoom`).
    reserved: u64 = 0,
    /// To be unmounted: the committer leaves it alone (its write-back
    /// holds the files). Under `list_lock`.
    unmounting: bool = false,
    /// Its owner, group and the masks of its modes: the mount's options.
    owners: fat32.Owners = .{},
    /// The numbers its directories are known by (`DirNumbers`).
    dirs: DirNumbers = .{},
    vol: fat32.Volume,
};

/// The handle of a volume's own directory (`vfs.Fs.root`), and where the
/// numbers of its directories begin: above every place of an entry (a
/// file's handle, `fat32.Entry.location`, counted in entries of 32 bytes
/// from the volume's start, below 2^39 on the largest volume FAT32 has,
/// 2^28 clusters of 64 KiB), and below 2^40, where the VFS keeps a
/// directory's names by its handle (`vfs.dirId`).
pub const ROOT: u64 = 1 << 39;

/// A table from one number to another, as `std.AutoHashMapUnmanaged` is.
/// In a Debug build with a hash of its own: the standard one's (Wyhash)
/// takes some 3.6 KiB of stack there, at the bottom of every look for a
/// directory's number, and the depth of those is what the test runs
/// measure. A release build hashes as the standard table does.
fn NumberMap(comptime K: type, comptime V: type) type {
    const Context = struct {
        pub fn hash(c: @This(), k: K) u64 {
            if (comptime @import("builtin").mode != .debug) return std.hash_map.getAutoHashFn(K, @This())(c, k);
            // (A multiplication spreads the bits upwards; the table takes
            // its place from the low ones and its mark from the high.)
            const h = @as(u64, k) *% 0x9E3779B97F4A7C15;
            return h ^ (h >> 32);
        }
        pub const eql = std.hash_map.getAutoEqlFn(K, @This());
    };
    return std.HashMapUnmanaged(K, V, Context, std.hash_map.default_max_load_percentage);
}

/// The numbers a volume's directories are known by to the VFS (their
/// handles, `vfs.Fs.dirs_last`). A directory's place on the disk is its
/// first cluster, which a rename keeps, but which another directory or a
/// file may have once it is removed; so each directory is given a number
/// of its own when its handle is first asked for (`numberOf`), counted
/// up from `ROOT` and never given again while the volume is mounted, and
/// kept beside its first cluster until the directory is removed
/// (`forgetDir`) or the volume is unmounted. A number with no cluster
/// names nothing (a directory removed): a change given it finds nothing
/// there (`error.NotFound`, as Linux says of a name in a directory
/// removed). Some 40 bytes a directory looked at, no more directories
/// than the volume holds.
///
/// A file's handle is the place of its entry (`fat32.Entry.location`),
/// which a file made after it was taken away may have: so with it, above
/// `PLACE_BITS`, how many times a file's entry there was taken away while
/// the volume is mounted (`reused`, `placeGone`), so that a handle is
/// never another file's. A file renamed has another place, and another
/// handle. Some 24 bytes a place a file was taken away from, no more
/// places than the volume's directories have. Under the volume's lock.
const DirNumbers = struct {
    by_cluster: NumberMap(u32, u64) = .empty,
    by_number: NumberMap(u64, u32) = .empty,
    next: u64 = ROOT + 1,
    reused: NumberMap(u64, u24) = .empty,

    fn deinit(d: *DirNumbers) void {
        d.by_cluster.deinit(heap.allocator);
        d.by_number.deinit(heap.allocator);
        d.reused.deinit(heap.allocator);
    }
};

/// Where a file's handle keeps how often its place was reused.
const PLACE_BITS = 40;

/// The handle of the file whose entry is at `location` now (`v` locked).
fn fileHandle(v: *Volume, location: u64) u64 {
    const n: u64 = v.dirs.reused.get(location) orelse 0;
    return location | n << PLACE_BITS;
}

/// The file's entry at `location` is taken away (`v` locked): a file's
/// handle of that place is never good again. The room for it was made
/// before anything was changed (`placesRoom`).
fn placeGone(v: *Volume, location: u64) void {
    const r = v.dirs.reused.getOrPutAssumeCapacity(location);
    r.value_ptr.* = if (r.found_existing) r.value_ptr.* +% 1 else 1;
}

/// Room for `n` places taken away (`placeGone`), before a change takes
/// them away (`v` locked).
fn placesRoom(v: *Volume, n: u32) vfs.Error!void {
    v.dirs.reused.ensureUnusedCapacity(heap.allocator, n) catch return error.NoSpace;
}

/// The number of the directory whose chain starts at `cluster` (`v`
/// locked), given now if it has none; null without memory.
fn numberOf(v: *Volume, cluster: u32) ?u64 {
    if (cluster == v.vol.root_cluster) return ROOT;
    const d = &v.dirs;
    if (d.by_cluster.get(cluster)) |n| return n;
    d.by_cluster.ensureUnusedCapacity(heap.allocator, 1) catch return null;
    d.by_number.ensureUnusedCapacity(heap.allocator, 1) catch return null;
    const n = d.next;
    d.next += 1;
    d.by_cluster.putAssumeCapacity(cluster, n);
    d.by_number.putAssumeCapacity(n, cluster);
    return n;
}

/// The first cluster of the directory numbered `number` (`v` locked);
/// null if it has been removed, or the number is no directory's.
fn clusterOf(v: *Volume, number: u64) ?u32 {
    if (number == ROOT) return v.vol.root_cluster;
    return v.dirs.by_number.get(number);
}

/// The directory whose chain started at `cluster` is removed (`v`
/// locked): its number names nothing from now on, and the cluster, which
/// may be another's next, has none.
fn forgetDir(v: *Volume, cluster: u32) void {
    const kv = v.dirs.by_cluster.fetchRemove(cluster) orelse return;
    _ = v.dirs.by_number.remove(kv.value);
}

/// The handle of what `e` is (`v` locked): a file's is its entry's place,
/// a directory's its number (`numberOf`); 0 without memory for one.
fn handleOf(v: *Volume, e: *const fat32.Entry) u64 {
    if (e.kind == .file) return fileHandle(v, e.location);
    return numberOf(v, e.first_cluster) orelse 0;
}

/// A file of a volume: one for every file nodes hold.
const File = struct {
    vol: *Volume,
    /// Nodes holding it. 0 while it is kept only to be committed.
    refs: std.atomic.Value(u32),
    f: fat32.File,
    /// Mappings' holds given up, waiting for the releaser (`holdMap`).
    later: blockfs.Later = .{},
    /// The file's pages in the cache, from its first read (`objectFor`;
    /// `filemap.zig`, "Files that are only read"). The object holds this
    /// file, as a node does. With the volume's lock.
    object: ?*filemap.FileObject = null,
    /// Clusters kept on the volume for the file's growth that its pages
    /// have and the volume has not yet (`keepRoom`, `settle`).
    reserved: u64 = 0,
    /// The bucket of `Volume.index` it is chained in, and the next file
    /// in that chain. Changed only under the volume's lock, as the
    /// volume's files are.
    bucket: u16 = 0,
    hnext: ?*File = null,
};

/// The files a volume keeps the pages of at most.
const OBJECTS_KEPT = 1024;

/// The buckets `Volume.index` chains its files in, a power of two: the
/// some 2000 files listed at once the benchmarks have leave chains of
/// about one file.
const BUCKETS = 2048;

pub const MountError = blockfs.MountError;
pub const UnmountError = blockfs.UnmountError;

/// Mount the FAT32 volume on the block device `device` at `path` (an
/// absolute, normalized path of a directory: the caller has checked),
/// read-only if `read_only`. `error.Unrecognized` for a device without
/// one (the log says why).
pub fn mount(device: []const u8, path: []const u8, read_only: bool) MountError!void {
    return mountWith(device, path, read_only, .{}, .{});
}

/// `mount` with the mount's `flags` (`mount`'s `MS_NOSUID`), and the
/// owner, group and masks of its modes its options give (`owners`).
pub fn mountWith(device: []const u8, path: []const u8, read_only: bool, flags: vfs.MountFlags, owners: fat32.Owners) MountError!void {
    owners_lock.lock();
    defer owners_lock.unlock();
    next_owners = owners;
    defer next_owners = .{};
    return blockfs.mountWith(device, path, read_only, flags, open, fsOf);
}

/// `mount` of a device that need not be in the registry (a test's), which
/// stays where it is while it is mounted.
pub fn mountDevice(dev: *const blk.Device, path: []const u8, read_only: bool) MountError!void {
    owners_lock.lock();
    defer owners_lock.unlock();
    return blockfs.mountDevice(dev, dev.name, path, read_only, open, fsOf);
}

/// What the volume `open` opens next is given as its `Volume.owners`: set
/// for one mount, under `owners_lock`, which is held over it (taken
/// before `blockfs`' lock), so that a mount beside it does not take them.
var owners_lock: Mutex = .{};
var next_owners: fat32.Owners = .{};

/// Unmount what `mount` (of any filesystem on a block device) put at
/// `path`; a FAT volume is committed and marked clean first.
pub const unmount = blockfs.unmount;

/// How many volumes are mounted, of any filesystem on a block device: for
/// tests.
pub const mountedCount = blockfs.mountedCount;

/// Make an empty FAT32 volume on all of `dev` (`fat32.format`), straight
/// on the device: for tests.
pub fn makeVolume(dev: *const blk.Device, zeroed: bool) error{ Io, OutOfMemory, Unrecognized }!void {
    if (pagecache.openDevice(dev)) |o| pagecache.closeDevice(o);
    const scratch = try heap.allocator.create([fat32.MAX_SECTOR]u8);
    defer heap.allocator.destroy(scratch);
    const disk: fat32.Disk = .{ .ctx = dev, .block_size = dev.block_size, .blocks = dev.blocks, .read = blockfs.diskRead, .write = blockfs.diskWrite, .flush = blockfs.diskFlush };
    fat32.format(disk, .{ .volume_id = @truncate(@as(u64, @bitCast(clock.wallNanos()))), .zeroed = zeroed }, scratch) catch |e| return if (e == error.Io) error.Io else error.Unrecognized;
}

// Mounting

fn open(dev: *const blk.Device, name: []const u8, read_only: bool) MountError!*blockfs.Mounted {
    if (!read_only and dev.ops.write == null) return error.ReadOnly;
    if (!read_only) startCommitter();
    const obj = pagecache.openDevice(dev) orelse {
        say(name, "its blocks cannot be cached");
        return error.Unrecognized;
    };
    errdefer pagecache.closeDevice(obj);
    const v = try heap.allocator.create(Volume);
    errdefer heap.allocator.destroy(v);
    // Field by field: the volume is larger than a frame may be.
    v.common = .{ .dev = dev, .destroy = destroy, .uncache = uncacheAll, .kept = keptMounted };
    v.cached = .{ .inner = dev, .obj = obj };
    v.dev = v.cached.device(read_only);
    v.read_only = read_only;
    @memset(&v.index, null);
    v.told = false;
    v.noted = false;
    v.object_count = 0;
    v.reserved = 0;
    v.unmounting = false;
    v.owners = next_owners;
    v.dirs = .{};
    v.names.init();
    errdefer v.names.deinit();
    v.next = null;
    v.vol.open(.{ .ctx = &v.dev, .block_size = dev.block_size, .blocks = dev.blocks, .read = blockfs.diskRead, .write = if (read_only) null else blockfs.diskWrite, .flush = blockfs.diskFlush }) catch |e| {
        say(name, @errorName(e));
        return if (e == error.Io) error.Io else error.Unrecognized;
    };
    if (!read_only) {
        setNow(v);
        v.vol.startWriting() catch {
            say(name, "the first write failed");
            return error.Io;
        };
    }
    // Large directories' names indexed (`fat32.Index`), let go of while
    // memory is short.
    if (low_free == 0) low_free = pagecache.defaultLimits().low_free;
    v.vol.index_alloc = heap.allocator;
    v.vol.index_room = indexRoom;
    opened(v, name);
    return &v.common;
}

/// Free pages below which memory is short: the page cache's low
/// watermark, as for the cache of names (`names.zig`).
var low_free: usize = 0;

/// Whether a directory's index may be kept (`fat32.Volume.index_room`).
fn indexRoom() bool {
    return @atomicLoad(usize, &pmm.free_pages, .monotonic) >= low_free;
}

/// Why `name` was not mounted. Not inlined, as `opened`: a log line's
/// arguments would be in `open`'s frame, under which the volume is read.
noinline fn say(name: []const u8, why: []const u8) void {
    log.warn("{s}: not mounted: {s}", .{ name, why });
}

noinline fn opened(v: *Volume, name: []const u8) void {
    const fv = &v.vol;
    log.info("{s}: FAT32, {d} clusters of {d} bytes{s}{s}", .{
        name,                                                                       fv.cluster_count,                                                                  fv.cluster_bytes,
        if (fv.backup_matches == false) ", the backup boot sector differs" else "", if (fv.dirty) ", not cleanly unmounted last time (fsck.fat can check it)" else "",
    });
    if (v.read_only) return;
    list_lock.lock();
    defer list_lock.unlock();
    v.next = volumes;
    volumes = v;
}

/// Unmounting: every file committed, the volume synced and marked clean,
/// then let go of, with its cached pages.
fn destroy(m: *blockfs.Mounted) void {
    const v: *Volume = @fieldParentPtr("common", m);
    if (!v.read_only) {
        list_lock.lock();
        defer list_lock.unlock();
        var at = &volumes;
        while (at.*) |one| : (at = &one.next) {
            if (one == v) {
                at.* = one.next;
                break;
            }
        }
    }
    v.common.lock.lock();
    if (!v.read_only) {
        setNow(v);
        commitAllLocked(v) catch {};
        v.vol.finish() catch log.warn("{s}: the last sync failed: what was written since the last one may be lost", .{v.common.dev.name});
    }
    for (&v.index) |*slot| {
        var f = slot.*;
        slot.* = null;
        while (f) |x| {
            f = x.hnext;
            heap.allocator.destroy(x);
        }
    }
    v.vol.deinit();
    v.dirs.deinit();
    v.common.lock.unlock();
    v.names.deinit();
    pagecache.closeDevice(v.cached.obj);
    heap.allocator.destroy(v);
}

fn fsOf(m: *blockfs.Mounted) vfs.Fs {
    const v: *Volume = @fieldParentPtr("common", m);
    var fs: vfs.Fs = .{
        .ctx = m,
        .kind = "vfat",
        .lookup = lookup,
        .is_dir = isDir,
        .next = next,
        .mode_of = modeOf,
        .owner_of = ownerOf,
        .busy = blockfs.busy,
        .statfs = statfs,
        .what = what,
        .what_in = whatIn,
        .node_of = nodeOf,
        .fold_case = true,
        // By directories, numbered (`DirNumbers`).
        .root = ROOT,
        .dirs_last = true,
    };
    if (!v.read_only) {
        fs.create = create;
        fs.mkdir = mkdir;
        fs.unlink = unlink;
        fs.rmdir = rmdir;
        fs.rename = rename;
        fs.mkfifo = mkfifo;
        fs.symlink = symlink;
        fs.link = link;
        fs.set_mode = setMode;
        fs.set_owner = setOwner;
        fs.sync = syncFs;
    }
    return fs;
}

fn volumeOf(ctx: *anyopaque) *Volume {
    return @fieldParentPtr("common", blockfs.mountedOf(ctx));
}

// Committing

var list_lock: Mutex = .{};
var volumes: ?*Volume = null;
var committer_started = false;
var wake_lock: SpinLock = .{};
var wake: WaitQueue = .{};
var pending = false;

/// How long after the first change since the committer last committed it
/// commits: as myfs's (ext4's `commit=5`). Tests set it shorter.
pub var commit_ticks: u64 = 5 * timer.HZ;

/// For tests: `commit_ticks` set, and the committer taken out of a wait it
/// began with the time there was before (it had the five seconds of a
/// change an earlier case made still to wait: four seconds of each case
/// that shortens the time).
pub fn setCommitTicks(ticks: u64) void {
    commit_ticks = ticks;
    const held = wake_lock.acquire();
    defer wake_lock.release(held);
    _ = wake.wakeAll();
}

noinline fn startCommitter() void {
    list_lock.lock();
    defer list_lock.unlock();
    if (committer_started) return;
    committer_started = true;
    _ = thread.spawn(committer, null) catch log.warn("no committer thread: FAT volumes are committed only by fsync, sync and unmounting", .{});
}

/// Tell the committer that `v` (locked) has changed.
/// What `names` keeps of a path: the entry it named (its name with it,
/// as far as `NAME_KEPT` bytes: `Entry.name` points into the reader's
/// own buffer), or how it named nothing.
const Named = struct {
    what: enum { entry, not_found, not_directory },
    e: fat32.Entry = undefined,
    name_len: u8 = 0,
    name: [NAME_KEPT]u8 = undefined,
};
const NAME_KEPT = 64;

/// `fat32.Volume.lookupInto`, for the calls that only look (a lookup, a
/// `stat`, a listing's directory): a path looked up since the volume last
/// changed is not walked again (`blockfs.Names`). Every lookup of a name
/// in a directory of 10 000 read through all of it: 1600 times Linux's
/// time for one, measured 2026-11-30; 370 times with this cache
/// (2026-12-01), as random names there are mostly not kept and a name not
/// kept was still a scan of the directory (since 2026-12-02 a large
/// directory's names are hashed: `fat32.Index`). The calls that change something
/// look for themselves. `v` locked.
noinline fn lookupCached(v: *Volume, path: []const u8, out: *fat32.Entry) fat32.Error!void {
    // (What is known and what is kept in frames of their own: each is a
    // name and an entry beside it, and this frame is on the stack while
    // the volume reads the directory.)
    if (try lookupKnown(v, path, out)) return;
    v.vol.lookupInto(path, out) catch |e| {
        keepMissing(v, path, e);
        return e;
    };
    keepFound(v, path, out);
}

/// For `lookupCached`: what is known of `path` since the volume last
/// changed. True: the entry is in `out`; an error: it is known not to be
/// there; false: nothing is known.
fn lookupKnown(v: *Volume, path: []const u8, out: *fat32.Entry) fat32.Error!bool {
    switch (v.names.get(path)) {
        .value => |known| switch (known.what) {
            .not_found => return error.NotFound,
            .not_directory => return error.NotDirectory,
            .entry => {
                out.* = known.e;
                // Its name where a lookup leaves it: the reader's buffer.
                @memcpy(v.vol.name_buf[0..known.name_len], known.name[0..known.name_len]);
                out.name = v.vol.name_buf[0..known.name_len];
                return true;
            },
        },
        .nothing, .unknown => return false,
    }
}

/// For `lookupCached`: `path` kept as not there, if that is what the
/// volume said (`e`). (Only that: a read that failed may work the next
/// time, and damage is told every time.)
fn keepMissing(v: *Volume, path: []const u8, e: fat32.Error) void {
    if (e == error.NotFound) v.names.put(path, &.{ .what = .not_found });
    if (e == error.NotDirectory) v.names.put(path, &.{ .what = .not_directory });
}

/// For `lookupCached`: the entry found at `path` kept, if its name fits.
fn keepFound(v: *Volume, path: []const u8, out: *const fat32.Entry) void {
    if (out.name.len > NAME_KEPT) return;
    var named: Named = .{ .what = .entry, .e = out.*, .name_len = @intCast(out.name.len) };
    @memcpy(named.name[0..out.name.len], out.name);
    v.names.put(path, &named);
}

fn noteChange(v: *Volume) void {
    // Whatever changed, no path looked up before is known any more (a
    // name, a size or a time in an entry).
    v.names.changed();
    if (v.noted) return;
    v.noted = true;
    const held = wake_lock.acquire();
    defer wake_lock.release(held);
    if (!pending) {
        pending = true;
        _ = wake.wakeAll();
    }
}

fn committer() void {
    {
        const held = wake_lock.acquire();
        defer wake_lock.release(held);
        committer_running = true;
    }
    while (true) {
        {
            const held = wake_lock.acquire();
            defer wake_lock.release(held);
            while (!pending) wake.wait(&wake_lock);
            _ = wake.waitTimeout(&wake_lock, @max(commit_ticks, 1));
            pending = false;
            in_round = true;
        }
        {
            list_lock.lock();
            defer list_lock.unlock();
            var it = volumes;
            while (it) |v| : (it = v.next) {
                // What was written to files, into the volume first.
                if (v.unmounting) continue;
                _ = writeBackAll(v);
                v.common.lock.lock();
                defer v.common.lock.unlock();
                v.noted = false;
                if (!v.vol.failed) commitAllLocked(v) catch {};
            }
        }
        const held = wake_lock.acquire();
        defer wake_lock.release(held);
        in_round = false;
        rounds_done += 1;
        _ = round_wait.wakeAll();
    }
}

/// Rounds of the committer done, whether one is under way, and who waits
/// for one to end (`quietCommitter`).
var rounds_done: u64 = 0;
var in_round = false;
var round_wait: WaitQueue = .{};
/// Whether the committer's thread runs (under `wake_lock`).
var committer_running = false;

/// For tests that time the committer from a change of their own:
/// `commit_ticks` set as `setCommitTicks`, and a round of the committer
/// run and waited for (as myfs's), so that no commit of a change made or
/// a wait begun before comes after this returns: the committer commits
/// again only `commit_ticks` after the next change. Takes up to
/// `commit_ticks`.
pub fn quietCommitter(ticks: u64) void {
    setCommitTicks(ticks);
    const held = wake_lock.acquire();
    defer wake_lock.release(held);
    if (!committer_running) return;
    const target = rounds_done + 1 + @intFromBool(in_round);
    pending = true;
    _ = wake.wakeAll();
    while (rounds_done < target) round_wait.wait(&wake_lock);
}

/// Every file of `v` (locked) committed, those no node holds let go of,
/// and the volume synced.
fn commitAllLocked(v: *Volume) vfs.Error!void {
    var first_error: ?vfs.Error = null;
    for (&v.index) |*slot| {
        var it = slot.*;
        while (it) |f| {
            it = f.hnext; // first: `unlist` below takes `f` out of the chain
            v.names.changed();
            v.vol.commitFile(&f.f) catch |e| {
                first_error = toVfs(v, e);
                continue;
            };
            if (f.refs.load(.acquire) == 0 and f.f.location != 0) unlist(v, f);
        }
    }
    v.vol.sync() catch |e| return toVfs(v, e);
    if (first_error) |e| return e;
}

// Helpers

fn setNow(v: *Volume) void {
    v.vol.now = @intCast(clock.wallNanos());
}

/// The VFS's error for FAT's; a failure of the device is told once.
fn toVfs(v: *Volume, e: fat32.Error) vfs.Error {
    return switch (e) {
        error.Io, error.Damaged => failed(v, e),
        error.NotFound => error.NotFound,
        error.NotDirectory => error.NotDirectory,
        error.NameTooLong => error.NameTooLong,
        error.Exists => error.Exists,
        error.NotEmpty => error.NotEmpty,
        error.IsDirectory => error.IsDirectory,
        error.NoSpace => error.NoSpace,
        error.TooLarge => error.TooLarge,
        error.Invalid => error.Invalid,
        error.ReadOnly => error.ReadOnly,
    };
}

fn failed(v: *Volume, e: fat32.Error) vfs.Error {
    if (v.vol.failed and !v.told) {
        v.told = true;
        log.err("{s}: a write or flush failed: the volume refuses every change now, until it is mounted again", .{v.common.dev.name});
    } else if (e == error.Damaged) log.warn("{s}: damage found on the volume (fsck.fat can check it)", .{v.common.dev.name});
    return error.Io;
}

/// The bucket of `Volume.index` the entry at `location` chains in. FAT's
/// entry locations run in step (multiples of 32), so the location's own
/// bits would put neighbours in one chain: Knuth's multiplicative
/// constant, and the top bits of the product, spread them.
fn bucketOf(location: u64) usize {
    return @intCast((location *% 0x9E3779B97F4A7C15) >> (64 - @ctz(@as(u64, BUCKETS))));
}

/// The file listed for the entry at `location`, if any.
fn listed(v: *Volume, location: u64) ?*File {
    var it = v.index[bucketOf(location)];
    while (it) |f| : (it = f.hnext) if (f.f.location == location) return f;
    return null;
}

/// The file `f` listed for its entry's place (`v` locked).
fn addListed(v: *Volume, f: *File) void {
    f.bucket = @intCast(bucketOf(f.f.location));
    f.hnext = v.index[f.bucket];
    v.index[f.bucket] = f;
}

/// The file `f` unlisted from the bucket it is chained in (`v` locked).
/// Its entry's place may have gone since (`nameGone`), so the bucket is
/// the one kept, not the one the place says now.
fn removeListed(v: *Volume, f: *File) void {
    var at = &v.index[f.bucket];
    while (at.*) |x| {
        if (x == f) {
            at.* = x.hnext;
            return;
        }
        at = &x.hnext;
    }
}

/// The file `f`'s entry has moved to `location` (a `rename`): listed for
/// the new place, and not for the old (`v` locked).
fn rehashListed(v: *Volume, f: *File, location: u64) void {
    removeListed(v, f);
    f.f.location = location;
    addListed(v, f);
}

fn unlist(v: *Volume, f: *File) void {
    unreserve(v, f);
    removeListed(v, f);
    heap.allocator.destroy(f);
}

/// A node for the file whose entry is `e`, holding it: the file listed
/// for it, or a new one. `v` locked.
fn nodeFor(v: *Volume, e: *const fat32.Entry) ?vfs.Node {
    const f = listed(v, e.location) orelse blk: {
        const made = heap.allocator.create(File) catch return null;
        made.* = .{ .vol = v, .refs = .init(0), .f = fat32.File.of(e) };
        addListed(v, made);
        break :blk made;
    };
    if (f.refs.fetchAdd(1, .acq_rel) == 0) _ = v.common.open.fetchAdd(1, .monotonic);
    const bytes: u64 = if (f.object) |fo| fo.size.load(.acquire) else f.f.size;
    return .{ .size = bytes, .ctx = @intFromPtr(f), .ops = if (v.read_only) &ro_ops else &ops, .ino = e.location };
}

fn fileOf(node: *const vfs.Node) *File {
    return @ptrFromInt(node.ctx);
}

/// The permission bits of an entry of `v` with `attributes`, as the
/// mount's options make them (`fat32.Owners.modeOf`).
fn modeFor(v: *const Volume, attributes: u8) u16 {
    return v.owners.modeOf(attributes);
}

/// The attributes a `chmod` to `mode` gives an entry of `v` with
/// `attributes`, as Linux's `vfat` allows it (`fat32.Owners.attributesFor`):
/// anything else is `EPERM`.
fn attributesFor(v: *const Volume, attributes: u8, mode: u16) vfs.Error!u8 {
    return v.owners.attributesFor(attributes, mode) catch error.NotPermitted;
}

// The filesystem's functions (`vfs.Fs`): each with the volume locked

fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var e: fat32.Entry = undefined;
    lookupCached(v, path, &e) catch return null;
    if (e.kind != .file) return null;
    return nodeFor(v, &e);
}

/// `vfs.Fs.what`: a file or a directory, or nothing (FAT has no links,
/// FIFOs or devices), with its handle (`handleOf`: a file's place, a
/// directory's number).
fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, _: []u8) void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    out.* = .{};
    var e: fat32.Entry = undefined;
    lookupCached(v, path, &e) catch |err| {
        // A read that failed, or damage, is not kept: `unknown`.
        if (err == error.NotFound or err == error.NotDirectory) out.kind = .none;
        return;
    };
    told(v, &e, out);
}

/// `vfs.Fs.what_in`: `what` of `name` in the directory numbered `dir`,
/// found by its first cluster with no path walked to it; nothing in a
/// directory removed.
fn whatIn(ctx: *anyopaque, dir: u64, name: []const u8, out: *vfs.What, _: []u8) void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    out.* = .{};
    const cluster = clusterOf(v, dir) orelse {
        out.kind = .none;
        return;
    };
    var e: fat32.Entry = undefined;
    v.vol.findIn(cluster, name, &e) catch |err| {
        if (err == error.NotFound or err == error.NotDirectory) out.kind = .none;
        return;
    };
    told(v, &e, out);
}

/// What `what` says of the entry `e` (`v` locked); `unknown` without
/// memory for a directory's number, which is not kept.
fn told(v: *Volume, e: *const fat32.Entry, out: *vfs.What) void {
    const handle = handleOf(v, e);
    if (handle == 0) return;
    out.* = .{ .kind = if (e.kind == .directory) .directory else .file, .handle = handle };
}

/// `vfs.Fs.node_of`: the node of the file whose handle is `handle`: of
/// the place its entry is at (`fileHandle`), if no file's entry was taken
/// away from there since; the file listed for that place (open, or
/// written and not yet committed: its size and cluster are newer than
/// the entry's), else the entry read again, with no scan of the
/// directory.
fn nodeOf(ctx: *anyopaque, handle: u64, _: *const vfs.Name) ?vfs.Node {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const location = handle & ((1 << PLACE_BITS) - 1);
    if (location >= ROOT or fileHandle(v, location) != handle) return null;
    return nodeAt(v, location);
}

noinline fn nodeAt(v: *Volume, location: u64) ?vfs.Node {
    var e: fat32.Entry = undefined;
    if (listed(v, location) != null) {
        e = .{ .kind = .file, .name = "", .first_cluster = 0, .size = 0, .attributes = 0, .mtime = 0, .ctime = 0, .atime = 0, .location = location };
    } else {
        v.vol.entryInto(location, &e) catch return null;
        if (e.kind != .file) return null;
    }
    return nodeFor(v, &e);
}

fn isDir(ctx: *anyopaque, path: []const u8) bool {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var e: fat32.Entry = undefined;
    lookupCached(v, path, &e) catch return false;
    return e.kind == .directory;
}

/// `vfs.Fs.next`: the cookie is the volume's (the next directory entry to
/// look at: entries do not move, so it stays good while others come and
/// go).
fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var e: fat32.Entry = undefined;
    lookupCached(v, dir, &e) catch return null;
    if (e.kind != .directory) return null;
    if (!(v.vol.nextEntryInto(e.first_cluster, cookie, name_buf, &e) catch return null)) return null;
    return .{ .name = e.name, .kind = if (e.kind == .directory) .directory else .file, .ino = e.location };
}

fn modeOf(ctx: *anyopaque, path: []const u8) ?u16 {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var e: fat32.Entry = undefined;
    lookupCached(v, path, &e) catch return null;
    if (listed(v, e.location)) |f| return modeFor(v, f.f.attributes);
    return modeFor(v, e.attributes);
}

/// Everything on a FAT volume is the mount's owner's and group's
/// (`uid=`, `gid=`; user 0's by default), as Linux shows it.
fn ownerOf(ctx: *anyopaque, path: []const u8) ?[2]u32 {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var e: fat32.Entry = undefined;
    lookupCached(v, path, &e) catch return null;
    return .{ v.owners.uid, v.owners.gid };
}

// A change is given the name it is of as its directory's number and the
// name there (`vfs.Name`): no path is walked for it. A directory removed
// since the caller found it is `error.NotFound`, as Linux says of a name
// in a directory removed; what the caller found at the name (`Name.was`)
// is looked at in the change itself, under the volume's lock.

/// The directory numbered `dir` as `fat32.zig` is given one (`v`
/// locked): `error.NotFound` if it has been removed.
fn dirEntry(v: *Volume, dir: u64, out: *fat32.Entry) vfs.ChangeError!void {
    const cluster = clusterOf(v, dir) orelse return error.NotFound;
    if (cluster == v.vol.root_cluster) return v.vol.rootInto(out);
    out.* = .{ .kind = .directory, .name = "", .first_cluster = cluster, .size = 0, .attributes = fat32.ATTR.DIRECTORY, .mtime = 0, .ctime = 0, .atime = 0, .location = 0 };
}

/// What `at` names (`v` locked), into `out` (its name in the volume's
/// buffer): the volume's own directory for an empty name. What the caller
/// found there (`Name.was`), if it found something, else `error.Stale`;
/// with nothing expected, `error.NotFound` for nothing there. "." and
/// "..", which a FAT directory has entries for, are no name of anything
/// to change (`error.Invalid`, as `fat32.Volume.parentOf` said).
fn entryOf(v: *Volume, at: *const vfs.Name, out: *fat32.Entry) vfs.ChangeError!void {
    if (at.name.len == 0) {
        v.vol.rootInto(out);
        return;
    }
    if (std.mem.eql(u8, at.name, ".") or std.mem.eql(u8, at.name, "..")) return error.Invalid;
    var dir: fat32.Entry = undefined;
    try dirEntry(v, at.dir, &dir);
    v.vol.findIn(dir.first_cluster, at.name, out) catch |err| {
        if (err == error.NotFound and at.was != 0) return error.Stale;
        return toVfs(v, err);
    };
    if (at.was != 0 and handleOf(v, out) != at.was) return error.Stale;
}

/// A file or a directory made at `at` (`v` locked), its entry into `out`.
fn make(v: *Volume, at: *const vfs.Name, kind: fat32.Kind, out: *fat32.Entry) vfs.ChangeError!void {
    var dir: fat32.Entry = undefined;
    try dirEntry(v, at.dir, &dir);
    setNow(v);
    v.vol.create(&dir, at.name, kind, out) catch |e| return toVfs(v, e);
    noteChange(v);
}

fn create(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!vfs.Node {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var e: fat32.Entry = undefined;
    try make(v, at, .file, &e);
    return nodeFor(v, &e) orelse error.NoSpace;
}

fn mkdir(ctx: *anyopaque, at: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    // FAT keeps no mode or owner per entry: the mount's umask and owner
    // apply, as `make` does, so the caller's are not kept.
    _ = mode;
    _ = uid;
    _ = gid;
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var e: fat32.Entry = undefined;
    try make(v, at, .directory, &e);
}

/// The file at `location`, whose name is gone: held, it keeps its
/// clusters until it is let go; else they are freed now (`v` locked).
fn nameGone(v: *Volume, location: u64, first_cluster: u32) vfs.Error!void {
    if (listed(v, location)) |f| {
        if (f.object) |fo| {
            // Its pages are kept no longer. If the object's hold on the
            // file is the only one left (nobody has it open, nobody is
            // reading it just now), its clusters are freed here, as for a
            // file nobody holds: the room is there when `unlink` returns,
            // not when the releaser gets to the object. The file stays
            // listed, with no name and no chain, until that hold goes.
            const idle = fo.cached and filemap.holds(fo) == 1 and f.refs.load(.acquire) == 1;
            if (f.refs.load(.acquire) == 1) {
                // No node holds it (only its object does): nobody reads
                // it again, and what was written to it and not yet
                // written back goes nowhere (a write-back takes nothing
                // past the object's size), with no room kept for it.
                // (Held, it keeps its room, as its clusters.)
                fo.size.store(0, .release);
                unreserve(v, f);
            }
            uncache(f);
            if (idle) {
                const first = f.f.first_cluster;
                f.f.location = 0;
                f.f.first_cluster = 0;
                f.f.size = 0;
                v.vol.freeChain(first) catch |e| return toVfs(v, e);
                return;
            }
        }
        if (f.refs.load(.acquire) != 0) {
            f.f.location = 0;
            return;
        }
        const first = f.f.first_cluster;
        unlist(v, f);
        v.vol.freeChain(first) catch |e| return toVfs(v, e);
        return;
    }
    v.vol.freeChain(first_cluster) catch |e| return toVfs(v, e);
}

fn unlink(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var e: fat32.Entry = undefined;
    try entryOf(v, at, &e);
    try placesRoom(v, 1);
    setNow(v);
    v.vol.removeFile(&e, false) catch |err| return toVfs(v, err);
    placeGone(v, e.location);
    noteChange(v);
    return nameGone(v, e.location, e.first_cluster);
}

fn rmdir(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var e: fat32.Entry = undefined;
    try entryOf(v, at, &e);
    setNow(v);
    v.vol.removeDir(&e) catch |err| return toVfs(v, err);
    forgetDir(v, e.first_cluster);
    noteChange(v);
}

/// Not atomic on FAT: the new name is written before the old one goes
/// (`fat32.zig`, rule 5). A file renamed has another place, and so
/// another handle; a directory keeps its number.
fn rename(ctx: *anyopaque, old_at: *const vfs.Name, new_at: *const vfs.Name) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    writeBackAt(v, old_at);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    setNow(v);
    var to: fat32.Entry = undefined;
    try dirEntry(v, new_at.dir, &to);
    // (What the caller found at the new name, if anything, is what is
    // replaced: else `error.Stale`. Looked at first: a lookup leaves its
    // name in the volume's buffer, as `src`'s.)
    if (new_at.was != 0) {
        var there: fat32.Entry = undefined;
        try entryOf(v, new_at, &there);
    }
    var src: fat32.Entry = undefined;
    try entryOf(v, old_at, &src);
    // What is written of a file held reaches its entry first, so that the
    // entry that names it next says the same.
    const moving = listed(v, src.location);
    if (moving) |f| {
        v.names.changed();
        v.vol.commitFile(&f.f) catch |e| return toVfs(v, e);
        try entryOf(v, old_at, &src);
    }
    try placesRoom(v, 2);
    var r: fat32.Volume.Renamed = undefined;
    v.vol.rename(&src, &to, new_at.name, &r) catch |e| return toVfs(v, e);
    noteChange(v);
    if (r.location != src.location and src.kind == .file) placeGone(v, src.location);
    if (r.replaced_location != 0) {
        placeGone(v, r.replaced_location);
        // (An empty directory replaced is removed.)
        forgetDir(v, r.replaced_first);
    }
    // A file held and replaced keeps its own size and clusters, not those
    // its entry has now.
    // Its name is gone as by `unlink` (its pages, its room, its clusters
    // when nothing holds it: `nameGone`), before the renamed file's
    // place is set, which may be the replaced one's.
    if (r.replaced_location != 0) {
        const replaced = listed(v, r.replaced_location);
        const gone: vfs.Error!void = if (replaced != null and replaced == moving)
            v.vol.freeChain(r.replaced_first) catch |e| toVfs(v, e)
        else
            nameGone(v, r.replaced_location, r.replaced_first);
        if (moving) |m| rehashListed(v, m, r.location);
        return gone;
    }
    if (moving) |m| rehashListed(v, m, r.location);
}

/// What FAT cannot hold: links, FIFOs and sockets, owners.
fn mkfifo(_: *anyopaque, _: *const vfs.Name, _: u64, _: u16, _: u32, _: u32) vfs.ChangeError!void {
    return error.NotPermitted;
}

fn symlink(_: *anyopaque, _: *const vfs.Name, _: []const u8, _: u32, _: u32) vfs.ChangeError!void {
    return error.NotPermitted;
}

fn link(_: *anyopaque, _: *const vfs.Name, _: *const vfs.Name) vfs.ChangeError!void {
    return error.NotPermitted;
}

fn setOwner(ctx: *anyopaque, _: *const vfs.Name, uid: ?u32, gid: ?u32, _: bool) vfs.ChangeError!void {
    return if (volumeOf(ctx).owners.ownerKept(uid, gid)) {} else error.NotPermitted;
}

fn setMode(ctx: *anyopaque, at: *const vfs.Name, mode: u16) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var e: fat32.Entry = undefined;
    try entryOf(v, at, &e);
    if (e.kind == .directory) {
        _ = try attributesFor(v, e.attributes, mode);
        return; // a directory's are always rwxr-xr-x
    }
    // Through the file listed for it (made for this if there is none), so
    // that what nodes of it hold stays the same as its entry.
    const node = nodeFor(v, &e) orelse return error.NoSpace;
    const f = fileOf(&node);
    defer releaseLocked(v, f);
    const attributes = try attributesFor(v, f.f.attributes, mode);
    if (attributes == f.f.attributes) return;
    f.f.attributes = attributes;
    f.f.stale = true;
    setNow(v);
    v.names.changed();
    v.vol.commitFile(&f.f) catch |err| return toVfs(v, err);
    noteChange(v);
}

fn syncFs(ctx: *anyopaque) vfs.Error!void {
    const v = volumeOf(ctx);
    const written = writeBackAll(v);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    setNow(v);
    try commitAllLocked(v);
    if (!written) return error.Io;
}

/// Sizes in clusters; FAT has no inodes to count.
fn statfs(ctx: *anyopaque, out: *vfs.Space) void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    // (Clusters kept for what is written and not yet written back are
    // not free.)
    const free = (v.vol.freeClusters() catch 0) -| v.reserved;
    out.* = .{
        .magic = MAGIC,
        .block_size = v.vol.cluster_bytes,
        .blocks = v.vol.cluster_count,
        .free = free,
        .available = free,
        .files = 0,
        .free_files = 0,
        .read_only = v.read_only,
    };
}

// The nodes' functions (`vfs.Ops`)

const ops: vfs.Ops = .{
    .read = read,
    .read_checked = readChecked,
    .read_user = readUser,
    .write = write,
    .truncate = truncate,
    .size = size,
    .meta = meta,
    .set_times = setTimes,
    .set_mode = setNodeMode,
    .set_owner = setNodeOwner,
    .retain = retain,
    .release = release,
    .hold_map = holdMap,
    .sync = syncNode,
    .flush = flush,
    .on_disk = true,
};

/// A read-only volume's: nothing that changes the file, so that it is
/// not opened for writing (`EROFS`).
const ro_ops: vfs.Ops = .{
    .read = read,
    .read_checked = readChecked,
    .read_user = readUser,
    .size = size,
    .meta = meta,
    .retain = retain,
    .release = release,
    .hold_map = holdMap,
    .on_disk = true,
};

/// `vfs.Ops.read_checked`: a damaged file is an I/O error, as Linux says.
fn readChecked(node: *const vfs.Node, offset: u64, buf: []u8) vfs.Error!usize {
    const f = fileOf(node);
    const v = f.vol;
    v.common.lock.lock();
    // Through the file's pages in the cache, made at its first read and
    // kept (`filemap.zig`, "Files that are only read"): what was read
    // before is a look there and a copy, with the volume not locked and
    // its chain not walked (a cached 4 KiB read took 65 times Linux's
    // time, and with four threads, which took turns at the lock, 350;
    // through the pages, 2.1 to 2.2 times, and 5.7 to 7 with four,
    // measured 2026-12-01).
    if (objectFor(v, f)) |fo| {
        v.common.lock.unlock();
        defer filemap.put(fo);
        return pagecache.read(&fo.obj, offset, buf) catch error.Io;
    }
    // (No object: no memory for one, or a file whose name is gone.)
    defer v.common.lock.unlock();
    return v.vol.read(f.f.first_cluster, f.f.size, offset, buf) catch error.Io;
}

fn read(node: *const vfs.Node, offset: u64, buf: []u8) usize {
    return readChecked(node, offset, buf) catch 0;
}

/// `vfs.Ops.read_user`: from the file's pages in the cache straight into
/// the program's memory, the object found as `readChecked` finds it
/// (without one, stopped at once: the caller reads through a buffer).
fn readUser(node: *const vfs.Node, offset: u64, addr: u64, len: usize) vfs.Error!vfs.UserRead {
    const f = fileOf(node);
    const v = f.vol;
    v.common.lock.lock();
    const fo = objectFor(v, f) orelse {
        v.common.lock.unlock();
        return .{ .n = 0, .stopped = true };
    };
    v.common.lock.unlock();
    defer filemap.put(fo);
    const r = pagecache.readUser(&fo.obj, offset, addr, len) catch return error.Io;
    return .{ .n = r.n, .stopped = r.stopped };
}

/// `write`: into the file's pages in the cache only (delayed allocation,
/// as on myfs): the volume is told at write-back (`objectWrite`), by the
/// write-back thread, the committer, `fsync`, `sync` and `syncfs` before
/// they commit, and unmounting. The clusters the file will grow by are
/// kept now (`keepRoom`), so that a full volume is `ENOSPC` to this call.
/// Clusters are chosen at write-back, in `fat32.zig`'s order (the data,
/// then the FAT, and the entry only at the commit: rules 1 and 4).
fn write(node: *const vfs.Node, offset: u64, data: []const u8) vfs.Error!usize {
    const f = fileOf(node);
    const v = f.vol;
    if (v.read_only) return error.ReadOnly;
    if (data.len == 0) return 0;
    if (offset >= fat32.MAX_FILE) return error.TooLarge;
    const len: usize = @intCast(@min(data.len, fat32.MAX_FILE - offset));
    v.common.lock.lock();
    if (v.vol.failed) {
        v.common.lock.unlock();
        return error.Io;
    }
    if (objectFor(v, f)) |fo| {
        v.common.lock.unlock();
        defer filemap.put(fo);
        return writePages(v, f, fo, offset, data[0..len]);
    }
    // (No object: no memory for one, or a file whose name is gone.)
    defer v.common.lock.unlock();
    setNow(v);
    const n = v.vol.writeFile(&f.f, offset, data) catch |e| return toVfs(v, e);
    noteChange(v);
    return n;
}

/// `write` of the file `f` whose object is `fo`: in pieces of as many
/// pages as one `copyInDirty` pins, room kept for each, copied in, the
/// object's size grown and only then the pages made written.
fn writePages(v: *Volume, f: *File, fo: *filemap.FileObject, offset: u64, data: []const u8) vfs.Error!usize {
    const PAGE = pagecache.PAGE_SIZE;
    var done: usize = 0;
    while (done < data.len) {
        const pos = offset + done;
        const want = @min(data.len - done, (pagecache.MAX_PINNED - 1) * PAGE);
        const piece = keepRoom(v, f, fo, pos, want) catch |e| return if (done != 0) done else e;
        // What was past the old end within its last page reads as zeroes
        // once the file grows over it.
        const old = fo.size.load(.acquire);
        if (pos + piece > old) pagecache.zeroTail(&fo.obj, old);
        var pinned: pagecache.Pinned = .{};
        defer pagecache.unpinAll(&pinned);
        const lead: usize = @intCast(pos % PAGE);
        const copied: usize = if (pagecache.copyInDirty(&fo.obj, pos, data[done..][0..piece], &pinned)) |_| piece else |e| blk: {
            // The pages pinned were copied whole: those bytes are written.
            const whole = if (pinned.n == 0) 0 else @min(piece, pinned.n * PAGE - lead);
            if (whole == 0) {
                if (done != 0) return done;
                return if (e == error.OutOfMemory) error.NoSpace else error.Io;
            }
            break :blk whole;
        };
        growSize(fo, pos + copied);
        fo.mtime.store(@intCast(clock.wallNanos()), .release);
        _ = pagecache.markWritten(pos, copied, &pinned);
        noteData(v);
        done += copied;
        if (copied != want) break;
    }
    return done;
}

/// The object's size at least `end`.
fn growSize(fo: *filemap.FileObject, end: u64) void {
    var have = fo.size.load(.acquire);
    while (have < end) have = fo.size.cmpxchgWeak(have, end, .acq_rel, .acquire) orelse return;
}

/// Clusters of `bytes`.
fn clustersFor(v: *const Volume, bytes: u64) u64 {
    const cb: u64 = v.vol.cluster_bytes;
    return (bytes + cb - 1) / cb;
}

/// Room for `want` bytes written to `f` at `pos` (`v` not locked): the
/// clusters the file grows by past what it has on the volume and what is
/// kept for it already (FAT has no holes: a write past the end takes the
/// clusters before it too), kept (`File.reserved`, `Volume.reserved`).
/// How many of the bytes have room: all, or, once what was written to
/// every file is written back and the clusters are counted again, as
/// many as fit; `error.NoSpace` for none.
fn keepRoom(v: *Volume, f: *File, fo: *filemap.FileObject, pos: u64, want: usize) vfs.Error!usize {
    var tried = false;
    while (true) {
        {
            v.common.lock.lock();
            defer v.common.lock.unlock();
            if (v.vol.failed) return error.Io;
            const end = @max(pos + want, fo.size.load(.acquire));
            const have = clustersFor(v, f.f.size) + f.reserved;
            const more = clustersFor(v, end) -| have;
            const free = @as(u64, v.vol.freeClusters() catch 0) -| v.reserved;
            if (more <= free) {
                f.reserved += more;
                v.reserved += more;
                return want;
            }
            if (tried) {
                const fits_end = (have + free) * @as(u64, v.vol.cluster_bytes);
                if (fits_end <= pos) return error.NoSpace;
                f.reserved += free;
                v.reserved += free;
                return @intCast(@min(want, fits_end - pos));
            }
        }
        tried = true;
        _ = writeBackAll(v);
    }
}

/// The clusters kept for `f` (`v` locked) down to what its pages still
/// have past the volume's file (after a write-back, a cut).
fn settle(v: *Volume, f: *File) void {
    const fo = f.object orelse return unreserve(v, f);
    const need = clustersFor(v, fo.size.load(.acquire)) -| clustersFor(v, f.f.size);
    if (need >= f.reserved) return;
    v.reserved -= f.reserved - need;
    f.reserved = need;
}

/// No clusters kept for `f` any more (`v` locked).
fn unreserve(v: *Volume, f: *File) void {
    v.reserved -= f.reserved;
    f.reserved = 0;
}

/// Tell the committer that data was written to a file of `v` (not locked).
fn noteData(v: *Volume) void {
    if (@atomicLoad(bool, &v.noted, .acquire)) return;
    const held = wake_lock.acquire();
    defer wake_lock.release(held);
    if (!pending) {
        pending = true;
        _ = wake.wakeAll();
    }
}

/// Write back the pages of every file of `v` (not locked) written and not
/// yet in the volume: before a commit that is to have them. False if any
/// could not be.
fn writeBackAll(v: *Volume) bool {
    var ok = true;
    var skip: usize = 0;
    while (true) {
        var found: [8]*filemap.FileObject = undefined;
        var n: usize = 0;
        {
            v.common.lock.lock();
            defer v.common.lock.unlock();
            var seen: usize = 0;
            buckets: for (&v.index) |*slot| {
                var it = slot.*;
                while (it) |f| : (it = f.hnext) {
                    seen += 1;
                    if (seen <= skip) continue;
                    const fo = f.object orelse continue;
                    if (fo.obj.unwritten.load(.acquire) == 0) continue;
                    if (n == found.len) break :buckets;
                    filemap.get(fo);
                    found[n] = fo;
                    n += 1;
                    skip = seen;
                }
            }
        }
        if (n == 0) return ok;
        for (found[0..n]) |fo| {
            filemap.writeBack(fo) catch {
                ok = false;
            };
            filemap.put(fo);
        }
    }
}

/// What was written to the file `at` names, written into the volume now
/// (`v` not locked): before a rename, whose entries say what the volume
/// has (rule 5).
fn writeBackAt(v: *Volume, at: *const vfs.Name) void {
    const fo = blk: {
        v.common.lock.lock();
        defer v.common.lock.unlock();
        var e: fat32.Entry = undefined;
        entryOf(v, at, &e) catch return;
        const f = listed(v, e.location) orelse return;
        const fo = f.object orelse return;
        if (fo.obj.unwritten.load(.acquire) == 0) return;
        filemap.get(fo);
        break :blk fo;
    };
    defer filemap.put(fo);
    filemap.writeBack(fo) catch {};
}

fn truncate(node: *const vfs.Node, new_size: u64) vfs.Error!void {
    const f = fileOf(node);
    const v = f.vol;
    if (v.read_only) return error.ReadOnly;
    v.common.lock.lock();
    const object = f.object;
    if (object) |fo| filemap.get(fo);
    defer if (object) |fo| filemap.put(fo);
    if (object) |fo| if (fo.obj.unwritten.load(.acquire) != 0) {
        // What was written, into the volume first: the cut is then of
        // the volume's file as the pages have it.
        v.common.lock.unlock();
        filemap.writeBack(fo) catch {};
        v.common.lock.lock();
    };
    if (new_size == f.f.size and (if (object) |fo| fo.size.load(.acquire) == new_size else true)) {
        v.common.lock.unlock();
        return;
    }
    var old: u64 = 0;
    if (object) |fo| {
        old = fo.size.load(.acquire);
        if (new_size < old) {
            // Nothing is read past the new end from here on, then the
            // file and its pages are cut.
            v.common.lock.unlock();
            filemap.shrink(fo, new_size);
            v.common.lock.lock();
        } else pagecache.zeroTail(&fo.obj, old);
    }
    const cut: vfs.Error!void = blk: {
        defer v.common.lock.unlock();
        setNow(v);
        v.vol.truncateFile(&f.f, new_size) catch |e| break :blk toVfs(v, e);
        if (object) |fo| {
            fo.size.store(f.f.size, .release);
            fo.mtime.store(0, .release); // (the file has the cut's time)
        }
        settle(v, f);
        noteChange(v);
        break :blk {};
    };
    if (object) |fo| {
        if (cut) |_| {
            if (new_size < old) pagecache.truncate(&fo.obj, new_size);
        } else |_| if (new_size < old) fo.size.store(old, .release); // not cut: as it was
    }
    return cut;
}

// Files' pages in the cache

/// The cache object of the file `f` (`v` locked), held once for the
/// caller: the one it has, or a new one, which the volume keeps
/// (`FileObject.cached`). Null without memory, and for a file whose name
/// is gone and that has none (its clusters go with its last holder: no
/// new hold is put on it).
noinline fn objectFor(v: *Volume, f: *File) ?*filemap.FileObject {
    if (f.object) |fo| {
        filemap.get(fo);
        return fo;
    }
    if (f.f.location == 0) return null;
    if (v.object_count >= OBJECTS_KEPT) letOneGo(v);
    const node: vfs.Node = .{ .size = f.f.size, .ctx = @intFromPtr(f), .ops = if (v.read_only) &ro_ops else &ops, .ino = f.f.location };
    // (`create` holds the file, as a node does.)
    const fo = filemap.create(&object_fs, &node, f.f.location, f.f.size) orelse return null;
    f.object = fo;
    v.object_count += 1;
    // The volume's hold: its pages stay from one open to the next.
    filemap.get(fo);
    fo.cached = true;
    return fo;
}

/// The volume (locked) no longer keeps `f`'s object: it goes with its
/// last other hold.
fn uncache(f: *File) void {
    const fo = f.object orelse return;
    if (!fo.cached) return;
    fo.cached = false;
    filemap.put(fo);
}

/// Too many objects kept: one that nobody uses just now is let go of
/// (`v` locked).
fn letOneGo(v: *Volume) void {
    for (&v.index) |*slot| {
        var it = slot.*;
        while (it) |f| : (it = f.hnext) {
            const fo = f.object orelse continue;
            if (fo.cached and filemap.holds(fo) == 1) return uncache(f);
        }
    }
}

/// `blockfs.Mounted.uncache`: before the volume is unmounted, nothing is
/// kept (each object holds a file, and would make the volume busy).
fn uncacheAll(m: *blockfs.Mounted) void {
    const v: *Volume = @fieldParentPtr("common", m);
    {
        // The committer leaves it alone from now on (and a round of it
        // under way is over first: it holds the files it writes back).
        list_lock.lock();
        defer list_lock.unlock();
        v.unmounting = true;
    }
    v.common.lock.lock();
    defer v.common.lock.unlock();
    for (&v.index) |*slot| {
        var it = slot.*;
        while (it) |f| : (it = f.hnext) uncache(f);
    }
}

/// `blockfs.Mounted.kept`: busy, it stays mounted: committed as before.
fn keptMounted(m: *blockfs.Mounted) void {
    const v: *Volume = @fieldParentPtr("common", m);
    list_lock.lock();
    defer list_lock.unlock();
    v.unmounting = false;
}

const object_fs: filemap.Fs = .{ .read = objectRead, .write = objectWrite, .write_pages = objectWritePages, .forget = objectForget, .ahead = objectAhead };

/// Pieces of a chain at most this many pages apart on the device are read
/// ahead as one request.
const AHEAD_GAP = 16;

/// `filemap.Fs.ahead`: the file is read in sequence, and its pages `first
/// .. first + n` are likely next. Its chain is walked that far and the
/// sectors it goes through are read ahead as the device's pages, piece by
/// piece: a chain in pieces is read ahead as far as the file goes, where
/// the device's own look for sequences reads on past the end of each
/// piece (as for myfs: `myfsfs.objectAhead`). If the volume is busy, not
/// this time: the reader does not wait for it.
fn objectAhead(fo: *filemap.FileObject, first: u64, n: u64) void {
    const f = fileOf(&fo.file);
    const v = f.vol;
    if (!v.common.lock.tryLock()) return;
    defer v.common.lock.unlock();
    const size_now: u64 = f.f.size;
    const PAGE = 4096;
    if (f.f.first_cluster == 0 or first * PAGE >= size_now) return;
    const cb: u64 = v.vol.cluster_bytes;
    const bps: u64 = v.vol.bytes_per_sector;
    const end_byte = @min((first + n) * PAGE, size_now);
    var index: u64 = first * PAGE / cb;
    const end_index = (end_byte + cb - 1) / cb;
    // (The reader's place in the chain is put back: it goes on from there.)
    const reader = v.vol.walkNow();
    defer v.vol.walkBack(reader);
    var from: u64 = 0;
    var to: u64 = 0;
    while (index < end_index) {
        const piece = (v.vol.pieceOf(f.f.first_cluster, @intCast(index), @intCast(end_index - index)) catch break) orelse break;
        const at = piece.sector * bps;
        const p0 = at / PAGE;
        const p1 = (at + piece.clusters * cb + PAGE - 1) / PAGE;
        if (to != from and p0 + 1 >= to and p0 -| to <= AHEAD_GAP) {
            to = @max(to, p1);
        } else {
            if (to != from) pagecache.prefetch(v.cached.obj, from, to - from);
            from = p0;
            to = p1;
        }
        index += piece.clusters;
    }
    if (to != from) pagecache.prefetch(v.cached.obj, from, to - from);
    const done = index * cb / PAGE;
    if (done > fo.ahead_end.load(.monotonic)) fo.ahead_end.store(done, .release);
}

/// `filemap.Fs.read`: a page of the file, zeroes past its end.
fn objectRead(fo: *filemap.FileObject, offset: u64, buf: []u8) filemap.IoError!void {
    const f = fileOf(&fo.file);
    const v = f.vol;
    v.common.lock.lock();
    defer v.common.lock.unlock();
    // (Sectors the file's own read-ahead had made ready: their read says
    // nothing to the device's look for sequences.)
    v.cached.quiet = offset / 4096 < fo.ahead_end.load(.acquire);
    defer v.cached.quiet = false;
    const n = if (offset >= f.f.size) 0 else v.vol.read(f.f.first_cluster, f.f.size, offset, buf) catch return error.Io;
    @memset(buf[n..], 0);
}

/// For tests: what was written through `node` (a file of a FAT volume)
/// written into the volume now, its clusters chosen, not committed.
pub fn writeBackNode(node: *const vfs.Node) void {
    const f = fileOf(node);
    const fo = blk: {
        f.vol.common.lock.lock();
        defer f.vol.common.lock.unlock();
        const fo = f.object orelse return;
        filemap.get(fo);
        break :blk fo;
    };
    defer filemap.put(fo);
    filemap.writeBack(fo) catch {};
}

/// `filemap.Fs.write`: a page written back into the volume, as far as the
/// file goes now (the object's size, under the lock), the file growing
/// with it: its clusters chosen now, the data written and the FAT after
/// it (`fat32.zig`, rules 1 and 4: the entry at the commit). Pages past
/// the volume's end below this one that are written and not yet in the
/// volume are written first (`writeBelow`), so that the file never grows
/// over zeroes where its pages have data. A file whose name is gone and
/// that is still held is written as any (its holders read it on, from
/// the volume once its pages are dropped); its clusters go with its last
/// holder.
fn objectWrite(fo: *filemap.FileObject, offset: u64, data: []const u8) filemap.IoError!void {
    const f = fileOf(&fo.file);
    const v = f.vol;
    if (v.read_only) return error.ReadOnly;
    v.common.lock.lock();
    defer v.common.lock.unlock();
    // (No read-ahead below a write-back: as myfs's.)
    v.cached.quiet = true;
    defer v.cached.quiet = false;
    defer settle(v, f);
    const file_size = fo.size.load(.acquire);
    if (offset >= file_size) return;
    const end = @min(offset + data.len, file_size);
    const PAGE = pagecache.PAGE_SIZE;
    if (end > f.f.size and offset / PAGE > f.f.size / PAGE) {
        try writeBelow(v, f, fo, f.f.size / PAGE, offset / PAGE, file_size);
    }
    try writeOut(v, f, fo, offset, data[0..@intCast(end - offset)]);
}

/// `filemap.Fs.write_pages`: neighbouring pages written back under one
/// hold of the volume's lock, with `objectWrite`'s rules.
fn objectWritePages(fo: *filemap.FileObject, offset: u64, pages: []const *const pagecache.Page) filemap.IoError!void {
    const f = fileOf(&fo.file);
    const v = f.vol;
    if (v.read_only) return error.ReadOnly;
    v.common.lock.lock();
    defer v.common.lock.unlock();
    v.cached.quiet = true;
    defer v.cached.quiet = false;
    defer settle(v, f);
    const file_size = fo.size.load(.acquire);
    if (offset >= file_size) return;
    const PAGE = pagecache.PAGE_SIZE;
    if (offset / PAGE > f.f.size / PAGE) {
        try writeBelow(v, f, fo, f.f.size / PAGE, offset / PAGE, file_size);
    }
    for (pages, 0..) |p, i| {
        const at = offset + i * PAGE;
        if (at >= file_size) return;
        try writeOut(v, f, fo, at, p[0..@intCast(@min(PAGE, file_size - at))]);
    }
}

/// The pages of `fo` from `from` to before `to` written and not yet in
/// the volume, written into it (`v` locked), lowest first.
noinline fn writeBelow(v: *Volume, f: *File, fo: *filemap.FileObject, from: u64, to: u64, file_size: u64) filemap.IoError!void {
    const PAGE = pagecache.PAGE_SIZE;
    var at = from;
    while (at < to) {
        var pinned: pagecache.Pinned = .{};
        pagecache.pinUnwritten(&fo.obj, at, to, to, &pinned);
        defer pagecache.unpinAll(&pinned);
        if (pinned.n == 0) return;
        for (pinned.entries[0..pinned.n]) |e| {
            const start = e.index * PAGE;
            if (start >= file_size) return;
            const n: usize = @intCast(@min(PAGE, file_size - start));
            try writeOut(v, f, fo, start, pagecache.bytesOf(e)[0..n]);
        }
        at = pinned.entries[pinned.n - 1].index + 1;
    }
}

/// `data` written into the file at `offset` (`v` locked), with the time
/// of the write that put it in the page (the file's time left as it is
/// if it was set since).
fn writeOut(v: *Volume, f: *File, fo: *filemap.FileObject, offset: u64, data: []const u8) filemap.IoError!void {
    const t = fo.mtime.load(.acquire);
    const kept = f.f.mtime;
    v.vol.now = if (t != 0) t else @intCast(clock.wallNanos());
    const done = v.vol.writeFile(&f.f, offset, data) catch |e| {
        if (e == error.NoSpace) _ = fo.no_space.fetchAdd(1, .acq_rel);
        _ = toVfs(v, e) catch {};
        return error.Io;
    };
    if (t == 0) f.f.mtime = kept;
    noteChange(v);
    if (done != data.len) {
        _ = fo.no_space.fetchAdd(1, .acq_rel);
        return error.Io;
    }
}

/// `filemap.Fs.forget`: the file has no object any more, if nobody found
/// it again.
fn objectForget(fo: *filemap.FileObject, _: bool, seen: u64) bool {
    const f = fileOf(&fo.file);
    const v = f.vol;
    v.common.lock.lock();
    defer v.common.lock.unlock();
    if (!filemap.isIdle(fo, seen)) return false;
    if (f.object == fo) f.object = null;
    v.object_count -= 1;
    return true;
}

/// The file's size: its object's (larger than the volume's while pages
/// written past its end are not written back).
fn size(node: *const vfs.Node) u64 {
    const f = fileOf(node);
    f.vol.common.lock.lock();
    defer f.vol.common.lock.unlock();
    if (f.object) |fo| return fo.size.load(.acquire);
    return f.f.size;
}

fn meta(node: *const vfs.Node) vfs.Meta {
    const f = fileOf(node);
    f.vol.common.lock.lock();
    defer f.vol.common.lock.unlock();
    // A write not yet written back changed the file's time.
    const written: i64 = if (f.object) |fo| fo.mtime.load(.acquire) else 0;
    return .{ .atime = f.f.atime, .mtime = @max(f.f.mtime, written), .ctime = f.f.ctime, .nlink = if (f.f.location == 0) 0 else 1, .mode = modeFor(f.vol, f.f.attributes), .uid = f.vol.owners.uid, .gid = f.vol.owners.gid, .ino = node.ino };
}

/// FAT keeps the last change to two seconds and the last access to the
/// day: what is set is that, read back.
fn setTimes(node: *const vfs.Node, atime: ?i64, mtime: ?i64) vfs.Error!void {
    const f = fileOf(node);
    const v = f.vol;
    if (v.read_only) return error.ReadOnly;
    v.common.lock.lock();
    defer v.common.lock.unlock();
    if (mtime) |t| {
        f.f.mtime = fatRounded(t, false);
        // What was written before is written back without a time of its own.
        if (f.object) |fo| fo.mtime.store(0, .release);
    }
    if (atime) |t| f.f.atime = fatRounded(t, true);
    f.f.stale = true;
    noteChange(v);
}

fn fatRounded(ns: i64, day: bool) i64 {
    const st = fat32.stamp(ns);
    return fat32.fatTime(st.date, if (day) 0 else st.time, 0) orelse fat32.FAT_EPOCH;
}

fn setNodeMode(node: *const vfs.Node, mode: u16) vfs.Error!void {
    const f = fileOf(node);
    const v = f.vol;
    if (v.read_only) return error.ReadOnly;
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const attributes = try attributesFor(v, f.f.attributes, mode);
    if (attributes == f.f.attributes) return;
    f.f.attributes = attributes;
    f.f.stale = true;
    noteChange(v);
}

fn setNodeOwner(node: *const vfs.Node, uid: ?u32, gid: ?u32, _: bool) vfs.Error!void {
    return if (fileOf(node).vol.owners.ownerKept(uid, gid)) {} else error.NotPermitted;
}

fn retain(node: *const vfs.Node) void {
    _ = fileOf(node).refs.fetchAdd(1, .monotonic);
}

/// The last holder lets go: a file without a name has its clusters freed
/// (its entry went before: rule 2); one written and not yet committed
/// stays listed for the committer; any other is let go of.
fn release(node: *const vfs.Node) void {
    const f = fileOf(node);
    // Any hold but the last is let go of without the lock. The last one
    // goes under it: whoever finds a file with no holders while it has
    // the volume locked (the committer, a rename over it) frees it, and
    // a count that reached nothing before the lock was taken would leave
    // this call with a file that is gone.
    var have = f.refs.load(.acquire);
    while (have > 1) {
        have = f.refs.cmpxchgWeak(have, have - 1, .acq_rel, .acquire) orelse return;
    }
    const v = f.vol; // (ours still: the hold is not let go of yet)
    v.common.lock.lock();
    defer v.common.lock.unlock();
    if (f.refs.fetchSub(1, .acq_rel) != 1) return; // held again meanwhile, by a copy of the node
    _ = v.common.open.fetchSub(1, .release);
    forget(v, f);
}

/// `vfs.Ops.hold_map`: a private mapping holds the file as a node does;
/// its hold is given up by `blockfs`'s releaser, since a region goes
/// where the volume's lock cannot be taken.
fn holdMap(node: *const vfs.Node, take: bool, _: bool) void {
    if (take) retain(node) else blockfs.releaseLater(&fileOf(node).later, node.*);
}

/// `release` with `v` locked, for a node made inside a call.
fn releaseLocked(v: *Volume, f: *File) void {
    if (f.refs.fetchSub(1, .acq_rel) != 1) return;
    _ = v.common.open.fetchSub(1, .release);
    forget(v, f);
}

fn forget(v: *Volume, f: *File) void {
    if (f.f.location == 0) {
        const first = f.f.first_cluster;
        unlist(v, f);
        if (!v.read_only) {
            setNow(v);
            v.vol.freeChain(first) catch |e| {
                _ = toVfs(v, e) catch {}; // told; nobody to tell it to
            };
        }
        return;
    }
    if (!f.f.stale) unlist(v, f);
}

/// `fsync` and `fdatasync`: the file's entry written, and the volume
/// synced (FAT has nothing smaller to put on the medium).
fn syncNode(node: *const vfs.Node, _: bool) vfs.Error!void {
    const f = fileOf(node);
    const v = f.vol;
    if (v.read_only) return;
    // What was written to it, into the volume first.
    const fo = blk: {
        v.common.lock.lock();
        defer v.common.lock.unlock();
        const fo = f.object orelse break :blk null;
        filemap.get(fo);
        break :blk fo;
    };
    defer if (fo) |o| filemap.put(o);
    if (fo) |o| filemap.writeBack(o) catch {};
    v.common.lock.lock();
    defer v.common.lock.unlock();
    setNow(v);
    v.names.changed(); // (the entry is written)
    v.vol.commitFile(&f.f) catch |e| return toVfs(v, e);
    v.vol.sync() catch |e| return toVfs(v, e);
    if (fo) |o| if (pagecache.hasError(&o.obj)) {
        return if (o.no_space.load(.acquire) != 0) error.NoSpace else error.Io;
    };
}

/// `vfs.Ops.flush`: a descriptor of the file is closed: a write-back of
/// it that failed is told (FAT's nodes of a file share what they know of
/// it, so every close after says so, as every `fsync` does).
fn flush(node: *const vfs.Node) vfs.Error!void {
    const f = fileOf(node);
    const v = f.vol;
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const fo = f.object orelse return;
    if (!pagecache.hasError(&fo.obj)) return;
    return if (fo.no_space.load(.acquire) != 0) error.NoSpace else error.Io;
}
