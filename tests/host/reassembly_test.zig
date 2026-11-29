//! Host tests for IPv4 reassembly (`src/kernel/net/reassembly.zig`) and
//! for the sending side (`packet.Fragments`, `writeFragment`): fragments
//! in order, out of order, repeated, overlapping, never complete, too
//! many and too large; a datagram cut into fragments and put back
//! together is the same bytes; and mutated fragments never crash the
//! table or give back more than was sent.

const std = @import("std");
const net = @import("net_packet");
const reassembly = net.reassembly;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;

const HEADER = [_]u8{0x45} ++ @as([19]u8, @splat(0));

const Fixture = struct {
    slots: []reassembly.Slot,
    table: reassembly.Table,

    fn init(count: usize, max_bytes: usize) !*Fixture {
        const f = try testing.allocator.create(Fixture);
        f.slots = try testing.allocator.alloc(reassembly.Slot, count);
        for (f.slots) |*s| s.* = .{};
        f.table = reassembly.Table.init(f.slots, max_bytes);
        return f;
    }

    fn deinit(f: *Fixture) void {
        testing.allocator.free(f.slots);
        testing.allocator.destroy(f);
    }

    /// Hand the table the piece `data[offset..end]` of datagram `id`.
    fn add(f: *Fixture, now: u64, id: u16, data: []const u8, offset: usize, end: usize, more: bool) ?reassembly.Datagram {
        return f.table.add(now, .{
            .key = .{ .src = 1, .dst = 2, .proto = 17, .id = id },
            .offset = offset,
            .more = more,
            .header = &HEADER,
            .data = data[offset..end],
        });
    }
};

fn pattern(buf: []u8, seed: u8) void {
    for (buf, 0..) |*b, i| b.* = @truncate(i *% 7 +% seed +% (i >> 9));
}

var payload: [reassembly.MAX_DATA + 64]u8 = undefined;

test "reassembly: in order, out of order, and a whole datagram passes as it is" {
    const f = try Fixture.init(4, 4 * reassembly.MAX_DATA);
    defer f.deinit();
    pattern(&payload, 1);
    // In order: 3000 bytes in pieces of 1480, 1480, 40.
    try expect(f.add(0, 1, &payload, 0, 1480, true) == null);
    try expect(f.add(0, 1, &payload, 1480, 2960, true) == null);
    const d = f.add(0, 1, &payload, 2960, 3000, false).?;
    try expect(std.mem.eql(u8, d.data, payload[0..3000]));
    try expect(std.mem.eql(u8, d.header, &HEADER));
    try expectEqual(@as(usize, 0), f.table.held);
    try expectEqual(@as(usize, 0), f.table.inProgress());
    // Backwards: the last piece first says how long it is.
    try expect(f.add(0, 2, &payload, 2960, 3000, false) == null);
    try expect(f.add(0, 2, &payload, 1480, 2960, true) == null);
    try expectEqual(@as(usize, 1520), f.table.held);
    try expect(std.mem.eql(u8, f.add(0, 2, &payload, 0, 1480, true).?.data, payload[0..3000]));
    // Two datagrams at once, their pieces interleaved, are kept apart.
    var other: [3000]u8 = undefined;
    pattern(&other, 99);
    try expect(f.add(0, 3, &payload, 0, 1480, true) == null);
    try expect(f.add(0, 4, &other, 1480, 3000, false) == null);
    try expect(std.mem.eql(u8, f.add(0, 3, &payload, 1480, 3000, false).?.data, payload[0..3000]));
    try expect(std.mem.eql(u8, f.add(0, 4, &other, 0, 1480, true).?.data, &other));
    try expectEqual(@as(usize, 0), f.table.inProgress());
    // No fragment at all: handed back as it is.
    try expect(std.mem.eql(u8, f.add(0, 9, &payload, 0, 100, false).?.data, payload[0..100]));
    try expectEqual(@as(u64, 4), f.table.stats.completed);
}

