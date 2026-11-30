//! FAT32 volumes mounted in the VFS, read-only: the reader of `fat32.zig`
//! on a block device of the registry, behind a `vfs.Fs`.
//!
//! `mount` opens the volume on a registered device (`nvme0n1p2`) and puts
//! it at a directory; `unmount` takes it away again when no file of it is
//! open. Both are what `mount(2)` and `umount2(2)` do (`syscall.zig`);
//! the table of mounted volumes, and the counting of the files of one
//! that are held (which is what makes it busy), are `blockfs.zig`'s,
//! shared with the other filesystems on block devices.
//!
//! Each volume has a mutex around its reader: the reader's buffers are the
//! volume's, and reading the disk sleeps, so it is a mutex, not a
//! spinlock. A file looked up is a small block of the heap (`File`) that
//! the node points at, counted: every descriptor and `dup` of it holds it.
//! The inode number of a file is where its directory entry is on the
//! volume, so it is the same each time the file is looked up.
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
const blockfs = @import("blockfs.zig");
const heap = @import("../heap.zig");

const log = std.log.scoped(.fat);

/// A volume, mounted.
const Volume = struct {
    common: blockfs.Mounted,
    vol: fat32.Volume,
};

/// A file of a volume, as a node holds it.
const File = struct {
    mounted: *blockfs.Mounted,
    refs: std.atomic.Value(u32),
    first_cluster: u32,
    size: u32,
    attributes: u8,
    mtime: i64,
    ctime: i64,
    atime: i64,
};

const Files = blockfs.Files(File);

pub const MountError = blockfs.MountError;
pub const UnmountError = blockfs.UnmountError;

/// Mount the FAT32 volume on the block device `device` at `path` (an
/// absolute, normalized path of a directory: the caller has checked).
/// `error.Unrecognized` for a device without one (the log says why).
pub fn mount(device: []const u8, path: []const u8) MountError!void {
    return blockfs.mount(device, path, true, open, fsOf);
}

/// Unmount what `mount` (of any filesystem on a block device) put at
/// `path`.
pub const unmount = blockfs.unmount;

/// How many volumes are mounted, of any filesystem on a block device: for
/// tests.
pub const mountedCount = blockfs.mountedCount;

fn open(dev: *const blk.Device, name: []const u8, _: bool) MountError!*blockfs.Mounted {
    const v = try heap.allocator.create(Volume);
    errdefer heap.allocator.destroy(v);
    v.common = .{ .dev = dev, .destroy = destroy };
    v.vol.open(.{ .ctx = dev, .block_size = dev.block_size, .blocks = dev.blocks, .read = blockfs.diskRead }) catch |e| {
        log.warn("{s}: not mounted: {s}", .{ name, @errorName(e) });
        return if (e == error.Io) error.Io else error.Unrecognized;
    };
    const fv = &v.vol;
    log.info("{s}: FAT32, {d} clusters of {d} bytes{s}{s}", .{
        name,                                                                       fv.cluster_count,                                          fv.cluster_bytes,
        if (fv.backup_matches == false) ", the backup boot sector differs" else "", if (fv.dirty) ", not cleanly unmounted last time" else "",
    });
    return &v.common;
}

fn destroy(m: *blockfs.Mounted) void {
    const v: *Volume = @fieldParentPtr("common", m);
    heap.allocator.destroy(v);
}

fn fsOf(m: *blockfs.Mounted) vfs.Fs {
    return .{ .ctx = m, .lookup = lookup, .is_dir = isDir, .next = next, .mode_of = modeOf, .busy = blockfs.busy };
}

fn volumeOf(ctx: *anyopaque) *Volume {
    return @fieldParentPtr("common", blockfs.mountedOf(ctx));
}

const ops: vfs.Ops = .{
    .read = read,
    .read_checked = readChecked,
    .meta = meta,
    .retain = Files.retain,
    .release = Files.release,
};

/// `vfs.Fs.lookup`: a node for the file at `path`, or null if there is
/// none, it is a directory, or the volume cannot say (a read failed, or
/// what is on it is damaged: then `ENOENT`).
fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var e: fat32.Entry = undefined;
    v.vol.lookupInto(path, &e) catch return null;
    if (e.kind != .file) return null;
    const f = Files.make(&v.common) orelse return null;
    f.first_cluster = e.first_cluster;
    f.size = e.size;
    f.attributes = e.attributes;
    f.mtime = e.mtime;
    f.ctime = e.ctime;
    f.atime = e.atime;
    return .{ .size = e.size, .ctx = @intFromPtr(f), .ops = &ops, .ino = e.location };
}

fn isDir(ctx: *anyopaque, path: []const u8) bool {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var e: fat32.Entry = undefined;
    v.vol.lookupInto(path, &e) catch return false;
    return e.kind == .directory;
}

/// `vfs.Fs.next`: the cookie is the reader's (the next directory entry to
/// look at).
fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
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
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var e: fat32.Entry = undefined;
    v.vol.lookupInto(path, &e) catch return null;
    return modeFor(e.attributes);
}

/// `vfs.Ops.read_checked`: a damaged file is an I/O error, as Linux says.
fn readChecked(node: *const vfs.Node, offset: u64, buf: []u8) vfs.Error!usize {
    const f = Files.of(node);
    const v: *Volume = @fieldParentPtr("common", f.mounted);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    return v.vol.read(f.first_cluster, f.size, offset, buf) catch error.Io;
}

fn read(node: *const vfs.Node, offset: u64, buf: []u8) usize {
    return readChecked(node, offset, buf) catch 0;
}

fn meta(node: *const vfs.Node) vfs.Meta {
    const f = Files.of(node);
    return .{ .atime = f.atime, .mtime = f.mtime, .ctime = f.ctime, .nlink = 1, .mode = modeFor(f.attributes) };
}
