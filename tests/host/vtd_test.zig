//! Host tests for the hardware-independent half of the VT-d driver
//! (`src/drivers/vtd_core.zig`): the DMAR table as QEMU's `intel-iommu`
//! makes it and tables that lie about their lengths, the capability
//! registers, the entries' encodings, the global command's one-shot bits
//! and a fault record.

const std = @import("std");
const v = @import("vtd_core");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A DMAR table of one unit at `base` covering every device, with an I/O
/// APIC in its scope (QEMU's with `intremap=on`), and a second unit
/// naming the endpoint 00:04.0 alone.
fn qemuTable(buf: []u8) []u8 {
    @memset(buf, 0);
    @memcpy(buf[0..4], "DMAR");
    buf[36] = 38; // 39-bit host addresses
    buf[37] = 1; // interrupt remapping
    var at: usize = 48;
    // The unit covering all: 16 bytes and an I/O APIC scope of 8.
    std.mem.writeInt(u16, buf[at..][0..2], 0, .little);
    std.mem.writeInt(u16, buf[at + 2 ..][0..2], 24, .little);
    buf[at + 4] = 1;
    std.mem.writeInt(u64, buf[at + 8 ..][0..8], 0xFED9_0000, .little);
    buf[at + 16] = 3;
    buf[at + 17] = 8;
    buf[at + 20] = 0; // enumeration id
    buf[at + 21] = 0xFF; // start bus
    buf[at + 22] = 0;
    buf[at + 23] = 0;
    at += 24;
    // The unit naming 00:04.0.
    std.mem.writeInt(u16, buf[at..][0..2], 0, .little);
    std.mem.writeInt(u16, buf[at + 2 ..][0..2], 24, .little);
    std.mem.writeInt(u64, buf[at + 8 ..][0..8], 0xFED9_1000, .little);
    buf[at + 16] = 1;
    buf[at + 17] = 8;
    buf[at + 21] = 0;
    buf[at + 22] = 4;
    buf[at + 23] = 0;
    at += 24;
    // A structure of another kind (an RMRR), skipped.
    std.mem.writeInt(u16, buf[at..][0..2], 1, .little);
    std.mem.writeInt(u16, buf[at + 2 ..][0..2], 24, .little);
    at += 24;
    std.mem.writeInt(u32, buf[4..8], @intCast(at), .little);
    return buf[0..at];
}

test "the DMAR table: its units, their scopes, which unit covers a device" {
    var buf: [256]u8 = undefined;
    const t = qemuTable(&buf);
    var units: [4]v.Unit = undefined;
    const d = v.parseDmar(t, &units).?;
    try expectEqual(@as(usize, 2), d.count);
    try expectEqual(@as(u8, 39), d.width);
    try expectEqual(@as(u8, 1), d.flags);
    try expectEqual(@as(u64, 0xFED9_0000), units[0].base);
    try expect(units[0].include_all);
    try expectEqual(@as(usize, 1), units[0].n_scopes);
    try expectEqual(@as(u8, 3), units[0].scopes[0].kind);
    try expect(!units[1].include_all);
    try expect(units[1].names(0, 4, 0));
    try expectEqual(@as(?usize, 1), v.unitFor(units[0..d.count], 0, 4, 0));
    try expectEqual(@as(?usize, 0), v.unitFor(units[0..d.count], 0, 3, 0));
    try expectEqual(@as(?usize, 0), v.unitFor(units[0..d.count], 2, 0, 0));
    // Only as many units as there is room for.
    try expectEqual(@as(usize, 1), v.parseDmar(t, units[0..1]).?.count);
    // No unit covering the rest: none for a device it does not name.
    try expectEqual(@as(?usize, null), v.unitFor(units[1..2], 0, 3, 0));
}

test "the DMAR table: what does not fit is left out" {
    var buf: [256]u8 = undefined;
    var units: [4]v.Unit = undefined;
    // Not a DMAR table, or too short.
    var other: [64]u8 = @splat(0);
    @memcpy(other[0..4], "APIC");
    try expect(v.parseDmar(&other, &units) == null);
    try expect(v.parseDmar(buf[0..20], &units) == null);
    // A length past what was given.
    var t = qemuTable(&buf);
    std.mem.writeInt(u32, t[4..8], 1000, .little);
    try expect(v.parseDmar(t, &units) == null);
    // A structure that says it is longer than the table: the walk stops.
    t = qemuTable(&buf);
    std.mem.writeInt(u16, t[48 + 24 + 2 ..][0..2], 500, .little);
    try expectEqual(@as(usize, 1), v.parseDmar(t, &units).?.count);
    // A structure of length 0 would never move on: the walk stops.
    t = qemuTable(&buf);
    std.mem.writeInt(u16, t[48 + 2 ..][0..2], 0, .little);
    try expectEqual(@as(usize, 0), v.parseDmar(t, &units).?.count);
    // A scope longer than its unit: the scope is left out, the unit kept.
    t = qemuTable(&buf);
    t[48 + 17] = 40;
    const d = v.parseDmar(t, &units).?;
    try expectEqual(@as(usize, 2), d.count);
    try expectEqual(@as(usize, 0), units[0].n_scopes);
}

