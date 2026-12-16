//! Host tests for the hardware-independent half of the AMD-Vi driver
//! (`src/drivers/amdvi_core.zig`): the IVRS table as QEMU's `amd-iommu`
//! makes it, one of a real machine's shape (ranges, an alias range
//! behind a PCIe-to-PCI bridge, special devices, an ACPI device) and
//! tables that lie about their lengths, the device table's and the page
//! tables' entries, the commands, and the event log's entries.

const std = @import("std");
const a = @import("amdvi_core");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// An IVHD block of `kind` (0x10: 24 bytes before its entries, else
/// 40) for the IOMMU at `base`, its function 00:02.0, with `entries`.
fn block(buf: []u8, kind: u8, base: u64, entries: []const u8) usize {
    const header: usize = if (kind == 0x10) 24 else 40;
    @memset(buf[0..header], 0);
    buf[0] = kind;
    buf[1] = 0x11; // HtTunEn, IotlbSup
    std.mem.writeInt(u16, buf[2..4], @intCast(header + entries.len), .little);
    std.mem.writeInt(u16, buf[4..6], a.deviceId(0, 2, 0), .little);
    std.mem.writeInt(u16, buf[6..8], 0x40, .little);
    std.mem.writeInt(u64, buf[8..16], base, .little);
    @memcpy(buf[header..][0..entries.len], entries);
    return header + entries.len;
}

fn table(buf: []u8, blocks: []const u8) []u8 {
    @memset(buf[0..48], 0);
    @memcpy(buf[0..4], "IVRS");
    std.mem.writeInt(u32, buf[36..40], 1 | (40 << 8), .little); // EFRSup, 40-bit addresses
    @memcpy(buf[48..][0..blocks.len], blocks);
    std.mem.writeInt(u32, buf[4..8], @intCast(48 + blocks.len), .little);
    return buf[0 .. 48 + blocks.len];
}

fn entry4(kind: u8, id: u16) [4]u8 {
    var e: [4]u8 = undefined;
    e[0] = kind;
    std.mem.writeInt(u16, e[1..3], id, .little);
    e[3] = 0;
    return e;
}

fn entry8(kind: u8, id: u16, other: u16) [8]u8 {
    var e: [8]u8 = @splat(0);
    e[0] = kind;
    std.mem.writeInt(u16, e[1..3], id, .little);
    std.mem.writeInt(u16, e[5..7], other, .little);
    return e;
}

/// QEMU 11.1's table for a q35 with `amd-iommu,intremap=on` and an
/// `edu` at 00:03.0: a "select" entry for every function on bus 0
/// (the IOMMU's own among them), the I/O APIC as a special device
/// (00:14.0), and the same entries in an IVHD of type 0x10 and one of
/// type 0x11.
fn qemuTable(buf: []u8) []u8 {
    var entries: [64]u8 = undefined;
    var n: usize = 0;
    for ([_]u16{ a.deviceId(0, 0, 0), a.deviceId(0, 1, 0), a.deviceId(0, 2, 0), a.deviceId(0, 3, 0), a.deviceId(0, 31, 0), a.deviceId(0, 31, 2), a.deviceId(0, 31, 3) }) |id| {
        @memcpy(entries[n..][0..4], &entry4(2, id));
        n += 4;
    }
    var special = entry8(0x48, 0, a.deviceId(0, 0x14, 0));
    special[7] = 1; // an I/O APIC
    @memcpy(entries[n..][0..8], &special);
    n += 8;
    var blocks: [256]u8 = undefined;
    var at = block(&blocks, 0x10, 0xFED8_0000, entries[0..n]);
    at += block(blocks[at..], 0x11, 0xFED8_0000, entries[0..n]);
    return table(buf, blocks[0..at]);
}

