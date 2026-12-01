//! A block device kept in memory: a byte slice cut into blocks.
//!
//! What the host tests and `tools/mkgpt` build disk images in, and a
//! RAM disk when the kernel wants one. No kernel dependencies.

const std = @import("std");
const blk = @import("device.zig");

/// A block device whose blocks are a byte slice in memory.
pub const Memory = struct {
    /// The device's contents; its length is a whole number of blocks.
    bytes: []u8,
    block_size: u32,
    /// Writes refused, as on a read-only medium.
    read_only: bool = false,

    /// The device for this memory, named `name`. `m` must stay where it is
    /// while the device is used.
    pub fn device(m: *Memory, name: []const u8) blk.Device {
        return .{
            .name = name,
            .block_size = m.block_size,
            .blocks = m.bytes.len / m.block_size,
            .ctx = m,
            .ops = if (m.read_only) &read_only_ops else &ops,
        };
    }

    const ops: blk.Ops = .{ .read = read, .write = write };
    const read_only_ops: blk.Ops = .{ .read = read };

    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) blk.Error!void {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        const at: usize = @intCast(lba * m.block_size);
        @memcpy(buf, m.bytes[at..][0 .. @as(usize, count) * m.block_size]);
    }

    fn write(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) blk.Error!void {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        const at: usize = @intCast(lba * m.block_size);
        @memcpy(m.bytes[at..][0 .. @as(usize, count) * m.block_size], data);
    }
};
