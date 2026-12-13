//! Host tests for the kernel heap's free list and its poisoning
//! (`src/kernel/heap_free.zig`): what a write after a free is found in,
//! and what poisoning costs.

const std = @import("std");
const hf = @import("heap_free");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// What the checks found: the first byte written after its free.
var found: ?usize = null;
/// The bytes poisoned and checked.
var counted_bytes: usize = 0;

const Hooks = struct {
    pub const check_ranges = true;

    pub fn written(addr: usize, _: u8, _: usize, _: usize) void {
        if (found == null) found = addr;
    }

    pub fn counted(bytes: usize) void {
        counted_bytes += bytes;
    }

    pub fn overlaps(addr: usize, size: usize, before_end: usize, after: usize) void {
        std.debug.assert(before_end <= addr and addr + size <= after);
    }
};

const List = hf.FreeList(true, Hooks);

const HEAP = 512 * 1024;
const KB = 1024;

/// A heap of `HEAP` bytes, all free and poisoned, as `grow` gives it.
fn heap(mem: []align(64) u8) List {
    found = null;
    var l: List = .{};
    l.insert(@intFromPtr(mem.ptr), mem.len, .all);
    return l;
}

fn take(l: *List, n: usize) usize {
    return (l.take(n, hf.MIN) orelse unreachable).at;
}

fn bytesAt(addr: usize, n: usize) []u8 {
    return @as([*]u8, @ptrFromInt(addr))[0..n];
}

test "a small block freed beside a large one is checked all through when it is handed out again" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"64", HEAP);
    defer std.testing.allocator.free(mem);
    var l = heap(mem);
    const big = take(&l, 64 * KB);
    const small = take(&l, 4 * KB);
    @memset(bytesAt(big, 64 * KB), 0x11);
    @memset(bytesAt(small, 4 * KB), 0x22);
    // The large block: poisoned at its ends, its interior raw. The small
    // one beside it, poisoned all through, merges with it.
    l.insert(big, 64 * KB, .freed);
    l.insert(small, 4 * KB, .freed);
    // A write into the small block's bytes after its free.
    bytesAt(small, 4 * KB)[100] = 0x33;
    // The large block again: its raw interior is not checked, and nothing
    // is found there.
    try expectEqual(big, take(&l, 64 * KB));
    try expectEqual(@as(?usize, null), found);
    // The small one: found.
    try expectEqual(small, take(&l, 4 * KB));
    try expectEqual(@as(?usize, small + 100), found);
}

test "the same, the small block before the large one" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"64", HEAP);
    defer std.testing.allocator.free(mem);
    var l = heap(mem);
    const small = take(&l, 4 * KB);
    const big = take(&l, 64 * KB);
    l.insert(big, 64 * KB, .freed);
    l.insert(small, 4 * KB, .freed);
    bytesAt(small, 4 * KB)[1000] = 0x44;
    // One chunk from the small block on: the first fit is its bytes.
    try expectEqual(small, take(&l, 4 * KB));
    try expectEqual(@as(?usize, small + 1000), found);
}

test "a write at the end of a large freed block is found; one in its interior is not looked at" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"64", HEAP);
    defer std.testing.allocator.free(mem);
    var l = heap(mem);
    const big = take(&l, 64 * KB);
    l.insert(big, 64 * KB, .freed);
    bytesAt(big, 64 * KB)[32 * KB] = 0x55; // interior: not poison, not checked
    try expectEqual(big, take(&l, 64 * KB));
    try expectEqual(@as(?usize, null), found);
    l.insert(big, 64 * KB, .freed);
    bytesAt(big, 64 * KB)[64 * KB - 8] = 0x66; // its last bytes
    try expectEqual(big, take(&l, 64 * KB));
    try expectEqual(@as(?usize, big + 64 * KB - 8), found);
}

