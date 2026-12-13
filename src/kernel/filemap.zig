//! A file's pages in the page cache, mapped by programs: one copy of each
//! page, which `read`, `write` and every mapping of the file see, written
//! back to the file by the cache. Mapped shared (`MAP_SHARED`), a program
//! writes the cache's page; mapped private (`MAP_PRIVATE`), it reads the
//! cache's page until it writes, and then has a copy of its own (see
//! "Private mappings" below).
//!
//! ## The object
//!
//! A file of a filesystem on a disk that is mapped gets a page-cache
//! object of its own (`FileObject`), keyed by the file and the page: its
//! pages are read from the file through the filesystem (`Fs.read`) and
//! written back to it the same way (`Fs.write`). The filesystem keeps a
//! list of its files' objects, so that `read`, `write` and `ftruncate` of a
//! file that has one go through it (`myfsfs.zig`): one copy, whoever looks.
//! The object holds the file (its node), and is held by every region of a
//! mapping of it and by every call using it for a moment; the last hold
//! goes through `blockfs`'s releaser (`blockfs.releaseLater`), so that the
//! object goes away in one thread at a time and never under a spinlock:
//! its pages are written back first, and the filesystem forgets it unless
//! it was found and held again meanwhile (`Fs.forget`).
//!
//! The object's pages are not written back by writers of other objects
//! (`pagecache_core.Object.by_writers`): writing one takes the filesystem's
//! lock, which such a writer (the filesystem itself) may hold. The
//! write-back thread and `sync` write them; a `write` held at the hard
//! threshold waits for the write-back thread to (`pagecache_core`,
//! `balanceAny`).
//!
//! ## Files that are only read
//!
//! A file that is read gets an object too, at its first `read`, and its
//! filesystem keeps a hold on it (`cached`): a second read of the same
//! bytes is a look in the cache and a copy, and the filesystem is not
//! asked (Linux's page cache of files; before, every read went into the
//! filesystem: for myfs a walk of its tree, the block's checksum and two
//! copies, 27 to 73 times Linux's time for a cached read, measured
//! 2026-11-30; 2.1 to 4.9 times since, on myfs, FAT32 and EROFS alike,
//! measured 2026-12-01, when the cache's one lock was taken twice a page;
//! a cached page is now found under its hash chain's lock alone:
//! `pagecache_core.Cache.pinCached`). The filesystem gives its hold up
//! (`put`) when the file's last name goes, when it has too many, and
//! before the volume is unmounted: the object then goes as any does.
//!
//! ## Writing
//!
//! A `write` to a file on a disk (myfs, FAT32) puts its bytes in the
//! object's pages only (`pagecache.copyInDirty`), grows the object's size
//! (`FileObject.size`, the file's size from then on, while it is larger
//! than the filesystem's) and only then makes the pages written
//! (`pagecache.markWritten`), so a write-back never takes new bytes
//! without the size that has them. The filesystem is told at write-back
//! (`Fs.write`), which grows its file: Linux's delayed allocation. The
//! time of the write is kept with the object (`FileObject.mtime`) and
//! given to the file at write-back. The filesystem keeps the room the
//! pages will take at `write`, counting them in a group of its own
//! (`pagecache_core.Object.group`). `writeBack` and `syncObject` have the
//! pages written back by a syncer thread (`pagecache.syncAway`): their
//! callers are deep in a system call already.
//!
//! ## Pages written through mappings
//!
//! The rule that keeps every write through a mapping on its way to the
//! file: **an entry that lets a program write a file's page exists only
//! while the cache has that page dirty.**
//!
//! - A page is mapped read-only first (`vmm.FILE_MAP`), and a write to it
//!   faults: the fault marks the page dirty in the cache
//!   (`pagecache.markMappedWrite`, or `mapPage` with `write`), then makes
//!   the entry writable (`user_memory.handleFault`).
//! - Before a page is written back (`writePage`) the write permission is
//!   taken from every entry that maps it, in every process that maps the
//!   object, and flushed from every CPU; unmaps of those processes still
//!   flushing are waited for (`user_memory.denyFileWrites`). Only then is
//!   the page copied to the file. A write after that faults, and marks the
//!   page dirty again (during the write-back too: then it is dirty again
//!   once that is over), so it is written back once more.
//! - `mprotect` never makes such an entry writable (`vmm.FILE_MAP`), and
//!   `fork` does not copy one: the child faults the pages in itself.
//!
//! So `msync(MS_SYNC)` and `fsync` (which write back the object's dirty
//! pages, then commit the filesystem), unmounting (the object is gone, and
//! written back, before a volume can be), the write-back thread and the
//! end of a process (its pages are dirty in the cache already) lose no
//! write.
//!
//! ## Private mappings
//!
//! A private mapping of a file with an object (a dynamic loader's of a
//! library, `execve`'s of a program and its loader) maps the cache's
//! page, read-only, in every process that maps it: one copy of a
//! library's code and read-only data however many processes use it,
//! where each had a copy of every page it touched before (eight `sleep`s
//! of Debian's took 800 kB each, against 150 kB on Linux: measured
//! 2026-12-09, `docs/development.md`). Its entries are `vmm.FILE_MAP`
//! without `SHARED_MAP`, never writable: a write faults, and the process
//! gets a copy of its own (`vmm.copyFilePage`), which nothing here
//! touches again but a cut (below); the cache's page is as it was, and
//! the file. Until a page is copied, the program sees what `write` puts
//! in the file, as on Linux. The process is one of the object's mappers,
//! so the cache can take such a page back under pressure (`unmapPage`:
//! the cache's entries only, never a copy) and a cut takes away what is
//! past it, copies too (Linux's `unmap_mapping_range` with its
//! `even_cows`): a touch there is `SIGBUS`.
//!
//! ## Finding the entries: the mappers
//!
//! The processes that have mapped the object are its mappers, listed with
//! it (and it with each of them, `UserMemory.file_maps`): a process is
//! added when it maps the object (`addMapper`, from `mmap`, and for a child
//! from `fork` before it runs) and taken out when it ends (`forgetProcess`,
//! after its other threads are gone and before its memory is freed, so no
//! write through it can follow). A process that unmaps the object stays
//! listed and has nothing to visit. Visiting a mapper takes its
//! address-space lock and looks through its regions for those of the
//! object (`user_memory.denyFileWrites`, `zapFilePages`). One mutex
//! (`mappers_lock`) keeps both lists and every visit: no process is freed
//! while it is visited.
//!
//! ## Cut short
//!
//! A file cut short (`truncate`) first sets the object's size, so that no
//! fault maps a page past the new end any more (the size is looked at
//! under the cache's lock, inside the fault's address-space lock); then
//! the entries of every mapper past the new end are taken out (with a
//! flush); then the cache's pages past it go. A program touching such a
//! page afterwards gets `SIGBUS`, as on Linux.
//!
//! ## Programs that run from it
//!
//! A program's code and data are the cache's pages (`execve` maps its
//! segments from the object, private), so writing the file would change
//! the code of every process that runs it. As on Linux, it cannot be: the
//! object counts who writes the file and who runs it (`writers`, Linux's
//! `i_writecount`). Opening the file for writing (`O_WRONLY`, `O_RDWR`,
//! `O_TRUNC`), `truncate` by its path and a shared mapping that may write
//! count as writers (`startWriting`), refused with `ETXTBSY` while a
//! process runs the file; `execve` denies writers (`denyWriting`), refused
//! with `ETXTBSY` while the file is open for writing. `execve` denies them
//! before it looks at the file's mode and reads it, so what it checks and
//! what it maps are the same bytes. The program file itself stays denied
//! while the process runs it (`Process.exe_object`, inherited by `fork`,
//! given up at the next `execve` and at the end); a script and the
//! dynamic loader only while `execve` reads them, and libraries never (as
//! Linux, which has ignored `MAP_DENYWRITE` since 5.15). Removing or
//! renaming the file is not writing it: a package manager replaces a
//! running program by renaming a new file over it.
//!
//! ## Locking
//!
//! `mappers_lock` (a mutex) is taken without any spinlock held, before an
//! address-space lock. A page fault takes the cache's lock under the
//! address-space lock (`pagecache.mapPage`); it never takes
//! `mappers_lock` or a filesystem's lock, and reading a page in (`fill`)
//! is done with no lock held.

