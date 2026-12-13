//! Host tests of memory types (`src/arch/x86_64/pat_core.zig`): the PAT
//! the kernel gives every CPU, how page-table entries choose its entries,
//! and what the MTRRs make of a type.

const std = @import("std");
const core = @import("pat_core");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "the PAT is Linux's, with power-on meanings where the kernel relies on them" {
    try expectEqual(@as(u64, 0x0407_0506_0007_0106), core.MSR_VALUE); // Linux's
    try expectEqual(@as(u64, 0x0007_0406_0007_0406), core.msrValue(core.power_on)); // the SDM's
    for ([_]u3{ 0, 2, 3 }) |i| try expectEqual(core.power_on[i], core.layout[i]);
    try expectEqual(core.Type.wc, core.layout[core.WC_INDEX]);
    try expectEqual(core.Type.wc, core.entryOf(core.MSR_VALUE, core.WC_INDEX));
    for (0..8) |i| try expectEqual(core.layout[i], core.entryOf(core.MSR_VALUE, @intCast(i)));
}

test "the PAT bit is bit 7 in a 4 KiB page's entry and bit 12 in a 2 MiB page's" {
    const PWT: u64 = 1 << 3;
    const PCD: u64 = 1 << 4;
    try expectEqual(@as(u64, 0), core.entryBits(0, false));
    try expectEqual(PWT, core.entryBits(1, false));
    try expectEqual(PWT, core.entryBits(1, true)); // write-combining: the same in both
    try expectEqual(PCD | PWT, core.entryBits(3, true));
    try expectEqual(@as(u64, 1 << 7) | PWT, core.entryBits(5, false));
    try expectEqual(@as(u64, 1 << 12) | PWT, core.entryBits(5, true));
    for (0..8) |i| {
        const index: u3 = @intCast(i);
        try expectEqual(index, core.indexOf(core.entryBits(index, false), false));
        try expectEqual(index, core.indexOf(core.entryBits(index, true), true));
    }
    // A 2 MiB page's bit 7 says what it is, not its type; a 4 KiB page's
    // bit 12 is part of its address.
    const huge_page: u64 = 0x4000_0000 | (1 << 7) | PWT | 0x3;
    try expectEqual(@as(u3, 1), core.indexOf(huge_page, true));
    const small_page: u64 = 0x1000 | PCD | 0x3;
    try expectEqual(@as(u3, 2), core.indexOf(small_page, false));
    try expectEqual(PWT | PCD | (1 << 7), core.cacheMask(false));
    try expectEqual(PWT | PCD | (1 << 12), core.cacheMask(true));
}

/// MTRRs as a firmware leaves them: a default type and variable ranges
/// given as (base, size, type).
fn mtrrs(def: core.Type, ranges: []const struct { u64, u64, core.Type }) core.Mtrrs {
    var m: core.Mtrrs = .{ .supported = true, .def_type = (1 << 11) | @as(u64, @backingInt(def)) };
    for (ranges, 0..) |r, i| {
        m.base[i] = r[0] | @as(u64, @backingInt(r[2]));
        m.mask[i] = (~(r[1] - 1) & 0x000F_FFFF_FFFF_F000) | (1 << 11);
    }
    m.count = ranges.len;
    return m;
}

test "the MTRRs' type of a page: default, one range, overlapping ranges" {
    // As QEMU's firmware: write-back, the PCI hole from 3 GiB uncached.
    const qemu = mtrrs(.wb, &.{.{ 0xC000_0000, 0x4000_0000, .uc }});
    try expectEqual(core.Type.wb, core.mtrrType(qemu, 0x10_0000).?);
    try expectEqual(core.Type.uc, core.mtrrType(qemu, 0xFD00_0000).?);
    try expectEqual(core.Type.uc, core.mtrrTypeOfRange(qemu, 0xFD00_0000, 0xFD3E_8000).?);
    try expectEqual(core.Type.wb, core.mtrrType(qemu, 0x1_0000_0000).?);
    // A firmware that made the framebuffer write-combining.
    const wc_fb = mtrrs(.uc, &.{ .{ 0, 0x8000_0000, .wb }, .{ 0xE000_0000, 0x100_0000, .wc } });
    try expectEqual(core.Type.wc, core.mtrrType(wc_fb, 0xE000_0000).?);
    try expectEqual(core.Type.uc, core.mtrrType(wc_fb, 0xE100_0000).?);
    // A range that only partly covers it.
    try expect(core.mtrrTypeOfRange(wc_fb, 0xE0F0_0000, 0xE110_0000) == null);
    // Overlaps: uncached wins; write-through over write-back; anything
    // else is undefined.
    const over = mtrrs(.wb, &.{ .{ 0x8000_0000, 0x1000_0000, .wb }, .{ 0x8000_0000, 0x100_0000, .uc }, .{ 0x9000_0000, 0x1000_0000, .wb }, .{ 0x9000_0000, 0x100_0000, .wt }, .{ 0xA000_0000, 0x100_0000, .wb }, .{ 0xA000_0000, 0x100_0000, .wc } });
    try expectEqual(core.Type.uc, core.mtrrType(over, 0x8000_0000).?);
    try expectEqual(core.Type.wb, core.mtrrType(over, 0x8100_0000).?);
    try expectEqual(core.Type.wt, core.mtrrType(over, 0x9000_0000).?);
    try expect(core.mtrrType(over, 0xA000_0000) == null);
    // A range that is not valid counts for nothing.
    var invalid = qemu;
    invalid.mask[0] &= ~@as(u64, 1 << 11);
    try expectEqual(core.Type.wb, core.mtrrType(invalid, 0xFD00_0000).?);
    // MTRRs turned off: everything uncached; none at all: the PAT decides.
    var off = qemu;
    off.def_type &= ~@as(u64, 1 << 11);
    try expectEqual(core.Type.uc, core.mtrrType(off, 0x10_0000).?);
    try expectEqual(core.Type.wb, core.mtrrType(.{}, 0xFD00_0000).?);
}

test "write-combining in the PAT is write-combining whatever the MTRRs say" {
    for ([_]core.Type{ .uc, .wc, .wt, .wp, .wb }) |m| {
        try expectEqual(core.Type.wc, core.effective(m, .wc).?);
        try expectEqual(core.Type.uc, core.effective(m, .uc).?);
        // Write-back takes the MTRR's type: what the framebuffer had before.
        try expectEqual(m, core.effective(m, .wb).?);
    }
    try expectEqual(core.Type.wc, core.effective(.wc, .uc_minus).?);
    try expectEqual(core.Type.uc, core.effective(.wb, .uc_minus).?);
    try expect(core.effective(.wb, .wt) == null);
}
