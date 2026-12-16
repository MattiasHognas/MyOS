//! Host tests for the bus addresses of mappings made one request at a
//! time (`src/drivers/iova.zig`): the block a range invalidation names
//! for a range, and the allocator of naturally aligned blocks, against a
//! model of its own under random use.

const std = @import("std");
const iova = @import("iova");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const P = iova.PAGE;

test "orders: the power of two of pages that holds a count" {
    try expectEqual(@as(u6, 0), iova.orderFor(0));
    try expectEqual(@as(u6, 0), iova.orderFor(1));
    try expectEqual(@as(u6, 1), iova.orderFor(2));
    try expectEqual(@as(u6, 2), iova.orderFor(3));
    try expectEqual(@as(u6, 4), iova.orderFor(16));
    try expectEqual(@as(u6, 5), iova.orderFor(17));
    try expectEqual(@as(u6, 9), iova.orderFor(512));
}

test "the block that covers a range" {
    // One page, wherever in it the bytes are.
    try expectEqual(iova.Block{ .base = 0x10_0000, .order = 0 }, iova.cover(0x10_0000, 0x10_1000));
    try expectEqual(iova.Block{ .base = 0x10_0000, .order = 0 }, iova.cover(0x10_0123, 0x10_0124));
    // An aligned block is itself.
    try expectEqual(iova.Block{ .base = 0x800_0000, .order = 4 }, iova.cover(0x800_0000, 0x801_0000));
    try expectEqual(iova.Block{ .base = 0x20_0000, .order = 9 }, iova.cover(0x20_0000, 0x40_0000));
    // Two pages across a boundary of 2^k pages need a block of 2^(k+1).
    try expectEqual(iova.Block{ .base = 0, .order = 5 }, iova.cover(0xF000, 0x11000));
    // A block always holds the range, and is aligned to its size.
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    for (0..10_000) |_| {
        const first = r.uintLessThan(u64, 1 << 39);
        const len = 1 + r.uintLessThan(u64, 1 << 24);
        const b = iova.cover(first, first + len);
        try expect(b.base <= first and b.base + b.bytes() >= first + len);
        try expectEqual(@as(u64, 0), b.base % b.bytes());
        // And no smaller aligned block does.
        if (b.order > 0) {
            const half = b.bytes() / 2;
            const lo = first / half * half;
            try expect(lo + half < first + len);
        }
    }
}

test "the block that covers a batch of ranges" {
    const ranges = [_]iova.Range{
        .{ .iova = 0x800_3000, .pages = 1 },
        .{ .iova = 0x800_0000, .pages = 2 },
        .{ .iova = 0x800_8000, .pages = 4 },
    };
    try expectEqual(iova.Block{ .base = 0x800_0000, .order = 4 }, iova.coverAll(&ranges));
    try expectEqual(iova.Block{ .base = 0x800_3000, .order = 0 }, iova.coverAll(ranges[0..1]));
}

test "the allocator: aligned blocks from the bottom up, given back" {
    var words: [4]u64 = undefined; // 256 pages
    var a = iova.Allocator.init(0x800_0000, &words);
    try expectEqual(@as(u64, 256), a.pages());
    try expectEqual(@as(?u64, 0x800_0000), a.alloc(1));
    // Three pages take a block of four, aligned to four.
    try expectEqual(@as(?u64, 0x800_4000), a.alloc(3));
    try expectEqual(@as(?u64, 0x800_1000), a.alloc(1));
    try expectEqual(@as(?u64, 0x800_2000), a.alloc(2));
    try expectEqual(@as(u64, 8), a.used);
    // A block of 64 or more: whole words.
    try expectEqual(@as(?u64, 0x804_0000), a.alloc(64));
    try expectEqual(@as(?u64, 0x808_0000), a.alloc(128));
    try expectEqual(@as(?u64, null), a.alloc(64));
    try expectEqual(@as(?u64, null), a.alloc(512));
    try expectEqual(@as(?u64, null), a.alloc(0));
    // Given back only as given out.
    try expect(!a.free(0x800_5000, 3)); // not its start
    try expect(!a.free(0x7FF_F000, 1)); // below the window
    try expect(!a.free(0x810_0000, 1)); // past it
    try expect(a.free(0x800_4000, 3));
    try expect(!a.free(0x800_4000, 4)); // twice
    try expect(a.free(0x804_0000, 64));
    try expect(!a.free(0x804_0000, 64));
    try expectEqual(@as(?u64, 0x800_4000), a.alloc(4));
    try expectEqual(@as(?u64, 0x804_0000), a.alloc(33));
}

test "the allocator under random use, against a model" {
    var words: [32]u64 = undefined; // 2048 pages
    const base: u64 = 0x1000_0000;
    var a = iova.Allocator.init(base, &words);
    var owner: [2048]u16 = @splat(0); // which live block has each page, 0 none
    const Live = struct { at: u64, n: u64 };
    var live: [512]Live = undefined;
    var n_live: usize = 0;
    var prng = std.Random.DefaultPrng.init(11);
    const r = prng.random();
    for (0..20_000) |_| {
        if (n_live < live.len and r.boolean()) {
            const n = 1 + r.uintLessThan(u64, if (r.uintLessThan(u8, 8) == 0) 300 else 20);
            const got = a.alloc(n) orelse continue;
            const size = @as(u64, 1) << iova.orderFor(n);
            const first = (got - base) / P;
            try expectEqual(@as(u64, 0), first % size);
            for (owner[first..][0..size]) |*o| {
                try expectEqual(@as(u16, 0), o.*);
                o.* = @intCast(n_live + 1);
            }
            live[n_live] = .{ .at = got, .n = n };
            n_live += 1;
        } else if (n_live > 0) {
            const k = r.uintLessThan(usize, n_live);
            const l = live[k];
            try expect(a.free(l.at, l.n));
            const size = @as(u64, 1) << iova.orderFor(l.n);
            const first = (l.at - base) / P;
            for (owner[first..][0..size]) |*o| o.* = 0;
            // The last one moves into its place, its pages renamed.
            n_live -= 1;
            if (k != n_live) {
                live[k] = live[n_live];
                const m = live[k];
                const mf = (m.at - base) / P;
                for (owner[mf..][0 .. @as(u64, 1) << iova.orderFor(m.n)]) |*o| o.* = @intCast(k + 1);
            }
        }
        var used: u64 = 0;
        for (owner) |o| used += @intFromBool(o != 0);
        try expectEqual(used, a.used);
    }
}

test "blocks of 2 MiB and more come from the top of the window" {
    var words: [32]u64 = undefined; // 2048 pages, four blocks of 2 MiB
    var a = iova.Allocator.init(0x800_0000, &words);
    try expectEqual(@as(?u64, 0x800_0000), a.alloc(1));
    try expectEqual(@as(?u64, 0x860_0000), a.alloc(512));
    try expectEqual(@as(?u64, 0x840_0000), a.alloc(300));
    try expectEqual(@as(?u64, 0x800_1000), a.alloc(1));
    // The block below them holds small ones: the last 2 MiB block left
    // is not free.
    try expectEqual(@as(?u64, 0x820_0000), a.alloc(512));
    try expectEqual(@as(?u64, null), a.alloc(512));
    try expect(a.free(0x860_0000, 512));
    try expectEqual(@as(?u64, 0x860_0000), a.alloc(512));
}
