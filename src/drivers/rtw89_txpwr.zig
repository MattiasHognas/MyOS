//! The RTL8922AE's transmit power for a channel: the power by rate, the
//! regulatory limits and the limits per resource unit, read from the
//! firmware file's tables and written to the MAC's power registers as
//! Linux's `rtw89` does (`phy.c`, `phy_be.c`, `rtw8922a_set_txpwr`).
//!
//! Linux unpacks each limit table into an array at start; here a lookup
//! walks the table's entries, the last entry for an index winning as it
//! does there. The country's rule set is the efuse's, the world's where
//! the efuse names none or one the file does not know.
//!
//! What narrows the limits further in Linux and is not here: the
//! platform's SAR and antenna gain tables (ACPI), and an access point's
//! 6 GHz power constraint. Without them Linux applies the same limits as
//! this does.

const std = @import("std");
const r = @import("rtw89_regs_phy.zig");
const ch = @import("rtw89_chan.zig");
const phy = @import("rtw89_phy.zig");

const Chan = ch.Chan;
const Conf = phy.Conf;

// `enum rtw89_regulation_type`.
pub const REGD_WW: u8 = 0;
pub const REGD_ETSI: u8 = 1;
pub const REGD_NA: u8 = 4;
pub const REGD_UK: u8 = 14;
pub const REGD_NUM = 16;
pub const REG_6GHZ_POWER_NUM = 3;
pub const REG_6GHZ_POWER_DFLT: u8 = 0;

// `enum rtw89_rate_section`.
pub const RS_CCK: u8 = 0;
pub const RS_OFDM: u8 = 1;
pub const RS_MCS: u8 = 2;
pub const RS_HEDCM: u8 = 3;
pub const RS_OFFSET: u8 = 4;
const RS_LMT_NUM = 3;
const RS_TX_SHAPE_NUM = 2;

const NSS_NUM = 4;
const NSS_HEDCM_NUM = 2;
const RATE_CCK_NUM = 4;
const RATE_OFDM_NUM = 8;
const RATE_MCS_NUM = 16;
const RATE_HEDCM_NUM = 4;
const RATE_OFFSET_NUM = 8;
const OFDMA_NUM = 2;
const NTX_NUM = 2;
const BF_NUM = 2;
const RU_NUM = 8;
const BYR_BW_NUM = 5;

// `enum rtw89_rate_offset_indexes`.
const RATE_OFFSET_HE = 0;
const RATE_OFFSET_VHT = 1;
const RATE_OFFSET_HT = 2;
const RATE_OFFSET_OFDM = 3;
const RATE_OFFSET_CCK = 4;
const RATE_OFFSET_DLRU_EHT = 5;
const RATE_OFFSET_DLRU_HE = 6;
const RATE_OFFSET_EHT = 7;

// `enum rtw89_ru_bandwidth`.
const RU26: u8 = 0;
const RU52: u8 = 1;
const RU106: u8 = 2;
const RU52_26: u8 = 3;
const RU106_26: u8 = 4;

const S8_MAX: i32 = 127;
/// What no SAR table gives (`RTW89_SAR_TXPWR_MAC_MAX`).
const SAR_TXPWR_MAC_MAX: i32 = 63;

/// The power by rate of one band and width, in the RF's quarter dB
/// (`struct rtw89_txpwr_byrate`).
pub const Byrate = struct {
    cck: [RATE_CCK_NUM]i8 = @splat(0),
    ofdm: [RATE_OFDM_NUM]i8 = @splat(0),
    mcs: [OFDMA_NUM][NSS_NUM][RATE_MCS_NUM]i8 = @splat(@splat(@splat(0))),
    hedcm: [OFDMA_NUM][NSS_HEDCM_NUM][RATE_HEDCM_NUM]i8 = @splat(@splat(@splat(0))),
    offset: [RATE_OFFSET_NUM]i8 = @splat(0),
};

pub const RateDesc = struct { nss: u8 = 0, rs: u8 = 0, ofdma: u8 = 0, idx: u8 = 0 };

/// A country's rule sets per band (`struct rtw89_regd`).
pub const Regd = struct {
    alpha2: [2]u8 = .{ '0', '0' },
    txpwr_regd: [ch.BAND_NUM]u8 = .{ REGD_WW, REGD_WW, REGD_WW },
};

