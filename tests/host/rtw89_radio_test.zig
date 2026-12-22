//! The RTL8922AE's radio side (`src/drivers/rtw89_radio.zig` and what it
//! runs) against the card's model: the firmware file's tables applied, a
//! channel set's register writes, the transmit power, the calibrations
//! the firmware runs and their waits, and the signal read from a PPDU's
//! status.
//!
//! The values a channel set is checked against are worked out by hand
//! from Linux's `rtw89` (`rtw8922a_set_channel_mac`, `_bb`, `_rf` and what
//! they call, with `reg.h`'s masks); each case says how. The tables come
//! from the real firmware file when `firmware/` has it; those tests are
//! skipped when it does not.

const std = @import("std");
const rtw = @import("rtw89");
const base = @import("rtw89_test.zig");
const Model = @import("rtw89_model.zig").Model;
const regs = rtw.regs;
const fw = rtw.fw;
const radio = rtw.radio;
const phy = radio.phy;
const ch = radio.ch;
const txpwr = radio.txpwr;
const rfk = radio.rfk;
const ppdu = radio.ppdu;
const r = radio.regs_phy;

const gpa = std.testing.allocator;
const REAL = "firmware/rtw89/rtw8922a_fw-4.bin";

const Sink = struct {
    frames: u32 = 0,
    last_signal: i8 = 0,
    signals: u32 = 0,
    sig_mac_id: u8 = 0,
    sig_dbm: i8 = 0,

    pub fn frame(s: *Sink, _: []const u8, _: u32, dbm: i8) void {
        s.frames += 1;
        s.last_signal = dbm;
    }
    pub fn scanDone(_: *Sink, _: bool) void {}
    pub fn signal(s: *Sink, mac_id: u8, dbm: i8) void {
        s.signals += 1;
        s.sig_mac_id = mac_id;
        s.sig_dbm = dbm;
    }
};

fn realFile() ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, REAL, gpa, .limited(8 << 20)) catch return error.SkipZigTest;
}

/// A card started on the real firmware file (its tables applied).
fn startedReal() !struct { fx: *base.Fixture, file: []u8 } {
    const file = try realFile();
    errdefer gpa.free(file);
    const fx = try base.Fixture.init();
    errdefer fx.deinit();
    base.fillEfuse(fx.model);
    try fx.driver.start(file);
    return .{ .fx = fx, .file = file };
}

fn bb(fx: *base.Fixture, addr: u32, mask: u32) u32 {
    return phy.rmask(&fx.driver.io, addr, mask);
}
fn macr(fx: *base.Fixture, addr: u32, mask: u32) u32 {
    return fx.driver.io.get32(addr, mask);
}

test "rtw89 radio: a channel's numbers as Linux works them out" {
    // 80 MHz around channel 106 with the primary on 100: the primary is
    // the lowest of four, `rtw89_get_primary_chan_idx` gives
    // RTW89_SC_20_LOWER + 2 * ((5530 - 5500 - 10) / 20) = 2 + 2 = 4, and
    // `rtw89_get_primary_sb_idx` (6 + 100 - 106) / 4 = 0.
    var c = ch.create(106, 100, .g5, .w80);
    try std.testing.expectEqual(@as(u32, 5530), c.freq);
    try std.testing.expectEqual(@as(u32, 5500), c.primary_freq);
    try std.testing.expectEqual(@as(u8, 4), c.pri_ch_idx);
    try std.testing.expectEqual(@as(u8, 0), c.pri_sb_idx);
    try std.testing.expectEqual(ch.Subband.ch_5g_band_3, c.subband_type);
    try std.testing.expectEqual(@as(u8, 0), ch.txsb(&c, .w20));
    try std.testing.expectEqual(@as(u8, 0), ch.txsb(&c, .w40));
    // 160 MHz around 6 GHz channel 47, the primary on 37: the third from
    // the bottom. (37 - 47 + 14) / 4 = 1, (37 - 47 + 12) / 8 = 0.
    c = ch.create(47, 37, .g6, .w160);
    try std.testing.expectEqual(@as(u32, 6185), c.freq);
    try std.testing.expectEqual(@as(u8, 1), c.pri_sb_idx);
    try std.testing.expectEqual(@as(u8, 1), ch.txsb(&c, .w20));
    try std.testing.expectEqual(@as(u8, 0), ch.txsb(&c, .w40));
    try std.testing.expectEqual(@as(u8, 0), ch.txsb(&c, .w80));
    // `rtw89_encode_chan_idx`: the base's index in the high nibble, half
    // the distance from the base in the low.
    try std.testing.expectEqual(@as(u8, 0x06), ch.encodeChanIdx(6, .g2));
    try std.testing.expectEqual(@as(u8, 0x30), ch.encodeChanIdx(100, .g5));
    try std.testing.expectEqual(@as(u8, 0x52), ch.encodeChanIdx(153, .g5));
    try std.testing.expectEqual(@as(u8, 0x82), ch.encodeChanIdx(37, .g6));
    try std.testing.expectEqual(ch.FreqChan{ .band = .g6, .ch = 37 }, ch.decodeChanIdx(0x82).?);
    // `rtw89_channel_to_idx`.
    try std.testing.expectEqual(@as(?u8, 15), ch.limitIdx(.g5, 100));
    try std.testing.expectEqual(@as(?u8, 38), ch.limitIdx(.g5, 149));
    try std.testing.expectEqual(@as(?u8, 15), ch.limitIdx(.g6, 33));
    // From frequencies, as the station layer names a channel.
    const f = ch.fromFreqs(2462, 2452, 40).?;
    try std.testing.expectEqual(@as(u8, 9), f.channel);
    try std.testing.expectEqual(@as(u8, 11), f.primary_channel);
    try std.testing.expectEqual(@as(u8, 1), f.pri_sb_idx);
    try std.testing.expect(ch.fromFreqs(2462, 5500, 40) == null);
    try std.testing.expect(ch.fromFreqs(3000, 3000, 20) == null);
}

/// What a table's lines are given to.
const Lines = struct {
    list: *std.ArrayList([2]u32),
    pub fn config(c: Lines, addr: u32, data: u32) void {
        c.list.append(gpa, .{ addr, data }) catch {};
    }
};

fn table(comptime lines: []const [2]u32) [lines.len * 8]u8 {
    var out: [lines.len * 8]u8 = undefined;
    for (lines, 0..) |l, i| {
        std.mem.writeInt(u32, out[i * 8 ..][0..4], l[0], .little);
        std.mem.writeInt(u32, out[i * 8 + 4 ..][0..4], l[1], .little);
    }
    return out;
}

test "rtw89 radio: a table's variant is chosen by board and cut, its branches by the variant" {
    // Headlines for (RFE 1, cut 0), (RFE 1, cut 2), (RFE 2, any cut),
    // (any RFE, cut 1); then a line for all, and a branch per target.
    const t = comptime table(&.{
        .{ 0xf0010000, 0 },    .{ 0xf0010002, 0 },    .{ 0xf00200ff, 0 },    .{ 0xf0ff0001, 0 },
        .{ 0x00001000, 0x11 }, .{ 0x80010000, 0 },    .{ 0x40000000, 0 },    .{ 0x00001004, 0xA0 },
        .{ 0x90010002, 0 },    .{ 0x40000000, 0 },    .{ 0x00001004, 0xA2 }, .{ 0x900200ff, 0 },
        .{ 0x40000000, 0 },    .{ 0x00001004, 0xB0 }, .{ 0xa0000000, 0 },    .{ 0x00001004, 0xEE },
        .{ 0xb0000000, 0 },    .{ 0x00001008, 0x22 },
    });
    // Linux's four cases, in its order: both match; the board with any
    // cut; the board with the highest cut the table has; any board.
    try std.testing.expectEqual(@as(usize, 0), phy.selHeadline(&t, 1, 0).?.idx);
    try std.testing.expectEqual(@as(usize, 1), phy.selHeadline(&t, 1, 2).?.idx);
    try std.testing.expectEqual(@as(usize, 2), phy.selHeadline(&t, 2, 7).?.idx);
    try std.testing.expectEqual(@as(usize, 1), phy.selHeadline(&t, 1, 1).?.idx);
    try std.testing.expectEqual(@as(usize, 3), phy.selHeadline(&t, 9, 0).?.idx);
    try std.testing.expectEqual(@as(usize, 4), phy.selHeadline(&t, 1, 0).?.size);

    var got: std.ArrayList([2]u32) = .empty;
    defer got.deinit(gpa);
    // The first branch's target.
    try std.testing.expect(phy.initReg(&t, 1, 0, Lines{ .list = &got }));
    try std.testing.expectEqualSlices([2]u32, &.{ .{ 0x1000, 0x11 }, .{ 0x1004, 0xA0 }, .{ 0x1008, 0x22 } }, got.items);
    got.clearRetainingCapacity();
    // The third's.
    try std.testing.expect(phy.initReg(&t, 2, 5, Lines{ .list = &got }));
    try std.testing.expectEqualSlices([2]u32, &.{ .{ 0x1000, 0x11 }, .{ 0x1004, 0xB0 }, .{ 0x1008, 0x22 } }, got.items);
    got.clearRetainingCapacity();
    // A target no branch names: Linux stops at the else ("failed to load
    // CR"), with what came before written.
    try std.testing.expect(!phy.initReg(&t, 9, 0, Lines{ .list = &got }));
    try std.testing.expectEqualSlices([2]u32, &.{.{ 0x1000, 0x11 }}, got.items);
    got.clearRetainingCapacity();

    // No headline for the board at all: nothing is written.
    const only = comptime table(&.{ .{ 0xf0010000, 0 }, .{ 0x00001000, 1 } });
    try std.testing.expect(phy.selHeadline(&only, 3, 0) == null);
    try std.testing.expect(!phy.initReg(&only, 3, 0, Lines{ .list = &got }));
    try std.testing.expectEqual(@as(usize, 0), got.items.len);
    // No headlines: one variant, for every board.
    const plain = comptime table(&.{ .{ 0x00001000, 1 }, .{ 0x000000fe, 0 } });
    try std.testing.expect(phy.initReg(&plain, 3, 0, Lines{ .list = &got }));
    try std.testing.expectEqual(@as(usize, 2), got.items.len);
    // A table cut short mid-line is read to its last whole line.
    try std.testing.expect(phy.initReg(plain[0..12], 3, 0, Lines{ .list = &got }));
    try std.testing.expect(phy.initReg(plain[0..0], 3, 0, Lines{ .list = &got }));
}

test "rtw89 radio: the RF registers through the serial interface and the direct window" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    const io = &fx.driver.io;
    const m = fx.model;
    // A whole register, then a field of it: the rest kept.
    try std.testing.expect(phy.rfWrite(io, phy.PATH_A, 0x18, phy.RFREG_MASK, 0xABCDE));
    try std.testing.expectEqual(@as(u32, 0xABCDE), m.radio.rf[0][0x18]);
    try std.testing.expectEqual(@as(u32, 0xABCDE), phy.rfRead(io, phy.PATH_A, 0x18, phy.RFREG_MASK));
    try std.testing.expectEqual(@as(u32, 0xDE), phy.rfRead(io, phy.PATH_A, 0x18, r.RR_CFGCH_CH));
    try std.testing.expect(phy.rfWrite(io, phy.PATH_A, 0x18, r.RR_CFGCH_BW_V2, 0x2));
    try std.testing.expectEqual(@as(u32, 0xAA8DE), m.radio.rf[0][0x18]);
    // The other path is its own.
    try std.testing.expectEqual(@as(u32, 0), m.radio.rf[1][0x18]);
    try std.testing.expect(phy.rfWrite(io, phy.PATH_B, 0x18, phy.RFREG_MASK, 0x12345));
    try std.testing.expectEqual(@as(u32, 0x12345), phy.rfRead(io, phy.PATH_B, 0x18, phy.RFREG_MASK));
    try std.testing.expectEqual(@as(u32, 0xAA8DE), phy.rfRead(io, phy.PATH_A, 0x18, phy.RFREG_MASK));
    // An address with the direct bit: the baseband's window, 0xe000 and
    // 0xf000 with the register's number times four.
    try std.testing.expect(phy.rfWrite(io, phy.PATH_A, r.RR_CFGCH_V1, phy.RFREG_MASK, 0x54321));
    try std.testing.expectEqual(@as(u32, 0x54321), fx.driver.io.r32(phy.CR_BASE + 0xe000 + 0x18 * 4) & 0xfffff);
    try std.testing.expect(phy.rfWrite(io, phy.PATH_B, r.RR_CFGCH_V1, phy.RFREG_MASK, 0x11111));
    try std.testing.expectEqual(@as(u32, 0x11111), fx.driver.io.r32(phy.CR_BASE + 0xf000 + 0x18 * 4) & 0xfffff);
    try std.testing.expectEqual(@as(u32, 0x54321), phy.rfRead(io, phy.PATH_A, r.RR_CFGCH_V1, phy.RFREG_MASK));
    // A path the card does not have.
    try std.testing.expectEqual(phy.INV_RF_DATA, phy.rfRead(io, 2, 0x18, phy.RFREG_MASK));
    try std.testing.expect(!phy.rfWrite(io, 2, 0x18, phy.RFREG_MASK, 0));
    // The interface stuck busy: a read gives the invalid value (under
    // the mask asked for, as Linux's), a write
    // is not made, each after Linux's 3.8 ms.
    m.radio.stick(m.reg, 0, true);
    const t0 = m.now;
    try std.testing.expectEqual(phy.INV_RF_DATA & phy.RFREG_MASK, phy.rfRead(io, phy.PATH_A, 0x18, phy.RFREG_MASK));
    try std.testing.expect(m.now - t0 >= 3800 and m.now - t0 < 3 * 3800);
    try std.testing.expect(!phy.rfWrite(io, phy.PATH_A, 0x18, phy.RFREG_MASK, 0x1));
    try std.testing.expectEqual(@as(u32, 0xAA8DE), m.radio.rf[0][0x18]);
    m.radio.stick(m.reg, 0, false);
    try std.testing.expectEqual(@as(u32, 0xAA8DE), phy.rfRead(io, phy.PATH_A, 0x18, phy.RFREG_MASK));
    try base.expectNoViolations(m);
}

/// Where the lines `want` were written to the baseband as one run, in the
/// model's log of writes from `from` on.
fn findRun(m: *Model, from: usize, want: []const [2]u32) ?usize {
    const w = m.writes.items;
    if (want.len == 0 or w.len < want.len) return null;
    var i = from;
    while (i + want.len <= w.len) : (i += 1) {
        var k: usize = 0;
        while (k < want.len) : (k += 1) {
            const x = w[i + k];
            if (x.width != 4 or x.off != phy.CR_BASE + want[k][0] or x.value != want[k][1]) break;
        }
        if (k == want.len) return i;
    }
    return null;
}

