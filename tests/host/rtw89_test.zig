//! The RTL8922AE's driver (`src/drivers/rtw89_*.zig`) against a model of
//! the card (`rtw89_model.zig`): its power sequences in Linux's order, its
//! bring-up to a running firmware with every order rule kept, the
//! firmware file's parsing (on a file built here, and on the real one
//! when `firmware/` has it), and the efuse never written: no write the
//! driver can make programs it, on any path the bring-up takes.

const std = @import("std");
const rtw = @import("rtw89");
const regs = rtw.regs;
const fw = rtw.fw;
const efuse = rtw.efuse;
const mac = rtw.mac;
const pci = rtw.pci;
const Model = @import("rtw89_model.zig").Model;

const gpa = std.testing.allocator;
const Driver = rtw.Driver(Model);

// A firmware file built here, of the real one's shape: a multi-firmware
// header, a normal firmware with a dynamic header, a code section longer
// than a packet and a formatted signature section with its key pool, a
// log-format entry, and the elements the chip needs (the BB MCU's
// firmware among them).

const CODE_LEN = 3000;
/// The signature section and its keys: the key over the section's end,
/// so no longer than it, and its length (512) is also the high half of
/// the selection version (0x08000100) the two share bytes with.
const SIG_LEN = 1024;
const KEY_LEN = 512;
const PART_SIZE = 2020;

fn put32(b: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, b[off..][0..4], v, .little);
}
fn put16(b: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, b[off..][0..2], v, .little);
}

/// A header v1 firmware: `sections` of (type, len, checksum), each
/// section's bytes its index plus one; `pool` after a signature section.
fn buildImage(list: *std.ArrayList(u8), dyn: bool, sections: []const [3]u32, with_pool: bool) !void {
    const n: u32 = @intCast(sections.len);
    const base = 48 + 16 * n;
    const hdr_len: u32 = if (dyn) base + 16 else base;
    const start = list.items.len;
    try list.appendNTimes(gpa, 0, hdr_len);
    const h = list.items[start..];
    put32(h, 4, 0x03_50_23_00); // 0.35.80.3
    put32(h, 12, 1 << 24 | 7 << 16);
    put32(h, 20, hdr_len << 16 | 2026);
    put32(h, 24, n << 8);
    put32(h, 28, PART_SIZE | (if (dyn) @as(u32, 1) << 16 else 0));
    if (dyn) put32(h, base, 16);
    for (sections, 0..) |s, i| {
        const e = 48 + 16 * i;
        put32(list.items[start..], e, 0x2000_0000 + @as(u32, @intCast(i)) * 0x1000);
        put32(list.items[start..], e + 4, s[1] | s[0] << 24 | (if (s[2] != 0) @as(u32, 1) << 28 else 0));
        if (s[0] == 9) put32(list.items[start..], e + 8, 0xFF);
    }
    for (sections, 0..) |s, i| {
        const len = s[1] + (if (s[2] != 0) @as(u32, 8) else 0);
        const at = list.items.len;
        try list.appendNTimes(gpa, @intCast(i + 1), len);
        if (s[0] == 9) {
            // The selection version 0x08000100 at 58, whose high half is
            // the key length at 60.
            put16(list.items[at..], 58, 0x0100);
            put16(list.items[at..], 60, KEY_LEN << 2);
            if (with_pool) try appendPool(list);
        }
    }
}

/// A key pool: one device type, one customer, eight keys of which 0 and
/// 2 are there.
fn appendPool(list: *std.ArrayList(u8)) !void {
    const at = list.items.len;
    try list.appendNTimes(gpa, 0, 32);
    const p = list.items[at..];
    @memcpy(p[0..8], "MSSKPOOL");
    put32(p, 8, 32);
    put32(p, 12, 33); // the keys after the header and one byte of map
    p[16] = 0; // no default keys
    p[20] = 0; // bit map
    p[21] = 1; // device types
    put16(p, 22, 2); // keys
    put16(p, 24, 1); // customers
    put16(p, 26, 8); // keys per customer
    try list.append(gpa, 0b0000_0101);
    try list.appendNTimes(gpa, 0xA0, KEY_LEN);
    try list.appendNTimes(gpa, 0xB2, KEY_LEN);
}

pub fn buildFile() ![]u8 {
    var normal: std.ArrayList(u8) = .empty;
    defer normal.deinit(gpa);
    try buildImage(&normal, true, &.{ .{ 0, CODE_LEN, 1 }, .{ 9, SIG_LEN, 0 } }, true);
    var bbmcu: std.ArrayList(u8) = .empty;
    defer bbmcu.deinit(gpa);
    try buildImage(&bbmcu, false, &.{.{ 0, 100, 0 }}, false);

    var f: std.ArrayList(u8) = .empty;
    errdefer f.deinit(gpa);
    try f.appendNTimes(gpa, 0, 16 + 2 * 16);
    f.items[0] = 0xFF;
    f.items[1] = 2;
    const shift: u32 = 48;
    // Entry 0: the normal firmware for cut B; entry 1: the log's formats.
    f.items[16] = 1;
    f.items[17] = fw.TYPE_NORMAL;
    put32(f.items, 20, shift);
    put32(f.items, 24, @intCast(normal.items.len));
    try f.appendSlice(gpa, normal.items);
    f.items[32] = 0;
    f.items[33] = fw.TYPE_LOGFMT;
    put32(f.items, 36, @intCast(f.items.len));
    put32(f.items, 40, 16);
    try f.appendNTimes(gpa, 0xEE, 16);
    // The elements, 16-byte aligned, the BB MCU's firmware first.
    var id: u32 = 0;
    while (id < 32) : (id += 1) {
        if (fw.NEEDED_ELEMENTS & (@as(u32, 1) << @intCast(id)) == 0) continue;
        while (f.items.len % 16 != 0) try f.append(gpa, 0);
        // (The others one line each: as a register table a 1 us delay,
        // as a power table nothing.)
        const body: []const u8 = if (id == 0) bbmcu.items else &[_]u8{ 0xf9, 0, 0, 0, 0, 0, 0, 0 };
        const at = f.items.len;
        try f.appendNTimes(gpa, 0, fw.ELEMENT_HDR_SIZE);
        put32(f.items[at..], 0, id);
        put32(f.items[at..], 4, @intCast(body.len));
        f.items[at + 24] = 0; // for every cut
        try f.appendSlice(gpa, body);
    }
    try f.appendNTimes(gpa, 0, 16);
    return f.toOwnedSlice(gpa);
}

