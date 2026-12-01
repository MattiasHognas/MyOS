//! Tests of the completion core (`src/kernel/io_core.zig`): a request ends
//! once or is cancelled once, its callback runs while it is `ending`, and
//! a queue ends its requests in the order they came.

const std = @import("std");
const io = @import("io_core");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// What the callbacks saw: how often they ran, the state during the
/// call, and the order the requests ended in.
const Seen = struct {
    calls: usize = 0,
    state_in_call: io.State = .idle,
    order: [8]usize = @splat(0),
};
var seen: Seen = .{};

fn note(r: *io.Request) void {
    seen.order[seen.calls] = r.ctx;
    seen.calls += 1;
    seen.state_in_call = r.state.load(.acquire);
}

fn request(ctx: usize) io.Request {
    return .{ .done = note, .ctx = ctx };
}

test "a request in a queue ends once, its callback seeing it ending" {
    seen = .{};
    var q: io.Queue = .{};
    var r = request(1);
    q.add(&r);
    try expect(r.pending());
    try expectEqual(1, q.count());
    q.end(&r, 42);
    try expectEqual(1, seen.calls);
    try expectEqual(.ending, seen.state_in_call);
    try expect(r.ended() and r.over());
    try expectEqual(42, r.result);
    try expect(q.empty());
    // Too late to cancel: it has ended.
    try expect(!q.cancel(&r));
    try expect(r.ended());
}

test "a request cancelled first is never ended" {
    seen = .{};
    var q: io.Queue = .{};
    var a = request(1);
    var b = request(2);
    q.add(&a);
    q.add(&b);
    try expect(q.cancel(&a));
    try expectEqual(.cancelled, a.state.load(.acquire));
    try expect(a.over() and !a.ended());
    try expectEqual(1, q.endAll(7));
    try expectEqual(1, seen.calls);
    try expectEqual(2, seen.order[0]);
}

test "a queue ends its requests first come first, from the middle too" {
    seen = .{};
    var q: io.Queue = .{};
    var rs: [5]io.Request = undefined;
    for (&rs, 0..) |*r, i| {
        r.* = request(i + 1);
        q.add(r);
    }
    try expect(q.cancel(&rs[2])); // from the middle
    try expect(q.cancel(&rs[4])); // the last
    try expectEqual(&rs[0], q.endFirst(0).?);
    try expectEqual(2, q.endAll(0));
    try expectEqual(null, q.endFirst(0));
    try expectEqual(3, seen.calls);
    try expectEqual([3]usize{ 1, 2, 4 }, seen.order[0..3].*);
    // Handed over again, a request starts afresh.
    q.add(&rs[0]);
    try expect(rs[0].pending() and rs[0].result == 0);
    try expectEqual(1, q.count());
}

test "a request alone: whoever comes first of ender and canceller wins" {
    seen = .{};
    var r = request(9);
    r.begin();
    try expect(r.endAlone(5));
    try expect(!r.endAlone(6)); // a second ender finds it over
    try expect(!r.cancelAlone());
    try expectEqual(5, r.result);
    try expectEqual(1, seen.calls);

    r.begin();
    try expect(r.cancelAlone());
    try expect(!r.endAlone(1));
    try expect(!r.cancelAlone());
    try expectEqual(1, seen.calls);
    try expect(r.over() and !r.ended());
}

fn spin() void {}

test "a request alone ended from many threads ends once" {
    var counter = std.atomic.Value(usize).init(0);
    const Ctx = struct {
        fn done(r: *io.Request) void {
            const c: *std.atomic.Value(usize) = @ptrFromInt(r.ctx);
            _ = c.fetchAdd(1, .seq_cst);
        }
        fn end(r: *io.Request, wins: *std.atomic.Value(usize)) void {
            if (r.endAlone(1)) _ = wins.fetchAdd(1, .seq_cst);
        }
    };
    for (0..200) |_| {
        counter.store(0, .seq_cst);
        var wins = std.atomic.Value(usize).init(0);
        var r: io.Request = .{ .done = Ctx.done, .ctx = @intFromPtr(&counter) };
        r.begin();
        var threads: [4]std.Thread = undefined;
        for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Ctx.end, .{ &r, &wins });
        const cancelled = r.cancelAlone();
        if (!cancelled) r.waitOver(spin);
        for (threads) |t| t.join();
        try expectEqual(@as(usize, if (cancelled) 0 else 1), counter.load(.seq_cst));
        try expectEqual(counter.load(.seq_cst), wins.load(.seq_cst));
        try expect(r.over());
    }
}
