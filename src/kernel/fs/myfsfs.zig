//! myfs volumes (`docs/filesystem.md`) mounted in the VFS, read-write or
//! read-only: the one place in the kernel that knows both the VFS and
//! myfs. myfs itself (`fs/myfs/`, a module of its own) knows nothing of
//! the kernel, and nothing else in the kernel reaches into it: what the
//! rest sees is a `vfs.Fs` and its nodes (decision 3 of
//! `docs/design-beyond-linux.md`, "kept replaceable"). The table of
//! mounted volumes, mounting and unmounting are `blockfs.zig`'s, shared
//! with FAT32 and EROFS.
//!
//! **Through the page cache.** myfs reads and writes a block device of
//! its own making (`blockfs.Cached`), whose blocks are the cache's pages of the
//! partition (`pagecache.openDevice`) and whose flush is the cache's
//! `sync` of it. So file data, tree nodes and free-space maps are cached
//! pages, written back by the cache when it likes, and myfs's commit
//! ("tree, flush, superblock, flush") becomes: write the tree and the map
//! into the cache; `sync` (every page dirtied before it written back, the
//! device flushed); write the superblock into the cache; `sync` again.
//! The order holds whatever write-back does meanwhile: every page myfs
//! dirties between two commits is a block the newest commit on the medium
//! does not use (myfs hands out no other), so writing it early harms
//! nothing; and the only block that does matter, the superblock, reaches
//! the cache after the first `sync` has returned, so neither write-back
//! nor a writer held at the cache's hard limit can put it on the medium
//! before what it points to. The volume's lock keeps every other writer
//! of the volume out while a commit runs. Batching in the cache (pages
//! written back as requests of neighbours, several in flight) changes
//! none of this: `sync` waits for every request it started, and for those
//! others started, before it flushes, and only then returns. A block the
//! cache does not have is read, with the missing blocks after it and
//! those read ahead, by the cache's I/O threads, on stacks of their own:
//! below a path walk, the VFS and the tree, the driver's wait does not
//! fit on the caller's.
//!
//! **When data is on the medium.** A commit is whole: everything done
//! before it, in order. `fsync` and `fdatasync` of a file or directory,
//! `syncfs`, `sync` and unmounting commit; and so does the committer
//! thread (`committer`): 5 seconds (`commit_ticks`, ext4's default
//! `commit=5`) after the first change since the last commit, and at once
//! when much is waiting (`much_blocks`: 8 MiB of blocks). A failed commit
//! or operation makes the volume refuse everything after it (myfs's
//! `Failed`): every `fsync` of every descriptor says `EIO` until the
//! volume is mounted again, and the failures are counted per mount
//! (`errorsOf`).
//!
//! **Locking.** One mutex per volume (`blockfs.Mounted.lock`), held for
//! each call into myfs: I/O sleeps, so not a spinlock. A finer one (a
//! lock per inode, readers in parallel) is later work. The committer
//! takes `list_lock` and then each volume's; mounting and unmounting take
//! `blockfs`'s table lock, then `list_lock`, then the volume's.
//!
//! **Files.** A file looked up or made is a small block of the heap
//! (`File`) holding its inode number, counted (the volume is busy while
//! there are any), and listed in its volume, so that myfs can ask whether
//! an inode is open (`KeepOpen`): a file whose last name goes while it is
//! open goes on myfs's orphan list, on the medium, and is freed when its
//! last holder lets go (or, after a crash, at the next read-write mount).
//! Inode numbers are myfs's own, the same each time.
//!
//! **FIFOs and sockets' names** are inodes of those types; the number the
//! kernel knows a FIFO's pipe (or a socket) by is kept in memory beside
//! them (`fifos`), and one is given again after a mount.
//!
//! **Mappings.** A private mapping of a file is filled page by page as it
//! is touched (`user_memory.handleFault`), its region holding the file
//! (`holdMap`, given up through `blockfs`'s releaser). A shared mapping
//! maps the page cache's pages of the file's own object (`filemap.zig`;
//! "Files mapped shared" below), which `read`, `write` and `ftruncate` of
//! the file go through while it exists, and whose dirty pages `fsync`,
//! `sync` and `syncfs` write into the volume before they commit. Not yet:
//! `fallocate` that reserves blocks; access times (reads do not change
//! them, as with `noatime`).

const std = @import("std");
const myfs = @import("myfs");
const vfs = @import("../vfs.zig");
const blk = @import("../block/device.zig");
const blockfs = @import("blockfs.zig");
const heap = @import("../heap.zig");
const pagecache = @import("../pagecache.zig");
const filemap = @import("../filemap.zig");
const clock = @import("../clock.zig");
const thread = @import("../thread.zig");
const timer = @import("../timer.zig");
const kfifo = @import("../fifo.zig");
const kunix = @import("../unix.zig");
const random = @import("../random.zig");
const Mutex = @import("../sync/mutex.zig").Mutex;
const SpinLock = @import("../sync/spinlock.zig").SpinLock;
const crc32c = @import("../../arch/x86_64/crc32c.zig");
const pmm = @import("../pmm.zig");
const WaitQueue = @import("../sync/wait_queue.zig").WaitQueue;

const log = std.log.scoped(.myfs);

/// `statfs`'s `f_type` for myfs: "myfs" in ASCII.
pub const MAGIC: i64 = 0x6d79_6673;

/// The bit of a name's number that says it is a socket's (`syscall.zig`'s
/// `SOCKET_ENTRY`): such a name is kept as a socket inode.
const SOCKET_ENTRY: u64 = 1 << 63;

const OBJECT_CHAINS = 256;
/// The files a volume keeps the pages of at most (each holds its file,
/// some hundred bytes; their pages are the page cache's, counted and
/// given up there).
const OBJECTS_KEPT = 1024;

/// A volume, mounted.
const Volume = struct {
    common: blockfs.Mounted,
    cached: blockfs.Cached,
    /// What myfs reads and writes: `cached`'s device.
    dev: blk.Device,
    vol: *myfs.Volume,
    read_only: bool,
    /// The files nodes hold, listed (`File.prev`, `File.next`).
    files: ?*File = null,
    /// The page-cache objects of its files (`filemap.zig`): of files that
    /// were read (kept, `FileObject.cached`, so that their pages stay from
    /// one call and one open to the next) and of files mapped shared; one
    /// at most for an inode, in chains by inode (`FileObject.key`, `.next`).
    objects: [OBJECT_CHAINS]?*filemap.FileObject = @splat(null),
    object_count: usize = 0,
    /// The chain the next object to let go of is looked for in
    /// (`letOneGo`).
    object_hand: usize = 0,
    /// Paths looked up before, and the inodes they named (`resolveCached`).
    names: blockfs.Names(u64) = .{},
    /// The numbers the kernel knows FIFOs and sockets' names by, by inode.
    /// (A list, searched: few, and a hash map's hash takes kilobytes of a
    /// Debug kernel's stack.)
    fifos: std.ArrayList(FifoName) = .empty,
    /// Operations and commits that failed (each time the volume said so).
    errors: u32 = 0,
    /// Commits made, for tests.
    commits: u64 = 0,
    /// The committer knows of the last change (reset when it commits).
    noted: bool = false,
    /// In the committer's list.
    next: ?*Volume = null,
};

