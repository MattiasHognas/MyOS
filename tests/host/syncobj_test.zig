//! Host tests of DRM's sync objects: the fences, the timeline's chain and
//! the slot's rules (`src/kernel/drm/fence.zig`), and the calls' checks
//! (`src/kernel/drm/syncobj_core.zig`).

const std = @import("std");
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const fence = @import("drm_fence");
const core = @import("drm_kms").syncobj_core;
const E = @import("abi").E;

// The tests run on one thread: the lock is a flag that catches one taken
// twice.
const Env = struct {
    var held = false;
    pub const Held = void;

    pub fn allocator() std.mem.Allocator {
        return testing.allocator;
    }

    pub fn lock() Held {
        std.debug.assert(!held);
        held = true;
    }

    pub fn unlock(_: Held) void {
        held = false;
    }
};

const F = fence.Fences(Env);
const Fence = fence.Fence;
const Slot = fence.Slot;

fn plain(context: u64, seqno: u64) !*Fence {
    return F.create(context, seqno, "test", "test");
}

fn signal(f: *Fence) void {
    _ = F.markSignalled(f, 100, 0);
}

fn expectNoneLive() !void {
    try expectEqual(@as(u64, 0), F.live.load(.monotonic));
}

test "a plain fence is signalled once, with its error" {
    const f = try plain(1, 1);
    try expect(!F.isSignalled(f));
    try expectEqual(@as(i32, 0), F.status(f));
    try expect(F.markSignalled(f, 5, -19));
    try expect(!F.markSignalled(f, 6, 0));
    try expectEqual(@as(i32, -19), F.status(f));
    try expectEqual(@as(u64, 5), f.timestamp);
    F.release(f);
    try expectNoneLive();
}

test "points added in order share a timeline and are reached in order" {
    var s: Slot = .{};
    const a = try plain(9, 1);
    const b = try plain(9, 2);
    try F.addPoint(&s, a, 1);
    try F.addPoint(&s, b, 2);
    const head = F.get(&s).?;
    try expectEqual(@as(u64, 2), head.seqno);
    try expectEqual(@as(u64, 1), head.kind.chain.prev_seqno);
    try expectEqual(@as(u64, 0), F.query(&s, false));
    try expectEqual(@as(u64, 2), F.query(&s, true));

    // Point 1's fence, not point 2's.
    const p1 = try F.find(&s, 1);
    try expect(p1 != head);
    try expect(p1.kind.chain.fence == a);
    try expect(!F.isSignalled(p1));
    signal(a);
    try expect(F.isSignalled(p1));
    try expect(!F.isSignalled(head));
    try expectEqual(@as(u64, 1), F.query(&s, false));
    signal(b);
    try expect(F.isSignalled(head));
    try expectEqual(@as(u64, 2), F.query(&s, false));

    F.release(p1);
    F.release(head);
    F.release(a);
    F.release(b);
    F.replace(&s, null);
    try expectNoneLive();
}

test "a point past the last one added is not there; one reached and let go of is the stub" {
    var s: Slot = .{};
    try testing.expectError(error.Invalid, F.find(&s, 0));
    const a = try plain(3, 1);
    try F.addPoint(&s, a, 1);
    try testing.expectError(error.Invalid, F.find(&s, 2));
    signal(a);
    // The next point's walk takes out point 1, reached.
    const b = try plain(3, 2);
    try F.addPoint(&s, b, 2);
    const p1 = try F.find(&s, 1);
    try expect(F.isSignalled(p1));
    F.release(p1);
    F.release(a);
    F.release(b);
    F.replace(&s, null);
    try expectNoneLive();
}

test "a walk lets go of the points reached, a long timeline stays short" {
    var s: Slot = .{};
    var point: u64 = 1;
    while (point <= 200) : (point += 1) {
        const f = try plain(4, point);
        try F.addPoint(&s, f, point);
        signal(f);
        F.release(f);
    }
    // What is left: the head and a node or two before it.
    try expect(F.live.load(.monotonic) <= 4);
    try expectEqual(@as(u64, 200), F.query(&s, false));
    F.replace(&s, null);
    try expectNoneLive();
}

test "a point added out of order goes on a new timeline, no earlier than the last" {
    var s: Slot = .{};
    const a = try plain(5, 1);
    const b = try plain(5, 2);
    try F.addPoint(&s, a, 5);
    const first = F.get(&s).?;
    try F.addPoint(&s, b, 3);
    const head = F.get(&s).?;
    try expect(head.context != first.context);
    try expectEqual(@as(u64, 5), head.seqno);
    F.release(first);
    F.release(head);
    F.release(a);
    F.release(b);
    F.replace(&s, null);
    try expectNoneLive();
}

test "a binary fence before the first point is waited for by every point" {
    var s: Slot = .{};
    const before = try plain(6, 1);
    F.replace(&s, before);
    const a = try plain(7, 1);
    try F.addPoint(&s, a, 1);
    const p1 = try F.find(&s, 1);
    signal(a);
    try expect(!F.isSignalled(p1));
    signal(before);
    try expect(F.isSignalled(p1));
    F.release(p1);
    F.release(a);
    F.release(before);
    F.replace(&s, null);
    try expectNoneLive();
}

