//! Host tests for the hardware-independent half of the NVMe driver
//! (`src/drivers/nvme_cmd.zig`): PRP entries for buffers of every shape,
//! the transfer size from MDTS, Identify data checked, status codes, the
//! controller's health, doorbells, and the queues: cursors that wrap,
//! command IDs, and completions from a fake controller that also lies.

const std = @import("std");
const nc = @import("nvme_cmd");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const PAGE = nc.PAGE;

/// Fake page tables: virtual page `i` from `base` is at physical page
/// `phys[i]`, so a buffer is scattered over physical memory; anything
/// else is unmapped.
const FakePages = struct {
    base: u64,
    frames: []const u64,

    pub fn phys(p: FakePages, virt: u64) ?u64 {
        if (virt < p.base) return null;
        const i = (virt - p.base) / PAGE;
        if (i >= p.frames.len) return null;
        return p.frames[i] + virt % PAGE;
    }
};

const scattered = [_]u64{ 0x9000, 0x3000, 0x7_0000, 0x1000, 0x55000, 0x2000, 0xA000, 0x4000, 0x6000 };
const fake: FakePages = .{ .base = 0xFFFF_9000_0000_0000, .frames = &scattered };

test "pages a buffer spans" {
    try expectEqual(0, nc.pagesSpanned(0, 0));
    try expectEqual(1, nc.pagesSpanned(0, 1));
    try expectEqual(1, nc.pagesSpanned(0, PAGE));
    try expectEqual(2, nc.pagesSpanned(0, PAGE + 1));
    try expectEqual(2, nc.pagesSpanned(PAGE - 512, 1024));
    try expectEqual(1, nc.pagesSpanned(PAGE - 512, 512));
    try expectEqual(3, nc.pagesSpanned(PAGE - 512, PAGE + 1024));
    try expectEqual(513, nc.pagesSpanned(512, 512 * PAGE));
    try expect(!nc.needsList(PAGE - 512, PAGE + 512));
    try expect(nc.needsList(PAGE - 512, PAGE + 513));
}

test "PRP: one page, two pages, and an offset into the first" {
    var list: [512]u64 = undefined;
    // One block at the start of a page: PRP1 only.
    var p = try nc.buildPrps(fake.base, 512, fake, &list, 0xDEAD000);
    try expectEqual(0x9000, p.prp1);
    try expectEqual(0, p.prp2);
    try expectEqual(0, p.list_entries);
    // A whole page from an offset ends in the second page: PRP2 is it.
    p = try nc.buildPrps(fake.base + 512, PAGE, fake, &list, 0xDEAD000);
    try expectEqual(0x9000 + 512, p.prp1);
    try expectEqual(0x3000, p.prp2);
    try expectEqual(0, p.list_entries);
    // The last block of a page and the first of the next.
    p = try nc.buildPrps(fake.base + PAGE - 512, 1024, fake, &list, 0xDEAD000);
    try expectEqual(0x9000 + PAGE - 512, p.prp1);
    try expectEqual(0x3000, p.prp2);
    // Exactly two pages, aligned.
    p = try nc.buildPrps(fake.base, 2 * PAGE, fake, &list, 0xDEAD000);
    try expectEqual(0x3000, p.prp2);
    try expectEqual(0, p.list_entries);
}

test "PRP: more than two pages go in a list, page-aligned, in order" {
    var list: [512]u64 = @splat(0xAAAA);
    // Three pages aligned: PRP2 is the list, with pages 2 and 3.
    var p = try nc.buildPrps(fake.base, 3 * PAGE, fake, &list, 0xDEAD000);
    try expectEqual(0x9000, p.prp1);
    try expectEqual(0xDEAD000, p.prp2);
    try expectEqual(2, p.list_entries);
    try expectEqual(0x3000, list[0]);
    try expectEqual(0x7_0000, list[1]);
    try expectEqual(0xAAAA, list[2]); // nothing written past the entries
    // From an offset, two pages long, touching three: a list of two.
    p = try nc.buildPrps(fake.base + 1024, 2 * PAGE, fake, &list, 0xDEAD000);
    try expectEqual(0x9000 + 1024, p.prp1);
    try expectEqual(2, p.list_entries);
    // All nine pages.
    p = try nc.buildPrps(fake.base + 4, 9 * PAGE - 4, fake, &list, 0xDEAD000);
    try expectEqual(8, p.list_entries);
    for (scattered[1..], list[0..8]) |want, got| {
        try expectEqual(want, got);
        try expectEqual(0, got % PAGE);
    }
}