test "two large blocks freed side by side are one chunk; a small one between two large ones keeps them apart" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"64", HEAP);
    defer std.testing.allocator.free(mem);
    var l = heap(mem);
    const a = take(&l, 64 * KB);
    const b = take(&l, 64 * KB);
    l.insert(a, 64 * KB, .freed);
    l.insert(b, 64 * KB, .freed);
    // One chunk: a block of both fits where they were.
    try expectEqual(a, take(&l, 128 * KB));
    try expectEqual(@as(?usize, null), found);
    l.insert(a, 128 * KB, .freed);

    // Large, small, large: the small block stays checked.
    var m = heap(mem);
    const x = take(&m, 64 * KB);
    const s = take(&m, 4 * KB);
    const y = take(&m, 64 * KB);
    m.insert(x, 64 * KB, .freed);
    m.insert(y, 64 * KB, .freed);
    m.insert(s, 4 * KB, .freed);
    bytesAt(s, 4 * KB)[2000] = 0x77;
    try expectEqual(x, take(&m, 64 * KB));
    try expectEqual(@as(?usize, null), found);
    try expectEqual(s, take(&m, 4 * KB));
    try expectEqual(@as(?usize, s + 2000), found);
}

test "what is left of a chunk keeps where its raw bytes are" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"64", HEAP);
    defer std.testing.allocator.free(mem);
    var l = heap(mem);
    const big = take(&l, 64 * KB);
    @memset(bytesAt(big, 64 * KB), 0x11);
    l.insert(big, 64 * KB, .freed);
    // Cut from the raw interior: nothing checked there, and the rest of
    // the interior stays raw.
    for (0..15) |_| _ = take(&l, 4 * KB);
    try expectEqual(@as(?usize, null), found);
    // The large block's last 4 KiB: its last 256 bytes are poison, the
    // ones before raw; a write in the poison is found.
    const last = big + 60 * KB;
    bytesAt(last, 4 * KB)[4 * KB - 100] = 0x99;
    try expectEqual(last, take(&l, 4 * KB));
    try expectEqual(@as(?usize, last + 4 * KB - 100), found);
}

test "a large free costs its ends, whatever its size" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"64", HEAP);
    defer std.testing.allocator.free(mem);
    var l = heap(mem);
    const big = take(&l, 256 * KB);
    const before = counted_bytes;
    l.insert(big, 256 * KB, .freed);
    // The ends, and the header of the chunk it merged with.
    try expect(counted_bytes - before <= 2 * hf.POISON_EDGE + 2 * hf.HEADER);
    const before_take = counted_bytes;
    try expectEqual(big, take(&l, 256 * KB));
    try expect(counted_bytes - before_take <= 2 * hf.POISON_EDGE);
}

test "joining raw ranges" {
    const r = hf.Range{ .lo = 1000, .hi = 2000 };
    try expect(hf.joinable(null, r) and hf.joinable(r, null));
    try expect(hf.joinable(r, .{ .lo = 2000 + hf.JOIN_GAP, .hi = 3000 }));
    try expect(!hf.joinable(r, .{ .lo = 2000 + hf.JOIN_GAP + 16, .hi = 3000 }));
    try expectEqual(hf.Range{ .lo = 1000, .hi = 3000 }, hf.joined(r, .{ .lo = 2512, .hi = 3000 }).?);
    try expectEqual(@as(?hf.Range, null), hf.clip(r, 2000, 3000));
    try expectEqual(hf.Range{ .lo = 1500, .hi = 2000 }, hf.clip(r, 1500, 4000).?);
}

test "a free block is checked in place as it would be taken" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"64", HEAP);
    defer std.testing.allocator.free(mem);
    var l = heap(mem);
    const big = take(&l, 64 * KB);
    l.insert(big, 64 * KB, .freed);
    bytesAt(big, 64 * KB)[32 * KB] = 0x55;
    try expect(l.checkAt(big, 64 * KB));
    try expectEqual(@as(?usize, null), found);
    bytesAt(big, 64 * KB)[20] = 0x55;
    try expect(l.checkAt(big, 64 * KB));
    try expectEqual(@as(?usize, big + 20), found);
    // Not free: nothing to check.
    try expect(!l.checkAt(@intFromPtr(mem.ptr) + HEAP, 16));
}
