//! Host tests of what each process holds of the GPU's memory
//! (`src/kernel/drm/gpu_account.zig`).

const std = @import("std");
const testing = std.testing;
const account = @import("gpu_account");

test "a charge past the limit is refused and charges nothing" {
    var t: account.Table = .{};
    defer t.deinit(testing.allocator);
    const a = try t.charge(testing.allocator, 7, .memory, 600, 1000);
    try testing.expectError(error.OverLimit, t.charge(testing.allocator, 7, .memory, 401, 1000));
    try testing.expectEqual(@as(u64, 600), a.held(.memory));
    const b = try t.charge(testing.allocator, 7, .memory, 400, 1000);
    try testing.expect(a == b);
    try testing.expectEqual(@as(u64, 1000), a.held(.memory));
    account.uncharge(a, .memory, 600);
    account.uncharge(b, .memory, 400);
    try testing.expectEqual(@as(u64, 0), t.live());
}

test "one process at its limit leaves the others theirs" {
    var t: account.Table = .{};
    defer t.deinit(testing.allocator);
    const a = try t.charge(testing.allocator, 1, .visible, 128, 128);
    try testing.expectError(error.OverLimit, t.charge(testing.allocator, 1, .visible, 1, 128));
    const b = try t.charge(testing.allocator, 2, .visible, 128, 128);
    try testing.expect(a != b);
    // Memory and the region are counted apart.
    const c = try t.charge(testing.allocator, 1, .memory, 4096, 4096);
    try testing.expect(c == a);
    try testing.expectEqual(@as(usize, 2), t.live());
    account.uncharge(a, .visible, 128);
    account.uncharge(c, .memory, 4096);
    account.uncharge(b, .visible, 128);
    try testing.expectEqual(@as(usize, 0), t.live());
}

test "a size larger than the limit is refused without overflow" {
    var t: account.Table = .{};
    defer t.deinit(testing.allocator);
    try testing.expectError(error.OverLimit, t.charge(testing.allocator, 3, .memory, std.math.maxInt(u64), 1 << 30));
    // The account made for the refused charge is not kept.
    try testing.expectEqual(@as(usize, 0), t.list.items.len);
}

test "an account let go of from elsewhere is freed by the next charge" {
    var t: account.Table = .{};
    defer t.deinit(testing.allocator);
    const a = try t.charge(testing.allocator, 5, .memory, 10, 100);
    account.uncharge(a, .memory, 10);
    try testing.expectEqual(@as(usize, 1), t.list.items.len);
    const b = try t.charge(testing.allocator, 6, .memory, 10, 100);
    try testing.expectEqual(@as(usize, 1), t.list.items.len);
    try testing.expectEqual(@as(u64, 6), t.list.items[0].pid);
    account.uncharge(b, .memory, 10);
}
