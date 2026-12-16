//! Host tests for a disk whose driver is a process: the kernel's slots
//! and tags of its requests and the order they wait in
//! (`src/kernel/pcblock_core.zig`), against a model under random use;
//! and the rings' layout and checks (`src/drivers/pcidev_uapi.zig`,
//! "A disk").

const std = @import("std");
const core = @import("pcblock_core");
const uapi = @import("pcidev_uapi");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

test "the shared memory: the header a page, its counters on lines of their own, the ring after it" {
    try expect(@sizeOf(uapi.BlockHeader) <= 4096);
    const offsets = [_]usize{
        @offsetOf(uapi.BlockHeader, "sq_head"),
        @offsetOf(uapi.BlockHeader, "sq_tail"),
        @offsetOf(uapi.BlockHeader, "cq_head"),
        @offsetOf(uapi.BlockHeader, "cq_tail"),
        @offsetOf(uapi.BlockHeader, "cq"),
    };
    for (offsets[0 .. offsets.len - 1], offsets[1..]) |a, b| try expect(b - a >= 64);
    try expectEqual(@as(usize, 64), @sizeOf(uapi.BlockSqe));
    try expectEqual(@as(u64, 4096), uapi.blockSqe(0));
    try expectEqual(uapi.blockSqe(0), uapi.blockSqe(uapi.BLOCK_SLOTS)); // modulo the slots
    try expectEqual(uapi.BLOCK_SIZE, uapi.blockSqe(uapi.BLOCK_SLOTS - 1) + 64);
    try expectEqual(@as(u64, 0), uapi.BLOCK_SIZE % 4096);
    // Its region of the descriptor's offsets is apart from the others.
    try expect(uapi.BLOCK_OFFSET > uapi.inputOffset(uapi.INPUT_DEVICES));
    try expectEqual(@as(usize, core.SLOTS), uapi.BLOCK_SLOTS);
}

test "the counters: up to a full ring across their wrap, none that cannot be" {
    try expectEqual(@as(?u32, 0), uapi.blockFilled(9, 9));
    try expectEqual(@as(?u32, uapi.BLOCK_SLOTS), uapi.blockFilled(uapi.BLOCK_SLOTS, 0));
    try expectEqual(@as(?u32, 3), uapi.blockFilled(1, 0xFFFF_FFFE));
    try expectEqual(@as(?u32, null), uapi.blockFilled(uapi.BLOCK_SLOTS + 1, 0));
    try expectEqual(@as(?u32, null), uapi.blockFilled(4, 5));
}

test "a tag: its slot and generation" {
    const t = uapi.blockTag(255, 0xBEEF);
    try expectEqual(@as(u16, 255), uapi.blockTagSlot(t));
    try expectEqual(@as(u16, 0xBEEF), uapi.blockTagGeneration(t));
}

test "geometry: what an attach may say, and what a later one must say again" {
    var a: uapi.BlockAttach = .{ .block_size = 512, .max_blocks = 256, .blocks = 2048 };
    try expect(uapi.blockGeometryValid(&a));
    for ([_]u32{ 0, 256, 768, 8192 }) |bs| {
        var b = a;
        b.block_size = bs;
        try expect(!uapi.blockGeometryValid(&b));
    }
    var none = a;
    none.blocks = 0;
    try expect(!uapi.blockGeometryValid(&none));
    // A request holds a page at least.
    var small = a;
    small.max_blocks = 7;
    try expect(!uapi.blockGeometryValid(&small));
    small.max_blocks = 8;
    try expect(uapi.blockGeometryValid(&small));
    var huge = a;
    huge.blocks = std.math.maxInt(u64);
    try expect(!uapi.blockGeometryValid(&huge));
    // Again: the same, or refused.
    var same = a;
    try expect(uapi.blockSameDisk(&a, &same));
    same.size = 99; // what comes back is not what the disk is
    try expect(uapi.blockSameDisk(&a, &same));
    inline for (.{ "block_size", "max_blocks", "blocks" }) |field| {
        var other = a;
        @field(other, field) *= 2;
        try expect(!uapi.blockSameDisk(&a, &other));
    }
    var renamed = a;
    renamed.model[0] = 'X';
    try expect(!uapi.blockSameDisk(&a, &renamed));
}

