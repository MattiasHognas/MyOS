//! Host tests for the I/O page tables both IOMMUs walk
//! (`src/drivers/iommu_table.zig`), in VT-d's format and in AMD-Vi's, with
//! tables in memory of the test's own: pages mapped one by one and as a
//! 2 MiB leaf where they are one aligned run, what is in the way, the
//! two passes of an unmapping (each page let go of once, in the second),
//! and a domain's tables freed with what is still mapped in them.

const std = @import("std");
const table = @import("iommu_table");
const vtd = @import("vtd_core");
const amd = @import("amdvi_core");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const P = table.PAGE;

/// Tables in an array: a table's "physical" address is its index plus
/// one, times a page. Each page let go of is counted by its address.
const Mem = struct {
    const MAX = 64;
    var tables: [MAX][512]u64 = undefined;
    var used: [MAX]bool = @splat(false);
    var made: usize = 0;
    var freed: usize = 0;
    var flushes: usize = 0;
    var released: std.AutoHashMapUnmanaged(u64, u32) = .empty;

    fn reset() void {
        used = @splat(false);
        made = 0;
        freed = 0;
        flushes = 0;
        released.clearAndFree(std.testing.allocator);
    }

    pub fn entries(phys: u64) *[512]u64 {
        return &tables[@intCast(phys / P - 1)];
    }

    pub fn allocTable() ?u64 {
        for (&used, 0..) |*u, i| {
            if (u.*) continue;
            u.* = true;
            tables[i] = @splat(0);
            made += 1;
            return (i + 1) * P;
        }
        return null;
    }

    pub fn freeTable(phys: u64) void {
        const i: usize = @intCast(phys / P - 1);
        std.debug.assert(used[i]);
        used[i] = false;
        freed += 1;
    }

    pub fn flush(_: *const u64) void {
        flushes += 1;
    }

    pub fn release(phys: u64, pages: usize) void {
        for (0..pages) |k| {
            const g = released.getOrPut(std.testing.allocator, phys + k * P) catch unreachable;
            if (!g.found_existing) g.value_ptr.* = 0;
            g.value_ptr.* += 1;
        }
    }

    fn timesReleased(phys: u64) u32 {
        return released.get(phys) orelse 0;
    }
};

/// The leaf for `iova` and its level, walking as the IOMMU would; null
/// if nothing (present) maps it.
fn lookup(comptime F: type, root: u64, levels: u3, at: u64) ?struct { e: u64, level: u3 } {
    var t = root;
    var level: u3 = levels - 1;
    while (true) : (level -= 1) {
        const e = Mem.entries(t)[table.index(at, level)];
        if (!F.present(e)) return null;
        if (level == 0 or F.leaf(e, level)) return .{ .e = e, .level = level };
        t = F.addr(e);
    }
}

/// The entry at `level` on the way to `at`, present or not, through
/// the tables above it.
fn raw(comptime F: type, root: u64, levels: u3, at: u64, level: u3) u64 {
    var t = root;
    var l: u3 = levels - 1;
    while (l > level) : (l -= 1) t = F.addr(Mem.entries(t)[table.index(at, l)]);
    return Mem.entries(t)[table.index(at, level)];
}

fn pagesFrom(buf: []u64, first: u64, step: u64) []u64 {
    for (buf, 0..) |*p, i| p.* = first + i * step;
    return buf;
}