pub const State = struct {
    byr: [ch.BAND_NUM][BYR_BW_NUM]Byrate = @splat(@splat(.{})),
    regd: Regd = .{},
    /// The efuse names the country (Linux then takes no other).
    programmed: bool = false,
    reg_6ghz_power: u8 = REG_6GHZ_POWER_DFLT,
};

/// An entry of a table copied into `out` (zero where the entry is
/// shorter), as `rtw89_txpwr_entcpy`. False: the entry is longer than is
/// known here and its further bytes are not zero, which Linux passes over
/// (`__fw_txpwr_entry_acceptable`).
fn entry(conf: *const Conf, i: usize, comptime known: usize, out: *[known]u8) bool {
    const data = conf.data orelse return false;
    const e = data[i * conf.ent_sz ..][0..conf.ent_sz];
    out.* = @splat(0);
    const n = @min(known, e.len);
    @memcpy(out[0..n], e[0..n]);
    for (e[n..]) |b| if (b != 0) return false;
    return true;
}

fn byrSeek(head: *Byrate, d: RateDesc) ?*i8 {
    return switch (d.rs) {
        RS_CCK => &head.cck[d.idx],
        RS_OFDM => &head.ofdm[d.idx],
        RS_MCS => &head.mcs[d.ofdma][d.nss][d.idx],
        RS_HEDCM => &head.hedcm[d.ofdma][d.nss][d.idx],
        RS_OFFSET => &head.offset[d.idx],
        else => null,
    };
}

/// `rtw89_fw_load_txpwr_byrate`.
pub fn loadByrate(st: *State, conf: *const Conf) void {
    if (!conf.valid() or conf.ent_sz == 0) return;
    var i: usize = 0;
    while (i < conf.num_ents) : (i += 1) {
        // band, nss, rs, shf, len, data (4), bw, ofdma.
        var e: [11]u8 = undefined;
        if (!entry(conf, i, 11, &e)) continue;
        const band = e[0];
        const nss = e[1];
        const rs = e[2];
        const shf: u32 = e[3];
        const len: u32 = e[4];
        var data = std.mem.readInt(u32, e[5..9], .little);
        const bw = e[9];
        const ofdma = e[10];
        if (band >= ch.BAND_NUM or bw >= BYR_BW_NUM) continue;
        const ok = switch (rs) {
            RS_CCK => shf + len <= RATE_CCK_NUM,
            RS_OFDM => shf + len <= RATE_OFDM_NUM,
            RS_MCS => shf + len <= RATE_MCS_NUM and nss < NSS_NUM and ofdma < OFDMA_NUM,
            RS_HEDCM => shf + len <= RATE_HEDCM_NUM and nss < NSS_HEDCM_NUM and ofdma < OFDMA_NUM,
            RS_OFFSET => shf + len <= RATE_OFFSET_NUM,
            else => false,
        };
        if (!ok) continue;
        var k: u32 = 0;
        while (k < len) : (k += 1) {
            const p = byrSeek(&st.byr[band][bw], .{ .nss = nss, .rs = rs, .ofdma = ofdma, .idx = @intCast(shf + k) }).?;
            p.* = @bitCast(@as(u8, @truncate(data)));
            // (A length over 4 shifts the word out, as in Linux.)
            data >>= 8;
        }
    }
}

/// The rule sets of a country from the file's table
/// (`rtw89_regd_find_reg_by_name` over `rtw89_regd_entcpy`); the world's
/// when the table has no such country.
pub fn findRegd(t: *const phy.Tables, alpha2: [2]u8) Regd {
    const data = t.regd orelse return .{};
    const sz: usize = t.regd_ent_sz;
    if (sz == 0) return .{};
    var i: usize = 0;
    while (i < t.regd_num) : (i += 1) {
        // alpha2 (2), the rule of each band, a map of functions (4).
        var e = [9]u8{ 0, 0, REGD_NA, REGD_NA, REGD_NA, 0, 0, 0, 0 };
        const src = data[i * sz ..][0..sz];
        const n = @min(e.len, sz);
        @memcpy(e[0..n], src[0..n]);
        if (e[0] != alpha2[0] or e[1] != alpha2[1]) continue;
        var regd: Regd = .{ .alpha2 = alpha2 };
        for (0..ch.BAND_NUM) |b| regd.txpwr_regd[b] = if (e[2 + b] < REGD_NUM) e[2 + b] else REGD_NA;
        return regd;
    }
    return .{};
}

