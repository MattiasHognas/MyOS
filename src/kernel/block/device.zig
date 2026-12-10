//! The block-device interface: a disk, a partition of one, or anything
//! else that is read and written in whole blocks.
//!
//! A driver fills in an `Ops` table and describes its device (block size,
//! capacity); everything above it (partitions, the page cache,
//! filesystems) goes through `Device.read`, `write` and `flush`, which
//! check the request before the driver sees it. So a driver can trust that
//! the blocks asked for exist and that the buffer is exactly their size,
//! and its own failures come back as `error.Io`.
//!
//! There is no cache here (`docs/design-beyond-linux.md`, decision 3): the
//! page cache is the cache for block devices too, and until it exists
//! every call goes to the driver.
//!
//! No kernel dependencies, so it is tested on the host
//! (`tests/host/block_test.zig`); the registry of devices is
//! `registry.zig`.

const std = @import("std");

pub const Error = error{
    /// Blocks outside the device, a block count of zero, or a request
    /// whose size does not fit in the address space.
    OutOfRange,
    /// The buffer is not exactly the size of the blocks asked for.
    BadBuffer,
    /// The device failed the request.
    Io,
    /// A write to a device that cannot be written.
    ReadOnly,
    /// The device is gone, or was never there.
    NoDevice,
};

/// What a driver does. `ctx` is the driver's own state for the device
/// (`Device.ctx`). The calls are made only with requests that `Device`
/// has checked.
pub const Ops = struct {
    /// `count` blocks starting at block `lba` into `buf` (`count * block_size` bytes).
    read: *const fn (ctx: *anyopaque, lba: u64, count: u32, buf: []u8) Error!void,
    /// Null for a device that cannot be written.
    write: ?*const fn (ctx: *anyopaque, lba: u64, count: u32, data: []const u8) Error!void = null,
    /// Everything written is on the medium when this returns. Null: nothing to flush.
    flush: ?*const fn (ctx: *anyopaque) Error!void = null,
    /// `count` blocks from `lba` into `pages`, in order, as one request
    /// where the driver can (the page cache's runs of pages, which are
    /// not next to each other in memory): each page takes `PAGE /
    /// block_size` blocks, the last what is left. Null: `Device.readPages`
    /// reads a page at a time.
    read_pages: ?*const fn (ctx: *anyopaque, lba: u64, count: u32, pages: []const *Page) Error!void = null,
    /// The same for a write. Null: a page at a time (through `write`).
    write_pages: ?*const fn (ctx: *anyopaque, lba: u64, count: u32, pages: []const *const Page) Error!void = null,
    /// Start the request `read_pages` (or, with `write`, `write_pages`)
    /// would make, and return without waiting for it: the driver ends it
    /// once, wherever it ends (its interrupt handler), through `e.done`
    /// (the completion core's way, `io_core.zig`), keeping what it needs
    /// meanwhile in `e.driver`. The pages stay as they are until then.
    /// So a thread has as many requests in flight as it has started, and
    /// waits for none. An error: not started (the driver cannot now
    /// without waiting, or not this request at all), and `done` is not
    /// called: the caller makes it the waiting way. Null: a driver whose
    /// every call waits.
    start_pages: ?*const fn (ctx: *anyopaque, lba: u64, count: u32, pages: []const *const Page, write: bool, e: *Ending) Error!void = null,
    /// `write`, and on the medium when it returns: Force Unit Access
    /// (NVMe's FUA bit; Linux's `REQ_FUA`). Only this write: what was
    /// written before it and not flushed may still be in the device's
    /// cache. Null: `Device.writeFua` writes and then flushes.
    write_fua: ?*const fn (ctx: *anyopaque, lba: u64, count: u32, data: []const u8) Error!void = null,
    /// The same for a write of pages (`write_pages`). Null:
    /// `Device.writePagesFua` writes them and then flushes.
    write_pages_fua: ?*const fn (ctx: *anyopaque, lba: u64, count: u32, pages: []const *const Page) Error!void = null,
};