/// A table's lines for the board that are register writes.
fn regLines(tbl: []const u8, rfe: u8, cv: u8, out: *std.ArrayList([2]u32)) !void {
    var all: std.ArrayList([2]u32) = .empty;
    defer all.deinit(gpa);
    try std.testing.expect(phy.initReg(tbl, rfe, cv, Lines{ .list = &all }));
    for (all.items) |l| {
        if (l[0] >= 0xf9 and l[0] <= 0xfe) continue;
        if (l[1] == 0xbabecafe) continue;
        try out.append(gpa, l);
    }
}

test "rtw89 radio: the start applies the real firmware file's tables, in Linux's order" {
    const s0 = try startedReal();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    const m = fx.model;
    const rad = &fx.driver.radio;
    try base.expectNoViolations(m);
    try std.testing.expect(rad.ready);
    try std.testing.expectEqual(@as(u32, 0), rad.phy.table_faults);
    try std.testing.expectEqual(@as(u32, 0), rad.phy.rf_faults);
    try std.testing.expectEqual(@as(u8, 3), rad.phy.rfe_type);
    try std.testing.expectEqual(@as(u8, regs.CHIP_CBV), rad.phy.cv);

    // The file's tables were all found; the radio tables by the slot each
    // names, which in this file is B's first.
    const t = &rad.tables;
    try std.testing.expect(t.bb != null and t.bb_gain != null and t.nctl != null);
    try std.testing.expect(t.radio[0] != null and t.radio[1] != null);
    try std.testing.expectEqual(phy.PATH_B, t.radio_path[0]);
    try std.testing.expectEqual(phy.PATH_A, t.radio_path[1]);
    try std.testing.expect(t.byrate.valid() and t.regd != null and t.trk != null);
    for (0..3) |b| try std.testing.expect(t.lmt[b].valid() and t.lmt_ru[b].valid());
    // The board's own power tables, not the default's.
    try std.testing.expectEqual(@as(u8, 3), t.lmt[1].rfe_type);

    // The baseband's table: every line of the board's variant, in order,
    // as one run of writes; after the BB was reset, before the NCTL's.
    var lines: std.ArrayList([2]u32) = .empty;
    defer lines.deinit(gpa);
    try regLines(t.bb.?, 3, regs.CHIP_CBV, &lines);
    try std.testing.expect(lines.items.len > 100);
    const bb_at = findRun(m, 0, lines.items) orelse return error.BbTableNotWritten;
    lines.clearRetainingCapacity();
    try regLines(t.nctl.?, 3, regs.CHIP_CBV, &lines);
    try std.testing.expect(lines.items.len > 1000);
    const nctl_at = findRun(m, bb_at, lines.items) orelse return error.NctlTableNotWritten;
    try std.testing.expect(nctl_at > bb_at);
    // The engine's check came before its table.
    var check_at: ?usize = null;
    for (m.writes.items[bb_at..nctl_at], bb_at..) |w, i| {
        if (w.off == phy.CR_BASE + r.R_NCTL_RW and w.value == r.B_NCTL_CHECK) check_at = i;
    }
    try std.testing.expect(check_at != null);

    // The radio tables: each line a write to its path's RF register (the
    // serial ones counted here), path B's table first.
    var rf_lines: [2]usize = .{ 0, 0 };
    var fw_words: [2]usize = .{ 0, 0 };
    for (0..2) |slot| {
        lines.clearRetainingCapacity();
        var all: std.ArrayList([2]u32) = .empty;
        defer all.deinit(gpa);
        try std.testing.expect(phy.initReg(t.radio[slot].?, 3, regs.CHIP_CBV, Lines{ .list = &all }));
        for (all.items) |l| {
            if (l[0] == 0xfe) continue;
            if (l[0] & phy.RF_ADDR_ADSEL == 0) rf_lines[t.radio_path[slot]] += 1;
            if (l[0] >= 0x100) fw_words[t.radio_path[slot]] += 1;
        }
    }
    var first_a: ?usize = null;
    var last_b: usize = 0;
    var n: [2]usize = .{ 0, 0 };
    // (Up to the table's last line: what the init writes after is not
    // the table's.)
    const table_writes = rf_lines[0] + rf_lines[1];
    for (m.radio.rf_writes.items[0..table_writes], 0..) |w, i| {
        n[w.path] += 1;
        if (w.path == 0 and first_a == null) first_a = i;
        if (w.path == 1) last_b = i;
    }
    try std.testing.expectEqual(rf_lines, n);
    try std.testing.expect(first_a.? > last_b);

    // The firmware was given each path's lines of the second RF die in
    // pages of at most 500 words, B's then A's, with no acknowledgement
    // asked (`rtw89_fw_h2c_rf_reg`).
    var words: [2]usize = .{ 0, 0 };
    var pages: u32 = 0;
    var seen_a = false;
    for (m.radio.cmds.items) |c| {
        if (c.class != phy.H2C_CL_OUTSRC_RF_REG_A and c.class != phy.H2C_CL_OUTSRC_RF_REG_B) continue;
        const path: usize = if (c.class == phy.H2C_CL_OUTSRC_RF_REG_A) 0 else 1;
        if (path == 0) seen_a = true;
        if (path == 1) try std.testing.expect(!seen_a);
        try std.testing.expect(c.body.len % 4 == 0 and c.body.len <= 500 * 4);
        words[path] += c.body.len / 4;
        pages += 1;
    }
    try std.testing.expectEqual(fw_words, words);
    try std.testing.expect(words[0] > 0 and words[1] > 0);
    try std.testing.expectEqual(pages, rad.phy.rf_pages_sent);

    // The gain table was read, not written: its values wait for a channel.
    var nonzero: u32 = 0;
    for (rad.phy.bb_gain.lna_gain) |a| for (a) |b| for (b) |c| for (c) |v| {
        if (v != 0) nonzero += 1;
    };
    try std.testing.expect(nonzero > 100);

    // What the start sets after the tables, as Linux does: the PPDU
    // status and the PHY report of each frame on, both paths in use.
    try std.testing.expectEqual(@as(u32, 1), macr(fx, r.R_BE_PPDU_STAT, r.B_BE_PPDU_STAT_RPT_EN));
    try std.testing.expectEqual(r.MAC_AX_PHY_RPT_SIZE_8, macr(fx, r.R_BE_RCR, r.B_BE_PHY_RPT_SZ_MASK));
    try std.testing.expectEqual(@as(u32, 1), macr(fx, r.R_BE_DRV_INFO_OPTION, r.B_BE_DRV_INFO_PHYRPT_EN));
    try std.testing.expectEqual(@as(u32, 3), bb(fx, r.R_ANT_CHBW, r.B_ANT_RX_SG0));
    try std.testing.expectEqual(@as(u32, 0x21C86900), fx.driver.io.r32(0x11A00));
    // Both basebands, as the MAC's init leaves the second band on:
    // `rtw8922a_ctrl_mlo` for 1+1.
    try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_DBCC, r.B_DBCC_EN));
    try std.testing.expectEqual(@as(u32, 0x3AAB), bb(fx, r.R_EMLSR, r.B_EMLSR_PARM));

    // The start's calibrations, each answered: the notice (this firmware,
    // 0.35.80, takes its third layout and the first of the channels'),
    // the DACs, the receivers' DC offset.
    try std.testing.expectEqual(@as(?u8, 2), rad.rfk.feat.pre_ntfy);
    try std.testing.expectEqual(@as(?u8, 0), rad.rfk.feat.pre_ntfy_mcc);
    try std.testing.expectEqual(rfk.Result.ok, rad.rfk.results[@backingInt(rfk.Kind.pre_ntfy)]);
    try std.testing.expectEqual(rfk.Result.ok, rad.rfk.results[@backingInt(rfk.Kind.dack)]);
    try std.testing.expectEqual(rfk.Result.ok, rad.rfk.results[@backingInt(rfk.Kind.rx_dck)]);
    try std.testing.expectEqual(@as(u32, 0), fx.driver.io.refused);
}

const Case = struct {
    chan: ch.Chan,
    rfmod: u32,
    txsb: u32,
    chk: u8,
    sifs: [2]u32,
    fc0: u32,
    fc0_inv: u32,
    ch_idx: u32,
    bw: u32,
    prich: u32,
    gain_map: u32,
    x2fft: u32,
    rf18: u32,
    sco: ?[2]u32 = null,
};