test "the IVRS table as QEMU makes it: one IOMMU, of the later type, every device on bus 0" {
    var buf: [512]u8 = undefined;
    const t = qemuTable(&buf);
    var units: [4]a.Unit = undefined;
    const r = a.parseIvrs(t, &units).?;
    try expectEqual(@as(usize, 1), r.count);
    try expectEqual(@as(u8, 0x11), r.kind);
    try expectEqual(@as(u32, 40), (r.info >> 8) & 0x7F);
    const u = &units[0];
    try expectEqual(@as(u64, 0xFED8_0000), u.base);
    try expectEqual(a.deviceId(0, 2, 0), u.device);
    try expectEqual(@as(u16, 0x40), u.cap_offset);
    try expectEqual(@as(usize, 7), u.n_ranges);
    try expect(!u.overflow);
    try expectEqual(a.deviceId(0, 31, 3), u.last_id);
    // The edu device, under its own id.
    const edu = a.unitFor(units[0..1], a.deviceId(0, 3, 0)).?;
    try expectEqual(@as(usize, 0), edu.unit);
    try expectEqual(a.deviceId(0, 3, 0), edu.requester);
    // The IOMMU's own function is not a device it covers.
    try expect(a.unitFor(units[0..1], a.deviceId(0, 2, 0)) == null);
    // Nor one no entry names.
    try expect(a.unitFor(units[0..1], a.deviceId(0, 4, 0)) == null);
    try expect(a.unitFor(units[0..1], a.deviceId(1, 0, 0)) == null);
}

test "the IVRS table of a real machine's shape: ranges, an alias range, a special device, an ACPI device" {
    var entries: [128]u8 = undefined;
    var n: usize = 0;
    // 00:00.0 alone, then buses 1 to 3 as a range.
    @memcpy(entries[n..][0..4], &entry4(2, a.deviceId(0, 0, 0)));
    n += 4;
    @memcpy(entries[n..][0..4], &entry4(3, a.deviceId(1, 0, 0)));
    n += 4;
    @memcpy(entries[n..][0..4], &entry4(4, a.deviceId(3, 31, 7)));
    n += 4;
    // A pad entry, skipped.
    @memcpy(entries[n..][0..4], &entry4(0, 0));
    n += 4;
    // Bus 5 behind a PCIe-to-PCI bridge at 00:08.0: its devices reach
    // the IOMMU as the bridge.
    @memcpy(entries[n..][0..8], &entry8(0x43, a.deviceId(5, 0, 0), a.deviceId(0, 8, 0)));
    n += 8;
    @memcpy(entries[n..][0..4], &entry4(4, a.deviceId(5, 31, 7)));
    n += 4;
    // One device under an alias of its own.
    @memcpy(entries[n..][0..8], &entry8(0x42, a.deviceId(6, 0, 0), a.deviceId(6, 0, 1)));
    n += 8;
    // An extended select (8 bytes).
    @memcpy(entries[n..][0..8], &entry8(0x46, a.deviceId(7, 0, 0), 0));
    n += 8;
    // An HPET as a special device, on a bus no other entry names.
    @memcpy(entries[n..][0..8], &entry8(0x48, 0, a.deviceId(0x20, 0, 0)));
    n += 8;
    // An ACPI device: 22 bytes and a UID of 3.
    var hid: [25]u8 = @splat(0);
    hid[0] = 0xF0;
    hid[21] = 3;
    @memcpy(entries[n..][0..25], &hid);
    n += 25;
    // And one more after it, read.
    @memcpy(entries[n..][0..4], &entry4(2, a.deviceId(9, 0, 0)));
    n += 4;
    var blocks: [256]u8 = undefined;
    var at = block(&blocks, 0x10, 0xFD20_0000, entries[0..n]);
    at += block(blocks[at..], 0x40, 0xFD20_0000, entries[0..n]);
    var buf: [512]u8 = undefined;
    const t = table(&buf, blocks[0..at]);
    var units: [4]a.Unit = undefined;
    const r = a.parseIvrs(t, &units).?;
    try expectEqual(@as(u8, 0x40), r.kind);
    try expectEqual(@as(usize, 1), r.count);
    const u = &units[0];
    try expect(!u.overflow);
    try expectEqual(@as(?u16, a.deviceId(0, 0, 0)), u.requester(a.deviceId(0, 0, 0)));
    try expectEqual(@as(?u16, a.deviceId(2, 4, 1)), u.requester(a.deviceId(2, 4, 1)));
    try expectEqual(@as(?u16, null), u.requester(a.deviceId(4, 0, 0)));
    try expectEqual(@as(?u16, a.deviceId(0, 8, 0)), u.requester(a.deviceId(5, 3, 0)));
    try expectEqual(@as(?u16, a.deviceId(6, 0, 1)), u.requester(a.deviceId(6, 0, 0)));
    try expectEqual(@as(?u16, a.deviceId(7, 0, 0)), u.requester(a.deviceId(7, 0, 0)));
    try expectEqual(@as(?u16, a.deviceId(9, 0, 0)), u.requester(a.deviceId(9, 0, 0)));
    try expectEqual(a.deviceId(0x20, 0, 0), u.last_id);
}