// The card and the driver's memory.

pub const Fixture = struct {
    model: *Model,
    rings: []u8,
    rx: []u8,
    h2c: []u8,
    map: []u8,
    txb: []u8,
    regions: [4]pci.Region,
    driver: Driver,

    pub fn init() !*Fixture {
        const fx = try gpa.create(Fixture);
        errdefer gpa.destroy(fx);
        fx.model = try Model.init(gpa);
        fx.rings = try gpa.alloc(u8, pci.RINGS_SIZE);
        fx.rx = try gpa.alloc(u8, pci.RX_BUFS_SIZE);
        fx.h2c = try gpa.alloc(u8, pci.H2C_SIZE);
        fx.map = try gpa.alloc(u8, regs.EFUSE_PHYSICAL_SIZE + efuse.BLOCK_RF.size);
        fx.txb = try gpa.alloc(u8, rtw.tx.SIZE);
        // Bus addresses above 4 GiB, so the descriptors' high bits count.
        fx.regions = .{
            .{ .iova = 0x1_0010_0000, .mem = fx.rings },
            .{ .iova = 0x1_0040_0000, .mem = fx.rx },
            .{ .iova = 0x1_0300_0000, .mem = fx.h2c },
            .{ .iova = 0x1_0400_0000, .mem = fx.txb },
        };
        fx.model.dma = &fx.regions;
        fx.driver = Driver.init(fx.model, .{ .rings = fx.regions[0], .rx_bufs = fx.regions[1], .h2c = fx.regions[2], .efuse_map = fx.map, .tx_bufs = fx.regions[3] });
        return fx;
    }

    pub fn deinit(fx: *Fixture) void {
        fx.model.deinit();
        gpa.free(fx.rings);
        gpa.free(fx.rx);
        gpa.free(fx.h2c);
        gpa.free(fx.map);
        gpa.free(fx.txb);
        gpa.destroy(fx);
    }
};

pub fn expectNoViolations(m: *Model) !void {
    for (m.violations.items) |v| std.debug.print("violation: {s}\n", .{v});
    try std.testing.expectEqual(@as(usize, 0), m.violations.items.len);
    try std.testing.expectEqual(@as(u32, 0), m.efuse_programs);
}

/// An efuse with an RF block (board type 3, crystal 0x2A, country "SE")
/// and a thermal calibration.
pub fn fillEfuse(m: *Model) void {
    // Entry: page 1, block 0x19 (logical 0xC8..0xCF), words 1 present
    // (0xCA, 0xCB).
    const hdr: u32 = 0xF << 20 | 1 << 17 | 0x19 << 4 | 0b1101;
    var p: usize = 4;
    m.efuse[p] = @truncate(hdr >> 16);
    m.efuse[p + 1] = @truncate(hdr >> 8);
    m.efuse[p + 2] = @truncate(hdr);
    m.efuse[p + 3] = 3; // rfe_type at 0xCA
    m.efuse[p + 4] = 0x11;
    p += 5;
    // Page 1, block 0 (logical 0..7), word 0: the country.
    const h2: u32 = 0xF << 20 | 1 << 17 | 0 << 4 | 0b1110;
    m.efuse[p] = @truncate(h2 >> 16);
    m.efuse[p + 1] = @truncate(h2 >> 8);
    m.efuse[p + 2] = @truncate(h2);
    m.efuse[p + 3] = 'S';
    m.efuse[p + 4] = 'E';
    p += 5;
    // Page 1, block 0x17 (logical 0xB8..0xBF), word 0: plan and crystal.
    const h3: u32 = 0xF << 20 | 1 << 17 | 0x17 << 4 | 0b1110;
    m.efuse[p] = @truncate(h3 >> 16);
    m.efuse[p + 1] = @truncate(h3 >> 8);
    m.efuse[p + 2] = @truncate(h3);
    m.efuse[p + 3] = 0x7F;
    m.efuse[p + 4] = 0x2A;
    // The chip version 1 in the efuse, thermal +5.
    m.efuse[regs.EFUSE_FV_OFFSET] = 0x1F;
    m.efuse[regs.EFUSE_THERMAL_K_OFFSET] = 5;
    m.efuse[regs.EFUSE_THERMAL_K_OFFSET + 1] = 0;
}

