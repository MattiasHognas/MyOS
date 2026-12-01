//! The NVMe disk as a block device (`kernel/block/device.zig`): a thin
//! adapter over `nvme.read`, `nvme.write` and `nvme.flush`.
//!
//! The driver moves at most `nvme.max_blocks` blocks per command (the
//! controller's MDTS), so the adapter cuts a larger request into commands
//! of that size, one after the other; a request of pages (a run of the
//! page cache's, `nvme.readPages`) is one command of them, cut at whole
//! pages. The block layer has checked the request (on the disk, the
//! buffer exactly its size) before the adapter sees it. What the driver reports becomes the block layer's error: the
//! controller's own "out of range" and "read only" as they are, a
//! controller given up on as `NoDevice`, anything else as `Io`.

const std = @import("std");
const nvme = @import("nvme.zig");
const blk = @import("../kernel/block/device.zig");

const ops: blk.Ops = .{ .read = read, .write = write, .flush = flush, .read_pages = readPages, .write_pages = writePages, .start_pages = startPages, .finish_pages = finishPages };

/// There is one disk, and its state is the driver's: the device's context
/// points here only because it must point somewhere.
var ctx: u8 = 0;

/// The device for namespace 1, once `nvme.init` has succeeded.
pub fn device() blk.Device {
    return .{
        .name = "nvme0n1",
        .block_size = nvme.sector_size,
        .blocks = nvme.sector_count,
        .ctx = &ctx,
        .ops = &ops,
    };
}

fn toBlockError(e: nvme.Error) blk.Error {
    return switch (e) {
        error.OutOfRange => error.OutOfRange,
        error.ReadOnly => error.ReadOnly,
        error.Failed => error.NoDevice,
        error.BadRequest, error.Io, error.OutOfMemory => error.Io,
    };
}

fn read(_: *anyopaque, lba: u64, count: u32, buf: []u8) blk.Error!void {
    var done: u32 = 0;
    while (done < count) {
        const n = @min(count - done, nvme.max_blocks);
        const at = @as(usize, done) * nvme.sector_size;
        nvme.read(lba + done, n, buf[at..][0 .. @as(usize, n) * nvme.sector_size]) catch |e| return toBlockError(e);
        done += n;
    }
}

fn write(_: *anyopaque, lba: u64, count: u32, data: []const u8) blk.Error!void {
    var done: u32 = 0;
    while (done < count) {
        const n = @min(count - done, nvme.max_blocks);
        const at = @as(usize, done) * nvme.sector_size;
        nvme.write(lba + done, n, data[at..][0 .. @as(usize, n) * nvme.sector_size]) catch |e| return toBlockError(e);
        done += n;
    }
}

/// The largest piece of a request of pages: `max_blocks`, rounded down
/// to whole pages (the controller's largest transfer is whole pages).
fn pagePiece() u32 {
    const per: u32 = @intCast(blk.PAGE / nvme.sector_size);
    return @max(nvme.max_blocks / per, 1) * per;
}

fn readPages(_: *anyopaque, lba: u64, count: u32, pages: []const *blk.Page) blk.Error!void {
    const piece = pagePiece();
    var done: u32 = 0;
    while (done < count) {
        const n = @min(count - done, piece);
        const first: usize = @intCast(@as(u64, done) * nvme.sector_size / blk.PAGE);
        const k: usize = @intCast(std.math.divCeil(u64, @as(u64, n) * nvme.sector_size, blk.PAGE) catch unreachable);
        nvme.readPages(lba + done, n, pages[first..][0..k]) catch |e| return toBlockError(e);
        done += n;
    }
}

fn writePages(_: *anyopaque, lba: u64, count: u32, pages: []const *const blk.Page) blk.Error!void {
    const piece = pagePiece();
    var done: u32 = 0;
    while (done < count) {
        const n = @min(count - done, piece);
        const first: usize = @intCast(@as(u64, done) * nvme.sector_size / blk.PAGE);
        const k: usize = @intCast(std.math.divCeil(u64, @as(u64, n) * nvme.sector_size, blk.PAGE) catch unreachable);
        nvme.writePages(lba + done, n, pages[first..][0..k]) catch |e| return toBlockError(e);
        done += n;
    }
}

fn flush(_: *anyopaque) blk.Error!void {
    nvme.flush() catch |e| return toBlockError(e);
}

/// One command started and not waited for (`nvme.startPages`); a request
/// larger than a command holds is not started (it is made the waiting
/// way, in pieces).
fn startPages(_: *anyopaque, lba: u64, count: u32, pages: []const *const blk.Page, writing: bool, p: *blk.Pending) blk.Error!void {
    if (count > pagePiece()) return error.OutOfRange;
    nvme.startPages(writing, lba, count, pages, @ptrCast(p)) catch |e| return toBlockError(e);
}

fn finishPages(_: *anyopaque, p: *blk.Pending) blk.Error!void {
    nvme.finishPages(@ptrCast(p)) catch |e| return toBlockError(e);
}

comptime {
    std.debug.assert(@sizeOf(nvme.Started) == @sizeOf(blk.Pending) and @alignOf(nvme.Started) <= @alignOf(blk.Pending));
}
