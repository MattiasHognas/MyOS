//! Host tests for the block-device layer (`src/kernel/block/`): the
//! checks `Device` makes before a driver sees a request, the byte-range
//! helpers, partitions as devices and the table of devices by name.

const std = @import("std");
const block = @import("block");
const Device = block.Device;
const Error = block.Error;
const Partition = block.partition.Partition;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualSlices = std.testing.expectEqualSlices;

/// An in-memory disk that records what the driver was asked and can be
/// told to fail.
const Fake = struct {
    bytes: []u8,
    block_size: u32,
    /// Fail every call with this error.
    fail: ?Error = null,
    /// Fail a read or write that touches this block.
    bad_block: ?u64 = null,
    reads: usize = 0,
    writes: usize = 0,
    flushes: usize = 0,
    /// The last request the driver saw.
    last_lba: u64 = 0,
    last_count: u32 = 0,

    const ops: block.Ops = .{ .read = read, .write = write, .flush = flush };
    const read_only_ops: block.Ops = .{ .read = read };

    fn init(bytes: []u8, block_size: u32) Fake {
        for (bytes, 0..) |*b, i| b.* = @truncate(i *% 7 +% i / 512);
        return .{ .bytes = bytes, .block_size = block_size };
    }

    fn device(f: *Fake) Device {
        return .{ .name = "fake0", .block_size = f.block_size, .blocks = f.bytes.len / f.block_size, .ctx = f, .ops = &ops };
    }

    fn touches(f: *const Fake, lba: u64, count: u32) bool {
        const b = f.bad_block orelse return false;
        return b >= lba and b < lba + count;
    }

    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) Error!void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.reads += 1;
        f.last_lba = lba;
        f.last_count = count;
        if (f.fail) |e| return e;
        if (f.touches(lba, count)) return error.Io;
        // What the layer promises the driver.
        std.debug.assert(count > 0 and lba + count <= f.bytes.len / f.block_size and buf.len == count * f.block_size);
        @memcpy(buf, f.bytes[lba * f.block_size ..][0..buf.len]);
    }

    fn write(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) Error!void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.writes += 1;
        f.last_lba = lba;
        f.last_count = count;
        if (f.fail) |e| return e;
        if (f.touches(lba, count)) return error.Io;
        std.debug.assert(count > 0 and lba + count <= f.bytes.len / f.block_size and data.len == count * f.block_size);
        @memcpy(f.bytes[lba * f.block_size ..][0..data.len], data);
    }

    fn flush(ctx: *anyopaque) Error!void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.flushes += 1;
        if (f.fail) |e| return e;
    }
};

var disk_bytes: [64 * 512]u8 = undefined;

test "a read inside the device reaches the driver; one outside it never does" {
    var f = Fake.init(&disk_bytes, 512);
    const d = f.device();
    var buf: [4 * 512]u8 = undefined;
    try d.read(60, 4, &buf); // the last four blocks
    try expectEqualSlices(u8, disk_bytes[60 * 512 ..], &buf);
    try expectEqual(1, f.reads);

    try expectError(error.OutOfRange, d.read(61, 4, &buf)); // one past the end
    try expectError(error.OutOfRange, d.read(64, 1, buf[0..512]));
    try expectError(error.OutOfRange, d.read(std.math.maxInt(u64), 1, buf[0..512])); // lba + count overflows
    try expectError(error.OutOfRange, d.read(std.math.maxInt(u64) - 1, 4, &buf));
    try expectError(error.OutOfRange, d.read(0, 0, buf[0..0])); // no blocks
    try expectEqual(1, f.reads);
}

test "the buffer must be exactly the blocks' size" {
    var f = Fake.init(&disk_bytes, 512);
    const d = f.device();
    var buf: [3 * 512]u8 = undefined;
    try expectError(error.BadBuffer, d.read(0, 2, &buf)); // larger
    try expectError(error.BadBuffer, d.read(0, 4, &buf)); // smaller
    try expectError(error.BadBuffer, d.read(0, 1, buf[0..511]));
    try expectError(error.BadBuffer, d.write(0, 1, buf[0..513]));
    try expectEqual(0, f.reads + f.writes);
    try d.read(0, 3, &buf);
}