/// A FIFO's or socket's name, and the number the kernel knows it by.
const FifoName = struct { ino: u64, id: u64 };

fn fifoId(v: *Volume, ino: u64) ?u64 {
    for (v.fifos.items) |n| if (n.ino == ino) return n.id;
    return null;
}

/// A file of a volume, as nodes hold it.
const File = struct {
    vol: *Volume,
    ino: u64,
    refs: std.atomic.Value(u32),
    /// Its last name went while it was open: on the orphan list.
    orphan: bool = false,
    /// Mappings' holds given up, waiting for the releaser (`holdMap`).
    later: blockfs.Later = .{},
    /// It is the hold of a page-cache object on its file (`objectFor`):
    /// that object. While the volume only keeps the object (nobody uses
    /// it), the file is not open for it (`isOpen`).
    object: ?*filemap.FileObject = null,
    /// The cache object this open file reads through, held once for as
    /// long as the file is, from its first read (`readChecked`): later
    /// reads find it here, with no lock of the volume's. Null before, and
    /// in an object's own `File`.
    reads_through: ?*filemap.FileObject = null,
    prev: ?*File = null,
    next: ?*File = null,
};

pub const MountError = blockfs.MountError;

/// Mount the myfs volume on the block device `device` at `path` (an
/// absolute, normalized path of a directory: the caller has checked),
/// read-only if `read_only`. `error.Unrecognized` for a device without
/// one, or with one this code does not open (the log says why).
pub fn mount(device: []const u8, path: []const u8, read_only: bool) MountError!void {
    return blockfs.mount(device, path, read_only, open, fsOf);
}

/// The myfs volume on `dev` opened read-write and kept, in no place of the
/// VFS (`blockfs.attach`): its `vfs.Fs` in `out`, of which directories are
/// put here and there (`subtree.zig`): the system's writable state.
pub fn attach(dev: *const blk.Device, out: *vfs.Fs) MountError!void {
    return blockfs.attach(dev, dev.name, false, open, fsOf, out);
}

/// `mount` of a device that need not be in the registry (a test's, a
/// recorded one), which stays where it is while it is mounted.
pub fn mountDevice(dev: *const blk.Device, path: []const u8, read_only: bool) MountError!void {
    return blockfs.mountDevice(dev, dev.name, path, read_only, open, fsOf);
}

/// Unmount what `mount` (of any filesystem on a block device) put at
/// `path`; a myfs volume is committed first.
pub const unmount = blockfs.unmount;

/// Make a new, empty myfs volume on all of `dev` (what `mkfs-myfs` does on
/// the host), with a random identity and key of names' hash, the root
/// directory root's and the time now; straight on the device, not through
/// the cache (its pages of the device are dropped first, so none is
/// stale). For tests and, later, an installer.
pub fn makeVolume(dev: *const blk.Device) error{ Io, OutOfMemory, Unrecognized }!void {
    if (pagecache.openDevice(dev)) |o| pagecache.closeDevice(o);
    var opts: myfs.volume.FormatOptions = .{ .uuid = undefined, .hash_key = undefined, .time = timeOf(@intCast(clock.wallNanos())) };
    random.bytes(&opts.uuid);
    random.bytes(&opts.hash_key);
    const v = myfs.Volume.make(heap.allocator, dev, opts) catch |e| return switch (e) {
        error.Io => error.Io,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unrecognized,
    };
    v.close();
}

// ---------------------------------------------------------------------
// Mounting

/// The checksum of myfs's blocks by the CPU's `crc32` instruction, where
/// it has one and it gives what the tables give (`myfs.format.crc_fn`);
/// looked at once, before the first volume.
var crc_chosen = std.atomic.Value(bool).init(false);

fn chooseCrc() void {
    if (crc_chosen.swap(true, .acq_rel)) return;
    if (crc32c.available() and crc32c.agrees()) myfs.format.crc_fn = crc32c.hash;
}

fn open(dev: *const blk.Device, name: []const u8, read_only: bool) MountError!*blockfs.Mounted {
    if (!read_only and dev.ops.write == null) return error.ReadOnly;
    chooseCrc();
    startThreads();
    const obj = pagecache.openDevice(dev) orelse {
        say(name, "its blocks cannot be cached");
        return error.Unrecognized;
    };
    errdefer pagecache.closeDevice(obj);
    const v = try heap.allocator.create(Volume);
    errdefer heap.allocator.destroy(v);
    v.* = .{
        .common = .{ .dev = dev, .destroy = destroy, .uncache = uncacheAll },
        .cached = .{ .inner = dev, .obj = obj },
        .dev = undefined,
        .vol = undefined,
        .read_only = read_only,
    };
    v.dev = v.cached.device(read_only);
    v.vol = myfs.Volume.open(heap.allocator, &v.dev, .{ .read_only = read_only }) catch |e| {
        say(name, @errorName(e));
        return switch (e) {
            error.Io => error.Io,
            error.OutOfMemory, error.NoSpace => error.OutOfMemory,
            error.ReadOnly => error.ReadOnly,
            else => error.Unrecognized,
        };
    };
    v.vol.keep_open = .{ .ctx = v, .is_open = isOpen };
    // Of the tree, as many nodes in memory as a five-hundredth of the
    // machine's pages (a node read and taken apart is two or three
    // pages; so about half a percent of memory), at least what a volume
    // keeps anywhere and at most 4096: a directory of ten thousand names
    // stays in memory where there is room for it.
    v.vol.tree.keepNodes(@min(pmm.totalPages() / 512, 4096));
    v.names.init();
    opened(v, name);
    return &v.common;
}

/// Why `name` was not mounted. Not inlined, as `opened`: a log line's
/// arguments would be in `open`'s frame, under which the volume is read.
noinline fn say(name: []const u8, why: []const u8) void {
    log.warn("{s}: not mounted: {s}", .{ name, why });
}

/// `v`, opened, is told of and listed for the committer.
noinline fn opened(v: *Volume, name: []const u8) void {
    const st = v.vol.stats();
    log.info("{s}: myfs, generation {d}, {d} blocks of 4096 bytes, {d} free, {d} inodes", .{ name, st.generation, st.blocks, st.free, st.inodes });
    list_lock.lock();
    defer list_lock.unlock();
    v.next = volumes;
    volumes = v;
}

/// The committer, made with the
/// first volume mounted (before it is read) and kept.
noinline fn startThreads() void {
    list_lock.lock();
    defer list_lock.unlock();
    if (started) return;
    started = true;
    _ = thread.spawn(committer, null) catch log.warn("no committer thread: volumes are committed only by fsync, sync and unmounting", .{});
}

