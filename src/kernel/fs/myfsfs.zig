//! myfs volumes (`docs/persistence.md`) mounted in the VFS, read-write or
//! read-only: the one place in the kernel that knows both the VFS and
//! myfs. myfs itself (`fs/myfs/`, a module of its own) knows nothing of
//! the kernel, and nothing else in the kernel reaches into it: what the
//! rest sees is a `vfs.Fs` and its nodes (`docs/decisions.md`,
//! "kept replaceable"). The table of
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
//! before what it points to. `Volume.change` keeps every other writer
//! of the volume out while a commit writes its tree and map; the changes
//! let in while it flushes write only blocks no commit on the medium or
//! on its way there uses (myfs keeps them from being handed out until
//! the commit is there), so they too harm nothing written early. Batching in the cache (pages
//! written back as requests of neighbours, several in flight) changes
//! none of this: `sync` waits for every request it started, and for those
//! others started, before it flushes, and only then returns. A block the
//! cache does not have is read, with the missing blocks after it and
//! those read ahead, by the cache's I/O threads, on stacks of their own:
//! below a path walk, the VFS and the tree, the driver's wait does not
//! fit on the caller's.
//!
//! **Writing** (delayed allocation, as Linux's ext4). `write` copies into
//! the file's pages in the cache (its object, made at the first read or
//! write: `objectThrough`) and nothing else: the volume is told at
//! write-back (`objectWrite`), by the cache's write-back thread, by the
//! committer and by every commit, which writes back every file of the
//! volume first (`commitWhole`), so that a commit has everything written
//! before it. Until then the file's size and modification time are its
//! object's (`size`, `meta`, `lookup`). The room the pages will take is
//! kept at `write` (`keepRoom`: `ROOM_PER_PAGE` blocks for each page
//! written and not yet in the volume, below `myfs.Volume.room`), so a
//! full volume is `ENOSPC` to the call that filled it, not a failure at
//! write-back. A write-back grows the volume's file only over pages it
//! has (`writeBelow`), so a commit at any moment has a prefix of what
//! was written in order; a `rename` of a file with pages not yet written
//! back waits while a commit writes back (`renameGate`), so the commit
//! that has the new name has the data written before it. An error after
//! `write` returned (a failed write-back, a failed commit) is told once
//! to each open file at its `close` (`flush`) and at every `fsync`.
//! Write-backs asked by a system call run on the cache's syncer threads
//! (`pagecache.syncAway`): below `fsync` or `ftruncate`, a page's way
//! into the tree and the device's pages does not fit on a kernel stack.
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
//! **Locking** (`docs/locking.md`, "The locks of a myfs volume", says why).
//! A change of the volume (names, inodes, a write-back of a file's pages)
//! holds `Volume.change` and `Volume.tree` exclusive (`changeBegin`); a
//! call that only reads the volume holds `tree` shared (`readBegin`), so
//! readers run together, and beside the commit, which holds `change` and
//! `tree` shared while it writes the tree and the map, and then lets
//! changes in while it flushes and writes the superblock (they are the
//! next commit's; `commit_lock` keeps the next commit waiting until this
//! one is on the medium). Inodes read are kept in an inode cache (`icache`), read
//! with no lock, and a file's `stat` by its handle (`fileMeta`) takes no
//! lock of the volume's but an object chain's spinlock. The `File`s nodes
//! hold and the files' page-cache objects are in chains by inode, each
//! group of chains under a spinlock (`myfs_lists`); making an object is
//! under `Volume.objects_lock`. Order: `list_lock` (the committer's),
//! `commit_lock`, `change`, `tree`, `objects_lock` or `fifo_lock`, one spinlock;
//! mounting and unmounting take `blockfs`'s table lock before
//! `list_lock`. `blockfs.Mounted.lock` is not used by myfs.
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
//! them (`fifos`), and one is given again after a mount. **Device nodes**
//! are character and block device inodes with their number (`rdev`), on
//! the medium; to the VFS their word is made of it (`devices.Special`).
//!
//! **Mappings.** A private mapping of a file is filled page by page as it
//! is touched (`user_memory.handleFault`), its region holding the file
//! (`holdMap`, given up through `blockfs`'s releaser). A shared mapping
//! maps the page cache's pages of the file's own object (`filemap.zig`;
//! "Files mapped shared" below), the same pages `read`, `write` and
//! `ftruncate` of the file go through. Not yet:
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
const RwLock = @import("../sync/rwlock.zig").RwLock;
const SpinLock = @import("../sync/spinlock.zig").SpinLock;
const crc32c = @import("../../arch/x86_64/crc32c.zig");
const pmm = @import("../pmm.zig");
const WaitQueue = @import("../sync/wait_queue.zig").WaitQueue;

const log = std.log.scoped(.myfs);

/// `statfs`'s `f_type` for myfs: "myfs" in ASCII.
pub const MAGIC: i64 = 0x6d79_6673;

/// The inodes changed since a commit, as myfs keeps them (for tests).
pub const Touched = myfs.volume.Touched;

/// A special file's word (a FIFO's, a socket's name's, a device node's).
const devices = @import("../devices.zig");
const Special = devices.Special;

const OBJECT_CHAINS = 256;
const FILE_CHAINS = 256;
/// The spinlocks the chains of each kind are in groups under (chain `i`'s
/// is group `i % GROUPS`'s): each on a cache line of its own.
const GROUPS = 64;
/// The files a volume keeps the pages of at most (each holds its file,
/// some hundred bytes; their pages are the page cache's, counted and
/// given up there).
const OBJECTS_KEPT = 1024;

/// A spinlock with a cache line's room of its own (the heap aligns to 16
/// bytes at most: two may share a line, not more).
const Group = struct {
    lock: SpinLock = .{ .rank = .myfs_lists },
    _: [64 -| @sizeOf(SpinLock)]u8 = undefined,
};

/// A volume, mounted.
const Volume = struct {
    common: blockfs.Mounted,
    cached: blockfs.Cached,
    /// What myfs reads and writes: `cached`'s device.
    dev: blk.Device,
    vol: *myfs.Volume,
    read_only: bool,
    /// One commit at a time: held from its first half to its end, while
    /// changes come in between (`commitLocked`). Before `change`.
    commit_lock: Mutex = .{},
    /// One change at a time, and the commit's halves (see the top of the
    /// file).
    change: Mutex = .{},
    /// The tree and what the volume's calls read: shared by readers and
    /// the commit, a change's alone.
    tree: RwLock = .{},
    /// Making a file's page-cache object, and letting one go.
    objects_lock: Mutex = .{},
    /// `fifos`.
    fifo_lock: Mutex = .{},
    /// The files nodes hold, in chains by inode (`File.prev`, `File.next`),
    /// each under its group's lock.
    files: [FILE_CHAINS]?*File = @splat(null),
    file_groups: [GROUPS]Group = @splat(.{}),
    /// The page-cache objects of its files (`filemap.zig`): of files that
    /// were read (kept, `FileObject.cached`, so that their pages stay from
    /// one call and one open to the next) and of files mapped shared; one
    /// at most for an inode, in chains by inode (`FileObject.key`, `.next`),
    /// each under its group's lock.
    objects: [OBJECT_CHAINS]?*filemap.FileObject = @splat(null),
    object_groups: [GROUPS]Group = @splat(.{}),
    object_count: std.atomic.Value(usize) = .init(0),
    /// The chain the next object to let go of is looked for in
    /// (`letOneGo`, under `objects_lock`).
    object_hand: usize = 0,
    /// Paths looked up before, and the inodes they named (`resolveCached`),
    /// under `names_lock`.
    names: blockfs.Names(u64) = .{},
    names_lock: SpinLock = .{ .rank = .myfs_lists },
    /// Its number in the inode cache, which all volumes share (`icache`).
    icache_vol: myfs.icache.Vol = .{},
    /// The numbers the kernel knows FIFOs and sockets' names by, by inode.
    /// (A list, searched: few, and a hash map's hash takes kilobytes of a
    /// Debug kernel's stack.)
    fifos: std.ArrayList(FifoName) = .empty,
    /// Operations and commits that failed (each time the volume said so).
    errors: std.atomic.Value(u32) = .init(0),
    /// Commits made, for tests (under `change`).
    commits: u64 = 0,
    /// For tests: calls of `commitWhole` that a commit made by another
    /// did for (under `change`), and the calls waiting for `commit_lock`.
    shared: u64 = 0,
    waiting: std.atomic.Value(u32) = .init(0),
    /// The committer knows of the last change (reset when it commits);
    /// under `change`.
    noted: bool = false,
    /// Pages of its files written and not yet in the volume (each file's
    /// object counts into it: `pagecache_core.Object.group`), and pages
    /// that writes are copying in now: the room kept for them
    /// (`ROOM_PER_PAGE` blocks each, `keepRoom`).
    unwritten: std.atomic.Value(usize) = .init(0),
    /// The page cache's pages of its files' objects, for tests: those of
    /// a file removed go with its object (`pagecache_core.Object.pages_group`).
    file_pages: std.atomic.Value(usize) = .init(0),
    promised: std.atomic.Value(usize) = .init(0),
    /// The volume's room for writes (`myfs.Volume.room`), as the last
    /// change or commit left it: what `keepRoom` keeps room below.
    room_now: std.atomic.Value(u64) = .init(0),
    /// The committer knows of data written to its files since it last
    /// committed, and of much of it waiting (`noteData`).
    data_noted: std.atomic.Value(bool) = .init(false),
    much_noted: std.atomic.Value(bool) = .init(false),
    /// To be unmounted: the committer leaves it alone (its write-back
    /// holds the files, which would make the volume busy). Under
    /// `list_lock`.
    unmounting: bool = false,
    /// What a crash left on the orphan list is to be freed: asked for by
    /// the mount, done by the committer (`freeLeftOrphans`), which clears
    /// it under `wake_lock`.
    orphans_left: std.atomic.Value(bool) = .init(false),
    /// Commits writing back before they commit (`commitWhole`); changed
    /// under `change`, atomically, and looked at without it too.
    gate: u32 = 0,
    /// In the committer's list.
    next: ?*Volume = null,
};

/// A FIFO's or socket's name, and the number the kernel knows it by.
const FifoName = struct { ino: u64, id: u64 };

/// `v.fifos`' number of `ino`; `fifo_lock` held.
fn fifoId(v: *Volume, ino: u64) ?u64 {
    for (v.fifos.items) |n| if (n.ino == ino) return n.id;
    return null;
}

/// A file of a volume, as nodes hold it.
const File = struct {
    vol: *Volume,
    ino: u64,
    refs: std.atomic.Value(u32),
    /// Its last name went while it was open: on the orphan list. Set
    /// under `tree` exclusive, read under `tree` and its chain's lock.
    orphan: bool = false,
    /// Mappings' holds given up, waiting for the releaser (`holdMap`).
    later: blockfs.Later = .{},
    /// It is the hold of a page-cache object on its file (`objectFor`):
    /// that object. While the volume only keeps the object (nobody uses
    /// it), the file is not open for it (`isOpen`).
    object: ?*filemap.FileObject = null,
    /// An object's own: where the file's last page filled was on the
    /// volume (`objectRead`), taken by one filler at a time
    /// (`hint_busy`).
    hint: ?*myfs.volume.ExtentHint = null,
    hint_busy: std.atomic.Value(bool) = .init(false),
    /// The cache object this open file reads and writes through, held
    /// once for as long as the file is, from its first read or write
    /// (`objectThrough`): later calls find it here, with no lock of the
    /// volume's. Null before, and in an object's own `File`.
    through: ?*filemap.FileObject = null,
    /// The object's failed write-backs (`pagecache.errorCount`) and those
    /// for want of room (`FileObject.no_space`) when this open file last
    /// looked: an error after that is told once to it, at its `close`
    /// (`flush`), or at an `fsync` (Linux's `errseq`). Under `lock`.
    seen_errors: u64 = 0,
    seen_no_space: u64 = 0,
    lock: SpinLock = .{},
    prev: ?*File = null,
    next: ?*File = null,
};

// The inode cache

/// Inodes the volumes read or wrote (`myfs.icache`), kept for calls that
/// take no lock of a volume's (`fileMeta`, `meta`, `size`) and for those
/// that do, which then do not walk the tree. One cache for every mounted
/// volume, each with a number of its own in it (`Volume.icache_vol`), so
/// that volumes mounted together count against one size: a slot for every
/// 16 pages of the machine's memory (`myfs.icache.slotsFor`: 16384 with
/// 1 GiB) however many volumes there are, made at the first
/// mount and given back at the last unmount (`icacheJoin`, `icacheLeave`,
/// under `icache_lock`; nobody reads it then). A slot taken by another
/// inode loses nothing: the next `inodeOf` reads it from the tree.
///
/// What is kept is never older than the tree: myfs tells of every inode
/// it writes or removes as it does (`inodeChanged`, under `tree`
/// exclusive), and a reader that read one from the tree puts it in while
/// it still holds `tree` shared, so no change of its volume comes
/// between. Readers and changes that fill a slot at once take turns per
/// slot (a reader that finds the slot being written leaves it; a change
/// waits out the other writer, of its volume or another's).
var icache: myfs.icache.Icache = .{};
/// Volumes mounted, which use `icache`.
var icache_users: usize = 0;
var icache_lock: Mutex = .{};

/// Volume `v`, mounting, takes a number in the inode cache, which the
/// first volume makes. Without memory for it, nothing is kept until every
/// volume is unmounted and one is mounted again.
fn icacheJoin(v: *Volume) void {
    icache_lock.lock();
    defer icache_lock.unlock();
    if (icache_users == 0) {
        const next_vol = icache.next_vol;
        icache = myfs.icache.Icache.init(heap.allocator, myfs.icache.slotsFor(pmm.totalPages())) catch .{};
        icache.next_vol = next_vol;
    }
    icache_users += 1;
    v.icache_vol = icache.newVolume();
}

