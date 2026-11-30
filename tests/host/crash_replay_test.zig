//! Host tests for the crash replay (`tools/crash-replay/replay.zig`) and
//! the record it checks (`tests/kernel/crash_record.zig`): the log is read
//! as the test kernel prints it; every subset of a short epoch is tried;
//! and the record's two slots with a flush after each survive every crash
//! state, while a record kept in one slot, or two written without a flush
//! between, are caught.

const std = @import("std");
const replay = @import("crash_replay");
const record = @import("crash_record");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const BLOCKS = 512;

/// Events in memory, as a recorded run gives them.
const Run = struct {
    events: std.ArrayList(replay.Event) = .empty,
    blocks: std.ArrayList(*[replay.BLOCK]u8) = .empty,

    fn deinit(r: *Run) void {
        for (r.blocks.items) |b| std.testing.allocator.destroy(b);
        r.blocks.deinit(std.testing.allocator);
        r.events.deinit(std.testing.allocator);
    }

    fn write(r: *Run, lba: u64, data: []const u8) !void {
        for (0..data.len / replay.BLOCK) |i| {
            const b = try std.testing.allocator.create([replay.BLOCK]u8);
            try r.blocks.append(std.testing.allocator, b);
            @memcpy(b, data[i * replay.BLOCK ..][0..replay.BLOCK]);
            try r.events.append(std.testing.allocator, .{ .write = .{ .lba = lba + i, .data = b } });
        }
    }

    fn flush(r: *Run) !void {
        try r.events.append(std.testing.allocator, .flush);
    }

    /// Generation `gen` of the record written to `slot`.
    fn putRecord(r: *Run, gen: u64, slot: usize) !void {
        var rec: [record.RECORD]u8 = undefined;
        record.encode(gen, &rec);
        try r.write(record.SLOT_LBA[slot], &rec);
    }
};

fn checkRecord(_: *anyopaque, state: []const u8, durable: []const u8) bool {
    const want = record.newest(durable) orelse return true;
    const got = record.newest(state) orelse return false;
    return got >= want;
}

fn explore(r: *Run) !replay.Result {
    const image = try std.testing.allocator.alloc(u8, BLOCKS * replay.BLOCK);
    defer std.testing.allocator.free(image);
    @memset(image, 0);
    var dummy: u8 = 0;
    return replay.explore(std.testing.allocator, image, r.events.items, &dummy, checkRecord);
}

test "a record decodes only whole: a torn or changed one does not" {
    var rec: [record.RECORD]u8 = undefined;
    record.encode(7, &rec);
    try expectEqual(@as(?u64, 7), record.decode(&rec));
    var torn = rec;
    var other: [record.RECORD]u8 = undefined;
    record.encode(8, &other);
    @memcpy(torn[record.BLOCK..], other[record.BLOCK..]); // the second block from another generation
    try expectEqual(@as(?u64, null), record.decode(&torn));
    rec[100] ^= 1;
    try expectEqual(@as(?u64, null), record.decode(&rec));
    try expectEqual(@as(?u64, null), record.decode(&(@as([record.RECORD]u8, @splat(0)))));
}

test "the log is read as the test kernel prints it" {
    var hex: [2 * replay.BLOCK]u8 = undefined;
    var block: [replay.BLOCK]u8 = undefined;
    for (&block, 0..) |*b, i| b.* = @truncate(i);
    _ = std.fmt.bufPrint(&hex, "{x}", .{&block}) catch unreachable;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    try text.appendSlice(std.testing.allocator, "MYOS_REC W 1 00\nboot noise\nMYOS_REC BEGIN\ninfo: something\nMYOS_REC W 401 ");
    try text.appendSlice(std.testing.allocator, &hex);
    try text.appendSlice(std.testing.allocator, "\r\nMYOS_REC F\nMYOS_REC END\nMYOS_REC F\n");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const events = try replay.parse(arena.allocator(), text.items);
    try expectEqual(2, events.len);
    try expectEqual(401, events[0].write.lba);
    try expect(std.mem.eql(u8, &block, events[0].write.data));
    try expect(events[1] == .flush);
    try std.testing.expectError(error.NoRecord, replay.parse(arena.allocator(), "nothing\n"));
    try std.testing.expectError(error.BadLine, replay.parse(arena.allocator(), "MYOS_REC BEGIN\nMYOS_REC W 1 zz\n"));
}

test "every subset of a short epoch is tried" {
    var r: Run = .{};
    defer r.deinit();
    var data: [3 * replay.BLOCK]u8 = @splat(1);
    try r.write(10, &data); // three blocks: eight states
    try r.flush();
    try r.write(20, data[0..replay.BLOCK]); // one, never flushed: two states
    const res = try explore(&r);
    try expectEqual(2, res.epochs);
    try expectEqual(8 + 2, res.states);
    try expectEqual(0, res.failures);
}

test "two slots taking turns, a flush after each: every crash state keeps a record" {
    var r: Run = .{};
    defer r.deinit();
    for (1..7) |gen| {
        try r.putRecord(gen, record.slotOf(gen));
        try r.flush();
    }
    const res = try explore(&r);
    try expect(res.states > 20);
    try expectEqual(0, res.failures);
}

test "one slot written over in place is caught: a torn record and nothing older" {
    var r: Run = .{};
    defer r.deinit();
    for (1..4) |gen| {
        try r.putRecord(gen, 0);
        try r.flush();
    }
    const res = try explore(&r);
    try expect(res.failures > 0);
    try expectEqual(1, res.first_epoch.?); // the first overwrite
}

test "two slots without a flush between them are caught" {
    var r: Run = .{};
    defer r.deinit();
    try r.putRecord(1, 1);
    try r.flush();
    try r.putRecord(2, 0);
    try r.putRecord(3, 1); // overwrites the durable record before 2 is known to be there
    try r.flush();
    const res = try explore(&r);
    try expect(res.failures > 0);
}

test "a long epoch is tried by prefixes, with one write missing" {
    var r: Run = .{};
    defer r.deinit();
    var data: [20 * replay.BLOCK]u8 = @splat(2);
    try r.write(30, &data);
    const res = try explore(&r);
    // 21 prefixes, and for each prefix of k writes, k with one missing.
    try expectEqual(21 + 20 * 21 / 2, res.states);
}