test "rtw89 radio: a channel set writes what Linux's does, for each band and width" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    const m = fx.model;
    const d = &fx.driver;
    var sink: Sink = .{};

    // Each case from Linux, by hand.
    // MAC (`rtw8922a_set_channel_mac`): the width in RFMOD; in the sub
    // band word the primary's place at each narrower width (TXSB_20M bits
    // 3:0, 40M 7:4, 80M 11:8) and its bit in PRI20_BITMAP (31:16); in
    // TXRATE_CHK BAND_MODE (0x10) on 2.4 GHz, else CHECK_CCK_EN and
    // RTS_LIMIT_IN_OFDM6 (0x3); the SIFS words 0x3f/0x3e at 20 MHz,
    // 0x41/0x41 wider.
    // BB (`rtw8922a_ctrl_ch`, `_ctrl_bw`): the center frequency in FC0,
    // 2^18 over it rounded in FC0_INV, the primary's coded channel in
    // CH_IDX_SEG0, the width and the primary's place.
    // RF (`rtw8922a_chan_to_rf18_val`): the center channel in bits 7:0,
    // the band in 9:8 and 17:16 (5 GHz 1 and 1, 6 GHz 0 and 3), the width
    // in 12:10.
    const cases = [_]Case{
        // Channel 6, 20 MHz: 2437 MHz, 262144 / 2437 = 107.6; the CCK
        // thresholds the sixth of `rtw8922a_sco_barker_threshold` and
        // `rtw8922a_sco_cck_threshold`.
        .{ .chan = ch.create(6, 6, .g2, .w20), .rfmod = 0, .txsb = 0x0001_0000, .chk = 0x10, .sifs = .{ 0x3f, 0x3e }, .fc0 = 2437, .fc0_inv = 108, .ch_idx = 0x06, .bw = 0, .prich = 0, .gain_map = 0, .x2fft = 0, .rf18 = 0x00006, .sco = .{ 0x20399, 0x2c4f2 } },
        // Channels 7+11, 40 MHz around 9, the primary the upper: 2452 MHz,
        // 106.9; the CCK thresholds are the primary's (the 11th).
        .{ .chan = ch.create(9, 11, .g2, .w40), .rfmod = 1, .txsb = 0x0002_0001, .chk = 0x10, .sifs = .{ 0x41, 0x41 }, .fc0 = 2452, .fc0_inv = 107, .ch_idx = 0x0B, .bw = 1, .prich = 1, .gain_map = 0, .x2fft = 1, .rf18 = 0x00409, .sco = .{ 0x208e3, 0x2cc38 } },
        // Channel 36, 20 MHz: 5180 MHz, 50.6.
        .{ .chan = ch.create(36, 36, .g5, .w20), .rfmod = 0, .txsb = 0x0001_0000, .chk = 0x03, .sifs = .{ 0x3f, 0x3e }, .fc0 = 5180, .fc0_inv = 51, .ch_idx = 0x20, .bw = 0, .prich = 0, .gain_map = 0, .x2fft = 0, .rf18 = 0x10124 },
        // 40 MHz around 151, the primary 149 the lower: 5755 MHz, 45.6.
        .{ .chan = ch.create(151, 149, .g5, .w40), .rfmod = 1, .txsb = 0x0001_0000, .chk = 0x03, .sifs = .{ 0x41, 0x41 }, .fc0 = 5755, .fc0_inv = 46, .ch_idx = 0x50, .bw = 1, .prich = 0, .gain_map = 0, .x2fft = 1, .rf18 = 0x10597 },
        // 80 MHz around 106, the primary 100 the lowest: 5530 MHz, 47.4.
        .{ .chan = ch.create(106, 100, .g5, .w80), .rfmod = 2, .txsb = 0x0001_0000, .chk = 0x03, .sifs = .{ 0x41, 0x41 }, .fc0 = 5530, .fc0_inv = 47, .ch_idx = 0x30, .bw = 2, .prich = 0, .gain_map = 1, .x2fft = 0, .rf18 = 0x1096A },
        // 80 MHz around 155, the primary 161 the highest: 5775 MHz, 45.4;
        // the primary is 20 MHz slot 3, in the upper 40.
        .{ .chan = ch.create(155, 161, .g5, .w80), .rfmod = 2, .txsb = 0x0008_0013, .chk = 0x03, .sifs = .{ 0x41, 0x41 }, .fc0 = 5775, .fc0_inv = 45, .ch_idx = 0x56, .bw = 2, .prich = 3, .gain_map = 1, .x2fft = 0, .rf18 = 0x1099B },
        // 6 GHz channel 1, 20 MHz: 5955 MHz, 44.0.
        .{ .chan = ch.create(1, 1, .g6, .w20), .rfmod = 0, .txsb = 0x0001_0000, .chk = 0x03, .sifs = .{ 0x3f, 0x3e }, .fc0 = 5955, .fc0_inv = 44, .ch_idx = 0x70, .bw = 0, .prich = 0, .gain_map = 0, .x2fft = 0, .rf18 = 0x30001 },
        // 6 GHz 160 MHz around 47, the primary 37: 6185 MHz, 42.4; the
        // primary is 20 MHz slot 1, in the lowest 40 and the lower 80.
        .{ .chan = ch.create(47, 37, .g6, .w160), .rfmod = 3, .txsb = 0x0002_0001, .chk = 0x03, .sifs = .{ 0x41, 0x41 }, .fc0 = 6185, .fc0_inv = 42, .ch_idx = 0x82, .bw = 3, .prich = 1, .gain_map = 1, .x2fft = 0, .rf18 = 0x30C2F },
    };

    // Every queue allowed to transmit, as the card has it: to see it
    // given back.
    d.io.w32(r.R_BE_CTN_DRV_TXEN, r.B_BE_CTN_TXEN_ALL_MASK);
    const tx_en_before = d.io.r32(r.R_BE_CTN_DRV_TXEN);

    for (cases, 0..) |c, n| {
        // RF bits a channel set leaves alone.
        m.radio.rf[0][0x18] = 0xC2000 | 0xAA;
        m.radio.rf[1][0x18] = 0x82000 | 0x55;
        const w0 = m.writes.items.len;
        d.setChannel(c.chan, &sink);
        const is_2g = c.chan.band_type == .g2;

        try std.testing.expectEqual(c.rfmod, macr(fx, r.R_BE_WMAC_RFMOD, r.B_BE_WMAC_RFMOD_MASK));
        try std.testing.expectEqual(c.txsb, d.io.r32(r.R_BE_TX_SUB_BAND_VALUE));
        try std.testing.expectEqual(c.chk, d.io.r8(r.R_BE_TXRATE_CHK) & 0x13);
        try std.testing.expectEqual(c.sifs[0], macr(fx, r.R_BE_PREBKF_CFG_1, r.B_BE_SIFS_MACTXEN_T1_MASK));
        try std.testing.expectEqual(c.sifs[1], macr(fx, r.R_BE_MUEDCA_EN, r.B_BE_SIFS_MACTXEN_TB_T1_MASK));

        try std.testing.expectEqual(c.fc0, bb(fx, r.R_FC0, r.B_FC0));
        try std.testing.expectEqual(c.fc0_inv, bb(fx, r.R_FC0INV_SBW, r.B_FC0_INV));
        try std.testing.expectEqual(c.ch_idx, bb(fx, r.R_MAC_PIN_SEL, r.B_CH_IDX_SEG0));
        try std.testing.expectEqual(c.bw, bb(fx, r.R_ANT_CHBW, r.B_CHBW_BW));
        try std.testing.expectEqual(c.prich, bb(fx, r.R_ANT_CHBW, r.B_CHBW_PRICH));
        try std.testing.expectEqual(@as(u32, 0), bb(fx, r.R_FC0INV_SBW, r.B_SMALLBW));
        try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_DAC_CLK, r.B_DAC_CLK));
        try std.testing.expectEqual(c.gain_map, bb(fx, r.R_GAIN_MAP0, r.B_GAIN_MAP0_EN));
        try std.testing.expectEqual(c.gain_map, bb(fx, r.R_GAIN_MAP1, r.B_GAIN_MAP1_EN));
        try std.testing.expectEqual(c.x2fft, bb(fx, r.R_FC0, r.B_BW40_2XFFT));
        // CCK only on 2.4 GHz (`rtw8922a_ctrl_cck_en`), and the band's
        // gain tables chosen (bit 26 of each path's).
        try std.testing.expectEqual(@as(u32, @intFromBool(!is_2g)), bb(fx, r.R_RXCCA_BE1, r.B_RXCCA_BE1_DIS));
        try std.testing.expectEqual(@as(u32, @intFromBool(is_2g)), bb(fx, r.R_UPD_CLK_ADC, r.B_ENABLE_CCK));
        try std.testing.expectEqual(@as(u32, @intFromBool(!is_2g)), bb(fx, r.R_PD_ARBITER_OFF, r.B_PD_ARBITER_OFF));
        try std.testing.expectEqual(@as(u32, @intFromBool(is_2g)), bb(fx, 0x4160, 1 << 26));
        try std.testing.expectEqual(@as(u32, @intFromBool(is_2g)), bb(fx, 0x4560, 1 << 26));
        if (c.sco) |s| {
            try std.testing.expectEqual(s[0], bb(fx, r.R_BK_FC0INV, r.B_BK_FC0INV));
            try std.testing.expectEqual(s[1], bb(fx, r.R_CCK_FC0INV, r.B_CCK_FC0INV));
            // The CCK filter of every channel but 14.
            try std.testing.expectEqual(@as(u32, 0x3a63ca), bb(fx, r.R_PCOEFF01, r.B_PCOEFF01));
        }
        // No spur on any channel: the notches off.
        try std.testing.expectEqual(@as(u32, 0), bb(fx, 0x41a0, 0x1000));
        try std.testing.expectEqual(@as(u32, 0), bb(fx, 0x45ac, 0x1000));

        // The RF: the channel, band and width fields replaced, the rest
        // kept, in the serial register and in its copy in the window.
        try std.testing.expectEqual(@as(u32, 0xC2000) | c.rf18, m.radio.rf[0][0x18]);
        try std.testing.expectEqual(@as(u32, 0x82000) | c.rf18, m.radio.rf[1][0x18]);
        try std.testing.expectEqual(c.rf18, d.io.r32(phy.CR_BASE + 0xe000 + 0x18 * 4) & 0x31FFF);
        try std.testing.expectEqual(c.rf18, d.io.r32(phy.CR_BASE + 0xf000 + 0x18 * 4) & 0x31FFF);

        // Afterwards (`rtw8922a_hal_reset` leaving): transmission as it
        // was, the PPDU status on again, the baseband out of reset, the
        // ADCs on, the calibration table chosen for the channel.
        try std.testing.expectEqual(tx_en_before, d.io.r32(r.R_BE_CTN_DRV_TXEN));
        try std.testing.expectEqual(@as(u32, 1), macr(fx, r.R_BE_PPDU_STAT, r.B_BE_PPDU_STAT_RPT_EN));
        try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_RSTB_ASYNC, r.B_RSTB_ASYNC_ALL));
        try std.testing.expectEqual(@as(u32, 0), bb(fx, r.R_ADC_FIFO_V1, r.B_ADC_FIFO_EN_V1));
        try std.testing.expectEqual(@as(u32, 0), bb(fx, r.R_PD_CTRL, r.B_PD_HIT_DIS));
        try std.testing.expectEqual(@as(u32, 0), bb(fx, r.R_TSSI_PWR_P0, r.B_TSSI_CONT_EN));
        try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_COEF_SEL, r.B_COEF_SEL_EN));
        try std.testing.expectEqual(c.chan.channel, d.radio.phy.rfk_mcc[0].ch[d.radio.phy.rfk_mcc[0].table_idx]);
        try std.testing.expectEqual(c.rf18, d.radio.phy.rfk_mcc[1].rf18[d.radio.phy.rfk_mcc[1].table_idx]);
        try std.testing.expectEqual(c.chan.primary_freq, d.freq);

        // The order, as Linux's: with both basebands in use the sharing
        // undone first (`rtw8922a_pre_set_channel_bb`), then transmission
        // stopped; the baseband into reset before the channel is written; the MAC,
        // then the baseband, then the RF; out of reset before
        // transmission is let go.
        const w = m.writes.items[w0..];
        var at_stop: ?usize = null;
        var at_reset: ?usize = null;
        var at_rfmod: ?usize = null;
        var at_fc0: ?usize = null;
        var at_rf: ?usize = null;
        var at_resume: ?usize = null;
        for (w, 0..) |x, i| {
            if (x.off == r.R_BE_CTN_DRV_TXEN and x.value & r.B_BE_CTN_TXEN_ALL_MASK == 0 and at_stop == null) at_stop = i;
            if (x.off == phy.CR_BASE + r.R_RSTB_ASYNC and x.value & r.B_RSTB_ASYNC_ALL == 0 and at_reset == null) at_reset = i;
            if (x.off == r.R_BE_WMAC_RFMOD and at_rfmod == null) at_rfmod = i;
            if (x.off == phy.CR_BASE + r.R_FC0 and at_fc0 == null) at_fc0 = i;
            if (x.off == phy.CR_BASE + 0x2AE0 and x.value & 0xff == 0x18 and at_rf == null) at_rf = i;
            if (x.off == r.R_BE_CTN_DRV_TXEN and x.value == tx_en_before) at_resume = i;
        }
        try std.testing.expectEqual(phy.CR_BASE + r.R_DBCC, w[0].off);
        try std.testing.expectEqual(@as(u32, 0), w[0].value & r.B_DBCC_EN);
        try std.testing.expect(at_stop != null);
        try std.testing.expect(at_stop.? < at_reset.? and at_reset.? < at_rfmod.?);
        try std.testing.expect(at_rfmod.? < at_fc0.? and at_fc0.? < at_rf.? and at_rf.? < at_resume.?);

        // The first channel, and each on another band than the last:
        // the power detector's quick calibration, on each baseband; no
        // other.
        const band_changed = n == 0 or cases[n - 1].chan.band_type != c.chan.band_type;
        var tssi: u32 = 0;
        for (m.radio.cmds.items) |cmd| {
            if (cmd.class == phy.H2C_CL_OUTSRC_RF_FW_RFK and cmd.func == rfk.H2C_FUNC_RFK_TSSI_OFFLOAD) {
                tssi += 1;
                try std.testing.expectEqual(rfk.TSSI_SCAN, cmd.body[298]);
                try std.testing.expectEqual(c.chan.channel, cmd.body[3]);
            }
        }
        try std.testing.expectEqual(@as(u32, if (band_changed) 2 else 0), tssi);
        for (m.radio.cmds.items) |cmd| gpa.free(cmd.body);
        m.radio.cmds.clearRetainingCapacity();
    }
    try std.testing.expectEqual(@as(u32, 0), d.radio.phy.rf_faults);
    try base.expectNoViolations(m);
    try std.testing.expectEqual(@as(u32, 0), d.io.refused);

    // Channel 14 has its own CCK filter, and Linux leaves its CCK
    // thresholds as they were.
    const sco_before = bb(fx, r.R_BK_FC0INV, r.B_BK_FC0INV);
    d.setChannel(ch.create(14, 14, .g2, .w20), &sink);
    try std.testing.expectEqual(@as(u32, 0x3b13ff), bb(fx, r.R_PCOEFF01, r.B_PCOEFF01));
    try std.testing.expectEqual(sco_before, bb(fx, r.R_BK_FC0INV, r.B_BK_FC0INV));
    try std.testing.expectEqual(@as(u32, 2484), bb(fx, r.R_FC0, r.B_FC0));

    // By frequency, as the station layer asks: 20 MHz.
    try std.testing.expect(d.setChannelFreq(5500, &sink));
    try std.testing.expectEqual(@as(u32, 5500), bb(fx, r.R_FC0, r.B_FC0));
    try std.testing.expectEqual(@as(u32, 0x10164), m.radio.rf[0][0x18] & 0x31FFF);
    try std.testing.expect(!d.setChannelFreq(3000, &sink));
    try std.testing.expectEqual(@as(u32, 5500), d.freq);
}

test "rtw89 radio: an RF interface that is stuck leaves the channel set counted, not hung" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    var sink: Sink = .{};
    fx.model.radio.stick(fx.model.reg, 0, true);
    const t0 = fx.model.now;
    fx.driver.setChannel(ch.create(36, 36, .g5, .w20), &sink);
    try std.testing.expect(fx.driver.radio.phy.rf_faults > 0);
    // Bounded: a second at most of the model's time.
    try std.testing.expect(fx.model.now - t0 < 1_000_000);
    // The baseband was still put on the channel and let out of reset.
    try std.testing.expectEqual(@as(u32, 5180), bb(fx, r.R_FC0, r.B_FC0));
    try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_RSTB_ASYNC, r.B_RSTB_ASYNC_ALL));
}

test "rtw89 radio: with both basebands in use a channel is set on each, band 1's registers its own" {
    const file = try base.buildFile();
    defer gpa.free(file);
    const fx = try base.Fixture.init();
    defer fx.deinit();
    base.fillEfuse(fx.model);
    fx.driver.radio.phy.cfg = .{ .dbcc_en = true, .mlo_dbcc_mode = .m1_plus_1_1rf };
    try fx.driver.start(file);
    var sink: Sink = .{};
    const d = &fx.driver;
    try std.testing.expect(d.radio.phy.cfg.dbcc_en);
    d.setChannel(ch.create(106, 100, .g5, .w80), &sink);
    // PHY 1's copy of a baseband register is 0x1000 above PHY 0's for
    // the pages `rtw89_phy0_phy1_offset_be` lists; MAC band 1's registers
    // are 0x4000 above band 0's.
    try std.testing.expectEqual(@as(u32, 5530), bb(fx, r.R_FC0, r.B_FC0));
    try std.testing.expectEqual(@as(u32, 5530), bb(fx, r.R_FC0 + 0x1000, r.B_FC0));
    try std.testing.expectEqual(@as(u32, 2), macr(fx, r.R_BE_WMAC_RFMOD + 0x4000, r.B_BE_WMAC_RFMOD_MASK));
    try std.testing.expectEqual(@as(u32, 0x41), macr(fx, r.R_BE_PREBKF_CFG_1 + 0x4000, r.B_BE_SIFS_MACTXEN_T1_MASK));
    try std.testing.expectEqual(@as(u32, 0x1000), phy.phy1Offset(0x4000));
    try std.testing.expectEqual(@as(u32, 0), phy.phy1Offset(0x1000));
    try std.testing.expectEqual(@as(u32, 0x1000), phy.phy1Offset(0xE4FC));
    try std.testing.expectEqual(@as(u32, 0), phy.phy1Offset(0xE600));
    // One path each: `rtw8922a_ctrl_mlo` for 1+1.
    try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_DBCC, r.B_DBCC_EN));
    try std.testing.expectEqual(@as(u32, 0x3AAB), bb(fx, r.R_EMLSR, r.B_EMLSR_PARM));
    try std.testing.expectEqual(phy.RF_A, phy.kpath(&d.radio.phy, 0));
    try std.testing.expectEqual(phy.RF_B, phy.kpath(&d.radio.phy, 1));
    // The start's calibrations ran for both.
    var dacks: [2]u32 = .{ 0, 0 };
    for (fx.model.radio.cmds.items) |c| {
        if (c.class == phy.H2C_CL_OUTSRC_RF_FW_RFK and c.func == rfk.H2C_FUNC_RFK_DACK_OFFLOAD) dacks[c.body[1]] += 1;
    }
    try std.testing.expectEqual([2]u32{ 1, 1 }, dacks);
    try base.expectNoViolations(fx.model);
}

/// A power table of `n` entries of `sz` bytes.
fn conf(data: []const u8, sz: u8) phy.Conf {
    return .{ .rfe_type = 0, .ent_sz = sz, .num_ents = @intCast(data.len / sz), .data = data };
}