test "the capability registers as QEMU's intel-iommu has them" {
    // QEMU 11.1 with 48-bit addresses: ND 2, SAGAW 39 and 48 bits, FRO
    // 0x22 (at 0x220), NFR 1, caching mode off.
    const cap: u64 = 2 | (0b0110 << 8) | (47 << 16) | (@as(u64, 0x22) << 24) | (@as(u64, 0) << 40);
    const c = v.Cap.of(cap);
    try expectEqual(@as(u32, 256), c.domains);
    try expectEqual(@as(?u3, 4), v.levelsFor(c.sagaw));
    try expectEqual(@as(usize, 0x220), c.fault_offset);
    try expectEqual(@as(u32, 1), c.fault_count);
    try expect(!c.caching_mode);
    try expectEqual(@as(?u3, 3), v.levelsFor(0b0010));
    try expectEqual(@as(?u3, null), v.levelsFor(0b1000));
    // IRO 0x20 (IOTLB at 0x200), pass-through, interrupt remapping, not
    // coherent.
    const e = v.Ecap.of((@as(u64, 0x20) << 8) | (1 << 6) | (1 << 3));
    try expectEqual(@as(usize, 0x200), e.iotlb_offset);
    try expect(e.pass_through and e.interrupt_remapping and !e.coherent);
}

test "entries: root, context, page tables" {
    try expectEqual([2]u64{ 0x1234_5001, 0 }, v.rootEntry(0x1234_5000));
    const t = v.contextTranslated(0xABC_D000, 4, 7);
    try expectEqual(@as(u64, 0xABC_D001), t[0]); // present, translated (TT 00)
    try expectEqual(@as(u64, 2 | (7 << 8)), t[1]); // 48 bits, domain 7
    const p = v.contextPassThrough(3, 1);
    try expectEqual(@as(u64, 0b1001), p[0]); // present, TT 10
    try expectEqual(@as(u64, 1 | (1 << 8)), p[1]);
    try expectEqual(@as(u64, 0x5000 | 3), v.slTable(0x5000));
    try expectEqual(@as(u64, 0x6000 | 1), v.slPage(0x6000, false));
    try expectEqual(@as(u64, 0x6000 | 3), v.slPage(0x6FFF, true));
    try expectEqual(@as(usize, 1), v.slIndex(0x1000, 0));
    try expectEqual(@as(usize, 1), v.slIndex(0x20_0000, 1));
    try expectEqual(@as(usize, 511), v.slIndex(0xFFFF_FFFF_F000, 3));
    try expectEqual(@as(u64, 1 << 39), v.slLimit(3));
    try expectEqual(@as(u16, 0x0021), v.sourceId(0, 4, 1));
}

test "the global command keeps what is on and never repeats a one-shot command" {
    // Translation on, the root table set (its status bit is RTPS): the
    // command to set interrupt remapping keeps translation on and does
    // not set the root table again.
    const gsts: u32 = v.GCMD_TE | (1 << 30);
    try expectEqual(v.GCMD_TE | v.GCMD_IRE, v.gcmdWith(gsts, v.GCMD_IRE));
    try expectEqual(v.GCMD_SRTP, v.gcmdWith(1 << 30, v.GCMD_SRTP));
}

test "a fault record" {
    try expect(v.faultOf(0x1000, 0) == null);
    const f = v.faultOf(0x0F00_0123, (1 << 63) | (@as(u64, 5) << 32) | 0x0020).?;
    try expectEqual(@as(u16, 0x20), f.source);
    try expectEqual(@as(u64, 0x0F00_0000), f.address);
    try expectEqual(@as(u8, 5), f.reason);
    try expect(f.write);
    try expect(!v.faultOf(0, (1 << 63) | (1 << 62)).?.write);
}