/// Volume `v`, unmounted, gives up its slots; the last volume gives the
/// cache back.
fn icacheLeave(v: *Volume) void {
    icache_lock.lock();
    defer icache_lock.unlock();
    icache.forget(v.icache_vol);
    icache_users -= 1;
    if (icache_users == 0) icache.deinit(heap.allocator);
}

/// For tests: the inode cache's slots, those the machine's memory gives
/// (`myfs.icache.slotsFor`), and those the volume mounted at `path`
/// holds (null: none is mounted there).
pub fn icacheOf(path: []const u8) ?struct { slots: usize, want: usize, held: usize } {
    list_lock.lock();
    defer list_lock.unlock();
    var it = volumes;
    while (it) |v| : (it = v.next) {
        if (std.mem.eql(u8, v.common.path, path)) return .{ .slots = icache.slots.len, .want = myfs.icache.slotsFor(pmm.totalPages()), .held = icache.countOf(v.icache_vol) };
    }
    return null;
}

/// `myfs.volume.InodeHook`: a change wrote inode `ino` (or removed it).
fn inodeChanged(ctx: *anyopaque, ino: u64, inode: ?*const myfs.Inode) void {
    const v: *Volume = @ptrCast(@alignCast(ctx));
    icache.put(v.icache_vol, ino, inode, true);
}

/// Inode `ino` into `out`, from the cache or the tree (and kept); `tree`
/// held, shared or exclusive.
fn inodeOf(v: *Volume, ino: u64, out: *myfs.Inode) myfs.Error!void {
    if (v.vol.isFailed()) return error.Failed;
    if (icache.get(v.icache_vol, ino, out)) return;
    try v.vol.statInto(ino, out);
    icache.put(v.icache_vol, ino, out, false);
}

/// `inodeOf` with no lock held: the cache's, else the tree's under `tree`
/// shared.
fn inodeAny(v: *Volume, ino: u64, out: *myfs.Inode) myfs.Error!void {
    if (v.vol.isFailed()) return error.Failed;
    if (icache.get(v.icache_vol, ino, out)) return;
    readBegin(v);
    defer readEnd(v);
    return inodeOf(v, ino, out);
}

// Taking the locks

/// A call that only reads the volume begins: `tree` shared.
fn readBegin(v: *Volume) void {
    v.tree.lockShared();
}

fn readEnd(v: *Volume) void {
    v.tree.unlockShared();
}

/// `readEnd` of a call that may have read many nodes of the tree in (a
/// lookup, a listing): if there are more in memory than are kept, old
/// ones are let go of now (`myfs.Volume.trim`), as a change would.
fn readDone(v: *Volume) void {
    v.tree.unlockShared();
    if (!v.vol.wantsTrim()) return;
    changeBegin(v);
    v.vol.trim();
    changeEnd(v);
}

/// A change begins: `change`, then `tree` exclusive.
fn changeBegin(v: *Volume) void {
    v.change.lock();
    v.tree.lock();
}

/// The change ends: the room it left is published (`keepRoom`).
fn changeEnd(v: *Volume) void {
    v.room_now.store(v.vol.room(), .release);
    v.tree.unlock();
    v.change.unlock();
}

/// The lock of chain `chain`'s group, of the files' or the objects'.
fn fileGroup(v: *Volume, ino: u64) *SpinLock {
    return &v.file_groups[@intCast(ino % FILE_CHAINS % GROUPS)].lock;
}

fn objectGroup(v: *Volume, ino: u64) *SpinLock {
    return &v.object_groups[@intCast(ino % OBJECT_CHAINS % GROUPS)].lock;
}

fn fileChain(v: *Volume, ino: u64) *?*File {
    return &v.files[@intCast(ino % FILE_CHAINS)];
}

// The volume's cache of paths, under `names_lock`.

const Known = union(enum) { unknown, nothing, ino: u64 };

fn namesGet(v: *Volume, path: []const u8) Known {
    const held = v.names_lock.acquire();
    defer v.names_lock.release(held);
    return switch (v.names.get(path)) {
        .unknown => .unknown,
        .nothing => .nothing,
        .value => |ino| .{ .ino = ino.* },
    };
}

fn namesPut(v: *Volume, path: []const u8, ino: ?u64) void {
    const held = v.names_lock.acquire();
    defer v.names_lock.release(held);
    if (ino) |i| v.names.put(path, &i) else v.names.put(path, null);
}

fn namesChanged(v: *Volume) void {
    const held = v.names_lock.acquire();
    defer v.names_lock.release(held);
    v.names.changed();
}

pub const MountError = blockfs.MountError;

/// Mount the myfs volume on the block device `device` at `path` (an
/// absolute, normalized path of a directory: the caller has checked),
/// read-only if `read_only`. `error.Unrecognized` for a device without
/// one, or with one this code does not open (the log says why).
pub fn mount(device: []const u8, path: []const u8, read_only: bool) MountError!void {
    return blockfs.mount(device, path, read_only, open, fsOf);
}

/// `mount` with the mount's `flags` (`mount`'s `MS_NOSUID`).
pub fn mountWith(device: []const u8, path: []const u8, read_only: bool, flags: vfs.MountFlags) MountError!void {
    return blockfs.mountWith(device, path, read_only, flags, open, fsOf);
}

/// The myfs volume on `dev` opened read-write and kept, in no place of the
/// VFS (`blockfs.attach`): its `vfs.Fs` in `out`, laid over the image as
/// the top layer of an overlay (`overlay.zig`): the system's writable
/// state.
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
        .common = .{ .dev = dev, .destroy = destroy, .uncache = uncacheAll, .kept = keptMounted },
        .cached = .{ .inner = dev, .obj = obj },
        .dev = undefined,
        .vol = undefined,
        .read_only = read_only,
    };
    v.dev = v.cached.device(read_only);
    v.vol = myfs.Volume.open(heap.allocator, &v.dev, .{ .read_only = read_only, .keep_orphans = true }) catch |e| {
        say(name, @errorName(e));
        if (e == error.Unsupported) sayRefusal(&v.dev, name);
        return switch (e) {
            error.Io => error.Io,
            error.OutOfMemory, error.NoSpace => error.OutOfMemory,
            error.ReadOnly => error.ReadOnly,
            else => error.Unrecognized,
        };
    };
    v.vol.keep_open = .{ .ctx = v, .is_open = isOpen };
    icacheJoin(v);
    v.vol.inode_hook = .{ .ctx = v, .changed = inodeChanged };
    v.vol.quiet_dev = v.cached.quietDevice();
    // Readers in parallel from here on (`docs/locking.md`, "The locks
    // of a myfs volume").
    v.vol.shareReaders();
    // Of the tree, as many nodes in memory as a five-hundredth of the
    // machine's pages (a node read and taken apart is two or three
    // pages; so about half a percent of memory), at least what a volume
    // keeps anywhere and at most 4096: a directory of ten thousand names
    // stays in memory where there is room for it.
    v.vol.tree.keepNodes(@min(pmm.totalPages() / 512, 4096));
    v.room_now.store(v.vol.room(), .release);
    v.names.init();
    opened(v, name);
    if (!read_only and anyOrphan(v)) orphansAtMount(v);
    return &v.common;
}

/// Whether `v`, just opened, has a file on its orphan list.
noinline fn anyOrphan(v: *Volume) bool {
    readBegin(v);
    defer readEnd(v);
    return (v.vol.nextOrphan(0) catch null) != null;
}

/// The files a crash left on `v`'s orphan list (open when their last
/// name went) freed and that committed, before the mount is over, as
/// `myfs.Volume.open` does by itself for the tools: by the committer, on
/// its own stack, with this thread waiting. Freeing a file drops its
/// blocks and merges the tree's nodes, reading those not in memory: too
/// deep under a mount, which is deep itself (the boot thread's, of the
/// system's state: over 13 KiB of a 16 KiB stack in a Debug build,
/// measured 2026-12-08). Without a committer, here.
noinline fn orphansAtMount(v: *Volume) void {
    {
        const held = wake_lock.acquire();
        defer wake_lock.release(held);
        if (committer_running) {
            v.orphans_left.store(true, .release);
            kicked = true;
            pending = true;
            _ = wake.wakeAll();
            while (v.orphans_left.load(.acquire)) round_wait.wait(&wake_lock);
            return;
        }
    }
    freeLeftOrphans(v);
}

/// The orphans of `v` that no file holds freed, one change each, and
/// that committed. One that cannot be freed is said and left (with the
/// volume failed, if it failed in the middle of a change, as any change
/// that does).
fn freeLeftOrphans(v: *Volume) void {
    var after: u64 = 0;
    var freed: usize = 0;
    while (freeNextOrphan(v, &after)) |did| freed += @intFromBool(did);
    if (freed == 0) return;
    log.info("{s}: {d} file(s) with no name, left open by a crash, freed", .{ v.common.dev.name, freed });
    _ = commitWhole(v, true) catch {};
}

/// For `freeLeftOrphans`: the first orphan of `v` above `after.*` (moved
/// to it) freed, unless a file holds it; whether it was, or null when
/// there is none left (or it could not be).
noinline fn freeNextOrphan(v: *Volume, after: *u64) ?bool {
    changeBegin(v);
    defer changeEnd(v);
    const ino = (v.vol.nextOrphan(after.*) catch return null) orelse return null;
    after.* = ino;
    if (isOpen(v, ino)) return false;
    setNow(v);
    v.vol.releaseOrphan(ino) catch |e| {
        log.warn("{s}: inode {d}, left with no name by a crash, not freed: {s}", .{ v.common.dev.name, ino, @errorName(e) });
        return null;
    };
    noteChange(v);
    return true;
}

/// Why `name` was not mounted. Not inlined, as `opened`: a log line's
/// arguments would be in `open`'s frame, under which the volume is read.
noinline fn say(name: []const u8, why: []const u8) void {
    log.warn("{s}: not mounted: {s}", .{ name, why });
}

/// What in the newest superblock on `dev` this kernel does not know,
/// when that refused the volume (`myfs.Volume.newestSuperblockInto`): a
/// newer MyOS wrote it.
noinline fn sayRefusal(dev: *const blk.Device, name: []const u8) void {
    const buf = heap.allocator.create([myfs.format.BLOCK]u8) catch return;
    defer heap.allocator.destroy(buf);
    const r = myfs.Volume.refusal(dev, buf) orelse return;
    var text: [160]u8 = undefined;
    log.warn("{s}: {s}: of a newer MyOS", .{ name, r.describe(&text) });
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
    if (thread.spawn(committer, null)) |_| {
        const held = wake_lock.acquire();
        defer wake_lock.release(held);
        committer_running = true;
    } else |_| log.warn("no committer thread: volumes are committed only by fsync, sync and unmounting", .{});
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
    v.commit_lock.lock();
    v.change.lock();
    // (No object is left: each holds a file, and the volume was not busy.)
    std.debug.assert(v.object_count.load(.acquire) == 0);
    v.names.deinit();
    if (!v.read_only) commitLocked(v, false) catch log.warn("{s}: the last commit failed: what was not committed before is lost", .{v.common.dev.name});
    v.vol.close();
    v.change.unlock();
    v.commit_lock.unlock();
    icacheLeave(v);
    v.fifos.deinit(heap.allocator);
    pagecache.closeDevice(v.cached.obj);
    heap.allocator.destroy(v);
}

