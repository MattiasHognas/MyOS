//! A block device that records what is done to another: every write that
//! reached it, with its data, and every flush that returned, in the order
//! they happened, given to a sink as it happens.
//!
//! What the crash-replay test is made of (ALICE's method, Pillai et al.,
//! OSDI 2014): a run's writes and flushes, replayed onto a copy of the
//! disk it started from, cut short at every point a crash could have cut
//! them. A write is recorded once the device has taken it and a flush once
//! it has returned, so a flush in the record means that every write before
//! it is on the medium; the writes between two flushes could have reached
//! the medium in any order, or not at all. No kernel dependencies: the
//! sink (the serial line in the test kernel) is the caller's.

const blk = @import("device.zig");

pub const Event = union(enum) {
    /// `data` (`count` blocks) went to block `lba`.
    write: struct { lba: u64, count: u32, data: []const u8 },
    /// Everything before this is on the medium.
    flush,
};

pub const Recorder = struct {
    /// The device written to. Must outlive the recorder.
    inner: *const blk.Device,
    /// Given every event, in order; `ctx` is the sink's own.
    sink: *const fn (ctx: *anyopaque, event: Event) void,
    sink_ctx: *anyopaque,
    /// Events given to the sink.
    events: u64 = 0,

    /// The recording device, named `name`, with the inner one's geometry.
    /// `r` must stay where it is while the device is used.
    pub fn device(r: *Recorder, name: []const u8) blk.Device {
        return .{
            .name = name,
            .block_size = r.inner.block_size,
            .blocks = r.inner.blocks,
            .ctx = r,
            .ops = if (r.inner.ops.write != null) &ops else &read_only_ops,
        };
    }

    const ops: blk.Ops = .{ .read = read, .write = write, .flush = flush };
    const read_only_ops: blk.Ops = .{ .read = read, .flush = flush };

    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) blk.Error!void {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        return r.inner.read(lba, count, buf);
    }

    fn write(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) blk.Error!void {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        try r.inner.write(lba, count, data);
        r.events += 1;
        r.sink(r.sink_ctx, .{ .write = .{ .lba = lba, .count = count, .data = data } });
    }

    fn flush(ctx: *anyopaque) blk.Error!void {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        try r.inner.flush();
        r.events += 1;
        r.sink(r.sink_ctx, .flush);
    }
};