test "rtw89: the bring-up reaches a running firmware, every order rule kept" {
    const file = try buildFile();
    defer gpa.free(file);
    const fx = try Fixture.init();
    defer fx.deinit();
    fillEfuse(fx.model);
    try fx.driver.bringUp(file);
    try expectNoViolations(fx.model);
    const r = fx.driver.report;
    try std.testing.expectEqual(regs.CHIP_CBV, r.chip.cv);
    try std.testing.expectEqual(@as(?u8, 1), r.ecv);
    try std.testing.expectEqual(@as(?i16, 5), r.thermal_k);
    try std.testing.expect(!r.secure.secure_boot);
    try std.testing.expect(r.autoload);
    try std.testing.expectEqual(@as(u8, 3), r.rf.rfe_type);
    try std.testing.expectEqual(@as(u8, 0x2A), r.rf.xtal_k);
    try std.testing.expectEqualSlices(u8, "SE", &r.rf.country);
    try std.testing.expectEqualSlices(u8, &fx.model.mac_addr, &r.mac_addr);
    try std.testing.expectEqual(@as(u8, 35), r.fw_version.minor);
    try std.testing.expectEqual(@as(u8, 1), r.download_tries);
    try std.testing.expectEqual(regs.MAC_ON, fx.model.mac_state);

    // The card got both headers and every section's bytes, in order: the
    // code with its checksum, the first signature section (no secure
    // boot: no key over it), the BB MCU's code.
    try std.testing.expectEqual(@as(usize, 2), fx.model.headers.items.len);
    const d0 = fx.model.data[0].items;
    try std.testing.expectEqual(@as(usize, CODE_LEN + 8 + SIG_LEN), d0.len);
    try std.testing.expect(std.mem.allEqual(u8, d0[0 .. CODE_LEN + 8], 1));
    try std.testing.expect(std.mem.allEqual(u8, d0[CODE_LEN + 8 ..][0..58], 2));
    try std.testing.expect(std.mem.allEqual(u8, d0[CODE_LEN + 8 + 62 ..], 2));
    try std.testing.expectEqual(@as(usize, 100), fx.model.data[1].items.len);
    // The header as sent: no dynamic part, the part size in it.
    const h = fx.model.headers.items[0];
    try std.testing.expectEqual(@as(usize, 48 + 2 * 16), h.len);

    fx.driver.powerOff();
    try std.testing.expectEqual(regs.MAC_OFF, fx.model.mac_state);
    try expectNoViolations(fx.model);
}

test "rtw89: power on and off write Linux's sequence" {
    const fx = try Fixture.init();
    defer fx.deinit();
    var io = Driver.Io.init(fx.model);
    try mac.powerOnFunc(&io, regs.CHIP_CBV);
    // Linux's `rtw8922a_pwr_on_func`, write by write (XTAL SI: 0x270).
    const X = regs.WLAN_XTAL_SI_CTRL;
    const want = [_]u32{
        0x04, 0x04, 0x90,   0x04,   0x04,    0x04, 0x94, 0x04, 0x244, 0x16, 0x84, 0x88,
        0x74, 0x74, 0x70,   X,      X,       0x18, X,    0x18, X,     X,    X,    X,
        X,    X,    X,      X,      X,       X,    X,    X,    X,     0xCC, 0x00, 0x00,
        0x00, 0xCC, 0x8400, 0xE000, 0x10000, 0x84,
    };
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(gpa);
    for (fx.model.writes.items) |w| try got.append(gpa, w.off);
    try std.testing.expectEqualSlices(u32, &want, got.items);
    // And the analog parts as it leaves them.
    try std.testing.expectEqual(@as(u8, 0x6F), fx.model.xtal[regs.XtalSi.ANAPAR_WL]);
    try std.testing.expectEqual(@as(u8, 0xEB), fx.model.xtal[regs.XtalSi.WL_RFC_S0]);

    fx.model.writes.clearRetainingCapacity();
    try mac.powerOffFunc(&io);
    const want_off = [_]u32{
        X,    X,    X,    X,    X,    X,    X,     X, X, X, 0x84, 0x16, 0x04, 0x84, 0x18, X, 0x18, X,
        0x74, 0x74, 0x04, 0x90, 0x04, 0x04, 0x1F4,
    };
    got.clearRetainingCapacity();
    for (fx.model.writes.items) |w| try got.append(gpa, w.off);
    try std.testing.expectEqualSlices(u32, &want_off, got.items);
    try std.testing.expectEqual(@as(u8, 0), fx.model.xtal[regs.XtalSi.PLL]);
    try expectNoViolations(fx.model);
}

test "rtw89: a card left on or in power save is reset to off first" {
    for ([_]u32{ regs.MAC_OFF, regs.MAC_ON, regs.MAC_LPS }) |state| {
        const fx = try Fixture.init();
        defer fx.deinit();
        fx.model.mac_state = state;
        var io = Driver.Io.init(fx.model);
        try mac.resetPowerState(&io);
        try std.testing.expectEqual(regs.MAC_OFF, fx.model.mac_state);
        try std.testing.expectEqual(@as(u32, 0), io.r32(regs.SYS_PW_CTRL) & (regs.EN_WLON | regs.APFM_SWLPS));
    }
}

test "rtw89: a download the firmware refuses is tried again, at most five times" {
    const file = try buildFile();
    defer gpa.free(file);
    {
        const fx = try Fixture.init();
        defer fx.deinit();
        fx.model.fail_downloads = 2;
        try fx.driver.bringUp(file);
        try std.testing.expectEqual(@as(u8, 3), fx.driver.report.download_tries);
        try std.testing.expectEqual(@as(u32, 3), fx.model.boots);
        try expectNoViolations(fx.model);
    }
    {
        const fx = try Fixture.init();
        defer fx.deinit();
        fx.model.fail_downloads = 9;
        try std.testing.expectError(error.FirmwareRejected, fx.driver.bringUp(file));
        try std.testing.expectEqual(@as(u8, rtw.DOWNLOAD_TRIES), fx.driver.report.download_tries);
        // Left powered off.
        try std.testing.expectEqual(regs.MAC_OFF, fx.model.mac_state);
        try expectNoViolations(fx.model);
    }
}

test "rtw89: with secure boot the efuse's key is sent over the signature" {
    const file = try buildFile();
    defer gpa.free(file);
    const fx = try Fixture.init();
    defer fx.deinit();
    // Device type 0xC (index 0), customer 0, key 2; selection index 0.
    const sec = regs.EFUSE_SEC_START;
    fx.model.efuse[sec] = 0xFC;
    fx.model.efuse[sec + 1] = 0x4D;
    fx.model.efuse[sec + 2] = 0b0111_1110; // the pair of bits 0 and 7 clear: group 0
    fx.model.efuse[sec + 3] = 0xF0;
    const s = efuse.secure(fx.model.efuse[sec..][0..4].*);
    try std.testing.expect(s.secure_boot);
    try std.testing.expectEqual(@as(u8, 0), s.mss_dev_type);
    try std.testing.expectEqual(@as(u8, 0), s.mss_cust_idx);
    try std.testing.expectEqual(@as(u8, 2), s.mss_key_num);
    try fx.driver.bringUp(file);
    try expectNoViolations(fx.model);
    // Key 2 is the pool's second (keys 0 and 2 there): 0xB2s, over the
    // signature section's end.
    const d0 = fx.model.data[0].items;
    try std.testing.expect(std.mem.allEqual(u8, d0[d0.len - KEY_LEN ..], 0xB2));
}