test "rtw89 radio: transmit power from tables: by rate, the limits, the country's rules" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    const d = &fx.driver;
    const io = &d.io;

    var st: txpwr.State = .{};
    // By rate entries: band, nss, rs, shf, len, data (4), bw, ofdma.
    // 2.4 GHz 20 MHz: CCK 20 dBm (80 quarter dB) for all four rates;
    // OFDM 6..18 at 18 dBm, 24..54 at 16 dBm; MCS 0..3 one stream
    // 17, 16.5, 16, -1 dBm; the offsets' first four. One for a band there
    // is none of, one running over its section: both passed over.
    const byr = [_]u8{
        0, 0, 0, 0, 4, 80,   80,   80, 80,   0, 0,
        0, 0, 1, 0, 4, 72,   72,   72, 72,   0, 0,
        0, 0, 1, 4, 4, 64,   64,   64, 64,   0, 0,
        0, 0, 2, 0, 4, 68,   66,   64, 0xFC, 0, 0,
        0, 0, 4, 0, 4, 0x01, 0xFE, 3,  4,    0, 0,
        3, 0, 0, 0, 4, 1,    1,    1,  1,    0, 0,
        0, 0, 0, 2, 4, 9,    9,    9,  9,    0, 0,
    };
    const byr_conf = conf(&byr, 11);
    txpwr.loadByrate(&st, &byr_conf);
    // The MAC's unit is half dB: a quarter dB value halved.
    try std.testing.expectEqual(@as(i8, 40), txpwr.readByrate(&st, .g2, 0, .{ .rs = txpwr.RS_CCK, .idx = 3 }));
    try std.testing.expectEqual(@as(i8, 32), txpwr.readByrate(&st, .g2, 0, .{ .rs = txpwr.RS_OFDM, .idx = 7 }));
    try std.testing.expectEqual(@as(i8, -2), txpwr.readByrate(&st, .g2, 0, .{ .rs = txpwr.RS_MCS, .idx = 3 }));
    // CCK is 2.4 GHz's whichever band asks.
    try std.testing.expectEqual(@as(i8, 40), txpwr.readByrate(&st, .g5, 0, .{ .rs = txpwr.RS_CCK, .idx = 0 }));
    try std.testing.expectEqual(@as(i8, 0), txpwr.readByrate(&st, .g5, 0, .{ .rs = txpwr.RS_OFDM, .idx = 0 }));

    const pst = &d.radio.phy;
    const c6 = ch.create(6, 6, .g2, .w20);
    txpwr.setByrate(io, pst, &st, &c6, 0);
    // `rtw89_byr_spec_be`'s order for 20 MHz, one stream: CCK 1..11,
    // OFDM 6..54, then MCS 14 and 15 (twice), MCS 0..13, ...
    try std.testing.expectEqual(@as(u32, 0x28282828), io.r32(r.R_BE_PWR_BY_RATE));
    try std.testing.expectEqual(@as(u32, 0x24242424), io.r32(r.R_BE_PWR_BY_RATE + 4));
    try std.testing.expectEqual(@as(u32, 0x20202020), io.r32(r.R_BE_PWR_BY_RATE + 8));
    try std.testing.expectEqual(@as(u32, 0), io.r32(r.R_BE_PWR_BY_RATE + 12));
    try std.testing.expectEqual(@as(u32, 0xFE202122), io.r32(r.R_BE_PWR_BY_RATE + 16));
    // The offsets, a nibble each: CCK from index 4 ... HE from index 0,
    // VHT from 1, HT from 2, OFDM from 3 (`rtw89_phy_set_txpwr_offset_be`).
    // Halved: 0, -1, 1, 2 for HE, VHT, HT, OFDM.
    txpwr.setOffset(io, pst, &st, &c6, 0);
    try std.testing.expectEqual(@as(u32, 0x0000F120), io.r32(r.R_BE_PWR_RATE_OFST_CTRL) & 0xFFFFF0);

    // Limits, 2.4 GHz: bw, nt, rs, bf, regd, ch_idx, v. Channel 6 for
    // ETSI (1): OFDM 20 dBm, MCS 19 dBm; for the world (0): MCS 15 dBm,
    // CCK 16 dBm. A longer entry than is known whose further byte is not
    // zero is passed over; a later entry for an index replaces an
    // earlier.
    const lmt = [_]u8{
        0, 0, 1, 0, 1, 5, 80, 0,
        0, 0, 2, 0, 1, 5, 99, 0,
        0, 0, 2, 0, 1, 5, 76, 0,
        0, 0, 2, 0, 0, 5, 60, 0,
        0, 0, 0, 0, 0, 5, 64, 0,
        0, 0, 2, 0, 2, 5, 40, 1,
        0, 1, 2, 1, 1, 5, 70, 0,
    };
    var t: phy.Tables = .{};
    t.lmt[0] = conf(&lmt, 8);
    st.regd = .{ .alpha2 = .{ 'S', 'E' }, .txpwr_regd = .{ txpwr.REGD_ETSI, txpwr.REGD_ETSI, txpwr.REGD_ETSI } };
    try std.testing.expectEqual(@as(i8, 40), txpwr.readLimit(&st, &t, .g2, 0, 0, txpwr.RS_OFDM, 0, 6));
    try std.testing.expectEqual(@as(i8, 38), txpwr.readLimit(&st, &t, .g2, 0, 0, txpwr.RS_MCS, 0, 6));
    // No rule for ETSI: the world's.
    try std.testing.expectEqual(@as(i8, 32), txpwr.readLimit(&st, &t, .g2, 0, 0, txpwr.RS_CCK, 0, 6));
    // None at all: 0, as Linux's empty table gives.
    try std.testing.expectEqual(@as(i8, 0), txpwr.readLimit(&st, &t, .g2, 0, 0, txpwr.RS_MCS, 0, 7));
    // 80 MHz is no width of 2.4 GHz.
    try std.testing.expectEqual(@as(i8, 0), txpwr.readLimit(&st, &t, .g2, 2, 0, txpwr.RS_MCS, 0, 6));
    // The United Kingdom follows ETSI; FCC (2) has no entry that counts.
    st.regd.txpwr_regd[0] = txpwr.REGD_UK;
    try std.testing.expectEqual(@as(i8, 38), txpwr.readLimit(&st, &t, .g2, 0, 0, txpwr.RS_MCS, 0, 6));
    st.regd.txpwr_regd[0] = 2;
    try std.testing.expectEqual(@as(i8, 30), txpwr.readLimit(&st, &t, .g2, 0, 0, txpwr.RS_MCS, 0, 6));
    st.regd.txpwr_regd[0] = txpwr.REGD_ETSI;

    // The page as the registers take it (`struct rtw89_txpwr_limit_be`):
    // cck_20m, cck_40m, ofdm, mcs_20m[0] each a pair (without and with
    // beamforming) from the first word on; the second antenna count's
    // page 76 bytes after.
    txpwr.setLimit(io, pst, &st, &t, &c6, 0);
    try std.testing.expectEqual(@as(u32, 0x00000020), io.r32(r.R_BE_PWR_LMT));
    try std.testing.expectEqual(@as(u32, 0x00260028), io.r32(r.R_BE_PWR_LMT + 4));
    try std.testing.expectEqual(@as(u32, 0), io.r32(r.R_BE_PWR_LMT + 8));
    // (Two streams, beamformed: 35 half dB in mcs_20m[0][1], byte 7.)
    try std.testing.expectEqual(@as(u32, 0x23000000), io.r32(r.R_BE_PWR_LMT + 76 + 4));
    try std.testing.expectEqual(@as(usize, 76), txpwr.LIMIT_PAGE_SIZE);

    // A 40 MHz channel's 20 MHz halves: channel 6's limit is the upper
    // half's of the channel around 4.
    const c4 = ch.create(4, 6, .g2, .w40);
    const page = txpwr.fillLimit(&st, &t, &c4, 0);
    try std.testing.expectEqual(@as(i8, 38), page.mcs_20m[1][0]);
    try std.testing.expectEqual(@as(i8, 0), page.mcs_20m[0][0]);
    try std.testing.expectEqual(@as(i8, 40), page.ofdm[0]);

    // RU limits, 5 GHz: ru, nt, regd, ch_idx, v. Channel 100 (index 15),
    // RU26 one antenna, ETSI 12 dBm.
    const ru = [_]u8{ 0, 0, 1, 15, 48 };
    t.lmt_ru[1] = conf(&ru, 5);
    const c100 = ch.create(100, 100, .g5, .w20);
    try std.testing.expectEqual(@as(i8, 24), txpwr.readLimitRu(&st, &t, .g5, 0, 0, 100));
    txpwr.setLimitRu(io, pst, &st, &t, &c100, 0);
    try std.testing.expectEqual(@as(u32, 0x18), io.r32(r.R_BE_PWR_RU_LMT));
    try std.testing.expectEqual(@as(u32, 0), io.r32(r.R_BE_PWR_RU_LMT + 80));

    // A value over what the MAC's field holds is cut to its most.
    const big = [_]u8{ 0, 0, 2, 0, 1, 5, 127 };
    t.lmt[0] = conf(&big, 7);
    try std.testing.expectEqual(@as(i8, 63), txpwr.readLimit(&st, &t, .g2, 0, 0, txpwr.RS_MCS, 0, 6));

    // The countries: alpha2, a rule set per band, a map; entries of 9
    // bytes here, as the real file's.
    const regd = [_]u8{
        '0', '0', 0, 0, 0,  0, 0, 0, 0,
        'S', 'E', 1, 1, 1,  0, 0, 0, 0,
        'U', 'S', 2, 2, 2,  0, 0, 0, 0,
        'X', 'X', 1, 4, 99, 0, 0, 0, 0,
    };
    t.regd = &regd;
    t.regd_ent_sz = 9;
    t.regd_num = 4;
    try std.testing.expectEqual([3]u8{ 1, 1, 1 }, txpwr.findRegd(&t, .{ 'S', 'E' }).txpwr_regd);
    // A rule set that is none of Linux's reads as "none" (4).
    try std.testing.expectEqual([3]u8{ 1, 4, 4 }, txpwr.findRegd(&t, .{ 'X', 'X' }).txpwr_regd);
    // A country the table lacks: the world's.
    const unknown = txpwr.findRegd(&t, .{ 'Q', 'Q' });
    try std.testing.expectEqualSlices(u8, "00", &unknown.alpha2);
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, unknown.txpwr_regd);
    // The efuse's country stands against a later one; with none in the
    // efuse the later one is taken.
    txpwr.initRegd(&st, &t, .{ 'S', 'E' });
    try std.testing.expect(st.programmed);
    txpwr.setCountry(&st, &t, .{ 'U', 'S' });
    try std.testing.expectEqualSlices(u8, "SE", &st.regd.alpha2);
    txpwr.initRegd(&st, &t, .{ 0xff, 0xff });
    try std.testing.expect(!st.programmed);
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, st.regd.txpwr_regd);
    txpwr.setCountry(&st, &t, .{ 'U', 'S' });
    try std.testing.expectEqual([3]u8{ 2, 2, 2 }, st.regd.txpwr_regd);

    // Which power table of the file is taken: the board's own over the
    // default's (RFE type 0), whichever comes first.
    try std.testing.expectEqual(@as(u8, 0), phy.Tables.DFLT_RFE_TYPE);
    try base.expectNoViolations(fx.model);
}

/// Linux's arrays for a band's limits, filled from the file's entries as
/// `rtw89_fw_load_txpwr_lmt_*` fills them: [bw][ntx][rs][bf][regd][ch].
const Dense = struct {
    v: []i8,
    chs: usize,

    fn init(c: *const phy.Conf, band: ch.Band) !Dense {
        const chs: usize = switch (band) {
            .g2 => 14,
            .g5 => 53,
            .g6 => 120,
        };
        const bws: usize = switch (band) {
            .g2 => 2,
            .g5 => 4,
            .g6 => 5,
        };
        const v = try gpa.alloc(i8, 5 * 2 * 3 * 2 * 16 * 3 * chs);
        @memset(v, 0);
        const data = c.data.?;
        var i: usize = 0;
        while (i < c.num_ents) : (i += 1) {
            const e = data[i * c.ent_sz ..][0..c.ent_sz];
            const six = band == .g6;
            const reg6: usize = if (six) e[5] else 0;
            const chi: usize = if (six) e[6] else e[5];
            const val: u8 = if (six) e[7] else e[6];
            if (e[0] >= bws or e[1] >= 2 or e[2] >= 3 or e[3] >= 2 or e[4] >= 16 or reg6 >= 3 or chi >= chs) continue;
            v[idx(chs, e[0], e[1], e[2], e[3], e[4], reg6, chi)] = @bitCast(val);
        }
        return .{ .v = v, .chs = chs };
    }

    fn idx(chs: usize, bw: usize, nt: usize, rs: usize, bf: usize, regd: usize, reg6: usize, chi: usize) usize {
        return (((((bw * 2 + nt) * 3 + rs) * 2 + bf) * 16 + regd) * 3 + reg6) * chs + chi;
    }

    /// `rtw89_phy_read_txpwr_limit`, without SAR and antenna gain.
    fn read(dn: *const Dense, bw: usize, nt: usize, rs: usize, bf: usize, regd: usize, chi: usize) i8 {
        var lmt = dn.v[idx(dn.chs, bw, nt, rs, bf, regd, 0, chi)];
        if (lmt == 0) lmt = dn.v[idx(dn.chs, bw, nt, rs, bf, 0, 0, chi)];
        return @min(lmt >> 1, 63);
    }
};