/// The smallest block size a device may have (a disk sector).
pub const MIN_BLOCK_SIZE: u32 = 512;

/// What a driver keeps of a request between `Ops.start_pages` and its
/// end: its own, in the caller's memory.
pub const Pending = extern struct { words: [8]u64 = @splat(0) };

/// A request of pages started without waiting (`Ops.start_pages`): how
/// its end is told, and the driver's room. The caller's memory, kept
/// until `done` has been called. (The page cache's `Ending` is the same:
/// extern, so that one is the other.)
pub const Ending = extern struct {
    /// Called once, by the driver, when the request has ended: with 0, or
    /// the code of its error (`codeOf`). Wherever it ends, perhaps in an
    /// interrupt handler: short, and it never sleeps.
    done: *const fn (e: *Ending, code: u16) callconv(.c) void,
    driver: Pending = .{},
};

/// The code an `Ending` is told an error by (0: none).
pub fn codeOf(err: Error) u16 {
    return switch (err) {
        error.OutOfRange => 1,
        error.BadBuffer => 2,
        error.Io => 3,
        error.ReadOnly => 4,
        error.NoDevice => 5,
    };
}

/// The error of a code (`codeOf`); 0 is none.
pub fn errorOf(code: u16) Error!void {
    return switch (code) {
        0 => {},
        1 => error.OutOfRange,
        2 => error.BadBuffer,
        4 => error.ReadOnly,
        5 => error.NoDevice,
        else => error.Io,
    };
}

/// A page of memory, as `Ops.read_pages` and `write_pages` move them.
pub const PAGE = 4096;
pub const Page = [PAGE]u8;