/// Unmounting: committed, then let go of, with its cached pages.
fn destroy(m: *blockfs.Mounted) void {
    const v: *Volume = @fieldParentPtr("common", m);
    {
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
    // (No object is left: each holds a file, and the volume was not busy.)
    std.debug.assert(v.object_count == 0);
    v.names.deinit();
    if (!v.read_only) commitLocked(v) catch log.warn("{s}: the last commit failed: what was not committed before is lost", .{v.common.dev.name});
    v.vol.close();
    v.common.lock.unlock();
    v.fifos.deinit(heap.allocator);
    pagecache.closeDevice(v.cached.obj);
    heap.allocator.destroy(v);
}

fn fsOf(m: *blockfs.Mounted) vfs.Fs {
    const v: *Volume = @fieldParentPtr("common", m);
    var fs: vfs.Fs = .{
        .ctx = m,
        .lookup = lookup,
        .is_dir = isDir,
        .next = next,
        .readlink = readLink,
        .fifo_at = fifoAt,
        .mode_of = modeOf,
        .owner_of = ownerOf,
        .meta_of = metaOf,
        .busy = blockfs.busy,
        .statfs = statfs,
    };
    if (!v.read_only) {
        fs.create = create;
        fs.mkdir = mkdir;
        fs.unlink = unlink;
        fs.rmdir = rmdir;
        fs.rename = rename;
        fs.mkfifo = mkfifo;
        fs.symlink = symlink;
        fs.set_mode = setMode;
        fs.set_owner = setOwner;
        fs.link = link;
        fs.sync = syncFs;
    }
    return fs;
}

fn volumeOf(ctx: *anyopaque) *Volume {
    return @fieldParentPtr("common", blockfs.mountedOf(ctx));
}

/// The failures counted on the volume mounted at `path` (null: none is):
/// for tests.
pub fn errorsOf(path: []const u8) ?u32 {
    list_lock.lock();
    defer list_lock.unlock();
    var it = volumes;
    while (it) |v| : (it = v.next) if (std.mem.eql(u8, v.common.path, path)) return v.errors;
    return null;
}

/// The generation of the volume's newest commit and how many commits this
/// mount made, of the volume mounted at `path`: for tests.
pub fn commitsOf(path: []const u8) ?struct { generation: u64, commits: u64 } {
    list_lock.lock();
    defer list_lock.unlock();
    var it = volumes;
    while (it) |v| : (it = v.next) {
        if (!std.mem.eql(u8, v.common.path, path)) continue;
        v.common.lock.lock();
        defer v.common.lock.unlock();
        return .{ .generation = v.vol.generation(), .commits = v.commits };
    }
    return null;
}

// ---------------------------------------------------------------------
// Committing

/// The committer's volumes, and the lock that keeps them while it goes
/// through them (and while one comes or goes).
var list_lock: Mutex = .{};
var volumes: ?*Volume = null;
var started = false;

/// What wakes the committer: a change noted (`pending`) or much waiting
/// (`kicked`). A spinlock of the default rank, only for its wait queue.
var wake_lock: SpinLock = .{};
var wake: WaitQueue = .{};
var pending = false;
var kicked = false;

/// How long after the first change since the last commit the committer
/// commits: ext4's default (`commit=5`). Tests set it shorter.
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
/// Blocks waiting for a commit (dirty tree nodes and data written) that
/// make the committer commit at once: 8 MiB, so that a writer does not
/// build a transaction the volume or memory has no room for.
pub var much_blocks: u64 = 2048;

/// Tell the committer that `v` (locked) has changed.
/// `myfs.Volume.resolve`, for the calls that only look: a path looked up
/// since the volume last changed is not walked again (`blockfs.Names`;
/// the VFS asks by whole paths, up to four times a system call, and each
/// walked every directory on the way: a `stat` of a name in a directory
/// of 10 000 took 70 times Linux's time, measured 2026-11-30; 10 times
/// with this cache, measured 2026-12-01). What is
/// kept is the inode's number; the inode itself is read as ever. Null
/// for a path that names nothing, or that could not be looked up. `v`
/// locked.
noinline fn resolveCached(v: *Volume, path: []const u8) ?u64 {
    switch (v.names.get(path)) {
        .value => |ino| return ino.*,
        .nothing => return null,
        .unknown => {},
    }
    const ino = v.vol.resolve(path) catch |e| {
        // (Only what the volume says is not there: a failure is told
        // every time.)
        if (e == error.NotFound or e == error.NotDirectory) v.names.put(path, null);
        return null;
    };
    v.names.put(path, &ino);
    return ino;
}

fn noteChange(v: *Volume) void {
    // Whatever changed, no path looked up before is known any more.
    v.names.changed();
    const much = v.vol.pending() >= much_blocks;
    if (v.noted and !much) return;
    v.noted = true;
    const held = wake_lock.acquire();
    defer wake_lock.release(held);
    if (much) kicked = true;
    if (!pending or much) {
        pending = true;
        _ = wake.wakeAll();
    }
}

/// Commits, in a thread of its own: sleeps while nothing has changed (no
/// timer: an idle system takes no wake-ups for it).
fn committer() void {
    while (true) {
        {
            const held = wake_lock.acquire();
            defer wake_lock.release(held);
            while (!pending and !kicked) wake.wait(&wake_lock);
            if (!kicked) _ = wake.waitTimeout(&wake_lock, @max(commit_ticks, 1));
            pending = false;
            kicked = false;
        }
        commitAll();
    }
}

fn commitAll() void {
    list_lock.lock();
    defer list_lock.unlock();
    var it = volumes;
    while (it) |v| : (it = v.next) {
        v.common.lock.lock();
        defer v.common.lock.unlock();
        v.noted = false;
        if (!v.read_only and v.vol.isChanged() and !v.vol.isFailed()) commitLocked(v) catch {};
    }
}

/// Commit `v` (locked); `error.Io` if that failed or anything failed
/// before (the error sticks).
fn commitLocked(v: *Volume) vfs.Error!void {
    if (v.read_only) return if (v.vol.isFailed()) error.Io else {};
    const changed = v.vol.isChanged();
    v.vol.commit() catch |e| return failedImpl(v, e);
    if (changed) v.commits += 1;
}

// ---------------------------------------------------------------------
// Helpers

/// myfs's time now: the wall clock. With a volume, the time it stamps.
fn setNow(v: ?*Volume) void {
    const t = timeOf(@intCast(clock.wallNanos()));
    if (v) |one| one.vol.now = t;
}

fn timeOf(ns: i64) myfs.Time {
    return .{ .sec = @divFloor(ns, std.time.ns_per_s), .nsec = @intCast(@mod(ns, std.time.ns_per_s)) };
}

fn nanosOf(t: myfs.Time) i64 {
    const s = std.math.mul(i64, t.sec, std.time.ns_per_s) catch return if (t.sec < 0) std.math.minInt(i64) else std.math.maxInt(i64);
    return std.math.add(i64, s, t.nsec) catch std.math.maxInt(i64);
}

/// The VFS's error for myfs's; a failure of the device or of the volume
/// is counted.
fn toVfs(v: *Volume, e: myfs.Error) vfs.Error {
    return switch (e) {
        error.Corrupt, error.Io, error.Failed => failedImpl(v, e),
        error.NoSpace, error.OutOfMemory => error.NoSpace,
        error.NotFound => error.NotFound,
        error.Exists => error.Exists,
        error.NotDirectory => error.NotDirectory,
        error.IsDirectory => error.IsDirectory,
        error.NotEmpty => error.NotEmpty,
        error.NameTooLong => error.NameTooLong,
        error.InvalidName, error.Invalid => error.Invalid,
        error.TooManyLinks => error.TooManyLinks,
        error.TooLarge => error.TooLarge,
        error.ReadOnly => error.ReadOnly,
    };
}

fn failedImpl(v: *Volume, e: myfs.Error) vfs.Error {
    if (v.errors == 0) log.err("{s}: {s}: the volume refuses everything now, until it is mounted again", .{ v.common.dev.name, @errorName(e) });
    v.errors +|= 1;
    return error.Io;
}

/// The directory `path` is in and its last part.
const Place = struct { dir: u64, name: []const u8 };

fn placeOf(v: *Volume, path: []const u8) vfs.Error!Place {
    if (path.len <= 1) return error.Invalid; // the root has no parent here
    const p = v.vol.parentOf(path) catch |e| return toVfs(v, e);
    return .{ .dir = p.dir, .name = p.name };
}

/// The inode `path` names into `out` (its number returned), or null. By
/// pointer: an inode is large for a frame under a system call.
fn inodeAt(v: *Volume, path: []const u8, out: *myfs.Inode) ?u64 {
    const ino = resolveCached(v, path) orelse return null;
    v.vol.statInto(ino, out) catch return null;
    return ino;
}

/// Whether a node holds inode `ino` (`myfs.volume.KeepOpen`); `v` locked.
fn isOpen(ctx: *anyopaque, ino: u64) bool {
    const v: *Volume = @ptrCast(@alignCast(ctx));
    var it = v.files;
    while (it) |f| : (it = f.next) {
        if (f.ino != ino) continue;
        // Pages kept of a file nobody has open or mapped do not keep the
        // file: its last name gone, its blocks are freed at once, and the
        // object with them (`markOrphan`).
        if (f.object) |fo| if (onlyKept(fo)) continue;
        return true;
    }
    return false;
}

/// Whether nobody but the volume holds `fo`: used by nobody just now (no
/// open file reads through it, no call is in it), never mapped; kept for
/// its pages by the volume, or on its way out (let go of by its last
/// holder, the releaser not yet come for it).
fn onlyKept(fo: *const filemap.FileObject) bool {
    return !fo.mapped and fo.refs.load(.acquire) <= @intFromBool(fo.cached);
}

/// The objects of inode `ino` (`v` locked) are of no file any more (the
/// inode is freed, and its number may be another file's next): out of
/// their chain, and no longer kept.
fn unchainObjects(v: *Volume, ino: u64) void {
    var at = chainOf(v, ino);
    while (at.*) |fo| {
        if (fo.key != ino) {
            at = &fo.next;
            continue;
        }
        at.* = fo.next;
        v.object_count -= 1;
        uncache(fo);
    }
}

/// The files of `ino` are orphans now if its last name went.
fn markOrphan(v: *Volume, ino: u64) void {
    const orphan = v.vol.isOrphan(ino) catch false;
    var i: myfs.Inode = undefined;
    const gone = orphan or if (v.vol.statInto(ino, &i)) |_| false else |_| true;
    if (gone) {
        for (v.fifos.items, 0..) |n, at| if (n.ino == ino) {
            _ = v.fifos.swapRemove(at);
            break;
        };
    }
    if (gone and !orphan) {
        // The inode is freed: pages kept of it are of no file any more.
        unchainObjects(v, ino);
    }
    if (!orphan) return;
    var it = v.files;
    while (it) |f| : (it = f.next) {
        if (f.ino == ino) f.orphan = true;
    }
    // Its pages are kept no longer: the object holds the file, and an
    // orphan's blocks are freed with its last hold.
    var kept = chainOf(v, ino).*;
    while (kept) |fo| : (kept = fo.next) {
        if (fo.key == ino) uncache(fo);
    }
}

/// A node for inode `ino` (a file of `size` bytes), held once; `v` locked.
fn nodeFor(v: *Volume, ino: u64, bytes: u64) ?vfs.Node {
    const f = heap.allocator.create(File) catch return null;
    f.* = .{ .vol = v, .ino = ino, .refs = .init(1), .next = v.files };
    if (v.files) |first| first.prev = f;
    v.files = f;
    _ = v.common.open.fetchAdd(1, .monotonic);
    return .{ .size = bytes, .ctx = @intFromPtr(f), .ops = if (v.read_only) &ro_ops else &ops, .ino = ino };
}

fn fileOf(node: *const vfs.Node) *File {
    return @ptrFromInt(node.ctx);
}

fn metaFor(ino: u64, i: *const myfs.Inode) vfs.Meta {
    return .{
        .atime = nanosOf(i.atime),
        .mtime = nanosOf(i.mtime),
        .ctime = nanosOf(i.ctime),
        .nlink = i.nlink,
        .mode = @intCast(i.mode & 0o7777),
        .uid = i.uid,
        .gid = i.gid,
        .ino = ino,
    };
}

// ---------------------------------------------------------------------
// The filesystem's functions (`vfs.Fs`): each with the volume locked

fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const ino = resolveCached(v, path) orelse return null;
    var i: myfs.Inode = undefined;
    v.vol.statInto(ino, &i) catch return null;
    if (i.fileType() != .file) return null;
    return nodeFor(v, ino, i.size);
}