test "the largest request there can be is refused for its buffer, without overflow" {
    var f = Fake.init(&disk_bytes, 512);
    var d = f.device();
    d.blocks = std.math.maxInt(u64); // claims to be huge
    d.block_size = 1 << 31;
    var buf: [512]u8 = undefined;
    // maxInt(u32) blocks of 2 GiB: nearly 2^63 bytes, still counted exactly.
    try expectError(error.BadBuffer, d.read(0, std.math.maxInt(u32), &buf));
    try expectError(error.BadBuffer, d.read(std.math.maxInt(u64) - std.math.maxInt(u32), std.math.maxInt(u32), &buf));
    try expectError(error.OutOfRange, d.read(std.math.maxInt(u64) - 1, 2, &buf));
    try expectEqual(0, f.reads);
}

test "writes are checked like reads; a device without write is read-only" {
    var f = Fake.init(&disk_bytes, 512);
    const d = f.device();
    const data: [512]u8 = @splat(0x5A);
    try d.write(10, 1, &data);
    try expectEqualSlices(u8, &data, disk_bytes[10 * 512 ..][0..512]);
    try expectError(error.OutOfRange, d.write(64, 1, &data));
    try expectError(error.OutOfRange, d.write(0, 0, data[0..0]));
    try expectEqual(1, f.writes);

    var ro = d;
    ro.ops = &Fake.read_only_ops;
    try expectError(error.ReadOnly, ro.write(10, 1, &data));
    try expectError(error.ReadOnly, ro.write(64, 1, &data)); // read-only comes first
    try ro.flush(); // nothing to flush
    try expectEqual(1, f.writes);
    try expectEqual(0, f.flushes);
    try d.flush();
    try expectEqual(1, f.flushes);
}

test "the driver's errors come back as they are" {
    var f = Fake.init(&disk_bytes, 512);
    const d = f.device();
    var buf: [512]u8 = undefined;
    f.fail = error.Io;
    try expectError(error.Io, d.read(0, 1, &buf));
    try expectError(error.Io, d.write(0, 1, &buf));
    try expectError(error.Io, d.flush());
    f.fail = error.NoDevice;
    try expectError(error.NoDevice, d.read(0, 1, &buf));
    f.fail = null;
    f.bad_block = 5;
    var two: [1024]u8 = undefined;
    try expectError(error.Io, d.read(4, 2, &two));
    try d.read(3, 2, &two);
}

test "geometry: a power of two of at least 512 bytes" {
    var f = Fake.init(&disk_bytes, 512);
    var d = f.device();
    try expect(d.valid());
    for ([_]u32{ 0, 1, 256, 511, 513, 1000, 3 << 10 }) |bs| {
        d.block_size = bs;
        try expect(!d.valid());
    }
    for ([_]u32{ 512, 1024, 4096, 1 << 16 }) |bs| {
        d.block_size = bs;
        try expect(d.valid());
    }
    d.block_size = 4096;
    d.blocks = std.math.maxInt(u64);
    try expectEqual(null, d.bytes());
}

test "readBytes: any range, through one block of scratch at the edges" {
    var f = Fake.init(&disk_bytes, 512);
    const d = f.device();
    var scratch: [512]u8 = undefined;
    var buf: [3000]u8 = undefined;
    const cases = [_][2]usize{
        .{ 0, 1 },     .{ 0, 512 },    .{ 0, 513 },    .{ 511, 1 },  .{ 511, 2 },          .{ 100, 300 },
        .{ 100, 412 }, .{ 100, 2000 }, .{ 512, 1536 }, .{ 1, 3000 }, .{ 64 * 512 - 1, 1 }, .{ 64 * 512 - 3000, 3000 },
    };
    for (cases) |c| {
        @memset(&buf, 0xEE);
        try block.device.readBytes(&d, c[0], buf[0..c[1]], &scratch);
        try expectEqualSlices(u8, disk_bytes[c[0]..][0..c[1]], buf[0..c[1]]);
    }
    // Whole blocks in the middle go to the driver in one request.
    f.reads = 0;
    try block.device.readBytes(&d, 100, buf[0..2000], &scratch);
    try expectEqual(3, f.reads); // the partial first block, three whole ones, the partial last one
    f.reads = 0;
    try block.device.readBytes(&d, 1024, buf[0..2048], &scratch);
    try expectEqual(1, f.reads);
    try expectEqual(4, f.last_count);
}