/// The country set at start as Linux does (`rtw89_regd_init_hint`): the
/// efuse's when the table knows it, else the world's.
pub fn initRegd(st: *State, t: *const phy.Tables, efuse_country: [2]u8) void {
    st.regd = findRegd(t, efuse_country);
    st.programmed = !std.mem.eql(u8, &st.regd.alpha2, "00");
    st.reg_6ghz_power = REG_6GHZ_POWER_DFLT;
}

/// The country an access point or the user names
/// (`rtw89_regd_notifier`): taken unless the efuse names one.
pub fn setCountry(st: *State, t: *const phy.Tables, alpha2: [2]u8) void {
    if (st.programmed) return;
    st.regd = findRegd(t, alpha2);
}

/// `rtw89_regd_get`: the United Kingdom follows ETSI (as without the
/// platform's word otherwise).
fn regdGet(st: *const State, band: ch.Band) u8 {
    const v = st.regd.txpwr_regd[@backingInt(band)];
    return if (v == REGD_UK) REGD_ETSI else v;
}

// Units (`rtw89_phy_txpwr_*`): the RF's are quarter dB, the MAC's half,
// the baseband's eighth.
fn rfToMac(v: i32) i32 {
    return @as(i8, @truncate(v)) >> 1;
}
fn dbmToMac(dbm: i32) i32 {
    return @max(-64, @min(63, dbm << 1));
}

/// `rtw89_phy_read_txpwr_byrate`.
pub fn readByrate(st: *const State, band_in: ch.Band, bw: u8, d: RateDesc) i8 {
    // CCK is 2.4 GHz's whichever band asks.
    const band: usize = if (d.rs == RS_CCK) 0 else @backingInt(band_in);
    // (The table is not const here only to share the seek.)
    var head = st.byr[band][bw];
    const p = byrSeek(&head, d) orelse return 0;
    return @intCast(rfToMac(p.*));
}

const bw_num = [ch.BAND_NUM]u8{ 2, 4, 5 };
const ch_num = [ch.BAND_NUM]u8{ 14, 53, 120 };

/// A limit table's value for the country's rule set, the world's where it
/// has none (0: neither).
fn lmtLookup(conf: *const Conf, band: ch.Band, bw: u8, ntx: u8, rs: u8, bf: u8, regd: u8, reg6: u8, ch_idx: u8) i8 {
    if (!conf.valid() or conf.ent_sz == 0) return 0;
    const b = @backingInt(band);
    var v_regd: i8 = 0;
    var v_ww: i8 = 0;
    var i: usize = 0;
    while (i < conf.num_ents) : (i += 1) {
        var e_bw: u8 = undefined;
        var e_nt: u8 = undefined;
        var e_rs: u8 = undefined;
        var e_bf: u8 = undefined;
        var e_regd: u8 = undefined;
        var e_reg6: u8 = 0;
        var e_ch: u8 = undefined;
        var e_v: u8 = undefined;
        if (band == .g6) {
            // bw, nt, rs, bf, regd, reg_6ghz_power, ch_idx, v.
            var e: [8]u8 = undefined;
            if (!entry(conf, i, 8, &e)) continue;
            e_bw = e[0];
            e_nt = e[1];
            e_rs = e[2];
            e_bf = e[3];
            e_regd = e[4];
            e_reg6 = e[5];
            e_ch = e[6];
            e_v = e[7];
        } else {
            // bw, nt, rs, bf, regd, ch_idx, v.
            var e: [7]u8 = undefined;
            if (!entry(conf, i, 7, &e)) continue;
            e_bw = e[0];
            e_nt = e[1];
            e_rs = e[2];
            e_bf = e[3];
            e_regd = e[4];
            e_ch = e[5];
            e_v = e[6];
        }
        if (e_bw >= bw_num[b] or e_nt >= NTX_NUM or e_rs >= RS_LMT_NUM or e_bf >= BF_NUM or
            e_regd >= REGD_NUM or e_reg6 >= REG_6GHZ_POWER_NUM or e_ch >= ch_num[b]) continue;
        if (e_bw != bw or e_nt != ntx or e_rs != rs or e_bf != bf or e_ch != ch_idx) continue;
        if (e_regd == regd and e_reg6 == reg6) v_regd = @bitCast(e_v);
        if (e_regd == REGD_WW and e_reg6 == REG_6GHZ_POWER_DFLT) v_ww = @bitCast(e_v);
    }
    return if (v_regd != 0) v_regd else v_ww;
}

