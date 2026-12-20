//! The RTL8922AE's baseband and radio: how their registers are reached,
//! the tables of the firmware file applied to them, what is set once after
//! the firmware runs, and a channel set. The steps and values are those of
//! Linux's `rtw89` (`phy.c`, `phy_be.c`, `rtw8922a.c`, `rtw8922a_rfk.c`),
//! each function naming the one it follows.
//!
//! Everything here takes the register access (`rtw89_io.zig`'s `Io`) and
//! the radio's state; nothing here sends a command to the firmware but the
//! radio table's pages, through the `sender` it is given.

const std = @import("std");
const r = @import("rtw89_regs_phy.zig");
const fw = @import("rtw89_fw.zig");
const ch = @import("rtw89_chan.zig");

pub const Chan = ch.Chan;

/// Where the baseband's registers start in the card's (`cr_base`).
pub const CR_BASE: u32 = 0x20000;
/// What band 1's MAC registers are above band 0's.
pub const MAC_BAND1_OFFSET: u32 = 0x4000;

pub const RFREG_MASK: u32 = 0xfffff;
pub const INV_RF_DATA: u32 = 0xffffffff;
/// An RF register reached through the baseband's window and not the
/// serial interface has this bit in its address.
pub const RF_ADDR_ADSEL: u32 = 1 << 16;

pub const PATH_A: u8 = 0;
pub const PATH_B: u8 = 1;
pub const PATH_AB: u8 = 2;
pub const PATH_NUM = 2;
// `enum rtw89_rf_path_bit`.
pub const RF_A: u8 = 1;
pub const RF_B: u8 = 2;
pub const RF_AB: u8 = 3;
pub const RF_CD: u8 = 0xC;

/// How the two basebands share the two radio paths
/// (`enum rtw89_mlo_dbcc_mode`).
pub const Mode = enum(u32) {
    not_support = 1,
    m0_plus_2_1rf = 0x1020,
    m0_plus_2_2rf = 0x2020,
    m1_plus_1_1rf = 0x1011,
    m1_plus_1_2rf = 0x2011,
    m2_plus_0_1rf = 0x1002,
    m2_plus_0_2rf = 0x2002,
    m2_plus_2_2rf = 0x2022,
    dbcc_legacy = 0xffffffff,
};

/// Whether the second baseband (PHY 1, with MAC band 1) is in use, and the
/// sharing. Both basebands on one link's two paths is what one link on
/// band 0 uses.
pub const Config = struct {
    dbcc_en: bool = false,
    mlo_dbcc_mode: Mode = .m2_plus_0_1rf,
};

// `enum rtw89_phy_gain_band_be`, `enum rtw89_phy_bb_bw_be`.
pub const GAIN_BAND_NR = 12;
pub const BB_BW_NR = 2;
pub const LNA_GAIN_NUM = 7;
pub const TIA_GAIN_NUM = 2;
pub const TIA_LNA_OP1DB_NUM = 8;

/// The receive gains the BB gain table gives
/// (`struct rtw89_phy_bb_gain_info_be`).
pub const BbGain = struct {
    lna_gain: [GAIN_BAND_NR][BB_BW_NR][PATH_NUM][LNA_GAIN_NUM]i8 = @splat(@splat(@splat(@splat(0)))),
    tia_gain: [GAIN_BAND_NR][BB_BW_NR][PATH_NUM][TIA_GAIN_NUM]i8 = @splat(@splat(@splat(@splat(0)))),
    lna_op1db: [GAIN_BAND_NR][BB_BW_NR][PATH_NUM][LNA_GAIN_NUM]i8 = @splat(@splat(@splat(@splat(0)))),
    tia_lna_op1db: [GAIN_BAND_NR][BB_BW_NR][PATH_NUM][TIA_LNA_OP1DB_NUM]i8 = @splat(@splat(@splat(@splat(0)))),
    rpl_ofst_20: [GAIN_BAND_NR][PATH_NUM][1]i8 = @splat(@splat(@splat(0))),
    rpl_ofst_40: [GAIN_BAND_NR][PATH_NUM][2]i8 = @splat(@splat(@splat(0))),
    rpl_ofst_80: [GAIN_BAND_NR][PATH_NUM][4]i8 = @splat(@splat(@splat(0))),
    rpl_ofst_160: [GAIN_BAND_NR][PATH_NUM][8]i8 = @splat(@splat(@splat(0))),
};

// `enum rtw89_gain_offset`.
pub const GAIN_OFFSET_2G_CCK = 0;
pub const GAIN_OFFSET_2G_OFDM = 1;
pub const GAIN_OFFSET_NR = 13;

/// The receive gain offsets the efuse gives (`struct rtw89_phy_efuse_gain`).
pub const EfuseGain = struct {
    offset: [PATH_NUM][GAIN_OFFSET_NR]i8 = @splat(@splat(0)),
    offset_valid: bool = false,
};

/// A channel the calibration tables remember (`struct rtw89_rfk_mcc_info_data`).
pub const RFK_CHS_NR = 3;
pub const RfkMcc = struct {
    ch: [RFK_CHS_NR]u8 = @splat(0),
    band: [RFK_CHS_NR]u8 = @splat(0),
    bw: [RFK_CHS_NR]u8 = @splat(0),
    rf18: [RFK_CHS_NR]u32 = @splat(0),
    table_idx: u8 = 0,
};

/// The radio's state between calls.
pub const State = struct {
    cfg: Config = .{},
    /// The chip's cut and its board's RF front end type.
    cv: u8 = 0,
    rfe_type: u8 = 0,
    bb_gain: BbGain = .{},
    efuse_gain: EfuseGain = .{},
    rfk_mcc: [PATH_NUM]RfkMcc = .{ .{}, .{} },
    /// The channel set (per baseband), none before the first.
    chan: [2]?Chan = .{ null, null },
    /// What a table could not be applied for (for the log): a table with
    /// no headline for this board, a condition without its branch.
    table_faults: u32 = 0,
    /// RF registers the serial interface did not take in time.
    rf_faults: u32 = 0,
    /// Pages of the radio's tables the firmware was given.
    rf_pages_sent: u32 = 0,
    /// The firmware keeps one list of calibrated channels for both paths
    /// (`RFK_PRE_NOTIFY_MCC_V1`), not one per path.
    rfk_shared_tbl: bool = false,
};

// Register access (`rtw89_phy_write32*`, `rtw89_phy_read32*`).

pub fn w32(io: anytype, addr: u32, val: u32) void {
    io.w32(CR_BASE + addr, val);
}
pub fn r32(io: anytype, addr: u32) u32 {
    return io.r32(CR_BASE + addr);
}
pub fn wmask(io: anytype, addr: u32, mask: u32, val: u32) void {
    io.mask32(CR_BASE + addr, mask, val);
}
pub fn rmask(io: anytype, addr: u32, mask: u32) u32 {
    return io.get32(CR_BASE + addr, mask);
}
pub fn set(io: anytype, addr: u32, bits: u32) void {
    io.set32(CR_BASE + addr, bits);
}
pub fn clr(io: anytype, addr: u32, bits: u32) void {
    io.clr32(CR_BASE + addr, bits);
}

/// A signed value as a register field takes it: sign-extended, the field's
/// mask cutting it.
pub fn sv(v: i32) u32 {
    return @bitCast(v);
}

/// What PHY 1's copy of a baseband register is above PHY 0's
/// (`rtw89_phy0_phy1_offset_be`).
pub fn phy1Offset(addr: u32) u32 {
    const page = addr >> 8;
    if ((page >= 0x4 and page <= 0xF) or
        (page >= 0x20 and page <= 0x2B) or
        (page >= 0x40 and page <= 0x4f) or
        (page >= 0x60 and page <= 0x6f) or
        (page >= 0xE4 and page <= 0xE5) or
        (page >= 0xE8 and page <= 0xED))
        return 0x1000;
    return 0;
}

fn idxAddr(st: *const State, addr: u32, phy_idx: u8) u32 {
    if (st.cfg.dbcc_en and phy_idx == 1) return addr + phy1Offset(addr);
    return addr;
}

/// `rtw89_phy_write32_idx`.
pub fn widx(io: anytype, st: *const State, addr: u32, mask: u32, val: u32, phy_idx: u8) void {
    wmask(io, idxAddr(st, addr, phy_idx), mask, val);
}
pub fn ridx(io: anytype, st: *const State, addr: u32, mask: u32, phy_idx: u8) u32 {
    return rmask(io, idxAddr(st, addr, phy_idx), mask);
}

/// `rtw89_phy_set_phy_regs`: both basebands when both are in use.
pub fn setRegs(io: anytype, st: *const State, addr: u32, mask: u32, val: u32) void {
    widx(io, st, addr, mask, val, 0);
    if (st.cfg.dbcc_en) widx(io, st, addr, mask, val, 1);
}

/// A MAC register of band `idx` (`rtw89_mac_reg_by_idx`).
pub fn macReg(base: u32, idx: u8) u32 {
    return if (idx == 0) base else base + MAC_BAND1_OFFSET;
}

// The radio's registers (`rtw89_phy_read_rf_v2`, `rtw89_phy_write_rf_v2`).

const rf_base_addr = [PATH_NUM]u32{ 0xe000, 0xf000 };
const hwsi_ctl = [PATH_NUM]u32{ 0x2ADC, 0x2BDC };
const hwsi_val = [PATH_NUM]u32{ 0x2C24, 0x2D24 };
const hwsi_data = [PATH_NUM]u32{ 0x2AE0, 0x2BE0 };
const HWSI_TIMEOUT_US = 3800;

fn rfReadFull(io: anytype, path: u8, addr: u32) u32 {
    wmask(io, hwsi_ctl[path], r.B_HWSI_ADD_CTL_MASK, 0x1);
    _ = io.poll32(CR_BASE + hwsi_val[path], r.B_HWSI_VAL_BUSY, 0, 1, HWSI_TIMEOUT_US) catch return INV_RF_DATA;
    wmask(io, hwsi_ctl[path], r.B_HWSI_ADD_MASK, addr);
    wmask(io, hwsi_ctl[path], r.B_HWSI_ADD_RD, 0x1);
    io.delayUs(2);
    var val: u32 = INV_RF_DATA;
    if (io.poll32(CR_BASE + hwsi_val[path], r.B_HWSI_VAL_RDONE, r.B_HWSI_VAL_RDONE, 1, HWSI_TIMEOUT_US)) |_| {
        val = rmask(io, hwsi_val[path], RFREG_MASK);
    } else |_| {}
    wmask(io, hwsi_ctl[path], r.B_HWSI_ADD_POLL_MASK, 0);
    return val;
}

fn rfWriteFull(io: anytype, path: u8, addr: u32, data: u32) bool {
    _ = io.poll32(CR_BASE + hwsi_val[path], r.B_HWSI_VAL_BUSY, 0, 1, HWSI_TIMEOUT_US) catch return false;
    w32(io, hwsi_data[path], fld(r.B_HWSI_DATA_ADDR, addr) | fld(r.B_HWSI_DATA_VAL, data));
    return true;
}

fn fld(mask: u32, v: u32) u32 {
    return (v << @intCast(@ctz(mask))) & mask;
}

/// An RF register's field read; `INV_RF_DATA` when the interface is stuck.
pub fn rfRead(io: anytype, path: u8, addr: u32, mask: u32) u32 {
    if (path >= PATH_NUM) return INV_RF_DATA;
    if (addr & RF_ADDR_ADSEL != 0) {
        return rmask(io, rf_base_addr[path] + ((addr & 0xff) << 2), mask & RFREG_MASK);
    }
    const val = rfReadFull(io, path, addr);
    return (val & mask) >> @intCast(@ctz(mask));
}

/// An RF register's field written. False: the interface did not take it.
pub fn rfWrite(io: anytype, path: u8, addr: u32, mask: u32, data: u32) bool {
    if (path >= PATH_NUM) return false;
    if (addr & RF_ADDR_ADSEL != 0) {
        wmask(io, rf_base_addr[path] + ((addr & 0xff) << 2), mask & RFREG_MASK, data);
        io.delayUs(1);
        return true;
    }
    var val = data;
    if (mask != RFREG_MASK) {
        val = rfReadFull(io, path, addr);
        val &= ~mask;
        val |= (data << @intCast(@ctz(mask))) & mask;
    }
    return rfWriteFull(io, path, addr, val);
}

fn rfW(io: anytype, st: *State, path: u8, addr: u32, mask: u32, data: u32) void {
    if (!rfWrite(io, path, addr, mask, data)) st.rf_faults += 1;
}

// The firmware file's tables.

fn le32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}

/// A table of the file with its entries' place and size
/// (`struct rtw89_txpwr_conf`).
pub const Conf = struct {
    rfe_type: u8 = 0,
    ent_sz: u8 = 0,
    num_ents: u32 = 0,
    data: ?[]const u8 = null,

    pub fn valid(c: *const Conf) bool {
        return c.data != null;
    }
};