/// A block device: its name, block size and count, and its driver's
/// functions (the file's top comment).
pub const Device = struct {
    name: []const u8,
    /// Bytes in a block: a power of two, `MIN_BLOCK_SIZE` at least.
    block_size: u32,
    /// Capacity, in blocks.
    blocks: u64,
    ctx: *anyopaque,
    ops: *const Ops,
    /// What the disk says it is (its model, printable ASCII), for a
    /// person choosing among disks; empty when the driver does not know.
    /// The driver's memory, kept for as long as the device is.
    model: []const u8 = "",

    /// True if the geometry is one this layer accepts: a block size that is
    /// a power of two of at least 512 bytes. A device is checked once, when
    /// it is registered.
    pub fn valid(d: *const Device) bool {
        return d.block_size >= MIN_BLOCK_SIZE and std.math.isPowerOfTwo(d.block_size);
    }

    /// Capacity in bytes, or null if it does not fit in 64 bits.
    pub fn bytes(d: *const Device) ?u64 {
        return std.math.mul(u64, d.blocks, d.block_size) catch null;
    }

    /// Check a request for `count` blocks at `lba` with a buffer of `len`
    /// bytes: the blocks are on the device (computed without overflow),
    /// there is at least one, and the buffer is exactly their size.
    pub fn check(d: *const Device, lba: u64, count: u32, len: usize) Error!void {
        if (count == 0) return error.OutOfRange;
        const end = std.math.add(u64, lba, count) catch return error.OutOfRange;
        if (end > d.blocks) return error.OutOfRange;
        const size = std.math.mul(u64, count, d.block_size) catch return error.OutOfRange;
        if (size > std.math.maxInt(usize)) return error.OutOfRange;
        if (len != size) return error.BadBuffer;
    }

    /// Read `count` blocks starting at block `lba` into `buf`, which must be
    /// exactly `count * block_size` bytes.
    pub inline fn read(d: *const Device, lba: u64, count: u32, buf: []u8) Error!void {
        try d.check(lba, count, buf.len);
        return d.ops.read(d.ctx, lba, count, buf);
    }

    /// Write `data` (exactly `count * block_size` bytes) to `count` blocks
    /// starting at block `lba`. It may sit in the device's own cache until
    /// `flush`. `error.ReadOnly` if the device cannot be written.
    pub fn write(d: *const Device, lba: u64, count: u32, data: []const u8) Error!void {
        const op = d.ops.write orelse return error.ReadOnly;
        try d.check(lba, count, data.len);
        return op(d.ctx, lba, count, data);
    }

    /// Return when everything written so far is on the medium. A device
    /// without a cache of its own has nothing to do.
    pub fn flush(d: *const Device) Error!void {
        const op = d.ops.flush orelse return;
        return op(d.ctx);
    }

    /// Check a request for `count` blocks at `lba` into or from `pages`
    /// pages: blocks no larger than a page, the blocks on the device, and
    /// as many pages as they fill (the last perhaps in part).
    pub fn checkPages(d: *const Device, lba: u64, count: u32, pages: usize) Error!void {
        if (d.block_size > PAGE) return error.BadBuffer;
        const size = std.math.mul(u64, count, d.block_size) catch return error.OutOfRange;
        try d.check(lba, count, std.math.cast(usize, size) orelse return error.OutOfRange);
        if (pages != std.math.divCeil(u64, size, PAGE) catch unreachable) return error.BadBuffer;
    }

    /// Start a request of pages without waiting for it (`Ops.start_pages`):
    /// the driver ends it through `e.done`. `error.NoDevice` from a
    /// device whose calls all wait, and any error means: not started (and
    /// `done` never called), to be made with `readPages` or `writePages`.
    pub fn startPages(d: *const Device, lba: u64, count: u32, pages: []const *const Page, writing: bool, e: *Ending) Error!void {
        const op = d.ops.start_pages orelse return error.NoDevice;
        if (writing and d.ops.write == null) return error.ReadOnly;
        try d.checkPages(lba, count, pages.len);
        return op(d.ctx, lba, count, pages, writing, e);
    }

    /// Read `count` blocks from `lba` into `pages`, as one request if the
    /// driver can (`Ops.read_pages`), else a page at a time.
    pub fn readPages(d: *const Device, lba: u64, count: u32, pages: []const *Page) Error!void {
        try d.checkPages(lba, count, pages.len);
        if (d.ops.read_pages) |op| return op(d.ctx, lba, count, pages);
        const per = PAGE / d.block_size;
        var done: u32 = 0;
        for (pages) |p| {
            const k = @min(per, count - done);
            try d.ops.read(d.ctx, lba + done, k, p[0 .. @as(usize, k) * d.block_size]);
            done += k;
        }
    }

    /// Write `count` blocks from `pages` to `lba`, as `readPages`.
    pub fn writePages(d: *const Device, lba: u64, count: u32, pages: []const *const Page) Error!void {
        const op = d.ops.write orelse return error.ReadOnly;
        try d.checkPages(lba, count, pages.len);
        if (d.ops.write_pages) |many| return many(d.ctx, lba, count, pages);
        const per = PAGE / d.block_size;
        var done: u32 = 0;
        for (pages) |p| {
            const k = @min(per, count - done);
            try op(d.ctx, lba + done, k, p[0 .. @as(usize, k) * d.block_size]);
            done += k;
        }
    }

    /// Whether the driver writes with Force Unit Access itself
    /// (`Ops.write_fua`, `write_pages_fua`): one request where `writeFua`
    /// would otherwise be a write and a flush.
    pub fn hasFua(d: *const Device) bool {
        return d.ops.write_fua != null and d.ops.write_pages_fua != null;
    }

    /// `write`, on the medium when it returns (`Ops.write_fua`); where the
    /// driver has no such write, a write and then a flush (which puts
    /// everything written before on the medium too).
    pub fn writeFua(d: *const Device, lba: u64, count: u32, data: []const u8) Error!void {
        if (d.ops.write == null) return error.ReadOnly;
        try d.check(lba, count, data.len);
        if (d.ops.write_fua) |op| return op(d.ctx, lba, count, data);
        try d.ops.write.?(d.ctx, lba, count, data);
        return d.flush();
    }

    /// `writePages`, on the medium when it returns, as `writeFua`.
    pub fn writePagesFua(d: *const Device, lba: u64, count: u32, pages: []const *const Page) Error!void {
        if (d.ops.write == null) return error.ReadOnly;
        try d.checkPages(lba, count, pages.len);
        if (d.ops.write_pages_fua) |op| return op(d.ctx, lba, count, pages);
        try d.writePages(lba, count, pages);
        return d.flush();
    }
};