test "reassembly: duplicates are ignored, overlaps drop the datagram" {
    const f = try Fixture.init(4, 4 * reassembly.MAX_DATA);
    defer f.deinit();
    pattern(&payload, 2);
    // A piece again (the network repeated it): ignored, the datagram completes.
    try expect(f.add(0, 1, &payload, 0, 800, true) == null);
    try expect(f.add(0, 1, &payload, 0, 800, true) == null);
    try expect(f.add(0, 1, &payload, 1600, 1605, false) == null);
    try expect(f.add(0, 1, &payload, 1600, 1605, false) == null);
    try expectEqual(@as(u64, 2), f.table.stats.duplicates);
    try expect(std.mem.eql(u8, f.add(0, 1, &payload, 800, 1600, true).?.data, payload[0..1605]));
    // Two pieces that cover one piece already there exactly are an
    // overlap too (where they begin and end differs).
    try expect(f.add(0, 2, &payload, 0, 16, true) == null);
    try expect(f.add(0, 2, &payload, 0, 8, true) == null);
    try expectEqual(@as(usize, 0), f.table.inProgress()); // dropped
    // Overlapping at the start, at the end, inside, around.
    const cases = [_][2][2]usize{
        .{ .{ 0, 800 }, .{ 400, 1200 } },
        .{ .{ 400, 1200 }, .{ 0, 800 } },
        .{ .{ 0, 1600 }, .{ 400, 800 } },
        .{ .{ 400, 800 }, .{ 0, 1600 } },
        .{ .{ 0, 808 }, .{ 800, 1600 } }, // by one unit of 8
    };
    for (cases, 0..) |c, i| {
        const id: u16 = @intCast(10 + i);
        try expect(f.add(0, id, &payload, c[0][0], c[0][1], true) == null);
        try expectEqual(@as(usize, 1), f.table.inProgress());
        try expect(f.add(0, id, &payload, c[1][0], c[1][1], true) == null);
        try expectEqual(@as(usize, 0), f.table.inProgress());
        try expectEqual(@as(usize, 0), f.table.held);
        // What comes after for it starts again, and never completes from
        // what was there before.
        try expect(f.add(0, id, &payload, 1600, 1700, false) == null);
        try expect(f.add(0, id, &payload, 0, 1600, true).?.data.len == 1700);
    }
    // The last piece said twice with different ends; a piece past the
    // end; an end before what is already there.
    try expect(f.add(0, 20, &payload, 800, 900, false) == null);
    try expect(f.add(0, 20, &payload, 800, 904, false) == null);
    try expectEqual(@as(usize, 0), f.table.inProgress());
    try expect(f.add(0, 21, &payload, 800, 900, false) == null);
    try expect(f.add(0, 21, &payload, 904, 1600, true) == null);
    try expectEqual(@as(usize, 0), f.table.inProgress());
    try expect(f.add(0, 22, &payload, 1600, 2400, true) == null);
    try expect(f.add(0, 22, &payload, 800, 900, false) == null);
    try expectEqual(@as(usize, 0), f.table.inProgress());
}

test "reassembly: a hole never filled is given up after 30 seconds, and its bytes with it" {
    const f = try Fixture.init(4, 4 * reassembly.MAX_DATA);
    defer f.deinit();
    pattern(&payload, 3);
    try expect(f.add(1000, 1, &payload, 0, 1480, true) == null);
    try expect(f.add(1000, 1, &payload, 2960, 3000, false) == null);
    f.table.expire(1000 + reassembly.TIMEOUT_MS - 1);
    try expectEqual(@as(usize, 1), f.table.inProgress());
    f.table.expire(1000 + reassembly.TIMEOUT_MS);
    try expectEqual(@as(usize, 0), f.table.inProgress());
    try expectEqual(@as(usize, 0), f.table.held);
    try expectEqual(@as(u64, 1), f.table.stats.timed_out);
    // The missing piece, late: a datagram of its own that never completes.
    try expect(f.add(1000 + reassembly.TIMEOUT_MS, 1, &payload, 1480, 2960, true) == null);
    // The time counts from the first piece, not the last: a trickle of
    // pieces does not keep a datagram for ever.
    try expect(f.add(40_000, 2, &payload, 0, 8, true) == null);
    var t: u64 = 40_000;
    var at: usize = 16; // a hole at 8..16, never filled
    while (at + 8 <= 3000) : (at += 8) {
        t += 100;
        _ = f.add(t, 2, &payload, at, at + 8, true);
        if (t - 40_000 >= reassembly.TIMEOUT_MS) break;
    }
    try expect(f.add(t, 2, &payload, 8, 16, true) == null); // too late
    // Expiry also happens when anything is added.
    try expect(f.add(200_000, 3, &payload, 0, 8, true) == null);
    try expectEqual(@as(usize, 1), f.table.inProgress());
}