test "PRP: refused buffers" {
    var list: [512]u64 = undefined;
    try expectError(error.Empty, nc.buildPrps(fake.base, 0, fake, &list, 0));
    try expectError(error.Misaligned, nc.buildPrps(fake.base + 1, 512, fake, &list, 0));
    try expectError(error.Misaligned, nc.buildPrps(fake.base + 2, 512, fake, &list, 0));
    // Dword aligned is enough (PRP1's offset).
    _ = try nc.buildPrps(fake.base + 4, 512, fake, &list, 0);
    // A page past the mapping: in PRP1, PRP2 or the list.
    try expectError(error.Unmapped, nc.buildPrps(fake.base - PAGE, 512, fake, &list, 0));
    try expectError(error.Unmapped, nc.buildPrps(fake.base + 8 * PAGE, 2 * PAGE, fake, &list, 0));
    try expectError(error.Unmapped, nc.buildPrps(fake.base + 7 * PAGE, 3 * PAGE, fake, &list, 0));
    // More pages than the list holds.
    var small: [3]u64 = undefined;
    _ = try nc.buildPrps(fake.base, 4 * PAGE, fake, &small, 0);
    try expectError(error.TooLong, nc.buildPrps(fake.base, 5 * PAGE, fake, &small, 0));
    try expectError(error.TooLong, nc.buildPrps(fake.base + 512, 4 * PAGE, fake, &small, 0));
}

test "PRP: the largest transfer fits in one list page, from any offset" {
    var list: [PAGE / 8]u64 = undefined;
    var phys: [520]u64 = undefined;
    for (&phys, 0..) |*p, i| p.* = 0x10_0000 + i * PAGE;
    const big: FakePages = .{ .base = 0xFFFF_9000_0000_0000, .frames = &phys };
    var p = try nc.buildPrps(big.base, nc.MAX_TRANSFER, big, &list, 0x5000);
    try expectEqual(511, p.list_entries);
    p = try nc.buildPrps(big.base + PAGE - 4, nc.MAX_TRANSFER, big, &list, 0x5000);
    try expectEqual(512, p.list_entries);
    try expectEqual(0x10_0000 + PAGE, list[0]);
    try expectEqual(0x10_0000 + 512 * PAGE, list[511]);
}

test "the transfer size from MDTS, and the blocks a command moves" {
    try expectEqual(nc.MAX_TRANSFER, nc.maxTransfer(0)); // no limit: the driver's own
    try expectEqual(8192, nc.maxTransfer(1));
    try expectEqual(512 * 1024, nc.maxTransfer(7)); // QEMU's default
    try expectEqual(2 * 1024 * 1024, nc.maxTransfer(9));
    try expectEqual(nc.MAX_TRANSFER, nc.maxTransfer(10));
    try expectEqual(nc.MAX_TRANSFER, nc.maxTransfer(255));
    try expectEqual(1024, nc.maxBlocks(nc.maxTransfer(7), 512));
    try expectEqual(128, nc.maxBlocks(nc.maxTransfer(7), 4096));
    try expectEqual(1, nc.maxBlocks(4096, 4096));
    try expectEqual(1, nc.maxBlocks(4096, 8192)); // never zero
}

/// Identify Controller data that the driver accepts.
fn controllerData() [4096]u8 {
    var id: [4096]u8 = @splat(0);
    id[77] = 7; // MDTS
    id[512] = 0x66; // SQES: 64 bytes
    id[513] = 0x44; // CQES: 16 bytes
    std.mem.writeInt(u32, id[516..520], 1, .little); // NN
    id[525] = 1; // VWC present
    return id;
}