const std = @import("std");
const vfs = @import("vfs.zig");
const pagecache = @import("pagecache.zig");
const core = @import("pagecache_core.zig");
const blockfs = @import("fs/blockfs.zig");
const proc = @import("process.zig");
const heap = @import("heap.zig");
const user_memory = @import("user_memory.zig");
const Mutex = @import("sync/mutex.zig").Mutex;

const PAGE = pagecache.PAGE_SIZE;

pub const IoError = core.IoError;

/// What a filesystem gives a file's object.
pub const Fs = struct {
    /// Fill `buf` (a page) with the file's bytes from `offset`, zeroes past
    /// its end. Sleeps; no lock is held.
    read: *const fn (fo: *FileObject, offset: u64, buf: []u8) IoError!void,
    /// Write `data` to the file at `offset` (inside the object's size,
    /// which may be past the filesystem's: the file grows): a page
    /// written back. Sleeps; no lock is held.
    write: *const fn (fo: *FileObject, offset: u64, data: []const u8) IoError!void,
    /// Write the whole pages `pages`, neighbours, to the file from
    /// `offset` (a page's), as far as the object's size goes: `write` of
    /// many at once. Null: `write` for each.
    write_pages: ?*const fn (fo: *FileObject, offset: u64, pages: []const *const core.Page) IoError!void = null,
    /// The object's last hold went and its pages were written back
    /// (`failed`: some could not be, and are lost now: the filesystem
    /// makes that an error that sticks). With the filesystem's lock held,
    /// if `isIdle(fo, seen)` (not held, and not found and held again since
    /// `seen` was taken: a holder found since may have written to it),
    /// take it out of the list and say true; else say false.
    forget: *const fn (fo: *FileObject, failed: bool, seen: u64) bool,
    /// The file is being read in sequence and its pages `first .. first +
    /// n` are likely next (`pagecache_core.Backing.Ops.ahead`): the
    /// filesystem, which knows where on the device they lie, has those
    /// blocks read ahead (`pagecache.prefetch`), and sets
    /// `FileObject.ahead_end`. Called by the reader, no lock held; it
    /// should not wait for the filesystem's lock. Null: the file's pages
    /// are read ahead as the device sees its blocks read, in the
    /// device's order.
    ahead: ?*const fn (fo: *FileObject, first: u64, n: u64) void = null,
};