/// The radio's tables in the firmware file, found as Linux takes them
/// (`rtw89_fw_recognize_elements` with `rtw89_build_phy_tbl_from_elm`,
/// `rtw89_fw_recognize_txpwr_from_elm`, `rtw89_recognize_regd_from_elm`,
/// `rtw89_build_txpwr_trk_tbl_from_elm`). The slices are the file's: it
/// stays in memory as long as the radio is used.
pub const Tables = struct {
    bb: ?[]const u8 = null,
    bb_gain: ?[]const u8 = null,
    /// By the slot the element names; the path is the element id's.
    radio: [PATH_NUM]?[]const u8 = .{ null, null },
    radio_path: [PATH_NUM]u8 = .{ 0, 0 },
    nctl: ?[]const u8 = null,
    byrate: Conf = .{},
    lmt: [ch.BAND_NUM]Conf = .{ .{}, .{}, .{} },
    lmt_ru: [ch.BAND_NUM]Conf = .{ .{}, .{}, .{} },
    tx_shape_lmt: Conf = .{},
    tx_shape_lmt_ru: Conf = .{},
    /// The countries' rules: entries of `regd_ent_sz` bytes.
    regd: ?[]const u8 = null,
    regd_ent_sz: u8 = 0,
    regd_num: u32 = 0,
    /// The power tracking tables: which are there, and their rows.
    trk_bitmap: u32 = 0,
    trk: ?[]const u8 = null,

    pub const DFLT_RFE_TYPE: u8 = 0x0;
    pub const REGD_MAX_COUNTRY_NUM = 255;

    /// `aid` is the chip's id as the XTAL SI gives it; an element made for
    /// another is passed over.
    pub fn find(file: []const u8, rfe_type: u8, aid: u16) fw.Error!Tables {
        var t: Tables = .{};
        var els = try fw.Elements.init(file);
        while (els.next()) |el| {
            if (el.aid != 0 and el.aid != aid) continue;
            const id = std.enums.fromInt(fw.ElementId, el.id) orelse continue;
            switch (id) {
                .bb_reg => if (t.bb == null) {
                    t.bb = el.body;
                },
                .bb_gain => if (t.bb_gain == null) {
                    t.bb_gain = el.body;
                },
                .radio_a, .radio_b => {
                    const slot = el.priv[0];
                    if (slot < PATH_NUM and t.radio[slot] == null) {
                        t.radio[slot] = el.body;
                        t.radio_path[slot] = if (id == .radio_a) PATH_A else PATH_B;
                    }
                },
                .rf_nctl => if (t.nctl == null) {
                    t.nctl = el.body;
                },
                .txpwr_byrate => takeConf(&t.byrate, el, rfe_type),
                .txpwr_lmt_2ghz => takeConf(&t.lmt[0], el, rfe_type),
                .txpwr_lmt_5ghz => takeConf(&t.lmt[1], el, rfe_type),
                .txpwr_lmt_6ghz => takeConf(&t.lmt[2], el, rfe_type),
                .txpwr_lmt_ru_2ghz => takeConf(&t.lmt_ru[0], el, rfe_type),
                .txpwr_lmt_ru_5ghz => takeConf(&t.lmt_ru[1], el, rfe_type),
                .txpwr_lmt_ru_6ghz => takeConf(&t.lmt_ru[2], el, rfe_type),
                .tx_shape_lmt => takeConf(&t.tx_shape_lmt, el, rfe_type),
                .tx_shape_lmt_ru => takeConf(&t.tx_shape_lmt_ru, el, rfe_type),
                .regd => {
                    // (The header's 8 bytes: 3 reserved, the entry size,
                    // the count. A later element replaces an earlier.)
                    const n = le32(&el.priv, 4);
                    const sz = el.priv[3];
                    if (n > REGD_MAX_COUNTRY_NUM) continue;
                    if (@as(u64, n) * sz > el.body.len) continue;
                    t.regd = el.body;
                    t.regd_ent_sz = sz;
                    t.regd_num = n;
                },
                .txpwr_trk => {
                    // (Linux takes it only when all 16 tables are there.)
                    const bitmap = le32(&el.priv, 0);
                    if (bitmap & 0xffff != 0xffff) continue;
                    t.trk_bitmap = bitmap;
                    t.trk = el.body;
                },
                else => {},
            }
        }
        return t;
    }

    fn takeConf(conf: *Conf, el: fw.Element, rfe_type: u8) void {
        // The header's 8 bytes: 2 reserved, the RFE type, the entry size,
        // the count.
        const el_rfe = el.priv[2];
        const take = el_rfe == rfe_type or
            (el_rfe == DFLT_RFE_TYPE and (!conf.valid() or conf.rfe_type == DFLT_RFE_TYPE));
        if (!take) return;
        const n = le32(&el.priv, 4);
        const sz = el.priv[3];
        // (Linux trusts the count; a table that says more than it has is
        // cut to what is there.)
        const fit: u32 = if (sz == 0) 0 else @intCast(@min(@as(u64, n), el.body.len / sz));
        conf.* = .{ .rfe_type = el_rfe, .ent_sz = sz, .num_ents = fit, .data = el.body };
    }
};

// A register table applied (`rtw89_phy_init_reg`, `rtw89_phy_sel_headline`).

const PHY_HEADLINE_VALID: u32 = 0xf;
const PHY_COND_BRANCH_IF: u32 = 0x8;
const PHY_COND_BRANCH_ELIF: u32 = 0x9;
const PHY_COND_BRANCH_ELSE: u32 = 0xa;
const PHY_COND_BRANCH_END: u32 = 0xb;
const PHY_COND_CHECK: u32 = 0x4;
const PHY_COND_DONT_CARE: u32 = 0xff;

fn regCount(tbl: []const u8) usize {
    return tbl.len / 8;
}
fn regAddr(tbl: []const u8, i: usize) u32 {
    return le32(tbl, i * 8);
}
fn regData(tbl: []const u8, i: usize) u32 {
    return le32(tbl, i * 8 + 4);
}

pub const Headline = struct { size: usize, idx: usize };

/// The headline of the table for this board: its lines say which RFE type
/// and cut each variant of the table is for. Null: none fits.
pub fn selHeadline(tbl: []const u8, rfe: u8, cv: u8) ?Headline {
    const n = regCount(tbl);
    var size: usize = 0;
    while (size < n) : (size += 1) {
        if (regAddr(tbl, size) >> 28 != PHY_HEADLINE_VALID) break;
    }
    if (size == 0) return .{ .size = 0, .idx = 0 };

    // The RFE type and the cut match.
    var compare = (@as(u32, rfe) << 16) | cv;
    for (0..size) |i| {
        if (regAddr(tbl, i) & 0x0fff_ffff == compare) return .{ .size = size, .idx = i };
    }
    // The RFE type matches, any cut.
    compare = (@as(u32, rfe) << 16) | PHY_COND_DONT_CARE;
    for (0..size) |i| {
        if (regAddr(tbl, i) & 0x0fff_ffff == compare) return .{ .size = size, .idx = i };
    }
    // The RFE type matches, the highest cut in the table.
    var cv_max: u32 = 0;
    var found: ?usize = null;
    for (0..size) |i| {
        const a = regAddr(tbl, i);
        if ((a >> 16) & 0xff == rfe and a & 0xff >= cv_max) {
            cv_max = a & 0xff;
            found = i;
        }
    }
    if (found) |i| return .{ .size = size, .idx = i };
    // Any RFE type, the highest cut (counted on from the last step's, as
    // Linux does).
    for (0..size) |i| {
        const a = regAddr(tbl, i);
        if ((a >> 16) & 0xff == PHY_COND_DONT_CARE and a & 0xff >= cv_max) {
            cv_max = a & 0xff;
            found = i;
        }
    }
    if (found) |i| return .{ .size = size, .idx = i };
    return null;
}

/// The table's lines for this board given to `ctx.config(addr, data)`, in
/// order. False: the table has no variant for the board, or is broken.
pub fn initReg(tbl: []const u8, rfe: u8, cv: u8, ctx: anytype) bool {
    const h = selHeadline(tbl, rfe, cv) orelse return false;
    const n = regCount(tbl);
    if (n == 0) return true;
    const cfg_target = regAddr(tbl, h.idx) & 0x0fff_ffff;
    var target: u32 = 0;
    var is_matched = true;
    var target_found = false;
    var i = h.size;
    while (i < n) : (i += 1) {
        const addr = regAddr(tbl, i);
        switch (addr >> 28) {
            PHY_COND_BRANCH_IF, PHY_COND_BRANCH_ELIF => target = addr & 0x0fff_ffff,
            PHY_COND_BRANCH_ELSE => {
                is_matched = false;
                if (!target_found) return false;
            },
            PHY_COND_BRANCH_END => {
                is_matched = true;
                target_found = false;
            },
            PHY_COND_CHECK => {
                if (target_found) {
                    is_matched = false;
                } else if (target == cfg_target) {
                    is_matched = true;
                    target_found = true;
                } else {
                    is_matched = false;
                    target_found = false;
                }
            },
            else => if (is_matched) ctx.config(addr, regData(tbl, i)),
        }
    }
    return true;
}

const BYPASS_CR_DATA: u32 = 0xbabecafe;

/// A table line's delay (`0xf9` to `0xfe`): true when the line was one.
fn tableDelay(io: anytype, addr: u32) bool {
    switch (addr) {
        0xfe => io.delayUs(50_000),
        0xfd => io.delayUs(5_000),
        0xfc => io.delayUs(1_000),
        0xfb => io.delayUs(50),
        0xfa => io.delayUs(5),
        0xf9 => io.delayUs(1),
        else => return false,
    }
    return true;
}

/// `rtw89_phy_config_bb_reg`.
fn BbRegCtx(comptime IoP: type) type {
    return struct {
        io: IoP,
        phy1: bool,
        pub fn config(c: @This(), addr: u32, data: u32) void {
            if (tableDelay(c.io, addr)) return;
            if (data == BYPASS_CR_DATA) return;
            w32(c.io, if (c.phy1) addr + phy1Offset(addr) else addr, data);
        }
    };
}

/// `rtw89_phy_config_bb_gain_be`: the table's lines are kept, not written;
/// a channel set writes the gains of its band.
fn BbGainCtx(comptime IoP: type) type {
    return struct {
        io: IoP,
        st: *State,
        pub fn config(c: @This(), addr: u32, data_in: u32) void {
            const gain = &c.st.bb_gain;
            var data = data_in;
            const typ: u8 = @truncate(addr);
            const path_bw: u8 = @truncate(addr >> 8);
            const gband: u8 = @truncate(addr >> 16);
            const cfg_type: u8 = @truncate(addr >> 24);
            const bw_type = path_bw >> 4;
            const path = path_bw & 0xf;
            if (bw_type >= BB_BW_NR) return;
            if (gband >= GAIN_BAND_NR) return;
            if (path >= PATH_NUM) return;
            if (addr >= 0xf9 and addr <= 0xfe) return;
            switch (cfg_type) {
                0 => switch (typ) {
                    0 => for (0..4) |i| {
                        gain.lna_gain[gband][bw_type][path][i] = @bitCast(@as(u8, @truncate(data)));
                        data >>= 8;
                    },
                    1 => for (4..7) |i| {
                        gain.lna_gain[gband][bw_type][path][i] = @bitCast(@as(u8, @truncate(data)));
                        data >>= 8;
                    },
                    2 => for (0..2) |i| {
                        gain.tia_gain[gband][bw_type][path][i] = @bitCast(@as(u8, @truncate(data)));
                        data >>= 8;
                    },
                    else => {},
                },
                1 => {
                    const sub0 = typ & 0xf;
                    const sub1 = typ >> 4;
                    switch (sub1) {
                        // `RTW89_CMAC_BW_20M` and on.
                        0 => gain.rpl_ofst_20[gband][path][0] = @bitCast(@as(u8, @truncate(data))),
                        1 => for (0..2) |i| {
                            gain.rpl_ofst_40[gband][path][i] = @bitCast(@as(u8, @truncate(data)));
                            data >>= 8;
                        },
                        2 => for (0..4) |i| {
                            gain.rpl_ofst_80[gband][path][i] = @bitCast(@as(u8, @truncate(data)));
                            data >>= 8;
                        },
                        3 => {
                            const ofst: usize = if (sub0 == 0) 0 else 4;
                            for (0..4) |i| {
                                gain.rpl_ofst_160[gband][path][i + ofst] = @bitCast(@as(u8, @truncate(data)));
                                data >>= 8;
                            }
                        },
                        else => {},
                    }
                },
                // The bypass gains are not used.
                2 => {},
                3 => switch (typ) {
                    0 => for (0..4) |i| {
                        gain.lna_op1db[gband][bw_type][path][i] = @bitCast(@as(u8, @truncate(data)));
                        data >>= 8;
                    },
                    1 => for (4..7) |i| {
                        gain.lna_op1db[gband][bw_type][path][i] = @bitCast(@as(u8, @truncate(data)));
                        data >>= 8;
                    },
                    2 => for (0..4) |i| {
                        gain.tia_lna_op1db[gband][bw_type][path][i] = @bitCast(@as(u8, @truncate(data)));
                        data >>= 8;
                    },
                    3 => for (4..8) |i| {
                        gain.tia_lna_op1db[gband][bw_type][path][i] = @bitCast(@as(u8, @truncate(data)));
                        data >>= 8;
                    },
                    else => {},
                },
                15 => widx(c.io, c.st, addr & 0xFFFFF, 0xffff0000, data, 0),
                else => {},
            }
        }
    };
}