test "Identify Controller" {
    var id = controllerData();
    var c = try nc.parseController(&id);
    try expectEqual(512 * 1024, c.max_transfer);
    try expect(c.volatile_cache);
    try expectEqual(1, c.namespaces);
    id[525] = 0;
    id[77] = 0;
    c = try nc.parseController(&id);
    try expect(!c.volatile_cache);
    try expectEqual(nc.MAX_TRANSFER, c.max_transfer);
    // Entry sizes the driver does not use, no namespace.
    id = controllerData();
    id[512] = 0x77; // smallest submission entry 128 bytes
    try expectError(error.EntrySize, nc.parseController(&id));
    id = controllerData();
    id[513] = 0x33; // completions of 8 bytes at most
    try expectError(error.EntrySize, nc.parseController(&id));
    id = controllerData();
    std.mem.writeInt(u32, id[516..520], 0, .little);
    try expectError(error.NoNamespace, nc.parseController(&id));
}

test "Identify Controller: the model number, trimmed and printable" {
    var id = controllerData();
    @memset(id[24..64], ' ');
    @memcpy(id[24..][0..14], "QEMU NVMe Ctrl");
    const c = try nc.parseController(&id);
    var buf: [40]u8 = undefined;
    try std.testing.expectEqualStrings("QEMU NVMe Ctrl", nc.modelText(&c.model, &buf));
    id[24] = 0x1B; // an escape sequence's first byte
    const d = try nc.parseController(&id);
    try std.testing.expectEqualStrings("?EMU NVMe Ctrl", nc.modelText(&d.model, &buf));
}

/// Identify Namespace data: `blocks` blocks, formats `formats` (each
/// metadata size and LBADS), the one in use `index`.
fn namespaceData(blocks: u64, formats: []const [2]u16, index: u8) [4096]u8 {
    var id: [4096]u8 = @splat(0);
    std.mem.writeInt(u64, id[0..8], blocks, .little);
    id[25] = @intCast(formats.len - 1);
    id[26] = (index & 0xF) | ((index >> 4) << 5);
    for (formats, 0..) |f, i| std.mem.writeInt(u32, id[128 + i * 4 ..][0..4], f[0] | (@as(u32, f[1]) << 16), .little);
    return id;
}

test "Identify Namespace: geometry, the format in use, metadata refused" {
    var id = namespaceData(16384, &.{.{ 0, 9 }}, 0);
    var ns = try nc.parseNamespace(&id);
    try expectEqual(16384, ns.blocks);
    try expectEqual(512, ns.block_size);
    // The second of two formats: 4 KiB.
    id = namespaceData(1000, &.{ .{ 0, 9 }, .{ 0, 12 } }, 1);
    ns = try nc.parseNamespace(&id);
    try expectEqual(4096, ns.block_size);
    // A format index above 15, in FLBAS bits 5-6.
    var formats: [20][2]u16 = @splat(.{ 0, 9 });
    formats[17] = .{ 0, 12 };
    id = namespaceData(8, &formats, 17);
    try expectEqual(4096, (try nc.parseNamespace(&id)).block_size);
    // Refused: inactive, a format not listed, metadata, odd block sizes.
    id = namespaceData(0, &.{.{ 0, 9 }}, 0);
    try expectError(error.Inactive, nc.parseNamespace(&id));
    id = namespaceData(8, &.{.{ 0, 9 }}, 1);
    try expectError(error.BadFormat, nc.parseNamespace(&id));
    id = namespaceData(8, &.{ .{ 0, 9 }, .{ 8, 9 } }, 1);
    try expectError(error.Metadata, nc.parseNamespace(&id));
    id = namespaceData(8, &.{.{ 64, 12 }}, 0);
    try expectError(error.Metadata, nc.parseNamespace(&id));
    id = namespaceData(8, &.{.{ 0, 8 }}, 0);
    try expectError(error.BlockSize, nc.parseNamespace(&id));
    id = namespaceData(8, &.{.{ 0, 13 }}, 0);
    try expectError(error.BlockSize, nc.parseNamespace(&id));
    id = namespaceData(8, &.{.{ 0, 0 }}, 0);
    try expectError(error.BlockSize, nc.parseNamespace(&id));
    // A size in bytes past 2^64.
    id = namespaceData(std.math.maxInt(u64) / 512 + 1, &.{.{ 0, 9 }}, 0);
    try expectError(error.TooLarge, nc.parseNamespace(&id));
    id = namespaceData(std.math.maxInt(u64) / 512, &.{.{ 0, 9 }}, 0);
    _ = try nc.parseNamespace(&id);
}