test "the IVRS table: what does not fit is left out" {
    var buf: [512]u8 = undefined;
    var units: [4]a.Unit = undefined;
    // Not an IVRS table, or too short.
    var other: [64]u8 = @splat(0);
    @memcpy(other[0..4], "DMAR");
    try expect(a.parseIvrs(&other, &units) == null);
    try expect(a.parseIvrs(buf[0..20], &units) == null);
    // A length past what was given.
    var t = qemuTable(&buf);
    std.mem.writeInt(u32, t[4..8], 1000, .little);
    try expect(a.parseIvrs(t, &units) == null);
    // A block of length 0 would never move on: the walk stops.
    t = qemuTable(&buf);
    std.mem.writeInt(u16, t[48 + 2 ..][0..2], 0, .little);
    try expectEqual(@as(usize, 0), a.parseIvrs(t, &units).?.count);
    // A block that says it is longer than the table: the walk stops
    // before it (the first is of type 0x10, the second is lost).
    t = qemuTable(&buf);
    const first = std.mem.readInt(u16, t[48 + 2 ..][0..2], .little);
    std.mem.writeInt(u16, t[48 + first + 2 ..][0..2], 500, .little);
    const r = a.parseIvrs(t, &units).?;
    try expectEqual(@as(u8, 0x10), r.kind);
    try expectEqual(@as(usize, 1), r.count);
    // Only as many units as there is room for.
    t = qemuTable(&buf);
    try expectEqual(@as(usize, 0), a.parseIvrs(t, units[0..0]).?.count);
    // An entry of a type whose length is not known: the rest cannot be
    // read, so no device of that IOMMU can be handed out.
    var entries: [12]u8 = undefined;
    @memcpy(entries[0..4], &entry4(2, a.deviceId(0, 3, 0)));
    @memcpy(entries[4..8], &entry4(0x90, 0));
    @memcpy(entries[8..12], &entry4(2, a.deviceId(0, 4, 0)));
    var blocks: [64]u8 = undefined;
    const len = block(&blocks, 0x11, 0xFED8_0000, &entries);
    t = table(&buf, blocks[0..len]);
    _ = a.parseIvrs(t, &units).?;
    try expect(units[0].overflow);
    try expectEqual(@as(usize, 1), units[0].n_ranges);
    // More ranges than are kept: the same.
    var many: [4 * (a.MAX_RANGES + 1)]u8 = undefined;
    for (0..a.MAX_RANGES + 1) |i| @memcpy(many[i * 4 ..][0..4], &entry4(2, @intCast(i)));
    var big: [400]u8 = undefined;
    const blen = block(&big, 0x11, 0xFED8_0000, &many);
    var tbuf: [512]u8 = undefined;
    t = table(&tbuf, big[0..blen]);
    _ = a.parseIvrs(t, &units).?;
    try expect(units[0].overflow);
    // A range whose end comes before its start is left out.
    var backwards: [8]u8 = undefined;
    @memcpy(backwards[0..4], &entry4(3, a.deviceId(2, 0, 0)));
    @memcpy(backwards[4..8], &entry4(4, a.deviceId(1, 0, 0)));
    const bl = block(&blocks, 0x11, 0xFED8_0000, &backwards);
    t = table(&buf, blocks[0..bl]);
    _ = a.parseIvrs(t, &units).?;
    try expectEqual(@as(usize, 0), units[0].n_ranges);
}