test "statuses: those the layer knows as they are, any other an I/O error" {
    for ([_]u16{ 0, 1, 3, 4, 5 }) |s| {
        try expect(core.statusKnown(s));
        try expectEqual(s, core.codeOfStatus(s));
    }
    for ([_]u16{ 2, 6, 0xFFFF }) |s| {
        try expect(!core.statusKnown(s));
        try expectEqual(@as(u16, 3), core.codeOfStatus(s));
    }
}

test "pieces: whole pages, within the driver's largest transfer and the kernel's" {
    try expectEqual(@as(u32, 512), core.pieceBlocks(512, 1024, 64)); // 64 pages
    try expectEqual(@as(u32, 24), core.pieceBlocks(512, 31, 64)); // three pages of 8 blocks
    try expectEqual(@as(u32, 8), core.pieceBlocks(512, 8, 64));
    try expectEqual(@as(u32, 64), core.pieceBlocks(4096, 1000, 64));
    try expectEqual(@as(u32, 5), core.pieceBlocks(4096, 5, 64));
}

test "slots: taken, sent in order, ended once by their tag" {
    var t: core.Tags = undefined;
    t.init();
    const a = t.take().?;
    const b = t.take().?;
    try expect(a != b);
    t.enqueue(a);
    t.enqueue(b);
    try expectEqual(a, t.send().?);
    try expectEqual(b, t.send().?);
    try expectEqual(@as(?u16, null), t.send());
    const ta = t.tag(a);
    try expectEqual(a, try t.end(ta));
    // Again: the request is no longer the driver's.
    try expectError(error.NotSent, t.end(ta));
    t.put(a);
    // Its slot used again: the old tag is stale, the new one another.
    const a2 = t.take().?;
    try expectEqual(a, a2);
    try expect(t.tag(a2) != ta);
    try expectError(error.Stale, t.end(ta));
    // A slot there is not, and one that is free.
    try expectError(error.NoSuchSlot, t.end(300));
    try expectError(error.NotSent, t.end(t.tag(200)));
    // Held, not yet sent: not the driver's either.
    try expectError(error.NotSent, t.end(t.tag(a2)));
}

test "every slot in flight, and no more; the counters wrap through many rounds" {
    var t: core.Tags = undefined;
    t.init();
    var held: [core.SLOTS]u16 = undefined;
    for (0..10) |_| {
        for (&held) |*h| {
            h.* = t.take().?;
            t.enqueue(h.*);
        }
        try expectEqual(@as(?u16, null), t.take());
        for (0..core.SLOTS) |_| _ = t.send().?;
        try expectEqual(@as(u32, core.SLOTS), t.sent_count);
        for (held) |h| t.put(try t.end(t.tag(h)));
        try expectEqual(@as(u32, core.SLOTS), t.free_count);
    }
}

test "a driver that ends: what it had goes back first, in the order it was queued" {
    var t: core.Tags = undefined;
    t.init();
    // Queued in another order than their slots', which `requeue` finds
    // them in.
    var taken: [6]u16 = undefined;
    for (&taken) |*x| x.* = t.take().?;
    var s: [6]u16 = undefined;
    for (&s, 0..) |*x, k| {
        x.* = taken[5 - k];
        t.enqueue(x.*);
    }
    for (0..4) |_| _ = t.send().?; // s0..s3 the driver's
    _ = try t.end(t.tag(s[1])); // s1 ended
    var out: [core.SLOTS]u16 = undefined;
    const n = t.requeue(&out);
    try expectEqual(@as(usize, 3), n);
    try expectEqual([3]u16{ s[0], s[2], s[3] }, out[0..3].*);
    // The queue: those three, then s4 and s5, which came after.
    for ([_]u16{ s[0], s[2], s[3], s[4], s[5] }) |want| try expectEqual(want, t.send().?);
    // Sent again with the same tags: their ends are taken.
    _ = try t.end(t.tag(s[2]));
}