test "rtw89: a key the pool does not hold leaves its signature section out" {
    const file = try buildFile();
    defer gpa.free(file);
    const sec: efuse.Secure = .{ .secure_boot = true, .sb_sel_mgn = 0x8000100, .mss_dev_type = 0, .mss_cust_idx = 0, .mss_key_num = 1 };
    const normal = try fw.find(file, fw.TYPE_NORMAL, regs.CHIP_CBV);
    const info = try fw.parse(normal, sec);
    try std.testing.expect(info.sections[1].ignore);
    var hdr: [256]u8 = undefined;
    const len = try fw.downloadHeader(normal, &info, &hdr);
    try std.testing.expectEqual(@as(usize, 48 + 16), len);
    try std.testing.expectEqual(@as(u32, 1), regs.get(regs.genmask(15, 8), std.mem.readInt(u32, hdr[24..28], .little)));
}

test "rtw89: the firmware file's entries, header and elements" {
    const file = try buildFile();
    defer gpa.free(file);
    try std.testing.expectError(error.NoFirmware, fw.find(file, fw.TYPE_NORMAL, 0));
    try std.testing.expectError(error.NoFirmware, fw.find(file, fw.TYPE_WOWLAN, 1));
    const normal = try fw.find(file, fw.TYPE_NORMAL, 2);
    const v = try fw.version(normal);
    try std.testing.expectEqual(@as(u8, 80), v.sub);
    const info = try fw.parse(normal, efuse.Secure{});
    try std.testing.expectEqual(@as(u8, 2), info.n_sections);
    try std.testing.expectEqual(@as(u32, PART_SIZE), info.part_size);
    try std.testing.expectEqual(@as(u32, 16), info.dynamic_hdr_len);
    try std.testing.expect(info.secure_section_exist);
    const s = try fw.summarize(file, 1);
    try std.testing.expectEqual(@as(u32, 0), s.missing());
    try std.testing.expect(s.bbmcu0 != null);
    // Cut off: the sections run past the end.
    try std.testing.expectError(error.Malformed, fw.parse(normal[0 .. normal.len - 1], efuse.Secure{}));
    // A section split into packets of the part size, the key only on a
    // section of one packet.
    var buf: [PART_SIZE]u8 = undefined;
    var parts: fw.Parts = .{ .section = &info.sections[0], .part_size = PART_SIZE };
    try std.testing.expectEqual(@as(usize, PART_SIZE), parts.next(&buf).?.len);
    try std.testing.expectEqual(@as(usize, CODE_LEN + 8 - PART_SIZE), parts.next(&buf).?.len);
    try std.testing.expect(parts.next(&buf) == null);
}

test "rtw89: the H2C header's fields" {
    const h = fw.h2cHeader(fw.H2C_CAT_MAC, fw.H2C_CL_MAC_FWDL, fw.H2C_FUNC_MAC_FWHDR_DL, 0x5A, 80, false, true);
    const w0 = std.mem.readInt(u32, h[0..4], .little);
    const w1 = std.mem.readInt(u32, h[4..8], .little);
    try std.testing.expectEqual(@as(u32, 1 | 3 << 2 | 0x5A << 24), w0);
    try std.testing.expectEqual(@as(u32, 88 | 1 << 15), w1);
}

test "rtw89: the efuse's logical map and its fields" {
    var phy: [64]u8 = @splat(0xFF);
    // Page 1, block 1 (logical 8..15), words 0 and 3.
    const hdr: u32 = 0xF << 20 | 1 << 17 | 1 << 4 | 0b0110;
    phy[4] = @truncate(hdr >> 16);
    phy[5] = @truncate(hdr >> 8);
    phy[6] = @truncate(hdr);
    @memcpy(phy[7..11], &[_]u8{ 0xA0, 0xA1, 0xA6, 0xA7 });
    // A page 2 entry the RF block ignores.
    const h2: u32 = 0xF << 20 | 2 << 17 | 1 << 4 | 0b1110;
    phy[11] = @truncate(h2 >> 16);
    phy[12] = @truncate(h2 >> 8);
    phy[13] = @truncate(h2);
    phy[14] = 0x55;
    phy[15] = 0x55;
    var out: [0x240]u8 = undefined;
    try efuse.logical(&phy, efuse.BLOCK_RF, &out);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xA0, 0xA1, 0xFF, 0xFF, 0xFF, 0xFF, 0xA6, 0xA7 }, out[8..16]);
    try std.testing.expect(std.mem.allEqual(u8, out[0..8], 0xFF));

    try std.testing.expectEqual(@as(?u8, null), efuse.chipVersion(.{ 0, 0, 0xF0, 0 }));
    try std.testing.expectEqual(@as(?u8, 2), efuse.chipVersion(.{ 0, 0, 0x2F, 0 }));
    try std.testing.expectEqual(@as(?i16, null), efuse.thermalK(.{ 0xFF, 0xFF, 0, 0 }));
    try std.testing.expectEqual(@as(?i16, -7), efuse.thermalK(.{ 7, 1, 0, 0 }));
    try std.testing.expect(!efuse.secure(.{ 0xFF, 0xFF, 0xFF, 0xFF }).secure_boot);
    // A selection whose form is not mirrored.
    try std.testing.expect(!efuse.secure(.{ 0xFC, 0x4D, 0b0000_0001, 0xF0 }).secure_boot);
}

// The efuse is never written.

const GUARDED = [_]u32{ regs.EFUSE_CTRL, regs.EFUSE_CTRL_1, regs.EFUSE_CTRL_2, regs.WLAN_XTAL_SI_CTRL };