fn exercise(comptime F: type, levels: u3) !void {
    const T = table.Table(F, Mem);
    Mem.reset();
    defer Mem.reset();
    const root = Mem.allocTable().?;
    var done: usize = 0;
    var dropped: table.Dropped = .{};

    // Three pages from 0x10_0000, anywhere in memory: one table for each
    // level below the top, three leaves.
    const three = [_]u64{ 0x7_0000_0000, 0x3_0000_5000, 0x9000_0000 };
    try T.map(root, levels, 0x10_0000, &three, false, true, &done, &dropped);
    try expectEqual(@as(usize, 3), done);
    try expectEqual(@as(usize, levels), Mem.made);
    for (three, 0..) |p, k| {
        const l = lookup(F, root, levels, 0x10_0000 + k * P).?;
        try expectEqual(@as(u3, 0), l.level);
        try expectEqual(p, F.addr(l.e));
        try expectEqual(F.page(p, false, 0), l.e);
    }
    try expect(lookup(F, root, levels, 0x10_3000) == null);
    // In the way: what is mapped stays as it was.
    try expectError(error.Busy, T.map(root, levels, 0x10_2000, &.{0x5000}, true, true, &done, &dropped));
    try expectEqual(@as(usize, 0), done);
    try expectEqual(@as(u64, 0x9000_0000), F.addr(lookup(F, root, levels, 0x10_2000).?.e));

    // A run of 512 pages on 2 MiB, at a bus address on 2 MiB: one leaf a
    // level up, no table of pages made for it.
    var run: [512]u64 = undefined;
    const made_before = Mem.made;
    try T.map(root, levels, 0x40_0000, pagesFrom(&run, 0x1_0000_0000, P), true, true, &done, &dropped);
    try expectEqual(@as(usize, 512), done);
    try expectEqual(made_before, Mem.made);
    const big = lookup(F, root, levels, 0x40_0000 + 300 * P).?;
    try expectEqual(@as(u3, 1), big.level);
    try expectEqual(F.page(0x1_0000_0000, true, 1), big.e);
    // Nothing of 4 KiB goes inside it.
    try expectError(error.Busy, T.map(root, levels, 0x40_1000, &.{0x5000}, true, true, &done, &dropped));
    // Not as a leaf: when not asked for, when the run is not on 2 MiB,
    // when the bus address is not, when a table of pages is there.
    try T.map(root, levels, 0x80_0000, pagesFrom(&run, 0x1_0000_0000, P), true, false, &done, &dropped);
    try expectEqual(@as(u3, 0), lookup(F, root, levels, 0x80_0000).?.level);
    try T.map(root, levels, 0xC0_0000, pagesFrom(&run, 0x1_0000_1000, P), true, true, &done, &dropped);
    try expectEqual(@as(u3, 0), lookup(F, root, levels, 0xC0_0000).?.level);
    try T.map(root, levels, 0x100_1000, pagesFrom(&run, 0x1_0000_0000, P), true, true, &done, &dropped);
    try expectEqual(@as(u3, 0), lookup(F, root, levels, 0x100_1000).?.level);
    try expectEqual(@as(u3, 0), lookup(F, root, levels, 0x120_0000).?.level);
    // (0x10_0000's table of pages covers 0 to 2 MiB.)
    try T.map(root, levels, 0, pagesFrom(&run, 0x1_0000_0000, P)[0..256], true, true, &done, &dropped);
    try expectEqual(@as(usize, 256), done);
    try expectError(error.Busy, T.map(root, levels, 0, pagesFrom(&run, 0x2_0000_0000, P), true, true, &done, &dropped));
    try expectEqual(@as(usize, 0), done);

    // Unmapped in two passes: hidden (not present, the address kept,
    // nothing let go of), then cleared (each page let go of once).
    T.hide(root, levels, 0x10_0000, 0x10_0000 + 3 * P);
    T.hide(root, levels, 0x40_0000 + 5 * P, 0x40_0000 + 6 * P); // meets the leaf: all of it
    try expect(lookup(F, root, levels, 0x10_1000) == null);
    try expect(lookup(F, root, levels, 0x40_0000) == null);
    try expectEqual(@as(usize, 0), Mem.released.count());
    const hidden = raw(F, root, levels, 0x10_1000, 0);
    try expect(!F.present(hidden) and F.addr(hidden) == three[1]);
    const hidden_big = raw(F, root, levels, 0x40_0000, 1);
    try expect(!F.present(hidden_big) and F.addr(hidden_big) == 0x1_0000_0000 and F.leaf(hidden_big, 1));
    // Mapping over a hidden entry is refused until it is cleared.
    try expectError(error.Busy, T.map(root, levels, 0x10_1000, &.{0x5000}, true, true, &done, &dropped));
    T.clear(root, levels, 0x10_0000, 0x10_0000 + 3 * P);
    T.clear(root, levels, 0x40_0000 + 5 * P, 0x40_0000 + 6 * P);
    for (three) |p| try expectEqual(@as(u32, 1), Mem.timesReleased(p));
    for (0..512) |k| try expectEqual(@as(u32, 1), Mem.timesReleased(0x1_0000_0000 + k * P));
    // Cleared twice is nothing more.
    T.hide(root, levels, 0x10_0000, 0x10_0000 + 3 * P);
    T.clear(root, levels, 0x10_0000, 0x10_0000 + 3 * P);
    try expectEqual(@as(u32, 1), Mem.timesReleased(three[0]));
    // Free again: mapped anew.
    try T.map(root, levels, 0x10_1000, &.{0x5000}, true, true, &done, &dropped);
    try T.map(root, levels, 0x40_0000, pagesFrom(&run, 0x3_0000_0000, P), true, true, &done, &dropped);
    try expectEqual(@as(u3, 1), lookup(F, root, levels, 0x40_0000).?.level);
    // A range over nothing mapped, and far past what is: passed over.
    T.hide(root, levels, 0x7F_0000_0000, 0x7F_0010_0000);
    T.clear(root, levels, 0x7F_0000_0000, 0x7F_0010_0000);

    // The domain's end: every table freed, each page still mapped let go
    // of once.
    const before = Mem.timesReleased(0x5000);
    T.free(root, levels - 1);
    try expectEqual(Mem.made, Mem.freed);
    try expectEqual(before + 1, Mem.timesReleased(0x5000));
    try expectEqual(@as(u32, 1), Mem.timesReleased(0x3_0000_0000 + 511 * P));
    try expectEqual(@as(u32, 1), Mem.timesReleased(0x9000_0000 + 0)); // (released before; not again)
    if (F.flush_entries) try expect(Mem.flushes > 0) else try expectEqual(@as(usize, 0), Mem.flushes);
}