fn isDir(ctx: *anyopaque, path: []const u8) bool {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var i: myfs.Inode = undefined;
    _ = inodeAt(v, path, &i) orelse return false;
    return i.fileType() == .directory;
}

/// `vfs.Fs.next`: the cookie is myfs's (an entry's position, plus one:
/// stable while others come and go). Devices are passed over: the VFS
/// has no nodes for them yet.
fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    if (name_buf.len < myfs.format.NAME_MAX) return null;
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const ino = resolveCached(v, dir) orelse return null;
    while (true) {
        const e = (v.vol.readDir(ino, cookie, name_buf[0..myfs.format.NAME_MAX]) catch return null) orelse return null;
        const kind: @FieldType(vfs.DirEntry, "kind") = switch (e.type) {
            .file => .file,
            .directory => .directory,
            .symlink => .symlink,
            .fifo, .socket => .fifo,
            .char_device, .block_device => continue,
        };
        return .{ .name = e.name, .kind = kind, .ino = e.ino };
    }
}

fn readLink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const ino = resolveCached(v, path) orelse return null;
    return linkTargetOf(v, ino, buf);
}

/// `readLink` once the path is resolved: the target of `ino`, if it is a
/// link. (Its inode is not in `readLink`'s frame, which is under the
/// walk of the path: every part of every path looked at on the volume
/// comes through here, `vfs.followLinks`.)
noinline fn linkTargetOf(v: *Volume, ino: u64, buf: []u8) ?usize {
    var i: myfs.Inode = undefined;
    v.vol.statInto(ino, &i) catch return null;
    if (i.fileType() != .symlink) return null;
    return v.vol.readlink(ino, buf) catch null;
}