fn fsOf(m: *blockfs.Mounted) vfs.Fs {
    const v: *Volume = @fieldParentPtr("common", m);
    var fs: vfs.Fs = .{
        .ctx = m,
        .kind = "myfs",
        .lookup = lookup,
        .is_dir = isDir,
        .next = next,
        .readlink = readLink,
        .fifo_at = fifoAt,
        .mode_of = modeOf,
        .owner_of = ownerOf,
        .meta_of = metaOf,
        .meta_at = metaAt,
        .busy = blockfs.busy,
        .statfs = statfs,
        .what = what,
        // An inode's number is never given again, and a rename keeps it.
        .dirs_last = true,
        // `what`'s handle is the inode's number, as a node's `ino` is.
        .ino_handles = true,
        .node_of = nodeOf,
        .file_meta = fileMeta,
        .link_of = linkOf,
        .root = myfs.format.ROOT_INO,
        .list = list,
        .what_in = whatInDir,
    };
    if (!v.read_only) {
        fs.create = create;
        fs.create_as = createAs;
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
        fs.whiteout = whiteoutAt;
        fs.rename_whiteout = renameWhiteout;
        fs.rmdir_whiteout = rmdirWhiteout;
        fs.mkdir_opaque = mkdirOpaque;
        fs.create_unnamed = createUnnamed;
        fs.link_unnamed = linkUnnamed;
        fs.mkdir_as = mkdirAs;
        fs.symlink_as = symlinkAs;
        fs.set_times = setTimesAt;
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
    while (it) |v| : (it = v.next) if (std.mem.eql(u8, v.common.path, path)) return v.errors.load(.acquire);
    return null;
}

/// For tests: what was written through `node` (a file of a myfs volume)
/// written into the volume now, not committed: blocks placed where they
/// would be had the file been written back at once (a file in pieces).
pub fn writeBackNode(node: *const vfs.Node) void {
    const fo = @atomicLoad(?*filemap.FileObject, &fileOf(node).through, .acquire) orelse return;
    filemap.writeBack(fo) catch {};
}

/// What `objectPagesOf` tells.
pub const ObjectPages = struct {
    /// The pages the cache holds of it now (`pagecache.pagesOf`).
    pages: usize,
    /// Its pages asked of the volume, ever (`pagecache.askedOf`).
    asked: u64,
};

/// For tests: the pages of the page-cache object of the file `node` (a
/// file of a myfs volume), or null if the file has none now. What a test
/// that reads a file counts, rather than the cache's counts of every
/// object.
pub fn objectPagesOf(node: *const vfs.Node) ?ObjectPages {
    const f = fileOf(node);
    const fo = blk: {
        f.vol.tree.lockShared();
        defer f.vol.tree.unlockShared();
        break :blk objectOf(f.vol, f.ino) orelse return null;
    };
    defer filemap.put(fo);
    return .{ .pages = pagecache.pagesOf(&fo.obj), .asked = pagecache.askedOf(&fo.obj) };
}

/// For tests: how many page-cache objects of its files the volume
/// mounted at `path` has (null: none is mounted there). Each is let go
/// of, its pages with it, when its file is removed and nobody holds it.
pub fn objectCountOf(path: []const u8) ?usize {
    list_lock.lock();
    defer list_lock.unlock();
    var it = volumes;
    while (it) |v| : (it = v.next) if (std.mem.eql(u8, v.common.path, path)) return v.object_count.load(.acquire);
    return null;
}

/// For tests: how many pages of its files' objects the page cache holds
/// for the volume mounted at `path` (null: none is mounted there),
/// counting pages left behind by an object that has gone.
pub fn filePagesOf(path: []const u8) ?usize {
    list_lock.lock();
    defer list_lock.unlock();
    var it = volumes;
    while (it) |v| : (it = v.next) if (std.mem.eql(u8, v.common.path, path)) return v.file_pages.load(.acquire);
    return null;
}

/// For tests: the page-cache object of the device the volume of `node`
/// is on (its tree, maps and the blocks read through it), for as long as
/// the volume is mounted.
pub fn deviceObjectOfNode(node: *const vfs.Node) *pagecache.Object {
    return fileOf(node).vol.cached.obj;
}

/// The generation of the volume's newest commit and how many commits this
/// mount made, of the volume mounted at `path`, and how many calls shared
/// another's commit and wait for one now (`commitWhole`): for tests.
pub fn commitsOf(path: []const u8) ?struct { generation: u64, commits: u64, shared: u64, waiting: u32 } {
    list_lock.lock();
    defer list_lock.unlock();
    var it = volumes;
    while (it) |v| : (it = v.next) {
        if (!std.mem.eql(u8, v.common.path, path)) continue;
        v.change.lock();
        defer v.change.unlock();
        return .{ .generation = v.vol.generation(), .commits = v.commits, .shared = v.shared, .waiting = v.waiting.load(.monotonic) };
    }
    return null;
}

/// For tests: the volume mounted at `path` lets go of every node of its
/// tree it can (`myfs.Volume.trim` with no node kept), so that the next
/// readers read the tree in from the cache's pages, at once.
pub fn dropTreeOf(path: []const u8) bool {
    list_lock.lock();
    defer list_lock.unlock();
    var it = volumes;
    while (it) |v| : (it = v.next) {
        if (!std.mem.eql(u8, v.common.path, path)) continue;
        changeBegin(v);
        defer changeEnd(v);
        v.vol.tree.dropClean();
        return true;
    }
    return false;
}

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

/// For tests that count commits: `commit_ticks` set as
/// `setCommitTicks`, and a round of the committer run and waited for, so
/// that no commit of a wait that began with the time there was before
/// comes after this returns: the committer commits again only
/// `commit_ticks` after the next change.
pub fn quietCommitter(ticks: u64) void {
    setCommitTicks(ticks);
    awaitRound();
}

/// Blocks waiting for a commit (dirty tree nodes and data written) that
/// make the committer commit at once: 8 MiB, so that a writer does not
/// build a transaction the volume or memory has no room for.
pub var much_blocks: u64 = 2048;

/// `myfs.Volume.resolve`, for the calls that only look: a path looked up
/// since the volume last changed is not walked again (`blockfs.Names`;
/// the VFS asked by whole paths, up to four times a system call, before it
/// had its cache of names, and each walked every directory on the way: a `stat` of a name in a directory
/// of 10 000 took 70 times Linux's time, measured 2026-11-30; 10 times
/// with this cache, measured 2026-12-01). What is
/// kept is the inode's number; the inode itself is read as ever. Null
/// for a path that names nothing, or that could not be looked up. `tree`
/// held (shared or exclusive: what is put in is what the tree says while
/// it is held, so no change comes between).
noinline fn resolveCached(v: *Volume, path: []const u8) ?u64 {
    switch (namesGet(v, path)) {
        .ino => |ino| return ino,
        .nothing => return null,
        .unknown => {},
    }
    const ino = v.vol.resolve(path) catch |e| {
        // (Only what the volume says is not there: a failure is told
        // every time.)
        if (e == error.NotFound or e == error.NotDirectory) namesPut(v, path, null);
        return null;
    };
    namesPut(v, path, ino);
    return ino;
}

/// Tell the committer that `v` (in a change) has changed.
fn noteChange(v: *Volume) void {
    // Whatever changed, no path looked up before is known any more.
    namesChanged(v);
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
            in_round = true;
        }
        orphansAll();
        commitAll();
        const held = wake_lock.acquire();
        defer wake_lock.release(held);
        in_round = false;
        rounds_done += 1;
        _ = round_wait.wakeAll();
    }
}

/// The committer's rounds ended, whether one is under way, and who waits
/// for one (`awaitRound`); under `wake_lock`.
var rounds_done: u64 = 0;
var in_round = false;
var round_wait: WaitQueue = .{};
var committer_running = false;

/// Have the committer write back and commit every volume now, and wait
/// until a round of it that began after this asked is over: for a writer
/// that found no room (`keepRoom`), whose own stack is too deep in `write`
/// for the write-back of every file. Without a committer thread, done
/// here.
fn awaitRound() void {
    {
        const held = wake_lock.acquire();
        defer wake_lock.release(held);
        if (committer_running) {
            const target = rounds_done + 1 + @intFromBool(in_round);
            kicked = true;
            pending = true;
            _ = wake.wakeAll();
            while (rounds_done < target) round_wait.wait(&wake_lock);
            return;
        }
    }
    commitAll();
}

/// Tell the committer that data was written to a file of `v` (not locked):
/// it is in the file's pages only, and the next commit writes it into the
/// volume first (`writeBackObjects`). At once when much is waiting.
fn noteData(v: *Volume) void {
    const much = v.unwritten.load(.acquire) >= much_blocks;
    const first = !v.data_noted.swap(true, .acq_rel);
    const kick = much and !v.much_noted.swap(true, .acq_rel);
    if (!first and !kick) return;
    const held = wake_lock.acquire();
    defer wake_lock.release(held);
    if (kick) kicked = true;
    if (!pending or kick) {
        pending = true;
        _ = wake.wakeAll();
    }
}

/// The committer's part of a mount: the orphans a crash left on a volume
/// just mounted freed (`orphansAtMount`, which waits for the round).
fn orphansAll() void {
    list_lock.lock();
    defer list_lock.unlock();
    var it = volumes;
    while (it) |v| : (it = v.next) {
        if (!v.orphans_left.load(.acquire)) continue;
        freeLeftOrphans(v);
        const held = wake_lock.acquire();
        defer wake_lock.release(held);
        v.orphans_left.store(false, .release);
    }
}

fn commitAll() void {
    list_lock.lock();
    defer list_lock.unlock();
    var it = volumes;
    while (it) |v| : (it = v.next) {
        if (v.read_only or v.unmounting) continue;
        v.data_noted.store(false, .release);
        v.much_noted.store(false, .release);
        if (v.vol.isFailed()) continue;
        _ = commitWhole(v, true) catch {};
    }
}

/// Commit `v` (not locked) with everything written to its files before
/// this began: the files' pages written into the volume first
/// (`writeBackObjects`), then the commit. A `rename` of a file with pages
/// not yet in the volume waits while such a commit writes back
/// (`Volume.gate`, `renameGate`): it is then in the next commit, whose
/// write-back has the data written before it, never in this one without
/// it. Returns whether every page could be written back (`only_changed`:
/// no commit if nothing changed, as the committer's).
fn commitWhole(v: *Volume, only_changed: bool) vfs.Error!bool {
    {
        v.change.lock();
        defer v.change.unlock();
        _ = @atomicRmw(u32, &v.gate, .Add, 1, .acq_rel);
    }
    const written = writeBackObjects(v);
    // Everything done before this call is in the commit of this
    // generation or an earlier one, its pages written into the volume.
    const wanted = blk: {
        v.change.lock();
        defer v.change.unlock();
        break :blk v.vol.nextGeneration();
    };
    _ = v.waiting.fetchAdd(1, .monotonic);
    v.commit_lock.lock();
    _ = v.waiting.fetchSub(1, .monotonic);
    defer v.commit_lock.unlock();
    v.change.lock();
    defer v.change.unlock();
    const left = @atomicRmw(u32, &v.gate, .Sub, 1, .acq_rel) - 1;
    if (left == 0) {
        const held = wake_lock.acquire();
        defer wake_lock.release(held);
        _ = gate_wait.wakeAll();
    }
    // That commit began after this call's changes and is on the medium
    // now (made by another caller while this one waited for
    // `commit_lock`): it is this call's commit too. Several `fsync`s
    // share one commit so, as a journal's group commit does; what was
    // changed since is left to the next.
    if (v.vol.generation() >= wanted and !v.vol.isFailed()) {
        v.shared += 1;
        return written;
    }
    v.noted = false;
    if (!only_changed or (v.vol.isChanged() and !v.vol.isFailed())) try commitLocked(v, true);
    return written;
}

/// `rename` waits here (in a change, and so on return) while a commit
/// writes back (`commitWhole`), if the file it renames has pages written
/// and not yet in the volume.
fn renameGate(v: *Volume, old: *const vfs.Name) void {
    while (@atomicLoad(u32, &v.gate, .acquire) != 0) {
        const e = (v.vol.lookup(old.dir, old.name) catch return) orelse return;
        if (unwrittenOf(v, e.ino) == 0) return;
        gateWait(v);
    }
}

/// `renameGate` for the file `ino`, which has no name yet
/// (`linkUnnamed`): the commit that has its name has its data.
fn linkGate(v: *Volume, ino: u64) void {
    while (@atomicLoad(u32, &v.gate, .acquire) != 0) {
        if (unwrittenOf(v, ino) == 0) return;
        gateWait(v);
    }
}

/// Out of the change until the commits writing back now are through
/// their write-back, and in again.
fn gateWait(v: *Volume) void {
    changeEnd(v);
    {
        const held = wake_lock.acquire();
        defer wake_lock.release(held);
        // (`gate` is the volume's, looked at without its lock here:
        // a wake after the look is not missed, it comes under
        // `wake_lock`.)
        if (@atomicLoad(u32, &v.gate, .acquire) != 0) gate_wait.wait(&wake_lock);
    }
    changeBegin(v);
}

/// Renames waiting for a commit's write-back (`renameGate`).
var gate_wait: WaitQueue = .{};

/// Commit `v` (`commit_lock` and `change` held, and held again on
/// return); `error.Io` if that failed or anything failed before (the
/// error sticks). Readers go on meanwhile: the commit holds `tree`
/// shared while it writes the tree and the map, and nothing of the
/// volume's while it waits for the device. With `let_in`, so do changes:
/// `change` is let go of from the tree written to the superblock on the
/// medium (`myfs.Volume.commitBegin`), and a change made then is the
/// next commit's (`docs/locking.md`, "The locks of a myfs volume").
///
/// A commit that set an incompatible feature for the first time is
/// followed by a second before this returns (`myfs.Volume.isBehind`).
fn commitLocked(v: *Volume, let_in: bool) vfs.Error!void {
    if (v.read_only) return if (v.vol.isFailed()) error.Io else {};
    while (true) {
        {
            readBegin(v);
            defer readEnd(v);
            if (!(v.vol.commitBegin(let_in) catch |e| return failedImpl(v, e))) return;
        }
        const let_go = v.vol.lettingIn();
        if (let_go) {
            v.room_now.store(v.vol.room(), .release);
            v.change.unlock();
            if (flight_hook) |hook| {
                flight_hook = null;
                hook();
            }
        }
        const flushed = v.vol.commitFlush();
        if (let_go) v.change.lock();
        v.vol.commitEnd();
        v.commits += 1;
        v.room_now.store(v.vol.room(), .release);
        flushed catch |e| return failedImpl(v, e);
        if (!v.vol.isBehind()) return;
    }
}

/// For tests: called once, by the next commit that lets changes in,
/// between its two halves, with no lock of the volume's held (a change
/// made in it is the next commit's).
pub var flight_hook: ?*const fn () void = null;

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
    if (v.errors.fetchAdd(1, .acq_rel) == 0) log.err("{s}: {s}: the volume refuses everything now, until it is mounted again", .{ v.common.dev.name, @errorName(e) });
    return error.Io;
}

// A name is given as its directory's inode number and the name there
// (`vfs.Name`): no path is walked for a change. Inode numbers are given
// out in order and never again (`myfs.Volume.next_ino` only goes up, and
// is kept by each commit), so a number names the same inode for as long
// as the volume is mounted, or nothing; a directory that has gone since
// the caller found it is `error.NotFound`, as Linux says of a name in a
// directory removed. What the caller found the name to be (`Name.was`)
// is looked at in the change itself, where no other change is.