test "the device table: its size, its entries" {
    try expectEqual(@as(usize, 2), a.devtabPages(0));
    try expectEqual(@as(usize, 512), a.devtabPages(255)); // 2 MiB, every id
    try expectEqual(@as(u64, 0x20_0000 | 1), a.devtabBase(0x20_0000, 2));
    try expectEqual(@as(u64, 0x20_0000 | 511), a.devtabBase(0x20_0000, 512));
    try expectEqual(@as(u16, 0x0019), a.deviceId(0, 3, 1));
    try expectEqual(@as(u16, 0x0500), a.deviceId(5, 0, 0));
    // Pass-through: valid, translation info valid, mode 0, read and
    // write, interrupts not remapped (IV clear).
    const p = a.dtePassThrough(0);
    try expectEqual(@as(u64, (1 << 62) | (1 << 61) | 3), p[0]);
    try expectEqual(@as(u3, 0), a.dteMode(p));
    try expectEqual(@as(u64, 0), p[2] & 1);
    // Translated: the table, mode 3, domain 7 in the second word. None
    // of QEMU's reserved bits (6:2 and 63 of the first word).
    const t = a.dteTranslated(0xABC_D000, 3, 7);
    try expectEqual(@as(u64, 0xABC_D000 | (3 << 9) | 3 | (1 << 61) | (1 << 62)), t[0]);
    try expectEqual(@as(u64, 7), t[1]);
    try expectEqual(@as(u3, 3), a.dteMode(t));
    try expectEqual(@as(u64, 0), t[0] & ((0x1F << 2) | (1 << 63)));
}

test "the page tables (v1): directories, pages, indexes" {
    // A directory in a table of level 2 points to one of level 1 (its
    // next level 2, counted from 1).
    try expectEqual(@as(u64, 0x5000 | (2 << 9) | 1 | (1 << 61) | (1 << 62)), a.pde(0x5000, 2));
    try expectEqual(@as(u64, 0x5000 | (1 << 9) | 1 | (1 << 61) | (1 << 62)), a.pde(0x5FFF, 1));
    // A page: next level 0, coherent, read; write if asked.
    try expectEqual(@as(u64, 0x6000 | 1 | (1 << 60) | (1 << 61)), a.pte(0x6000, false));
    try expectEqual(@as(u64, 0x6000 | 1 | (1 << 60) | (1 << 61) | (1 << 62)), a.pte(0x6FFF, true));
    try expectEqual(@as(usize, 1), a.index(0x1000, 0));
    try expectEqual(@as(usize, 1), a.index(0x20_0000, 1));
    try expectEqual(@as(usize, 511), a.index(0x7F_FFFF_F000, 2));
    try expectEqual(@as(u64, 1 << 39), a.limit(a.LEVELS));
}

test "commands: completion wait, a device table entry, a domain's pages" {
    const w = a.completionWait(0x1234_5678, 42);
    try expectEqual(@as(u64, 0x1234_5678 | 1 | (1 << 60)), w[0]); // store, opcode 1
    try expectEqual(@as(u64, 42), w[1]);
    // The address 8-byte aligned, nothing in bits 59:52.
    try expectEqual(@as(u64, 0x1000 | 1 | (1 << 60)), a.completionWait(0x1007, 0)[0]);
    const d = a.invalidateDevtabEntry(0x0018);
    try expectEqual(@as(u64, 0x18 | (2 << 60)), d[0]);
    try expectEqual(@as(u64, 0), d[1]);
    // Every page of domain 5: S and PDE, the address that says all.
    const all = a.invalidatePages(5, null);
    try expectEqual(@as(u64, (5 << 32) | (3 << 60)), all[0]);
    try expectEqual(@as(u64, 0x7FFF_FFFF_FFFF_F000 | 3), all[1]);
    // One page: PDE alone, the page's address.
    const one = a.invalidatePages(5, 0x10_0123);
    try expectEqual(@as(u64, 0x10_0000 | 2), one[1]);
    // Nothing in the bits QEMU's checks want clear (19:0 is the PASID,
    // 0 here; 31:20 and 59:48 of the first word; 11:3 of the second).
    try expectEqual(@as(u64, 0), all[0] & ((0xFFF << 20) | (0xFFF << 48)));
    try expectEqual(@as(u64, 0), all[1] & (0x1FF << 3));
}