test "a merge keeps one fence of each timeline, the later" {
    const a1 = try plain(11, 1);
    const a2 = try plain(11, 2);
    const b = try plain(12, 1);
    const done = try plain(13, 1);
    signal(done);
    const m = try F.merge(&.{ a1, b, a2, done });
    try expect(m.kind == .array);
    try expectEqual(@as(usize, 2), m.kind.array.len);
    try expect(m.kind.array[0] == a2);
    try expect(m.kind.array[1] == b);
    signal(a2);
    try expect(!F.isSignalled(m));
    _ = F.markSignalled(b, 200, -5);
    try expect(F.isSignalled(m));
    try expectEqual(@as(i32, -5), F.status(m));
    try expectEqual(@as(u64, 200), m.timestamp);
    F.release(m);

    // One fence left is that fence; none left is the stub.
    const one = try F.merge(&.{ a1, done });
    try expect(one == a1);
    F.release(one);
    signal(a1);
    const none = try F.merge(&.{ a1, done });
    try expect(none == &F.stub);
    F.release(none);

    for ([_]*Fence{ a1, a2, b, done }) |f| F.release(f);
    try expectNoneLive();
}

test "a chain's leaves are the fences under its points not reached" {
    var s: Slot = .{};
    const a = try plain(21, 1);
    const b = try plain(22, 1);
    try F.addPoint(&s, a, 1);
    try F.addPoint(&s, b, 2);
    const head = F.get(&s).?;
    const l = try F.leaves(&.{head});
    try expectEqual(@as(usize, 2), l.len);
    for (l) |f| F.release(f);
    testing.allocator.free(l);
    // A chain put in another slot is flattened first.
    var t: Slot = .{};
    try F.addPoint(&t, head, 1);
    const th = F.get(&t).?;
    try expect(th.kind.chain.fence.kind == .array);
    F.release(th);
    F.release(head);
    for ([_]*Fence{ a, b }) |f| F.release(f);
    F.replace(&s, null);
    F.replace(&t, null);
    try expectNoneLive();
}

test "the requests are the sync objects' and theirs alone" {
    try expect(core.isSyncobj(0xBF));
    try expect(core.isSyncobj(0xCF));
    try expect(!core.isSyncobj(0xC6)); // MODE_LIST_LESSEES
    try expect(!core.isSyncobj(0xCE)); // MODE_GETFB2
    for (0..256) |i| {
        const nr: u8 = @intCast(i);
        try expectEqual(core.isSyncobj(nr), core.callOf(nr) != null);
    }
}

test "a handle's export and import are as Linux checks them" {
    const S = @import("drm_kms").uapi.SYNCOBJ;
    var h: @import("drm_kms").uapi.SyncobjHandle = .{ .handle = 1 };
    try expect(core.exportPlan(&h) == .object);
    h.point = 3;
    try expectEqual(E.INVAL, core.exportPlan(&h).err);
    h.flags = S.HANDLE_TO_FD_EXPORT_SYNC_FILE;
    try expectEqual(@as(u64, 0), core.exportPlan(&h).sync_file);
    h.flags |= S.HANDLE_TO_FD_TIMELINE;
    try expectEqual(@as(u64, 3), core.exportPlan(&h).sync_file);
    h.flags = S.HANDLE_TO_FD_TIMELINE;
    try expectEqual(E.INVAL, core.exportPlan(&h).err);
    h.flags = 4;
    try expectEqual(E.INVAL, core.exportPlan(&h).err);
    h = .{ .handle = 1, .pad = 1 };
    try expectEqual(E.INVAL, core.importPlan(&h).err);
    h = .{ .handle = 1, .flags = S.FD_TO_HANDLE_IMPORT_SYNC_FILE | S.FD_TO_HANDLE_TIMELINE, .point = 7 };
    try expectEqual(@as(u64, 7), core.importPlan(&h).sync_file);
}

test "a wait's flags, count and time" {
    const S = @import("drm_kms").uapi.SYNCOBJ;
    try expect(core.waitFlagsValid(S.WAIT_ALL | S.WAIT_FOR_SUBMIT | S.WAIT_DEADLINE, false));
    try expect(!core.waitFlagsValid(S.WAIT_AVAILABLE, false));
    try expect(core.waitFlagsValid(S.WAIT_AVAILABLE, true));
    try expect(!core.waitFlagsValid(1 << 4, true));
    try expect(core.countValid(0, true));
    try expect(!core.countValid(0, false));
    try expect(core.countValid(core.MAX_HANDLES, false));
    try expect(!core.countValid(core.MAX_HANDLES + 1, true));
    try expectEqual(@as(u64, 0), core.deadlineOf(0, 50));
    try expectEqual(@as(u64, 0), core.deadlineOf(-1, 50));
    try expectEqual(@as(u64, 0), core.deadlineOf(40, 50));
    try expectEqual(@as(u64, 60), core.deadlineOf(60, 50));
}

test "a wait for all is done when every one is reached, for any at the first" {
    const S = @import("drm_kms").uapi.SYNCOBJ;
    const st = [_]core.State{ .pending, .reached, .reached };
    try expectEqual(@as(?u32, 1), core.look(&st, 0).done);
    try expect(core.look(&st, S.WAIT_ALL) == .wait);
    const all = [_]core.State{ .reached, .reached };
    try expectEqual(@as(?u32, 0), core.look(&all, S.WAIT_ALL).done);
    const none = [_]core.State{ .missing, .pending };
    try expect(core.look(&none, 0) == .wait);
}