/// `rtw89_phy_read_txpwr_limit`, in the MAC's unit.
pub fn readLimit(st: *const State, t: *const phy.Tables, band: ch.Band, bw: u8, ntx: u8, rs: u8, bf: u8, channel: u8) i8 {
    const b = @backingInt(band);
    if (bw >= bw_num[b]) return 0;
    const ch_idx = ch.limitIdx(band, channel) orelse 0;
    const reg6: u8 = if (band == .g6) st.reg_6ghz_power else 0;
    const lmt: i32 = lmtLookup(&t.lmt[b], band, bw, ntx, rs, bf, regdGet(st, band), reg6, ch_idx);
    // No antenna gain table, no SAR, no 6 GHz constraint: their neutral
    // values, as Linux has without them.
    const v = @min(rfToMac(@min(lmt, S8_MAX)), SAR_TXPWR_MAC_MAX, dbmToMac(S8_MAX));
    return @intCast(v);
}

fn lmtRuLookup(conf: *const Conf, band: ch.Band, ru: u8, ntx: u8, regd: u8, reg6: u8, ch_idx: u8) i8 {
    if (!conf.valid() or conf.ent_sz == 0) return 0;
    const b = @backingInt(band);
    var v_regd: i8 = 0;
    var v_ww: i8 = 0;
    var i: usize = 0;
    while (i < conf.num_ents) : (i += 1) {
        var e_ru: u8 = undefined;
        var e_nt: u8 = undefined;
        var e_regd: u8 = undefined;
        var e_reg6: u8 = 0;
        var e_ch: u8 = undefined;
        var e_v: u8 = undefined;
        if (band == .g6) {
            // ru, nt, regd, reg_6ghz_power, ch_idx, v.
            var e: [6]u8 = undefined;
            if (!entry(conf, i, 6, &e)) continue;
            e_ru = e[0];
            e_nt = e[1];
            e_regd = e[2];
            e_reg6 = e[3];
            e_ch = e[4];
            e_v = e[5];
        } else {
            // ru, nt, regd, ch_idx, v.
            var e: [5]u8 = undefined;
            if (!entry(conf, i, 5, &e)) continue;
            e_ru = e[0];
            e_nt = e[1];
            e_regd = e[2];
            e_ch = e[3];
            e_v = e[4];
        }
        if (e_ru >= RU_NUM or e_nt >= NTX_NUM or e_regd >= REGD_NUM or
            e_reg6 >= REG_6GHZ_POWER_NUM or e_ch >= ch_num[b]) continue;
        if (e_ru != ru or e_nt != ntx or e_ch != ch_idx) continue;
        if (e_regd == regd and e_reg6 == reg6) v_regd = @bitCast(e_v);
        if (e_regd == REGD_WW and e_reg6 == REG_6GHZ_POWER_DFLT) v_ww = @bitCast(e_v);
    }
    return if (v_regd != 0) v_regd else v_ww;
}

/// `rtw89_phy_read_txpwr_limit_ru`.
pub fn readLimitRu(st: *const State, t: *const phy.Tables, band: ch.Band, ru: u8, ntx: u8, channel: u8) i8 {
    const b = @backingInt(band);
    const ch_idx = ch.limitIdx(band, channel) orelse 0;
    const reg6: u8 = if (band == .g6) st.reg_6ghz_power else 0;
    const lmt: i32 = lmtRuLookup(&t.lmt_ru[b], band, ru, ntx, regdGet(st, band), reg6, ch_idx);
    const v = @min(rfToMac(@min(lmt, S8_MAX)), SAR_TXPWR_MAC_MAX, dbmToMac(S8_MAX));
    return @intCast(v);
}

/// `rtw89_get_tx_shape_idx`.
pub fn txShapeIdx(st: *const State, t: *const phy.Tables, band: ch.Band, rs_in: u8) u8 {
    const conf = &t.tx_shape_lmt;
    if (!conf.valid() or conf.ent_sz == 0) return 0;
    const rs = if (rs_in >= RS_TX_SHAPE_NUM) RS_OFDM else rs_in;
    const regd = regdGet(st, band);
    const reg6: u8 = if (band == .g6) st.reg_6ghz_power else REG_6GHZ_POWER_DFLT;
    var v: u8 = 0;
    var i: usize = 0;
    while (i < conf.num_ents) : (i += 1) {
        // band, tx_shape_rs, regd, v, reg6_pwr.
        var e: [5]u8 = undefined;
        if (!entry(conf, i, 5, &e)) continue;
        if (e[0] >= ch.BAND_NUM or e[1] >= RS_TX_SHAPE_NUM or e[2] >= REGD_NUM or e[4] >= REG_6GHZ_POWER_NUM) continue;
        if (e[0] == @backingInt(band) and e[1] == rs and e[2] == regd and e[4] == reg6) v = e[3];
    }
    return v;
}