/// The entry `at.name` of directory `at.dir` (in a change), which is
/// what the caller found there, if it found something (`at.was`):
/// `error.Stale` if it is another's or nobody's now. With nothing
/// expected, `error.NotFound` for no entry.
fn entryOf(v: *Volume, at: *const vfs.Name) vfs.ChangeError!myfs.volume.Entry {
    const e = v.vol.lookup(at.dir, at.name) catch |err| return toVfs(v, err);
    if (e) |found| if (at.was == 0 or found.ino == at.was) return found;
    return if (at.was != 0) error.Stale else error.NotFound;
}

/// `entryOf`, only if the caller expects something at the name.
fn stillNamed(v: *Volume, at: *const vfs.Name) vfs.ChangeError!void {
    if (at.was != 0) _ = try entryOf(v, at);
}

/// What a change that puts something at `at` takes the place of (in a
/// change), null for nothing: `error.Stale` if the caller found something
/// there (`at.was`) and it is not that.
fn replacedBy(v: *Volume, at: *const vfs.Name) vfs.ChangeError!?myfs.volume.Entry {
    const e = v.vol.lookup(at.dir, at.name) catch |err| return toVfs(v, err);
    if (at.was != 0 and (e == null or e.?.ino != at.was)) return error.Stale;
    return e;
}

/// The inode `at` names (in a change), for a change of what it is: the
/// one the caller found (`at.was`; the volume's own directory is given
/// so), else the name's now.
fn inodeNamed(v: *Volume, at: *const vfs.Name) vfs.ChangeError!u64 {
    if (at.was != 0) return at.was;
    return (try entryOf(v, at)).ino;
}

/// The inode `path` names into `out` (its number returned), or null;
/// `tree` held. By pointer: an inode is large for a frame under a system
/// call.
fn inodeAt(v: *Volume, path: []const u8, out: *myfs.Inode) ?u64 {
    const ino = resolveCached(v, path) orelse return null;
    inodeOf(v, ino, out) catch return null;
    return ino;
}

/// Whether a node holds inode `ino` (`myfs.volume.KeepOpen`); `tree`
/// exclusive (no `File` comes or goes meanwhile).
fn isOpen(ctx: *anyopaque, ino: u64) bool {
    const v: *Volume = @ptrCast(@alignCast(ctx));
    const g = fileGroup(v, ino);
    const held = g.acquire();
    defer g.release(held);
    var it = fileChain(v, ino).*;
    while (it) |f| : (it = f.next) {
        if (f.ino != ino) continue;
        // An object's hold on its file is an open of it only for a
        // mapping: the file's last name and last descriptor gone, its
        // blocks are freed at once, and the object is of no file from
        // then on (`unchainObjects`).
        if (f.object) |fo| if (!keepsFile(fo)) continue;
        return true;
    }
    return false;
}

/// Whether the object `fo` keeps its file open by the hold it has on it
/// (`tree` exclusive): only while a mapping uses it, which has no open
/// file of its own to keep the inode by.
///
/// An object that was never mapped keeps nothing. A descriptor that
/// reads and writes through it has its own `File`, which `isOpen` sees.
/// The other holds are of nobody the file is open for: the volume's own
/// (`cached`: pages kept), a commit's while it writes the pages back, and
/// the last hold on its way through the releaser. The last two write
/// only, and what they write to a file that is gone goes nowhere
/// (`FileObject.gone`, set in the change that frees the inode).
///
/// One that was mapped keeps the file while anybody uses it
/// (`filemap.users`: the regions of the mappings and the calls in it,
/// such as a page fault filling a page, which read the file by the
/// object's inode), the volume's hold aside. The hold the releaser has
/// yet to give up is nobody's and not counted: the count and that mark
/// are one word, read once, so a region that goes just now (on another
/// CPU, under its address-space lock) is seen either still holding or
/// gone, never as a user that is in truth the releaser's. `cached`
/// changes under `tree` only.
fn keepsFile(fo: *const filemap.FileObject) bool {
    if (!@atomicLoad(bool, &fo.mapped, .acquire)) return false;
    return filemap.users(fo) > @intFromBool(@atomicLoad(bool, &fo.cached, .acquire));
}

/// The objects of inode `ino` (in a change) are of no file any more (the
/// inode is freed, and its number may be another file's next): out of
/// their chain, and no longer kept.
fn unchainObjects(v: *Volume, ino: u64) void {
    while (unchainOne(v, ino)) |fo| {
        // Its pages written and not yet written back will take no room
        // of the volume's: counted out now, not when the releaser has
        // let the object go, or the room they stood for would be missing
        // (to `statfs`, and to a write that needs it) for as long as
        // that takes. The page cache's lock ranks before the chains', so
        // it is taken here, on a hold of the object.
        pagecache.ungroup(&fo.obj);
        filemap.put(fo);
    }
}

/// `unchainObjects` for one object of `ino`, held for the caller; null
/// when there is none left.
fn unchainOne(v: *Volume, ino: u64) ?*filemap.FileObject {
    const g = objectGroup(v, ino);
    const held = g.acquire();
    defer g.release(held);
    var at = chainOf(v, ino);
    while (at.*) |fo| {
        if (fo.key != ino) {
            at = &fo.next;
            continue;
        }
        at.* = fo.next;
        _ = v.object_count.fetchSub(1, .acq_rel);
        // Pages written to it and not yet written back go nowhere now
        // (`objectWrite`): never into the freed inode.
        fo.gone = true;
        filemap.get(fo);
        uncache(fo);
        return fo;
    }
    return null;
}

/// The files of `ino` are orphans now if its last name went (in a change).
/// (0: a whiteout went, which was no file.)
fn markOrphan(v: *Volume, ino: u64) void {
    if (ino == 0) return;
    const orphan = v.vol.isOrphan(ino) catch false;
    var i: myfs.Inode = undefined;
    const gone = orphan or if (v.vol.statInto(ino, &i)) |_| false else |_| true;
    if (gone) {
        v.fifo_lock.lock();
        defer v.fifo_lock.unlock();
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
    {
        const g = fileGroup(v, ino);
        const held = g.acquire();
        defer g.release(held);
        var it = fileChain(v, ino).*;
        while (it) |f| : (it = f.next) {
            if (f.ino == ino) f.orphan = true;
        }
    }
    unkeep(v, ino);
}

/// The pages of the orphan `ino` are kept no longer (`tree` exclusive):
/// whoever holds its object last hands it to the releaser, and the
/// object's own hold on the file goes there (`release`), which frees the
/// orphan if its last descriptor could not (a mapping outlived it).
fn unkeep(v: *Volume, ino: u64) void {
    const g = objectGroup(v, ino);
    const held = g.acquire();
    defer g.release(held);
    var kept = chainOf(v, ino).*;
    while (kept) |fo| : (kept = fo.next) {
        if (fo.key == ino) uncache(fo);
    }
}

/// A node for inode `ino` (a file of `size` bytes), held once; `tree`
/// held (shared or exclusive: a change asking `isOpen` sees it, or it
/// comes after).
fn nodeFor(v: *Volume, ino: u64, bytes: u64) ?vfs.Node {
    const f = heap.allocator.create(File) catch return null;
    f.* = .{ .vol = v, .ino = ino, .refs = .init(1) };
    {
        const g = fileGroup(v, ino);
        const held = g.acquire();
        defer g.release(held);
        const head = fileChain(v, ino);
        f.next = head.*;
        if (head.*) |first| first.prev = f;
        head.* = f;
    }
    _ = v.common.open.fetchAdd(1, .monotonic);
    return .{ .size = bytes, .ctx = @intFromPtr(f), .ops = if (v.read_only) &ro_ops else &ops, .ino = ino };
}

/// `f` out of its chain.
fn unlist(v: *Volume, f: *File) void {
    if (f.prev) |p| p.next = f.next else fileChain(v, f.ino).* = f.next;
    if (f.next) |n| n.prev = f.prev;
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

// The filesystem's functions (`vfs.Fs`): those that look take `tree`
// shared, those that change take a change

fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
    const v = volumeOf(ctx);
    readBegin(v);
    defer readDone(v);
    const ino = resolveCached(v, path) orelse return null;
    return fileNodeOf(v, ino);
}

/// The node of the file `ino` (`tree` held), or null if it is not one.
noinline fn fileNodeOf(v: *Volume, ino: u64) ?vfs.Node {
    var i: myfs.Inode = undefined;
    inodeOf(v, ino, &i) catch return null;
    if (i.fileType() != .file) return null;
    const bytes = if (pendingOf(v, ino)) |p| p.size else i.size;
    return nodeFor(v, ino, bytes);
}

/// What the object of inode `ino` knows of the file before the volume
/// does: its size, the time of its last write (0: none), its pages not
/// yet in the volume. Null without an object. Under its chain's lock
/// only: an object let go of after this was written back into the
/// volume (and so into the inode cache) first.
const Pending = struct { size: u64, mtime: i64, unwritten: usize };

fn pendingOf(v: *Volume, ino: u64) ?Pending {
    // A chain with no object in it (most are: a volume keeps at most
    // `OBJECTS_KEPT`), read without its lock: no object of the inode is
    // there at that moment, so what the volume has of it is everything
    // (an object goes only once written back), and a `stat` asks no lock
    // of the objects' and writes no line another CPU's `stat` writes.
    if (@atomicLoad(?*filemap.FileObject, chainOf(v, ino), .acquire) == null) return null;
    const g = objectGroup(v, ino);
    const held = g.acquire();
    defer g.release(held);
    var it = chainOf(v, ino).*;
    while (it) |fo| : (it = fo.next) {
        if (fo.key == ino) return .{ .size = fo.size.load(.acquire), .mtime = fo.mtime.load(.acquire), .unwritten = fo.obj.unwritten.load(.acquire) };
    }
    return null;
}

fn unwrittenOf(v: *Volume, ino: u64) usize {
    return if (pendingOf(v, ino)) |p| p.unwritten else 0;
}

/// `out` (the inode's) with what the object knows that the volume does
/// not yet: a write not yet written back changed the file's times.
fn withPending(out: *vfs.Meta, p: ?Pending) void {
    const o = p orelse return;
    if (o.mtime == 0) return;
    out.mtime = @max(out.mtime, o.mtime);
    out.ctime = @max(out.ctime, o.mtime);
}

/// `vfs.Fs.what`: what `path` names, its inode number as the handle.
fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
    const v = volumeOf(ctx);
    readBegin(v);
    defer readDone(v);
    out.* = .{};
    const ino = switch (namesGet(v, path)) {
        .ino => |known| known,
        .nothing => {
            out.kind = .none;
            return;
        },
        .unknown => v.vol.resolve(path) catch |e| {
            // (Only what the volume says is not there: a failure is told
            // every time.)
            if (e == error.NotFound or e == error.NotDirectory) {
                namesPut(v, path, null);
                out.kind = .none;
            }
            return;
        },
    };
    namesPut(v, path, ino);
    whatOf(v, ino, out, target);
}

/// `vfs.Fs.what_in`: `what` of `name` in the directory inode `dir`, one
/// entry looked up, not the path walked from the root (nor kept by its
/// path: the VFS's cache of names keeps it).
fn whatInDir(ctx: *anyopaque, dir: u64, name: []const u8, out: *vfs.What, target: []u8) void {
    const v = volumeOf(ctx);
    readBegin(v);
    defer readDone(v);
    out.* = .{};
    const e = v.vol.lookup(dir, name) catch |err| {
        // (Only what the volume says is not there, as `what`.)
        if (err == error.NotFound or err == error.NotDirectory) out.kind = .none;
        return;
    } orelse {
        out.kind = .none;
        return;
    };
    // A whiteout as `resolve` gives it: inode 0.
    whatOf(v, if (e.whiteout) 0 else e.ino, out, target);
}

/// The rest of `what` once the path is resolved, in a frame of its own
/// (the inode is not on the stack while the lookup goes deep).
noinline fn whatOf(v: *Volume, ino: u64, out: *vfs.What, target: []u8) void {
    if (ino == 0) {
        // A whiteout: a character device 0/0 to a program (a device, which
        // the VFS has no node for), and said so to an overlay.
        out.kind = .other;
        out.whiteout = true;
        return;
    }
    // (What the inode says taken by `whatOfInode`, which has returned
    // when a link's target is read: this frame is under the tree read
    // cold, for the inode and for the target.)
    var i: myfs.Inode = undefined;
    inodeOf(v, ino, &i) catch return;
    if (!whatOfInode(v, ino, &i, out)) return;
    out.target_len = v.vol.readlink(ino, target) catch return;
    out.kind = .symlink;
}

/// For `whatOf`: what the inode `i` (number `ino`) is, into `out`. True
/// for a link, whose target the caller reads (its kind is said after).
fn whatOfInode(v: *Volume, ino: u64, i: *const myfs.Inode, out: *vfs.What) bool {
    out.handle = ino;
    switch (i.fileType()) {
        .file => out.kind = .file,
        .directory => {
            out.kind = .directory;
            out.opaque_dir = i.isOpaque();
        },
        .symlink => return true,
        .fifo, .socket => {
            out.fifo = fifoOf(v, ino) orelse return false;
            out.kind = .fifo;
        },
        .char_device, .block_device => {
            out.fifo = nodeWord(i);
            out.kind = .fifo;
        },
    }
    return false;
}

/// `vfs.Fs.node_of`: the node of the file inode `ino`, without a walk.
fn nodeOf(ctx: *anyopaque, ino: u64, _: *const vfs.Name) ?vfs.Node {
    const v = volumeOf(ctx);
    readBegin(v);
    defer readEnd(v);
    return fileNodeOf(v, ino);
}

