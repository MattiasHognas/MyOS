//! What the filesystems on block devices share once they are mounted
//! (FAT32, `fatfs.zig`; EROFS, `erofsfs.zig`): one table of the volumes
//! `mount(2)` has put at directories, mounting and unmounting, and the
//! counting of the files of a volume that nodes hold, which is what makes
//! a volume busy.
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
