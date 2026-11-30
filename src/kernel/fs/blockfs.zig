//! What the filesystems on block devices share once they are mounted
//! (FAT32, `fatfs.zig`; EROFS, `erofsfs.zig`; myfs, `myfsfs.zig`): one table of the volumes
//! `mount(2)` has put at directories, mounting and unmounting, and the
//! counting of the files of a volume that nodes hold, which is what makes
//! a volume busy; and, for those that read and write through the page
//! cache (myfs, FAT32), a partition's cached pages as a block device
//! (`Cached`) with the thread that waits for the disk on their behalf
//! (`startReader`).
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
const heap = @import("../heap.zig");
const Mutex = @import("../sync/mutex.zig").Mutex;
const SpinLock = @import("../sync/spinlock.zig").SpinLock;
const WaitQueue = @import("../sync/wait_queue.zig").WaitQueue;
const pagecache = @import("../pagecache.zig");
const thread = @import("../thread.zig");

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
    const dev = registry.find(device) orelse return error.NoDevice;
    return mountDevice(dev, device, path, read_only, open, fsOf);
}

/// `mount` of a device that need not be in the registry (a test's, or
/// one recorded): it must stay where it is while it is mounted.
pub fn mountDevice(dev: *const blk.Device, device: []const u8, path: []const u8, read_only: bool, open: Open, fsOf: *const fn (m: *Mounted) vfs.Fs) MountError!void {
    table_lock.lock();
    defer table_lock.unlock();
    var free: ?*?*Mounted = null;
    for (&volumes) |*slot| {
        if (slot.*) |m| {
            if (m.dev == dev) return error.Busy;
        } else if (free == null) free = slot;
    }
    if (vfs.isMountPoint(path)) return error.Busy;
    const slot = free orelse return error.TooManyMounts;
    const own_path = try heap.allocator.dupe(u8, path);
    errdefer heap.allocator.free(own_path);
    const m = try open(dev, device, read_only);
    errdefer m.destroy(m);
    m.path = own_path;
    try install(slot, m, fsOf, device, read_only);
}

/// The volume `m`, opened, put in the VFS and the table. Not inlined: its
/// `vfs.Fs` and its log line would be in `mountDevice`'s frame, under
/// which the volume is read (deep, on a kernel stack).
noinline fn install(slot: *?*Mounted, m: *Mounted, fsOf: *const fn (m: *Mounted) vfs.Fs, device: []const u8, read_only: bool) MountError!void {
    try vfs.mount(m.path, fsOf(m));
    slot.* = m;
    log.info("{s}: mounted {s} at {s}", .{ device, if (read_only) "read-only" else "read-write", m.path });
}

pub const UnmountError = error{ NotMounted, Busy };