test "reassembly: too many datagrams or too many bytes push the oldest out" {
    const f = try Fixture.init(4, 10_000);
    defer f.deinit();
    pattern(&payload, 4);
    for (0..4) |i| try expect(f.add(i, @intCast(i), &payload, 0, 1000, true) == null);
    try expectEqual(@as(usize, 4), f.table.inProgress());
    // A fifth: the oldest (0) goes.
    try expect(f.add(10, 4, &payload, 0, 1000, true) == null);
    try expectEqual(@as(usize, 4), f.table.inProgress());
    try expect(f.add(11, 0, &payload, 1000, 1010, false) == null); // 0 starts again, 1 goes
    try expect(f.add(12, 2, &payload, 1000, 1010, false).?.data.len == 1010);
    try expectEqual(@as(usize, 3), f.table.inProgress()); // 3, 4 and 0
    try expectEqual(@as(usize, 2010), f.table.held);
    // Bytes: 8504 more for one datagram push the oldest (3) out to fit.
    try expect(f.add(20, 7, &payload, 0, 8504, true) == null);
    try expectEqual(@as(usize, 1010 + 8504), f.table.held);
    try expectEqual(@as(usize, 3), f.table.inProgress());
    try expect(f.add(21, 3, &payload, 1000, 1010, false) == null); // 3 is gone: not complete
    // More than the limit for one datagram alone: the others go, then it.
    try expect(f.add(22, 7, &payload, 8504, 10_504, true) == null);
    try expectEqual(@as(usize, 0), f.table.held);
    try expectEqual(@as(usize, 0), f.table.inProgress());
    try expect(f.add(23, 8, &payload, 0, 10_008, true) == null);
    try expectEqual(@as(usize, 0), f.table.held);
    try expectEqual(@as(usize, 0), f.table.inProgress());
}

test "reassembly: never longer than 65535 bytes, and pieces of 8 bytes" {
    const f = try Fixture.init(4, 4 * reassembly.MAX_DATA);
    defer f.deinit();
    pattern(&payload, 5);
    // The largest there is: 65515 bytes of data after a 20-byte header.
    var at: usize = 0;
    while (at + 1480 < reassembly.MAX_DATA) : (at += 1480) try expect(f.add(0, 1, &payload, at, at + 1480, true) == null);
    const d = f.add(0, 1, &payload, at, reassembly.MAX_DATA, false).?;
    try expectEqual(@as(usize, reassembly.MAX_DATA), d.data.len);
    try expect(std.mem.eql(u8, d.data, payload[0..reassembly.MAX_DATA]));
    // A last piece that would make it longer drops what was there.
    try expect(f.add(0, 2, &payload, 0, 1480, true) == null);
    try expect(f.add(0, 2, &payload, 65512, 65528, false) == null);
    try expectEqual(@as(usize, 0), f.table.inProgress());
    // The longest data with a header of options (60 bytes) is too long
    // together: given up when it would be complete.
    const long_header = [_]u8{0x4F} ++ @as([59]u8, @splat(0));
    at = 0;
    while (at < reassembly.MAX_DATA) : (at += 1480) {
        const end = @min(at + 1480, reassembly.MAX_DATA);
        const got = f.table.add(0, .{ .key = .{ .src = 1, .dst = 2, .proto = 17, .id = 3 }, .offset = at, .more = end != reassembly.MAX_DATA, .header = &long_header, .data = payload[at..end] });
        try expect(got == null);
    }
    try expectEqual(@as(usize, 0), f.table.inProgress());
    // Pieces of 8 bytes (the least there can be), shuffled: 4000 bytes.
    var order: [500]usize = undefined;
    for (&order, 0..) |*o, i| o.* = i;
    var prng = std.Random.DefaultPrng.init(8);
    prng.random().shuffle(usize, &order);
    var done: ?reassembly.Datagram = null;
    for (order, 0..) |piece, n| {
        const got = f.add(0, 4, &payload, piece * 8, piece * 8 + 8, piece != 499);
        if (n + 1 < order.len) try expect(got == null) else done = got;
    }
    try expect(std.mem.eql(u8, done.?.data, payload[0..4000]));
    // Malformed: a piece of no bytes, a piece that is not the last and
    // not a multiple of 8 bytes, a header that cannot be one.
    try expect(f.add(0, 5, &payload, 8, 8, true) == null);
    try expect(f.add(0, 5, &payload, 0, 12, true) == null);
    try expectEqual(@as(usize, 0), f.table.inProgress());
    try expect(f.table.add(0, .{ .key = .{ .src = 1, .dst = 2, .proto = 17, .id = 6 }, .offset = 0, .more = true, .header = HEADER[0..10], .data = payload[0..8] }) == null);
    try expectEqual(@as(usize, 0), f.table.inProgress());
}