test "rtw89 radio: the real file's power tables read as Linux's arrays would give them" {
    const s0 = try startedReal();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    const d = &fx.driver;
    const rad = &d.radio;
    const t = &rad.tables;
    // The efuse's country is in the file's list; Sweden's rules are
    // ETSI's on every band.
    try std.testing.expectEqualSlices(u8, "SE", &rad.tx.regd.alpha2);
    try std.testing.expectEqual([3]u8{ txpwr.REGD_ETSI, txpwr.REGD_ETSI, txpwr.REGD_ETSI }, rad.tx.regd.txpwr_regd);
    try std.testing.expect(rad.tx.programmed);
    try std.testing.expectEqual([3]u8{ 2, 2, 2 }, txpwr.findRegd(t, .{ 'U', 'S' }).txpwr_regd);

    // Every limit of every band, for ETSI and for a rule set with few
    // entries of its own (Chile's, 10), against the arrays.
    var checked: u32 = 0;
    var nonzero: u32 = 0;
    for ([_]ch.Band{ .g2, .g5, .g6 }) |band| {
        const b = @backingInt(band);
        const before = nonzero;
        const dense = try Dense.init(&t.lmt[b], band);
        defer gpa.free(dense.v);
        var chan: u16 = 1;
        while (chan <= 253) : (chan += 1) {
            const chi = ch.limitIdx(band, @intCast(chan)) orelse continue;
            // (Each index once: the lowest channel that has it.)
            if (chan > 1 and ch.limitIdx(band, @intCast(chan - 1)) == chi) continue;
            for ([_]u8{ txpwr.REGD_ETSI, 10 }) |regd| {
                rad.tx.regd.txpwr_regd[b] = regd;
                for (0..5) |bw| for (0..2) |nt| for (0..3) |rs| for (0..2) |bf| {
                    const want: i8 = if (bw >= dense.v.len) 0 else if ((band == .g2 and bw >= 2) or (band == .g5 and bw >= 4)) 0 else dense.read(bw, nt, rs, bf, regd, chi);
                    const got = txpwr.readLimit(&rad.tx, t, band, @intCast(bw), @intCast(nt), @intCast(rs), @intCast(bf), @intCast(chan));
                    if (want != got) {
                        std.debug.print("band {d} ch {d} regd {d} bw {d} nt {d} rs {d} bf {d}: want {d} got {d}\n", .{ b, chan, regd, bw, nt, rs, bf, want, got });
                        return error.LimitDiffers;
                    }
                    checked += 1;
                    if (got != 0) nonzero += 1;
                };
            }
            rad.tx.regd.txpwr_regd[b] = txpwr.REGD_ETSI;
        }
        // Each band has limits that count.
        try std.testing.expect(nonzero > before + 300);
    }
    try std.testing.expect(checked > 20_000);

    // A channel set writes them: 5 GHz channel 100 at 80 MHz. Each
    // register word is four of the page's bytes.
    var sink: Sink = .{};
    const chan = ch.create(106, 100, .g5, .w80);
    d.setChannel(chan, &sink);
    for (0..2) |ntx| {
        const page = txpwr.fillLimit(&rad.tx, t, &chan, @intCast(ntx));
        const bytes: *const [txpwr.LIMIT_PAGE_SIZE]u8 = @ptrCast(&page);
        var j: usize = 0;
        while (j < txpwr.LIMIT_PAGE_SIZE) : (j += 4) {
            try std.testing.expectEqual(std.mem.readInt(u32, bytes[j..][0..4], .little), d.io.r32(r.R_BE_PWR_LMT + @as(u32, @intCast(ntx * txpwr.LIMIT_PAGE_SIZE + j))));
        }
        // 80 MHz: OFDM by the primary, four 20 MHz and two 40 MHz parts,
        // the whole; all within what Europe allows on the band (30 dBm).
        for ([_]i8{ page.ofdm[0], page.mcs_20m[0][0], page.mcs_20m[3][0], page.mcs_40m[1][0], page.mcs_80m[0][0] }) |v| {
            try std.testing.expect(v > 0 and v <= 60);
        }
        try std.testing.expectEqual(@min(page.mcs_40m[0][0], page.mcs_40m[1][0]), page.mcs_40m_0p5[0]);
        // No CCK on 5 GHz, no 160 MHz part in an 80 MHz channel.
        try std.testing.expectEqual(@as(i8, 0), page.mcs_160m[0][0]);
    }
    // The power by rate: 80 MHz MCS 0 of one stream is in the table.
    try std.testing.expect(txpwr.readByrate(&rad.tx, .g5, 2, .{ .rs = txpwr.RS_MCS, .idx = 0 }) > 0);
    var any: u32 = 0;
    var off: u32 = r.R_BE_PWR_BY_RATE;
    while (off <= r.R_BE_PWR_BY_RATE_END) : (off += 4) any |= d.io.r32(off);
    try std.testing.expect(any != 0);
    // No SAR table: the most (`rtw8922a_set_txpwr_sar_diff`).
    try std.testing.expectEqual(@as(u32, 126), bb(fx, r.R_P0_TXPWRB_BE, r.B_TXPWRB_MAX_BE));
    // This cut's reference is 0 (the first cut's 16 dB), the TSSI's 0x12.
    try std.testing.expectEqual(@as(u32, 0), bb(fx, r.R_TXAGC_REF_DBM_P0, r.B_TXAGC_OFDM_REF_DBM_P0));
    try std.testing.expectEqual(@as(u32, 0x12), bb(fx, r.R_TSSI_K_P0, r.B_TSSI_K_OFDM_P0));
    try std.testing.expectEqual(@as(u32, 0x12), bb(fx, r.R_TSSI_K_P0 + 0x100, r.B_TSSI_K_OFDM_P0));
    try base.expectNoViolations(fx.model);

    // The gains of the band from the gain table: what `rtw8922a_set_gain`
    // writes for 5 GHz's middle part (gain band 2), 80 MHz (the wide
    // set), path A's first LNA gain in 0x406C bits 7:0.
    const g = rad.phy.bb_gain.lna_gain[2][1][0][0];
    try std.testing.expect(g != 0);
    try std.testing.expectEqual(@as(u32, @as(u8, @bitCast(g))), bb(fx, 0x406C, 0xFF));
    try std.testing.expectEqual(@as(u32, @as(u8, @bitCast(rad.phy.bb_gain.lna_gain[2][1][1][0]))), bb(fx, 0x446C, 0xFF));
    try std.testing.expectEqual(@as(u8, 2), phy.gainBand(chan.subband_type));
}

fn ver(minor: u8, sub: u8, idx: u8) fw.Version {
    return .{ .major = 0, .minor = minor, .sub = sub, .idx = idx, .cmd_ver = 0, .hdr_ver = 1 };
}

test "rtw89 radio: the calibration commands' layouts go by the firmware's version" {
    // Linux's table for the chip (`fw_feat_tbl`).
    try std.testing.expectEqual(rfk.Features{ .pre_ntfy = 0, .pre_ntfy_mcc = null, .iqk_v0 = true, .rxdck_v0 = true }, rfk.features(ver(35, 12, 0)));
    try std.testing.expectEqual(rfk.Features{ .pre_ntfy = 0, .pre_ntfy_mcc = null, .iqk_v0 = false, .rxdck_v0 = true }, rfk.features(ver(35, 28, 0)));
    try std.testing.expectEqual(rfk.Features{ .pre_ntfy = 1, .pre_ntfy_mcc = null, .iqk_v0 = false, .rxdck_v0 = true }, rfk.features(ver(35, 31, 0)));
    try std.testing.expectEqual(rfk.Features{ .pre_ntfy = 1, .pre_ntfy_mcc = null, .iqk_v0 = false, .rxdck_v0 = false }, rfk.features(ver(35, 42, 0)));
    try std.testing.expectEqual(rfk.Features{ .pre_ntfy = 2, .pre_ntfy_mcc = 0, .iqk_v0 = false, .rxdck_v0 = false }, rfk.features(ver(35, 80, 3)));
    try std.testing.expectEqual(rfk.Features{ .pre_ntfy = null, .pre_ntfy_mcc = 1, .iqk_v0 = false, .rxdck_v0 = false }, rfk.features(ver(35, 84, 0)));
    try std.testing.expectEqual(rfk.Features{ .pre_ntfy = null, .pre_ntfy_mcc = 1, .iqk_v0 = false, .rxdck_v0 = false }, rfk.features(ver(36, 0, 0)));

    var pst: phy.State = .{ .cv = 1, .rfe_type = 3 };
    pst.rfk_mcc[0] = .{ .ch = .{ 36, 100, 0 }, .band = .{ 1, 1, 0 }, .bw = .{ 0, 2, 0 }, .rf18 = .{ 0x10124, 0x1096A, 0 }, .table_idx = 1 };
    pst.rfk_mcc[1] = .{ .ch = .{ 6, 0, 0 }, .band = .{ 0, 0, 0 }, .bw = .{ 1, 0, 0 }, .rf18 = .{ 0x406, 0, 0 }, .table_idx = 0 };
    var buf: [rfk.PRE_NTFY_V0_SIZE]u8 = undefined;
    const w = struct {
        fn at(b: []const u8, o: usize) u32 {
            return std.mem.readInt(u32, b[o..][0..4], .little);
        }
    }.at;
    // The notice's third layout (`struct rtw89_fw_h2c_rfk_pre_info_v2`):
    // ch[path][tbl] at 0, band[path][tbl] at 24, the mode at 48, each
    // path's current channel at 52 and band at 60, the baseband at 68,
    // 1+1 at 72, each path's current width at 76.
    var b = rfk.preNtfy(&buf, &pst, 2, 0, .{});
    try std.testing.expectEqual(@as(usize, 84), b.len);
    try std.testing.expectEqual(@as(u32, 36), w(b, 0));
    try std.testing.expectEqual(@as(u32, 100), w(b, 4));
    try std.testing.expectEqual(@as(u32, 6), w(b, 12));
    try std.testing.expectEqual(@as(u32, 1), w(b, 24));
    try std.testing.expectEqual(@as(u32, 0x1002), w(b, 48));
    try std.testing.expectEqual(@as(u32, 100), w(b, 52));
    try std.testing.expectEqual(@as(u32, 6), w(b, 56));
    try std.testing.expectEqual(@as(u32, 1), w(b, 60));
    try std.testing.expectEqual(@as(u32, 0), w(b, 64));
    try std.testing.expectEqual(@as(u32, 0), w(b, 68));
    try std.testing.expectEqual(@as(u32, 0), w(b, 72));
    try std.testing.expectEqual(@as(u32, 2), w(b, 76));
    try std.testing.expectEqual(@as(u32, 1), w(b, 80));
    // The second: without the widths. The first: with what the card's
    // registers say, and the board.
    b = rfk.preNtfy(&buf, &pst, 1, 1, .{});
    try std.testing.expectEqual(@as(usize, 76), b.len);
    try std.testing.expectEqual(@as(u32, 1), w(b, 68));
    b = rfk.preNtfy(&buf, &pst, 0, 0, .{ .ktbl_sel0 = 1, .ktbl_sel1 = 2, .rfmod0 = 0x1096A, .rfmod1 = 0x406 });
    try std.testing.expectEqual(@as(usize, 128), b.len);
    try std.testing.expectEqual(@as(u32, 1), w(b, 72));
    try std.testing.expectEqual(@as(u32, 2), w(b, 76));
    try std.testing.expectEqual(@as(u32, 100), w(b, 80));
    try std.testing.expectEqual(@as(u32, 1), w(b, 84));
    try std.testing.expectEqual(@as(u32, 0x406), w(b, 96));
    try std.testing.expectEqual(@as(u32, 3), w(b, 104));
    // The channels' RF words, first layout: tbl_18[tbl][path] at 0,
    // cur_18[path] at 24, the mode at 32.
    b = rfk.preNtfyMcc(&buf, &pst, 0, 0);
    try std.testing.expectEqual(@as(usize, 36), b.len);
    try std.testing.expectEqual(@as(u32, 0x10124), w(b, 0));
    try std.testing.expectEqual(@as(u32, 0x406), w(b, 4));
    try std.testing.expectEqual(@as(u32, 0x1096A), w(b, 8));
    try std.testing.expectEqual(@as(u32, 0x1096A), w(b, 24));
    try std.testing.expectEqual(@as(u32, 0x406), w(b, 28));
    try std.testing.expectEqual(@as(u32, 0x1002), w(b, 32));
    // The second: one list (the first path's), each path's choice in it,
    // the baseband's own index at 29.
    b = rfk.preNtfyMcc(&buf, &pst, 1, 0);
    try std.testing.expectEqual(@as(usize, 30), b.len);
    try std.testing.expectEqual(@as(u32, 0x1096A), w(b, 4));
    try std.testing.expectEqual(@as(u32, 0x1096A), w(b, 12));
    try std.testing.expectEqual(@as(u32, 0x10124), w(b, 16));
    try std.testing.expectEqual(@as(u8, 0), b[28]);
    try std.testing.expectEqual(@as(u8, 1), b[29]);

    // The others, on 80 MHz around 106.
    const c = ch.create(106, 100, .g5, .w80);
    var st: rfk.State = .{};
    st.feat = rfk.features(ver(35, 80, 3));
    var small: [9]u8 = undefined;
    // IQK: len, ktype 0, phy, the paths, band, width, channel, cut.
    try std.testing.expectEqualSlices(u8, &.{ 8, 0, 0, 3, 1, 2, 106, 1 }, rfk.iqkCmd(&small, &pst, &st, &c, 0));
    // DPK: len, phy, enable, both paths, band, width, channel, no debug.
    try std.testing.expectEqualSlices(u8, &.{ 8, 0, 1, 3, 1, 2, 106, 0 }, rfk.dpkCmd(&small, &c, 0));
    // TXGAPK: len, ktype 2, phy, both paths, band, width, channel, cut.
    try std.testing.expectEqualSlices(u8, &.{ 8, 2, 0, 3, 1, 2, 106, 1 }, rfk.txgapkCmd(&small, &pst, &c, 0));
    try std.testing.expectEqualSlices(u8, &.{ 3, 1, 0 }, rfk.dackCmd(&small, 1));
    // RX DCK: with whether it is a channel's, in the later layout.
    try std.testing.expectEqualSlices(u8, &.{ 9, 0, 0, 3, 1, 2, 106, 0, 1 }, rfk.rxdckCmd(&small, &st, &c, 0, true));
    st.feat = rfk.features(ver(35, 30, 0));
    try std.testing.expectEqualSlices(u8, &.{ 8, 0, 0, 3, 1, 2, 106, 0 }, rfk.rxdckCmd(&small, &st, &c, 0, true));
    st.feat = rfk.features(ver(35, 12, 0));
    // The first IQK layout: the baseband and DBCC, a word each.
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0, 0 }, rfk.iqkCmd(&small, &pst, &st, &c, 0));
}