/// A file's object (see the top of the file).
pub const FileObject = struct {
    obj: pagecache.Object = undefined,
    volume: core.Volume = .{},
    fs: *const Fs,
    /// The filesystem's node of the file, held while the object is.
    file: vfs.Node,
    /// The filesystem's name for the file (myfs: its inode number), and
    /// its list of objects.
    key: u64,
    next: ?*FileObject = null,
    /// The file's size as the object goes by: set by the filesystem as it
    /// changes, before a page past a new end is taken out (`truncate`).
    /// Larger than the filesystem's own while pages written past its end
    /// are not written back yet (see "Writing" above): then it is the
    /// file's size, which `stat` and every call see.
    size: std.atomic.Value(u64),
    /// When the file was last written through the object and not yet
    /// written back with that time (nanoseconds since 1970; 0: never, or
    /// the time was set since): the file's modification and change time
    /// until then, and what the write-back sets them to. The filesystem's.
    mtime: std.atomic.Value(i64) = .init(0),
    /// The file is gone (its inode freed): pages written back go nowhere.
    /// Set by the filesystem, under its lock.
    gone: bool = false,
    /// Write-backs that failed for want of room on the volume (of the
    /// failed ones: `pagecache.errorCount`), for the error a holder is
    /// told (`ENOSPC`, not `EIO`).
    no_space: std.atomic.Value(u64) = .init(0),
    /// Holds: regions of mappings, and calls using it for a moment
    /// (`holds`). Made more from nothing only under the filesystem's lock,
    /// as it is found. With `LEAVING` set, one of them is the releaser's:
    /// the last hold, handed over by `put` and not yet given up
    /// (`nodeRelease`). The mark is in the count's own word, so whoever
    /// asks who uses the object (`users`) sees the count and the mark as
    /// they were at one moment.
    refs: std.atomic.Value(u32) = .init(1),
    /// How often it was held again from nothing (found while it was being
    /// let go of), for `isIdle`.
    revivals: std.atomic.Value(u64) = .init(0),
    /// Holds given up, waiting for the releaser.
    later: blockfs.Later = .{},
    /// The processes that have mapped it (`mappers_lock`).
    mappers: std.ArrayListUnmanaged(*proc.Process) = .empty,
    /// The filesystem keeps a hold of its own on it, so that its pages
    /// stay from one call to the next and from one open of the file to
    /// the next: the filesystem's, under its lock (see "Files that are
    /// only read" at the top of the file).
    cached: bool = false,
    /// It was mapped shared at some time (a page written back without a
    /// `write`'s time takes the time of its write-back). The
    /// filesystem's, under its lock.
    mapped: bool = false,
    /// Where the file is read in sequence (`Fs.ahead`): the file's own
    /// read-ahead, by its pages, wherever its blocks are on the device.
    ra: core.Readahead = .{},
    /// The pages before this one have had their blocks read ahead, or
    /// asked for: a page filled below it finds its block ready, and its
    /// read says nothing to the device's own look for sequences.
    ahead_end: std.atomic.Value(u64) = .init(0),
    /// Who may write the file and who runs it, as Linux's `i_writecount`
    /// (see "Programs that run from it" at the top of the file): above 0,
    /// how many write it (open files that may, shared mappings that may);
    /// below 0, how many deny that (processes that run it, and `execve`s
    /// reading it). Each of them holds the object too.
    writers: std.atomic.Value(i32) = .init(0),
};