test "status codes become outcomes" {
    try expectEqual(nc.Outcome.ok, nc.outcome(0));
    try expectEqual(nc.Outcome.out_of_range, nc.outcome(0x080));
    try expectEqual(nc.Outcome.out_of_range, nc.outcome(0x080 | 0x4000)); // with DNR, as QEMU sends it
    try expectEqual(nc.Outcome.read_only, nc.outcome(0x182));
    try expectEqual(nc.Outcome.read_only, nc.outcome(0x020));
    try expectEqual(nc.Outcome.io_error, nc.outcome(0x001)); // invalid opcode
    try expectEqual(nc.Outcome.io_error, nc.outcome(0x002)); // invalid field
    try expectEqual(nc.Outcome.io_error, nc.outcome(0x281)); // unrecovered read error
    try expectEqual(nc.Outcome.io_error, nc.outcome(0x280)); // write fault
    try expectEqual(nc.Outcome.io_error, nc.outcome(0x013)); // invalid PRP offset
    try expectEqual(nc.Outcome.ok, nc.outcome(0x2000 | 0x4000)); // More and DNR alone: still success
    try expectEqual(nc.Outcome.aborted, nc.outcome(nc.DRIVER_ABORTED));
    try expect(nc.doNotRetry(0x4080) and !nc.doNotRetry(0x0080));
    try expectEqual(2, nc.statusType(0x281));
    try expectEqual(0x81, nc.statusCode(0x281));
}

test "the controller's health from CSTS" {
    try expectEqual(nc.Health.ready, nc.health(1));
    try expectEqual(nc.Health.not_ready, nc.health(0));
    try expectEqual(nc.Health.fatal, nc.health(3));
    try expectEqual(nc.Health.fatal, nc.health(2));
    try expectEqual(nc.Health.gone, nc.health(0xFFFF_FFFF));
    try expectEqual(nc.Health.ready, nc.health(1 | (1 << 4))); // shutdown status bits do not matter
}

test "doorbells and CAP.TO" {
    try expectEqual(0x1000, nc.doorbellOffset(0, false, 0));
    try expectEqual(0x1004, nc.doorbellOffset(0, true, 0));
    try expectEqual(0x1008, nc.doorbellOffset(1, false, 0));
    try expectEqual(0x100C, nc.doorbellOffset(1, true, 0));
    // A stride of 4 << DSTRD.
    try expectEqual(0x1000 + 3 * 16, nc.doorbellOffset(1, true, 2));
    try expectEqual(0x1000 + 3 * (4 << 15), nc.doorbellOffset(1, true, 15));
    try expectEqual(7500, nc.readyTimeoutMs(@as(u64, 0xF) << 24)); // QEMU's 15
    try expectEqual(500, nc.readyTimeoutMs(0));
    try expectEqual(255 * 500, nc.readyTimeoutMs(0xFF << 24 | 0xFFFF));
}

test "submission cursor wraps" {
    var c: nc.SqCursor = .{ .size = 4 };
    try expectEqual(0, c.push());
    try expectEqual(1, c.push());
    try expectEqual(2, c.push());
    try expectEqual(3, c.push());
    try expectEqual(0, c.tail);
    try expectEqual(0, c.push());
    try expectEqual(1, c.tail);
}

test "completion cursor wraps and flips its phase" {
    var c: nc.CqCursor = .{ .size = 3 };
    try expectEqual(1, c.phase);
    c.advance();
    c.advance();
    try expectEqual(2, c.head);
    try expectEqual(1, c.phase);
    c.advance();
    try expectEqual(0, c.head);
    try expectEqual(0, c.phase);
    for (0..3) |_| c.advance();
    try expectEqual(1, c.phase);
}

test "command IDs: taken, finished, released, never two at once" {
    var s: nc.Slots(4) = .{};
    const a = s.take().?;
    const b = s.take().?;
    try expect(a != b);
    _ = s.take().?;
    _ = s.take().?;
    try expectEqual(null, s.take());
    try expectEqual(4, s.in_use);
    try expect(s.finish(b, 0x80));
    try expect(s.isDone(b));
    try expectEqual(0x80, s.status[b]);
    try expect(!s.finish(b, 0)); // twice
    try expect(!s.finish(4, 0)); // not an ID
    try expect(!s.finish(0xFFFF, 0));
    try expectEqual(null, s.take()); // done is not free until released
    s.release(b);
    try expectEqual(b, s.take().?);
    try expect(!s.isDone(b));
    // Failing everything in flight.
    const set = s.finishAll(nc.DRIVER_ABORTED);
    try expectEqual(0b1111, set);
    for (0..4) |i| try expectEqual(nc.DRIVER_ABORTED, s.status[i]);
    try expectEqual(0, s.finishAll(0)); // none busy any more
    for (0..4) |i| s.release(@intCast(i));
    try expectEqual(0, s.in_use);
}

