//! Host tests of the rules a hung GPU context is found by
//! (`src/kernel/gpu_watch.zig`).

const std = @import("std");
const testing = std.testing;
const watch = @import("gpu_watch");

const Item = struct { out: bool, ctx: u32 = 0, sent: u64 = 0 };

fn streamOf(it: *const Item) ?watch.Stream {
    return if (it.out) .{ .ctx = it.ctx, .sent = it.sent } else null;
}

test "no stream waited for long enough: no context hangs" {
    const a: watch.Answered = .{};
    const items = [_]Item{ .{ .out = true, .ctx = 1, .sent = 100 }, .{ .out = false, .ctx = 2, .sent = 0 } };
    try testing.expectEqual(@as(?u32, null), watch.guilty(Item, &items, streamOf, &a, 105, 10));
    try testing.expectEqual(@as(?u64, 110), watch.nextCheck(Item, &items, streamOf, &a, 10));
    try testing.expectEqual(@as(?u64, null), watch.nextCheck(Item, items[1..], streamOf, &a, 10));
}

test "of the contexts past the time, the one waited for the longest" {
    const a: watch.Answered = .{};
    const items = [_]Item{
        .{ .out = true, .ctx = 1, .sent = 50 },
        .{ .out = true, .ctx = 2, .sent = 20 },
        .{ .out = true, .ctx = 3, .sent = 95 },
        .{ .out = false, .ctx = 4, .sent = 0 },
    };
    try testing.expectEqual(@as(?u32, 2), watch.guilty(Item, &items, streamOf, &a, 100, 10));
    try testing.expectEqual(@as(?u32, 2), watch.guilty(Item, &items, streamOf, &a, 40, 10));
    try testing.expectEqual(@as(?u32, null), watch.guilty(Item, &items, streamOf, &a, 29, 10));
}

test "a stream behind others of its context is waited for from the last answer" {
    var a: watch.Answered = .{};
    // Context 1's second stream was sent at 10, behind one answered at 95.
    const items = [_]Item{ .{ .out = true, .ctx = 1, .sent = 10 }, .{ .out = true, .ctx = 2, .sent = 30 } };
    a.answered(1, 95);
    try testing.expectEqual(@as(?u32, 2), watch.guilty(Item, &items, streamOf, &a, 100, 10));
    try testing.expectEqual(@as(?u64, 40), watch.nextCheck(Item, &items, streamOf, &a, 10));
    // A reset gives every stream its whole time again.
    a.reset = 100;
    try testing.expectEqual(@as(?u32, null), watch.guilty(Item, &items, streamOf, &a, 105, 10));
    try testing.expectEqual(@as(?u64, 110), watch.nextCheck(Item, &items, streamOf, &a, 10));
}

test "contexts sharing an entry are found later, never wrongly" {
    var a: watch.Answered = .{};
    const items = [_]Item{.{ .out = true, .ctx = 3, .sent = 0 }};
    a.answered(3 + 256, 50);
    try testing.expectEqual(@as(?u32, null), watch.guilty(Item, &items, streamOf, &a, 55, 10));
    try testing.expectEqual(@as(?u32, 3), watch.guilty(Item, &items, streamOf, &a, 60, 10));
}

test "a time in the future does not underflow" {
    const a: watch.Answered = .{};
    const items = [_]Item{.{ .out = true, .ctx = 1, .sent = 1000 }};
    try testing.expectEqual(@as(?u32, null), watch.guilty(Item, &items, streamOf, &a, 10, 10));
    const late = [_]Item{.{ .out = true, .ctx = 1, .sent = std.math.maxInt(u64) - 1 }};
    try testing.expectEqual(@as(?u64, std.math.maxInt(u64)), watch.nextCheck(Item, &late, streamOf, &a, 10));
}