/// The mappers of every object, and each process's objects
/// (`UserMemory.file_maps`).
var mappers_lock: Mutex = .{};

/// A new object for the file `file` (held for it), called `key` by its
/// filesystem, `size` bytes now, held once by the caller. Null without
/// memory.
pub fn create(fs: *const Fs, file: *const vfs.Node, key: u64, size: u64) ?*FileObject {
    const fo = heap.allocator.create(FileObject) catch return null;
    fo.* = .{ .fs = fs, .file = file.*, .key = key, .size = .init(size) };
    fo.obj = .{ .backing = .{ .ctx = fo, .ops = &backing_ops }, .volume = &fo.volume, .by_writers = false, .is_file = true, .runs_here = true, .readahead = &fo.ra };
    vfs.retain(&fo.file);
    return fo;
}

/// The node a region of a shared mapping of `fo` keeps (`vm_regions.Backing`).
pub fn node(fo: *FileObject) vfs.Node {
    return .{ .size = 0, .ctx = @intFromPtr(fo), .ops = &ops };
}

/// The object behind `n`, if it is one.
pub fn of(n: *const vfs.Node) ?*FileObject {
    return if (n.ops == &ops) @ptrFromInt(n.ctx) else null;
}

/// Whether a node with the operations at `ops_addr` is an object's (a
/// region's `Backing.file[2]`).
pub fn isObjectNode(ops_addr: u64) bool {
    return ops_addr == @intFromPtr(&ops);
}

/// One more hold on `fo`, by a holder that has one or with the
/// filesystem's lock held (found in its list).
pub fn get(fo: *FileObject) void {
    if (fo.refs.fetchAdd(1, .acq_rel) & HOLDS == 0) _ = fo.revivals.fetchAdd(1, .acq_rel);
}