test "readBytes and writeBytes refuse what is past the end, a wrong scratch and a read-only device" {
    var f = Fake.init(&disk_bytes, 512);
    const d = f.device();
    var scratch: [512]u8 = undefined;
    var buf: [16]u8 = undefined;
    try expectError(error.OutOfRange, block.device.readBytes(&d, 64 * 512 - 15, &buf, &scratch));
    try expectError(error.OutOfRange, block.device.readBytes(&d, 64 * 512, buf[0..1], &scratch));
    try expectError(error.OutOfRange, block.device.readBytes(&d, std.math.maxInt(u64) - 3, &buf, &scratch));
    try expectError(error.BadBuffer, block.device.readBytes(&d, 0, &buf, scratch[0..511]));
    try expectError(error.OutOfRange, block.device.writeBytes(&d, 64 * 512 - 15, &buf, &scratch));
    try expectError(error.BadBuffer, block.device.writeBytes(&d, 0, &buf, scratch[0..256]));
    // A wrong scratch is refused before anything is read, even when the
    // range starts with whole blocks that would not need it.
    var big: [600]u8 = undefined;
    try expectError(error.BadBuffer, block.device.readBytes(&d, 0, &big, scratch[0..511]));
    try expectError(error.BadBuffer, block.device.writeBytes(&d, 0, &big, scratch[0..511]));
    try expectEqual(0, f.reads + f.writes);
    // Nothing asked: nothing done, wherever.
    try block.device.readBytes(&d, std.math.maxInt(u64), buf[0..0], &scratch);
    var ro = d;
    ro.ops = &Fake.read_only_ops;
    try expectError(error.ReadOnly, block.device.writeBytes(&ro, 0, &buf, &scratch));
    try expectEqual(0, f.reads + f.writes);
}

test "writeBytes changes exactly the bytes asked, keeping the rest of the edge blocks" {
    var f = Fake.init(&disk_bytes, 512);
    const d = f.device();
    var scratch: [512]u8 = undefined;
    var model: [64 * 512]u8 = disk_bytes;
    var data: [3000]u8 = undefined;
    const cases = [_][2]usize{ .{ 0, 1 }, .{ 511, 2 }, .{ 100, 300 }, .{ 512, 512 }, .{ 700, 2500 }, .{ 64 * 512 - 1, 1 }, .{ 3, 3000 } };
    for (cases, 0..) |c, k| {
        for (data[0..c[1]], 0..) |*b, i| b.* = @truncate(k * 31 + i);
        try block.device.writeBytes(&d, c[0], data[0..c[1]], &scratch);
        @memcpy(model[c[0]..][0..c[1]], data[0..c[1]]);
        try expectEqualSlices(u8, &model, &disk_bytes);
    }
}

test "a failing block stops the byte-range helpers with the driver's error" {
    var f = Fake.init(&disk_bytes, 512);
    const d = f.device();
    var scratch: [512]u8 = undefined;
    var buf: [2048]u8 = undefined;
    f.bad_block = 2;
    try expectError(error.Io, block.device.readBytes(&d, 100, &buf, &scratch)); // in the middle
    try expectError(error.Io, block.device.readBytes(&d, 1100, buf[0..10], &scratch)); // a partial block
    try expectError(error.Io, block.device.writeBytes(&d, 1000, buf[0..100], &scratch)); // read-modify-write
    try block.device.readBytes(&d, 0, buf[0..1024], &scratch); // the blocks before it are fine
}

test "a device of 4096-byte blocks" {
    var bytes: [8 * 4096]u8 = undefined;
    var f = Fake.init(&bytes, 4096);
    const d = f.device();
    var scratch: [4096]u8 = undefined;
    var buf: [5000]u8 = undefined;
    try block.device.readBytes(&d, 4000, &buf, &scratch);
    try expectEqualSlices(u8, bytes[4000..][0..5000], &buf);
    try expectError(error.BadBuffer, block.device.readBytes(&d, 0, &buf, scratch[0..512]));
    try expectError(error.BadBuffer, d.read(0, 1, scratch[0..512]));
}

test "a partition's device knows its disk; a disk is no partition" {
    var f = Fake.init(&disk_bytes, 512);
    const disk = f.device();
    var p = try Partition.init(&disk, 10, 20);
    const d = p.device("fake0p1");
    try expect(Partition.diskOf(&d) == &disk);
    try expect(Partition.diskOf(&disk) == null);
}