test "rtw89: every write that would program the efuse is refused before the card" {
    // The controller: anything but an address is a program command.
    try std.testing.expect(rtw.io_mod.allowed(regs.EFUSE_CTRL, 0, 0x1234));
    try std.testing.expect(!rtw.io_mod.allowed(regs.EFUSE_CTRL, 0, regs.EF_RDY | 0x1234));
    try std.testing.expect(!rtw.io_mod.allowed(regs.EFUSE_CTRL, 0, regs.field(regs.EF_MODE_SEL_MASK, 1)));
    try std.testing.expect(!rtw.io_mod.allowed(regs.EFUSE_CTRL, 0, regs.bit(20)));
    // The data register: never.
    try std.testing.expect(!rtw.io_mod.allowed(regs.EFUSE_CTRL_1, 0, 0));
    // The timing register: only its burst and autoload bits change.
    try std.testing.expect(rtw.io_mod.allowed(regs.EFUSE_CTRL_2, 0x5, 0x5 | regs.EF_BURST | regs.R_SYM_AUTOLOAD_WITH_PMC_SEL));
    try std.testing.expect(!rtw.io_mod.allowed(regs.EFUSE_CTRL_2, 0, regs.bit(31)));
    // The analog die's efuse port: no command.
    for ([_]u8{ regs.XtalSi.EFUSE_LOW_ADDR, regs.XtalSi.EFUSE_CTRL, regs.XtalSi.EFUSE_READ_VAL }) |a| {
        try std.testing.expect(!rtw.io_mod.allowed(regs.WLAN_XTAL_SI_CTRL, 0, a | regs.XTAL_SI_CMD_POLL));
    }

    // Through `Io`: no width, no offset inside a guarded register, no
    // value reaches the card as a program command.
    const fx = try Fixture.init();
    defer fx.deinit();
    var io = Driver.Io.init(fx.model);
    var prng = std.Random.DefaultPrng.init(0x8922);
    const rnd = prng.random();
    var n: u32 = 0;
    while (n < 20_000) : (n += 1) {
        const g = GUARDED[rnd.uintLessThan(usize, GUARDED.len)];
        const off = g + rnd.uintLessThan(u32, 4);
        var v = rnd.int(u32);
        // Bias toward the bits that program.
        if (rnd.boolean()) v |= regs.EF_RDY;
        if (g == regs.WLAN_XTAL_SI_CTRL and rnd.boolean()) v = (v & ~regs.XTAL_SI_ADDR_MASK) | (0x62 + rnd.uintLessThan(u32, 2)) | regs.XTAL_SI_CMD_POLL;
        switch (rnd.uintLessThan(u8, 3)) {
            0 => io.w8(off, @truncate(v)),
            1 => io.w16(off & ~@as(u32, 1), @truncate(v)),
            else => io.w32(off & ~@as(u32, 3), v),
        }
    }
    try std.testing.expectEqual(@as(u32, 0), fx.model.efuse_programs);
    try std.testing.expect(io.refused > 0);
}

test "rtw89: no path of the bring-up writes the efuse, whatever the card holds" {
    const file = try buildFile();
    defer gpa.free(file);
    var ran: u32 = 0;
    var seed: u64 = 1;
    while (seed <= 24) : (seed += 1) {
        const fx = try Fixture.init();
        defer fx.deinit();
        fx.model.randomize(seed);
        var prng = std.Random.DefaultPrng.init(seed * 7919);
        const rnd = prng.random();
        // A random efuse (its secure-boot bytes too), cut, power state
        // and download failures: every branch the driver has.
        rnd.bytes(&fx.model.efuse);
        if (rnd.boolean()) @memset(fx.model.efuse[regs.EFUSE_SEC_START..][0..4], 0xFF);
        fx.model.cv = rnd.uintLessThan(u8, 4);
        fx.model.mac_state = rnd.uintLessThan(u32, 3);
        fx.model.fail_downloads = rnd.uintLessThan(u32, 7);
        if (fx.driver.bringUp(file)) |_| {
            ran += 1;
        } else |_| {}
        fx.driver.powerOff();
        try std.testing.expectEqual(@as(u32, 0), fx.model.efuse_programs);
        try std.testing.expectEqual(@as(u32, 0), fx.driver.io.refused);
    }
    // Both ends taken: bring-ups that reached the firmware and ones that
    // failed on the way.
    try std.testing.expect(ran > 0 and ran < 24);
}

test "rtw89: the real firmware file parses, when it is there" {
    const path = "firmware/rtw89/rtw8922a_fw-4.bin";
    const file = std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(8 << 20)) catch return error.SkipZigTest;
    defer gpa.free(file);
    const normal = try fw.find(file, fw.TYPE_NORMAL, regs.CHIP_CBV);
    const v = try fw.version(normal);
    try std.testing.expectEqual(@as(u8, 0), v.major);
    try std.testing.expectEqual(@as(u8, 35), v.minor);
    const info = try fw.parse(normal, efuse.Secure{});
    try std.testing.expect(info.secure_section_exist);
    const s = try fw.summarize(file, regs.CHIP_CBV);
    try std.testing.expectEqual(@as(u32, 0), s.missing());
    _ = try fw.parse(s.bbmcu0.?, efuse.Secure{});
    var hdr: [256]u8 = undefined;
    _ = try fw.downloadHeader(normal, &info, &hdr);
}