/// In `FileObject.refs`: one of the holds counted is the releaser's (the
/// object is on its way out, unless it is found and held again).
const LEAVING: u32 = 1 << 31;
/// In `FileObject.refs`: the holds.
const HOLDS: u32 = LEAVING - 1;

/// The holds on `fo` now, the releaser's too.
pub fn holds(fo: *const FileObject) u32 {
    return fo.refs.load(.acquire) & HOLDS;
}

/// The holds on `fo` now that somebody uses it by: not the one the
/// releaser has yet to give up, which is nobody's any more. (The
/// filesystem's own, `cached`, is among them.)
pub fn users(fo: *const FileObject) u32 {
    const refs = fo.refs.load(.acquire);
    return (refs & HOLDS) -| (refs >> 31);
}

/// For `Fs.forget`, with the filesystem's lock held: nobody holds `fo`,
/// and nobody found it and held it again since its last hold went (and
/// `seen` was taken), so nothing was written to it since it was written
/// back.
pub fn isIdle(fo: *FileObject, seen: u64) bool {
    return holds(fo) == 0 and fo.revivals.load(.acquire) == seen;
}

/// Give up a hold on `fo`, from anywhere. Any hold but the last is
/// counted down here; the last goes through the releaser, which writes
/// the object back and lets it go (`nodeRelease`): it stays counted until
/// then (the object is not freed under whoever finds it meanwhile), and
/// is marked as nobody's (`LEAVING`) in the same step, so the object does
/// not look used for it (`users`). Only one hold is ever the releaser's:
/// a holder that finds the count at one has the only hold, and while the
/// releaser has one, no other holder finds it so. An object its
/// filesystem caches (`cached`) is never at its last hold in a call, so a
/// `read` wakes no thread.
pub fn put(fo: *FileObject) void {
    var have = fo.refs.load(.acquire);
    while (true) {
        const next = if (have & HOLDS > 1) have - 1 else have | LEAVING;
        have = fo.refs.cmpxchgWeak(have, next, .acq_rel, .acquire) orelse {
            if (next & HOLDS == have & HOLDS) blockfs.releaseLater(&fo.later, node(fo));
            return;
        };
    }
}

const ops: vfs.Ops = .{
    .read = nodeRead,
    .size = nodeSize,
    .retain = nodeRetain,
    .release = nodeRelease,
    .hold_map = holdMap,
    .sync = nodeSync,
};

fn nodeRead(n: *const vfs.Node, offset: u64, buf: []u8) usize {
    return pagecache.read(&of(n).?.obj, offset, buf) catch 0;
}

fn nodeSize(n: *const vfs.Node) u64 {
    return of(n).?.size.load(.acquire);
}

fn nodeRetain(n: *const vfs.Node) void {
    get(of(n).?);
}

/// The releaser gives up a hold (`put`, `holdMap`): the last one writes the
/// object back and lets it go, unless the filesystem found it again.
/// Only from the releaser (or `blockfs.drainLater`), one at a time.
fn nodeRelease(n: *const vfs.Node) void {
    const fo = of(n).?;
    // The hold handed over is given up: counted down, and the mark of it
    // gone, in one step.
    var have = fo.refs.load(.acquire);
    while (true) {
        have = fo.refs.cmpxchgWeak(have, (have & HOLDS) - 1, .acq_rel, .acquire) orelse break;
    }
    if (have & HOLDS != 1) return;
    // Held again after this (and let go of again: the releaser comes back
    // for it), it is not to be freed by this call.
    const seen = fo.revivals.load(.acquire);
    // (By a syncer: this may be an unmount's system call, `drainLater`.)
    pagecache.syncAway(&fo.obj) catch {};
    if (!fo.fs.forget(fo, pagecache.hasError(&fo.obj), seen)) return; // held again
    // Nothing reaches it now: no region (no hold), not in the list.
    {
        mappers_lock.lock();
        defer mappers_lock.unlock();
        for (fo.mappers.items) |p| removeFrom(&p.mem.file_maps, fo);
        fo.mappers.deinit(heap.allocator);
    }
    pagecache.discard(&fo.obj);
    vfs.release(&fo.file);
    heap.allocator.destroy(fo);
}