test "rtw89 radio: the power detector's command from the efuse and the tracking tables" {
    var st: rfk.State = .{};
    var blk: [0x240]u8 = @splat(0xff);
    // Path A: CCK groups 1..6, 2.4 GHz MCS groups 11..15, 5 GHz 21..34;
    // path B the same plus 0x40; thermal 0x30 and none.
    for (0..2) |p| {
        const o: usize = if (p == 0) 0x10 else 0x3A;
        const add: u8 = if (p == 0) 0 else 0x40;
        for (0..6) |i| blk[o + i] = @intCast(1 + i + add);
        for (0..5) |i| blk[o + 6 + i] = @intCast(11 + i + add);
        for (0..14) |i| blk[o + 18 + i] = @intCast(21 + i + add);
    }
    for (0..32) |i| blk[0x100 + i] = @intCast(0x80 + i);
    blk[0xD0] = 0x30;
    st.tssi = rfk.parseEfuseTssi(&blk);
    try std.testing.expectEqual([2]u8{ 0x30, 0xff }, st.tssi.thermal);
    try std.testing.expectEqual(@as(i8, 6), st.tssi.cck[0][5]);
    try std.testing.expectEqual(@as(i8, 34), st.tssi.mcs[0][18]);
    try std.testing.expectEqual(@as(i8, -128), st.tssi.mcs_6g[0][0]);
    // A block too short for the fields: nothing taken.
    try std.testing.expectEqual([2]u8{ 0xff, 0xff }, rfk.parseEfuseTssi(blk[0..0x100]).thermal);

    // Tracking tables: all 16, each row its table's number times 16 plus
    // the row's place, rising by one a step.
    var trk: [(4 * 4 + 4 * 3 + 8) * 30]u8 = undefined;
    for (0..trk.len / 30) |row| for (0..30) |i| {
        trk[row * 30 + i] = @intCast((row + i) & 0x7f);
    };
    var t: phy.Tables = .{ .trk = &trk, .trk_bitmap = 0xffff };
    // 6 GHz tables have four rows, 5 GHz three, 2.4 GHz one.
    try std.testing.expectEqual(@as(i8, 0), rfk.trkRow(&t, 0, 0).?[0]);
    try std.testing.expectEqual(@as(i8, 4 + 3), rfk.trkRow(&t, 1, 0).?[3]);
    try std.testing.expectEqual(@as(i8, 16), rfk.trkRow(&t, 4, 0).?[0]);
    try std.testing.expectEqual(@as(i8, 16 + 3 * 3 + 2), rfk.trkRow(&t, 7, 2).?[0]);
    try std.testing.expectEqual(@as(i8, 28 + 3), rfk.trkRow(&t, 11, 0).?[0]);
    try std.testing.expect(rfk.trkRow(&t, 11, 1) == null);
    try std.testing.expect(rfk.trkRow(&t, 16, 0) == null);

    const pst: phy.State = .{ .cv = 1, .rfe_type = 3 };
    var buf: [rfk.TSSI_SIZE]u8 = undefined;
    // 2.4 GHz channel 6: CCK group 2 (the third), MCS group 2.
    var c = ch.create(6, 6, .g2, .w20);
    var b = rfk.tssiCmd(&buf, &pst, &st, &t, &c, 0, rfk.TSSI_NORMAL);
    try std.testing.expectEqual(@as(usize, 300), b.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x2C, 0x01, 0, 6, 0, 0, 1, 1 }, b[0..8]);
    // (`curr_tssi_cck_de` 0 on this chip, the 20 and 40 MHz ones the
    // efuse's, then the efuse's own.)
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 3, 0x43, 3, 0x43, 3, 0x43 }, b[8..16]);
    // (OFDM: 0, then five widths the efuse's, then the efuse's own.)
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 13, 0x4D, 13, 0x4D, 13, 0x4D, 13, 0x4D, 13, 0x4D, 13, 0x4D }, b[16..30]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0 }, b[38..40]);
    // Path A has a thermal value: its table from 2GA_P (table 11, row
    // 31) upward and 2GA_N (table 10, row 30) downward from its second
    // step, negated, each word's bytes turned round. Path B has none:
    // 0x38 and an empty table.
    try std.testing.expectEqualSlices(u8, &.{ 0x30, 0x38 }, b[40..42]);
    try std.testing.expectEqualSlices(u8, &.{ 34, 33, 32, 31 }, b[42..46]);
    // (Steps 28..31: the table's last two values, then its last again.)
    try std.testing.expectEqualSlices(u8, &.{ 60, 60, 60, 59 }, b[42 + 28 ..][0..4]);
    // (The top word: steps 124..127 are down steps 4, 3, 2, 1: -(30+i).)
    try std.testing.expectEqualSlices(u8, &.{ @bitCast(@as(i8, -31)), @bitCast(@as(i8, -32)), @bitCast(@as(i8, -33)), @bitCast(@as(i8, -34)) }, b[42 + 124 ..][0..4]);
    for (b[42 + 128 ..][0..128]) |x| try std.testing.expectEqual(@as(u8, 0), x);
    try std.testing.expectEqual(rfk.TSSI_NORMAL, b[298]);
    try std.testing.expectEqual(@as(u8, 3), b[299]);

    // 5 GHz channel 42 is between groups 5 and 6 of the MCS values:
    // their mean, (21 + 22) / 2 = 21. Channel 100 (group 9): 25.
    c = ch.create(42, 36, .g5, .w80);
    try std.testing.expectEqual(@as(i8, 21), rfk.ofdmDe(&st.tssi, &c, 0));
    c = ch.create(100, 100, .g5, .w20);
    try std.testing.expectEqual(@as(i8, 25), rfk.ofdmDe(&st.tssi, &c, 0));
    b = rfk.tssiCmd(&buf, &pst, &st, &t, &c, 0, rfk.TSSI_SCAN);
    // 5 GHz's second part: row 1 of 5GA_P (table 7): 16 + 9 + 1 = 26.
    try std.testing.expectEqualSlices(u8, &.{ 29, 28, 27, 26 }, b[42..46]);
    try std.testing.expectEqual(rfk.TSSI_SCAN, b[298]);
    // 6 GHz channel 7 is between groups 0 and 1: the mean of -128 and
    // -127, which C rounds toward zero.
    c = ch.create(7, 7, .g6, .w20);
    try std.testing.expectEqual(@as(i8, -127), rfk.ofdmDe(&st.tssi, &c, 0));
    c = ch.create(253, 253, .g6, .w20);
    try std.testing.expectEqual(@as(i8, -128 + 31), rfk.ofdmDe(&st.tssi, &c, 0));
    // No tracking tables at all: as with no thermal value.
    t = .{};
    b = rfk.tssiCmd(&buf, &pst, &st, &t, &c, 0, rfk.TSSI_NORMAL);
    try std.testing.expectEqualSlices(u8, &.{ 0x38, 0x38 }, b[40..42]);
}

const Sent = struct { class: u32, func: u32, len: usize };

fn expectCmds(m: *Model, want: []const Sent) !void {
    const got = m.radio.cmds.items;
    if (got.len != want.len) {
        for (got) |g| std.debug.print("sent class {x} func {x} len {d}\n", .{ g.class, g.func, g.body.len });
    }
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try std.testing.expectEqual(w.class, @as(u32, g.class));
        try std.testing.expectEqual(w.func, @as(u32, g.func));
        try std.testing.expectEqual(w.len, g.body.len);
    }
}

fn clearCmds(m: *Model) void {
    for (m.radio.cmds.items) |c| gpa.free(c.body);
    m.radio.cmds.clearRetainingCapacity();
}

test "rtw89 radio: a channel's calibrations in Linux's order, each waited for; one that fails or never answers" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    const m = fx.model;
    const d = &fx.driver;
    var sink: Sink = .{};
    const RFK = phy.H2C_CL_OUTSRC_RF_FW_RFK;
    const NTF = phy.H2C_CL_OUTSRC_RF_FW_NOTIFY;

    // The start's (`rtw8922a_rfk_init_late`), for firmware 0.35.80, for
    // each baseband: the notice and the channels' RF words, the DACs,
    // the receivers' DC offset (not a channel's).
    try expectCmds(m, &[_]Sent{
        .{ .class = RFK, .func = rfk.H2C_FUNC_RFK_PRE_NOTIFY, .len = 84 },
        .{ .class = NTF, .func = rfk.H2C_FUNC_OUTSRC_RF_MCC_INFO, .len = 36 },
        .{ .class = RFK, .func = rfk.H2C_FUNC_RFK_DACK_OFFLOAD, .len = 3 },
        .{ .class = RFK, .func = rfk.H2C_FUNC_RFK_RXDCK_OFFLOAD, .len = 9 },
        .{ .class = RFK, .func = rfk.H2C_FUNC_RFK_PRE_NOTIFY, .len = 84 },
        .{ .class = NTF, .func = rfk.H2C_FUNC_OUTSRC_RF_MCC_INFO, .len = 36 },
        .{ .class = RFK, .func = rfk.H2C_FUNC_RFK_DACK_OFFLOAD, .len = 3 },
        .{ .class = RFK, .func = rfk.H2C_FUNC_RFK_RXDCK_OFFLOAD, .len = 9 },
    });
    try std.testing.expectEqual(@as(u8, 0), m.radio.cmds.items[3].body[8]);
    try std.testing.expectEqual(@as(u8, 0), m.radio.cmds.items[7].body[8]);
    clearCmds(m);

    // No channel set: nothing to calibrate.
    try std.testing.expect(!d.calibrate(&sink));
    const chan = ch.create(106, 100, .g5, .w80);
    d.setChannel(chan, &sink);
    clearCmds(m);
    d.io.w32(r.R_BE_CTN_DRV_TXEN, r.B_BE_CTN_TXEN_ALL_MASK);
    const tx_en = d.io.r32(r.R_BE_CTN_DRV_TXEN);
    const c2h_before = d.stats.c2h;

    // `rtw8922a_rfk_channel`: the notice, TX gap, IQ, the power
    // detector, the predistortion, the receivers' DC offset.
    const w0 = m.writes.items.len;
    try std.testing.expect(d.calibrate(&sink));
    const want = [_]Sent{
        .{ .class = RFK, .func = rfk.H2C_FUNC_RFK_PRE_NOTIFY, .len = 84 },
        .{ .class = NTF, .func = rfk.H2C_FUNC_OUTSRC_RF_MCC_INFO, .len = 36 },
        .{ .class = RFK, .func = rfk.H2C_FUNC_RFK_TXGAPK_OFFLOAD, .len = 8 },
        .{ .class = RFK, .func = rfk.H2C_FUNC_RFK_IQK_OFFLOAD, .len = 8 },
        .{ .class = RFK, .func = rfk.H2C_FUNC_RFK_TSSI_OFFLOAD, .len = 300 },
        .{ .class = RFK, .func = rfk.H2C_FUNC_RFK_DPK_OFFLOAD, .len = 8 },
        .{ .class = RFK, .func = rfk.H2C_FUNC_RFK_RXDCK_OFFLOAD, .len = 9 },
    };
    try expectCmds(m, &want);
    const cmds = m.radio.cmds.items;
    // The notice names the channel the tables are for; the IQK the
    // channel and the first baseband's one path (both basebands in use);
    // the detector's the normal mode; the DC offset a channel's.
    try std.testing.expectEqual(@as(u32, 106), std.mem.readInt(u32, cmds[0].body[52..56], .little));
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, cmds[0].body[76..80], .little));
    try std.testing.expectEqual(@as(u32, 0x1096A), std.mem.readInt(u32, cmds[1].body[24..28], .little));
    try std.testing.expectEqualSlices(u8, &.{ 8, 0, 0, 1, 1, 2, 106, 1 }, cmds[3].body);
    try std.testing.expectEqual(rfk.TSSI_NORMAL, cmds[4].body[298]);
    try std.testing.expectEqual(@as(u8, 1), cmds[6].body[8]);
    for ([_]rfk.Kind{ .pre_ntfy, .txgapk, .iqk, .tssi, .dpk, .rx_dck }) |k| {
        try std.testing.expectEqual(rfk.Result.ok, d.radio.rfk.results[@backingInt(k)]);
    }
    try std.testing.expectEqual(c2h_before + 6, d.stats.c2h);
    // Transmission was held meanwhile and is back.
    try std.testing.expectEqual(@as(u32, 0), m.writes.items[w0].value & r.B_BE_CTN_TXEN_ALL_MASK);
    try std.testing.expectEqual(r.R_BE_CTN_DRV_TXEN, m.writes.items[w0].off);
    try std.testing.expectEqual(tx_en, d.io.r32(r.R_BE_CTN_DRV_TXEN));
    clearCmds(m);

    // One the firmware reports as failed: noted, the rest still run.
    m.radio.rfk_state[rfk.H2C_FUNC_RFK_IQK_OFFLOAD] = rfk.STATE_FAIL;
    try std.testing.expect(d.calibrate(&sink));
    try expectCmds(m, &want);
    try std.testing.expectEqual(rfk.Result.failed, d.radio.rfk.results[@backingInt(rfk.Kind.iqk)]);
    try std.testing.expectEqual(rfk.Result.ok, d.radio.rfk.results[@backingInt(rfk.Kind.dpk)]);
    m.radio.rfk_state[rfk.H2C_FUNC_RFK_IQK_OFFLOAD] = rfk.STATE_OK;
    clearCmds(m);

    // One that never answers: waited for as long as Linux waits (84 ms
    // for the IQK), then the next; the others' answers still taken.
    m.radio.rfk_state[rfk.H2C_FUNC_RFK_IQK_OFFLOAD] = null;
    var t0 = m.now;
    try std.testing.expect(d.calibrate(&sink));
    try expectCmds(m, &want);
    try std.testing.expectEqual(rfk.Result.timeout, d.radio.rfk.results[@backingInt(rfk.Kind.iqk)]);
    try std.testing.expectEqual(rfk.Result.ok, d.radio.rfk.results[@backingInt(rfk.Kind.txgapk)]);
    try std.testing.expectEqual(rfk.Result.ok, d.radio.rfk.results[@backingInt(rfk.Kind.tssi)]);
    try std.testing.expectEqual(rfk.Result.ok, d.radio.rfk.results[@backingInt(rfk.Kind.rx_dck)]);
    try std.testing.expect(m.now - t0 >= 84_000 and m.now - t0 < 2 * 84_000);
    try std.testing.expectEqual(tx_en, d.io.r32(r.R_BE_CTN_DRV_TXEN));
    clearCmds(m);

    // None answers (the firmware hung): every wait runs out, 5 + 54 + 84
    // + 20 + 34 + 32 ms, and the driver goes on. The notice unanswered:
    // the channels' RF words are not sent (Linux returns there).
    m.radio.rfk_state = @splat(null);
    t0 = m.now;
    try std.testing.expect(d.calibrate(&sink));
    try expectCmds(m, &.{ want[0], want[2], want[3], want[4], want[5], want[6] });
    for ([_]rfk.Kind{ .pre_ntfy, .txgapk, .iqk, .tssi, .dpk, .rx_dck }) |k| {
        try std.testing.expectEqual(rfk.Result.timeout, d.radio.rfk.results[@backingInt(k)]);
    }
    try std.testing.expect(m.now - t0 >= 229_000 and m.now - t0 < 2 * 229_000);
    try std.testing.expectEqual(tx_en, d.io.r32(r.R_BE_CTN_DRV_TXEN));
    clearCmds(m);

    // A firmware from 0.35.84 on takes no notice before a calibration,
    // only the channels' RF words in their second layout.
    m.radio.rfk_state = @splat(rfk.STATE_OK);
    d.radio.rfk.feat = rfk.features(ver(35, 90, 0));
    try std.testing.expect(d.calibrate(&sink));
    try expectCmds(m, &.{
        .{ .class = NTF, .func = rfk.H2C_FUNC_OUTSRC_RF_MCC_INFO, .len = 30 },
        want[2],
        want[3],
        want[4],
        want[5],
        want[6],
    });
    clearCmds(m);

    // An old one: the notice's first layout (which reads the card), the
    // first IQK (baseband 0, DBCC on) and RX DCK layouts, no RF words.
    d.radio.rfk.feat = rfk.features(ver(35, 12, 0));
    try std.testing.expect(d.calibrate(&sink));
    try expectCmds(m, &.{
        .{ .class = RFK, .func = rfk.H2C_FUNC_RFK_PRE_NOTIFY, .len = 128 },
        want[2],
        want[3],
        want[4],
        want[5],
        .{ .class = RFK, .func = rfk.H2C_FUNC_RFK_RXDCK_OFFLOAD, .len = 8 },
    });
    try std.testing.expectEqual(@as(u32, 0x1096A), std.mem.readInt(u32, m.radio.cmds.items[0].body[92..96], .little));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 1, 0, 0, 0 }, m.radio.cmds.items[2].body);
    try base.expectNoViolations(m);
    try std.testing.expectEqual(@as(u32, 0), d.io.refused);
}