test "fragments: a UDP datagram cut into frames and put back together is the same bytes, for many sizes" {
    const f = try Fixture.init(4, 4 * reassembly.MAX_DATA);
    defer f.deinit();
    var prng = std.Random.DefaultPrng.init(0x46524147);
    const random = prng.random();
    const src = net.ip(10, 0, 2, 15);
    const dst = net.ip(10, 0, 2, 2);
    var frames: [45][1500]u8 = undefined;
    var lens: [45]usize = undefined;
    var sizes: [64]usize = undefined;
    for (&sizes, 0..) |*s, i| s.* = switch (i) {
        0 => 1473,
        1 => 1480 - 8,
        2 => 1480 * 2 - 8,
        3 => 1480 * 2 - 7,
        4 => 65507,
        5 => 20000,
        else => random.intRangeAtMost(usize, 1, 65507),
    };
    for (sizes, 0..) |size, n| {
        const data = payload[0..size];
        random.bytes(data);
        var hdr: [net.UDP_HEADER]u8 = undefined;
        net.writeUdpHeader(&hdr, src, dst, 40000, 7, data);
        var it: net.Fragments = .{ .len = net.UDP_HEADER + size };
        var count: usize = 0;
        while (it.next()) |piece| : (count += 1) {
            lens[count] = net.writeFragment(&frames[count], src, dst, net.PROTO_UDP, @intCast(n), piece, &hdr, data);
            try expect(lens[count] <= 1500);
            if (piece.more) try expectEqual(@as(usize, 0), piece.len % 8);
        }
        try expectEqual((net.UDP_HEADER + size + 1479) / 1480, count);
        // In some order or other.
        var order: [45]usize = undefined;
        for (order[0..count], 0..) |*o, i| o.* = i;
        if (n % 2 == 1) random.shuffle(usize, order[0..count]);
        var whole: ?net.Ipv4 = null;
        for (order[0..count], 0..) |i, k| {
            const p = net.parseIpv4(frames[i][0..lens[i]]).?; // a correct header
            try expectEqual(count > 1, p.isFragment());
            const got = net.reassemble(&f.table, 0, p);
            if (k + 1 < count) try expect(got == null) else whole = got;
        }
        const u = net.parseUdp(whole.?.payload, src, dst).?; // its checksum is right
        try expect(std.mem.eql(u8, u.data, data));
        try expectEqual(@as(u16, 7), u.dst_port);
    }
    // A datagram that fits one frame is one piece, not a fragment.
    var it: net.Fragments = .{ .len = 100 };
    try expectEqual(@as(?net.Fragments.Piece, .{ .offset = 0, .len = 100, .more = false }), it.next());
    try expect(it.next() == null);
}

test "reassembly: mutated fragments never crash it, and nothing comes back longer than what was sent" {
    const f = try Fixture.init(4, 100_000);
    defer f.deinit();
    var prng = std.Random.DefaultPrng.init(0x4d794f53);
    const random = prng.random();
    // Bytes the table was given for each of a few datagram numbers since
    // each one last came back or went.
    var fed: [8]usize = @splat(0);
    var originals: [8][6000]u8 = undefined;
    for (&originals, 0..) |*o, i| pattern(o, @intCast(i));
    var now: u64 = 0;
    for (0..60_000) |_| {
        now += random.intRangeAtMost(u64, 0, 50);
        const id = random.uintLessThan(u16, 8);
        const len = random.intRangeAtMost(usize, 1000, 6000);
        // A piece where it belongs, most often; else anything.
        var offset = random.uintLessThan(usize, len / 8) * 8;
        var end = @min(len, offset + random.intRangeAtMost(usize, 1, 2000) / 8 * 8 + 8);
        var more = end < len;
        var header: []const u8 = &HEADER;
        const first = offset;
        var from = offset;
        switch (random.uintLessThan(u8, 12)) {
            0 => offset = random.int(u16), // anywhere, even past the end
            1 => more = !more,
            2 => end = offset + random.uintLessThan(usize, 16), // any length
            3 => header = HEADER[0..random.uintLessThan(usize, 20)],
            4 => offset = 65528,
            5 => from = random.uintLessThan(usize, 6000), // other bytes
            else => {},
        }
        // As many bytes as the piece had (or the changed end says).
        from = @min(from, originals[id].len);
        const count = if (end >= first) end - first else 0;
        const data = originals[id][from..@min(originals[id].len, from + count)];
        fed[id] += data.len;
        const got = f.table.add(now, .{ .key = .{ .src = 1, .dst = 2, .proto = 17, .id = id }, .offset = offset, .more = more, .header = header, .data = data });
        if (got) |d| {
            try expect(d.data.len <= fed[id]);
            try expect(d.header.len + d.data.len <= reassembly.MAX_DATAGRAM);
            fed[id] = 0;
        }
        // What the table says it holds is what its datagrams hold.
        var held: usize = 0;
        for (f.slots) |*s| if (s.used) {
            held += s.received;
        };
        try expectEqual(held, f.table.held);
        try expect(f.table.held <= f.table.max_bytes);
        // A datagram given up forgets what it was fed.
        var in_table: [8]bool = @splat(false);
        for (f.slots) |*s| if (s.used) {
            in_table[s.key.id] = true;
        };
        for (&fed, 0..) |*b, i| if (!in_table[i]) {
            b.* = 0;
        };
    }
}