fn removeFrom(list: *std.ArrayListUnmanaged(*FileObject), fo: *FileObject) void {
    for (list.items, 0..) |x, i| if (x == fo) {
        _ = list.swapRemove(i);
        return;
    };
}

/// A region of a mapping comes or goes: a hold; given up by the releaser,
/// since a region goes under its address-space lock. A shared one that
/// may write is one of the file's writers too, as long as it is there
/// (`writers`): it was made from a descriptor open for writing, which is
/// one already, so nothing runs the file and it cannot be refused.
fn holdMap(n: *const vfs.Node, take: bool, may_write: bool) void {
    const fo = of(n).?;
    if (take) {
        get(fo);
        if (may_write) _ = fo.writers.fetchAdd(1, .acq_rel);
    } else {
        if (may_write) _ = fo.writers.fetchSub(1, .acq_rel);
        put(fo);
    }
}

// Writers and the programs that run from it (see the top of the file)

/// One more writer of `fo`'s file, which the caller holds: `TextBusy`
/// (`ETXTBSY`) while a program runs from it. Linux's `get_write_access`.
pub fn startWriting(fo: *FileObject) error{TextBusy}!void {
    var have = fo.writers.load(.acquire);
    while (true) {
        if (have < 0) return error.TextBusy;
        have = fo.writers.cmpxchgWeak(have, have + 1, .acq_rel, .acquire) orelse return;
    }
}

/// A writer of `fo`'s file is done (`startWriting`).
pub fn stopWriting(fo: *FileObject) void {
    _ = fo.writers.fetchSub(1, .acq_rel);
}

/// No writer of `fo`'s file from now on, until `allowWriting`: `TextBusy`
/// (`ETXTBSY`) if it has one now. Linux's `deny_write_access`.
pub fn denyWriting(fo: *FileObject) error{TextBusy}!void {
    var have = fo.writers.load(.acquire);
    while (true) {
        if (have > 0) return error.TextBusy;
        have = fo.writers.cmpxchgWeak(have, have - 1, .acq_rel, .acquire) orelse return;
    }
}

/// One more denial of writers of `fo`'s file, by a caller that holds one
/// already (so there is no writer, and none can come): never refused.
pub fn denyWritingAgain(fo: *FileObject) void {
    _ = fo.writers.fetchSub(1, .acq_rel);
}

/// A denial of `denyWriting` given up.
pub fn allowWriting(fo: *FileObject) void {
    _ = fo.writers.fetchAdd(1, .acq_rel);
}

/// The object of the file of `file_node` held, with the caller one of its
/// writers (`startWriting`): what an open file that may write keeps (and
/// `truncate` by a path for the moment it takes). Null for a file that has
/// no object (one that is not on a disk), whose pages no program runs.
pub fn writerOf(file_node: *const vfs.Node) error{ TextBusy, OutOfMemory }!?*FileObject {
    const find = file_node.ops.file_object orelse return null;
    const n = find(file_node) catch |e| return switch (e) {
        // (What the filesystem says when the object could not be made.)
        error.NoSpace => error.OutOfMemory,
        // (The volume failed: the open goes on, as it would have.)
        else => null,
    };
    const fo = of(&n).?;
    startWriting(fo) catch |e| {
        put(fo);
        return e;
    };
    return fo;
}

/// Give up what `writerOf` gave.
pub fn putWriter(fo: *FileObject) void {
    stopWriting(fo);
    put(fo);
}

/// `msync(MS_SYNC)`, and `fsync` through the object: its dirty pages
/// written back to the file, then the file put on the medium (its
/// filesystem's `sync`: for myfs, a commit).
fn nodeSync(n: *const vfs.Node, data_only: bool) vfs.Error!void {
    return syncObject(of(n).?, data_only);
}

