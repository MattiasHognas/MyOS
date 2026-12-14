//! Host tests for the sort of `/proc/profile` (`src/kernel/profile_sort.zig`):
//! it puts in the same order as `std.mem.sort`, whatever the input.

const std = @import("std");
const profile_sort = @import("profile_sort");
const expectEqualSlices = std.testing.expectEqualSlices;

fn less(a: u64, b: u64) bool {
    return a < b;
}

const Entry = struct { name: usize, count: usize };

/// As `/proc/profile` orders its functions: most first, equal counts by name.
fn more(a: Entry, b: Entry) bool {
    return a.count > b.count or (a.count == b.count and a.name < b.name);
}

fn moreStd(_: void, a: Entry, b: Entry) bool {
    return more(a, b);
}

test "profile sort: empty, one and two items" {
    var none: [0]u64 = .{};
    profile_sort.sort(u64, &none, less);
    var one = [_]u64{7};
    profile_sort.sort(u64, &one, less);
    try expectEqualSlices(u64, &.{7}, &one);
    var two = [_]u64{ 9, 3 };
    profile_sort.sort(u64, &two, less);
    try expectEqualSlices(u64, &.{ 3, 9 }, &two);
}

test "profile sort: sorted, reversed and equal input" {
    var up: [100]u64 = undefined;
    for (&up, 0..) |*v, i| v.* = i;
    var down: [100]u64 = undefined;
    for (&down, 0..) |*v, i| v.* = 99 - i;
    var same: [100]u64 = @splat(5);
    profile_sort.sort(u64, &up, less);
    profile_sort.sort(u64, &down, less);
    profile_sort.sort(u64, &same, less);
    try expectEqualSlices(u64, &up, &down);
    for (up, 0..) |v, i| try std.testing.expectEqual(i, v);
    for (same) |v| try std.testing.expectEqual(5, v);
}

test "profile sort: random addresses in the order std.mem.sort gives" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    var len: usize = 0;
    while (len < 2000) : (len += 37) {
        const a = try std.testing.allocator.alloc(u64, len);
        defer std.testing.allocator.free(a);
        // Few distinct values, as samples in a handful of functions are.
        for (a) |*v| v.* = 0xffffffff80000000 + r.uintLessThan(u64, 64) * 16;
        const b = try std.testing.allocator.dupe(u64, a);
        defer std.testing.allocator.free(b);
        profile_sort.sort(u64, a, less);
        std.mem.sort(u64, b, {}, std.sort.asc(u64));
        try expectEqualSlices(u64, b, a);
    }
}

test "profile sort: counts most first, ties by name, as the stable sort did" {
    var prng = std.Random.DefaultPrng.init(42);
    const r = prng.random();
    // Built in the order of their names, as the report counts them; a
    // stable sort by count alone then leaves ties in that order.
    var entries: [500]Entry = undefined;
    for (&entries, 0..) |*e, i| e.* = .{ .name = 0x1000 + i * 8, .count = r.uintLessThan(usize, 20) };
    var stable = entries;
    std.mem.sort(Entry, &stable, {}, struct {
        fn byCount(_: void, a: Entry, b: Entry) bool {
            return a.count > b.count;
        }
    }.byCount);
    var heap = entries;
    profile_sort.sort(Entry, &heap, more);
    try expectEqualSlices(Entry, &stable, &heap);
    try std.testing.expect(std.sort.isSorted(Entry, &heap, {}, moreStd));
}