fn create(ctx: *anyopaque, path: []const u8) vfs.Error!vfs.Node {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const at = try placeOf(v, path);
    setNow(v);
    const ino = v.vol.create(at.dir, at.name, .{}) catch |e| return toVfs(v, e);
    noteChange(v);
    return nodeFor(v, ino, 0) orelse error.NoSpace;
}

fn mkdir(ctx: *anyopaque, path: []const u8) vfs.Error!void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const at = try placeOf(v, path);
    setNow(v);
    _ = v.vol.mkdir(at.dir, at.name, 0o755, 0, 0) catch |e| return toVfs(v, e);
    noteChange(v);
}

fn unlink(ctx: *anyopaque, path: []const u8) vfs.Error!void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const at = try placeOf(v, path);
    const e = (v.vol.lookup(at.dir, at.name) catch |err| return toVfs(v, err)) orelse return error.NotFound;
    setNow(v);
    v.vol.unlink(at.dir, at.name) catch |err| return toVfs(v, err);
    markOrphan(v, e.ino);
    noteChange(v);
}

fn rmdir(ctx: *anyopaque, path: []const u8) vfs.Error!void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const at = try placeOf(v, path);
    setNow(v);
    v.vol.rmdir(at.dir, at.name) catch |e| return toVfs(v, e);
    noteChange(v);
}

/// POSIX's `rename`: what `new` named is replaced in the same step, and
/// the step is part of one transaction, so on the medium it is whole and
/// after everything done before it.
fn rename(ctx: *anyopaque, old: []const u8, new: []const u8) vfs.Error!void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const from = try placeOf(v, old);
    const to = try placeOf(v, new);
    const replaced = v.vol.lookup(to.dir, to.name) catch |e| return toVfs(v, e);
    setNow(v);
    v.vol.rename(from.dir, from.name, to.dir, to.name) catch |e| return toVfs(v, e);
    if (replaced) |r| markOrphan(v, r.ino);
    noteChange(v);
}

fn link(ctx: *anyopaque, old: []const u8, new: []const u8) vfs.Error!void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const ino = v.vol.resolve(old) catch |e| return toVfs(v, e);
    const to = try placeOf(v, new);
    setNow(v);
    v.vol.link(ino, to.dir, to.name) catch |e| return toVfs(v, e);
    noteChange(v);
}

fn symlink(ctx: *anyopaque, path: []const u8, target: []const u8) vfs.Error!void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const at = try placeOf(v, path);
    setNow(v);
    _ = v.vol.symlink(at.dir, at.name, target, 0, 0) catch |e| return toVfs(v, e);
    noteChange(v);
}

/// `vfs.Fs.fifo_at`: the number of the FIFO or socket's name at `path`,
/// given now if this mount has not given it one yet.
fn fifoAt(ctx: *anyopaque, path: []const u8) ?u64 {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const ino = resolveCached(v, path) orelse return null;
    return fifoOf(v, ino);
}

/// The rest of `fifoAt` once the path is resolved, in a frame of its own:
/// the inode and the rest of what is made here are not on the stack
/// while the lookup goes deep (a `stat` of a path through a disk's
/// volume, the deepest path the kernel has; 512 bytes in a Debug build
/// when it was all one function, 2026-12-01).
noinline fn fifoOf(v: *Volume, ino: u64) ?u64 {
    var i: myfs.Inode = undefined;
    v.vol.statInto(ino, &i) catch return null;
    const t = i.fileType();
    if (t != .fifo and t != .socket) return null;
    if (fifoId(v, ino)) |id| return id;
    // A name from before this mount: its socket is gone (connecting is
    // refused), a FIFO's pipe starts empty.
    const id = if (t == .socket) kunix.newId() | SOCKET_ENTRY else kfifo.newId();
    v.fifos.append(heap.allocator, .{ .ino = ino, .id = id }) catch return null;
    return id;
}

fn mkfifo(ctx: *anyopaque, path: []const u8, id: u64) vfs.Error!void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const at = try placeOf(v, path);
    v.fifos.ensureUnusedCapacity(heap.allocator, 1) catch return error.NoSpace;
    setNow(v);
    const ino = v.vol.create(at.dir, at.name, .{ .type = if (id & SOCKET_ENTRY != 0) .socket else .fifo }) catch |e| return toVfs(v, e);
    v.fifos.appendAssumeCapacity(.{ .ino = ino, .id = id });
    noteChange(v);
}

fn modeOf(ctx: *anyopaque, path: []const u8) ?u16 {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var i: myfs.Inode = undefined;
    _ = inodeAt(v, path, &i) orelse return null;
    return @intCast(i.mode & 0o7777);
}

fn ownerOf(ctx: *anyopaque, path: []const u8) ?[2]u32 {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var i: myfs.Inode = undefined;
    _ = inodeAt(v, path, &i) orelse return null;
    return .{ i.uid, i.gid };
}

fn metaOf(ctx: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const ino = resolveCached(v, path) orelse return false;
    var i: myfs.Inode = undefined;
    v.vol.statInto(ino, &i) catch return false;
    out.* = metaFor(ino, &i);
    return true;
}

fn changeAt(v: *Volume, path: []const u8, a: myfs.volume.Attr) vfs.Error!void {
    const ino = v.vol.resolve(path) catch |e| return toVfs(v, e);
    setNow(v);
    v.vol.setAttr(ino, a) catch |e| return toVfs(v, e);
    noteChange(v);
}

fn setMode(ctx: *anyopaque, path: []const u8, mode: u16) vfs.Error!void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    return changeAt(v, path, .{ .mode = mode });
}

fn setOwner(ctx: *anyopaque, path: []const u8, uid: ?u32, gid: ?u32) vfs.Error!void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    return changeAt(v, path, .{ .uid = uid, .gid = gid });
}

/// `vfs.Fs.sync`: a commit, with what shared mappings wrote in it.
fn syncFs(ctx: *anyopaque) vfs.Error!void {
    const v = volumeOf(ctx);
    const written = writeBackObjects(v);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    try commitLocked(v);
    if (!written) return error.Io;
}

fn statfs(ctx: *anyopaque, out: *vfs.Space) void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const st = v.vol.stats();
    out.* = .{
        .magic = MAGIC,
        .block_size = myfs.BLOCK,
        .blocks = st.blocks,
        .free = st.free,
        .available = st.free,
        // Inodes are not counted out in advance: as many as blocks allow.
        .files = st.inodes + st.free,
        .free_files = st.free,
        .read_only = v.read_only,
    };
}

// ---------------------------------------------------------------------
// The nodes' functions (`vfs.Ops`)