/// A power register of the baseband's band written
/// (`rtw89_mac_txpwr_write32`). Band 1's are there only with its MAC on.
fn txpwrW32(io: anytype, pst: *const phy.State, phy_idx: u8, reg_base: u32, val: u32) void {
    if (phy_idx != 0 and !pst.cfg.dbcc_en) return;
    io.w32(phy.macReg(reg_base, phy_idx), val);
}
fn txpwrMask(io: anytype, pst: *const phy.State, phy_idx: u8, reg_base: u32, mask: u32, val: u32) void {
    if (phy_idx != 0 and !pst.cfg.dbcc_en) return;
    io.mask32(phy.macReg(reg_base, phy_idx), mask, val);
}

fn pack4(v: [4]i8) u32 {
    return @as(u32, @as(u8, @bitCast(v[0]))) | (@as(u32, @as(u8, @bitCast(v[1]))) << 8) |
        (@as(u32, @as(u8, @bitCast(v[2]))) << 16) | (@as(u32, @as(u8, @bitCast(v[3]))) << 24);
}

const ByrSpec = struct { init: RateDesc, num: u8, no_over_bw40: bool = false, no_multi_nss: bool = false };

/// `rtw89_byr_spec_be`: the order the rates' powers are in the registers.
const byr_spec = [_]ByrSpec{
    .{ .init = .{ .rs = RS_CCK }, .num = RATE_CCK_NUM, .no_over_bw40 = true, .no_multi_nss = true },
    .{ .init = .{ .rs = RS_OFDM }, .num = RATE_OFDM_NUM, .no_multi_nss = true },
    .{ .init = .{ .rs = RS_MCS, .idx = 14, .ofdma = 0 }, .num = 2, .no_multi_nss = true },
    .{ .init = .{ .rs = RS_MCS, .idx = 14, .ofdma = 1 }, .num = 2, .no_multi_nss = true },
    .{ .init = .{ .rs = RS_MCS, .ofdma = 0 }, .num = 14 },
    .{ .init = .{ .rs = RS_HEDCM, .ofdma = 0 }, .num = RATE_HEDCM_NUM },
    .{ .init = .{ .rs = RS_MCS, .ofdma = 1 }, .num = 14 },
    .{ .init = .{ .rs = RS_HEDCM, .ofdma = 1 }, .num = RATE_HEDCM_NUM },
};

/// `rtw89_phy_set_txpwr_byrate_be`.
pub fn setByrate(io: anytype, pst: *const phy.State, st: *const State, chan: *const Chan, phy_idx: u8) void {
    var addr: u32 = r.R_BE_PWR_BY_RATE;
    var bw: u8 = 0;
    while (bw < BYR_BW_NUM) : (bw += 1) {
        var nss: u8 = 0;
        while (nss <= 1) : (nss += 1) {
            var pos: usize = 0;
            var v: [4]i8 = undefined;
            for (byr_spec) |ent| {
                if (bw > @backingInt(ch.Width.w40) and ent.no_over_bw40) continue;
                if (nss > 0 and ent.no_multi_nss) continue;
                var desc = ent.init;
                desc.nss = nss;
                var j: u8 = 0;
                while (j < ent.num) : (j += 1) {
                    v[pos] = readByrate(st, chan.band_type, bw, desc);
                    desc.idx += 1;
                    pos = (pos + 1) % 4;
                    if (pos != 0) continue;
                    txpwrW32(io, pst, phy_idx, addr, pack4(v));
                    addr += 4;
                }
            }
        }
    }
}