fn expectError(want: anyerror, got: anytype) !void {
    try std.testing.expectError(want, got);
}

test "VT-d's second-level tables, four levels and three" {
    try exercise(vtd.SlFormat, 4);
    try exercise(vtd.SlFormat, 3);
}

test "AMD-Vi's v1 tables, three levels" {
    try exercise(amd.V1Format, amd.LEVELS);
}

test "a run of pages: one aligned run of 512, or not" {
    var run: [512]u64 = undefined;
    try expect(table.isLargeRun(pagesFrom(&run, 0x20_0000, P)));
    try expect(!table.isLargeRun(pagesFrom(&run, 0x20_1000, P)));
    try expect(!table.isLargeRun(run[0..511]));
    _ = pagesFrom(&run, 0x20_0000, P);
    run[300] += P;
    try expect(!table.isLargeRun(&run));
    try expectEqual(@as(u64, 0x20_0000), table.span(1));
    try expectEqual(@as(usize, 2), table.index(0x40_0000, 1));
}

test "an error part way: what was mapped is said" {
    const T = table.Table(vtd.SlFormat, Mem);
    Mem.reset();
    defer Mem.reset();
    const root = Mem.allocTable().?;
    var done: usize = 0;
    var dropped: table.Dropped = .{};
    try T.map(root, 4, 0x10_3000, &.{0x5000}, true, true, &done, &dropped);
    var pages: [8]u64 = undefined;
    try expectError(error.Busy, T.map(root, 4, 0x10_0000, pagesFrom(&pages, 0x9000, P), true, true, &done, &dropped));
    try expectEqual(@as(usize, 3), done);
    // Tables run out: what was mapped before is said too.
    var many: [600]u64 = undefined;
    for (&Mem.used) |*u| u.* = true;
    try expectError(error.OutOfMemory, T.map(root, 4, 0x1F_F000, pagesFrom(&many, 0x10_0000, P), true, true, &done, &dropped));
    try expectEqual(@as(usize, 1), done);
}

test "a 2 MiB leaf in the place of an empty table of pages" {
    const T = table.Table(amd.V1Format, Mem);
    Mem.reset();
    defer Mem.reset();
    const root = Mem.allocTable().?;
    var done: usize = 0;
    var dropped: table.Dropped = .{};
    try T.map(root, 3, 0x60_0000, &.{0x5000}, true, true, &done, &dropped);
    var run: [512]u64 = undefined;
    // In use: not replaced; the run is refused at its first page.
    try expectError(error.Busy, T.map(root, 3, 0x60_0000, pagesFrom(&run, 0x20_0000, P), true, true, &done, &dropped));
    try expectEqual(@as(usize, 0), dropped.n);
    // Unmapped, the table is empty: the leaf takes its place, and the
    // table is the caller's to free once the range is forgotten.
    const table_addr = raw(amd.V1Format, root, 3, 0x60_0000, 1) & amd.ADDR;
    T.hide(root, 3, 0x60_0000, 0x60_1000);
    T.clear(root, 3, 0x60_0000, 0x60_1000);
    try T.map(root, 3, 0x60_0000, pagesFrom(&run, 0x20_0000, P), true, true, &done, &dropped);
    try expectEqual(@as(usize, 1), dropped.n);
    try expectEqual(table_addr, dropped.tables[0]);
    try expectEqual(@as(u3, 1), lookup(amd.V1Format, root, 3, 0x60_0000).?.level);
    Mem.freeTable(dropped.tables[0]);
    T.free(root, 2);
    try expectEqual(Mem.made, Mem.freed);
}
