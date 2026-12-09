//! A partition as a block device of its own: a window of blocks on its
//! disk, numbered from zero.
//!
//! The partition's `Device` checks a request against the partition's size,
//! adds the partition's first block and passes it to the disk's `Device`,
//! which checks it again against the disk. So nothing done through a
//! partition reaches outside it, even if the table it came from lied.
//! No kernel dependencies.

const std = @import("std");
const blk = @import("device.zig");

/// A partition as a device of its own: blocks of a disk, from an offset.
pub const Partition = struct {
    /// The disk the partition is on. Must outlive the partition.
    disk: *const blk.Device,
    /// The disk block the partition starts at.
    first: u64,
    /// Its size, in blocks.
    blocks: u64,

    /// A window of `blocks` blocks of `disk` from block `first`, or
    /// `error.OutOfRange` if that is not all on the disk or is empty.
    pub fn init(disk: *const blk.Device, first: u64, blocks: u64) blk.Error!Partition {
        const end = std.math.add(u64, first, blocks) catch return error.OutOfRange;
        if (blocks == 0 or end > disk.blocks) return error.OutOfRange;
        return .{ .disk = disk, .first = first, .blocks = blocks };
    }

    /// The device for this partition, named `name`. `p` must stay where it
    /// is while the device is used. It can be written if the disk can.
    pub fn device(p: *Partition, name: []const u8) blk.Device {
        return .{
            .name = name,
            .block_size = p.disk.block_size,
            .blocks = p.blocks,
            .ctx = p,
            .ops = if (p.disk.ops.write == null) &read_only_ops else if (p.disk.hasFua()) &fua_ops else &ops,
        };
    }

    /// The disk `d` is a partition of, if it is a partition's device.
    pub fn diskOf(d: *const blk.Device) ?*const blk.Device {
        if (d.ops != &ops and d.ops != &fua_ops and d.ops != &read_only_ops) return null;
        const p: *const Partition = @ptrCast(@alignCast(d.ctx));
        return p.disk;
    }

    const ops: blk.Ops = .{ .read = read, .write = write, .flush = flush, .read_pages = readPages, .write_pages = writePages, .start_pages = startPages };
    /// On a disk that writes with Force Unit Access itself, so does the
    /// partition (on one that does not, `Device.writeFua` is its write
    /// and flush).
    const fua_ops: blk.Ops = .{ .read = read, .write = write, .flush = flush, .read_pages = readPages, .write_pages = writePages, .start_pages = startPages, .write_fua = writeFua, .write_pages_fua = writePagesFua };
    const read_only_ops: blk.Ops = .{ .read = read, .flush = flush, .read_pages = readPages, .start_pages = startPages };

    /// (The disk says if it cannot: `Device.startPages`.)
    fn startPages(ctx: *anyopaque, lba: u64, count: u32, pages: []const *const blk.Page, writing: bool, e: *blk.Ending) blk.Error!void {
        const p: *const Partition = @ptrCast(@alignCast(ctx));
        return p.disk.startPages(try p.toDisk(lba, count), count, pages, writing, e);
    }

    /// The disk block for partition block `lba` of a request of `count`
    /// blocks, refused if any of it is past the partition's end.
    fn toDisk(p: *const Partition, lba: u64, count: u32) blk.Error!u64 {
        const end = std.math.add(u64, lba, count) catch return error.OutOfRange;
        if (end > p.blocks) return error.OutOfRange;
        return std.math.add(u64, p.first, lba) catch error.OutOfRange;
    }

    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) blk.Error!void {
        const p: *const Partition = @ptrCast(@alignCast(ctx));
        return p.disk.read(try p.toDisk(lba, count), count, buf);
    }

    fn write(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) blk.Error!void {
        const p: *const Partition = @ptrCast(@alignCast(ctx));
        return p.disk.write(try p.toDisk(lba, count), count, data);
    }

    fn readPages(ctx: *anyopaque, lba: u64, count: u32, pages: []const *blk.Page) blk.Error!void {
        const p: *const Partition = @ptrCast(@alignCast(ctx));
        return p.disk.readPages(try p.toDisk(lba, count), count, pages);
    }

    fn writePages(ctx: *anyopaque, lba: u64, count: u32, pages: []const *const blk.Page) blk.Error!void {
        const p: *const Partition = @ptrCast(@alignCast(ctx));
        return p.disk.writePages(try p.toDisk(lba, count), count, pages);
    }

    fn writeFua(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) blk.Error!void {
        const p: *const Partition = @ptrCast(@alignCast(ctx));
        return p.disk.writeFua(try p.toDisk(lba, count), count, data);
    }

    fn writePagesFua(ctx: *anyopaque, lba: u64, count: u32, pages: []const *const blk.Page) blk.Error!void {
        const p: *const Partition = @ptrCast(@alignCast(ctx));
        return p.disk.writePagesFua(try p.toDisk(lba, count), count, pages);
    }

    /// A partition has no cache: flushing it flushes its disk.
    fn flush(ctx: *anyopaque) blk.Error!void {
        const p: *const Partition = @ptrCast(@alignCast(ctx));
        return p.disk.flush();
    }
};