test "rtw89: the real firmware downloads to the model, with and without secure boot" {
    const path = "firmware/rtw89/rtw8922a_fw-4.bin";
    const file = std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(8 << 20)) catch return error.SkipZigTest;
    defer gpa.free(file);
    // Whatever key a chip's efuse chooses, the file parses.
    const normal = try fw.find(file, fw.TYPE_NORMAL, regs.CHIP_CBV);
    for ([_]u32{ 0x8000100, 0xC000180 }) |mgn| {
        for ([_]u8{ 0, 1, 2, 3, efuse.Secure.DEV_TYPE_DEF }) |dev| {
            _ = try fw.parse(normal, efuse.Secure{ .secure_boot = true, .sb_sel_mgn = mgn, .mss_dev_type = dev, .mss_cust_idx = 0, .mss_key_num = 0 });
        }
    }
    const fx = try Fixture.init();
    defer fx.deinit();
    fillEfuse(fx.model);
    try fx.driver.bringUp(file);
    try expectNoViolations(fx.model);
    try std.testing.expectEqual(@as(u8, 80), fx.driver.report.fw_version.sub);
    try std.testing.expectEqual(@as(usize, 2), fx.model.headers.items.len);
}

const init = rtw.mac_init;
const mr = rtw.regs_mac;

test "rtw89: the MAC's init after the firmware keeps every order rule and sets Linux's quotas" {
    const file = try buildFile();
    defer gpa.free(file);
    const fx = try Fixture.init();
    defer fx.deinit();
    fillEfuse(fx.model);
    try fx.driver.bringUp(file);
    const r = try init.macInit(&fx.driver.io, regs.CHIP_CBV, &fx.driver);
    try pci.postInit(&fx.driver.io);
    try expectNoViolations(fx.model);
    try std.testing.expectEqual(@as(u32, 0), fx.driver.io.refused);
    try std.testing.expect(!r.mlo_timeout);
    const m = fx.model;
    // The packet memories in their normal sizes and quotas.
    try std.testing.expectEqual(@as(u32, 2688), regs.get(regs.FREE_PAGE_NUM_MASK, m.read32(regs.PLE_PKTBUF_CFG)));
    try std.testing.expectEqual(@as(u32, 3328), regs.get(regs.FREE_PAGE_NUM_MASK, m.read32(regs.WDE_PKTBUF_CFG)));
    try std.testing.expectEqual(@as(u32, 3302), regs.get(regs.QTA_MIN_MASK, m.read32(regs.WDE_QTA0_CFG)));
    try std.testing.expectEqual(@as(u32, 1595), regs.get(regs.QTA_MAX_MASK, m.read32(regs.PLE_QTA0_CFG + 4 * 6)));
    // The flow control on, its channels and groups as Linux's table.
    const fc = m.read32(regs.HCI_FC_CTRL);
    try std.testing.expect(fc & regs.HCI_FC_EN != 0 and fc & regs.HCI_FC_CH12_EN != 0);
    try std.testing.expectEqual(@as(u32, 2 | 1641 << 16), m.read32(mr.CH0_PAGE_CTRL));
    try std.testing.expectEqual(@as(u32, 2 | 1641 << 16 | 1 << 31), m.read32(mr.CH0_PAGE_CTRL + 4 * 4));
    try std.testing.expectEqual(@as(u32, 1651 | 1651 << 16), m.read32(mr.PUB_PAGE_CTRL1));
    // Every frame to the host, the longest 23 units of 512 bytes.
    try std.testing.expectEqual(mr.RX_FLTR_FRAME_ACCEPT_BE, m.read32(mr.MGNT_FLTR));
    try std.testing.expectEqual(@as(u32, 23), regs.get(mr.RX_MPDU_MAX_LEN_MASK, m.read32(mr.RX_FLTR_OPT)));
    try std.testing.expectEqual(@as(u32, 23), init.rxMaxLen(&init.DLE_SCC, 0));
    // The CMAC on, the interrupt masks set, the data channels open.
    try std.testing.expect(m.read32(regs.FEN_RST_ENABLE) & regs.CMAC0_FEN != 0);
    try std.testing.expectEqual(mr.CMAC0_ERR_IMR_EN, m.read32(mr.CMAC_ERR_IMR));
    for (init.IMR_DMAC) |e| try std.testing.expectEqual(e.set, m.read32(e.reg) & (e.clr | e.set));
    const stop = m.read32(regs.HAXI_DMA_STOP1);
    try std.testing.expectEqual(@as(u32, 0), stop & (regs.genmask(12, 0) | regs.STOP_WPDMA));
    try std.testing.expect(stop & regs.stopCh(13) != 0);
}

test "rtw89: the MAC's init stops at a flow control that does not count its pages" {
    const file = try buildFile();
    defer gpa.free(file);
    const fx = try Fixture.init();
    defer fx.deinit();
    try fx.driver.bringUp(file);
    fx.model.hfc_lies = true;
    try std.testing.expectError(error.FlowControl, init.macInit(&fx.driver.io, regs.CHIP_CBV, &fx.driver));
}

test "rtw89: the download's DLE table is Linux's, the normal one the generated quotas" {
    try std.testing.expectEqual(@as(u32, 2928), init.DLE_DLFW.ple_lnk);
    try std.testing.expectEqual(@as(u32, 256), init.DLE_DLFW.ple_min[3]);
    // The constants of the first part agree with the ones generated from
    // Linux's register file.
    try std.testing.expectEqual(@as(u32, 0x400001ff), regs.CK_EN_SET);
    try std.testing.expectEqual(@as(u32, 0xf00001ff), regs.CMAC_FUNC_EN_SET);
    try std.testing.expectEqual(@as(u32, 0xB704), regs.CH_PAGE_CTRL);
}

const scan = rtw.scan;
const rxd = rtw.rx;

/// What the driver hands on: frames heard and scans ended.
pub const Sink = struct {
    frames: u32 = 0,
    last_freq: u32 = 0,
    last_signal: i8 = 0,
    last: [64]u8 = undefined,
    last_len: usize = 0,
    done: u32 = 0,
    aborted: bool = false,

    pub fn frame(s: *Sink, f: []const u8, freq: u32, signal: i8) void {
        s.frames += 1;
        s.last_freq = freq;
        s.last_signal = signal;
        s.last_len = @min(f.len, s.last.len);
        @memcpy(s.last[0..s.last_len], f[0..s.last_len]);
    }
    pub fn scanDone(s: *Sink, aborted: bool) void {
        s.done += 1;
        s.aborted = aborted;
    }
};