/// `nodeSync`: for `msync(MS_SYNC)`.
pub fn syncObject(fo: *FileObject, data_only: bool) vfs.Error!void {
    const written = pagecache.syncAway(&fo.obj);
    try vfs.sync(&fo.file, data_only);
    written catch return error.Io;
}

/// Write the object's dirty pages back to the file (not on the medium yet:
/// the filesystem's commit does that). `error.Io` if any could not be.
/// By a syncer thread (`pagecache.syncAway`): the callers are deep in a
/// system call already, and a page's write-back is deep in its
/// filesystem.
pub fn writeBack(fo: *FileObject) vfs.Error!void {
    pagecache.syncAway(&fo.obj) catch return error.Io;
}

// The object as the cache sees it

const backing_ops: core.Backing.Ops = .{ .read_page = readPage, .write_page = writePage, .write_pages = writePages, .size = backingSize, .unmap = unmapPage, .ahead = aheadPages };

fn aheadPages(ctx: *anyopaque, first: u64, n: u64) void {
    const fo = objectOf(ctx);
    if (fo.fs.ahead) |f| f(fo, first, n);
}

fn objectOf(ctx: *anyopaque) *FileObject {
    return @ptrCast(@alignCast(ctx));
}

fn readPage(ctx: *anyopaque, index: u64, page: *core.Page) IoError!void {
    const fo = objectOf(ctx);
    return fo.fs.read(fo, index * PAGE, page);
}

/// A dirty page written back: first no entry may write it any more (the
/// rule at the top), then its part inside the file is written.
fn writePage(ctx: *anyopaque, index: u64, page: *const core.Page) IoError!void {
    const fo = objectOf(ctx);
    denyWrites(fo, index * PAGE);
    const size = fo.size.load(.acquire);
    const at = index * PAGE;
    if (at >= size) return; // cut short meanwhile: nothing of it is the file's
    const n: usize = @intCast(@min(PAGE, size - at));
    return fo.fs.write(fo, at, page[0..n]);
}

/// Neighbouring dirty pages written back as one call into the
/// filesystem (`Fs.write_pages`, else a page at a time): one walk of its
/// structures for all of them (a page at a time, a 64 MiB file took nine
/// times as long to write back into myfs, measured 2026-12-01). On the
/// thread that writes back (`pagecache_core.Object.runs_here`).
fn writePages(ctx: *anyopaque, first: u64, pages: []const *const core.Page) IoError!void {
    const fo = objectOf(ctx);
    for (pages, 0..) |_, i| denyWrites(fo, (first + i) * PAGE);
    const size = fo.size.load(.acquire);
    if (first * PAGE >= size) return;
    const f = fo.fs.write_pages orelse {
        for (pages, 0..) |p, i| try writePage(ctx, first + i, p);
        return;
    };
    return f(fo, first * PAGE, pages);
}

fn backingSize(ctx: *anyopaque) u64 {
    return objectOf(ctx).size.load(.acquire);
}

// Mappers

/// `p` maps `fo` (`mmap`, and `fork` for a child before it runs).
pub fn addMapper(fo: *FileObject, p: *proc.Process) error{OutOfMemory}!void {
    mappers_lock.lock();
    defer mappers_lock.unlock();
    // Whether it is one already, by the process's list, which has the
    // object exactly when the object's has the process: a few objects a
    // process maps, where a library's object has every process that runs
    // a program using it.
    for (p.mem.file_maps.items) |x| if (x == fo) return;
    try fo.mappers.ensureUnusedCapacity(heap.allocator, 1);
    try p.mem.file_maps.ensureUnusedCapacity(heap.allocator, 1);
    fo.mappers.appendAssumeCapacity(p);
    p.mem.file_maps.appendAssumeCapacity(fo);
}