const ops: vfs.Ops = .{
    .read = read,
    .read_checked = readChecked,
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
    .map_object = mapObject,
    .sync = syncNode,
    .on_disk = true,
};

/// A read-only volume's: nothing that changes the file, so that it is
/// not opened for writing (`EROFS`).
const ro_ops: vfs.Ops = .{
    .read = read,
    .read_checked = readChecked,
    .size = size,
    .meta = meta,
    .retain = retain,
    .release = release,
    .hold_map = holdMap,
    .map_object = mapObject,
    .sync = syncNode,
    .on_disk = true,
};

// ---------------------------------------------------------------------
// Files mapped shared: their pages in the page cache (`filemap.zig`)
//
// A file mapped shared has an object of its own in the cache, listed in
// its volume (`Volume.objects`) from the first such `mmap` until the last
// hold on it goes. While it is listed, the file's data is read through it
// (`readChecked`), written into it as well as to the volume (`write`), and
// cut short through it (`truncate`), so `read`, `write` and the mappings
// see one copy. The object reads and writes the file as any call does,
// with the volume locked (`object_fs`); what it writes back goes into the
// next commit like any write, and `fsync`, `sync` and `syncfs` write its
// dirty pages back first, so a commit they make has them.

fn chainOf(v: *Volume, ino: u64) *?*filemap.FileObject {
    return &v.objects[@intCast(ino % OBJECT_CHAINS)];
}

/// The object of inode `ino` of `v` (locked), held once, or null.
fn objectOf(v: *Volume, ino: u64) ?*filemap.FileObject {
    var it = chainOf(v, ino).*;
    while (it) |fo| : (it = fo.next) {
        if (fo.key != ino) continue;
        filemap.get(fo);
        return fo;
    }
    return null;
}

/// The object of the file `node` (inode `ino`) of `v` (locked), held once
/// for the caller: the one there is, or a new one, which the volume keeps
/// (`FileObject.cached`). `error.IsDirectory` for what is not a file.
noinline fn objectFor(v: *Volume, node: *const vfs.Node, ino: u64) vfs.Error!*filemap.FileObject {
    if (objectOf(v, ino)) |fo| return fo;
    if (v.vol.isFailed()) return error.Io;
    var i: myfs.Inode = undefined;
    v.vol.statInto(ino, &i) catch |e| return toVfs(v, e);
    if (i.fileType() != .file) return error.IsDirectory;
    if (v.object_count >= OBJECTS_KEPT) letOneGo(v);
    // A hold on the file of the object's own (not the caller's node,
    // which goes with the caller's descriptor): `isOpen` tells it apart.
    _ = node;
    const own = nodeFor(v, ino, i.size) orelse return error.NoSpace;
    const fo = filemap.create(&object_fs, &own, ino, i.size) orelse {
        dropNew(v, fileOf(&own));
        return error.NoSpace;
    };
    fileOf(&own).object = fo;
    _ = fileOf(&own).refs.fetchSub(1, .acq_rel); // (the object has its own hold now)
    const head = chainOf(v, ino);
    fo.next = head.*;
    head.* = fo;
    v.object_count += 1;
    // The volume's own hold: its pages stay from call to call.
    filemap.get(fo);
    fo.cached = true;
    return fo;
}

/// A file made a moment ago for nothing (`v` locked): out of the list.
fn dropNew(v: *Volume, f: *File) void {
    if (f.prev) |p| p.next = f.next else v.files = f.next;
    if (f.next) |n| n.prev = f.prev;
    heap.allocator.destroy(f);
    _ = v.common.open.fetchSub(1, .release);
}

/// The volume (locked) no longer keeps `fo`: it goes with its last other
/// hold (its file's last name went, the volume has too many, or is to be
/// unmounted).
fn uncache(fo: *filemap.FileObject) void {
    if (!fo.cached) return;
    fo.cached = false;
    filemap.put(fo);
}

/// Too many objects kept: one that nobody uses just now is let go of,
/// the next one found from where the last was (`v` locked).
fn letOneGo(v: *Volume) void {
    for (0..OBJECT_CHAINS) |_| {
        const chain = v.object_hand;
        v.object_hand = (v.object_hand + 1) % OBJECT_CHAINS;
        var it = v.objects[chain];
        while (it) |fo| : (it = fo.next) {
            if (fo.cached and !fo.mapped and fo.refs.load(.acquire) == 1) {
                uncache(fo);
                return;
            }
        }
    }
}

/// `blockfs.Mounted.uncache`: before the volume is unmounted, nothing is
/// kept (each object holds a file, and would make the volume busy).
fn uncacheAll(m: *blockfs.Mounted) void {
    const v: *Volume = @fieldParentPtr("common", m);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    for (&v.objects) |*chain| {
        const head = chain.*;
        var it = head;
        while (it) |fo| : (it = fo.next) uncache(fo);
    }
}

/// `vfs.Ops.map_object`: the file's object (made now, if it was neither
/// read nor mapped before), held once for the caller.
fn mapObject(node: *const vfs.Node) vfs.Error!vfs.Node {
    const f = fileOf(node);
    const v = f.vol;
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const fo = objectFor(v, node, f.ino) catch |e| return if (e == error.IsDirectory) error.Invalid else e;
    fo.mapped = true; // it may have dirty pages from now on
    return filemap.node(fo);
}

const object_fs: filemap.Fs = .{ .read = objectRead, .write = objectWrite, .forget = objectForget, .ahead = objectAhead };

/// Pieces of a file at most this many blocks apart are read ahead as one.
const AHEAD_GAP = 16;

/// `filemap.Fs.ahead`: the file is read in sequence, and its pages `first
/// .. first + n` are likely next. The blocks they lie in are read ahead
/// as the device's pages, piece by piece wherever the file's extents put
/// them: a file in pieces (written beside others, or as the volume
/// filled) is read ahead as far as the file goes and no further, where
/// the device's own look for sequences reads on past the end of each
/// piece and starts small again at the next (a file in pieces of 16
/// blocks took seven times as long to read cold as one in a piece, with
/// four times its blocks read: measured 2026-12-01). Linux reads ahead
/// by file too (`file_ra_state`). If the volume is busy, not this
/// time: the reader does not wait for it.
fn objectAhead(fo: *filemap.FileObject, first: u64, n: u64) void {
    const f = fileOf(&fo.file);
    const v = f.vol;
    if (!v.common.lock.tryLock()) return;
    defer v.common.lock.unlock();
    var at = first;
    const end = first + n;
    // Pieces a few blocks apart are read as one request, with what lies
    // between them: a request costs more than the blocks (a file written
    // block by block beside another has every other block; so read, it
    // is one request a window, not one a block).
    var from: u64 = 0;
    var to: u64 = 0;
    while (at < end) {
        const piece = (v.vol.pieceOf(f.ino, at, end - at) catch break) orelse {
            at += 1; // a hole: nothing to read
            continue;
        };
        if (to != from and piece.start >= to and piece.start - to <= AHEAD_GAP) {
            to = piece.start + piece.count;
        } else {
            if (to != from) pagecache.prefetch(v.cached.obj, from, to - from);
            from = piece.start;
            to = piece.start + piece.count;
        }
        at += piece.count;
    }
    if (to != from) pagecache.prefetch(v.cached.obj, from, to - from);
    if (at > fo.ahead_end.load(.monotonic)) fo.ahead_end.store(at, .release);
}