/// The lines of the radio's table the firmware is given too
/// (`struct rtw89_fw_h2c_rf_reg_info`).
pub const RF_PAGE_SIZE = 500;
pub const RF_PAGE_NUM = 3;
pub const RfRegInfo = struct {
    words: [RF_PAGE_NUM * RF_PAGE_SIZE]u32 = undefined,
    curr_idx: u32 = 0,
    /// Lines beyond what the pages hold.
    dropped: u32 = 0,
};

/// `rtw89_phy_config_rf_reg_v1`.
fn RfRegCtx(comptime IoP: type) type {
    return struct {
        io: IoP,
        st: *State,
        path: u8,
        info: *RfRegInfo,
        pub fn config(c: @This(), addr: u32, data: u32) void {
            if (addr == 0xfe) {
                c.io.delayUs(50_000);
                return;
            }
            rfW(c.io, c.st, c.path, addr, RFREG_MASK, data);
            if (addr < 0x100) return;
            if (c.info.curr_idx >= c.info.words.len) {
                c.info.dropped += 1;
                return;
            }
            c.info.words[c.info.curr_idx] = (addr << 20) | data;
            c.info.curr_idx += 1;
        }
    };
}

// The H2C classes the radio's commands go by (category OUTSRC).
pub const H2C_CAT_OUTSRC: u32 = 0x2;
pub const H2C_CL_OUTSRC_RF_REG_A: u32 = 0x8;
pub const H2C_CL_OUTSRC_RF_REG_B: u32 = 0x9;
pub const H2C_CL_OUTSRC_RF_FW_NOTIFY: u32 = 0xa;
pub const H2C_CL_OUTSRC_RF_FW_RFK: u32 = 0xb;

/// The baseband's table written, and the gain table read
/// (`rtw89_phy_init_bb_reg`).
pub fn initBbReg(io: anytype, st: *State, t: *const Tables) void {
    const IoP = @TypeOf(io);
    if (t.bb) |tbl| {
        if (!initReg(tbl, st.rfe_type, st.cv, BbRegCtx(IoP){ .io = io, .phy1 = false })) st.table_faults += 1;
        if (st.cfg.dbcc_en) {
            if (!initReg(tbl, st.rfe_type, st.cv, BbRegCtx(IoP){ .io = io, .phy1 = true })) st.table_faults += 1;
        }
    }
    if (t.bb_gain) |tbl| {
        if (!initReg(tbl, st.rfe_type, st.cv, BbGainCtx(IoP){ .io = io, .st = st })) st.table_faults += 1;
    }
}

/// The radio's tables written, each path's lines of its second die given
/// to the firmware in pages (`rtw89_phy_init_rf_reg`,
/// `rtw89_phy_config_rf_reg_fw`, `rtw89_fw_h2c_rf_reg`).
/// `sender.sendOutsrc(class, func, body)` sends one command.
pub fn initRfReg(io: anytype, st: *State, t: *const Tables, sender: anytype) void {
    const IoP = @TypeOf(io);
    var info: RfRegInfo = .{};
    for (0..PATH_NUM) |slot| {
        const tbl = t.radio[slot] orelse continue;
        const path = t.radio_path[slot];
        info.curr_idx = 0;
        if (!initReg(tbl, st.rfe_type, st.cv, RfRegCtx(IoP){ .io = io, .st = st, .path = path, .info = &info })) st.table_faults += 1;
        if (info.dropped != 0) {
            st.table_faults += 1;
            info.dropped = 0;
        }
        var remain = info.curr_idx;
        var page: u32 = 0;
        const class = if (path == PATH_A) H2C_CL_OUTSRC_RF_REG_A else H2C_CL_OUTSRC_RF_REG_B;
        while (page < RF_PAGE_NUM and remain != 0) : (page += 1) {
            const len: u32 = @min(remain, RF_PAGE_SIZE);
            var buf: [RF_PAGE_SIZE * 4]u8 = undefined;
            for (0..len) |i| std.mem.writeInt(u32, buf[i * 4 ..][0..4], info.words[page * RF_PAGE_SIZE + i], .little);
            sender.sendOutsrc(class, page, buf[0 .. len * 4]) catch {
                st.table_faults += 1;
                break;
            };
            st.rf_pages_sent += 1;
            remain -= len;
        }
    }
}

/// `rtw8922a_bb_postinit`.
pub fn bbPostinit(io: anytype, st: *const State, phy_idx: u8) void {
    const bootrdy = [2]u32{ r.B_BE_BOOT_RDY0, r.B_BE_BOOT_RDY1 };
    const bbrst = [2]u32{ r.B_BE_FEN_BBPLAT_RSTB, r.B_BE_FEN_BB1PLAT_RSTB };
    if (phy_idx == 0) io.set32(r.R_BE_FEN_RST_ENABLE, bootrdy[phy_idx]);
    io.set32(r.R_BE_FEN_RST_ENABLE, bbrst[phy_idx]);
    set(io, r.R_BBCLK, r.B_CLK_640M);
    clr(io, r.R_TXSCALE, r.B_TXFCTR_EN);
    setRegs(io, st, r.R_TXFCTR, r.B_TXFCTR_THD, 0x200);
    setRegs(io, st, r.R_SLOPE, r.B_EHT_RATE_TH, 0xA);
    setRegs(io, st, r.R_BEDGE, r.B_HE_RATE_TH, 0xA);
    setRegs(io, st, r.R_BEDGE2, r.B_HT_VHT_TH, 0xAAA);
    setRegs(io, st, r.R_BEDGE, r.B_EHT_MCS14, 0x1);
    setRegs(io, st, r.R_BEDGE2, r.B_EHT_MCS15, 0x1);
    setRegs(io, st, r.R_BEDGE3, r.B_EHTTB_EN, 0x0);
    setRegs(io, st, r.R_BEDGE3, r.B_HEERSU_EN, 0x0);
    setRegs(io, st, r.R_BEDGE3, r.B_HEMU_EN, 0x0);
    setRegs(io, st, r.R_BEDGE3, r.B_TB_EN, 0x0);
    setRegs(io, st, r.R_SU_PUNC, r.B_SU_PUNC_EN, 0x1);
    setRegs(io, st, r.R_BEDGE5, r.B_HWGEN_EN, 0x1);
    setRegs(io, st, r.R_BEDGE5, r.B_PWROFST_COMP, 0x1);
    setRegs(io, st, r.R_MAG_AB, r.B_BY_SLOPE, 0x1);
    setRegs(io, st, r.R_MAG_A, r.B_MGA_AEND, 0xe0);
    setRegs(io, st, r.R_MAG_AB, r.B_MAG_AB, 0xe0c000);
    setRegs(io, st, r.R_SLOPE, r.B_SLOPE_A, 0x3FE0);
    setRegs(io, st, r.R_SLOPE, r.B_SLOPE_B, 0x3FE0);
    setRegs(io, st, r.R_SC_CORNER, r.B_SC_CORNER, 0x200);
    widx(io, st, r.R_UDP_COEEF, r.B_UDP_COEEF, 0x0, phy_idx);
    widx(io, st, r.R_UDP_COEEF, r.B_UDP_COEEF, 0x1, phy_idx);
}

/// `rtw8922a_ctrl_afe_dac`.
fn ctrlAfeDac(io: anytype, bw: ch.Width, path: u8) void {
    const ofst: u32 = if (path == PATH_B) 0x100 else 0;
    switch (bw) {
        .w20, .w40, .w80 => {
            wmask(io, r.R_AFEDAC0 + ofst, r.B_AFEDAC0, 0xE);
            wmask(io, r.R_AFEDAC1 + ofst, r.B_AFEDAC1, 0x7);
        },
        .w160 => {
            wmask(io, r.R_AFEDAC0 + ofst, r.B_AFEDAC0, 0xD);
            wmask(io, r.R_AFEDAC1 + ofst, r.B_AFEDAC1, 0x6);
        },
        else => {},
    }
}

/// The channels the two paths are on (`rtw89_entity_get_conf`): each
/// baseband's own when both are in use, else the one in use for both.
/// Before any is set it is Linux's default, channel 1 at 20 MHz.
pub fn entityChans(st: *const State) [2]Chan {
    const dflt = ch.create(1, 1, .g2, .w20);
    const c0 = st.chan[0] orelse dflt;
    const c1 = st.chan[1] orelse c0;
    return switch (st.cfg.mlo_dbcc_mode) {
        .m1_plus_1_1rf, .m1_plus_1_2rf, .dbcc_legacy => .{ c0, c1 },
        .m0_plus_2_1rf, .m0_plus_2_2rf => .{ c1, c1 },
        else => .{ c0, c0 },
    };
}

/// `rtw8922a_ctrl_mlo`.
pub fn ctrlMlo(io: anytype, st: *const State, mode: Mode) void {
    switch (mode) {
        .m1_plus_1_1rf, .dbcc_legacy => {
            wmask(io, r.R_DBCC, r.B_DBCC_EN, 0x1);
            wmask(io, r.R_DBCC_FA, r.B_DBCC_FA, 0x0);
        },
        .m2_plus_0_1rf, .m0_plus_2_1rf, .not_support => {
            wmask(io, r.R_DBCC, r.B_DBCC_EN, 0x0);
            wmask(io, r.R_DBCC_FA, r.B_DBCC_FA, 0x1);
        },
        else => return,
    }
    const chans = entityChans(st);
    ctrlAfeDac(io, chans[0].band_width, PATH_A);
    ctrlAfeDac(io, chans[1].band_width, PATH_B);
    wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0x6180);
    switch (mode) {
        .m2_plus_0_1rf => {
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xBBAB);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xABA9);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xEBA9);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xEAA9);
        },
        .m0_plus_2_1rf => {
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xBBAB);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xAFFF);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xEFFF);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xEEFF);
        },
        .m1_plus_1_1rf, .dbcc_legacy => {
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0x7BAB);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0x3BAB);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0x3AAB);
        },
        else => {
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0x180);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0x0);
        },
    }
}

/// `rtw8922a_bb_sethw`.
pub fn bbSethw(io: anytype, st: *const State) void {
    clr(io, r.R_EN_SND_WO_NDP, r.B_EN_SND_WO_NDP);
    clr(io, r.R_EN_SND_WO_NDP_C1, r.B_EN_SND_WO_NDP);
    io.mask32(r.R_BE_PWR_BOOST, r.B_BE_PWR_CTRL_SEL, 0);
    if (st.cfg.dbcc_en) io.mask32(macReg(r.R_BE_PWR_BOOST, 1), r.B_BE_PWR_CTRL_SEL, 0);
    ctrlMlo(io, st, st.cfg.mlo_dbcc_mode);
}

// `enum rtw89_phy_status_bitmap`, and the status elements' numbers.
const PHYSTS_RSVD_9 = 9;
const PHYSTS_HE_MU = 6;
const PHYSTS_VHT_MU = 7;
const PHYSTS_TRIG_BASE_PPDU = 10;
const PHYSTS_CCK_PKT = 11;
const PHYSTS_HT_PKT = 13;
const PHYSTS_EHT_PKT = 16;
const PHYSTS_BITMAP_NUM = 17;
const PHYSTS_IE01_CMN_OFDM = 1;
const PHYSTS_IE04_CMN_EXT_PATH_A = 4;
const PHYSTS_IE07_CMN_EXT_PATH_D = 7;
const PHYSTS_IE13_DL_MU_DEF = 13;
const PHYSTS_IE20_DBG_OFDM_FD_USER_SEG_0 = 20;

fn physBitmapAddr(page_in: u32) u32 {
    if (page_in == PHYSTS_EHT_PKT) return r.R_PHY_STS_BITMAP_EHT;
    const page = if (page_in > PHYSTS_RSVD_9) page_in - 1 else page_in;
    return r.R_PHY_STS_BITMAP_ADDR_START + (page << 2);
}