pub fn started() !struct { fx: *Fixture, file: []u8 } {
    const file = try buildFile();
    errdefer gpa.free(file);
    const fx = try Fixture.init();
    errdefer fx.deinit();
    fillEfuse(fx.model);
    try fx.driver.start(file);
    return .{ .fx = fx, .file = file };
}

/// A beacon from 02:00:00:00:01:00 for "net".
pub const BEACON = [_]u8{ 0x80, 0, 0, 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 2, 0, 0, 0, 1, 0, 2, 0, 0, 0, 1, 0, 0, 0 } ++ @as([12]u8, @splat(0)) ++ [_]u8{ 0, 3, 'n', 'e', 't' };

test "rtw89: frames and C2H messages are read from the RX queue, the buffers given back" {
    const s0 = try started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    try std.testing.expect(fx.driver.features != null);
    var sink: Sink = .{};
    // More packets than the ring holds: the card waits for buffers.
    for (0..pci.RX_LEN * 2 + 5) |i| fx.model.frame(&BEACON, @intCast(4 * (110 - 40) + (i & 1)));
    var polls: u32 = 0;
    while (sink.frames < pci.RX_LEN * 2 + 5 and polls < 10) : (polls += 1) _ = fx.driver.poll(&sink);
    try std.testing.expectEqual(@as(u32, pci.RX_LEN * 2 + 5), sink.frames);
    try std.testing.expectEqual(@as(i8, -40), sink.last_signal);
    try std.testing.expectEqualSlices(u8, &BEACON, sink.last[0..sink.last_len]);
    try std.testing.expectEqual(@as(u32, 0), fx.driver.rings.rx_dropped);
    // A C2H log: counted (after the start's calibration reports), nothing
    // handed on.
    const c2h_before = fx.driver.stats.c2h;
    fx.model.c2hLog();
    _ = fx.driver.poll(&sink);
    try std.testing.expectEqual(c2h_before + 1, fx.driver.stats.c2h);
    try expectNoViolations(fx.model);
}

test "rtw89: a scan runs on the firmware, its frames on the channel it reported" {
    const s0 = try started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    fx.model.ap_ch = 36;
    fx.model.ap_frame = &BEACON;
    fx.model.ap_rssi_raw = 4 * (110 - 55);
    var sink: Sink = .{};
    const ssids = [_][]const u8{ "net", "" };
    const req: Driver.ScanRequest = .{ .freqs = &.{ 2412, 2437, 5180, 5260 }, .passive = 0b1000, .ssids = &ssids, .ie = &.{ 0xdd, 1, 0 }, .sa = .{ 2, 0, 0, 0, 2, 0 } };
    try fx.driver.scanStart(&req, &sink);
    var polls: u32 = 0;
    while (sink.done == 0 and polls < 100) : (polls += 1) _ = fx.driver.poll(&sink);
    try std.testing.expectEqual(@as(u32, 1), sink.done);
    try std.testing.expect(!sink.aborted);
    try std.testing.expectEqual(@as(u32, 1), sink.frames);
    try std.testing.expectEqual(@as(u32, 5180), sink.last_freq);
    try std.testing.expectEqual(@as(i8, -55), sink.last_signal);
    try std.testing.expectEqual(@as(u32, 4), fx.driver.stats.scan_channels);
    // Six probes given (a wildcard and two SSIDs' per band), all taken
    // back after.
    var adds: u32 = 0;
    for (fx.model.cmds.items) |c| {
        if (c.func == scan.H2C_FUNC_PACKET_OFLD) adds += 1;
    }
    try std.testing.expectEqual(@as(u32, 12), adds);
    for (fx.model.pkts) |p| try std.testing.expect(p == null);
    try std.testing.expect(!fx.driver.scanning);
    try expectNoViolations(fx.model);
}

test "rtw89: a scan of more channels than one list goes on in lists" {
    const s0 = try started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    var freqs: [64]u32 = undefined;
    for (0..13) |i| freqs[i] = 2412 + 5 * @as(u32, @intCast(i));
    var n: usize = 13;
    var ch: u32 = 36;
    while (n < 64 and ch <= 177) : (ch += 2) {
        freqs[n] = 5000 + 5 * ch;
        n += 1;
    }
    var sink: Sink = .{};
    const req: Driver.ScanRequest = .{ .freqs = freqs[0..n], .passive = 0, .ssids = &.{}, .ie = &.{}, .sa = .{ 2, 0, 0, 0, 2, 0 } };
    try fx.driver.scanStart(&req, &sink);
    var polls: u32 = 0;
    while (sink.done == 0 and polls < 100) : (polls += 1) _ = fx.driver.poll(&sink);
    try std.testing.expectEqual(@as(u32, 1), sink.done);
    try std.testing.expectEqual(@as(u32, @intCast(n)), fx.driver.stats.scan_channels);
    var lists: u32 = 0;
    for (fx.model.cmds.items) |c| {
        if (c.func == scan.H2C_FUNC_ADD_SCANOFLD_CH) lists += 1;
    }
    try std.testing.expectEqual(@as(u32, 2), lists);
    try expectNoViolations(fx.model);
}

test "rtw89: a scan stopped ends as aborted; one the firmware does not answer fails cleanly" {
    const s0 = try started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    var sink: Sink = .{};
    const req: Driver.ScanRequest = .{ .freqs = &.{ 2412, 2462 }, .passive = 0, .ssids = &.{""}, .ie = &.{}, .sa = .{ 2, 0, 0, 0, 2, 0 } };
    fx.model.scan_hold = true;
    try fx.driver.scanStart(&req, &sink);
    try std.testing.expectError(error.ScanBusy, fx.driver.scanStart(&req, &sink));
    fx.driver.scanAbort(&sink);
    try std.testing.expectEqual(@as(u32, 1), sink.done);
    try std.testing.expect(sink.aborted);
    for (fx.model.pkts) |p| try std.testing.expect(p == null);
    try expectNoViolations(fx.model);

    fx.model.mute = true;
    try std.testing.expectError(error.NoAnswer, fx.driver.scanStart(&req, &sink));
    try std.testing.expect(!fx.driver.scanning);
    try std.testing.expectEqual(@as(u32, 2), sink.done);
}

