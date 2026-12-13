//! A block device as a file: what `/dev/nvme0n1p2` is when it is opened.
//!
//! A node of the VFS whose bytes are the device's, read straight from the
//! device (not through the page cache: a filesystem mounted on it has the
//! cache's pages of it, and a second view of them here could show them
//! as they were before a write). Written the same way, straight to the
//! device, by user 0 only and only while no volume is open on it, on the
//! disk it is a partition of, or on a partition of it (`claimWrite`): a
//! mounted filesystem, or the system's own image and state, would not
//! survive a write under it, and no page of the cache is of a device
//! that is not mounted. The other way too: while it is open for writing,
//! no volume is mounted on it, its disk or a partition of it
//! (`fs/blockfs.zig`). What `myos-install` writes a disk with; `fsync`
//! flushes the device's cache.
//!
//! Its node in `/dev` (`fs/devtmpfs.zig`), by the registry's name, or
//! one `mknod` made anywhere, opens it by its number (`byNumber`);
//! `syscall.zig` gives `stat` of what is open (a block device, with its
//! number) and the two `ioctl`s tools ask a disk its size with.

const std = @import("std");
const vfs = @import("../vfs.zig");
const blk = @import("device.zig");
const registry = @import("registry.zig");
const heap = @import("../heap.zig");
const blockfs = @import("../fs/blockfs.zig");

pub const ops: vfs.Ops = .{
    .read = read,
    .read_checked = readChecked,
    .size = size,
    .write = write,
    .sync = sync,
    .on_disk = true,
};

/// The same for a device opened for writing: the node holds its claim
/// (`claimWrite`), given back when the last holder lets go of it.
const writer_ops: vfs.Ops = blk: {
    var o = ops;
    o.retain = retainWriter;
    o.release = releaseWriter;
    break :blk o;
};

/// A node for `d` (which the registry keeps for good: nothing is held).
pub fn node(d: *const blk.Device) vfs.Node {
    return .{ .size = bytes(d), .ctx = @intFromPtr(d), .ops = &ops, .ino = ino(d) };
}

/// A node for `d` that writes it as a whole: null, and nothing held,
/// while a volume is open on it, on the disk it is a partition of, or on
/// a partition of it. As long as the node is held (`vfs.release` lets go
/// of it), no volume is mounted on any of them.
pub fn claimWrite(d: *const blk.Device) ?vfs.Node {
    if (!blockfs.claimWrite(d)) return null;
    return .{ .size = bytes(d), .ctx = @intFromPtr(d), .ops = &writer_ops, .ino = ino(d) };
}

fn retainWriter(n: *const vfs.Node) void {
    blockfs.retainWrite(of(n).?);
}

fn releaseWriter(n: *const vfs.Node) void {
    blockfs.releaseWrite(of(n).?);
}

/// The inode number of `d` in `/dev`: its device number, over those of
/// `/dev`'s other devices (what `stat` and a listing of `/dev` give).
pub fn ino(d: *const blk.Device) u64 {
    return 0x10000 | number(d);
}

/// The device behind `n`, if it is one of these nodes.
pub fn of(n: *const vfs.Node) ?*const blk.Device {
    return if (n.ops == &ops or n.ops == &writer_ops) @ptrFromInt(n.ctx) else null;
}

/// The device's size in bytes.
pub fn bytes(d: *const blk.Device) u64 {
    return d.blocks * d.block_size;
}

/// The device's number for `stat` (`st_rdev`): major 259, as Linux's
/// "blkext" which NVMe partitions have, and its place in the registry.
pub fn number(d: *const blk.Device) u64 {
    var it = registry.iterator();
    var minor: u64 = 0;
    while (it.next()) |one| : (minor += 1) {
        if (one == d) break;
    }
    return (259 << 8) | (minor & 0xFF);
}

/// The device of number `rdev` (a block device node's), if there is one.
pub fn byNumber(rdev: u64) ?*const blk.Device {
    var it = registry.iterator();
    while (it.next()) |d| {
        if (number(d) == rdev) return d;
    }
    return null;
}

fn size(n: *const vfs.Node) u64 {
    return bytes(of(n).?);
}

fn read(n: *const vfs.Node, offset: u64, buf: []u8) usize {
    return readChecked(n, offset, buf) catch 0;
}

/// Any bytes of the device: whole blocks straight into `buf`, the parts
/// of blocks at either end through a block of the heap.
fn readChecked(n: *const vfs.Node, offset: u64, buf: []u8) vfs.Error!usize {
    const d = of(n).?;
    const total = bytes(d);
    if (offset >= total or buf.len == 0) return 0;
    const want: usize = @intCast(@min(buf.len, total - offset));
    const bs: usize = d.block_size;
    var part: ?[]u8 = null;
    defer if (part) |p| heap.allocator.free(p);
    var done: usize = 0;
    while (done < want) {
        const pos = offset + done;
        const in: usize = @intCast(pos % bs);
        const lba = pos / bs;
        if (in == 0 and want - done >= bs) {
            // (As many whole blocks as a request may carry.)
            const count: u32 = @intCast(@min((want - done) / bs, 128));
            d.read(lba, count, buf[done..][0 .. count * bs]) catch return if (done != 0) done else error.Io;
            done += count * bs;
            continue;
        }
        if (part == null) part = heap.allocator.alloc(u8, bs) catch return if (done != 0) done else error.NoSpace;
        d.read(lba, 1, part.?) catch return if (done != 0) done else error.Io;
        const k = @min(want - done, bs - in);
        @memcpy(buf[done..][0..k], part.?[in..][0..k]);
        done += k;
    }
    return done;
}

/// Any bytes of the device: whole blocks straight from `data`, the parts
/// of blocks at either end read, changed and written back through a block
/// of the heap. `ReadOnly` for a device that cannot be written; short at
/// the device's end.
fn write(n: *const vfs.Node, offset: u64, data: []const u8) vfs.Error!usize {
    const d = of(n).?;
    if (d.ops.write == null) return error.ReadOnly;
    const total = bytes(d);
    if (offset >= total or data.len == 0) return 0;
    const want: usize = @intCast(@min(data.len, total - offset));
    const bs: usize = d.block_size;
    var part: ?[]u8 = null;
    defer if (part) |p| heap.allocator.free(p);
    var done: usize = 0;
    while (done < want) {
        const pos = offset + done;
        const in: usize = @intCast(pos % bs);
        const lba = pos / bs;
        if (in == 0 and want - done >= bs) {
            const count: u32 = @intCast(@min((want - done) / bs, 128));
            d.write(lba, count, data[done..][0 .. count * bs]) catch return if (done != 0) done else error.Io;
            done += count * bs;
            continue;
        }
        if (part == null) part = heap.allocator.alloc(u8, bs) catch return if (done != 0) done else error.NoSpace;
        d.read(lba, 1, part.?) catch return if (done != 0) done else error.Io;
        const k = @min(want - done, bs - in);
        @memcpy(part.?[in..][0..k], data[done..][0..k]);
        d.write(lba, 1, part.?) catch return if (done != 0) done else error.Io;
        done += k;
    }
    return done;
}

/// `fsync`: what was written is on the medium (the device's cache flushed).
fn sync(n: *const vfs.Node, data_only: bool) vfs.Error!void {
    _ = data_only;
    of(n).?.flush() catch return error.Io;
}