/// Which elements a frame's PHY status carries, per kind of frame
/// (`rtw89_physts_parsing_init`, as outside monitor mode).
pub fn physParsingInit(io: anytype, st: *const State, phy_idx: u8) void {
    // (No report of a frame that failed.)
    widx(io, st, r.R_PLCP_HISTOGRAM, r.B_STS_DIS_TRIG_BY_FAIL, 1, phy_idx);
    widx(io, st, r.R_PLCP_HISTOGRAM, r.B_STS_DIS_TRIG_BY_BRK, 1, phy_idx);
    var i: u32 = 0;
    while (i < PHYSTS_BITMAP_NUM) : (i += 1) {
        if (i == PHYSTS_RSVD_9) continue;
        const addr = physBitmapAddr(i);
        var val = ridx(io, st, addr, 0xffff_ffff, phy_idx);
        if (i == PHYSTS_HE_MU or i == PHYSTS_VHT_MU) {
            val |= 1 << PHYSTS_IE13_DL_MU_DEF;
        } else if (i == PHYSTS_TRIG_BASE_PPDU) {
            val |= (1 << PHYSTS_IE13_DL_MU_DEF) | (1 << PHYSTS_IE01_CMN_OFDM);
        } else if (i >= PHYSTS_CCK_PKT) {
            val &= ~@as(u32, 0xF0);
            if (i == PHYSTS_CCK_PKT) {
                val |= 1 << PHYSTS_IE01_CMN_OFDM;
            } else if (i >= PHYSTS_HT_PKT) {
                val |= 1 << PHYSTS_IE20_DBG_OFDM_FD_USER_SEG_0;
            }
        }
        widx(io, st, addr, 0xffff_ffff, val, phy_idx);
    }
}

/// How many stations the card keeps power settings for.
pub const SUPPORT_MACID_NUM = 32;

/// The transmit power unit's registers of one band cleared
/// (`__rtw89_phy_bb_wrap_init_be`).
pub fn bbWrapInit(io: anytype, mac_idx: u8) void {
    var cr: u32 = r.R_BE_PWR_MACID_PATH_BASE;
    for (0..SUPPORT_MACID_NUM) |_| {
        io.w32(cr, 0);
        cr += 4;
    }
    cr = r.R_BE_PWR_MACID_LMT_BASE;
    for (0..SUPPORT_MACID_NUM) |_| {
        io.w32(cr, 0);
        cr += 4;
    }

    // `rtw89_phy_bb_wrap_tpu_set_all`.
    io.mask32(macReg(r.R_BE_PWR_FTM_SS, mac_idx), r.B_BE_PWR_BY_RATE_DBW_ON, 0x3);
    var addr: u32 = r.R_BE_PWR_BY_RATE;
    while (addr <= r.R_BE_PWR_BY_RATE_END) : (addr += 4) io.w32(macReg(addr, mac_idx), 0);
    addr = r.R_BE_PWR_RULMT_START;
    while (addr <= r.R_BE_PWR_RULMT_END) : (addr += 4) io.w32(macReg(addr, mac_idx), 0);
    addr = r.R_BE_PWR_RATE_OFST_CTRL;
    while (addr <= r.R_BE_PWR_RATE_OFST_END) : (addr += 4) io.w32(macReg(addr, mac_idx), 0);
    io.mask32(macReg(r.R_BE_PWR_REF_CTRL, mac_idx), r.B_BE_PWR_OFST_LMT_DB, 0);
    io.mask32(macReg(r.R_BE_PWR_OFST_LMTBF, mac_idx), r.B_BE_PWR_OFST_LMTBF_DB, 0);
    io.mask32(macReg(r.R_BE_PWR_RATE_CTRL, mac_idx), r.B_BE_PWR_OFST_BYRATE_DB, 0);
    io.mask32(macReg(r.R_BE_PWR_OFST_RULMT, mac_idx), r.B_BE_PWR_OFST_RULMT_DB, 0);
    io.mask32(macReg(r.R_BE_PWR_OFST_SW, mac_idx), r.B_BE_PWR_OFST_SW_DB, 0);

    // `rtw89_phy_bb_wrap_force_cr_init`.
    io.mask32(macReg(r.R_BE_PWR_FORCE_LMT, mac_idx), r.B_BE_PWR_FORCE_LMT_ON, 0);
    io.mask32(macReg(r.R_BE_PWR_RATE_CTRL, mac_idx), r.B_BE_FORCE_PWR_BY_RATE_EN, 0);
    io.mask32(macReg(r.R_BE_PWR_OFST_RULMT, mac_idx), r.B_BE_PWR_FORCE_RU_ENON, 0);
    io.mask32(macReg(r.R_BE_PWR_OFST_RULMT, mac_idx), r.B_BE_PWR_FORCE_RU_ON, 0);
    io.mask32(macReg(r.R_BE_PWR_FORCE_MACID, mac_idx), r.B_BE_PWR_FORCE_MACID_ALL, 0);
    io.mask32(macReg(r.R_BE_PWR_COEX_CTRL, mac_idx), r.B_BE_PWR_FORCE_COEX_ON, 0);
    io.mask32(macReg(r.R_BE_PWR_BOOST, mac_idx), r.B_BE_PWR_FORCE_RATE_ON, 0);

    // `rtw89_phy_bb_wrap_ftm_init`.
    io.w32(macReg(r.R_BE_PWR_FTM, mac_idx), 0xE4E431);
    io.mask32(macReg(r.R_BE_PWR_FTM_SS, mac_idx), 0x7, 0);
}

/// `rtw89_phy_bb_wrap_listen_path_en_init`: band 1's, which Linux sets
/// only with that band's MAC on.
pub fn bbWrapListenPath(io: anytype) void {
    io.mask32(macReg(r.R_BE_PWR_LISTEN_PATH, 1), r.B_BE_PWR_LISTEN_PATH_EN, 0x2);
}

/// `rtw89_phy_bb_wrap_ul_pwr`: both bands' whichever is in use, as Linux
/// writes them.
pub fn bbWrapUlPwr(io: anytype) void {
    var mac_idx: u8 = 0;
    while (mac_idx < 2) : (mac_idx += 1) {
        io.w32(macReg(r.R_BE_PWR_RSSI_TARGET_LMT, mac_idx), 0x0201FE00);
        io.w32(macReg(r.R_BE_PWR_TH, mac_idx), 0x00FFEC7E);
    }
}

/// `rtw89_phy_ch_info_init_be`.
pub fn chInfoInit(io: anytype, st: *const State) void {
    wmask(io, r.R_CHINFO_SEG, r.B_CHINFO_SEG_LEN, 0x0);
    wmask(io, r.R_CHINFO_SEG, r.B_CHINFO_SEG, 0xf);
    wmask(io, r.R_CHINFO_DATA, r.B_CHINFO_DATA_BITMAP, 0x1);
    setRegs(io, st, r.R_CHINFO_ELM_SRC, r.B_CHINFO_ELM_BITMAP, 0x40303);
    setRegs(io, st, r.R_CHINFO_ELM_SRC, r.B_CHINFO_SRC, 0x0);
    setRegs(io, st, r.R_CHINFO_TYPE_SCAL, r.B_CHINFO_TYPE, 0x3);
    setRegs(io, st, r.R_CHINFO_TYPE_SCAL, r.B_CHINFO_SCAL, 0x0);
}

// The radio's synthesizers and calibration tables (`rtw8922a_rfk.c`).

const SynPow = enum { on_off, off_on, all_on, all_off };

/// `rtw8922a_set_syn01`.
fn setSyn01(io: anytype, st: *State, syn: SynPow) void {
    if (st.cv == 0) {
        const seq = struct {
            fn on(i: anytype, s: *State, path: u8) void {
                rfW(i, s, path, r.RR_POW, r.RR_POW_SYN, 0x3);
                rfW(i, s, path, r.RR_POW, r.RR_POW_SYN, 0x2);
                rfW(i, s, path, r.RR_POW, r.RR_POW_SYN, 0x3);
            }
        };
        switch (syn) {
            .all_on => {
                seq.on(io, st, PATH_A);
                seq.on(io, st, PATH_B);
            },
            .on_off => {
                seq.on(io, st, PATH_A);
                rfW(io, st, PATH_B, r.RR_POW, r.RR_POW_SYN, 0x0);
            },
            .off_on => {
                rfW(io, st, PATH_A, r.RR_POW, r.RR_POW_SYN, 0x0);
                seq.on(io, st, PATH_B);
            },
            .all_off => {
                rfW(io, st, PATH_A, r.RR_POW, r.RR_POW_SYN, 0x0);
                rfW(io, st, PATH_B, r.RR_POW, r.RR_POW_SYN, 0x0);
            },
        }
        return;
    }
    const a: u32 = if (syn == .all_on or syn == .on_off) 0xf else 0x0;
    const b: u32 = if (syn == .all_on or syn == .off_on) 0xf else 0x0;
    rfW(io, st, PATH_A, r.RR_POW, r.RR_POW_SYN_V1, a);
    rfW(io, st, PATH_B, r.RR_POW, r.RR_POW_SYN_V1, b);
}

/// `rtw8922a_chan_to_rf18_val`.
pub fn chanToRf18(chan: *const Chan) u32 {
    var val = fld(r.RR_CFGCH_CH, chan.channel);
    switch (chan.band_type) {
        .g2 => {},
        .g5 => val |= fld(r.RR_CFGCH_BAND1, r.CFGCH_BAND1_5G) | fld(r.RR_CFGCH_BAND0, r.CFGCH_BAND0_5G),
        .g6 => val |= fld(r.RR_CFGCH_BAND1, r.CFGCH_BAND1_6G) | fld(r.RR_CFGCH_BAND0, r.CFGCH_BAND0_6G),
    }
    switch (chan.band_width) {
        .w20 => {},
        .w40 => val |= fld(r.RR_CFGCH_BW_V2, r.CFGCH_BW_V2_40M),
        .w80 => val |= fld(r.RR_CFGCH_BW_V2, r.CFGCH_BW_V2_80M),
        .w160 => val |= fld(r.RR_CFGCH_BW_V2, r.CFGCH_BW_V2_160M),
        .w320 => val |= fld(r.RR_CFGCH_BW_V2, r.CFGCH_BW_V2_320M),
    }
    return val;
}

/// `rtw89_rfk_chan_lookup` over one path's remembered channels: the entry
/// that has the channel, else the first no path is on, else the first.
fn rfkChanLookup(m: *const RfkMcc, chans: *const [2]Chan, target: *const Chan) u8 {
    var sel: ?u8 = null;
    for (0..RFK_CHS_NR) |i| {
        if (rfkEquivalent(m, i, target)) return @intCast(i);
        var found = false;
        for (chans) |*c| {
            if (rfkEquivalent(m, i, c)) found = true;
        }
        if (!found and sel == null) sel = @intCast(i);
    }
    return sel orelse 0;
}

fn rfkEquivalent(m: *const RfkMcc, i: usize, c: *const Chan) bool {
    return m.ch[i] != 0 and m.ch[i] == c.channel and
        m.band[i] == @backingInt(c.band_type) and m.bw[i] == @backingInt(c.band_width);
}

/// `rtw8922a_chlk_reload_sel_tbl`.
fn chlkReloadSelTbl(st: *State, chans: *const [2]Chan, path: u8) u8 {
    const chan = &chans[path];
    // (`_v1`: the list is the first path's, the choice each path's own.)
    const m = &st.rfk_mcc[if (st.rfk_shared_tbl) 0 else path];
    const sel = rfkChanLookup(m, chans, chan);
    m.ch[sel] = chan.channel;
    m.band[sel] = @backingInt(chan.band_type);
    m.bw[sel] = @backingInt(chan.band_width);
    m.rf18[sel] = chanToRf18(chan);
    st.rfk_mcc[path].table_idx = sel;
    return sel;
}

/// `rtw8922a_chlk_ktbl_sel`.
fn chlkKtblSel(io: anytype, st: *State, paths: u8, idx: u8) void {
    if (idx > 2) return;
    if (paths & RF_A != 0) {
        wmask(io, r.R_COEF_SEL, r.B_COEF_SEL_EN, 0x1);
        wmask(io, r.R_COEF_SEL, r.B_COEF_SEL_IQC_V1, idx);
        wmask(io, r.R_COEF_SEL, r.B_COEF_SEL_MDPD_V1, idx);
        rfW(io, st, PATH_A, r.RR_MODOPT, r.RR_TXG_SEL, 0x4 | @as(u32, idx));
        var tmp = rmask(io, r.R_COEF_SEL, 1 << 0);
        wmask(io, r.R_CFIR_LUT, r.B_CFIR_LUT_G3, tmp);
        tmp = rmask(io, r.R_COEF_SEL, 1 << 1);
        wmask(io, r.R_CFIR_LUT, r.B_CFIR_LUT_G5, tmp);
    }
    if (paths & RF_B != 0) {
        wmask(io, r.R_COEF_SEL_C1, r.B_COEF_SEL_EN, 0x1);
        wmask(io, r.R_COEF_SEL_C1, r.B_COEF_SEL_IQC_V1, idx);
        wmask(io, r.R_COEF_SEL_C1, r.B_COEF_SEL_MDPD_V1, idx);
        rfW(io, st, PATH_B, r.RR_MODOPT, r.RR_TXG_SEL, 0x4 | @as(u32, idx));
        var tmp = rmask(io, r.R_COEF_SEL_C1, 1 << 0);
        wmask(io, r.R_CFIR_LUT_C1, r.B_CFIR_LUT_G3, tmp);
        tmp = rmask(io, r.R_COEF_SEL_C1, 1 << 1);
        wmask(io, r.R_CFIR_LUT_C1, r.B_CFIR_LUT_G5, tmp);
    }
}