/// A fake controller's completion queue.
fn Fake(comptime size: u16) type {
    return struct {
        const Self = @This();
        entries: [size]nc.Cqe = @splat(.{ .dw0 = 0, .dw1 = 0, .sq_head = 0, .sq_id = 0, .cid = 0, .status = 0 }),
        tail: u16 = 0,
        phase: u1 = 1,

        /// Post the completion of `cid` with `status` (15 bits), as a controller does.
        fn post(f: *Self, sq_id: u16, cid: u16, status: u16) void {
            f.entries[f.tail] = .{ .dw0 = 0, .dw1 = 0, .sq_head = 0, .sq_id = sq_id, .cid = cid, .status = (status << 1) | f.phase };
            f.tail += 1;
            if (f.tail == size) {
                f.tail = 0;
                f.phase ^= 1;
            }
        }

        fn queue(f: *Self) []volatile nc.Cqe {
            return &f.entries;
        }
    };
}

test "reap: completions in any order, around the queue many times" {
    var f: Fake(4) = .{};
    var cur: nc.CqCursor = .{ .size = 4 };
    var s: nc.Slots(3) = .{};
    var rounds: usize = 0;
    while (rounds < 10) : (rounds += 1) {
        const a = s.take().?;
        const b = s.take().?;
        const c = s.take().?;
        try expectEqual(nc.Reaped{}, nc.reap(f.queue(), &cur, &s, 1)); // nothing yet
        f.post(1, c, 0);
        f.post(1, a, 0x281);
        var r = nc.reap(f.queue(), &cur, &s, 1);
        try expectEqual(2, r.consumed);
        try expect(!r.bad);
        try expectEqual((@as(u64, 1) << @intCast(a)) | (@as(u64, 1) << @intCast(c)), r.completed);
        try expectEqual(0x281, s.status[a]);
        try expect(!s.isDone(b));
        f.post(1, b, 0);
        r = nc.reap(f.queue(), &cur, &s, 1);
        try expectEqual(@as(u64, 1) << @intCast(b), r.completed);
        for ([_]u16{ a, b, c }) |x| s.release(x);
    }
    try expectEqual(f.tail, cur.head);
    try expectEqual(f.phase, cur.phase);
}

test "reap: a lying controller is caught, and nothing past it is taken" {
    var f: Fake(8) = .{};
    var cur: nc.CqCursor = .{ .size = 8 };
    var s: nc.Slots(4) = .{};
    const a = s.take().?;
    // An ID never given out.
    f.post(1, 3, 0);
    var r = nc.reap(f.queue(), &cur, &s, 1);
    try expect(r.bad);
    try expectEqual(0, r.consumed);
    try expectEqual(0, cur.head);
    // Out of range IDs, the wrong queue, the same command twice.
    f = .{};
    cur = .{ .size = 8 };
    f.post(1, 0xFFFF, 0);
    try expect(nc.reap(f.queue(), &cur, &s, 1).bad);
    f = .{};
    f.post(2, a, 0);
    try expect(nc.reap(f.queue(), &cur, &s, 1).bad);
    f = .{};
    f.post(1, a, 0);
    f.post(1, a, 0);
    r = nc.reap(f.queue(), &cur, &s, 1);
    try expect(r.bad);
    try expectEqual(1, r.consumed);
    try expect(s.isDone(a));
}

test "reap: never more than one pass around the queue" {
    // A controller that leaves every entry looking new (each pass's phase
    // in each entry) cannot keep the driver going.
    var f: Fake(4) = .{};
    var cur: nc.CqCursor = .{ .size = 4 };
    var s: nc.Slots(64) = .{};
    for (0..64) |_| _ = s.take().?;
    for (&f.entries, 0..) |*e, i| e.* = .{ .dw0 = 0, .dw1 = 0, .sq_head = 0, .sq_id = 1, .cid = @intCast(i), .status = 1 };
    const r = nc.reap(f.queue(), &cur, &s, 1);
    try expectEqual(4, r.consumed);
    try expect(!r.bad);
    // The next pass expects phase 0: the stale entries are not new.
    try expectEqual(nc.Reaped{}, nc.reap(f.queue(), &cur, &s, 1));
}