/// `vfs.Fs.file_meta`: what `stat` says of the file inode `ino`, with no
/// node made: from its object (looked at first: see `pendingOf`) and
/// the inode cache, taking no lock of the volume's but a chain's; the
/// tree is asked (under `tree` shared) only for an inode not kept.
fn fileMeta(ctx: *anyopaque, ino: u64, out: *vfs.FileMeta) bool {
    const v = volumeOf(ctx);
    const p = pendingOf(v, ino);
    var i: myfs.Inode = undefined;
    inodeAny(v, ino, &i) catch return false;
    if (i.fileType() != .file) return false;
    out.size = if (p) |o| o.size else i.size;
    out.meta = metaFor(ino, &i);
    withPending(&out.meta, p);
    return true;
}

fn isDir(ctx: *anyopaque, path: []const u8) bool {
    const v = volumeOf(ctx);
    readBegin(v);
    defer readDone(v);
    var i: myfs.Inode = undefined;
    _ = inodeAt(v, path, &i) orelse return false;
    return i.fileType() == .directory;
}

/// `vfs.Fs.next`: the cookie is myfs's (an entry's position, plus one:
/// stable while others come and go). Device nodes are special files, as
/// FIFOs are; whiteouts are passed over.
fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    if (name_buf.len < myfs.format.NAME_MAX) return null;
    const v = volumeOf(ctx);
    readBegin(v);
    defer readDone(v);
    const ino = resolveCached(v, dir) orelse return null;
    while (true) {
        const e = (v.vol.readDir(ino, cookie, name_buf[0..myfs.format.NAME_MAX]) catch return null) orelse return null;
        const kind: @FieldType(vfs.DirEntry, "kind") = switch (e.type) {
            .file => .file,
            .directory => .directory,
            .symlink => .symlink,
            .fifo, .socket => .fifo,
            // A device node as a special file (its word says which); a
            // whiteout is not listed.
            .char_device, .block_device => if (e.whiteout) continue else .fifo,
        };
        return .{ .name = e.name, .kind = kind, .ino = e.ino };
    }
}

/// `vfs.Fs.list`: what `next` gives, a stage at a time (`vfs.listGathered`):
/// the directory found once a stage and its entries read in one pass
/// over the tree's leaves (`readDirEach`), under `tree` shared, then
/// handed over with nothing of the volume's held.
fn list(ctx: *anyopaque, dir: []const u8, cookie: *u64, to: *vfs.List) void {
    vfs.listGathered(ctx, gather, next, dir, cookie, to);
}

/// What `readDirEach` hands the entries of a listing to: `next`'s entry
/// kept in the stage (whiteouts passed over).
const Stage = struct {
    g: *vfs.Gathered,
    /// The stage had no room for an entry.
    full: bool = false,

    pub fn entry(s: *Stage, e: *const myfs.volume.DirEntry) bool {
        const kind: @FieldType(vfs.DirEntry, "kind") = switch (e.type) {
            .file => .file,
            .directory => .directory,
            .symlink => .symlink,
            .fifo, .socket => .fifo,
            .char_device, .block_device => if (e.whiteout) return true else .fifo,
        };
        if (s.g.add(&.{ .name = e.name, .kind = kind, .ino = e.ino }, e.after)) return true;
        s.full = true;
        return false;
    }
};

/// `vfs.listGathered`'s `gather` (`list`).
fn gather(ctx: *anyopaque, dir: []const u8, at: *u64, g: *vfs.Gathered, _: []u8) vfs.Gather {
    const v = volumeOf(ctx);
    readBegin(v);
    defer readDone(v);
    const ino = resolveCached(v, dir) orelse return .failed;
    var s: Stage = .{ .g = g };
    v.vol.readDirEach(ino, at, &s) catch return .failed;
    return if (s.full) .more else .end;
}

fn readLink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
    const v = volumeOf(ctx);
    readBegin(v);
    defer readDone(v);
    const ino = resolveCached(v, path) orelse return null;
    return linkTargetOf(v, ino, buf);
}

/// `readLink` once the path is resolved: the target of `ino`, if it is a
/// link. (Its inode is not in `readLink`'s frame, which is under the
/// walk of the path: every part of every path looked at on the volume
/// comes through here, `vfs.followLinks`.)
noinline fn linkTargetOf(v: *Volume, ino: u64, buf: []u8) ?usize {
    var i: myfs.Inode = undefined;
    inodeOf(v, ino, &i) catch return null;
    if (i.fileType() != .symlink) return null;
    return v.vol.readlink(ino, buf) catch null;
}

/// `vfs.Fs.link_of`: the target of the link inode `ino`, without a walk.
fn linkOf(ctx: *anyopaque, ino: u64, buf: []u8) ?usize {
    const v = volumeOf(ctx);
    readBegin(v);
    defer readEnd(v);
    return linkTargetOf(v, ino, buf);
}

fn create(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!vfs.Node {
    return createWith(volumeOf(ctx), at, .{});
}

/// `create` with the mode and owner the file is to have: one change, not
/// the three of making it and setting them after (`vfs.createAs`).
fn createAs(ctx: *anyopaque, at: *const vfs.Name, as: *const vfs.Made) vfs.ChangeError!vfs.Node {
    return createWith(volumeOf(ctx), at, .{ .mode = as.mode, .uid = as.uid, .gid = as.gid });
}

fn createWith(v: *Volume, at: *const vfs.Name, new: myfs.Volume.New) vfs.ChangeError!vfs.Node {
    changeBegin(v);
    defer changeEnd(v);
    setNow(v);
    const ino = v.vol.create(at.dir, at.name, new) catch |e| return toVfs(v, e);
    noteChange(v);
    return nodeFor(v, ino, 0) orelse error.NoSpace;
}

fn mkdir(ctx: *anyopaque, at: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    setNow(v);
    _ = v.vol.mkdir(at.dir, at.name, mode, uid, gid) catch |e| return toVfs(v, e);
    noteChange(v);
}

fn unlink(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    const e = try entryOf(v, at);
    setNow(v);
    v.vol.unlink(at.dir, at.name) catch |err| return toVfs(v, err);
    markOrphan(v, e.ino);
    noteChange(v);
}

fn rmdir(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    try stillNamed(v, at);
    setNow(v);
    v.vol.rmdir(at.dir, at.name) catch |e| return toVfs(v, e);
    noteChange(v);
}

/// POSIX's `rename`: what `new` named is replaced in the same step, and
/// the step is part of one transaction, so on the medium it is whole and
/// after everything done before it: with the data written to the file
/// before it too, though that is in the file's pages only (`renameGate`:
/// "write a temporary file, rename it over the old one" never leaves the
/// new name on a file without its data, which ext4 keeps with
/// `auto_da_alloc`). One change at a time: two renames of directories
/// in opposite directions take the same two locks in the same order.
fn rename(ctx: *anyopaque, old: *const vfs.Name, new: *const vfs.Name) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    renameGate(v, old);
    const from = old;
    const to = new;
    try stillNamed(v, from);
    const replaced = try replacedBy(v, to);
    setNow(v);
    v.vol.rename(from.dir, from.name, to.dir, to.name) catch |e| return toVfs(v, e);
    if (replaced) |r| markOrphan(v, r.ino);
    noteChange(v);
}

fn link(ctx: *anyopaque, old: *const vfs.Name, new: *const vfs.Name) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    const ino = (try entryOf(v, old)).ino;
    const to = new;
    setNow(v);
    v.vol.link(ino, to.dir, to.name) catch |e| return toVfs(v, e);
    noteChange(v);
}

fn symlink(ctx: *anyopaque, at: *const vfs.Name, target: []const u8, uid: u32, gid: u32) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    setNow(v);
    _ = v.vol.symlink(at.dir, at.name, target, uid, gid) catch |e| return toVfs(v, e);
    noteChange(v);
}

// For a filesystem laid over others (`vfs.Fs.whiteout` and the rest): the
// writable layer's operations, each one of myfs's, so whole or not there
// after a crash. No caller in the VFS: an overlay's.

/// `vfs.Fs.whiteout`: what was at `path` goes (a file with its last name,
/// or onto the orphan list if it is open), a whiteout in its place.
fn whiteoutAt(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    const old = try replacedBy(v, at);
    setNow(v);
    v.vol.whiteout(at.dir, at.name) catch |e| return toVfs(v, e);
    if (old) |o| markOrphan(v, o.ino);
    noteChange(v);
}

/// `vfs.Fs.rename_whiteout`: `rename` (with its gate: the data written
/// before it is in the commit that has the new name), a whiteout left at
/// `old`.
fn renameWhiteout(ctx: *anyopaque, old: *const vfs.Name, new: *const vfs.Name) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    renameGate(v, old);
    const from = old;
    const to = new;
    try stillNamed(v, from);
    const replaced = try replacedBy(v, to);
    setNow(v);
    v.vol.renameWhiteout(from.dir, from.name, to.dir, to.name) catch |e| return toVfs(v, e);
    if (replaced) |r| markOrphan(v, r.ino);
    noteChange(v);
}

/// `vfs.Fs.rmdir_whiteout`.
fn rmdirWhiteout(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    try stillNamed(v, at);
    setNow(v);
    v.vol.rmdirWhiteout(at.dir, at.name) catch |e| return toVfs(v, e);
    noteChange(v);
}

/// `vfs.Fs.mkdir_opaque`: as `mkdir` makes one, with its mode and owner
/// and group in the same change.
fn mkdirOpaque(ctx: *anyopaque, at: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    setNow(v);
    _ = v.vol.mkdirOpaque(at.dir, at.name, mode, uid, gid) catch |e| return toVfs(v, e);
    noteChange(v);
}

/// `vfs.Fs.mkdir_as`: a copy of a lower layer's directory, its mode,
/// owner and times set in the same change (so in the same commit), and
/// the times of the directory it is made in put back as they were.
fn mkdirAs(ctx: *anyopaque, at: *const vfs.Name, copy: *const vfs.CopyOf) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    const was = try timesOf(v, at.dir);
    setNow(v);
    const ino = v.vol.mkdir(at.dir, at.name, copy.mode, copy.uid, copy.gid) catch |e| return toVfs(v, e);
    return madeAs(v, ino, at.dir, was, copy);
}

/// `vfs.Fs.symlink_as`: as `mkdirAs`, for a link.
fn symlinkAs(ctx: *anyopaque, at: *const vfs.Name, target: []const u8, copy: *const vfs.CopyOf) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    const was = try timesOf(v, at.dir);
    setNow(v);
    const ino = v.vol.symlink(at.dir, at.name, target, copy.uid, copy.gid) catch |e| return toVfs(v, e);
    return madeAs(v, ino, at.dir, was, copy);
}

/// The times of directory `dir` (in a change), to be put back. In a frame
/// of its own: the inode is large.
noinline fn timesOf(v: *Volume, dir: u64) vfs.Error!myfs.volume.Attr {
    var i: myfs.Inode = undefined;
    v.vol.statInto(dir, &i) catch |e| return toVfs(v, e);
    return .{ .atime = i.atime, .mtime = i.mtime };
}

/// The copy `ino` made in `dir` given the times `copy` says, and `dir`
/// its times `was` again (in a change).
fn madeAs(v: *Volume, ino: u64, dir: u64, was: myfs.volume.Attr, copy: *const vfs.CopyOf) vfs.Error!void {
    noteChange(v);
    const a: myfs.volume.Attr = .{
        .atime = if (copy.atime) |t| timeOf(t) else null,
        .mtime = if (copy.mtime) |t| timeOf(t) else null,
    };
    if (a.atime != null or a.mtime != null) v.vol.setAttr(ino, a) catch |e| return toVfs(v, e);
    v.vol.setAttr(dir, was) catch |e| return toVfs(v, e);
}

/// `vfs.Fs.create_unnamed`: a file on myfs's orphan list from the start,
/// its node an orphan's, so that the last holder frees it
/// (`freeOrphan`) unless `linkUnnamed` named it first.
fn createUnnamed(ctx: *anyopaque, mode: u16, uid: u32, gid: u32) vfs.Error!vfs.Node {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    setNow(v);
    const ino = v.vol.createUnnamed(mode, uid, gid) catch |e| return toVfs(v, e);
    noteChange(v);
    const node = nodeFor(v, ino, 0) orelse {
        // Nobody to hold it: it goes at once.
        v.vol.releaseOrphan(ino) catch |e| return toVfs(v, e);
        return error.NoSpace;
    };
    // (`tree` exclusive: as `markOrphan` sets it.)
    fileOf(&node).orphan = true;
    return node;
}

/// `vfs.Fs.link_unnamed`: the file of `node` (made by `createUnnamed`)
/// named, after the gate a rename waits at (`linkGate`), and no longer an
/// orphan to any of its holders.
fn linkUnnamed(ctx: *anyopaque, node: *const vfs.Node, to: *const vfs.Name, whiteout_at: ?*const vfs.Name) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    if (node.ops != &ops) return error.Invalid;
    const f = fileOf(node);
    if (f.vol != v) return error.Invalid;
    changeBegin(v);
    defer changeEnd(v);
    linkGate(v, f.ino);
    var wh: ?myfs.volume.At = null;
    var replaced: ?myfs.volume.Entry = null;
    if (whiteout_at) |p| {
        const w = p;
        wh = .{ .dir = w.dir, .name = w.name };
        replaced = try replacedBy(v, w);
    }
    setNow(v);
    v.vol.linkUnnamed(f.ino, to.dir, to.name, .{ .whiteout_at = wh }) catch |e| return toVfs(v, e);
    {
        const g = fileGroup(v, f.ino);
        const held = g.acquire();
        defer g.release(held);
        var it = fileChain(v, f.ino).*;
        while (it) |other| : (it = other.next) {
            if (other.ino == f.ino) other.orphan = false;
        }
    }
    if (replaced) |r| markOrphan(v, r.ino);
    noteChange(v);
}