/// `rtw8922a_rfk_mlo_ctrl`: the synthesizers as the sharing needs them,
/// and each path's calibration table chosen for its channel.
pub fn rfkMloCtrl(io: anytype, st: *State) void {
    if (st.cfg.dbcc_en) {
        const syn: SynPow = switch (st.cfg.mlo_dbcc_mode) {
            .m0_plus_2_1rf => .off_on,
            .m1_plus_1_1rf, .dbcc_legacy => .all_on,
            else => .on_off,
        };
        setSyn01(io, st, syn);
    }
    const chans = entityChans(st);
    const s0 = chlkReloadSelTbl(st, &chans, 0);
    const s1 = chlkReloadSelTbl(st, &chans, 1);
    chlkKtblSel(io, st, RF_A, s0);
    chlkKtblSel(io, st, RF_B, s1);
}

const XTAL_SI_XTAL_PLL: u8 = 0x16;
const XTAL_SI_APBT: u8 = 0xD1;
const XTAL_SI_PLL_1: u8 = 0xE1;
pub const XTAL_SI_CHIP_ID_L: u8 = 0xFD;
pub const XTAL_SI_CHIP_ID_H: u8 = 0xFE;

/// `rtw8922a_rfk_hw_init`.
pub fn rfkHwInit(io: anytype, st: *State) void {
    if (st.cfg.dbcc_en) rfkMloCtrl(io, st);
    // `rtw8922a_rfk_pll_init`, given up at the first step that fails.
    var tmp = io.xtalRead(XTAL_SI_PLL_1) catch return;
    io.xtalWrite(XTAL_SI_PLL_1, tmp | 0xf8, 0xFF) catch return;
    tmp = io.xtalRead(XTAL_SI_APBT) catch return;
    io.xtalWrite(XTAL_SI_APBT, tmp & ~@as(u8, 0x60), 0xFF) catch return;
    tmp = io.xtalRead(XTAL_SI_XTAL_PLL) catch return;
    io.xtalWrite(XTAL_SI_XTAL_PLL, tmp | 0x38, 0xFF) catch return;
}

const NCTL_CHECK_TRIES = 10000;

/// The calibration engine's clocks and resets, then its table
/// (`rtw89_phy_init_rf_nctl`, `rtw89_phy_preinit_rf_nctl_be`).
pub fn initRfNctl(io: anytype, st: *State, t: *const Tables) void {
    wmask(io, r.R_GOTX_IQKDPK_C0, r.B_GOTX_IQKDPK, 0x3);
    wmask(io, r.R_GOTX_IQKDPK_C1, r.B_GOTX_IQKDPK, 0x3);
    wmask(io, r.R_IQKDPK_HC, r.B_IQKDPK_HC, 0x1);
    wmask(io, r.R_CLK_GCK, r.B_CLK_GCK, 0x00fffff);
    wmask(io, r.R_IOQ_IQK_DPK, r.B_IOQ_IQK_DPK_CLKEN, 0x3);
    wmask(io, r.R_IQK_DPK_RST, r.B_IQK_DPK_RST, 0x1);
    wmask(io, r.R_IQK_DPK_PRST, r.B_IQK_DPK_PRST, 0x1);
    wmask(io, r.R_IQK_DPK_PRST_C1, r.B_IQK_DPK_PRST, 0x1);
    wmask(io, r.R_TXRFC, r.B_TXRFC_RST, 0x1);
    if (st.cfg.dbcc_en) {
        wmask(io, r.R_IQK_DPK_RST_C1, r.B_IQK_DPK_RST, 0x1);
        wmask(io, r.R_TXRFC_C1, r.B_TXRFC_RST, 0x1);
    }
    wmask(io, r.R_TX_COLLISION_T2R_ST, r.B_RX_CFIR_PATH_EN, 0x1);
    wmask(io, r.R_TX_COLLISION_T2R_ST, r.B_RX_CFIR_PATH, 0x3);

    // `rtw89_phy_preinit_rf_nctl_check_be`: the engine answers.
    w32(io, r.R_NCTL_CFG, r.B_NCTL_CHK_EN);
    var answered = false;
    for (0..NCTL_CHECK_TRIES) |_| {
        w32(io, r.R_NCTL_RW, r.B_NCTL_CHECK);
        io.delayUs(10);
        if (r32(io, r.R_NCTL_RW) == r.B_NCTL_CHECK) {
            answered = true;
            break;
        }
    }
    if (!answered) st.table_faults += 1;

    if (t.nctl) |tbl| {
        if (!initReg(tbl, st.rfe_type, st.cv, BbRegCtx(@TypeOf(io)){ .io = io, .phy1 = false })) st.table_faults += 1;
    }
}

// A channel set.

/// `rtw8922a_set_channel_mac`.
pub fn setChannelMac(io: anytype, chan: *const Chan, mac_idx: u8) void {
    const sub_carr = macReg(r.R_BE_TX_SUB_BAND_VALUE, mac_idx);
    const chk_rate = macReg(r.R_BE_TXRATE_CHK, mac_idx);
    const rf_mod = macReg(r.R_BE_WMAC_RFMOD, mac_idx);
    var txsb20: u32 = 0;
    var txsb40: u32 = 0;
    var txsb80: u32 = 0;
    const bw = chan.band_width;
    if (bw == .w160) txsb80 = ch.txsb(chan, .w80);
    if (bw == .w160 or bw == .w80) txsb40 = ch.txsb(chan, .w40);
    if (bw == .w160 or bw == .w80 or bw == .w40) txsb20 = ch.txsb(chan, .w20);

    var rf_mod_val: u32 = r.BE_WMAC_RFMOD_20M;
    var txsb: u32 = 0;
    switch (bw) {
        .w160 => {
            rf_mod_val = r.BE_WMAC_RFMOD_160M;
            txsb = fld(r.B_BE_TXSB_20M_MASK, txsb20) | fld(r.B_BE_TXSB_40M_MASK, txsb40) | fld(r.B_BE_TXSB_80M_MASK, txsb80);
        },
        .w80 => {
            rf_mod_val = r.BE_WMAC_RFMOD_80M;
            txsb = fld(r.B_BE_TXSB_20M_MASK, txsb20) | fld(r.B_BE_TXSB_40M_MASK, txsb40);
        },
        .w40 => {
            rf_mod_val = r.BE_WMAC_RFMOD_40M;
            txsb = fld(r.B_BE_TXSB_20M_MASK, txsb20);
        },
        else => {},
    }
    if (txsb20 <= r.BE_PRI20_BITMAP_MAX) txsb |= fld(r.B_BE_PRI20_BITMAP_MASK, @as(u32, 1) << @intCast(txsb20));

    const m8: u8 = @truncate(r.B_BE_WMAC_RFMOD_MASK);
    io.w8(rf_mod, (io.r8(rf_mod) & ~m8) | @as(u8, @truncate(fld(r.B_BE_WMAC_RFMOD_MASK, rf_mod_val))));
    io.w32(sub_carr, txsb);

    const chk_rate_mask: u32 = switch (chan.band_type) {
        .g2 => r.B_BE_BAND_MODE,
        .g5, .g6 => r.B_BE_CHECK_CCK_EN | r.B_BE_RTS_LIMIT_IN_OFDM6,
    };
    io.clr8(chk_rate, r.B_BE_BAND_MODE | r.B_BE_CHECK_CCK_EN | r.B_BE_RTS_LIMIT_IN_OFDM6);
    io.set8(chk_rate, chk_rate_mask);

    if (bw == .w20) {
        io.mask32(macReg(r.R_BE_PREBKF_CFG_1, mac_idx), r.B_BE_SIFS_MACTXEN_T1_MASK, 0x3f);
        io.mask32(macReg(r.R_BE_MUEDCA_EN, mac_idx), r.B_BE_SIFS_MACTXEN_TB_T1_MASK, 0x3e);
    } else {
        io.mask32(macReg(r.R_BE_PREBKF_CFG_1, mac_idx), r.B_BE_SIFS_MACTXEN_T1_MASK, 0x41);
        io.mask32(macReg(r.R_BE_MUEDCA_EN, mac_idx), r.B_BE_SIFS_MACTXEN_TB_T1_MASK, 0x41);
    }
}

pub const sco_barker_threshold = [14]u32{
    0x1fe4f, 0x1ff5e, 0x2006c, 0x2017b, 0x2028a, 0x20399, 0x204a8, 0x205b6,
    0x206c5, 0x207d4, 0x208e3, 0x209f2, 0x20b00, 0x20d8a,
};
pub const sco_cck_threshold = [14]u32{
    0x2bdac, 0x2bf21, 0x2c095, 0x2c209, 0x2c37e, 0x2c4f2, 0x2c666, 0x2c7db,
    0x2c94f, 0x2cac3, 0x2cc38, 0x2cdac, 0x2cf21, 0x2d29e,
};

const RegDef = struct { addr: u32, mask: u32 };

const rpl_comp_bw160 = [8]RegDef{
    .{ .addr = 0x41E8, .mask = 0xFF00 },
    .{ .addr = 0x41E8, .mask = 0xFF0000 },
    .{ .addr = 0x41E8, .mask = 0xFF000000 },
    .{ .addr = 0x41EC, .mask = 0xFF },
    .{ .addr = 0x41EC, .mask = 0xFF00 },
    .{ .addr = 0x41EC, .mask = 0xFF0000 },
    .{ .addr = 0x41EC, .mask = 0xFF000000 },
    .{ .addr = 0x41F0, .mask = 0xFF },
};
const rpl_comp_bw80 = [4]RegDef{
    .{ .addr = 0x41F4, .mask = 0xFF },
    .{ .addr = 0x41F4, .mask = 0xFF00 },
    .{ .addr = 0x41F4, .mask = 0xFF0000 },
    .{ .addr = 0x41F4, .mask = 0xFF000000 },
};
const rpl_comp_bw40 = [2]RegDef{
    .{ .addr = 0x41F0, .mask = 0xFF0000 },
    .{ .addr = 0x41F0, .mask = 0xFF000000 },
};
const rpl_comp_bw20 = [1]RegDef{.{ .addr = 0x41F0, .mask = 0xFF00 }};

/// A gain's register per path, for 2.4 GHz and for the other bands
/// (`struct rtw8922a_bb_gain`).
const GainReg = struct { g: [2]u32, a: [2]u32, g_mask: u32, a_mask: u32 };