test "a partition is a window of its disk, refused past its end" {
    var f = Fake.init(&disk_bytes, 512);
    const disk = f.device();
    var p = try Partition.init(&disk, 10, 20);
    const d = p.device("fake0p1");
    try expectEqual(20, d.blocks);
    try expectEqual(512, d.block_size);
    var buf: [2 * 512]u8 = undefined;
    try d.read(0, 2, &buf);
    try expectEqualSlices(u8, disk_bytes[10 * 512 ..][0..1024], &buf);
    try expectEqual(10, f.last_lba);
    try d.read(18, 2, &buf);
    try expectEqual(28, f.last_lba);
    try expectError(error.OutOfRange, d.read(19, 2, &buf));
    try expectError(error.OutOfRange, d.read(std.math.maxInt(u64), 1, buf[0..512]));

    // Writes land in the window; flushing the partition flushes the disk.
    const data: [512]u8 = @splat(0x33);
    try d.write(19, 1, &data);
    try expectEqualSlices(u8, &data, disk_bytes[29 * 512 ..][0..512]);
    try d.flush();
    try expectEqual(1, f.flushes);
    try expectError(error.OutOfRange, d.write(20, 1, &data));

    // Even a partition device made by hand to claim more than it has is
    // stopped: by its own bounds, then by the disk's.
    var lie: Partition = .{ .disk = &disk, .first = 60, .blocks = 10 };
    var ld = lie.device("liar");
    try expectError(error.OutOfRange, ld.read(5, 1, buf[0..512]));
    ld.blocks = 100;
    try expectError(error.OutOfRange, ld.read(50, 1, buf[0..512]));
    // A device claiming more than its partition, where the disk has the
    // blocks: only the partition's own bounds stop it.
    var small = try Partition.init(&disk, 10, 20);
    var sd = small.device("small");
    sd.blocks = 40;
    f.reads = 0;
    try expectError(error.OutOfRange, sd.read(25, 1, buf[0..512]));
    try expectError(error.OutOfRange, sd.read(19, 2, &buf));
    try expectError(error.OutOfRange, sd.write(20, 1, &data));
    try expectEqual(0, f.reads);
}

test "a partition must be on its disk and not empty; it is read-only on a read-only disk" {
    var f = Fake.init(&disk_bytes, 512);
    var disk = f.device();
    try expectError(error.OutOfRange, Partition.init(&disk, 60, 5));
    try expectError(error.OutOfRange, Partition.init(&disk, 0, 0));
    try expectError(error.OutOfRange, Partition.init(&disk, std.math.maxInt(u64), 2));
    _ = try Partition.init(&disk, 0, 64);
    disk.ops = &Fake.read_only_ops;
    var p = try Partition.init(&disk, 0, 64);
    const d = p.device("ro");
    const data: [512]u8 = @splat(0);
    try expectError(error.ReadOnly, d.write(0, 1, &data));
}

test "the memory device reads and writes its bytes; a read-only one refuses writes" {
    var bytes: [4 * 512]u8 = @splat(0);
    var m: block.memory.Memory = .{ .bytes = &bytes, .block_size = 512 };
    const d = m.device("ram0");
    try expectEqual(4, d.blocks);
    const data: [512]u8 = @splat(7);
    try d.write(3, 1, &data);
    var buf: [512]u8 = undefined;
    try d.read(3, 1, &buf);
    try expectEqualSlices(u8, &data, &buf);
    m.read_only = true;
    const ro = m.device("ram1");
    try expectError(error.ReadOnly, ro.write(0, 1, &data));
}

test "the table: names, geometry, duplicates and its size" {
    var bytes: [4 * 512]u8 = @splat(0);
    var m: block.memory.Memory = .{ .bytes = &bytes, .block_size = 512 };
    var t: block.table.Table(3) = .{};
    var name_buf = "ram0".*;
    const a = try t.add(m.device(&name_buf));
    name_buf[3] = 'X'; // the table keeps its own copy of the name
    try expectEqualSlices(u8, "ram0", a.name);
    try expectEqual(a, t.find("ram0").?);
    try expectEqual(null, t.find("ram0X"));
    try expectEqual(null, t.find("ram"));
    try expectError(error.Exists, t.add(m.device("ram0")));
    try expectError(error.BadName, t.add(m.device("")));
    try expectError(error.BadName, t.add(m.device("a/b")));
    try expectError(error.BadName, t.add(m.device(comptime rep("a", block.table.MAX_NAME + 1))));
    _ = try t.add(m.device(comptime rep("a", block.table.MAX_NAME)));
    var bad = m.device("bad");
    bad.block_size = 1000;
    try expectError(error.BadGeometry, t.add(bad));
    _ = try t.add(m.device("nvme0n1p1"));
    try expectError(error.Full, t.add(m.device("one-more")));
    try expectEqualSlices(u8, "nvme0n1p1", t.at(2).?.name);
    try expectEqual(null, t.at(3));
    // A device found reads through its driver.
    var buf: [512]u8 = undefined;
    try t.find("nvme0n1p1").?.read(0, 1, &buf);
}