/// `filemap.Fs.read`: a page of the file, zeroes past its end.
fn objectRead(fo: *filemap.FileObject, offset: u64, buf: []u8) filemap.IoError!void {
    const f = fileOf(&fo.file);
    const v = f.vol;
    v.common.lock.lock();
    defer v.common.lock.unlock();
    // A page is a block of the volume: the one block, by the short way
    // (`readBlockOfFile`: this lies under a `read`, a page fault or an
    // `execve`, and above the device's own reading), and what of it is
    // past the file's end is zeroes.
    const file_size = fo.size.load(.acquire);
    if (buf.len != myfs.BLOCK or offset % myfs.BLOCK != 0 or offset >= file_size) {
        const n = if (offset >= file_size) 0 else v.vol.read(f.ino, offset, buf) catch |e| {
            _ = toVfs(v, e) catch {};
            return error.Io;
        };
        @memset(buf[n..], 0);
        return;
    }
    _ = v.vol.takeDataBlockRead();
    // (A block the file's own read-ahead had made ready: its read says
    // nothing to the device's look for sequences, which would read on
    // past the file's piece.)
    v.cached.quiet = offset / myfs.BLOCK < fo.ahead_end.load(.acquire);
    defer v.cached.quiet = false;
    v.vol.readBlockOfFile(f.ino, offset / myfs.BLOCK, buf[0..myfs.BLOCK]) catch |e| {
        _ = toVfs(v, e) catch {};
        return error.Io;
    };
    if (file_size - offset < myfs.BLOCK) @memset(buf[@intCast(file_size - offset)..], 0);
    // The file's page has the data now: the volume's block it came from
    // need not stay in the cache as the device's page too. Read ahead on
    // the device, the next blocks are there for the next pages, and go
    // the same way.
    if (v.vol.takeDataBlockRead()) |b| _ = pagecache.forget(v.cached.obj, b, 1);
}

/// `filemap.Fs.write`: a page written back, as far as the file goes now
/// (it may have been cut short since the page was written).
fn objectWrite(fo: *filemap.FileObject, offset: u64, data: []const u8) filemap.IoError!void {
    const f = fileOf(&fo.file);
    const v = f.vol;
    if (v.read_only) return error.ReadOnly;
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var i: myfs.Inode = undefined;
    v.vol.statInto(f.ino, &i) catch return error.Io;
    if (offset >= i.size) return;
    const n: usize = @intCast(@min(data.len, i.size - offset));
    setNow(v);
    const done = v.vol.write(f.ino, offset, data[0..n]) catch |e| {
        _ = toVfs(v, e) catch {};
        return error.Io;
    };
    noteChange(v);
    if (done != n) return error.Io;
}

/// `filemap.Fs.forget`: the object's last hold went; out of the list
/// unless it was found again. Pages it could not write back are lost: the
/// volume refuses everything from now on, as for any failed write.
fn objectForget(fo: *filemap.FileObject, failed: bool, seen: u64) bool {
    const v = fileOf(&fo.file).vol;
    v.common.lock.lock();
    defer v.common.lock.unlock();
    if (!filemap.isIdle(fo, seen)) return false;
    var at = chainOf(v, fo.key);
    while (at.*) |one| : (at = &one.next) {
        if (one == fo) {
            at.* = one.next;
            v.object_count -= 1;
            break;
        }
    }
    if (failed) _ = failedImpl(v, error.Io) catch {};
    return true;
}