test "a waiting request taken out; a request put back first" {
    var t: core.Tags = undefined;
    t.init();
    var s: [3]u16 = undefined;
    for (&s) |*x| {
        x.* = t.take().?;
        t.enqueue(x.*);
    }
    try expect(t.unqueue(s[1]));
    try expect(!t.unqueue(s[1]));
    try expectEqual(core.State.held, t.state[s[1]]);
    const first = t.send().?;
    t.unsend(first);
    try expectEqual(s[0], t.send().?);
    try expectEqual(s[2], t.send().?);
    try expectEqual(@as(?u16, null), t.send());
    try expect(t.unqueue(s[2]) == false); // sent, not waiting
}

test "against a model: random takes, sends, ends, deaths and removals" {
    var t: core.Tags = undefined;
    t.init();
    // The model: each slot's state and generation; the queue as a list.
    var state: [core.SLOTS]core.State = @splat(.free);
    var gen: [core.SLOTS]u16 = @splat(0);
    var queue: std.ArrayList(u16) = .empty;
    defer queue.deinit(std.testing.allocator);
    var sent_order: std.ArrayList(u16) = .empty; // queued order of those sent
    defer sent_order.deinit(std.testing.allocator);
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    var out: [core.SLOTS]u16 = undefined;
    for (0..200_000) |_| {
        switch (r.uintLessThan(u8, 7)) {
            0 => if (t.take()) |i| {
                try expectEqual(core.State.free, state[i]);
                state[i] = .held;
                t.enqueue(i);
                state[i] = .waiting;
                try queue.append(std.testing.allocator, i);
            } else for (state) |s| try expect(s != .free),
            1, 2 => if (t.send()) |i| {
                try expectEqual(queue.orderedRemove(0), i);
                state[i] = .sent;
                try sent_order.append(std.testing.allocator, i);
            } else try expectEqual(@as(usize, 0), queue.items.len),
            3 => {
                // An end: a tag of the driver's, or one made up.
                const i: u16 = r.uintLessThan(u16, core.SLOTS);
                const made_up = r.boolean();
                const g = if (made_up) gen[i] +% 1 else gen[i];
                const got = t.end(@as(u32, g) << 16 | i);
                if (!made_up and state[i] == .sent) {
                    try expectEqual(i, try got);
                    t.put(i);
                    state[i] = .free;
                    gen[i] +%= 1;
                    for (sent_order.items, 0..) |x, k| if (x == i) {
                        _ = sent_order.orderedRemove(k);
                        break;
                    };
                } else try expect(std.meta.isError(got));
            },
            4 => if (r.uintLessThan(u8, 20) == 0) {
                // The driver ends: its requests first, as queued.
                const n = t.requeue(&out);
                try expectEqual(sent_order.items.len, n);
                try expectEqualSlices(sent_order.items, out[0..n]);
                try queue.insertSlice(std.testing.allocator, 0, sent_order.items);
                for (sent_order.items) |i| state[i] = .waiting;
                sent_order.clearRetainingCapacity();
            },
            5 => if (queue.items.len != 0) {
                const k = r.uintLessThan(usize, queue.items.len);
                const i = queue.orderedRemove(k);
                try expect(t.unqueue(i));
                t.put(i);
                state[i] = .free;
                gen[i] +%= 1;
            },
            else => {},
        }
        try expectEqual(queue.items.len, t.waiting_count);
        try expectEqual(sent_order.items.len, t.sent_count);
        // Sent requests keep the order they were queued in: `requeue`
        // relies on it (`seq`).
        for (sent_order.items[0..sent_order.items.len -| 1], sent_order.items[@min(1, sent_order.items.len)..]) |a, b| try expect(t.seq[a] < t.seq[b]);
    }
}

fn expectEqualSlices(a: []const u16, b: []const u16) !void {
    try std.testing.expectEqualSlices(u16, a, b);
}