test "rtw89: which scan layouts a firmware takes, and their bytes" {
    const v = struct {
        fn of(minor: u8, sub: u8, idx: u8) fw.Version {
            return .{ .major = 0, .minor = minor, .sub = sub, .idx = idx, .cmd_ver = 0, .hdr_ver = 1 };
        }
    }.of;
    try std.testing.expectEqual(scan.Features{ .chinfo_v1 = true, .scan_ver = 1 }, scan.features(v(35, 80, 3)).?);
    try std.testing.expectEqual(scan.Features{ .chinfo_v1 = false, .scan_ver = 0 }, scan.features(v(35, 12, 0)).?);
    try std.testing.expectEqual(scan.Features{ .chinfo_v1 = true, .scan_ver = 2 }, scan.features(v(35, 109, 1)).?);
    try std.testing.expect(scan.features(v(35, 113, 2)) == null);
    try std.testing.expect(scan.features(v(34, 30, 0)) == null);

    var buf: [4 + 2 * 32]u8 = undefined;
    const probes = [2][]const u8{ &.{ 3, 4 }, &.{5} };
    const chans = [_]scan.Channel{ .{ .ch = 6, .band = scan.BAND_2G, .passive = false }, .{ .ch = 52, .band = scan.BAND_5G, .passive = true } };
    const l1 = scan.chanList(&buf, &chans, &probes, 1, .{ .chinfo_v1 = true, .scan_ver = 1 }).?;
    try std.testing.expectEqual(@as(usize, 68), l1.len);
    try std.testing.expectEqual(@as(u8, 2), l1[0]);
    try std.testing.expectEqual(@as(u8, 8), l1[1]);
    // The 2.4 GHz channel: 6, active, its two probes, 45 ms in word 7.
    try std.testing.expectEqual(@as(u32, 6 << 24 | 6 << 16), std.mem.readInt(u32, l1[4..8], .little));
    try std.testing.expectEqualSlices(u8, &.{ 3, 4, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF }, l1[16..24]);
    try std.testing.expectEqual(@as(u32, 45), std.mem.readInt(u32, l1[32..36], .little));
    // The 5 GHz one: DFS, 20 ms before probing, 105 ms.
    const w1 = std.mem.readInt(u32, l1[36 + 4 ..][0..4], .little);
    try std.testing.expect(w1 & regs.bit(5) != 0 and regs.get(regs.genmask(4, 3), w1) == 1);
    try std.testing.expectEqual(@as(u32, 52 << 24 | 52 << 16 | 20 << 8), std.mem.readInt(u32, l1[36..40], .little));
    try std.testing.expectEqual(@as(u32, 105), std.mem.readInt(u32, l1[36 + 28 ..][0..4], .little));
    const l0 = scan.chanList(&buf, &chans, &probes, 1, .{ .chinfo_v1 = false, .scan_ver = 0 }).?;
    try std.testing.expectEqual(@as(u32, 45 | 6 << 24 | 6 << 16), std.mem.readInt(u32, l0[4..8], .little));

    var cmd: [48]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 40), scan.scanCmd(&cmd, true, .{ 1, 2 }, .{ .chinfo_v1 = true, .scan_ver = 1 }, scan.MLO_1_PLUS_1_1RF, .{}, null).?.len);
    try std.testing.expectEqual(@as(u32, 10 | 1 << 8 | 5 << 16), std.mem.readInt(u32, cmd[36..40], .little));
    try std.testing.expectEqual(@as(u32, 1 << 24), std.mem.readInt(u32, cmd[12..16], .little));
    try std.testing.expectEqual(@as(usize, 36), scan.scanCmd(&cmd, false, .{ 1, 2 }, .{ .chinfo_v1 = false, .scan_ver = 0 }, scan.MLO_1_PLUS_1_1RF, .{}, null).?.len);
    try std.testing.expectEqual(@as(u32, 0xC0), std.mem.readInt(u32, cmd[0..4], .little));

    var pr: [64]u8 = undefined;
    const p = scan.probeRequest(&pr, .{ 2, 0, 0, 0, 2, 0 }, "net", scan.BAND_5G, &.{ 0xdd, 0 }).?;
    try std.testing.expectEqual(@as(usize, 24 + 5 + 10 + 2), p.len);
    try std.testing.expectEqual(@as(u8, 0x40), p[0]);
    try std.testing.expectEqual(@as(u8, 0x8c), p[24 + 5 + 2]);
    try std.testing.expect(scan.probeRequest(&pr, .{ 2, 0, 0, 0, 2, 0 }, &@as([33]u8, @splat('a')), scan.BAND_2G, &.{}) == null);
    try std.testing.expectEqual(@as(u32, 5180), scan.freqOf(scan.channelOf(5180).?.ch, scan.BAND_5G));
    try std.testing.expectEqual(@as(u32, 2484), scan.freqOf(scan.channelOf(2484).?.ch, scan.BAND_2G));
    try std.testing.expect(scan.channelOf(5955) == null);
}

test "rtw89: an RX descriptor or C2H message that does not fit is refused, never read past" {
    var prng = std.Random.DefaultPrng.init(7);
    var b: [64]u8 = undefined;
    for (0..2000) |_| {
        prng.random().bytes(&b);
        const n = prng.random().uintAtMost(usize, b.len);
        if (rxd.parse(b[0..n])) |d| {
            try std.testing.expect(@intFromPtr(d.payload.ptr) + d.payload.len <= @intFromPtr(&b) + n);
        }
        if (rxd.parseC2h(b[0..n])) |c| try std.testing.expect(c.msg.len <= n);
    }
    try std.testing.expect(rxd.parse(&@as([23]u8, @splat(0))) == null);
}