/// `vfs.Fs.fifo_at`: the number of the FIFO or socket's name at `path`,
/// given now if this mount has not given it one yet.
fn fifoAt(ctx: *anyopaque, path: []const u8) ?u64 {
    const v = volumeOf(ctx);
    readBegin(v);
    defer readDone(v);
    const ino = resolveCached(v, path) orelse return null;
    return fifoOf(v, ino);
}

/// The rest of `fifoAt` once the path is resolved, in a frame of its own:
/// the inode and the rest of what is made here are not on the stack
/// while the lookup goes deep (a `stat` of a path through a disk's
/// volume, the deepest path the kernel has; 512 bytes in a Debug build
/// when it was all one function, 2026-12-01). `tree` held.
noinline fn fifoOf(v: *Volume, ino: u64) ?u64 {
    var i: myfs.Inode = undefined;
    inodeOf(v, ino, &i) catch return null;
    const t = i.fileType();
    if (t == .char_device or t == .block_device) return nodeWord(&i);
    if (t != .fifo and t != .socket) return null;
    v.fifo_lock.lock();
    defer v.fifo_lock.unlock();
    if (fifoId(v, ino)) |id| return id;
    // A name from before this mount: its socket is gone (connecting is
    // refused), a FIFO's pipe starts empty.
    const id = if (t == .socket) Special.socket(kunix.newId()).word else Special.fifo(kfifo.newId()).word;
    v.fifos.append(heap.allocator, .{ .ino = ino, .id = id }) catch return null;
    return id;
}

/// The word of the device node `i` (a character or block device inode).
fn nodeWord(i: *const myfs.Inode) u64 {
    const t: devices.Type = if (i.fileType() == .block_device) .block else .char;
    return Special.node(.{ .type = t, .rdev = @truncate(i.rdev) }).word;
}

/// `vfs.Fs.mkfifo`: a FIFO or a socket's name, whose number is kept in
/// memory (`fifos`), or a device node, whose number is its inode's.
fn mkfifo(ctx: *anyopaque, at: *const vfs.Name, id: u64, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    const special = Special.of(id);
    if (special.asNode()) |n| {
        setNow(v);
        _ = v.vol.create(at.dir, at.name, .{ .type = if (n.type == .block) .block_device else .char_device, .rdev = n.rdev, .mode = mode, .uid = uid, .gid = gid }) catch |e| return toVfs(v, e);
        noteChange(v);
        return;
    }
    v.fifo_lock.lock();
    defer v.fifo_lock.unlock();
    v.fifos.ensureUnusedCapacity(heap.allocator, 1) catch return error.NoSpace;
    setNow(v);
    const ino = v.vol.create(at.dir, at.name, .{ .type = if (special.kind() == .socket) .socket else .fifo, .mode = mode, .uid = uid, .gid = gid }) catch |e| return toVfs(v, e);
    v.fifos.appendAssumeCapacity(.{ .ino = ino, .id = id });
    noteChange(v);
}

fn modeOf(ctx: *anyopaque, path: []const u8) ?u16 {
    const v = volumeOf(ctx);
    readBegin(v);
    defer readDone(v);
    var i: myfs.Inode = undefined;
    _ = inodeAt(v, path, &i) orelse return null;
    return @intCast(i.mode & 0o7777);
}

fn ownerOf(ctx: *anyopaque, path: []const u8) ?[2]u32 {
    const v = volumeOf(ctx);
    readBegin(v);
    defer readDone(v);
    var i: myfs.Inode = undefined;
    _ = inodeAt(v, path, &i) orelse return null;
    return .{ i.uid, i.gid };
}

fn metaOf(ctx: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
    const v = volumeOf(ctx);
    readBegin(v);
    defer readDone(v);
    const ino = resolveCached(v, path) orelse return false;
    const p = pendingOf(v, ino);
    var i: myfs.Inode = undefined;
    inodeOf(v, ino, &i) catch return false;
    out.* = metaFor(ino, &i);
    withPending(out, p);
    return true;
}

/// `vfs.Fs.meta_at`: what `stat` says of the directory, link or FIFO
/// inode `ino` (the handle `what` gave), by its number with no path
/// walked.
fn metaAt(ctx: *anyopaque, ino: u64, out: *vfs.Meta) bool {
    const v = volumeOf(ctx);
    readBegin(v);
    defer readDone(v);
    const p = pendingOf(v, ino);
    var i: myfs.Inode = undefined;
    inodeOf(v, ino, &i) catch return false;
    out.* = metaFor(ino, &i);
    withPending(out, p);
    return true;
}

/// A change of the inode `at` names (in a change). An inode the caller
/// found that has gone since is `error.Stale`.
fn changeAt(v: *Volume, at: *const vfs.Name, a: myfs.volume.Attr) vfs.ChangeError!u64 {
    const ino = try inodeNamed(v, at);
    setNow(v);
    v.vol.setAttr(ino, a) catch |e| return if (e == error.NotFound and at.was != 0) error.Stale else toVfs(v, e);
    noteChange(v);
    return ino;
}

fn setMode(ctx: *anyopaque, at: *const vfs.Name, mode: u16) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    _ = try changeAt(v, at, .{ .mode = mode });
}

fn setOwner(ctx: *anyopaque, at: *const vfs.Name, uid: ?u32, gid: ?u32, clear_setid: bool) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    _ = try changeAt(v, at, .{ .uid = uid, .gid = gid, .clear_setid = clear_setid });
}

/// `vfs.Fs.set_times`: of what the name is, a link not followed (a
/// directory's and a link's times too, as `utimensat` sets them).
fn setTimesAt(ctx: *anyopaque, at: *const vfs.Name, atime: ?i64, mtime: ?i64) vfs.ChangeError!void {
    const v = volumeOf(ctx);
    changeBegin(v);
    defer changeEnd(v);
    var a: myfs.volume.Attr = undefined;
    timesAttr(atime, mtime, &a);
    const ino = try changeAt(v, at, a);
    if (mtime != null) mtimeSet(v, ino);
}

/// For `setTimesAt`: the change of `atime` and `mtime` (null: left as
/// they are), into `out`. A function of its own: its temporaries are not
/// in the frame that is under the name's lookup and the inode's change.
noinline fn timesAttr(atime: ?i64, mtime: ?i64, out: *myfs.volume.Attr) void {
    out.* = .{ .atime = if (atime) |t| timeOf(t) else null, .mtime = if (mtime) |t| timeOf(t) else null };
}

/// `vfs.Fs.sync`: a commit, with what was written to every file before it
/// (`commitWhole`).
fn syncFs(ctx: *anyopaque) vfs.Error!void {
    const v = volumeOf(ctx);
    if (!try commitWhole(v, false)) return error.Io;
}