test "retry policy: success, Do Not Retry, the driver's own statuses, five tries at most" {
    try expectEqual(nc.Disposition.done, nc.decide(0, 0));
    try expectEqual(nc.Disposition.done, nc.decide(0x4000, 0)); // DNR alone: success
    try expectEqual(nc.Disposition.done, nc.decide(0, nc.MAX_RETRIES));
    // Statuses without DNR are sent again, up to MAX_RETRIES times.
    for ([_]u16{ 0x281, 0x280, 0x002, 0x080, 0x182, nc.ABORT_REQUESTED, nc.DRIVER_RESET, 0x0004 }) |s| {
        for (0..nc.MAX_RETRIES) |tries| try expectEqual(nc.Disposition.retry, nc.decide(s, @intCast(tries)));
        try expectEqual(nc.Disposition.fail, nc.decide(s, nc.MAX_RETRIES));
        // With DNR: at once.
        try expectEqual(nc.Disposition.fail, nc.decide(s | 0x4000, 0));
    }
    // CRD and More do not stop a retry.
    try expectEqual(nc.Disposition.retry, nc.decide(0x281 | 0x1000 | 0x2000, 0));
    // The driver's "given up" is never sent again.
    try expectEqual(nc.Disposition.fail, nc.decide(nc.DRIVER_ABORTED, 0));
    try expectEqual(5, nc.MAX_RETRIES); // Linux's nvme_core.max_retries
    // A command ended by a reset that has used its tries fails as an I/O error.
    try expectEqual(nc.Outcome.io_error, nc.outcome(nc.DRIVER_RESET));
    try expect(!nc.doNotRetry(nc.DRIVER_RESET) and !nc.doNotRetry(nc.DRIVER_ABORTED));
}

test "queues for the CPUs: one each, as many as granted, shared round again" {
    try expectEqual(1, nc.ioQueueCount(1, 63, 63));
    try expectEqual(4, nc.ioQueueCount(4, 63, 63));
    try expectEqual(2, nc.ioQueueCount(4, 1, 7)); // two submission queues granted
    try expectEqual(3, nc.ioQueueCount(4, 7, 2)); // three completion queues
    try expectEqual(1, nc.ioQueueCount(4, 0, 0));
    try expectEqual(1, nc.ioQueueCount(0, 63, 63));
    try expectEqual(nc.MAX_IO_QUEUES, nc.ioQueueCount(256, 0xFFFE, 0xFFFE));
    try expectEqual(@as(u32, 0x0003_0003), nc.queuesWanted(4));
    try expectEqual(@as(u32, 0), nc.queuesWanted(1));
    // CPU i to queue i, then round again.
    for (0..4) |c| try expectEqual(@as(u16, @intCast(c)), nc.queueForCpu(@intCast(c), 4));
    try expectEqual(0, nc.queueForCpu(4, 4));
    try expectEqual(1, nc.queueForCpu(5, 2));
    try expectEqual(0, nc.queueForCpu(3, 1));
    // Every queue used by some CPU, none by two, when there are as many.
    var used: [8]u8 = @splat(0);
    for (0..8) |c| used[nc.queueForCpu(@intCast(c), 8)] += 1;
    for (used) |u| try expectEqual(1, u);
}