test "the event log: a page fault as the specification has it, its access, other events" {
    try expect(a.eventOf(0, 0) == null);
    // A write by 00:03.0 to 0x10_2000 stopped, as the specification has
    // it: code 2, RW.
    const lo: u64 = 0x0018 | (@as(u64, 9) << 32) | (@as(u64, (2 << 12) | (1 << 5)) << 48);
    const e = a.eventOf(lo, 0x10_2000).?;
    try expectEqual(@as(u4, a.EV_IO_PAGE_FAULT), e.code);
    try expectEqual(@as(u16, 0x18), e.device);
    try expectEqual(@as(u16, 9), e.domain);
    try expectEqual(@as(u64, 0x10_2000), e.address);
    try expect(e.isFault() and e.isWrite());
    try expectEqual(@as(u16, (2 << 12) | (1 << 5)), e.info());
    // A read: RW clear.
    try expect(!a.eventOf(0x18 | (@as(u64, 2 << 12) << 48), 0x0F00_0000).?.isWrite());
    // Only RW says a write: GN and NX (bits 0 and 1) and I (bit 3) do
    // not.
    try expect(!a.eventOf(0x18 | (@as(u64, (2 << 12) | (1 << 3) | 3) << 48), 0x10_2000).?.isWrite());
    try expect(a.eventOf(0x18 | (@as(u64, (2 << 12) | (1 << 5) | (1 << 3)) << 48), 0x10_2000).?.isWrite());
    // A command error names no device's request.
    try expect(!a.eventOf(@as(u64, 5 << 12) << 48, 0x1000).?.isFault());
    try expect(a.eventOf(0x18 | (@as(u64, 1 << 12) << 48), 0).?.isFault());
}

test "the rings' base registers" {
    try expectEqual(@as(u64, 0x3000 | (8 << 56)), a.ringBase(0x3000));
    try expectEqual(@as(u64, 4096), a.RING_BYTES);
}

/// Linux's `build_inv_address` (drivers/iommu/amd/iommu.c), for the
/// pages from `address` of `size` bytes: what INVALIDATE_IOMMU_PAGES'
/// second word says of them (the size bit in bit 0).
fn linuxInvAddress(address: u64, size: u64) u64 {
    const end = address + size - 1;
    if ((address >> 12) == (end >> 12)) return address & ~@as(u64, 0xFFF);
    const msb_diff: u6 = @intCast(63 - @clz(end ^ address));
    if (msb_diff > 51) return a.ALL_PAGES | 1;
    return ((address | ((@as(u64, 1) << msb_diff) - 1)) & ~@as(u64, 0xFFF)) | 1;
}

test "INVALIDATE_IOMMU_PAGES of a range: its size in the address" {
    // Two pages: the size bit, bit 12 clear (8 KiB).
    const two = a.invalidateRange(5, 0x10_0000, 1);
    try expectEqual(@as(u64, (5 << 32) | (3 << 60)), two[0]);
    try expectEqual(@as(u64, 0x10_0000 | 3), two[1]);
    // Sixteen: bits 14:12 set, 15 clear (64 KiB).
    try expectEqual(@as(u64, 0x800_7000 | 3), a.invalidateRange(5, 0x800_0000, 4)[1]);
    // 512: bits 20:12 set (2 MiB).
    try expectEqual(@as(u64, 0x2F_F000 | 3), a.invalidateRange(5, 0x20_0000, 9)[1]);
    // One page: no size bit; past 2^40 pages: all of them.
    try expectEqual(a.invalidatePages(5, 0x10_0000), a.invalidateRange(5, 0x10_0000, 0));
    try expectEqual(a.invalidatePages(5, null), a.invalidateRange(5, 0, 40));
    // As Linux builds it, for every aligned block (plus the PDE bit).
    var order: u6 = 0;
    while (order < 27) : (order += 1) {
        const size = @as(u64, 4096) << order;
        const base = size * 3;
        try expectEqual(linuxInvAddress(base, size) | 2, a.invalidateRange(9, base, order)[1]);
    }
}

test "the v1 format: present, leaves, hidden" {
    const F = a.V1Format;
    const page = F.page(0x6000, true, 0);
    try expectEqual(a.pte(0x6000, true), page);
    // A 2 MiB leaf is a page entry (next level 0) one table up.
    const big = F.page(0x20_0000, false, 1);
    try expect(F.leaf(big, 1) and !F.leaf(F.table(0x5000, 1), 1));
    const h = F.hidden(big);
    try expect(!F.present(h) and F.addr(h) == 0x20_0000 and F.leaf(h, 1));
    try expect(F.present(F.table(0x5000, 2)) and F.addr(F.table(0x5000, 2)) == 0x5000);
}