/// Unmount the volume `mount` put at `path`: `error.Busy` while a file of
/// it is open or a call is in it. Filesystems the kernel mounted itself
/// (the root, `/tmp`) are not this module's: `error.NotMounted`.
pub fn unmount(path: []const u8) UnmountError!void {
    table_lock.lock();
    defer table_lock.unlock();
    for (&volumes) |*slot| {
        const m = slot.* orelse continue;
        if (!std.mem.eql(u8, m.path, path)) continue;
        _ = vfs.unmount(path) catch |e| return switch (e) {
            error.Busy => error.Busy,
            error.NotMounted => error.NotMounted,
        };
        slot.* = null;
        log.info("{s}: unmounted from {s}", .{ m.dev.name, m.path });
        heap.allocator.free(m.path);
        m.destroy(m);
        return;
    }
    return error.NotMounted;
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

pub fn diskFlush(ctx: *const anyopaque) error{Io}!void {
    const dev: *const blk.Device = @ptrCast(@alignCast(ctx));
    dev.flush() catch return error.Io;
}

// ---------------------------------------------------------------------
// A partition through the page cache

/// A partition's cached pages as a block device for a filesystem (myfs,
/// FAT32): its blocks are the cache's pages of the partition
/// (`pagecache.openDevice`), and its flush the cache's `sync` of it,
/// which writes back every page dirtied before it and then flushes the
/// device. A block the cache does not have is read by the reader thread
/// (`startReader`), which waits for the device on a stack of its own: a
/// filesystem reaches here below a path walk, the VFS and its own
/// structures, and the driver's wait below that is more than a kernel
/// stack has room for. A write that covers part of a page not cached has
/// the page read in that way first, for the same reason; and with
/// `sync_elsewhere` (FAT32, which flushes below a path walk too) so is
/// the flush.
pub const Cached = struct {
    inner: *const blk.Device,
    obj: *pagecache.Object,
    sync_elsewhere: bool = false,

    const dev_ops: blk.Ops = .{ .read = devRead, .write = devWrite, .flush = devFlush };
    const read_only_ops: blk.Ops = .{ .read = devRead, .flush = devFlush };

    pub fn device(c: *Cached, read_only: bool) blk.Device {
        return .{ .name = c.inner.name, .block_size = c.inner.block_size, .blocks = c.inner.blocks, .ctx = c, .ops = if (read_only) &read_only_ops else &dev_ops };
    }

    fn of(ctx: *anyopaque) *Cached {
        return @ptrCast(@alignCast(ctx));
    }

    /// From memory, a page at a time, as far as the cache has them; the
    /// rest by the reader.
    fn devRead(ctx: *anyopaque, lba: u64, _: u32, buf: []u8) blk.Error!void {
        const c = of(ctx);
        const offset = lba * c.inner.block_size;
        var done: usize = 0;
        while (done < buf.len) {
            const at = offset + done;
            const n: usize = @intCast(@min(buf.len - done, pagecache.PAGE_SIZE - at % pagecache.PAGE_SIZE));
            if (!pagecache.readCached(c.obj, at, buf[done..][0..n])) return readElsewhere(c.obj, at, buf[done..]);
            done += n;
        }
    }

    fn devWrite(ctx: *anyopaque, lba: u64, _: u32, data: []const u8) blk.Error!void {
        const c = of(ctx);
        const offset = lba * c.inner.block_size;
        const page = pagecache.PAGE_SIZE;
        // The pages at either end, if the write covers them only in part.
        const end = offset + data.len;
        if (offset % page != 0) try cachePage(c.obj, offset - offset % page);
        if (end % page != 0) try cachePage(c.obj, end - end % page);
        const n = pagecache.write(c.obj, offset, data) catch return error.Io;
        if (n != data.len) return error.Io;
    }

    /// Everything written before is on the medium: the cache's `sync`,
    /// which also says `error.Io` while the object has a sticky error (a
    /// page whose write-back failed, a flush that failed).
    fn devFlush(ctx: *anyopaque) blk.Error!void {
        const c = of(ctx);
        if (c.sync_elsewhere) return syncElsewhere(c.obj);
        pagecache.sync(c.obj) catch return error.Io;
    }
};

/// The page at `offset` (a page's start) of `o` in the cache, read by the
/// reader if it is not there, so that a write to part of it does not read
/// it on the writer's stack. Past the object's end there is nothing to
/// read.
fn cachePage(o: *pagecache.Object, offset: u64) blk.Error!void {
    var one: [1]u8 = undefined;
    if (offset >= o.size() or pagecache.readCached(o, offset, &one)) return;
    return readElsewhere(o, offset, &one);
}

/// What a thread waits for the reader to do.
const Request = struct {
    kind: enum { read, sync },
    obj: *pagecache.Object,
    offset: u64 = 0,
    buf: []u8 = &.{},
    failed: bool = false,
    done: bool = false,
    next: ?*Request = null,
};

/// The reader's queue (first in, first out), and what both sides wait
/// on; a spinlock of the default rank, only for the queues.
var read_lock: SpinLock = .{};
var read_work: WaitQueue = .{};
var read_done: WaitQueue = .{};
var read_head: ?*Request = null;
var read_tail: ?*Request = null;
var reader_running = false;
var reader_lock: Mutex = .{};
var reader_started = false;

/// The reader, made with the first volume mounted (before it is read) and
/// kept.
pub fn startReader() void {
    reader_lock.lock();
    defer reader_lock.unlock();
    if (reader_started) return;
    reader_started = true;
    if (thread.spawn(reader, null)) |_| {
        @atomicStore(bool, &reader_running, true, .release);
    } else |_| log.warn("no reader thread: blocks are read on the stack of whoever asks", .{});
}

/// Have the reader read `buf` from `o` at `offset`, and wait for it. If
/// there is no reader (the thread could not be made), read here.
fn readElsewhere(o: *pagecache.Object, offset: u64, buf: []u8) blk.Error!void {
    var req: Request = .{ .kind = .read, .obj = o, .offset = offset, .buf = buf };
    return elsewhere(&req);
}

/// Have the reader sync `o` (`pagecache.sync`), and wait for it.
fn syncElsewhere(o: *pagecache.Object) blk.Error!void {
    var req: Request = .{ .kind = .sync, .obj = o };
    return elsewhere(&req);
}

fn elsewhere(req: *Request) blk.Error!void {
    if (!@atomicLoad(bool, &reader_running, .acquire)) {
        if (!serve(req)) return error.Io;
        return;
    }
    const held = read_lock.acquire();
    defer read_lock.release(held);
    if (read_tail) |t| t.next = req else read_head = req;
    read_tail = req;
    _ = read_work.wakeAll();
    while (!req.done) read_done.wait(&read_lock);
    if (req.failed) return error.Io;
}

/// Do what `req` asks; false if it failed.
fn serve(req: *Request) bool {
    return switch (req.kind) {
        .read => if (pagecache.read(req.obj, req.offset, req.buf)) |n| n == req.buf.len else |_| false,
        .sync => if (pagecache.sync(req.obj)) |_| true else |_| false,
    };
}

/// The reader: blocks the cache does not have, read through it, and
/// syncs, on a stack nothing else is on, for threads that wait deep on
/// theirs.
fn reader() void {
    while (true) {
        const req = blk: {
            const held = read_lock.acquire();
            defer read_lock.release(held);
            while (read_head == null) read_work.wait(&read_lock);
            const r = read_head.?;
            read_head = r.next;
            if (read_head == null) read_tail = null;
            break :blk r;
        };
        const ok = serve(req);
        const held = read_lock.acquire();
        defer read_lock.release(held);
        req.failed = !ok;
        req.done = true;
        _ = read_done.wakeAll();
    }
}

/// The files of type `F` that nodes hold, counted: `F` has a `mounted`
/// field (its volume's) and `refs` (an atomic count, 1 when made).
pub fn Files(comptime F: type) type {
    return struct {
        /// A new file of the volume `m`, held once (by the node it is
        /// for); null without memory. The caller fills in the rest.
        pub fn make(m: *Mounted) ?*F {
            const f = heap.allocator.create(F) catch return null;
            f.mounted = m;
            f.refs = .init(1);
            _ = m.open.fetchAdd(1, .monotonic);
            return f;
        }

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
            _ = m.open.fetchSub(1, .release);
        }
    };
}
