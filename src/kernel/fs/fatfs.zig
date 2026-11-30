//! FAT32 volumes mounted in the VFS, read-only: the reader of `fat32.zig`
//! on a block device of the registry, behind a `vfs.Fs`.
//!
//! `mount` opens the volume on a registered device (`nvme0n1p2`) and puts
//! it at a directory; `unmount` takes it away again when no file of it is
//! open. Both are what `mount(2)` and `umount2(2)` do (`syscall.zig`).
//! Mounts and unmounts are made one at a time (`table_lock`); paths are
//! walked meanwhile (the VFS pins a mount while a call uses it).
//!
//! Each volume has a mutex around its reader: the reader's buffers are the
//! volume's, and reading the disk sleeps, so it is a mutex, not a
//! spinlock. A file looked up is a small block of the heap (`File`) that
//! the node points at, counted: every descriptor and `dup` of it holds it,
//! and the volume counts the files of it that are held (`open`), which is
//! what makes it busy. The inode number of a file is where its directory
//! entry is on the volume, so it is the same each time the file is looked
//! up.
//!
//! What a volume cannot do, it says: every change is `EROFS` (the `Fs`
//! has no functions that change it), and a file of it cannot be mapped
//! (`ENODEV`: a page fault cannot read a disk). Files are `rwxr-xr-x`, as
//! Linux shows a FAT volume by default, without the write bits when they
//! have the read-only attribute; directories `rwxr-xr-x`.

const std = @import("std");
const fat32 = @import("fat32.zig");
const vfs = @import("../vfs.zig");
const blk = @import("../block/device.zig");
const registry = @import("../block/registry.zig");
const heap = @import("../heap.zig");
const Mutex = @import("../sync/mutex.zig").Mutex;

const log = std.log.scoped(.fat);

/// A volume, mounted.
const Volume = struct {
    vol: fat32.Volume,
    /// Around `vol`: one call in the reader at a time.
    lock: Mutex = .{},
    /// Files of it held by nodes.
    open: std.atomic.Value(u32) = .init(0),
    dev: *const blk.Device,
    /// Where it is mounted (the VFS keeps a pointer to it).
    path: []u8,
};

/// A file of a volume, as a node holds it.
const File = struct {
    volume: *Volume,
    refs: std.atomic.Value(u32) = .init(1),
    first_cluster: u32,
    size: u32,
    attributes: u8,
    mtime: i64,
    ctime: i64,
    atime: i64,
};

/// The volumes mounted, and the lock that makes one mount or unmount at
/// a time (opening a volume reads the disk: a mutex).
var table_lock: Mutex = .{};
var volumes: [vfs.MAX_MOUNTS]?*Volume = @splat(null);

pub const MountError = error{
    /// No block device of that name.
    NoDevice,
    /// The device, or the directory, has a filesystem mounted already.
    Busy,
    /// Not a FAT32 volume, or a damaged one (`fat32.OpenError`, logged).
    NotFat32,
    /// The device failed a read.
    Io,
    OutOfMemory,
    /// The mount table is full.
    TooManyMounts,
};

/// Mount the FAT32 volume on the block device `device` at `path` (an
/// absolute, normalized path of a directory: the caller has checked).
pub fn mount(device: []const u8, path: []const u8) MountError!void {
    const dev = registry.find(device) orelse return error.NoDevice;
    table_lock.lock();
    defer table_lock.unlock();
    var free: ?*?*Volume = null;
    for (&volumes) |*slot| {
        if (slot.*) |v| {
            if (v.dev == dev) return error.Busy;
        } else if (free == null) free = slot;
    }
    if (vfs.isMountPoint(path)) return error.Busy;
    const slot = free orelse return error.TooManyMounts;

    const v = try heap.allocator.create(Volume);
    errdefer heap.allocator.destroy(v);
    v.path = try heap.allocator.dupe(u8, path);
    errdefer heap.allocator.free(v.path);
    v.dev = dev;
    v.lock = .{};
    v.open = .init(0);
    v.vol.open(.{ .ctx = dev, .block_size = dev.block_size, .blocks = dev.blocks, .read = diskRead }) catch |e| {
        log.warn("{s}: not mounted: {s}", .{ device, @errorName(e) });
        return if (e == error.Io) error.Io else error.NotFat32;
    };
    try vfs.mount(v.path, fsOf(v));
    slot.* = v;
    const fv = &v.vol;
    log.info("{s}: FAT32 mounted read-only at {s}: {d} clusters of {d} bytes{s}{s}", .{
        device,                                                           v.path, fv.cluster_count, fv.cluster_bytes,
        if (fv.backup_matches == false) ", the backup boot sector differs" else "", if (fv.dirty) ", not cleanly unmounted last time" else "",
    });
}

pub const UnmountError = error{ NotMounted, Busy };