test "rtw89 radio: a start whose firmware answers no calibration still ends, each wait run out" {
    const file = try base.buildFile();
    defer gpa.free(file);
    const fx = try base.Fixture.init();
    defer fx.deinit();
    base.fillEfuse(fx.model);
    fx.model.radio.rfk_state = @splat(null);
    fx.model.radio.nctl_dead = true;
    try fx.driver.start(file);
    const rad = &fx.driver.radio;
    try std.testing.expect(rad.ready);
    try std.testing.expectEqual(rfk.Result.timeout, rad.rfk.results[@backingInt(rfk.Kind.pre_ntfy)]);
    try std.testing.expectEqual(rfk.Result.timeout, rad.rfk.results[@backingInt(rfk.Kind.dack)]);
    try std.testing.expectEqual(rfk.Result.timeout, rad.rfk.results[@backingInt(rfk.Kind.rx_dck)]);
    // The calibration engine's check did not answer either: counted
    // (Linux warns), its table still written.
    try std.testing.expectEqual(@as(u32, 1), rad.phy.table_faults);
    try base.expectNoViolations(fx.model);
}

/// A PPDU status packet: `users` MAC user words, the PLCP's bytes, then
/// the PHY status of `ies`.
fn ppduPkt(out: []u8, users: []const u32, plcp: usize, rx_cnt: bool, hdr: [2]u32, ies: []const u8) []u8 {
    @memset(out, 0);
    var w0: u32 = @intCast(users.len);
    w0 |= @as(u32, @intCast(plcp / 8)) << 16;
    if (rx_cnt) w0 |= 1 << 29;
    std.mem.writeInt(u32, out[0..4], w0, .little);
    var at: usize = 8;
    for (users) |u| {
        std.mem.writeInt(u32, out[at..][0..4], u, .little);
        at += 4;
    }
    if (users.len & 1 != 0) at += 4;
    if (rx_cnt) at += 128;
    at += plcp;
    // The header: the kind's map, valid, the length in 8 bytes.
    const h0 = hdr[0] | 1 << 7 | @as(u32, @intCast(ies.len / 8)) << 8;
    std.mem.writeInt(u32, out[at..][0..4], h0, .little);
    std.mem.writeInt(u32, out[at + 4 ..][0..4], hdr[1], .little);
    @memcpy(out[at + 8 ..][0..ies.len], ies);
    return out[0 .. at + 8 + ies.len];
}

fn ie(comptime len: usize, words: []const [2]u32) [len]u8 {
    var out: [len]u8 = @splat(0);
    for (words) |w| std.mem.writeInt(u32, out[w[0] * 4 ..][0..4], w[1], .little);
    return out;
}

test "rtw89 radio: a PPDU's status gives the signal as Linux reads it" {
    var buf: [512]u8 = undefined;
    // An OFDM frame to us at 80 MHz: element 1 (40 bytes) with the
    // channel in bits 23:16 of its first word, the mean signal in 15:8,
    // the paths in 31:28; the width's index in the top of word 5, each
    // path's signal in word 8 (11:4 and 23:16).
    const ie01 = ie(40, &.{
        .{ 0, 1 | 3 << 28 | 0x30 << 16 | 100 << 8 },
        .{ 2, 25 },
        .{ 5, 4 << 29 },
        .{ 8, 90 << 4 | 80 << 16 },
    });
    // The header: an HE frame's map (14), the mean 60 and the paths' 61
    // and 62 as the header has them (replaced by the element's).
    var pkt = ppduPkt(&buf, &.{ 0, 1 | 1 << 1 | 5 << 8 }, 16, true, .{ 14 | 60 << 24, 61 | 62 << 8 }, &ie01);
    var p = ppdu.parse(pkt, .{ .to_self = true, .data_rate = 0x180, .mac_id = 9 }).?;
    try std.testing.expect(p.valid);
    // The station is the first user's the MAC marks valid, not the
    // descriptor's.
    try std.testing.expectEqual(@as(u8, 5), p.mac_id);
    try std.testing.expect(p.has_data and !p.has_bcn);
    try std.testing.expectEqual(@as(u8, 0x30), p.chan_idx);
    try std.testing.expectEqual(@as(u8, 100), p.rssi_avg);
    // 80 MHz adds 12 to each path's (`rtw8922a_convert_rpl_to_rssi`).
    try std.testing.expectEqual([2]u8{ 102, 92 }, p.rssi);
    try std.testing.expectEqual(@as(?u8, 25), p.snr);
    // The stronger path's, in half dB above -110 dBm: 102 / 2 - 110.
    try std.testing.expectEqual(@as(i8, -59), p.signalDbm());
    try std.testing.expectEqual(@as(i8, -60), p.avgDbm());

    // The same not to us: only the channel is taken, the paths' signal
    // is none.
    p = ppdu.parse(pkt, .{ .to_self = false, .data_rate = 0x180 }).?;
    try std.testing.expect(p.valid);
    try std.testing.expectEqual(@as(u8, 0x30), p.chan_idx);
    try std.testing.expectEqual([2]u8{ 0, 0 }, p.rssi);
    try std.testing.expectEqual(@as(?u8, null), p.snr);

    // One path only received: the other's is none.
    var one = ie01;
    std.mem.writeInt(u32, one[0..4], 1 | 1 << 28 | 0x30 << 16 | 100 << 8, .little);
    pkt = ppduPkt(&buf, &.{}, 0, false, .{ 14, 0 }, &one);
    p = ppdu.parse(pkt, .{ .to_self = true, .data_rate = 0x180 }).?;
    try std.testing.expectEqual([2]u8{ 102, 0 }, p.rssi);

    // A CCK frame: element 0 (32 bytes), the mean in bits 15:7 of its
    // first word and each path's in word 4, all in quarter dB (halved);
    // the paths in the top of word 3.
    const ie00 = ie(32, &.{ .{ 0, 0 | 150 << 7 }, .{ 3, 3 << 28 }, .{ 4, 140 | 130 << 9 } });
    pkt = ppduPkt(&buf, &.{1 | 1 << 4 | 2 << 8}, 0, false, .{ 11, 0 }, &ie00);
    p = ppdu.parse(pkt, .{ .to_self = true, .data_rate = 0 }).?;
    try std.testing.expect(p.valid and p.has_bcn);
    try std.testing.expectEqual(@as(u8, 2), p.mac_id);
    try std.testing.expectEqual(@as(u8, 75), p.rssi_avg);
    try std.testing.expectEqual([2]u8{ 70, 65 }, p.rssi);
    try std.testing.expectEqual(@as(i8, -75), p.signalDbm());

    // Elements of other kinds are stepped over by their lengths: a
    // fixed one (element 4, 8 bytes), one that says its own (element 8,
    // 3 * 8 bytes), then the OFDM one.
    var several: [8 + 24 + 40]u8 = @splat(0);
    std.mem.writeInt(u32, several[0..4], 4, .little);
    std.mem.writeInt(u32, several[8..12], 8 | 3 << 5, .little);
    @memcpy(several[32..], &ie01);
    pkt = ppduPkt(&buf, &.{}, 0, false, .{ 14, 0 }, &several);
    p = ppdu.parse(pkt, .{ .to_self = true, .data_rate = 0x180 }).?;
    try std.testing.expect(p.valid);
    try std.testing.expectEqual([2]u8{ 102, 92 }, p.rssi);

    // What Linux does not take. The MAC marks it invalid.
    pkt = ppduPkt(&buf, &.{}, 0, false, .{ 14, 0 }, &ie01);
    pkt[3] |= 1 << 3;
    try std.testing.expect(ppdu.parse(pkt, .{ .to_self = true, .data_rate = 0x180 }) == null);
    pkt[3] &= ~@as(u8, 1 << 3);
    // More users than the chip has.
    pkt[0] = 17;
    try std.testing.expect(ppdu.parse(pkt, .{ .to_self = true }) == null);
    pkt[0] = 0;
    // The PHY status not valid, or its length not what is there.
    pkt[8] &= ~@as(u8, 1 << 7);
    try std.testing.expect(ppdu.parse(pkt, .{ .to_self = true }) == null);
    pkt[8] |= 1 << 7;
    try std.testing.expect(ppdu.parse(pkt[0 .. pkt.len - 8], .{ .to_self = true }) == null);
    // The PLCP said longer than the packet.
    pkt[2] = 0xff;
    try std.testing.expect(ppdu.parse(pkt, .{ .to_self = true }) == null);
    pkt[2] = 0;
    try std.testing.expect(ppdu.parse(pkt[0..4], .{}) == null);
    // A status that is not a frame's (a map below CCK's): the header's
    // values only, not gone through.
    pkt = ppduPkt(&buf, &.{}, 0, false, .{ 10 | 60 << 24, 61 | 62 << 8 }, &ie01);
    p = ppdu.parse(pkt, .{ .to_self = true, .data_rate = 0x180 }).?;
    try std.testing.expect(!p.valid);
    try std.testing.expectEqual([2]u8{ 61, 62 }, p.rssi);
    // An element that says it is longer than what is left, or of no
    // length: the same.
    var bad: [16]u8 = @splat(0);
    std.mem.writeInt(u32, bad[0..4], 8 | 5 << 5, .little);
    pkt = ppduPkt(&buf, &.{}, 0, false, .{ 14 | 60 << 24, 0 }, &bad);
    try std.testing.expect(!ppdu.parse(pkt, .{ .to_self = true }).?.valid);
    std.mem.writeInt(u32, bad[0..4], 23, .little);
    pkt = ppduPkt(&buf, &.{}, 0, false, .{ 14, 0 }, &bad);
    try std.testing.expect(!ppdu.parse(pkt, .{ .to_self = true }).?.valid);
    // An OFDM element cut short of its 40 bytes.
    pkt = ppduPkt(&buf, &.{}, 0, false, .{ 14, 0 }, ie01[0..32]);
    try std.testing.expect(!ppdu.parse(pkt, .{ .to_self = true, .data_rate = 0x180 }).?.valid);

    // A frame's own report in its descriptor: quarter dB above -110 dBm
    // (`rtw8922a_phy_rpt_to_rssi`), none when it is 0 or 1 or over range.
    try std.testing.expectEqual(@as(?i8, -40), ppdu.phyRptToDbm(280));
    try std.testing.expectEqual(@as(?i8, -40), ppdu.phyRptToDbm(283));
    try std.testing.expectEqual(@as(?i8, 0), ppdu.phyRptToDbm(443));
    try std.testing.expectEqual(@as(?i8, null), ppdu.phyRptToDbm(444));
    try std.testing.expectEqual(@as(?i8, null), ppdu.phyRptToDbm(1));
    try std.testing.expectEqual(@as(?i8, -110), ppdu.phyRptToDbm(2));
}

test "rtw89 radio: a PPDU's status gives the frequency offset, counted to its station" {
    var buf: [512]u8 = undefined;
    // An OFDM frame to us: the frequency domain's offset in bits 19:8 of
    // element 1's second word, 12 bits signed (`sign_extend32(t, 11)`).
    const cases = [_]struct { raw: u32, cfo: i16 }{
        .{ .raw = 0xFF6, .cfo = -10 },
        .{ .raw = 0x7FF, .cfo = 2047 },
        .{ .raw = 0x800, .cfo = -2048 },
        .{ .raw = 0x0C8, .cfo = 200 },
    };
    for (cases) |c| {
        const e = ie(40, &.{ .{ 0, 1 | 3 << 28 | 100 << 8 }, .{ 1, c.raw << 8 | 0xAB | 0x5 << 20 } });
        const pkt = ppduPkt(&buf, &.{ 1 | 5 << 8, 0 }, 0, false, .{ 14, 0 }, &e);
        const p = ppdu.parse(pkt, .{ .to_self = true, .data_rate = 0x180 }).?;
        try std.testing.expectEqual(@as(?i16, c.cfo), p.cfo);
    }
    const e = ie(40, &.{ .{ 0, 1 | 3 << 28 | 100 << 8 }, .{ 1, 0xFF6 << 8 } });
    // Not to us, or a CCK rate: no offset (Linux returns before it).
    var pkt = ppduPkt(&buf, &.{ 1 | 5 << 8, 0 }, 0, false, .{ 14, 0 }, &e);
    try std.testing.expectEqual(@as(?i16, null), ppdu.parse(pkt, .{ .to_self = false, .data_rate = 0x180 }).?.cfo);
    try std.testing.expectEqual(@as(?i16, null), ppdu.parse(pkt, .{ .to_self = true, .data_rate = 0x3 }).?.cfo);
    // The element cut short: not read, no offset.
    const short = ppduPkt(&buf, &.{ 1 | 5 << 8, 0 }, 0, false, .{ 14, 0 }, e[0..32]);
    if (ppdu.parse(short, .{ .to_self = true, .data_rate = 0x180 })) |p| try std.testing.expectEqual(@as(?i16, null), p.cfo);

    // Through the radio: summed to the station of the MAC's first valid
    // user (`rtw89_phy_cfo_parse`); a MAC ID beyond the table's 64 only
    // counted as out of range.
    var rad: radio.Radio = .{};
    pkt = ppduPkt(&buf, &.{ 1 | 5 << 8, 0 }, 0, false, .{ 14, 0 }, &e);
    _ = radio.onPpdu(&rad, pkt, .{ .to_self = true, .data_rate = 0x180 }).?;
    _ = radio.onPpdu(&rad, pkt, .{ .to_self = true, .data_rate = 0x180 }).?;
    try std.testing.expectEqual(@as(i32, -20), rad.dm.cfo.cfo_tail[5]);
    try std.testing.expectEqual(@as(u16, 2), rad.dm.cfo.cfo_cnt[5]);
    try std.testing.expectEqual(@as(u32, 2), rad.dm.cfo.packet_count);
    pkt = ppduPkt(&buf, &.{ 1 | 70 << 8, 0 }, 0, false, .{ 14, 0 }, &e);
    _ = radio.onPpdu(&rad, pkt, .{ .to_self = true, .data_rate = 0x180 }).?;
    try std.testing.expectEqual(@as(u32, 2), rad.dm.cfo.packet_count);
    try std.testing.expectEqual(@as(u32, 1), rad.dm.cfo.out_of_range);
    // Each path's mean kept beside the station's (`rtwsta_link->rssi`):
    // the first frame whole, then a sixteenth of each.
    const pe = ie(40, &.{ .{ 0, 1 | 3 << 28 | 100 << 8 }, .{ 8, 90 << 4 | 80 << 16 } });
    rad = .{};
    pkt = ppduPkt(&buf, &.{ 1 | 5 << 8, 0 }, 0, false, .{ 14, 0 }, &pe);
    _ = radio.onPpdu(&rad, pkt, .{ .to_self = true, .data_rate = 0x180 }).?;
    try std.testing.expectEqual([2]u8{ 90, 80 }, rad.signal.pathRaw());
    try std.testing.expectEqual(@as(u8, 100), rad.signal.avgRaw());
    const pe2 = ie(40, &.{ .{ 0, 1 | 3 << 28 | 116 << 8 }, .{ 8, 106 << 4 | 96 << 16 } });
    pkt = ppduPkt(&buf, &.{ 1 | 5 << 8, 0 }, 0, false, .{ 14, 0 }, &pe2);
    _ = radio.onPpdu(&rad, pkt, .{ .to_self = true, .data_rate = 0x180 }).?;
    // (90 * 1024 * 15 + 106 * 1024) / 16 / 1024 = 91.
    try std.testing.expectEqual([2]u8{ 91, 81 }, rad.signal.pathRaw());
    try std.testing.expectEqual(@as(u8, 101), rad.signal.avgRaw());
}

