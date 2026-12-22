//! Host tests of the mount tables (`src/kernel/mounttable.zig`): which of
//! the VFS's mounts each table holds, the copy a view makes of the table
//! it saw, and the mounts no table holds any more.

const std = @import("std");
const mounttable = @import("vfs").mounttable;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Tables = mounttable.Tables(32);

test "mount tables: a mount in the machine's table alone is everywhere" {
    var ts: Tables = .{};
    ts.add(&ts.machine, 0);
    ts.add(&ts.machine, 3);
    try expectEqual(@as(u32, 0b1001), ts.everywhere.load(.monotonic));
    try expectEqual(@as(u16, 1), ts.holdersOf(3));
    // Added twice: one holder.
    ts.add(&ts.machine, 3);
    try expectEqual(@as(u16, 1), ts.holdersOf(3));
}

test "mount tables: a copy holds what it was copied from, and is changed alone" {
    var ts: Tables = .{};
    ts.add(&ts.machine, 0);
    ts.add(&ts.machine, 1);
    var view: mounttable.Table = .{};
    try expect(ts.copy(&ts.machine, &view));
    // Copied once: another copy into it does nothing.
    try expect(!ts.copy(&ts.machine, &view));
    try expectEqual(@as(u32, 0b11), view.members.load(.monotonic));
    try expectEqual(@as(u16, 2), ts.holdersOf(0));
    try expectEqual(@as(u32, 0b11), ts.everywhere.load(.monotonic));

    // A mount in the view: in its table only, and not everywhere.
    ts.add(&view, 5);
    try expectEqual(@as(u32, 0b100011), view.members.load(.monotonic));
    try expectEqual(@as(u32, 0b11), ts.machine.members.load(.monotonic));
    try expectEqual(@as(u32, 0b11), ts.everywhere.load(.monotonic));
    const S = struct {
        var t: *const mounttable.Table = undefined;
        fn of() *const mounttable.Table {
            return t;
        }
    };
    S.t = &view;
    try expect(ts.sees(5, S.of));
    try expectEqual(@as(u32, 0b100011), ts.within(0b100111, S.of));
    S.t = &ts.machine;
    try expect(!ts.sees(5, S.of) and ts.sees(1, S.of));
    try expectEqual(@as(u32, 0b11), ts.within(0b100111, S.of));

    // The machine's mount 1 out of the view: it stays in the machine's.
    try expect(!ts.remove(&view, 1));
    try expectEqual(@as(u16, 1), ts.holdersOf(1));
    try expectEqual(@as(u32, 0b1), ts.everywhere.load(.monotonic));
    // Out of a table that does not hold it: nothing.
    try expect(!ts.remove(&view, 1));
    // Out of its last table: the VFS's to take apart.
    try expect(ts.remove(&ts.machine, 1));
    try expectEqual(@as(u16, 0), ts.holdersOf(1));
}

test "mount tables: a table that goes leaves the mounts only it held" {
    var ts: Tables = .{};
    ts.add(&ts.machine, 0);
    var a: mounttable.Table = .{};
    var b: mounttable.Table = .{};
    try expect(ts.copy(&ts.machine, &a));
    ts.add(&a, 7);
    try expect(ts.copy(&a, &b)); // made from `a` after its mount
    ts.add(&b, 9);
    try expectEqual(@as(u32, 1), ts.everywhere.load(.monotonic));
    try expectEqual(@as(u32, 0), ts.drop(&a)); // 7 is still `b`'s
    try expectEqual(@as(u16, 1), ts.holdersOf(7));
    // With `a` gone, `b` and the machine share 0 alone.
    try expectEqual(@as(u32, 1), ts.everywhere.load(.monotonic));
    try expectEqual(@as(u32, 1 << 7 | 1 << 9), ts.drop(&b));
    try expectEqual(@as(u32, 0), ts.drop(&b)); // dropped already
    try expectEqual(@as(u32, 1), ts.count);
    try expectEqual(@as(u32, 1), ts.everywhere.load(.monotonic));
    try expectEqual(@as(u16, 1), ts.holdersOf(0));
}

test "mount tables: what is everywhere follows the tables there are" {
    var ts: Tables = .{};
    ts.add(&ts.machine, 2);
    var a: mounttable.Table = .{};
    try expect(ts.copy(&ts.machine, &a));
    // Mounted by the machine after the copy: not in `a`, so not everywhere.
    ts.add(&ts.machine, 4);
    try expectEqual(@as(u32, 1 << 2), ts.everywhere.load(.monotonic));
    // `a` gone: the machine's table is all there is.
    _ = ts.drop(&a);
    try expectEqual(@as(u32, 1 << 2 | 1 << 4), ts.everywhere.load(.monotonic));
}

/// What a kernel gives `Tables.quiet` and `Tables.wake`, counting: wrong
/// if the table is taken when either is called, or `wake` is not given
/// what the `quiet` before it returned.
const Quiet = struct {
    var ts: *Tables = undefined;
    var quiets: u32 = 0;
    var wakes: u32 = 0;
    var wrong: u32 = 0;

    fn quiet() u64 {
        if (ts.busy.load(.monotonic) or quiets != wakes) wrong += 1;
        quiets += 1;
        return 0x5a00 + quiets;
    }

    fn wake(token: u64) void {
        if (ts.busy.load(.monotonic) or token != 0x5a00 + quiets or wakes + 1 != quiets) wrong += 1;
        wakes += 1;
    }
};

test "mount tables: every change is made between quiet and wake, the table taken only between them" {
    var ts: Tables = .{ .quiet = Quiet.quiet, .wake = Quiet.wake };
    Quiet.ts = &ts;
    Quiet.quiets = 0;
    Quiet.wakes = 0;
    Quiet.wrong = 0;
    var view: mounttable.Table = .{};
    var calls: u32 = 0;
    // Each call, with the ways out of it that change nothing.
    ts.add(&ts.machine, 0);
    ts.add(&ts.machine, 0);
    calls += 2;
    try expect(ts.copy(&ts.machine, &view));
    try expect(!ts.copy(&ts.machine, &view));
    calls += 2;
    ts.add(&view, 4);
    try expectEqual(@as(u16, 1), ts.holdersOf(4));
    calls += 2;
    try expect(!ts.remove(&view, 0));
    try expect(!ts.remove(&view, 0));
    try expect(ts.remove(&view, 4));
    calls += 3;
    ts.add(&view, 6);
    try expectEqual(@as(u32, 1 << 6), ts.drop(&view));
    try expectEqual(@as(u32, 0), ts.drop(&view));
    calls += 3;
    try expectEqual(calls, Quiet.quiets);
    try expectEqual(calls, Quiet.wakes);
    try expectEqual(@as(u32, 0), Quiet.wrong);
    try expect(!ts.busy.load(.monotonic));
    // What the calls did is what they do without.
    try expectEqual(@as(u32, 1), ts.machine.members.load(.monotonic));
    try expectEqual(@as(u32, 1), ts.everywhere.load(.monotonic));
}