/// Unmount the volume `mount` put at `path`: `error.Busy` while a file of
/// it is open or a call is in it. Filesystems the kernel mounted itself
/// (the root, `/tmp`) are not this module's: `error.NotMounted`.
pub fn unmount(path: []const u8) UnmountError!void {
    table_lock.lock();
    defer table_lock.unlock();
    for (&volumes) |*slot| {
        const v = slot.* orelse continue;
        if (!std.mem.eql(u8, v.path, path)) continue;
        _ = vfs.unmount(path) catch |e| return switch (e) {
            error.Busy => error.Busy,
            error.NotMounted => error.NotMounted,
        };
        slot.* = null;
        log.info("{s}: unmounted from {s}", .{ v.dev.name, v.path });
        heap.allocator.free(v.path);
        heap.allocator.destroy(v);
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

fn diskRead(ctx: *const anyopaque, lba: u64, count: u32, buf: []u8) error{Io}!void {
    const dev: *const blk.Device = @ptrCast(@alignCast(ctx));
    dev.read(lba, count, buf) catch return error.Io;
}

fn fsOf(v: *Volume) vfs.Fs {
    return .{ .ctx = v, .lookup = lookup, .is_dir = isDir, .next = next, .mode_of = modeOf, .busy = busy };
}

fn volumeOf(ctx: *anyopaque) *Volume {
    return @ptrCast(@alignCast(ctx));
}

const ops: vfs.Ops = .{
    .read = read,
    .read_checked = readChecked,
    .meta = meta,
    .retain = retain,
    .release = release,
};

/// `vfs.Fs.lookup`: a node for the file at `path`, or null if there is
/// none, it is a directory, or the volume cannot say (a read failed, or
/// what is on it is damaged: then `ENOENT`).
fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
    const v = volumeOf(ctx);
    v.lock.lock();
    defer v.lock.unlock();
    var e: fat32.Entry = undefined;
    v.vol.lookupInto(path, &e) catch return null;
    if (e.kind != .file) return null;
    const f = heap.allocator.create(File) catch return null;
    f.* = .{ .volume = v, .first_cluster = e.first_cluster, .size = e.size, .attributes = e.attributes, .mtime = e.mtime, .ctime = e.ctime, .atime = e.atime };
    _ = v.open.fetchAdd(1, .monotonic);
    return .{ .size = e.size, .ctx = @intFromPtr(f), .ops = &ops, .ino = e.location };
}

fn isDir(ctx: *anyopaque, path: []const u8) bool {
    const v = volumeOf(ctx);
    v.lock.lock();
    defer v.lock.unlock();
    var e: fat32.Entry = undefined;
    v.vol.lookupInto(path, &e) catch return false;
    return e.kind == .directory;
}

/// `vfs.Fs.next`: the cookie is the reader's (the next directory entry to
/// look at).
fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    const v = volumeOf(ctx);
    v.lock.lock();
    defer v.lock.unlock();
    var e: fat32.Entry = undefined;
    v.vol.lookupInto(dir, &e) catch return null;
    if (e.kind != .directory) return null;
    if (!(v.vol.nextEntryInto(e.first_cluster, cookie, name_buf, &e) catch return null)) return null;
    return .{ .name = e.name, .kind = if (e.kind == .directory) .directory else .file };
}

const MODE = 0o755;

fn modeFor(attributes: u8) u16 {
    return if (attributes & fat32.ATTR.READ_ONLY != 0 and attributes & fat32.ATTR.DIRECTORY == 0) MODE & ~@as(u16, 0o222) else MODE;
}

fn modeOf(ctx: *anyopaque, path: []const u8) ?u16 {
    const v = volumeOf(ctx);
    v.lock.lock();
    defer v.lock.unlock();
    var e: fat32.Entry = undefined;
    v.vol.lookupInto(path, &e) catch return null;
    return modeFor(e.attributes);
}

fn busy(ctx: *anyopaque) bool {
    return volumeOf(ctx).open.load(.acquire) != 0;
}

fn fileOf(node: *const vfs.Node) *File {
    return @ptrFromInt(node.ctx);
}

/// `vfs.Ops.read_checked`: a damaged file is an I/O error, as Linux says.
fn readChecked(node: *const vfs.Node, offset: u64, buf: []u8) vfs.Error!usize {
    const f = fileOf(node);
    const v = f.volume;
    v.lock.lock();
    defer v.lock.unlock();
    return v.vol.read(f.first_cluster, f.size, offset, buf) catch error.Io;
}

fn read(node: *const vfs.Node, offset: u64, buf: []u8) usize {
    return readChecked(node, offset, buf) catch 0;
}

fn meta(node: *const vfs.Node) vfs.Meta {
    const f = fileOf(node);
    return .{ .atime = f.atime, .mtime = f.mtime, .ctime = f.ctime, .nlink = 1, .mode = modeFor(f.attributes) };
}

fn retain(node: *const vfs.Node) void {
    _ = fileOf(node).refs.fetchAdd(1, .monotonic);
}

fn release(node: *const vfs.Node) void {
    const f = fileOf(node);
    if (f.refs.fetchSub(1, .acq_rel) != 1) return;
    const v = f.volume;
    heap.allocator.destroy(f);
    _ = v.open.fetchSub(1, .release);
}