/// Under `change`: no change, and so no count of the volume's, moves
/// meanwhile.
fn statfs(ctx: *anyopaque, out: *vfs.Space) void {
    const v = volumeOf(ctx);
    v.change.lock();
    defer v.change.unlock();
    const st = v.vol.stats();
    // Pages written and not yet in the volume will take a block each.
    const free = st.free -| v.unwritten.load(.acquire);
    out.* = .{
        .magic = MAGIC,
        .block_size = myfs.BLOCK,
        .blocks = st.blocks,
        .free = free,
        .available = free,
        // Inodes are not counted out in advance: as many as blocks allow.
        .files = st.inodes + free,
        .free_files = free,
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
    .map_object = mapObject,
    .file_object = fileObject,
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
    .map_object = mapObject,
    .sync = syncNode,
    .on_disk = true,
};

// Files' pages in the page cache (`filemap.zig`)
//
// A file read, written or mapped shared has an object of its own in the
// cache, listed in its volume (`Volume.objects`) until the volume lets it
// go and its last hold goes. The file's data is read through it
// (`readChecked`), written into it only (`write`), and cut short through
// it (`truncate`), so `read`, `write` and the mappings see one copy. The
// object fills its pages from the volume's file under `tree` shared, and
// writes them back in a change (`object_fs`); what it writes back goes
// into the next commit, and every commit writes its pages back first
// (`commitWhole`). An object is found in its chain, and held again from
// nothing, only under its chain's lock with `tree` held (shared or
// exclusive); it leaves its chain under that lock alone (`objectForget`).

fn chainOf(v: *Volume, ino: u64) *?*filemap.FileObject {
    return &v.objects[@intCast(ino % OBJECT_CHAINS)];
}

/// The object of inode `ino` of `v`, held once, or null; `tree` held.
fn objectOf(v: *Volume, ino: u64) ?*filemap.FileObject {
    const g = objectGroup(v, ino);
    const held = g.acquire();
    defer g.release(held);
    var it = chainOf(v, ino).*;
    while (it) |fo| : (it = fo.next) {
        if (fo.key != ino) continue;
        filemap.get(fo);
        return fo;
    }
    return null;
}

/// The object of the file the open file `of` is of, held once for the
/// caller: the one there is, or a new one, which the volume keeps
/// (`FileObject.cached`). `error.IsDirectory` for what is not a file.
/// `tree` shared and `objects_lock` held (one is made at a time, so two
/// are never made for one inode).
noinline fn objectFor(v: *Volume, of: *const File) vfs.Error!*filemap.FileObject {
    const ino = of.ino;
    if (objectOf(v, ino)) |fo| return fo;
    if (v.vol.isFailed()) return error.Io;
    var i: myfs.Inode = undefined;
    inodeOf(v, ino, &i) catch |e| return toVfs(v, e);
    if (i.fileType() != .file) return error.IsDirectory;
    if (v.object_count.load(.acquire) >= OBJECTS_KEPT) letOneGo(v);
    const hint = heap.allocator.create(myfs.volume.ExtentHint) catch return error.NoSpace;
    hint.* = .{};
    // A hold on the file of the object's own (not the caller's node,
    // which goes with the caller's descriptor): `isOpen` tells it apart.
    const own = nodeFor(v, ino, i.size) orelse {
        heap.allocator.destroy(hint);
        return error.NoSpace;
    };
    fileOf(&own).hint = hint;
    // An orphan's object holds an orphan: made after the unlink, and
    // mapped, its hold may be the file's last, which frees it
    // (`release`).
    fileOf(&own).orphan = of.orphan;
    const fo = filemap.create(&object_fs, &own, ino, i.size) orelse {
        dropNew(v, fileOf(&own));
        return error.NoSpace;
    };
    // Set before it can be found: nobody else sees it yet.
    fileOf(&own).object = fo;
    _ = fileOf(&own).refs.fetchSub(1, .acq_rel); // (the object has its own hold now)
    // Its pages written and not yet written back are counted in the
    // volume's, for the room kept for them (`keepRoom`).
    fo.obj.group = &v.unwritten;
    fo.obj.pages_group = &v.file_pages;
    // The volume's own hold: its pages stay from call to call.
    filemap.get(fo);
    fo.cached = true;
    const g = objectGroup(v, ino);
    const held = g.acquire();
    defer g.release(held);
    const head = chainOf(v, ino);
    fo.next = head.*;
    @atomicStore(?*filemap.FileObject, head, fo, .release); // (`pendingOf` reads it without the lock)
    _ = v.object_count.fetchAdd(1, .acq_rel);
    return fo;
}

/// A file made a moment ago for nothing (`tree` held): out of the list.
fn dropNew(v: *Volume, f: *File) void {
    {
        const g = fileGroup(v, f.ino);
        const held = g.acquire();
        defer g.release(held);
        unlist(v, f);
    }
    if (f.hint) |h| heap.allocator.destroy(h);
    heap.allocator.destroy(f);
    _ = v.common.open.fetchSub(1, .release);
}

/// The volume no longer keeps `fo` (its chain's lock held): it goes with
/// its last other hold (its file's last name went, the volume has too
/// many, or is to be unmounted).
fn uncache(fo: *filemap.FileObject) void {
    if (!fo.cached) return;
    @atomicStore(bool, &fo.cached, false, .release);
    filemap.put(fo);
}

/// Too many objects kept: one that nobody uses just now is let go of,
/// the next one found from where the last was (`objects_lock` held).
fn letOneGo(v: *Volume) void {
    for (0..OBJECT_CHAINS) |_| {
        const chain = v.object_hand;
        v.object_hand = (v.object_hand + 1) % OBJECT_CHAINS;
        const g = &v.object_groups[chain % GROUPS].lock;
        const held = g.acquire();
        defer g.release(held);
        var it = v.objects[chain];
        while (it) |fo| : (it = fo.next) {
            if (fo.cached and !fo.mapped and filemap.holds(fo) == 1) {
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
    {
        // The committer leaves it alone from now on (and a round of it
        // under way is over first: it holds the files it writes back).
        list_lock.lock();
        defer list_lock.unlock();
        v.unmounting = true;
    }
    readBegin(v);
    defer readEnd(v);
    v.objects_lock.lock();
    defer v.objects_lock.unlock();
    for (&v.objects, 0..) |*chain, k| {
        const g = &v.object_groups[k % GROUPS].lock;
        const held = g.acquire();
        defer g.release(held);
        var it = chain.*;
        while (it) |fo| : (it = fo.next) uncache(fo);
    }
}

/// `blockfs.Mounted.kept`: busy, it stays mounted: committed as before.
fn keptMounted(m: *blockfs.Mounted) void {
    const v: *Volume = @fieldParentPtr("common", m);
    list_lock.lock();
    defer list_lock.unlock();
    v.unmounting = false;
}

/// `vfs.Ops.map_object`: the file's object (made now, if it was neither
/// read nor mapped before), held once for the caller.
fn mapObject(node: *const vfs.Node) vfs.Error!vfs.Node {
    return objectNode(node, true);
}

/// `vfs.Ops.file_object`: `mapObject` for a caller that does not map it,
/// so the object is not marked mapped (`FileObject.mapped`), and the
/// volume may let it go once nobody holds it.
fn fileObject(node: *const vfs.Node) vfs.Error!vfs.Node {
    return objectNode(node, false);
}

fn objectNode(node: *const vfs.Node, mapped: bool) vfs.Error!vfs.Node {
    const f = fileOf(node);
    const v = f.vol;
    readBegin(v);
    defer readEnd(v);
    v.objects_lock.lock();
    defer v.objects_lock.unlock();
    const fo = objectFor(v, f) catch |e| return if (e == error.IsDirectory) error.Invalid else e;
    if (mapped) {
        const g = objectGroup(v, f.ino);
        const held = g.acquire();
        defer g.release(held);
        @atomicStore(bool, &fo.mapped, true, .release); // it may have dirty pages from now on
    }
    return filemap.node(fo);
}

const object_fs: filemap.Fs = .{ .read = objectRead, .write = objectWrite, .write_pages = objectWritePages, .forget = objectForget, .ahead = objectAhead };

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
/// by file too (`file_ra_state`). If a change has the tree, not this
/// time: the reader does not wait for it.
fn objectAhead(fo: *filemap.FileObject, first: u64, n: u64) void {
    const f = fileOf(&fo.file);
    const v = f.vol;
    if (!v.tree.tryLockShared()) return;
    defer readEnd(v);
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

/// `filemap.Fs.read`: a page of the file, zeroes past its end. Under
/// `tree` shared: pages of files are filled in parallel, each reader
/// waiting for its own read from the disk only.
///
/// A page is a block of the volume: the one block, by the short way
/// (`readBlockOfFile`), with the extent it found the last block in
/// (`File.hint`) if no other filler of the file has it now, else with a
/// hint of its own, from the heap; what of it is past the file's end is
/// zeroes. (In one frame, the rest in `objectReadPart`: this lies under
/// a page fault deep in a copy to or from user memory, and the extent
/// tree's nodes are read through the device's pages in the cache below
/// it.)
fn objectRead(fo: *filemap.FileObject, offset: u64, buf: []u8) filemap.IoError!void {
    const file_size = fo.size.load(.acquire);
    if (buf.len != myfs.BLOCK or offset % myfs.BLOCK != 0 or offset >= file_size) return objectReadPart(fo, offset, buf, file_size);
    const f = fileOf(&fo.file);
    const v = f.vol;
    const fb = offset / myfs.BLOCK;
    // (A block the file's own read-ahead had made ready: its read says
    // nothing to the device's look for sequences, which would read on
    // past the file's piece.)
    const quiet = fb < fo.ahead_end.load(.acquire);
    var own: ?*myfs.volume.ExtentHint = null;
    defer if (own) |h| heap.allocator.destroy(h);
    const hint = hintFor(f, &own) orelse return error.Io;
    defer if (own == null) f.hint_busy.store(false, .release);
    readBegin(v);
    defer readEnd(v);
    const b = v.vol.readBlockOfFile(f.ino, fb, buf[0..myfs.BLOCK], hint, quiet) catch |e| {
        _ = toVfs(v, e) catch {};
        return error.Io;
    };
    if (file_size - offset < myfs.BLOCK) @memset(buf[@intCast(file_size - offset)..], 0);
    // The file's page has the data now: the volume's block it came from
    // need not stay in the cache as the device's page too. Read ahead on
    // the device, the next blocks are there for the next pages, and go
    // the same way.
    if (b) |at| _ = pagecache.forget(v.cached.obj, at, 1);
}

/// For `objectRead`: the extent hint a read of `f` goes with. The file's
/// own if no other filler has it now (`hint_busy` is set then, for the
/// caller to clear), else one from the heap, in `own`, for the caller to
/// free; null without memory.
fn hintFor(f: *File, own: *?*myfs.volume.ExtentHint) ?*myfs.volume.ExtentHint {
    if (f.hint) |h| if (!f.hint_busy.swap(true, .acquire)) return h;
    const h = heap.allocator.create(myfs.volume.ExtentHint) catch return null;
    h.* = .{};
    own.* = h;
    return h;
}

/// `objectRead` of what is not one whole block of the file: by the volume's
/// `read`, zeroes past the file's end.
noinline fn objectReadPart(fo: *filemap.FileObject, offset: u64, buf: []u8, file_size: u64) filemap.IoError!void {
    const f = fileOf(&fo.file);
    const v = f.vol;
    readBegin(v);
    defer readEnd(v);
    const n = if (offset >= file_size) 0 else v.vol.read(f.ino, offset, buf) catch |e| {
        _ = toVfs(v, e) catch {};
        return error.Io;
    };
    @memset(buf[n..], 0);
}

/// `filemap.Fs.write`: a page written back into the volume, as far as the
/// file goes now (the object's size, looked at in the change: it may
/// have been cut short since the page was written, or have grown). The
/// volume's file grows with it. Pages of the file past the volume's end
/// below this one that are written and not yet in the volume are written
/// first, from their bytes as they are (`writeBelow`): the file in the
/// volume never grows over a page it does not have yet, so a commit
/// meanwhile has a prefix of what was written, whatever order pages are
/// written back in (a page written again while it was being written back
/// comes after the pages written after it). A file gone (its inode freed)
/// takes nothing.
fn objectWrite(fo: *filemap.FileObject, offset: u64, data: []const u8) filemap.IoError!void {
    const f = fileOf(&fo.file);
    const v = f.vol;
    if (v.read_only) return error.ReadOnly;
    changeBegin(v);
    defer changeEnd(v);
    if (fo.gone) return;
    // (The tree's nodes it reads say nothing to the device's look for
    // sequences: its read-ahead, below the tree, would make the deepest
    // path of a write-back deeper still, for blocks nobody reads next.)
    v.cached.quiet = true;
    defer v.cached.quiet = false;
    const file_size = fo.size.load(.acquire);
    if (offset >= file_size) return;
    const end = @min(offset + data.len, file_size);
    const on_volume = try volumeSize(v, f.ino);
    const PAGE = pagecache.PAGE_SIZE;
    if (end > on_volume and offset / PAGE > on_volume / PAGE) {
        try writeBelow(v, f, fo, on_volume / PAGE, offset / PAGE, file_size);
    }
    try writeOut(v, f, fo, offset, data[0..@intCast(end - offset)]);
}

/// `filemap.Fs.write_pages`: neighbouring pages written back as one
/// write into the volume (`myfs.Volume.writePieces`: the inode read and
/// written once, the blocks given out together), with `objectWrite`'s
/// rules.
fn objectWritePages(fo: *filemap.FileObject, offset: u64, pages: []const *const pagecache.Page) filemap.IoError!void {
    const f = fileOf(&fo.file);
    const v = f.vol;
    if (v.read_only) return error.ReadOnly;
    changeBegin(v);
    defer changeEnd(v);
    if (fo.gone) return;
    v.cached.quiet = true;
    defer v.cached.quiet = false;
    const file_size = fo.size.load(.acquire);
    if (offset >= file_size) return;
    const PAGE = pagecache.PAGE_SIZE;
    const on_volume = try volumeSize(v, f.ino);
    if (offset / PAGE > on_volume / PAGE) {
        try writeBelow(v, f, fo, on_volume / PAGE, offset / PAGE, file_size);
    }
    const bytes: usize = @intCast(@min(pages.len * PAGE, file_size - offset));
    const n = (bytes + PAGE - 1) / PAGE;
    const t = fo.mtime.load(.acquire);
    if (t != 0) v.vol.now = timeOf(t) else setNow(v);
    const done = v.vol.writeBlocks(f.ino, offset, pages[0..n], bytes, t != 0 or fo.mapped) catch |e| {
        if (e == error.NoSpace) _ = fo.no_space.fetchAdd(1, .acq_rel);
        _ = toVfs(v, e) catch {};
        return error.Io;
    };
    noteChange(v);
    if (done != bytes) {
        _ = fo.no_space.fetchAdd(1, .acq_rel);
        return error.Io;
    }
}

/// The size of the file `ino` in the volume (in a change).
fn volumeSize(v: *Volume, ino: u64) filemap.IoError!u64 {
    var i: myfs.Inode = undefined;
    inodeOf(v, ino, &i) catch |e| {
        _ = toVfs(v, e) catch {};
        return error.Io;
    };
    return i.size;
}

/// The pages of `fo` from `from` to before `to` that are written and not
/// yet in the volume, written into it (in a change), lowest first.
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

/// `data` written into the file in the volume at `offset` (in a change),
/// with the time of the write that put it in the page (none if the time
/// was set since; now for a page written through a mapping).
fn writeOut(v: *Volume, f: *File, fo: *filemap.FileObject, offset: u64, data: []const u8) filemap.IoError!void {
    const t = fo.mtime.load(.acquire);
    if (t != 0) v.vol.now = timeOf(t) else setNow(v);
    const done = v.vol.writeTimed(f.ino, offset, data, t != 0 or fo.mapped) catch |e| {
        if (e == error.NoSpace) _ = fo.no_space.fetchAdd(1, .acq_rel);
        _ = toVfs(v, e) catch {};
        return error.Io;
    };
    noteChange(v);
    if (done != data.len) {
        _ = fo.no_space.fetchAdd(1, .acq_rel);
        return error.Io;
    }
}

/// `filemap.Fs.forget`: the object's last hold went; out of the list
/// unless it was found again (under its chain's lock, which finding it
/// takes too). Pages it could not write back are lost: the volume
/// refuses everything from now on, as for any failed write.
fn objectForget(fo: *filemap.FileObject, failed: bool, seen: u64) bool {
    const v = fileOf(&fo.file).vol;
    {
        const g = objectGroup(v, fo.key);
        const held = g.acquire();
        defer g.release(held);
        if (!filemap.isIdle(fo, seen)) return false;
        var at = chainOf(v, fo.key);
        while (at.*) |one| : (at = &one.next) {
            if (one == fo) {
                at.* = one.next;
                _ = v.object_count.fetchSub(1, .acq_rel);
                break;
            }
        }
    }
    if (failed and !fo.gone) _ = failedImpl(v, error.Io) catch {};
    return true;
}

/// Write back the pages of every object of `v` (not locked) written and
/// not yet in the volume: before a commit that is to have them (every
/// commit: `write` puts its bytes in the file's pages only). False if
/// any could not be.
fn writeBackObjects(v: *Volume) bool {
    if (v.unwritten.load(.acquire) == 0) return true;
    var ok = true;
    var skip: usize = 0;
    while (true) {
        var found: [8]*filemap.FileObject = undefined;
        var n: usize = 0;
        {
            readBegin(v);
            defer readEnd(v);
            // (Positions among all the objects, those with nothing to
            // write too: what was written back does not move the rest.)
            var seen: usize = 0;
            chains: for (&v.objects, 0..) |*chain, k| {
                const g = &v.object_groups[k % GROUPS].lock;
                const held = g.acquire();
                defer g.release(held);
                var it = chain.*;
                while (it) |fo| : (it = fo.next) {
                    seen += 1;
                    if (seen <= skip) continue;
                    if (fo.obj.unwritten.load(.acquire) == 0) continue;
                    if (n == found.len) break :chains;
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

/// The object the open file `f` reads and writes through, made and held
/// for it at its first read or write: later calls find it with no lock
/// of the volume's. Its errors so far are the ones this open file has
/// seen (`File.seen_errors`).
fn objectThrough(v: *Volume, f: *File) vfs.Error!*filemap.FileObject {
    if (@atomicLoad(?*filemap.FileObject, &f.through, .acquire)) |fo| return fo;
    readBegin(v);
    defer readEnd(v);
    v.objects_lock.lock();
    defer v.objects_lock.unlock();
    if (f.through) |fo| return fo;
    // (The hold `objectFor` gives is the open file's from here on.)
    const fo = try objectFor(v, f);
    {
        const errors = errorsSeen(v, fo);
        const held = f.lock.acquire();
        defer f.lock.release(held);
        f.seen_errors = errors;
        f.seen_no_space = fo.no_space.load(.acquire);
    }
    @atomicStore(?*filemap.FileObject, &f.through, fo, .release);
    return fo;
}

fn readChecked(node: *const vfs.Node, offset: u64, buf: []u8) vfs.Error!usize {
    const f = fileOf(node);
    const v = f.vol;
    // Through the file's pages in the cache, which are made at its first
    // read or write and kept (`filemap.zig`, "Files that are only read"):
    // what was read before is a look there and a copy, the volume not
    // asked. The open file holds the object from then on, so every later
    // read takes no lock of the volume's at all: threads that read at
    // once (each its own file, or one file) do not wait for each other
    // (they took turns at the volume's mutex: twice as long a read with
    // each doubling of threads, measured 2026-11-30).
    if (objectThrough(v, f)) |fo| {
        return pagecache.read(&fo.obj, offset, buf) catch error.Io;
    } else |_| {}
    // (No object: not a file, or no memory for one. The volume says.)
    readBegin(v);
    defer readEnd(v);
    return v.vol.read(f.ino, offset, buf) catch |e| toVfs(v, e);
}

fn read(node: *const vfs.Node, offset: u64, buf: []u8) usize {
    return readChecked(node, offset, buf) catch 0;
}

/// `vfs.Ops.read_user`: from the file's pages in the cache straight into
/// the program's memory (without an object, stopped at once: the caller
/// reads through a buffer, and `readChecked` asks the volume).
fn readUser(node: *const vfs.Node, offset: u64, addr: u64, len: usize) vfs.Error!vfs.UserRead {
    const f = fileOf(node);
    const fo = objectThrough(f.vol, f) catch return .{ .n = 0, .stopped = true };
    const r = pagecache.readUser(&fo.obj, offset, addr, len) catch return error.Io;
    return .{ .n = r.n, .stopped = r.stopped };
}

/// Blocks kept for each page written and not yet in the volume: its block
/// (myfs writes copy-on-write, so a page written over needs one too) and
/// one more for the tree's nodes it changes, of which the worst case of
/// one write is kept besides (`myfs.Volume.room`).
const ROOM_PER_PAGE = 2;

/// Room kept for `want` more pages written (no lock: below the room the
/// last change or commit left, `Volume.room_now`): how many pages it was
/// kept for (`Volume.promised`, which the caller gives back once they
/// are written: then they are counted as `Volume.unwritten`). If the
/// volume has not the room, what was written is written into it and
/// committed first (blocks written over since the last commit are free
/// only after it), and then as many as fit, at least one;
/// `error.NoSpace` for none. A full volume is so told to the `write`
/// that filled it, not found later at write-back.
fn keepRoom(v: *Volume, want: usize) vfs.Error!usize {
    var tried = false;
    while (true) {
        if (v.vol.isFailed()) return error.Io;
        const room = v.room_now.load(.acquire) / ROOM_PER_PAGE;
        var promised = v.promised.load(.acquire);
        while (true) {
            const have = v.unwritten.load(.acquire) + promised;
            const fits = room -| have;
            if (!(fits >= want or (tried and fits != 0))) break;
            const n = @min(want, fits);
            promised = v.promised.cmpxchgWeak(promised, promised + n, .acq_rel, .acquire) orelse return n;
        }
        if (tried) return error.NoSpace;
        tried = true;
        awaitRound();
    }
}

/// `write`: into the file's pages in the cache only (delayed allocation,
/// as Linux's): the volume is told at write-back (`objectWrite`), by the
/// write-back thread, the committer and every commit before it commits
/// (`writeBackObjects`), `fsync` and the rest. The room the pages will
/// take is kept now (`keepRoom`), so that a full volume is `ENOSPC` to
/// this call; the file's size and times are the object's until then
/// (`size`, `meta`).
fn write(node: *const vfs.Node, offset: u64, data: []const u8) vfs.Error!usize {
    const f = fileOf(node);
    const v = f.vol;
    if (v.read_only) return error.ReadOnly;
    if (data.len == 0) return 0;
    const end = std.math.add(u64, offset, data.len) catch return error.TooLarge;
    if (end > myfs.format.MAX_FILE_SIZE) return error.TooLarge;
    const fo = objectThrough(v, f) catch |e| {
        if (e != error.NoSpace) return e;
        // No memory for an object: into the volume at once, as before.
        changeBegin(v);
        defer changeEnd(v);
        setNow(v);
        const n = v.vol.write(f.ino, offset, data) catch |err| return toVfs(v, err);
        noteChange(v);
        return n;
    };
    return writePages(v, fo, offset, data);
}

/// `write` of the file whose object is `fo`: in pieces of as many pages as
/// one `copyInDirty` pins, room kept for each, copied in, the object's
/// size grown and only then the pages made written, so that a write-back
/// of one never takes its new bytes without the size that has them.
fn writePages(v: *Volume, fo: *filemap.FileObject, offset: u64, data: []const u8) vfs.Error!usize {
    const PAGE = pagecache.PAGE_SIZE;
    var done: usize = 0;
    while (done < data.len) {
        const pos = offset + done;
        const lead: usize = @intCast(pos % PAGE);
        var piece = @min(data.len - done, (pagecache.MAX_PINNED - 1) * PAGE);
        const want = (lead + piece + PAGE - 1) / PAGE;
        const kept = keepRoom(v, want) catch |e| return if (done != 0) done else e;
        defer _ = v.promised.fetchSub(kept, .acq_rel);
        if (kept < want) piece = @min(piece, kept * PAGE - lead);
        // What was past the old end within its last page reads as zeroes
        // once the file grows over it.
        const old = fo.size.load(.acquire);
        if (pos + piece > old) pagecache.zeroTail(&fo.obj, old);
        var pinned: pagecache.Pinned = .{};
        defer pagecache.unpinAll(&pinned);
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
        if (copied != piece) break;
    }
    return done;
}

/// The object's size at least `end`.
fn growSize(fo: *filemap.FileObject, end: u64) void {
    var have = fo.size.load(.acquire);
    while (have < end) have = fo.size.cmpxchgWeak(have, end, .acq_rel, .acquire) orelse return;
}

/// `truncate` (and `fallocate`, which makes a file longer through it).
/// Pages written and not yet in the volume are written into it first: the
/// volume's file is then the object's below the new size, and a commit
/// after the cut never has the file grown over pages it has not (a file
/// written, cut shorter and not synced is still a prefix of what was
/// written, as ext4's `auto_da_alloc` keeps it).
fn truncate(node: *const vfs.Node, new_size: u64) vfs.Error!void {
    const f = fileOf(node);
    const v = f.vol;
    if (v.read_only) return error.ReadOnly;
    if (new_size > myfs.format.MAX_FILE_SIZE) return error.TooLarge;
    changeBegin(v);
    const object = objectOf(v, f.ino);
    defer if (object) |fo| filemap.put(fo);
    var old: u64 = 0;
    if (object) |fo| {
        if (fo.obj.unwritten.load(.acquire) != 0) {
            changeEnd(v);
            filemap.writeBack(fo) catch {};
            changeBegin(v);
        }
        old = fo.size.load(.acquire);
        if (new_size < old) {
            // No mapping reaches past the new end from here on (the
            // object's size first, then every mapper's entries), then the
            // file and the cache are cut.
            changeEnd(v);
            filemap.shrink(fo, new_size);
            changeBegin(v);
        } else pagecache.zeroTail(&fo.obj, old);
    }
    const cut: vfs.Error!void = blk: {
        defer changeEnd(v);
        setNow(v);
        v.vol.truncate(f.ino, new_size) catch |e| break :blk toVfs(v, e);
        if (object) |fo| {
            fo.size.store(new_size, .release);
            // (The inode has the change's time now.)
            fo.mtime.store(0, .release);
        }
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

/// The file's size: its object's (larger than the volume's while pages
/// written past its end are not written back), else its inode's.
fn size(node: *const vfs.Node) u64 {
    const f = fileOf(node);
    if (@atomicLoad(?*filemap.FileObject, &f.through, .acquire)) |fo| return fo.size.load(.acquire);
    const v = f.vol;
    if (pendingOf(v, f.ino)) |p| return p.size;
    var i: myfs.Inode = undefined;
    inodeAny(v, f.ino, &i) catch return 0;
    return i.size;
}

/// The file's metadata: its object's times (see `pendingOf`), and its
/// inode, from the inode cache where it is.
fn meta(node: *const vfs.Node) vfs.Meta {
    const f = fileOf(node);
    const v = f.vol;
    const p = pendingOf(v, f.ino);
    var i: myfs.Inode = undefined;
    inodeAny(v, f.ino, &i) catch return .{ .atime = 0, .mtime = 0, .ctime = 0, .nlink = 0, .mode = 0, .ino = f.ino };
    var m = metaFor(f.ino, &i);
    withPending(&m, p);
    return m;
}

fn changeNode(node: *const vfs.Node, a: myfs.volume.Attr) vfs.Error!void {
    const f = fileOf(node);
    const v = f.vol;
    if (v.read_only) return error.ReadOnly;
    changeBegin(v);
    defer changeEnd(v);
    setNow(v);
    v.vol.setAttr(f.ino, a) catch |e| return toVfs(v, e);
    if (a.mtime != null) mtimeSet(v, f.ino);
    noteChange(v);
}

/// A modification time set on `ino`: what was written before it is
/// written back without one of its own (`writeOut`).
fn mtimeSet(v: *Volume, ino: u64) void {
    const g = objectGroup(v, ino);
    const held = g.acquire();
    defer g.release(held);
    var it = chainOf(v, ino).*;
    while (it) |fo| : (it = fo.next) {
        if (fo.key == ino) fo.mtime.store(0, .release);
    }
}

fn setTimes(node: *const vfs.Node, atime: ?i64, mtime: ?i64) vfs.Error!void {
    return changeNode(node, .{ .atime = if (atime) |t| timeOf(t) else null, .mtime = if (mtime) |t| timeOf(t) else null });
}

fn setNodeMode(node: *const vfs.Node, mode: u16) vfs.Error!void {
    return changeNode(node, .{ .mode = mode });
}

fn setNodeOwner(node: *const vfs.Node, uid: ?u32, gid: ?u32, clear_setid: bool) vfs.Error!void {
    return changeNode(node, .{ .uid = uid, .gid = gid, .clear_setid = clear_setid });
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

/// The last holder lets go: the file leaves its chain (under `tree`
/// shared: a change asking whether the inode is open sees it there or
/// not at all), and an orphan no other node holds is freed (in a
/// change).
fn release(node: *const vfs.Node) void {
    const f = fileOf(node);
    if (f.refs.fetchSub(1, .acq_rel) != 1) return;
    const v = f.vol;
    var orphan = false;
    {
        readBegin(v);
        defer readEnd(v);
        // Its hold on the object it read and wrote through. If that is
        // the object's last (an orphan's pages are not kept), it goes by
        // the releaser, some time later; the orphan is freed below all
        // the same: a hold that is the releaser's keeps no file
        // (`keepsFile`).
        if (f.through) |fo| filemap.put(fo);
        const g = fileGroup(v, f.ino);
        const held = g.acquire();
        defer g.release(held);
        unlist(v, f);
        orphan = f.orphan;
    }
    if (orphan) freeOrphan(v, f.ino);
    if (f.hint) |h| heap.allocator.destroy(h);
    heap.allocator.destroy(f);
    _ = v.common.open.fetchSub(1, .release);
}

/// The orphan `ino` freed, if nothing holds it now and the volume has
/// it on its orphan list still (another of its files may have freed it
/// first).
noinline fn freeOrphan(v: *Volume, ino: u64) void {
    changeBegin(v);
    defer changeEnd(v);
    if (isOpen(v, ino)) {
        // Another descriptor has it, or a mapping. Its pages are not
        // kept meanwhile (those of an object made since the unlink
        // are): the last holder to go frees it, a mapping through the
        // releaser.
        unkeep(v, ino);
        return;
    }
    if (!(v.vol.isOrphan(ino) catch false)) return;
    setNow(v);
    if (v.vol.releaseOrphan(ino)) {
        noteChange(v);
        // Freed: an object of it still on its way out is of no file now
        // (what was written to it and not written back goes nowhere), and
        // its own `File` is no orphan to free again.
        unchainObjects(v, ino);
        const g = fileGroup(v, ino);
        const held = g.acquire();
        defer g.release(held);
        var it = fileChain(v, ino).*;
        while (it) |other| : (it = other.next) {
            if (other.ino == ino) other.orphan = false;
        }
    } else |e| {
        _ = toVfs(v, e) catch {}; // counted; nobody to tell
    }
}

/// The error met since `f` last looked, told once (`File.seen_errors`):
/// a write-back of its file that failed, or a failure of the volume (a
/// commit that failed: what was written through `f` may not be on the
/// medium); `ENOSPC` if it was for want of room, else `EIO`.
fn newError(f: *File) vfs.Error!void {
    const fo = @atomicLoad(?*filemap.FileObject, &f.through, .acquire) orelse return;
    const errors = errorsSeen(f.vol, fo);
    const no_space = fo.no_space.load(.acquire);
    const held = f.lock.acquire();
    defer f.lock.release(held);
    if (errors == f.seen_errors and no_space == f.seen_no_space) return;
    const full = no_space != f.seen_no_space;
    f.seen_errors = errors;
    f.seen_no_space = no_space;
    return if (full) error.NoSpace else error.Io;
}

/// The failures an open file of `fo`'s file is told of, counted: its
/// object's write-backs and the volume's.
fn errorsSeen(v: *Volume, fo: *filemap.FileObject) u64 {
    return pagecache.errorCount(&fo.obj) + v.errors.load(.acquire);
}

/// `vfs.Ops.flush`: a descriptor of the file is closed: an error of a
/// write-back since this open file last looked is told now. No lock of
/// the volume's.
fn flush(node: *const vfs.Node) vfs.Error!void {
    return newError(fileOf(node));
}

/// Whether the last commit on the medium has file `ino` as it is now:
/// no page of it written and not yet in the volume, and nothing of it
/// changed in the volume since (`myfs.Volume.changedSince`). Pages count
/// as unwritten until their write-back has changed the volume, which it
/// does in a change: so a page written back after the first look is
/// seen by the second.
fn inLastCommit(v: *Volume, ino: u64) bool {
    if (v.read_only or unwrittenOf(v, ino) != 0) return false;
    v.change.lock();
    defer v.change.unlock();
    return !v.vol.changedSince(ino);
}

/// `fsync` and `fdatasync`: a commit of the whole volume (myfs has no
/// log to put one file's changes in: `docs/persistence.md`), with what
/// was written to every file before it, written into the volume first;
/// none if the last commit has the file as it is (`inLastCommit`: dpkg
/// syncs each file it unpacked, one after another, and the first
/// commit has them all).
fn syncNode(node: *const vfs.Node, _: bool) vfs.Error!void {
    const f = fileOf(node);
    const v = f.vol;
    const committed = if (inLastCommit(v, f.ino)) true else commitWhole(v, false);
    // This file's write-back failed since it last looked: its error (and
    // again from the cache's sticky error at every later one, below).
    const told = newError(f);
    _ = try committed;
    try told;
    const fo = blk: {
        readBegin(v);
        defer readEnd(v);
        break :blk objectOf(v, f.ino) orelse return;
    };
    defer filemap.put(fo);
    if (pagecache.hasError(&fo.obj)) {
        return if (fo.no_space.load(.acquire) != 0) error.NoSpace else error.Io;
    }
}