/// A child made by `fork`, before it runs: a mapper of every object its
/// regions map (`OutOfMemory`: of none, and it is not to run).
pub fn addChild(child: *proc.Process) error{OutOfMemory}!void {
    // (Nothing else uses the child's regions yet: no lock.)
    for (child.mem.regions.items()) |r| {
        if (!r.hasOffset()) continue; // a shared mapping, or a private one of an object
        const fo = of(&user_memory.nodeOfBacking(r.backing)) orelse continue;
        addMapper(fo, child) catch |e| {
            forgetProcess(child);
            return e;
        };
    }
}

/// `p` ends (its other threads gone, its memory not yet freed) or a child
/// that was never to run is let go of: a mapper of nothing any more.
pub fn forgetProcess(p: *proc.Process) void {
    mappers_lock.lock();
    defer mappers_lock.unlock();
    for (p.mem.file_maps.items) |fo| {
        for (fo.mappers.items, 0..) |x, i| if (x == p) {
            _ = fo.mappers.swapRemove(i);
            break;
        };
    }
    p.mem.file_maps.deinit(heap.allocator);
    p.mem.file_maps = .empty;
}

/// No entry of any mapper may write the page at `offset` of `fo` once
/// this returns (`writePage`).
fn denyWrites(fo: *FileObject, offset: u64) void {
    mappers_lock.lock();
    defer mappers_lock.unlock();
    for (fo.mappers.items) |p| user_memory.denyFileWrites(p, @intFromPtr(fo), offset);
}

/// The cache wants the page `index` back (`pagecache_core.unmapOne`: it is
/// clean, and pinned): out of every mapper's page tables, unless one of
/// them used it since this was last asked. A write that comes meanwhile
/// has made the page dirty first (the rule above), and the cache then
/// keeps it; a touch after faults, and maps it again or reads it anew.
fn unmapPage(ctx: *anyopaque, index: u64) core.Unmapped {
    const fo = objectOf(ctx);
    const offset = index * PAGE;
    mappers_lock.lock();
    defer mappers_lock.unlock();
    var used = false;
    for (fo.mappers.items) |p| {
        if (user_memory.fileUsed(p, @intFromPtr(fo), offset)) used = true;
    }
    if (used) return .referenced;
    for (fo.mappers.items) |p| user_memory.zapFilePage(p, @intFromPtr(fo), offset);
    return .gone;
}

/// `fo`'s file is cut short to `size`: no fault maps a page past it from
/// now on, and the entries of every mapper past it are taken out. The
/// filesystem then shortens the file and the cache (`truncate`).
pub fn shrink(fo: *FileObject, size: u64) void {
    fo.size.store(size, .release);
    mappers_lock.lock();
    defer mappers_lock.unlock();
    const from = std.mem.alignForward(u64, size, PAGE);
    for (fo.mappers.items) |p| user_memory.zapFilePages(p, @intFromPtr(fo), from);
}

// For the page fault (`user_memory.handleFault`)

/// The page at `offset` of `fo` for a page-table entry, one more owner of
/// it (dirty if `write`); null if it is to be read first (`fill`).
pub fn mapPage(fo: *FileObject, offset: u64, writing: bool) pagecache.MapError!?u64 {
    return pagecache.mapPage(&fo.obj, offset / PAGE, writing);
}

/// A read-only entry of the page `page` at `offset` is to become writable:
/// dirty from now on. `PastEnd` if it is past the end now.
pub fn markWrite(fo: *FileObject, offset: u64, page: u64) error{PastEnd}!void {
    return pagecache.markMappedWrite(&fo.obj, offset / PAGE, page);
}

/// Have the page at `offset` of `fo` in the cache (sleeps; no lock held).
pub fn fill(fo: *FileObject, offset: u64) error{ PastEnd, OutOfMemory }!void {
    if (offset >= fo.size.load(.acquire)) return error.PastEnd;
    pagecache.fill(&fo.obj, offset / PAGE) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.PastEnd, // the file could not be read: `SIGBUS`
    };
}