const bb_gain_lna = [LNA_GAIN_NUM]GainReg{
    .{ .g = .{ 0x409c, 0x449c }, .a = .{ 0x406C, 0x446C }, .g_mask = 0xFF00, .a_mask = 0xFF },
    .{ .g = .{ 0x409c, 0x449c }, .a = .{ 0x406C, 0x446C }, .g_mask = 0xFF000000, .a_mask = 0xFF0000 },
    .{ .g = .{ 0x40a0, 0x44a0 }, .a = .{ 0x4070, 0x4470 }, .g_mask = 0xFF00, .a_mask = 0xFF },
    .{ .g = .{ 0x40a0, 0x44a0 }, .a = .{ 0x4070, 0x4470 }, .g_mask = 0xFF000000, .a_mask = 0xFF0000 },
    .{ .g = .{ 0x40a4, 0x44a4 }, .a = .{ 0x4074, 0x4474 }, .g_mask = 0xFF00, .a_mask = 0xFF },
    .{ .g = .{ 0x40a4, 0x44a4 }, .a = .{ 0x4074, 0x4474 }, .g_mask = 0xFF000000, .a_mask = 0xFF0000 },
    .{ .g = .{ 0x40a8, 0x44a8 }, .a = .{ 0x4078, 0x4478 }, .g_mask = 0xFF00, .a_mask = 0xFF },
};
const bb_gain_tia = [TIA_GAIN_NUM]GainReg{
    .{ .g = .{ 0x4054, 0x4454 }, .a = .{ 0x4054, 0x4454 }, .g_mask = 0x7FC0000, .a_mask = 0x1FF },
    .{ .g = .{ 0x4058, 0x4458 }, .a = .{ 0x4054, 0x4454 }, .g_mask = 0x1FF, .a_mask = 0x3FE00 },
};
const bb_op1db_lna = [LNA_GAIN_NUM]GainReg{
    .{ .g = .{ 0x40ac, 0x44ac }, .a = .{ 0x4078, 0x4478 }, .g_mask = 0xFF00, .a_mask = 0xFF000000 },
    .{ .g = .{ 0x40ac, 0x44ac }, .a = .{ 0x407c, 0x447c }, .g_mask = 0xFF0000, .a_mask = 0xFF },
    .{ .g = .{ 0x40ac, 0x44ac }, .a = .{ 0x407c, 0x447c }, .g_mask = 0xFF000000, .a_mask = 0xFF00 },
    .{ .g = .{ 0x40b0, 0x44b0 }, .a = .{ 0x407c, 0x447c }, .g_mask = 0xFF, .a_mask = 0xFF0000 },
    .{ .g = .{ 0x40b0, 0x44b0 }, .a = .{ 0x407c, 0x447c }, .g_mask = 0xFF00, .a_mask = 0xFF000000 },
    .{ .g = .{ 0x40b0, 0x44b0 }, .a = .{ 0x4080, 0x4480 }, .g_mask = 0xFF0000, .a_mask = 0xFF },
    .{ .g = .{ 0x40b0, 0x44b0 }, .a = .{ 0x4080, 0x4480 }, .g_mask = 0xFF000000, .a_mask = 0xFF00 },
};
const bb_op1db_tia_lna = [TIA_LNA_OP1DB_NUM]GainReg{
    .{ .g = .{ 0x40b4, 0x44b4 }, .a = .{ 0x4080, 0x4480 }, .g_mask = 0xFF0000, .a_mask = 0xFF000000 },
    .{ .g = .{ 0x40b4, 0x44b4 }, .a = .{ 0x4084, 0x4484 }, .g_mask = 0xFF000000, .a_mask = 0xFF },
    .{ .g = .{ 0x40b8, 0x44b8 }, .a = .{ 0x4084, 0x4484 }, .g_mask = 0xFF, .a_mask = 0xFF00 },
    .{ .g = .{ 0x40b8, 0x44b8 }, .a = .{ 0x4084, 0x4484 }, .g_mask = 0xFF00, .a_mask = 0xFF0000 },
    .{ .g = .{ 0x40b8, 0x44b8 }, .a = .{ 0x4084, 0x4484 }, .g_mask = 0xFF0000, .a_mask = 0xFF000000 },
    .{ .g = .{ 0x40b8, 0x44b8 }, .a = .{ 0x4088, 0x4488 }, .g_mask = 0xFF000000, .a_mask = 0xFF },
    .{ .g = .{ 0x40bc, 0x44bc }, .a = .{ 0x4088, 0x4488 }, .g_mask = 0xFF, .a_mask = 0xFF00 },
    .{ .g = .{ 0x40bc, 0x44bc }, .a = .{ 0x4088, 0x4488 }, .g_mask = 0xFF00, .a_mask = 0xFF0000 },
};

/// `rtw89_subband_to_gain_band_be`.
pub fn gainBand(sb: ch.Subband) u8 {
    return switch (sb) {
        .ch_2g => 0,
        .ch_5g_band_1 => 1,
        .ch_5g_band_3 => 2,
        .ch_5g_band_4 => 3,
        .ch_6g_band_idx0 => 4,
        .ch_6g_band_idx1 => 5,
        .ch_6g_band_idx2 => 6,
        .ch_6g_band_idx3 => 7,
        .ch_6g_band_idx4 => 8,
        .ch_6g_band_idx5 => 9,
        .ch_6g_band_idx6 => 10,
        .ch_6g_band_idx7 => 11,
    };
}

/// `rtw89_subband_to_gain_offset_band_of_ofdm`.
pub fn gainOffsetBand(sb: ch.Subband) u8 {
    return switch (sb) {
        .ch_2g => GAIN_OFFSET_2G_OFDM,
        .ch_5g_band_1 => 2,
        .ch_5g_band_3 => 3,
        .ch_5g_band_4 => 4,
        .ch_6g_band_idx0 => 5,
        .ch_6g_band_idx1 => 6,
        .ch_6g_band_idx2 => 7,
        .ch_6g_band_idx3 => 8,
        .ch_6g_band_idx4 => 9,
        .ch_6g_band_idx5 => 10,
        .ch_6g_band_idx6 => 11,
        .ch_6g_band_idx7 => 12,
    };
}

/// `rtw8922a_set_gain`: the band's gains of the table into one path's
/// registers.
fn setGain(io: anytype, st: *const State, chan: *const Chan, path: u8, phy_idx: u8) void {
    const gain = &st.bb_gain;
    const gb = gainBand(chan.subband_type);
    const bw_type: usize = if (@backingInt(chan.band_width) <= @backingInt(ch.Width.w40)) 0 else 1;
    const is_2g = chan.band_type == .g2;

    // `rtw8922a_set_lna_tia_gain`.
    for (bb_gain_lna, 0..) |g, i| {
        widx(io, st, if (is_2g) g.g[path] else g.a[path], if (is_2g) g.g_mask else g.a_mask, sv(gain.lna_gain[gb][bw_type][path][i]), phy_idx);
    }
    for (bb_gain_tia, 0..) |g, i| {
        widx(io, st, if (is_2g) g.g[path] else g.a[path], if (is_2g) g.g_mask else g.a_mask, sv(gain.tia_gain[gb][bw_type][path][i]), phy_idx);
    }
    for (bb_op1db_lna, 0..) |g, i| {
        widx(io, st, if (is_2g) g.g[path] else g.a[path], if (is_2g) g.g_mask else g.a_mask, sv(gain.lna_op1db[gb][bw_type][path][i]), phy_idx);
    }
    for (bb_op1db_tia_lna, 0..) |g, i| {
        widx(io, st, if (is_2g) g.g[path] else g.a[path], if (is_2g) g.g_mask else g.a_mask, sv(gain.tia_lna_op1db[gb][bw_type][path][i]), phy_idx);
    }

    // `rtw8922a_set_rpl_gain`.
    const ofst: u32 = if (path == PATH_B) 0x400 else 0;
    for (rpl_comp_bw160, 0..) |d, i| widx(io, st, d.addr | ofst, d.mask, sv(gain.rpl_ofst_160[gb][path][i]), phy_idx);
    for (rpl_comp_bw80, 0..) |d, i| widx(io, st, d.addr | ofst, d.mask, sv(gain.rpl_ofst_80[gb][path][i]), phy_idx);
    for (rpl_comp_bw40, 0..) |d, i| widx(io, st, d.addr | ofst, d.mask, sv(gain.rpl_ofst_40[gb][path][i]), phy_idx);
    for (rpl_comp_bw20, 0..) |d, i| widx(io, st, d.addr | ofst, d.mask, sv(gain.rpl_ofst_20[gb][path][i]), phy_idx);
}

fn clampS8(v: i32) i32 {
    return @max(-128, @min(127, v));
}

/// `rtw8922a_set_rx_gain_normal`: the efuse's gain offsets, where it has
/// them.
fn setRxGainNormal(io: anytype, st: *const State, chan: *const Chan, path: u8) void {
    if (!st.efuse_gain.offset_valid) return;
    if (chan.band_type == .g2) {
        // `rtw8922a_set_rx_gain_normal_cck`: the value is in quarters.
        var value: i8 = -%st.efuse_gain.offset[path][GAIN_OFFSET_2G_CCK];
        const fraction: u32 = @as(u8, @bitCast(value)) & 0x3;
        if (fraction != 0) {
            wmask(io, r.R_MGAIN_BIAS, r.B_MGAIN_BIAS_BW20, (0x4 - fraction) << 1);
            wmask(io, r.R_MGAIN_BIAS, r.B_MGAIN_BIAS_BW40, (0x4 - fraction) << 1);
            value >>= 2;
            wmask(io, r.R_CCK_RPL_OFST, r.B_CCK_RPL_OFST, sv(@as(i32, value) + 1 + 0xdc));
        } else {
            wmask(io, r.R_MGAIN_BIAS, r.B_MGAIN_BIAS_BW20, 0);
            wmask(io, r.R_MGAIN_BIAS, r.B_MGAIN_BIAS_BW40, 0);
            value >>= 2;
            wmask(io, r.R_CCK_RPL_OFST, r.B_CCK_RPL_OFST, sv(@as(i32, value) + 0xdc));
        }
    }
    // `rtw8922a_set_rx_gain_normal_ofdm`.
    const rssi_tb_bias_comp = [2]u32{ 0x41f8, 0x45f8 };
    const rssi_tb_ext_comp = [2]u32{ 0x4208, 0x4608 };
    const rssi_ofst_addr = [2]u32{ 0x40c8, 0x44c8 };
    const rpl_bias_comp = [2]u32{ 0x41e8, 0x45e8 };
    const rpl_ext_comp = [2]u32{ 0x41f8, 0x45f8 };
    var value: i32 = st.efuse_gain.offset[path][gainOffsetBand(chan.subband_type)];
    wmask(io, rssi_ofst_addr[path], 0xff000000, sv(value + 0xF8));
    value *= -4;
    const v1 = clampS8(value);
    value -= v1;
    const v2 = clampS8(value);
    value -= v2;
    const v3 = clampS8(value);
    wmask(io, rpl_bias_comp[path], 0xff, sv(v1));
    wmask(io, rpl_ext_comp[path], 0xff, sv(v2));
    wmask(io, rpl_ext_comp[path], 0xff00, sv(v3));
    wmask(io, rssi_tb_bias_comp[path], 0xff0000, sv(v1));
    wmask(io, rssi_tb_ext_comp[path], 0xff0000, sv(v2));
    wmask(io, rssi_tb_ext_comp[path], 0xff000000, sv(v3));
}

/// `rtw8922a_set_cck_parameters`: channel 14 has its own filter.
fn setCckParameters(io: anytype, st: *const State, central_ch: u8, phy_idx: u8) void {
    const regs = [8][2]u32{
        .{ r.R_PCOEFF01, r.B_PCOEFF01 }, .{ r.R_PCOEFF23, r.B_PCOEFF23 },
        .{ r.R_PCOEFF45, r.B_PCOEFF45 }, .{ r.R_PCOEFF67, r.B_PCOEFF67 },
        .{ r.R_PCOEFF89, r.B_PCOEFF89 }, .{ r.R_PCOEFFAB, r.B_PCOEFFAB },
        .{ r.R_PCOEFFCD, r.B_PCOEFFCD }, .{ r.R_PCOEFFEF, r.B_PCOEFFEF },
    };
    const ch14 = [8]u32{ 0x3b13ff, 0x1c42de, 0xfdb0ad, 0xf60f6e, 0xfd8f92, 0x02d011, 0x01c02c, 0xfff00a };
    const other = [8]u32{ 0x3a63ca, 0x2a833f, 0x1491f8, 0x03c0b0, 0xfccff1, 0xfccfc3, 0xfebfdc, 0xffdff7 };
    const vals = if (central_ch == 14) &ch14 else &other;
    for (regs, 0..) |reg, i| widx(io, st, reg[0], reg[1], vals[i], phy_idx);
}

/// `rtw8922a_ctrl_ch`.
fn ctrlCh(io: anytype, st: *const State, chan: *const Chan, phy_idx: u8) void {
    const band_sel = [2]u32{ 0x4160, 0x4560 };
    const central_freq = chan.freq;
    const is_2g = chan.band_type == .g2;
    if (central_freq == 0) return;
    setGain(io, st, chan, PATH_A, phy_idx);
    setGain(io, st, chan, PATH_B, phy_idx);
    for (band_sel) |a| widx(io, st, a, 1 << 26, @intFromBool(is_2g), phy_idx);
    setRxGainNormal(io, st, chan, PATH_A);
    setRxGainNormal(io, st, chan, PATH_B);
    widx(io, st, r.R_FC0, r.B_FC0, central_freq, phy_idx);
    // (`DIV_ROUND_CLOSEST(1 << 18, freq)`, kept in a byte as Linux keeps it.)
    const sco: u8 = @truncate(((1 << 18) + central_freq / 2) / central_freq);
    widx(io, st, r.R_FC0INV_SBW, r.B_FC0_INV, sco, phy_idx);
    if (is_2g) setCckParameters(io, st, chan.channel, phy_idx);
    const chan_idx = ch.encodeChanIdx(chan.primary_channel, chan.band_type);
    widx(io, st, r.R_MAC_PIN_SEL, r.B_CH_IDX_SEG0, chan_idx, phy_idx);
}

