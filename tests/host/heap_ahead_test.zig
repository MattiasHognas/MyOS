//! Host tests for how far ahead of need the kernel heap is kept
//! (`src/kernel/heap_ahead.zig`): the marks, the steps of a refill, and
//! what is held against what Linux keeps free.

const std = @import("std");
const ahead = @import("heap_ahead");
const short = ahead.short;
const next = ahead.next;
const Step = ahead.Step;
const heldMost = ahead.heldMost;
const linuxMinFree = ahead.linuxMinFree;
const SPARE_SLABS = ahead.SPARE_SLABS;
const SPARE_LOW = ahead.SPARE_LOW;
const TAIL_BYTES = ahead.TAIL_BYTES;
const TAIL_LOW = ahead.TAIL_LOW;

test "a refill is asked for under either low mark, and not at them" {
    try std.testing.expect(short(0, TAIL_BYTES));
    try std.testing.expect(short(SPARE_LOW - 1, TAIL_BYTES));
    try std.testing.expect(short(SPARE_SLABS, 0));
    try std.testing.expect(short(SPARE_SLABS, TAIL_LOW - 16));
    try std.testing.expect(!short(SPARE_LOW, TAIL_LOW));
    try std.testing.expect(!short(SPARE_SLABS, TAIL_BYTES));
}

test "a refill cuts the slabs first, then grows the end, and stops at the levels" {
    try std.testing.expectEqual(Step.slab, next(0, 0));
    try std.testing.expectEqual(Step.slab, next(SPARE_SLABS - 1, TAIL_BYTES));
    try std.testing.expectEqual(Step{ .grow = TAIL_BYTES }, next(SPARE_SLABS, 0));
    try std.testing.expectEqual(Step{ .grow = 16 }, next(SPARE_SLABS, TAIL_BYTES - 16));
    try std.testing.expectEqual(Step.done, next(SPARE_SLABS, TAIL_BYTES));
    try std.testing.expectEqual(Step.done, next(SPARE_SLABS + 1, 4 * TAIL_BYTES));
}

test "a refill that is followed to its end leaves nothing short" {
    // As the heap does it: a slab cut takes from the end when nothing
    // lower is free, a growth adds what was asked for or the least it
    // grows by.
    const slab = 32 * 1024;
    const grow_min = 64 * 1024;
    var spare: usize = 0;
    var tail: usize = 0;
    var steps: usize = 0;
    while (true) : (steps += 1) {
        try std.testing.expect(steps < 64);
        switch (next(spare, tail)) {
            .slab => {
                if (tail < slab) tail += @max(slab, grow_min);
                tail -= slab;
                spare += 1;
            },
            .grow => |n| tail += @max(n, grow_min),
            .done => break,
        }
    }
    try std.testing.expect(!short(spare, tail));
    try std.testing.expect(spare * slab + tail <= heldMost(slab, grow_min));
}

test "what is held ahead is less than Linux keeps free, down to a machine of 16 MiB" {
    const held = heldMost(32 * 1024, 64 * 1024);
    try std.testing.expectEqual(@as(usize, 256 * 1024), held);
    try std.testing.expectEqual(@as(u64, 2896 * 1024), linuxMinFree(512 << 20));
    try std.testing.expectEqual(@as(u64, 1024 * 1024), linuxMinFree(64 << 20));
    try std.testing.expect(held <= linuxMinFree(16 << 20));
    try std.testing.expect(held <= linuxMinFree(512 << 20));
}
