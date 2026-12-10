//! Host tests for the identities a view allows (`src/kernel/viewids.zig`).

const std = @import("std");
const v = @import("viewids");
const expect = std.testing.expect;

const root: v.Held = .{ .uid = .{ 0, 0, 0, 0 }, .gid = .{ 0, 0, 0, 0 }, .groups = &.{} };

test "a view that says nothing allows every ID" {
    const any: v.Ids = .{};
    try expect(any.users.has(0) and any.users.has(4_000_000_000) and any.groups.has(65534));
    try expect(v.allowsAll(&any, .{ .uid = .{ 1, 2, 3, 2 }, .gid = .{ 4, 5, 6, 5 }, .groups = &.{ 7, 8 } }));
}

test "lists allow their IDs and no others" {
    const ids = try v.narrow(&.{}, &.{ 0, 1000 }, &.{ 0, 100 }, root);
    try expect(ids.users.has(0) and ids.users.has(1000) and !ids.users.has(1001) and !ids.users.has(100));
    try expect(ids.groups.has(100) and !ids.groups.has(1000));
    try expect(v.allowsAll(&ids, .{ .uid = .{ 1000, 0, 1000, 0 }, .gid = .{ 100, 100, 0, 100 }, .groups = &.{100} }));
    try expect(!v.allowsAll(&ids, .{ .uid = .{ 1000, 1000, 2, 1000 }, .gid = .{ 100, 100, 100, 100 }, .groups = &.{} })); // the saved user
    try expect(!v.allowsAll(&ids, .{ .uid = .{ 0, 0, 0, 0 }, .gid = .{ 0, 0, 0, 0 }, .groups = &.{ 0, 7 } })); // a supplementary group
}

test "what is no list is refused" {
    try expect(v.narrow(&.{}, &.{}, &.{0}, root) == error.Invalid);
    try expect(v.narrow(&.{}, &.{0}, &.{}, root) == error.Invalid);
    const many: [v.MAX + 1]u32 = @splat(0);
    try expect(v.narrow(&.{}, &many, &.{0}, root) == error.Invalid);
    _ = try v.narrow(&.{}, many[0..v.MAX], many[0..v.MAX], root);
}

test "a narrowing keeps every ID the process holds" {
    try expect(v.narrow(&.{}, &.{1000}, &.{0}, root) == error.Held);
    try expect(v.narrow(&.{}, &.{0}, &.{1000}, root) == error.Held);
    const with_groups: v.Held = .{ .uid = .{ 0, 0, 0, 0 }, .gid = .{ 0, 0, 0, 0 }, .groups = &.{ 0, 27 } };
    try expect(v.narrow(&.{}, &.{0}, &.{0}, with_groups) == error.Held);
    _ = try v.narrow(&.{}, &.{0}, &.{ 0, 27 }, with_groups);
}

test "lists are only narrowed" {
    const wide = try v.narrow(&.{}, &.{ 0, 1000, 2000 }, &.{ 0, 1000 }, root);
    try expect(v.narrow(&wide, &.{ 0, 3000 }, &.{0}, root) == error.Wider);
    try expect(v.narrow(&wide, &.{0}, &.{ 0, 2000 }, root) == error.Wider);
    const narrower = try v.narrow(&wide, &.{ 0, 2000 }, &.{0}, root);
    try expect(narrower.users.has(2000) and !narrower.users.has(1000) and !narrower.groups.has(1000));
    try expect(v.narrow(&narrower, &.{ 0, 1000 }, &.{0}, root) == error.Wider);
}

test "a narrowed list never allows what the wider did not (random)" {
    var prng = std.Random.DefaultPrng.init(0x1d5);
    const r = prng.random();
    for (0..20_000) |_| {
        var a: [v.MAX]u32 = undefined;
        var b: [v.MAX]u32 = undefined;
        const na = r.intRangeAtMost(usize, 1, v.MAX);
        const nb = r.intRangeAtMost(usize, 1, v.MAX);
        for (a[0..na]) |*x| x.* = r.uintLessThan(u32, 40);
        for (b[0..nb]) |*x| x.* = r.uintLessThan(u32, 40);
        a[0] = 0;
        b[0] = 0;
        const old = try v.narrow(&.{}, a[0..na], a[0..na], root);
        const new = v.narrow(&old, b[0..nb], b[0..nb], root) catch |e| {
            try expect(e == error.Wider);
            continue;
        };
        for (0..40) |id| {
            const x: u32 = @intCast(id);
            try expect(!new.users.has(x) or old.users.has(x));
            try expect(!new.groups.has(x) or old.groups.has(x));
        }
    }
}