test "partitions are named as Linux names them, and never longer than a name may be" {
    var buf: [block.table.MAX_NAME]u8 = undefined;
    try expectEqualSlices(u8, "nvme0n1p1", block.table.partitionName(&buf, "nvme0n1", 1).?);
    try expectEqualSlices(u8, "sda12", block.table.partitionName(&buf, "sda", 12).?);
    try expectEqualSlices(u8, "mmcblk0p128", block.table.partitionName(&buf, "mmcblk0", 128).?);
    const long = comptime rep("d", block.table.MAX_NAME - 3);
    try expectEqualSlices(u8, long ++ "128", block.table.partitionName(&buf, long, 128).?);
    try expectEqual(null, block.table.partitionName(&buf, long, 1000));
    try expect(block.table.validName(block.table.partitionName(&buf, "nvme0n1", 7).?));
}

/// `s` written `n` times over.
fn rep(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    comptime {
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        const final = out;
        return &final;
    }
}

// A request started, and ended by the driver later (`start_pages`)

var started_lba: u64 = 0;
var started_count: u32 = 0;
var started_writing = false;
var finished: usize = 0;
var finished_code: u16 = 0;
/// The request the fake driver has in flight, ended by `fakeInterrupt`.
var in_flight: ?*block.device.Ending = null;

fn fakeStart(_: *anyopaque, lba: u64, count: u32, _: []const *const block.device.Page, writing: bool, e: *block.device.Ending) Error!void {
    started_lba = lba;
    started_count = count;
    started_writing = writing;
    e.driver.words[0] = lba;
    in_flight = e;
}

/// What the driver's interrupt does: the request ends, block 13 with an error.
fn fakeInterrupt() void {
    const e = in_flight.?;
    in_flight = null;
    e.done(e, if (e.driver.words[0] == 13) block.device.codeOf(error.Io) else 0);
}

fn noteEnd(_: *block.device.Ending, code: u16) callconv(.c) void {
    finished += 1;
    finished_code = code;
}

test "a request started on a partition is the disk's, moved to where the partition is; a device whose calls wait says it cannot" {
    var f = Fake.init(&disk_bytes, 512);
    var disk = f.device();
    var page: block.device.Page = undefined;
    const pages = [_]*const block.device.Page{&page};
    var ending: block.device.Ending = .{ .done = noteEnd };
    // No such driver: not started, to be made the waiting way.
    try expectError(error.NoDevice, disk.startPages(0, 8, &pages, false, &ending));
    var ops = disk.ops.*;
    ops.start_pages = fakeStart;
    disk.ops = &ops;
    var p = try Partition.init(&disk, 10, 20);
    const d = p.device("fake0p1");
    finished = 0;
    try d.startPages(2, 8, &pages, true, &ending);
    try expectEqual(@as(u64, 12), started_lba);
    try expectEqual(@as(u32, 8), started_count);
    try expect(started_writing);
    try expectEqual(0, finished); // not ended until the driver says so
    fakeInterrupt();
    try expectEqual(1, finished);
    try block.device.errorOf(finished_code);
    // The driver's error comes back as it is.
    try d.startPages(3, 8, &pages, false, &ending);
    fakeInterrupt();
    try expectEqual(2, finished);
    try expectError(error.Io, block.device.errorOf(finished_code));
    // Checked like any request: past the partition's end, or with pages
    // that are not the blocks' size, it never reaches the driver.
    started_lba = 0;
    try expectError(error.OutOfRange, d.startPages(16, 8, &pages, false, &ending));
    try expectError(error.BadBuffer, d.startPages(0, 16, &pages, false, &ending));
    try expectEqual(@as(u64, 0), started_lba);
    try expectEqual(null, in_flight);
    // Every error has a code, and the code is the error again.
    inline for (.{ error.OutOfRange, error.BadBuffer, error.Io, error.ReadOnly, error.NoDevice }) |err| {
        try expectError(err, block.device.errorOf(block.device.codeOf(err)));
    }
}