/// `rtw8922a_ctrl_bw`.
fn ctrlBw(io: anytype, st: *const State, pri_sb: u8, bw: ch.Width, phy_idx: u8) void {
    const chbw: u32 = switch (bw) {
        .w20 => 0,
        .w40 => 1,
        .w80 => 2,
        .w160 => 3,
        // No 320 MHz here: the registers are left.
        .w320 => return,
    };
    const wide = bw == .w80 or bw == .w160;
    widx(io, st, r.R_ANT_CHBW, r.B_CHBW_BW, chbw, phy_idx);
    widx(io, st, r.R_FC0INV_SBW, r.B_SMALLBW, 0x0, phy_idx);
    widx(io, st, r.R_ANT_CHBW, r.B_CHBW_PRICH, if (bw == .w20) 0 else pri_sb, phy_idx);
    widx(io, st, r.R_DAC_CLK, r.B_DAC_CLK, 0x1, phy_idx);
    widx(io, st, r.R_GAIN_MAP0, r.B_GAIN_MAP0_EN, @intFromBool(wide), phy_idx);
    widx(io, st, r.R_GAIN_MAP1, r.B_GAIN_MAP1_EN, @intFromBool(wide), phy_idx);
    widx(io, st, r.R_FC0, r.B_BW40_2XFFT, @intFromBool(bw == .w40), phy_idx);
}

/// `rtw8922a_ctrl_cck_en`.
fn ctrlCckEn(io: anytype, st: *const State, cck_en: bool, phy_idx: u8) void {
    widx(io, st, r.R_RXCCA_BE1, r.B_RXCCA_BE1_DIS, @intFromBool(!cck_en), phy_idx);
    widx(io, st, r.R_UPD_CLK_ADC, r.B_ENABLE_CCK, @intFromBool(cck_en), phy_idx);
    widx(io, st, r.R_PD_ARBITER_OFF, r.B_PD_ARBITER_OFF, @intFromBool(!cck_en), phy_idx);
}

/// `rtw8922a_spur_elimination`: the card names no spur on any channel
/// (`rtw8922a_spur_freq` is 0), so the tone weighting and both notches of
/// both paths are off.
fn spurElimination(io: anytype, st: *const State, phy_idx: u8) void {
    widx(io, st, r.R_S0S1_CSI_WGT, r.B_S0S1_CSI_WGT_EN, 0, phy_idx);
    const notch = [2][2]u32{ .{ 0x41a0, 0x41ac }, .{ 0x45a0, 0x45ac } };
    for (notch) |n| {
        widx(io, st, n[0], 0x1000, 0, phy_idx);
        widx(io, st, n[1], 0x1000, 0, phy_idx);
    }
}

/// `rtw8922a_tssi_reset`.
fn tssiReset(io: anytype, st: *const State, phy_idx: u8) void {
    const both = st.cfg.mlo_dbcc_mode != .m1_plus_1_1rf;
    if (both or phy_idx == 0) {
        wmask(io, r.R_TXPWR_RSTA, r.B_TXPWR_RSTA, 0x0);
        wmask(io, r.R_TXPWR_RSTA, r.B_TXPWR_RSTA, 0x1);
    }
    if (both or phy_idx != 0) {
        wmask(io, r.R_TXPWR_RSTB, r.B_TXPWR_RSTB, 0x0);
        wmask(io, r.R_TXPWR_RSTB, r.B_TXPWR_RSTB, 0x1);
    }
}

/// `rtw8922a_set_channel_bb`.
pub fn setChannelBb(io: anytype, st: *const State, chan: *const Chan, phy_idx: u8) void {
    const cck_en = chan.band_type == .g2;
    if (cck_en and chan.primary_channel >= 1 and chan.primary_channel < 14) {
        // `rtw8922a_ctrl_sco_cck` (which leaves channel 14 as it is).
        const e = chan.primary_channel - 1;
        widx(io, st, r.R_BK_FC0INV, r.B_BK_FC0INV, sco_barker_threshold[e], phy_idx);
        widx(io, st, r.R_CCK_FC0INV, r.B_CCK_FC0INV, sco_cck_threshold[e], phy_idx);
    }
    ctrlCh(io, st, chan, phy_idx);
    ctrlBw(io, st, chan.pri_sb_idx, chan.band_width, phy_idx);
    ctrlCckEn(io, st, cck_en, phy_idx);
    spurElimination(io, st, phy_idx);
    widx(io, st, r.R_RSTB_ASYNC, r.B_RSTB_ASYNC_ALL, 1, phy_idx);
    tssiReset(io, st, phy_idx);
}

/// `rtw89_phy_get_kpath`, `rtw89_phy_get_syn_sel`.
pub fn kpath(st: *const State, phy_idx: u8) u8 {
    return switch (st.cfg.mlo_dbcc_mode) {
        .m1_plus_1_1rf => if (phy_idx == 0) RF_A else RF_B,
        .m1_plus_1_2rf => if (phy_idx == 0) RF_A else 0x8,
        .m0_plus_2_1rf, .m2_plus_0_1rf => RF_AB,
        else => if (phy_idx == 0) RF_AB else RF_CD,
    };
}
pub fn synSel(st: *const State, phy_idx: u8) u8 {
    return switch (st.cfg.mlo_dbcc_mode) {
        .m1_plus_1_1rf, .m0_plus_2_1rf, .m2_plus_0_1rf => if (phy_idx == 0) PATH_A else PATH_B,
        .m1_plus_1_2rf => if (phy_idx == 0) PATH_A else 3,
        else => if (phy_idx == 0) PATH_A else 2,
    };
}

/// `rtw8922a_set_channel_rf` (`rtw8922a_ctl_band_ch_bw`): the channel, its
/// band and width into both of each path's channel registers.
pub fn setChannelRf(io: anytype, st: *State, chan: *const Chan, phy_idx: u8) void {
    const rf_addr = [2]u32{ r.RR_CFGCH, r.RR_CFGCH_V1 };
    var rf_reg: [PATH_NUM][2]u32 = undefined;
    rf_reg[PATH_A][0] = rfRead(io, PATH_A, rf_addr[0], RFREG_MASK);
    rf_reg[PATH_A][1] = rfRead(io, PATH_A, rf_addr[1], RFREG_MASK);
    rf_reg[PATH_B][0] = rfRead(io, PATH_B, rf_addr[0], RFREG_MASK);
    rf_reg[PATH_B][1] = rfRead(io, PATH_B, rf_addr[1], RFREG_MASK);
    const kp = kpath(st, phy_idx);
    const rf18 = rfRead(io, synSel(st, phy_idx), r.RR_CFGCH, RFREG_MASK);
    if (rf18 == INV_RF_DATA) {
        st.rf_faults += 1;
        return;
    }
    for (0..PATH_NUM) |path| {
        if (kp & (@as(u8, 1) << @intCast(path)) == 0) continue;
        for (0..2) |i| {
            if (rf_reg[path][i] == INV_RF_DATA) {
                st.rf_faults += 1;
                return;
            }
            rf_reg[path][i] &= ~(r.RR_CFGCH_BAND1 | r.RR_CFGCH_BW_V2 | r.RR_CFGCH_BAND0 | r.RR_CFGCH_CH);
            rf_reg[path][i] |= chanToRf18(chan);
            rfW(io, st, @intCast(path), rf_addr[i], RFREG_MASK, rf_reg[path][i]);
            io.delayUs(100);
        }
    }
    if (st.cv != 0) return;
    // The first cut's lookup table for the band.
    rfW(io, st, PATH_A, r.RR_LUTWE, RFREG_MASK, 0x80000);
    rfW(io, st, PATH_A, r.RR_LUTWA, RFREG_MASK, 0x00003);
    rfW(io, st, PATH_A, r.RR_LUTWD1, RFREG_MASK, if (chan.band_type == .g2) 0x0c990 else 0x0c190);
    rfW(io, st, PATH_A, r.RR_LUTWD0, RFREG_MASK, 0xebe38);
    rfW(io, st, PATH_A, r.RR_LUTWE, RFREG_MASK, 0x00000);
}

// Around a channel set: transmission and the receive front end held.

const digital_pwr_comp_2g_s0 = [2][22]u32{
    .{
        0x012C0064, 0x04B00258, 0x00432710, 0x019000A7, 0x06400320,
        0x0D05091D, 0x14D50FA0, 0x00000000, 0x01010000, 0x00000101,
        0x01010101, 0x02020201, 0x02010000, 0x03030202, 0x00000303,
        0x03020101, 0x06060504, 0x01010000, 0x06050403, 0x01000606,
        0x05040202, 0x07070706,
    },
    .{
        0x012C0064, 0x04B00258, 0x00432710, 0x019000A7, 0x06400320,
        0x0D05091D, 0x14D50FA0, 0x00000000, 0x01010100, 0x00000101,
        0x01000000, 0x01010101, 0x01010000, 0x02020202, 0x00000404,
        0x03020101, 0x04040303, 0x02010000, 0x03030303, 0x00000505,
        0x03030201, 0x05050303,
    },
};
const digital_pwr_comp_2g_s1 = [2][22]u32{
    .{
        0x012C0064, 0x04B00258, 0x00432710, 0x019000A7, 0x06400320,
        0x0D05091D, 0x14D50FA0, 0x01010000, 0x01010101, 0x00000101,
        0x01010100, 0x01010101, 0x01010000, 0x02020202, 0x01000202,
        0x02020101, 0x03030202, 0x02010000, 0x05040403, 0x01000606,
        0x05040302, 0x07070605,
    },
    .{
        0x012C0064, 0x04B00258, 0x00432710, 0x019000A7, 0x06400320,
        0x0D05091D, 0x14D50FA0, 0x00000000, 0x01010100, 0x00000101,
        0x01010000, 0x02020201, 0x02010100, 0x03030202, 0x01000404,
        0x04030201, 0x05050404, 0x01010100, 0x04030303, 0x01000505,
        0x03030101, 0x05050404,
    },
};
const digital_pwr_comp_other = [2][22]u32{
    .{
        0x012C0096, 0x044C02BC, 0x00322710, 0x015E0096, 0x03C8028A,
        0x0BB80708, 0x17701194, 0x02020100, 0x03030303, 0x01000303,
        0x05030302, 0x06060605, 0x06050300, 0x0A090807, 0x02000B0B,
        0x09080604, 0x0D0D0C0B, 0x08060400, 0x110F0C0B, 0x05001111,
        0x0D0C0907, 0x12121210,
    },
    .{
        0x012C0096, 0x044C02BC, 0x00322710, 0x015E0096, 0x03C8028A,
        0x0BB80708, 0x17701194, 0x04030201, 0x05050505, 0x01000505,
        0x07060504, 0x09090908, 0x09070400, 0x0E0D0C0B, 0x03000E0E,
        0x0D0B0907, 0x1010100F, 0x0B080500, 0x1512100D, 0x05001515,
        0x100D0B08, 0x15151512,
    },
};

/// `rtw8922a_set_digital_pwr_comp`.
fn setDigitalPwrComp(io: anytype, band: ch.Band, nss: u8, path: u8) void {
    const row: usize = if (nss == 1) 0 else 1;
    const vals: *const [22]u32 = if (band == .g2)
        (if (path == PATH_A) &digital_pwr_comp_2g_s0[row] else &digital_pwr_comp_2g_s1[row])
    else
        &digital_pwr_comp_other[row];
    var addr: u32 = if (path == PATH_A) r.R_BE_LTPC_T0_PATH0 else r.R_BE_LTPC_T0_PATH1;
    for (vals) |v| {
        w32(io, addr, v);
        addr += 4;
    }
}

/// `rtw8922a_tssi_cont_en_phyidx`, `rtw8922a_adc_en`, `rtw8922a_dfs_en`.
fn tssiContEn(io: anytype, st: *const State, en: bool, phy_idx: u8) void {
    const reg = [2]u32{ r.R_TSSI_PWR_P0, r.R_TSSI_PWR_P1 };
    const both = st.cfg.mlo_dbcc_mode != .m1_plus_1_1rf;
    if (both or phy_idx == 0) wmask(io, reg[0], r.B_TSSI_CONT_EN, @intFromBool(!en));
    if (both or phy_idx != 0) wmask(io, reg[1], r.B_TSSI_CONT_EN, @intFromBool(!en));
}

fn adcEnPath(io: anytype, path: u8, en: bool) void {
    var val = rmask(io, r.R_ADC_FIFO_V1, r.B_ADC_FIFO_EN_V1);
    const bit: u32 = if (path == PATH_A) 0x1 else 0x2;
    if (en) val &= ~bit else val |= bit;
    wmask(io, r.R_ADC_FIFO_V1, r.B_ADC_FIFO_EN_V1, val);
}

fn adcEn(io: anytype, st: *const State, en: bool, phy_idx: u8) void {
    const both = st.cfg.mlo_dbcc_mode != .m1_plus_1_1rf;
    if (both or phy_idx == 0) adcEnPath(io, PATH_A, en);
    if (both or phy_idx != 0) adcEnPath(io, PATH_B, en);
}