/// `rtw89_phy_set_txpwr_offset_be`.
pub fn setOffset(io: anytype, pst: *const phy.State, st: *const State, chan: *const Chan, phy_idx: u8) void {
    var v: [RATE_OFFSET_NUM]u32 = undefined;
    for (0..RATE_OFFSET_NUM) |i| {
        const x = readByrate(st, chan.band_type, 0, .{ .nss = 0, .rs = RS_OFFSET, .idx = @intCast(i) });
        v[i] = @as(u8, @bitCast(x)) & 0xF;
    }
    const val = v[RATE_OFFSET_CCK] | (v[RATE_OFFSET_OFDM] << 4) | (v[RATE_OFFSET_HT] << 8) |
        (v[RATE_OFFSET_VHT] << 12) | (v[RATE_OFFSET_HE] << 16) | (v[RATE_OFFSET_EHT] << 20) |
        (v[RATE_OFFSET_DLRU_HE] << 24) | (v[RATE_OFFSET_DLRU_EHT] << 28);
    txpwrW32(io, pst, phy_idx, r.R_BE_PWR_RATE_OFST_CTRL, val);
}

/// A page of limits as the registers take it (`struct rtw89_txpwr_limit_be`),
/// each a pair: without and with beamforming.
pub const LimitPage = extern struct {
    cck_20m: [BF_NUM]i8 = @splat(0),
    cck_40m: [BF_NUM]i8 = @splat(0),
    ofdm: [BF_NUM]i8 = @splat(0),
    mcs_20m: [16][BF_NUM]i8 = @splat(@splat(0)),
    mcs_40m: [8][BF_NUM]i8 = @splat(@splat(0)),
    mcs_80m: [4][BF_NUM]i8 = @splat(@splat(0)),
    mcs_160m: [2][BF_NUM]i8 = @splat(@splat(0)),
    mcs_320m: [BF_NUM]i8 = @splat(0),
    mcs_40m_0p5: [BF_NUM]i8 = @splat(0),
    mcs_40m_2p5: [BF_NUM]i8 = @splat(0),
    mcs_40m_4p5: [BF_NUM]i8 = @splat(0),
    mcs_40m_6p5: [BF_NUM]i8 = @splat(0),
};
pub const LIMIT_PAGE_SIZE = 76;
comptime {
    std.debug.assert(@sizeOf(LimitPage) == LIMIT_PAGE_SIZE);
}

const Lim = struct {
    st: *const State,
    t: *const phy.Tables,
    band: ch.Band,
    ntx: u8,

    /// The channel `off` channel numbers from `c` (Linux computes these in
    /// a u8, wrapping as it does).
    fn at(c: u8, off: i32) u8 {
        return @truncate(@as(u32, @bitCast(@as(i32, c) + off)));
    }
    fn fill(l: Lim, bw: ch.Width, rs: u8, c: u8) [BF_NUM]i8 {
        var out: [BF_NUM]i8 = undefined;
        for (0..BF_NUM) |bf| out[bf] = readLimit(l.st, l.t, l.band, @backingInt(bw), l.ntx, rs, @intCast(bf), c);
        return out;
    }
    fn fillMin(l: Lim, bw: ch.Width, rs: u8, c1: u8, c2: u8) [BF_NUM]i8 {
        const v1 = l.fill(bw, rs, c1);
        const v2 = l.fill(bw, rs, c2);
        return .{ @min(v1[0], v2[0]), @min(v1[1], v2[1]) };
    }
};

