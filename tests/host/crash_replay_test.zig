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
    req: u32 = 0,

    fn deinit(r: *Run) void {
        for (r.blocks.items) |b| std.testing.allocator.destroy(b);
        r.blocks.deinit(std.testing.allocator);
        r.events.deinit(std.testing.allocator);
    }

    /// Blocks written each as a request of its own.
    fn write(r: *Run, lba: u64, data: []const u8) !void {
        for (0..data.len / replay.BLOCK) |i| {
            r.req += 1;
            try r.block(lba + i, data[i * replay.BLOCK ..][0..replay.BLOCK]);
        }
    }

    /// Blocks written as one request.
    fn request(r: *Run, lba: u64, data: []const u8) !void {
        r.req += 1;
        for (0..data.len / replay.BLOCK) |i| try r.block(lba + i, data[i * replay.BLOCK ..][0..replay.BLOCK]);
    }

    fn block(r: *Run, lba: u64, data: []const u8) !void {
        const b = try std.testing.allocator.create([replay.BLOCK]u8);
        try r.blocks.append(std.testing.allocator, b);
        @memcpy(b, data);
        try r.events.append(std.testing.allocator, .{ .write = .{ .lba = lba, .data = b, .req = r.req } });
    }

    fn flush(r: *Run) !void {
        try r.events.append(std.testing.allocator, .flush);
    }

    /// The request just written was written with Force Unit Access.
    fn durable(r: *Run) !void {
        try r.events.append(std.testing.allocator, .durable);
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

test "a request's blocks are one request; a lone block is a request of its own" {
    var hex: [2 * replay.BLOCK]u8 = undefined;
    var block: [replay.BLOCK]u8 = @splat(7);
    _ = std.fmt.bufPrint(&hex, "{x}", .{&block}) catch unreachable;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    const a = std.testing.allocator;
    try text.appendSlice(a, "MYOS_REC BEGIN\nMYOS_REC R 2\n");
    for ([_][]const u8{ "MYOS_REC W 5 ", "MYOS_REC W 6 ", "MYOS_REC W 9 " }, 0..) |head, i| {
        try text.appendSlice(a, head);
        try text.appendSlice(a, &hex);
        try text.appendSlice(a, "\n");
        if (i == 1) try text.appendSlice(a, "some other line\n");
    }
    try text.appendSlice(a, "MYOS_REC F\nMYOS_REC END\n");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const events = try replay.parse(arena.allocator(), text.items);
    try expectEqual(4, events.len);
    try expectEqual(events[0].write.req, events[1].write.req);
    try expect(events[2].write.req != events[1].write.req);
    // A request cut short by a flush, or by the end, is a bad record.
    try std.testing.expectError(error.BadLine, replay.parse(arena.allocator(), "MYOS_REC BEGIN\nMYOS_REC R 2\nMYOS_REC F\n"));
    try std.testing.expectError(error.BadLine, replay.parse(arena.allocator(), "MYOS_REC BEGIN\nMYOS_REC R 0\n"));
}

/// Blocks 100 .. 102 are one request, 200 another and 300 .. 315 a
/// third: what a check refuses (`refused`).
const Refused = enum { end_without_start, third_without_first };
var refused: Refused = .end_without_start;

fn checkOrder(_: *anyopaque, state: []const u8, _: []const u8) bool {
    const has = struct {
        fn f(s: []const u8, lba: usize) bool {
            return s[lba * replay.BLOCK] != 0;
        }
    }.f;
    return switch (refused) {
        // The last block of the first request without either before it.
        .end_without_start => !(has(state, 102) and !has(state, 100) and !has(state, 101)),
        // Any of the third request without any of the first.
        .third_without_first => !((has(state, 300) or has(state, 315)) and !has(state, 100) and !has(state, 101) and !has(state, 102)),
    };
}

fn exploreOrder(r: *Run) !replay.Result {
    const image = try std.testing.allocator.alloc(u8, BLOCKS * replay.BLOCK);
    defer std.testing.allocator.free(image);
    @memset(image, 0);
    var dummy: u8 = 0;
    return replay.explore(std.testing.allocator, image, r.events.items, &dummy, checkOrder);
}

fn orderRun(r: *Run, grouped: bool) !void {
    var data: [16 * replay.BLOCK]u8 = @splat(1);
    if (grouped) {
        try r.request(100, data[0 .. 3 * replay.BLOCK]);
        try r.request(200, data[0..replay.BLOCK]);
        try r.request(300, &data);
    } else {
        try r.write(100, data[0 .. 3 * replay.BLOCK]);
        try r.write(200, data[0..replay.BLOCK]);
        try r.write(300, &data);
    }
}

test "a long epoch's requests: torn from the end, and done out of order" {
    // 20 blocks in three requests: more than every subset can try.
    for ([_]Refused{ .end_without_start, .third_without_first }) |what| {
        refused = what;
        var by_blocks: Run = .{};
        defer by_blocks.deinit();
        try orderRun(&by_blocks, false);
        try by_blocks.flush();
        // Block by block (prefixes, one missing), neither is reached.
        const plain = try exploreOrder(&by_blocks);
        try expectEqual(0, plain.failures);
        try expectEqual(0, plain.request_subsets + plain.torn_requests);
        // By requests, both are.
        var grouped: Run = .{};
        defer grouped.deinit();
        try orderRun(&grouped, true);
        try grouped.flush();
        const res = try exploreOrder(&grouped);
        try expect(res.failures > 0);
        // Subsets of three requests but the three prefixes and none: 4;
        // suffixes of the 3- and 16-block ones, with the rest and without.
        try expectEqual(4, res.request_subsets);
        try expectEqual(2 * (2 + 15), res.torn_requests);
    }
}

test "a write with Force Unit Access is read after its request, and nowhere else" {
    var hex: [2 * replay.BLOCK]u8 = undefined;
    const block: [replay.BLOCK]u8 = @splat(3);
    _ = std.fmt.bufPrint(&hex, "{x}", .{&block}) catch unreachable;
    const a = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    try text.appendSlice(a, "MYOS_REC BEGIN\nMYOS_REC R 1\nMYOS_REC W 4 ");
    try text.appendSlice(a, &hex);
    try text.appendSlice(a, "\nMYOS_REC D\nMYOS_REC END\n");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const events = try replay.parse(arena.allocator(), text.items);
    try expectEqual(2, events.len);
    try expect(events[1] == .durable);
    // Not after a flush, nor first, nor inside a request.
    try std.testing.expectError(error.BadLine, replay.parse(arena.allocator(), "MYOS_REC BEGIN\nMYOS_REC D\n"));
    try std.testing.expectError(error.BadLine, replay.parse(arena.allocator(), "MYOS_REC BEGIN\nMYOS_REC F\nMYOS_REC D\n"));
    try std.testing.expectError(error.BadLine, replay.parse(arena.allocator(), "MYOS_REC BEGIN\nMYOS_REC R 2\nMYOS_REC D\n"));
}

/// The states `checkFua` saw, by where block 50 was.
var fua_seen: [4]usize = @splat(0);

/// Counts the states by what block 50 (the write with Force Unit Access)
/// is in the durable image and in the state: [durable 0, state 0],
/// [durable 0, state 9], [durable 9, state 0], [durable 9, state 9].
fn checkFua(_: *anyopaque, state: []const u8, durable: []const u8) bool {
    const d: usize = @intFromBool(durable[50 * replay.BLOCK] == 9);
    const s: usize = @intFromBool(state[50 * replay.BLOCK] == 9);
    fua_seen[2 * d + s] += 1;
    // Once durable, it is in every state.
    return d == 0 or s == 1;
}

test "a write with Force Unit Access is durable once done, and the writes before it not flushed stay in question" {
    var r: Run = .{};
    defer r.deinit();
    const x: [replay.BLOCK]u8 = @splat(1);
    const w: [replay.BLOCK]u8 = @splat(9);
    try r.write(10, &x); // not flushed
    try r.write(50, &w);
    try r.durable();
    try r.write(11, &x);
    fua_seen = @splat(0);
    const image = try std.testing.allocator.alloc(u8, BLOCKS * replay.BLOCK);
    defer std.testing.allocator.free(image);
    @memset(image, 0);
    var dummy: u8 = 0;
    const res = try replay.explore(std.testing.allocator, image, r.events.items, &dummy, checkFua);
    // Up to its end: block 10 and it, there or not (4). After: it is
    // there, and blocks 10 and 11 there or not (4).
    try expectEqual(2, res.epochs);
    try expectEqual(8, res.states);
    try expectEqual(0, res.failures);
    try expectEqual([4]usize{ 2, 2, 0, 4 }, fua_seen);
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