fn dfsEn(io: anytype, st: *const State, en: bool, phy_idx: u8) void {
    widx(io, st, 0x2800, 1 << 1, @intFromBool(en), phy_idx);
    widx(io, st, 0x2800 + 0x100, 1 << 1, @intFromBool(en), phy_idx);
}

/// `rtw8922a_bb_reset_en`.
fn bbResetEn(io: anytype, st: *const State, band: ch.Band, en: bool, phy_idx: u8) void {
    if (en) {
        widx(io, st, r.R_RSTB_ASYNC, r.B_RSTB_ASYNC_ALL, 1, phy_idx);
        if (band == .g2) widx(io, st, r.R_RXCCA_BE1, r.B_RXCCA_BE1_DIS, 0x0, phy_idx);
        widx(io, st, r.R_PD_CTRL, r.B_PD_HIT_DIS, 0x0, phy_idx);
    } else {
        widx(io, st, r.R_RXCCA_BE1, r.B_RXCCA_BE1_DIS, 0x1, phy_idx);
        widx(io, st, r.R_PD_CTRL, r.B_PD_HIT_DIS, 0x1, phy_idx);
        io.delayUs(1);
        widx(io, st, r.R_RSTB_ASYNC, r.B_RSTB_ASYNC_ALL, 0, phy_idx);
    }
}

/// The band's scheduled transmission stopped: what was enabled, to give
/// back (`rtw89_mac_stop_sch_tx_v2`, all queues).
pub fn stopSchTx(io: anytype, mac_idx: u8) u32 {
    const reg = macReg(r.R_BE_CTN_DRV_TXEN, mac_idx);
    const tx_en = io.r32(reg);
    io.w32(reg, io.r32(reg) & ~r.B_BE_CTN_TXEN_ALL_MASK);
    return tx_en;
}

/// `rtw89_mac_resume_sch_tx_v2`.
pub fn resumeSchTx(io: anytype, mac_idx: u8, tx_en: u32) void {
    const reg = macReg(r.R_BE_CTN_DRV_TXEN, mac_idx);
    io.w32(reg, (io.r32(reg) & ~r.B_BE_CTN_TXEN_ALL_MASK) | (tx_en & r.B_BE_CTN_TXEN_ALL_MASK));
}

/// Whether the MAC appends each received PPDU's status
/// (`rtw89_mac_cfg_ppdu_status_be`).
pub fn cfgPpduStatus(io: anytype, mac_idx: u8, enable: bool) void {
    const reg = macReg(r.R_BE_PPDU_STAT, mac_idx);
    if (!enable) {
        io.clr32(reg, r.B_BE_PPDU_STAT_RPT_EN);
        return;
    }
    io.mask32(r.R_BE_HW_PPDU_STATUS, r.B_BE_FWD_PPDU_STAT_MASK, 3);
    io.w32(reg, r.B_BE_PPDU_STAT_RPT_EN | r.B_BE_APP_RX_CNT_RPT | r.B_BE_APP_PLCP_HDR_RPT |
        r.B_BE_PPDU_STAT_RPT_CRC32 | r.B_BE_PPDU_STAT_RPT_DMA);
}

/// Whether each received frame's descriptor carries the 8 bytes of its PHY
/// report (`rtw89_mac_cfg_phy_rpt_be`).
pub fn cfgPhyRpt(io: anytype, mac_idx: u8, enable: bool) void {
    const reg = macReg(r.R_BE_RCR, mac_idx);
    io.mask32(reg, r.B_BE_PHY_RPT_SZ_MASK, if (enable) r.MAC_AX_PHY_RPT_SIZE_8 else r.MAC_AX_PHY_RPT_SIZE_0);
    io.mask32(reg, r.B_BE_HDR_CNV_SZ_MASK, r.MAC_AX_HDR_CNV_SIZE_0);
    io.mask32(macReg(r.R_BE_DRV_INFO_OPTION, mac_idx), r.B_BE_DRV_INFO_PHYRPT_EN, @intFromBool(enable));
}

/// `rtw8922a_hal_reset`: entering, what was enabled for transmission.
pub fn halResetEnter(io: anytype, st: *const State, phy_idx: u8, mac_idx: u8, band: ch.Band) u32 {
    const tx_en = stopSchTx(io, mac_idx);
    cfgPpduStatus(io, mac_idx, false);
    dfsEn(io, st, false, phy_idx);
    tssiContEn(io, st, false, phy_idx);
    adcEn(io, st, false, phy_idx);
    io.delayUs(40);
    bbResetEn(io, st, band, false, phy_idx);
    return tx_en;
}

pub fn halResetLeave(io: anytype, st: *const State, phy_idx: u8, mac_idx: u8, band: ch.Band, tx_en: u32) void {
    cfgPpduStatus(io, mac_idx, true);
    adcEn(io, st, true, phy_idx);
    dfsEn(io, st, true, phy_idx);
    tssiContEn(io, st, true, phy_idx);
    bbResetEn(io, st, band, true, phy_idx);
    resumeSchTx(io, mac_idx, tx_en);
}

/// `rtw8922a_set_channel_help`, entering.
pub fn setChannelEnter(io: anytype, st: *State, chan: *const Chan, mac_idx: u8, phy_idx: u8) u32 {
    if (st.cfg.dbcc_en) {
        // `rtw8922a_pre_set_channel_bb`.
        wmask(io, r.R_DBCC, r.B_DBCC_EN, 0x0);
        if (phy_idx == 0) {
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0x6180);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xBBAB);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xABA9);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xEBA9);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xEAA9);
        } else {
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xBBAB);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xAFFF);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xEFFF);
            wmask(io, r.R_EMLSR, r.B_EMLSR_PARM, 0xEEFF);
        }
        // `rtw8922a_pre_set_channel_rf`.
        const mlo_1_1 = st.cfg.mlo_dbcc_mode == .m1_plus_1_1rf or st.cfg.mlo_dbcc_mode == .m1_plus_1_2rf or st.cfg.mlo_dbcc_mode == .dbcc_legacy;
        setSyn01(io, st, if (mlo_1_1) .all_on else if (phy_idx == 0) .on_off else .off_on);
        io.delayUs(1000);
    }
    return halResetEnter(io, st, phy_idx, mac_idx, chan.band_type);
}

/// `rtw8922a_set_channel_help`, leaving.
pub fn setChannelLeave(io: anytype, st: *State, chan: *const Chan, mac_idx: u8, phy_idx: u8, tx_en: u32) void {
    halResetLeave(io, st, phy_idx, mac_idx, chan.band_type, tx_en);
    if (st.cfg.dbcc_en) {
        // `rtw8922a_post_set_channel_bb`: the digital power compensation
        // of the first baseband's band, then the sharing.
        const band = entityChans(st)[0].band_type;
        if (st.cfg.mlo_dbcc_mode == .m1_plus_1_1rf) {
            setDigitalPwrComp(io, band, 1, if (phy_idx == 0) PATH_A else PATH_B);
        } else {
            setDigitalPwrComp(io, band, 2, PATH_A);
            setDigitalPwrComp(io, band, 2, PATH_B);
        }
        ctrlMlo(io, st, st.cfg.mlo_dbcc_mode);
    }
    rfkMloCtrl(io, st);
}

// The paths in use (`rtw8922a_bb_cfg_txrx_path`).

const HE_N_USER_MAX_8922A = 4;

/// `rtw8922a_cfg_rx_nss_limit`.
fn cfgRxNssLimit(io: anytype, st: *const State, rx_nss: u8, phy_idx: u8) void {
    const v: u32 = if (rx_nss == 1) 0 else 1;
    widx(io, st, r.R_BRK_R, r.B_HTMCS_LMT, v, phy_idx);
    widx(io, st, r.R_BRK_R, r.B_VHTMCS_LMT, v, phy_idx);
    widx(io, st, r.R_BRK_HE, r.B_N_USR_MAX, HE_N_USER_MAX_8922A, phy_idx);
    widx(io, st, r.R_BRK_HE, r.B_NSS_MAX, v, phy_idx);
    widx(io, st, r.R_BRK_HE, r.B_TB_NSS_MAX, v, phy_idx);
    widx(io, st, r.R_BRK_EHT, r.B_RXEHT_NSS_MAX, v, phy_idx);
    widx(io, st, r.R_BRK_RXEHT, r.B_RXEHTTB_NSS_MAX, v, phy_idx);
    widx(io, st, r.R_BRK_RXEHT, r.B_RXEHT_N_USER_MAX, HE_N_USER_MAX_8922A, phy_idx);
}

/// `rtw8922a_ctrl_trx_path` with both paths for transmit and receive, as
/// the card's two antennas have it.
fn ctrlTrxPathAb(io: anytype, st: *const State) void {
    const path_com_cr = [7][2]u32{
        .{ 0x11A00, 0x21C86900 }, .{ 0x11A04, 0x00E4E433 }, .{ 0x11A08, 0x39390CC9 },
        .{ 0x11A0C, 0x4E433240 }, .{ 0x11A10, 0x90CC900E }, .{ 0x11A14, 0x00240393 },
        .{ 0x11A18, 0x201C8600 },
    };
    var phy_idx: u8 = 0;
    while (phy_idx <= 1) : (phy_idx += 1) {
        // `rtw8922a_ctrl_tx_path_tmac`.
        widx(io, st, r.R_MAC_SEL, r.B_MAC_SEL, 0x0, phy_idx);
        if (phy_idx == 0 or st.cfg.dbcc_en) {
            for (path_com_cr) |p| io.w32(macReg(p[0], phy_idx), p[1]);
        }
        // `rtw8922a_ctrl_rx_path_tmac`.
        widx(io, st, r.R_ANT_CHBW, r.B_ANT_RX_SG0, 0x0, phy_idx);
        widx(io, st, r.R_ANT_CHBW, r.B_ANT_RX_SG0, 0x3, phy_idx);
        widx(io, st, r.R_FC0INV_SBW, r.B_RX_1RCCA, 3, phy_idx);
        cfgRxNssLimit(io, st, 2, phy_idx);
        tssiReset(io, st, phy_idx);
        cfgRxNssLimit(io, st, 2, phy_idx);
    }
}

pub fn cfgTxrxPath(io: anytype, st: *const State) void {
    const band = entityChans(st)[0].band_type;
    const tx_en0 = halResetEnter(io, st, 0, 0, band);
    var tx_en1: u32 = 0;
    if (st.cfg.dbcc_en) tx_en1 = halResetEnter(io, st, 1, 1, band);
    ctrlTrxPathAb(io, st);
    halResetLeave(io, st, 0, 0, band, tx_en0);
    if (st.cfg.dbcc_en) halResetLeave(io, st, 1, 1, band, tx_en1);
}

// The efuse's receive gain offsets (`rtw8922a_efuse_parsing_gain_offset`).

/// Where the RF block's fields are (`struct rtw8922a_efuse`).
pub const EFUSE_RX_GAIN_A = 0xD4;
pub const EFUSE_RX_GAIN_B = 0xD9;
pub const EFUSE_RX_GAIN_6G_A = 0x1A8;
pub const EFUSE_RX_GAIN_6G_B = 0x1B0;

fn gainOffsetTransform(t: u8) i8 {
    // The value's sign is its top bit, not two's complement.
    const v: u8 = if (t & 0x80 != 0) (t ^ 0x7f) +% 1 else t;
    return @bitCast(v);
}

/// The offsets from the efuse's RF block: valid unless the fields are all
/// 0xff or all zero.
pub fn parseEfuseGain(rf_block: []const u8) EfuseGain {
    var g: EfuseGain = .{};
    if (rf_block.len < EFUSE_RX_GAIN_6G_B + 8) return g;
    const src = [2]struct { g25: usize, g6: usize }{
        .{ .g25 = EFUSE_RX_GAIN_A, .g6 = EFUSE_RX_GAIN_6G_A },
        .{ .g25 = EFUSE_RX_GAIN_B, .g6 = EFUSE_RX_GAIN_6G_B },
    };
    var all_ff = true;
    var all_zero = true;
    for (src, 0..) |s, path| {
        const a = rf_block[s.g25..][0..5];
        // The block's order: 2.4 GHz OFDM, CCK, then 5 GHz low, mid, high.
        const raw = [13]u8{
            a[1],               a[0],               a[2],               a[3],               a[4],
            rf_block[s.g6 + 0], rf_block[s.g6 + 1], rf_block[s.g6 + 2], rf_block[s.g6 + 3], rf_block[s.g6 + 4],
            rf_block[s.g6 + 5], rf_block[s.g6 + 6], rf_block[s.g6 + 7],
        };
        for (raw, 0..) |t, i| {
            g.offset[path][i] = gainOffsetTransform(t);
            if (t != 0xff) all_ff = false;
            if (t != 0x0) all_zero = false;
        }
    }
    g.offset_valid = !all_ff and !all_zero;
    return g;
}