/// `rtw89_phy_fill_limit_be`. (320 MHz is left empty: the card's 320 MHz
/// is not driven.)
pub fn fillLimit(st: *const State, t: *const phy.Tables, chan: *const Chan, ntx: u8) LimitPage {
    var lmt: LimitPage = .{};
    const l: Lim = .{ .st = st, .t = t, .band = chan.band_type, .ntx = ntx };
    const c = chan.channel;
    const pri = chan.primary_channel;
    const at = Lim.at;
    switch (chan.band_width) {
        .w20 => {
            lmt.cck_20m = l.fill(.w20, RS_CCK, c);
            lmt.cck_40m = l.fill(.w40, RS_CCK, c);
            lmt.ofdm = l.fill(.w20, RS_OFDM, c);
            lmt.mcs_20m[0] = l.fill(.w20, RS_MCS, c);
        },
        .w40 => {
            lmt.cck_20m = l.fill(.w20, RS_CCK, at(c, -2));
            lmt.cck_40m = l.fill(.w40, RS_CCK, c);
            lmt.ofdm = l.fill(.w20, RS_OFDM, pri);
            lmt.mcs_20m[0] = l.fill(.w20, RS_MCS, at(c, -2));
            lmt.mcs_20m[1] = l.fill(.w20, RS_MCS, at(c, 2));
            lmt.mcs_40m[0] = l.fill(.w40, RS_MCS, c);
        },
        .w80 => {
            lmt.ofdm = l.fill(.w20, RS_OFDM, pri);
            for ([_]i32{ -6, -2, 2, 6 }, 0..) |o, i| lmt.mcs_20m[i] = l.fill(.w20, RS_MCS, at(c, o));
            for ([_]i32{ -4, 4 }, 0..) |o, i| lmt.mcs_40m[i] = l.fill(.w40, RS_MCS, at(c, o));
            lmt.mcs_80m[0] = l.fill(.w80, RS_MCS, c);
            lmt.mcs_40m_0p5 = l.fillMin(.w40, RS_MCS, at(c, -4), at(c, 4));
        },
        .w160 => {
            lmt.ofdm = l.fill(.w20, RS_OFDM, pri);
            for ([_]i32{ -14, -10, -6, -2, 2, 6, 10, 14 }, 0..) |o, i| lmt.mcs_20m[i] = l.fill(.w20, RS_MCS, at(c, o));
            for ([_]i32{ -12, -4, 4, 12 }, 0..) |o, i| lmt.mcs_40m[i] = l.fill(.w40, RS_MCS, at(c, o));
            for ([_]i32{ -8, 8 }, 0..) |o, i| lmt.mcs_80m[i] = l.fill(.w80, RS_MCS, at(c, o));
            lmt.mcs_160m[0] = l.fill(.w160, RS_MCS, c);
            lmt.mcs_40m_0p5 = l.fillMin(.w40, RS_MCS, at(c, -12), at(c, -4));
            lmt.mcs_40m_2p5 = l.fillMin(.w40, RS_MCS, at(c, 4), at(c, 12));
        },
        .w320 => {},
    }
    return lmt;
}

/// `rtw89_phy_set_txpwr_limit_be`.
pub fn setLimit(io: anytype, pst: *const phy.State, st: *const State, t: *const phy.Tables, chan: *const Chan, phy_idx: u8) void {
    var addr: u32 = r.R_BE_PWR_LMT;
    var ntx: u8 = 0;
    while (ntx < NTX_NUM) : (ntx += 1) {
        const lmt = fillLimit(st, t, chan, ntx);
        const p: *const [LIMIT_PAGE_SIZE]i8 = @ptrCast(&lmt);
        var j: usize = 0;
        while (j < LIMIT_PAGE_SIZE) : (j += 4) {
            txpwrW32(io, pst, phy_idx, addr, pack4(p[j..][0..4].*));
            addr += 4;
        }
    }
}

const RU_SEC_NUM = 16;

/// `struct rtw89_txpwr_limit_ru_be`.
pub const LimitRuPage = extern struct {
    ru26: [RU_SEC_NUM]i8 = @splat(0),
    ru52: [RU_SEC_NUM]i8 = @splat(0),
    ru106: [RU_SEC_NUM]i8 = @splat(0),
    ru52_26: [RU_SEC_NUM]i8 = @splat(0),
    ru106_26: [RU_SEC_NUM]i8 = @splat(0),
};
pub const LIMIT_RU_PAGE_SIZE = 80;

/// `rtw89_phy_fill_limit_ru_be`.
pub fn fillLimitRu(st: *const State, t: *const phy.Tables, chan: *const Chan, ntx: u8) LimitRuPage {
    var lmt: LimitRuPage = .{};
    const c = chan.channel;
    const offs: []const i32 = switch (chan.band_width) {
        .w20 => &.{0},
        .w40 => &.{ -2, 2 },
        .w80 => &.{ -6, -2, 2, 6 },
        .w160 => &.{ -14, -10, -6, -2, 2, 6, 10, 14 },
        .w320 => &.{},
    };
    for (offs, 0..) |o, i| {
        const cc = Lim.at(c, o);
        lmt.ru26[i] = readLimitRu(st, t, chan.band_type, RU26, ntx, cc);
        lmt.ru52[i] = readLimitRu(st, t, chan.band_type, RU52, ntx, cc);
        lmt.ru106[i] = readLimitRu(st, t, chan.band_type, RU106, ntx, cc);
        lmt.ru52_26[i] = readLimitRu(st, t, chan.band_type, RU52_26, ntx, cc);
        lmt.ru106_26[i] = readLimitRu(st, t, chan.band_type, RU106_26, ntx, cc);
    }
    return lmt;
}