/// The most blocks asked of the driver at once by the byte-range helpers.
const MAX_RUN: u64 = std.math.maxInt(u32);

/// Check a byte range and return the block it starts in and the block it
/// ends in (inclusive). `len` must not be zero.
fn byteRange(d: *const Device, offset: u64, len: usize, scratch_len: usize) Error!struct { first: u64, last: u64 } {
    if (scratch_len != d.block_size) return error.BadBuffer;
    const end = std.math.add(u64, offset, len) catch return error.OutOfRange;
    const last = (end - 1) / d.block_size;
    if (last >= d.blocks) return error.OutOfRange;
    return .{ .first = offset / d.block_size, .last = last };
}

/// Read the bytes `offset .. offset + buf.len` of the device into `buf`.
/// The whole blocks in the middle go straight into `buf`; a block that is
/// only partly wanted (at either end) is read into `scratch`, which must be
/// exactly one block. Reading nothing does nothing.
pub fn readBytes(d: *const Device, offset: u64, buf: []u8, scratch: []u8) Error!void {
    if (buf.len == 0) return;
    const r = try byteRange(d, offset, buf.len, scratch.len);
    const bs: u64 = d.block_size;
    var lba = r.first;
    var done: usize = 0;
    while (lba <= r.last) {
        const at: usize = @intCast(if (lba == r.first) offset % bs else 0); // where in the block the range starts
        const left = buf.len - done;
        if (at == 0 and left >= bs) {
            // Whole blocks, as many as the rest of the range covers.
            const run = @min(left / bs, MAX_RUN, r.last - lba + 1);
            const n: usize = @intCast(run * bs);
            try d.read(lba, @intCast(run), buf[done..][0..n]);
            done += n;
            lba += run;
        } else {
            try d.read(lba, 1, scratch);
            const n = @min(left, d.block_size - at);
            @memcpy(buf[done..][0..n], scratch[at..][0..n]);
            done += n;
            lba += 1;
        }
    }
}

/// Write `data` to the bytes `offset .. offset + data.len` of the device.
/// A block that is only partly written (at either end) is read into
/// `scratch` (exactly one block), changed and written back; the whole
/// blocks in the middle are written straight from `data`. Writing nothing
/// does nothing.
pub fn writeBytes(d: *const Device, offset: u64, data: []const u8, scratch: []u8) Error!void {
    if (data.len == 0) return;
    if (d.ops.write == null) return error.ReadOnly;
    const r = try byteRange(d, offset, data.len, scratch.len);
    const bs: u64 = d.block_size;
    var lba = r.first;
    var done: usize = 0;
    while (lba <= r.last) {
        const at: usize = @intCast(if (lba == r.first) offset % bs else 0);
        const left = data.len - done;
        if (at == 0 and left >= bs) {
            const run = @min(left / bs, MAX_RUN, r.last - lba + 1);
            const n: usize = @intCast(run * bs);
            try d.write(lba, @intCast(run), data[done..][0..n]);
            done += n;
            lba += run;
        } else {
            try d.read(lba, 1, scratch);
            const n = @min(left, d.block_size - at);
            @memcpy(scratch[at..][0..n], data[done..][0..n]);
            try d.write(lba, 1, scratch);
            done += n;
            lba += 1;
        }
    }
}
