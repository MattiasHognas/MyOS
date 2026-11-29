//! The NVMe disk as a block device (`kernel/block/device.zig`): a thin
//! adapter over `nvme.read`.
//!
//! The driver moves at most a page per command, so the adapter cuts a
//! request into page-sized commands; the driver lets one of them in at a
//! time. The block layer has checked the request (on the disk, the buffer
//! exactly its size) before the adapter sees it, and anything the driver
//! reports becomes `error.Io`. Read-only until the driver can write (11.2).

const std = @import("std");
const nvme = @import("nvme.zig");
const pmm = @import("../kernel/pmm.zig");
const blk = @import("../kernel/block/device.zig");

const ops: blk.Ops = .{ .read = read };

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

fn read(_: *anyopaque, lba: u64, count: u32, buf: []u8) blk.Error!void {
    const per_command: u32 = @intCast(pmm.PAGE_SIZE / nvme.sector_size); // 1 to 8: `nvme.init` checked the size
    var done: u32 = 0;
    while (done < count) {
        const n = @min(count - done, per_command);
        const at = @as(usize, done) * nvme.sector_size;
        nvme.read(lba + done, n, buf[at..][0 .. @as(usize, n) * nvme.sector_size]) catch return error.Io;
        done += n;
    }
}