/// Write back the dirty pages of every object of `v` (not locked) into
/// the volume: before a commit that is to have them.
fn writeBackObjects(v: *Volume) bool {
    var ok = true;
    var skip: usize = 0;
    while (true) {
        var found: [8]*filemap.FileObject = undefined;
        var n: usize = 0;
        {
            v.common.lock.lock();
            defer v.common.lock.unlock();
            // (Only one that was mapped can have a dirty page: a `write`
            // puts its bytes in the volume as it puts them in the page.)
            var seen: usize = 0;
            chains: for (&v.objects) |*chain| {
                const head = chain.*;
                var it = head;
                while (it) |fo| : (it = fo.next) {
                    if (!fo.mapped) continue;
                    seen += 1;
                    if (seen <= skip) continue;
                    if (n == found.len) break :chains;
                    filemap.get(fo);
                    found[n] = fo;
                    n += 1;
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
        skip += n;
    }
}

fn readChecked(node: *const vfs.Node, offset: u64, buf: []u8) vfs.Error!usize {
    const f = fileOf(node);
    const v = f.vol;
    // Through the file's pages in the cache, which are made at its first
    // read and kept (`filemap.zig`, "Files that are only read"): what was
    // read before is a look there and a copy, the volume not asked. The
    // open file holds the object from its first read on, so every later
    // read takes no lock of the volume's at all: threads that read at
    // once (each its own file, or one file) do not wait for each other
    // (they took turns at the volume's mutex: twice as long a read with
    // each doubling of threads, measured 2026-11-30).
    if (@atomicLoad(?*filemap.FileObject, &f.reads_through, .acquire)) |fo| {
        return pagecache.read(&fo.obj, offset, buf) catch error.Io;
    }
    v.common.lock.lock();
    if (f.reads_through) |fo| {
        v.common.lock.unlock();
        return pagecache.read(&fo.obj, offset, buf) catch error.Io;
    }
    if (objectFor(v, node, f.ino)) |fo| {
        // (The hold `objectFor` gave is the open file's from here on.)
        @atomicStore(?*filemap.FileObject, &f.reads_through, fo, .release);
        v.common.lock.unlock();
        return pagecache.read(&fo.obj, offset, buf) catch error.Io;
    } else |_| {}
    // (No object: not a file, or no memory for one. The volume says.)
    defer v.common.lock.unlock();
    return v.vol.read(f.ino, offset, buf) catch |e| toVfs(v, e);
}

fn read(node: *const vfs.Node, offset: u64, buf: []u8) usize {
    return readChecked(node, offset, buf) catch 0;
}

fn write(node: *const vfs.Node, offset: u64, data: []const u8) vfs.Error!usize {
    const f = fileOf(node);
    const v = f.vol;
    if (v.read_only) return error.ReadOnly;
    v.common.lock.lock();
    if (objectOf(v, f.ino)) |fo| {
        v.common.lock.unlock();
        defer filemap.put(fo);
        return writeMapped(v, f, fo, offset, data);
    }
    defer v.common.lock.unlock();
    setNow(v);
    const n = v.vol.write(f.ino, offset, data) catch |e| return toVfs(v, e);
    noteChange(v);
    return n;
}

/// `write` of a file that has an object: each piece copied into the
/// object's pages (pinned, so that none is read again from the volume in
/// between), then written to the volume, then let go of: the two agree
/// once it returns, and a mapping sees it at once.
fn writeMapped(v: *Volume, f: *File, fo: *filemap.FileObject, offset: u64, data: []const u8) vfs.Error!usize {
    const PAGE = pagecache.PAGE_SIZE;
    var done: usize = 0;
    while (done < data.len) {
        const pos = offset + done;
        const piece = @min(data.len - done, (pagecache.MAX_PINNED - 1) * PAGE);
        // What was past the old end within its last page reads as zeroes
        // once the file grows over it.
        const old = fo.size.load(.acquire);
        if (pos + piece > old) pagecache.zeroTail(&fo.obj, old);
        var pinned: pagecache.Pinned = .{};
        defer pagecache.unpinAll(&pinned);
        pagecache.copyIn(&fo.obj, pos, data[done..][0..piece], &pinned) catch |e| {
            if (done != 0) return done;
            return if (e == error.OutOfMemory) error.NoSpace else error.Io;
        };
        v.common.lock.lock();
        defer v.common.lock.unlock();
        setNow(v);
        const n = v.vol.write(f.ino, pos, data[done..][0..piece]) catch |e| {
            if (done != 0) return done;
            return toVfs(v, e);
        };
        if (pos + n > fo.size.load(.acquire)) fo.size.store(pos + n, .release);
        noteChange(v);
        done += n;
        if (n != piece) break;
    }
    return done;
}

fn truncate(node: *const vfs.Node, new_size: u64) vfs.Error!void {
    const f = fileOf(node);
    const v = f.vol;
    if (v.read_only) return error.ReadOnly;
    v.common.lock.lock();
    const object = objectOf(v, f.ino);
    defer if (object) |fo| filemap.put(fo);
    var old: u64 = 0;
    if (object) |fo| {
        old = fo.size.load(.acquire);
        if (new_size < old) {
            // No mapping reaches past the new end from here on (the
            // object's size first, then every mapper's entries), then the
            // file and the cache are cut.
            v.common.lock.unlock();
            filemap.shrink(fo, new_size);
            v.common.lock.lock();
        } else pagecache.zeroTail(&fo.obj, old);
    }
    const cut: vfs.Error!void = blk: {
        defer v.common.lock.unlock();
        setNow(v);
        v.vol.truncate(f.ino, new_size) catch |e| break :blk toVfs(v, e);
        if (object) |fo| fo.size.store(new_size, .release);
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

fn size(node: *const vfs.Node) u64 {
    const f = fileOf(node);
    const v = f.vol;
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var i: myfs.Inode = undefined;
    v.vol.statInto(f.ino, &i) catch return 0;
    return i.size;
}

fn meta(node: *const vfs.Node) vfs.Meta {
    const f = fileOf(node);
    const v = f.vol;
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var i: myfs.Inode = undefined;
    v.vol.statInto(f.ino, &i) catch return .{ .atime = 0, .mtime = 0, .ctime = 0, .nlink = 0, .mode = 0, .ino = f.ino };
    return metaFor(f.ino, &i);
}

fn changeNode(node: *const vfs.Node, a: myfs.volume.Attr) vfs.Error!void {
    const f = fileOf(node);
    const v = f.vol;
    if (v.read_only) return error.ReadOnly;
    v.common.lock.lock();
    defer v.common.lock.unlock();
    setNow(v);
    v.vol.setAttr(f.ino, a) catch |e| return toVfs(v, e);
    noteChange(v);
}

fn setTimes(node: *const vfs.Node, atime: ?i64, mtime: ?i64) vfs.Error!void {
    return changeNode(node, .{ .atime = if (atime) |t| timeOf(t) else null, .mtime = if (mtime) |t| timeOf(t) else null });
}

fn setNodeMode(node: *const vfs.Node, mode: u16) vfs.Error!void {
    return changeNode(node, .{ .mode = mode });
}

fn setNodeOwner(node: *const vfs.Node, uid: ?u32, gid: ?u32) vfs.Error!void {
    return changeNode(node, .{ .uid = uid, .gid = gid });
}

fn retain(node: *const vfs.Node) void {
    _ = fileOf(node).refs.fetchAdd(1, .monotonic);
}

/// `vfs.Ops.hold_map`: a private mapping holds the file as a node does;
/// its hold is given up by `blockfs`'s releaser, since a region goes
/// where the volume's lock cannot be taken (and the last hold on an
/// orphan frees its blocks).
fn holdMap(node: *const vfs.Node, take: bool, _: bool) void {
    if (take) retain(node) else blockfs.releaseLater(&fileOf(node).later, node.*);
}

/// The last holder lets go: the file leaves the volume's list, and an
/// orphan no other node holds is freed.
fn release(node: *const vfs.Node) void {
    const f = fileOf(node);
    if (f.refs.fetchSub(1, .acq_rel) != 1) return;
    const v = f.vol;
    {
        v.common.lock.lock();
        defer v.common.lock.unlock();
        // Its hold on the object it read through, before the volume looks
        // whether the file is still open (`isOpen` takes an object that
        // only the volume keeps for no holder). Kept by the volume again
        // first if it was not (an unmount that found the volume busy has
        // let its holds go): then this hold is never the object's last,
        // which would go by the releaser, some time later, and an orphan's
        // room would not be back when its last descriptor is closed.
        if (f.reads_through) |fo| {
            if (!fo.cached) {
                filemap.get(fo);
                fo.cached = true;
            }
            filemap.put(fo);
        }
        if (f.prev) |p| p.next = f.next else v.files = f.next;
        if (f.next) |n| n.prev = f.prev;
        if (f.orphan and !isOpen(v, f.ino)) {
            setNow(v);
            if (v.vol.releaseOrphan(f.ino)) {
                noteChange(v);
                // Freed: an object of it still on its way out is of no
                // file now, and its own `File` is no orphan to free again.
                unchainObjects(v, f.ino);
                var it = v.files;
                while (it) |other| : (it = other.next) {
                    if (other.ino == f.ino) other.orphan = false;
                }
            } else |e| {
                _ = toVfs(v, e) catch {}; // counted; nobody to tell
            }
        }
    }
    heap.allocator.destroy(f);
    _ = v.common.open.fetchSub(1, .release);
}

/// `fsync` and `fdatasync`: a commit of the whole volume (myfs has no
/// log to put one file's changes in: `docs/filesystem.md`).
fn syncNode(node: *const vfs.Node, _: bool) vfs.Error!void {
    const f = fileOf(node);
    const v = f.vol;
    // What its shared mappings wrote, into the volume first (`filemap`).
    var written = true;
    v.common.lock.lock();
    if (objectOf(v, f.ino)) |fo| {
        v.common.lock.unlock();
        filemap.writeBack(fo) catch {
            written = false;
        };
        filemap.put(fo);
        v.common.lock.lock();
    }
    defer v.common.lock.unlock();
    try commitLocked(v);
    if (!written) return error.Io;
}