test "rtw89 radio: no PPDU status, whatever it says, is read past its end" {
    var prng = std.Random.DefaultPrng.init(0x8922);
    const rnd = prng.random();
    var taken: u32 = 0;
    var gone_through: u32 = 0;
    // A real one to start from.
    var seed_buf: [512]u8 = undefined;
    const ie01 = ie(40, &.{ .{ 0, 1 | 3 << 28 | 0x30 << 16 | 100 << 8 }, .{ 8, 90 << 4 | 80 << 16 } });
    const ie00 = ie(32, &.{ .{ 0, 150 << 7 }, .{ 4, 140 | 130 << 9 } });
    var both: [72]u8 = undefined;
    @memcpy(both[0..32], &ie00);
    @memcpy(both[32..], &ie01);
    const good = ppduPkt(&seed_buf, &.{ 1 | 5 << 8, 0, 0 }, 8, false, .{ 14, 0 }, &both);
    var round: u32 = 0;
    while (round < 60_000) : (round += 1) {
        // Each in an allocation of its exact length: a read past the end
        // is caught by the slice's bounds.
        var len: usize = undefined;
        const kind = round % 3;
        if (kind == 0) len = rnd.uintLessThan(usize, 300) else len = good.len - rnd.uintLessThan(usize, if (kind == 1) 1 else good.len);
        const pkt = try gpa.alloc(u8, len);
        defer gpa.free(pkt);
        if (kind == 0) {
            rnd.bytes(pkt);
            // Often a small user count and a PLCP that fits, a valid
            // header, a length that is right: to get past the first checks.
            if (len >= 16 and rnd.boolean()) {
                pkt[0] = rnd.uintLessThan(u8, 3);
                pkt[2] = 0;
                pkt[3] = 0;
                const at: usize = 8 + @as(usize, pkt[0]) * 4 + (if (pkt[0] & 1 != 0) @as(usize, 4) else 0);
                if (at + 8 <= len and (len - at) % 8 == 0) {
                    pkt[at] = 0x80 | rnd.uintLessThan(u8, 0x40);
                    pkt[at + 1] = @intCast((len - at - 8) / 8);
                }
            }
        } else {
            @memcpy(pkt, good[0..len]);
            // A few bytes changed.
            for (0..rnd.uintLessThan(usize, 4)) |_| {
                if (len == 0) break;
                pkt[rnd.uintLessThan(usize, len)] = rnd.int(u8);
            }
        }
        const p = ppdu.parse(pkt, .{ .to_self = rnd.boolean(), .data_rate = rnd.int(u12), .mac_id = 1 }) orelse continue;
        taken += 1;
        if (p.valid) gone_through += 1;
        _ = p.signalDbm();
        _ = p.avgDbm();
    }
    // The fuzz reached the elements, not only the first checks.
    try std.testing.expect(taken > 5_000 and gone_through > 2_000);
}

/// An RX buffer: a short descriptor of `kind` (with the address match and
/// the rate) and the packet.
fn rxBuf(out: []u8, kind: u32, pkt: []const u8, a1: bool, rate: u32, mac_id: u32) []u8 {
    @memset(out[0..24], 0);
    std.mem.writeInt(u32, out[0..4], @as(u32, @intCast(pkt.len)) | kind << 24, .little);
    std.mem.writeInt(u32, out[8..12], mac_id, .little);
    std.mem.writeInt(u32, out[12..16], if (a1) 1 << 10 else 0, .little);
    std.mem.writeInt(u32, out[16..20], rate << 20, .little);
    @memcpy(out[24..][0..pkt.len], pkt);
    return out[0 .. 24 + pkt.len];
}

test "rtw89 radio: the driver takes PPDU statuses from the RX queue and hands the signal on" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    const d = &fx.driver;
    var sink: Sink = .{};
    var buf: [512]u8 = undefined;
    var rxb: [600]u8 = undefined;
    const ie01 = ie(40, &.{ .{ 0, 1 | 3 << 28 | 0x30 << 16 | 100 << 8 }, .{ 8, 90 << 4 | 80 << 16 } });
    const pkt = ppduPkt(&buf, &.{1 | 1 << 1 | 7 << 8}, 0, false, .{ 14, 0 }, &ie01);
    try std.testing.expect(d.radio.signal.avgDbm() == null);
    // To us: the station's mean signal, handed to the sink.
    fx.model.queueRaw(rxBuf(&rxb, rtw.rx.TYPE_PPDU_STAT, pkt, true, 0x180, 0));
    _ = d.poll(&sink);
    try std.testing.expectEqual(@as(u32, 1), d.radio.signal.ppdus);
    try std.testing.expectEqual(@as(u32, 1), sink.signals);
    try std.testing.expectEqual(@as(u8, 7), sink.sig_mac_id);
    try std.testing.expectEqual(@as(i8, -60), sink.sig_dbm);
    try std.testing.expectEqual(@as(?i8, -60), d.radio.signal.avgDbm());
    try std.testing.expectEqual(@as(u8, 0x30), d.radio.signal.last.?.chan_idx);
    // Not to us: counted, not a station's.
    fx.model.queueRaw(rxBuf(&rxb, rtw.rx.TYPE_PPDU_STAT, pkt, false, 0x180, 0));
    _ = d.poll(&sink);
    try std.testing.expectEqual(@as(u32, 2), d.radio.signal.ppdus);
    try std.testing.expectEqual(@as(u32, 1), sink.signals);
    // One that is cut short: counted as bad, nothing more.
    fx.model.queueRaw(rxBuf(&rxb, rtw.rx.TYPE_PPDU_STAT, pkt[0 .. pkt.len - 8], true, 0x180, 0));
    _ = d.poll(&sink);
    try std.testing.expectEqual(@as(u32, 1), d.radio.signal.bad);
    try std.testing.expectEqual(@as(u32, 1), sink.signals);
    // The mean moves a sixteenth toward each new one (Linux's
    // `ewma_rssi`): from 100 toward 40 by 3.75.
    var weak = ie01;
    std.mem.writeInt(u32, weak[0..4], 1 | 3 << 28 | 0x30 << 16 | 40 << 8, .little);
    const pkt2 = ppduPkt(&buf, &.{1 | 1 << 1 | 7 << 8}, 0, false, .{ 14, 0 }, &weak);
    fx.model.queueRaw(rxBuf(&rxb, rtw.rx.TYPE_PPDU_STAT, pkt2, true, 0x180, 0));
    _ = d.poll(&sink);
    try std.testing.expectEqual(@as(u32, (100 * 1024 * 15 + 40 * 1024) / 16), d.radio.signal.avg_internal);
    try std.testing.expectEqual(@as(?i8, -62), d.radio.signal.avgDbm());
    // A frame's own report in its descriptor is quarter dB.
    fx.model.frame(&[_]u8{ 0x80, 0 } ++ @as([30]u8, @splat(0)), 4 * (110 - 47) + 3);
    _ = d.poll(&sink);
    try std.testing.expectEqual(@as(u32, 1), sink.frames);
    try std.testing.expectEqual(@as(i8, -47), sink.last_signal);
    try base.expectNoViolations(fx.model);
}

test "rtw89 radio: an element for another chip's analog die is passed over" {
    const file = try base.buildFile();
    defer gpa.free(file);
    // The file's elements all say any die.
    var els = try fw.Elements.init(file);
    var bb_at: ?usize = null;
    while (els.next()) |el| {
        try std.testing.expectEqual(@as(u16, 0), el.aid);
        if (el.id == @backingInt(fw.ElementId.bb_reg)) bb_at = @intFromPtr(el.body.ptr) - @intFromPtr(file.ptr) - fw.ELEMENT_HDR_SIZE;
    }
    var t = try phy.Tables.find(file, 3, 0x8922);
    try std.testing.expect(t.bb != null);
    // The baseband's table marked for die 0x1234.
    std.mem.writeInt(u16, file[bb_at.? + 12 ..][0..2], 0x1234, .little);
    els = try fw.Elements.init(file);
    var seen = false;
    while (els.next()) |el| {
        if (el.id == @backingInt(fw.ElementId.bb_reg)) {
            try std.testing.expectEqual(@as(u16, 0x1234), el.aid);
            seen = true;
        }
    }
    try std.testing.expect(seen);
    t = try phy.Tables.find(file, 3, 0x8922);
    try std.testing.expect(t.bb == null);
    try std.testing.expect(t.nctl != null);
    t = try phy.Tables.find(file, 3, 0x1234);
    try std.testing.expect(t.bb != null);
}

test "rtw89 radio: the efuse's receive gain offsets, and what a channel set writes from them" {
    var blk: [0x240]u8 = @splat(0xff);
    // All 0xff: none (as all zero).
    try std.testing.expect(!phy.parseEfuseGain(&blk).offset_valid);
    @memset(&blk, 0);
    try std.testing.expect(!phy.parseEfuseGain(&blk).offset_valid);
    // Path A: 2.4 GHz OFDM 4, CCK 6, 5 GHz low -2 (sign and magnitude:
    // 0x82), mid 0, high 1; path B all 8; 6 GHz A's first 3.
    blk[0xD4] = 4;
    blk[0xD5] = 6;
    blk[0xD6] = 0x82;
    blk[0xD8] = 1;
    for (0..5) |i| blk[0xD9 + i] = 8;
    blk[0x1A8] = 3;
    const g = phy.parseEfuseGain(&blk);
    try std.testing.expect(g.offset_valid);
    try std.testing.expectEqual(@as(i8, 6), g.offset[0][phy.GAIN_OFFSET_2G_CCK]);
    try std.testing.expectEqual(@as(i8, 4), g.offset[0][phy.GAIN_OFFSET_2G_OFDM]);
    // (0x82: the low seven bits flipped plus one, as Linux turns it.)
    try std.testing.expectEqual(@as(i8, -2), g.offset[0][2]);
    try std.testing.expectEqual(@as(i8, 1), g.offset[0][4]);
    try std.testing.expectEqual(@as(i8, 3), g.offset[0][5]);
    try std.testing.expectEqual(@as(i8, 8), g.offset[1][3]);

    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    var sink: Sink = .{};
    fx.driver.radio.phy.efuse_gain = g;
    // 5 GHz channel 36 (the low part): path A's offset -2. Linux writes
    // the offset plus 0xF8 to bits 31:24 of 0x40c8, and -4 times it (8)
    // to the first compensation byte, the rest 0
    // (`rtw8922a_set_rx_gain_normal_ofdm`); path B's 8: -32.
    fx.driver.setChannel(ch.create(36, 36, .g5, .w20), &sink);
    try std.testing.expectEqual(@as(u32, 0xF6), bb(fx, 0x40c8, 0xff000000));
    try std.testing.expectEqual(@as(u32, 8), bb(fx, 0x41e8, 0xff));
    try std.testing.expectEqual(@as(u32, 0), bb(fx, 0x41f8, 0xffff));
    try std.testing.expectEqual(@as(u32, 8), bb(fx, 0x41f8, 0xff0000));
    try std.testing.expectEqual(@as(u32, 0x00), bb(fx, 0x44c8, 0xff000000));
    try std.testing.expectEqual(@as(u32, 0xE0), bb(fx, 0x45e8, 0xff));
    // 2.4 GHz: CCK's offset 6 negated is -6 quarter steps: a fraction of
    // 2, so (4 - 2) * 2 in the bias fields and -6 >> 2 + 1 + 0xdc = 0xdb
    // in the CCK offset (`rtw8922a_set_rx_gain_normal_cck`). Path B's,
    // written after, stands: -8 has no fraction: 0 and -2 + 0xdc.
    fx.driver.setChannel(ch.create(6, 6, .g2, .w20), &sink);
    try std.testing.expectEqual(@as(u32, 0), bb(fx, r.R_MGAIN_BIAS, r.B_MGAIN_BIAS_BW20));
    try std.testing.expectEqual(@as(u32, 0xda), bb(fx, r.R_CCK_RPL_OFST, r.B_CCK_RPL_OFST));
    try std.testing.expectEqual(@as(u32, 0xFC), bb(fx, 0x40c8, 0xff000000));
    try base.expectNoViolations(fx.model);
}
