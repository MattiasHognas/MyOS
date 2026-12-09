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
//! the medium in any order, or not at all, and so could the blocks of one
//! write (a request of several blocks is not atomic: NVMe promises nothing
//! across blocks). Each write is one event, so the replay knows which
//! blocks were one request. A write with Force Unit Access
//! (`Device.writeFua`) is marked so: it is on the medium once recorded,
//! though the writes before it that no flush followed are not. Writes may be recorded from several threads
//! at once (the page cache has several requests in flight): the sink
//! keeps their events apart. No kernel dependencies: the sink (the serial
//! line in the test kernel) is the caller's.

const blk = @import("device.zig");

/// One thing the recorder saw.
pub const Event = union(enum) {
    /// `count` blocks went to block `lba`, as one request.
    write: Write,
    /// Everything before this is on the medium.
    flush,
};

/// A write: its data in one piece (`data`), or a page at a time (`pages`,
/// a write of the page cache's pages).
pub const Write = struct {
    lba: u64,
    count: u32,
    data: []const u8 = &.{},
    pages: []const *const blk.Page = &.{},
    /// Written with Force Unit Access (`Device.writeFua`): on the medium
    /// once recorded, this write alone (the writes before it that no
    /// flush followed may still be lost).
    fua: bool = false,

    /// The bytes of block `i` of it (of `block_size` bytes).
    pub fn block(w: Write, i: usize, block_size: u32) []const u8 {
        const at = i * block_size;
        if (w.pages.len == 0) return w.data[at..][0..block_size];
        return w.pages[at / blk.PAGE][at % blk.PAGE ..][0..block_size];
    }
};

/// A device that passes requests to another and records each write and
/// flush (the crash replay's record).
pub const Recorder = struct {
    /// The device written to. Must outlive the recorder.
    inner: *const blk.Device,
    /// Given every event, in order; `ctx` is the sink's own.
    sink: *const fn (ctx: *anyopaque, event: Event) void,
    sink_ctx: *anyopaque,
    /// Events given to the sink.
    events: u64 = 0,

    /// The recording device, named `name`, with the inner one's geometry.
    /// `r` must stay where it is while the device is used. It writes with
    /// Force Unit Access where the inner one does.
    pub fn device(r: *Recorder, name: []const u8) blk.Device {
        return .{
            .name = name,
            .block_size = r.inner.block_size,
            .blocks = r.inner.blocks,
            .ctx = r,
            .ops = if (r.inner.ops.write == null) &read_only_ops else if (r.inner.hasFua()) &fua_ops else &ops,
        };
    }

    const ops: blk.Ops = .{ .read = read, .write = write, .flush = flush, .read_pages = readPages, .write_pages = writePages };
    const fua_ops: blk.Ops = .{ .read = read, .write = write, .flush = flush, .read_pages = readPages, .write_pages = writePages, .write_fua = writeFua, .write_pages_fua = writePagesFua };
    const read_only_ops: blk.Ops = .{ .read = read, .flush = flush, .read_pages = readPages };

    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) blk.Error!void {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        return r.inner.read(lba, count, buf);
    }

    fn readPages(ctx: *anyopaque, lba: u64, count: u32, pages: []const *blk.Page) blk.Error!void {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        return r.inner.readPages(lba, count, pages);
    }

    fn write(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) blk.Error!void {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        try r.inner.write(lba, count, data);
        r.record(.{ .write = .{ .lba = lba, .count = count, .data = data } });
    }

    fn writePages(ctx: *anyopaque, lba: u64, count: u32, pages: []const *const blk.Page) blk.Error!void {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        try r.inner.writePages(lba, count, pages);
        r.record(.{ .write = .{ .lba = lba, .count = count, .pages = pages } });
    }

    fn writeFua(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) blk.Error!void {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        try r.inner.writeFua(lba, count, data);
        r.record(.{ .write = .{ .lba = lba, .count = count, .data = data, .fua = true } });
    }

    fn writePagesFua(ctx: *anyopaque, lba: u64, count: u32, pages: []const *const blk.Page) blk.Error!void {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        try r.inner.writePagesFua(lba, count, pages);
        r.record(.{ .write = .{ .lba = lba, .count = count, .pages = pages, .fua = true } });
    }

    fn flush(ctx: *anyopaque) blk.Error!void {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        try r.inner.flush();
        r.record(.flush);
    }

    fn record(r: *Recorder, event: Event) void {
        _ = @atomicRmw(u64, &r.events, .Add, 1, .monotonic);
        r.sink(r.sink_ctx, event);
    }
};