/// `rtw89_phy_set_txpwr_limit_ru_be`.
pub fn setLimitRu(io: anytype, pst: *const phy.State, st: *const State, t: *const phy.Tables, chan: *const Chan, phy_idx: u8) void {
    var addr: u32 = r.R_BE_PWR_RU_LMT;
    var ntx: u8 = 0;
    while (ntx < NTX_NUM) : (ntx += 1) {
        const lmt = fillLimitRu(st, t, chan, ntx);
        const p: *const [LIMIT_RU_PAGE_SIZE]i8 = @ptrCast(&lmt);
        var j: usize = 0;
        while (j < LIMIT_RU_PAGE_SIZE) : (j += 4) {
            txpwrW32(io, pst, phy_idx, addr, pack4(p[j..][0..4].*));
            addr += 4;
        }
    }
}

/// `rtw8922a_set_txpwr_ref`.
pub fn setRef(io: anytype, pst: *const phy.State, phy_idx: u8) void {
    txpwrMask(io, pst, phy_idx, r.R_BE_PWR_REF_CTRL, r.B_BE_PWR_REF_CTRL_OFDM, 0);
    txpwrMask(io, pst, phy_idx, r.R_BE_PWR_REF_CTRL, r.B_BE_PWR_REF_CTRL_CCK, 0);
}

/// `rtw8922a_set_txpwr_diff`, with no antenna gain table: both paths the
/// same.
pub fn setDiff(io: anytype, pst: *const phy.State, phy_idx: u8) void {
    const RegDef = struct { addr: u32, mask: u32 };
    const txpwr_ref = [2][3]RegDef{
        .{
            .{ .addr = r.R_TXAGC_REF_DBM_P0, .mask = r.B_TXAGC_OFDM_REF_DBM_P0 },
            .{ .addr = r.R_TXAGC_REF_DBM_P0, .mask = r.B_TXAGC_CCK_REF_DBM_P0 },
            .{ .addr = r.R_TSSI_K_P0, .mask = r.B_TSSI_K_OFDM_P0 },
        },
        .{
            .{ .addr = r.R_TXAGC_REF_DBM_RF1_P0, .mask = r.B_TXAGC_OFDM_REF_DBM_RF1_P0 },
            .{ .addr = r.R_TXAGC_REF_DBM_RF1_P0, .mask = r.B_TXAGC_CCK_REF_DBM_RF1_P0 },
            .{ .addr = r.R_TSSI_K_RF1_P0, .mask = r.B_TSSI_K_OFDM_RF1_P0 },
        },
    };
    const path_ofst = [2]u32{ 0x0, 0x100 };
    const tssi_k_base: u32 = 0x12;
    // The first cut's reference is 16 dB, in the RF's quarter dB.
    const pwr_ref: u32 = if (pst.cv == 0) 16 << 2 else 0;
    const ref = &txpwr_ref[phy_idx];
    for (path_ofst) |o| {
        phy.wmask(io, ref[0].addr + o, ref[0].mask, pwr_ref);
        phy.wmask(io, ref[1].addr + o, ref[1].mask, pwr_ref);
        phy.wmask(io, ref[2].addr + o, ref[2].mask, tssi_k_base);
    }
}

/// `rtw8922a_set_txpwr_sar_diff`, with no SAR table: the most.
pub fn setSarDiff(io: anytype, phy_idx: u8) void {
    if (phy_idx != 0) return;
    const sar_rf: u32 = @intCast(SAR_TXPWR_MAC_MAX << 1);
    phy.wmask(io, r.R_P0_TXPWRB_BE, r.B_TXPWRB_MAX_BE, sar_rf);
    phy.wmask(io, r.R_P1_TXPWRB_BE, r.B_TXPWRB_MAX_BE, sar_rf);
}

/// `rtw8922a_set_txpwr`: everything for a channel.
pub fn setTxpwr(io: anytype, pst: *const phy.State, st: *const State, t: *const phy.Tables, chan: *const Chan, phy_idx: u8) void {
    setByrate(io, pst, st, chan, phy_idx);
    setOffset(io, pst, st, chan, phy_idx);
    // `rtw8922a_set_tx_shape`.
    const shape = txShapeIdx(st, t, chan.band_type, RS_OFDM);
    phy.widx(io, pst, r.R_BEDGE3, r.B_BEDGE_CFG, @intFromBool(shape != 0), phy_idx);
    setLimit(io, pst, st, t, chan, phy_idx);
    setLimitRu(io, pst, st, t, chan, phy_idx);
    setDiff(io, pst, phy_idx);
    setRef(io, pst, phy_idx);
    setSarDiff(io, phy_idx);
}