test "MSI-X entries for the queues: their own, shared, or the admin queue's; each to its queue's CPU" {
    // Enough entries: queue i on entry i + 1.
    for (0..4) |i| try expectEqual(@as(u16, @intCast(i + 1)), nc.vectorEntry(@intCast(i), 65));
    try expectEqual(4, nc.vectorEntry(3, 5));
    // Two I/O entries for four queues: shared round-robin.
    try expectEqual(1, nc.vectorEntry(0, 3));
    try expectEqual(2, nc.vectorEntry(1, 3));
    try expectEqual(1, nc.vectorEntry(2, 3));
    try expectEqual(2, nc.vectorEntry(3, 3));
    // One entry: the admin queue's for all.
    for (0..4) |i| try expectEqual(0, nc.vectorEntry(@intCast(i), 1));
    try expectEqual(0, nc.vectorEntry(0, 0));
    // Entry 0 to the boot CPU; entry e to CPU e - 1, the first queue's
    // that uses it; to the boot CPU where that CPU is not up.
    try expectEqual(0, nc.entryCpu(0, 4));
    for (1..5) |e| try expectEqual(@as(u32, @intCast(e - 1)), nc.entryCpu(@intCast(e), 4));
    try expectEqual(0, nc.entryCpu(5, 4));
    try expectEqual(0, nc.entryCpu(2, 1));
    // With entries shared, the CPU an entry goes to submits to a queue on it.
    for (0..8) |q| {
        const e = nc.vectorEntry(@intCast(q), 3);
        const c = nc.entryCpu(e, 8);
        try expectEqual(e, nc.vectorEntry(nc.queueForCpu(c, 8), 3));
    }
}

test "command IDs: a completion kept with its result, a lost one reopened" {
    var s: nc.Slots(4) = .{};
    const a = s.take().?;
    try expect(s.finishWith(a, 0, 0xABCD));
    try expectEqual(0xABCD, s.result[a]);
    s.reopen(a); // as if it never came
    try expect(!s.isDone(a));
    try expect(s.finish(a, 0x281));
    try expectEqual(0x281, s.status[a]);
    s.release(a);
    // The completion's DW0 reaches the slot through `reap`.
    var f: Fake(4) = .{};
    var cur: nc.CqCursor = .{ .size = 4 };
    const b = s.take().?;
    f.post(1, b, 0);
    f.entries[0].dw0 = 0x0003_0001;
    const r = nc.reap(f.queue(), &cur, &s, 1);
    try expectEqual(1, r.consumed);
    try expectEqual(0x0003_0001, s.result[b]);
}

test "Identify Controller: SGLs taken or not (SGLS bits 0-1)" {
    var id = controllerData();
    try expect(!(try nc.parseController(&id)).sgl);
    std.mem.writeInt(u32, id[536..540], 0x0010_0001, .little); // QEMU's: no alignment needed
    try expect((try nc.parseController(&id)).sgl);
    std.mem.writeInt(u32, id[536..540], 0x2, .little); // dword-aligned data only
    try expect((try nc.parseController(&id)).sgl);
    std.mem.writeInt(u32, id[536..540], 0x0010_0000, .little); // other bits, no SGL
    try expect(!(try nc.parseController(&id)).sgl);
}

test "a run of bus addresses: one SGL descriptor, or PRP entries of its pages" {
    const s = nc.sglData(0x0800_3000, 64 * 4096);
    try expectEqual(0x0800_3000, s.prp1);
    try expectEqual(64 * 4096, s.prp2); // length in bytes 8-11, type 0 in byte 15
    try expectEqual(1 << 14, nc.PSDT_SGL);

    var list: [63]u64 = undefined;
    var p = try nc.runPrps(0x0800_0000, 512, &list, 0x5000);
    try expectEqual(0x0800_0000, p.prp1);
    try expectEqual(0, p.prp2);
    p = try nc.runPrps(0x0800_0000, 8192, &list, 0x5000);
    try expectEqual(0x0800_1000, p.prp2);
    try expectEqual(0, p.list_entries);
    // An offset into the first page: its last bytes, and the next page.
    p = try nc.runPrps(0x0800_0E00, 1024, &list, 0x5000);
    try expectEqual(0x0800_1000, p.prp2);
    // 64 pages: the 63 after the first in the list, in order.
    p = try nc.runPrps(0x0800_0000, 64 * 4096, &list, 0x5000);
    try expectEqual(0x5000, p.prp2);
    try expectEqual(63, p.list_entries);
    for (list, 1..) |e, i| try expectEqual(0x0800_0000 + i * 4096, e);
    // More pages than the list holds; nothing; a misaligned start.
    try expectError(error.TooLong, nc.runPrps(0x0800_0000, 65 * 4096, &list, 0x5000));
    try expectError(error.Empty, nc.runPrps(0x0800_0000, 0, &list, 0x5000));
    try expectError(error.Misaligned, nc.runPrps(0x0800_0002, 512, &list, 0x5000));
}
