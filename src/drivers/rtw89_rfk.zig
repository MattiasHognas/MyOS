//! The RTL8922AE's radio calibrations. The firmware does them: the driver
//! sends one command per calibration and waits for the firmware's report
//! of how it went, as Linux's `rtw89` does (`rtw8922a.c`'s
//! `rtw8922a_rfk_*`, `phy.c`'s `rtw89_phy_rfk_*_and_wait`, `fw.c`'s
//! `rtw89_fw_h2c_rf_*`).
//!
//! The commands' layouts differ between firmware versions; `features`
//! gives a version's, as Linux's table for the chip has them.

const std = @import("std");
const r = @import("rtw89_regs_phy.zig");
const fw = @import("rtw89_fw.zig");
const ch = @import("rtw89_chan.zig");
const phy = @import("rtw89_phy.zig");

const Chan = ch.Chan;

// The commands' functions in class `H2C_CL_OUTSRC_RF_FW_RFK`.
pub const H2C_FUNC_RFK_TSSI_OFFLOAD: u32 = 0x0;
pub const H2C_FUNC_RFK_IQK_OFFLOAD: u32 = 0x1;
pub const H2C_FUNC_RFK_DPK_OFFLOAD: u32 = 0x3;
pub const H2C_FUNC_RFK_TXGAPK_OFFLOAD: u32 = 0x4;
pub const H2C_FUNC_RFK_DACK_OFFLOAD: u32 = 0x5;
pub const H2C_FUNC_RFK_RXDCK_OFFLOAD: u32 = 0x6;
pub const H2C_FUNC_RFK_PRE_NOTIFY: u32 = 0x8;
// And in class `H2C_CL_OUTSRC_RF_FW_NOTIFY`.
pub const H2C_FUNC_OUTSRC_RF_MCC_INFO: u32 = 0xf;

// The firmware's report (a C2H of category OUTSRC).
pub const C2H_CAT_OUTSRC: u8 = 2;
pub const C2H_CLASS_RFK_LOG: u8 = 0x8;
pub const C2H_CLASS_RFK_REPORT: u8 = 0x9;
pub const C2H_FUNC_RFK_REPORT_STATE: u8 = 0;

// `enum rtw89_rfk_report_state`.
pub const STATE_START: u8 = 0;
pub const STATE_OK: u8 = 1;
pub const STATE_FAIL: u8 = 2;
pub const STATE_TIMEOUT: u8 = 3;
pub const STATE_H2C_CMD_ERR: u8 = 4;

// `enum rtw89_tssi_mode`.
pub const TSSI_NORMAL: u8 = 0;
pub const TSSI_SCAN: u8 = 1;

/// What a firmware's calibration commands look like
/// (`RTW89_FW_FEATURE_RFK_*`).
pub const Features = struct {
    /// The layout of the notice before a calibration (`RFK_PRE_NOTIFY_V0`
    /// to `_V2`); null: this firmware takes none.
    pre_ntfy: ?u8,
    /// The layout of the notice of the calibrated channels
    /// (`RFK_PRE_NOTIFY_MCC_V0`, `_V1`); null: none.
    pre_ntfy_mcc: ?u8,
    /// The IQK and RX DCK commands in their first layout.
    iqk_v0: bool,
    rxdck_v0: bool,
};

fn atLeast(v: fw.Version, minor: u8, sub: u8, idx: u8) bool {
    if (v.major != 0) return v.major > 0;
    if (v.minor != minor) return v.minor > minor;
    if (v.sub != sub) return v.sub > sub;
    return v.idx >= idx;
}

/// The layouts of a firmware of version `v`, as Linux's table for the
/// RTL8922A gives them (`fw_feat_tbl`).
pub fn features(v: fw.Version) Features {
    // From 0.35.84 the notice before a calibration is gone.
    const pre: ?u8 = if (atLeast(v, 35, 84, 0)) null else if (atLeast(v, 35, 49, 0)) 2 else if (atLeast(v, 35, 31, 0)) 1 else 0;
    const mcc: ?u8 = if (atLeast(v, 35, 84, 0)) 1 else if (atLeast(v, 35, 49, 0)) 0 else null;
    return .{
        .pre_ntfy = pre,
        .pre_ntfy_mcc = mcc,
        .iqk_v0 = !atLeast(v, 35, 28, 0),
        .rxdck_v0 = !atLeast(v, 35, 42, 0),
    };
}

/// The calibrations, in the order `Results` keeps them.
pub const Kind = enum(u8) { pre_ntfy, dack, rx_dck, txgapk, iqk, tssi, dpk };
pub const KIND_NUM = 7;

pub const Result = enum(u8) {
    /// Not run.
    none,
    ok,
    /// The firmware reported a state other than done.
    failed,
    /// The firmware did not report in time.
    timeout,
    /// The command could not be sent.
    not_sent,
};

/// What the efuse says for the transmit power detector
/// (`struct rtw89_tssi_info`, `rtw8922a_efuse_parsing_tssi`).
pub const TSSI_CCK_GROUPS = 6;
pub const TSSI_MCS_2G_GROUPS = 5;
pub const TSSI_MCS_5G_GROUPS = 14;
pub const TSSI_MCS_GROUPS = TSSI_MCS_2G_GROUPS + TSSI_MCS_5G_GROUPS;
pub const TSSI_MCS_6G_GROUPS = 32;
pub const Tssi = struct {
    thermal: [2]u8 = .{ 0xff, 0xff },
    cck: [2][TSSI_CCK_GROUPS]i8 = @splat(@splat(0)),
    mcs: [2][TSSI_MCS_GROUPS]i8 = @splat(@splat(0)),
    mcs_6g: [2][TSSI_MCS_6G_GROUPS]i8 = @splat(@splat(0)),
};

// Where the RF block's fields are (`struct rtw8922a_efuse`).
const EFUSE_PATH_A_TSSI = 0x10;
const EFUSE_PATH_B_TSSI = 0x3A;
const EFUSE_PATH_A_THERM = 0xD0;
const EFUSE_PATH_B_THERM = 0xD1;
const EFUSE_TSSI_6G_A = 0x100;
const EFUSE_TSSI_6G_B = 0x12A;
/// The block is at least this long for all the fields to be there.
pub const EFUSE_RF_MIN = 0x1B8;

pub fn parseEfuseTssi(rf_block: []const u8) Tssi {
    var t: Tssi = .{};
    if (rf_block.len < EFUSE_RF_MIN) return t;
    t.thermal = .{ rf_block[EFUSE_PATH_A_THERM], rf_block[EFUSE_PATH_B_THERM] };
    const ofst = [2]usize{ EFUSE_PATH_A_TSSI, EFUSE_PATH_B_TSSI };
    const ofst_6g = [2]usize{ EFUSE_TSSI_6G_A, EFUSE_TSSI_6G_B };
    for (0..2) |p| {
        // cck_tssi (6), bw40_tssi (5), 7 reserved, bw40_1s_tssi_5g (14).
        const o = rf_block[ofst[p]..];
        for (0..TSSI_CCK_GROUPS) |i| t.cck[p][i] = @bitCast(o[i]);
        for (0..TSSI_MCS_2G_GROUPS) |i| t.mcs[p][i] = @bitCast(o[6 + i]);
        for (0..TSSI_MCS_5G_GROUPS) |i| t.mcs[p][TSSI_MCS_2G_GROUPS + i] = @bitCast(o[18 + i]);
        for (0..TSSI_MCS_6G_GROUPS) |i| t.mcs_6g[p][i] = @bitCast(rf_block[ofst_6g[p] + i]);
    }
    return t;
}

pub const State = struct {
    feat: Features = .{ .pre_ntfy = null, .pre_ntfy_mcc = null, .iqk_v0 = false, .rxdck_v0 = false },
    tssi: Tssi = .{},
    /// The firmware's report since the last command, if it came.
    report: ?Report = null,
    results: [KIND_NUM]Result = @splat(.none),
    /// Reports that came with no calibration waiting.
    stray: u32 = 0,
    /// The log messages and other reports (`onC2h`).
    logs: Logs = .{},
};

pub const Report = struct { state: u8, version: u8 };

/// A report of the firmware's taken (`rtw89_phy_c2h_rfk_report_state`).
/// `body` is the C2H message after its header.
pub fn onReport(st: *State, body: []const u8) void {
    if (body.len < 2) return;
    st.report = .{ .state = body[0], .version = body[1] };
}

// The calibrations' log messages (`enum rtw89_phy_c2h_rfk_log_func`), and
// the reports other than the state.
pub const LOG_FUNC_IQK: u8 = 0;
pub const LOG_FUNC_DPK: u8 = 1;
pub const LOG_FUNC_DACK: u8 = 2;
pub const LOG_FUNC_RXDCK: u8 = 3;
pub const LOG_FUNC_TSSI: u8 = 4;
pub const LOG_FUNC_TXGAPK: u8 = 5;
pub const LOG_FUNC_TAS_PWR: u8 = 9;
pub const LOG_FUNC_TXIQK: u8 = 0xc;
pub const LOG_FUNC_CIM3K: u8 = 0xe;
pub const LOG_FUNC_NUM = 0xf;
pub const C2H_FUNC_RFK_REPORT_TAS_PWR: u8 = 6;
// `enum rtw89_rf_log_type`.
const RF_RUN_LOG: u8 = 0;
const RF_RPT_LOG: u8 = 1;
/// `struct rtw89_c2h_rf_log_hdr`: a type and a 16-bit length.
const RF_LOG_HDR_LEN = 3;

/// What the calibrations' messages beyond their state said, counted: the
/// text Linux makes of them is its debug log's.
pub const Logs = struct {
    /// Log messages per calibration (`rtw89_phy_c2h_rfk_log_handler`).
    msgs: [LOG_FUNC_NUM]u32 = @splat(0),
    /// Their entries: the run's steps and the result reports
    /// (`RTW89_RF_RUN_LOG`, `RTW89_RF_RPT_LOG`).
    runs: u32 = 0,
    rpts: u32 = 0,
    /// Entries of another type, which end Linux's reading of a message,
    /// and entries longer than what is left of it.
    bad: u32 = 0,
    /// The transmit power reports of the TAS (`RTW89_PHY_C2H_RFK_REPORT_FUNC_TAS_PWR`).
    tas_reports: u32 = 0,
    /// Messages of the class with no handler in Linux.
    unhandled: u32 = 0,
};

/// Whether Linux has a handler for the log function `func`.
fn logHandled(func: u8) bool {
    return switch (func) {
        LOG_FUNC_IQK, LOG_FUNC_DPK, LOG_FUNC_DACK, LOG_FUNC_RXDCK, LOG_FUNC_TSSI, LOG_FUNC_TXGAPK, LOG_FUNC_TAS_PWR, LOG_FUNC_TXIQK, LOG_FUNC_CIM3K => true,
        else => false,
    };
}

/// A message of category OUTSRC of the calibrations' classes
/// (`rtw89_phy_c2h_handle` for `RTW89_PHY_C2H_RFK_LOG` and
/// `RTW89_PHY_C2H_RFK_REPORT`): the state report taken, a log counted
/// by its entries as `rtw89_phy_c2h_rfk_log` walks them (never past the
/// message's end). `body` is the message after its header. False: of
/// another class, not taken.
pub fn onC2h(st: *State, class: u8, func: u8, body: []const u8) bool {
    switch (class) {
        C2H_CLASS_RFK_REPORT => {
            if (func == C2H_FUNC_RFK_REPORT_STATE) {
                onReport(st, body);
            } else if (func == C2H_FUNC_RFK_REPORT_TAS_PWR) {
                st.logs.tas_reports += 1;
            } else {
                st.logs.unhandled += 1;
            }
            return true;
        },
        C2H_CLASS_RFK_LOG => {
            if (!logHandled(func)) {
                st.logs.unhandled += 1;
                return true;
            }
            st.logs.msgs[func] += 1;
            var rest = body;
            while (rest.len > RF_LOG_HDR_LEN) {
                const content_len = std.mem.readInt(u16, rest[1..3], .little);
                const chunk_len = @as(usize, content_len) + RF_LOG_HDR_LEN;
                if (chunk_len > rest.len) {
                    st.logs.bad += 1;
                    break;
                }
                switch (rest[0]) {
                    RF_RUN_LOG => st.logs.runs += 1,
                    RF_RPT_LOG => st.logs.rpts += 1,
                    else => {
                        st.logs.bad += 1;
                        return true;
                    },
                }
                rest = rest[chunk_len..];
            }
            return true;
        },
        else => return false,
    }
}

fn put32(b: []u8, o: usize, v: u32) void {
    std.mem.writeInt(u32, b[o..][0..4], v, .little);
}

fn isMlo11(mode: phy.Mode) bool {
    return mode == .m1_plus_1_1rf or mode == .m1_plus_1_2rf or mode == .dbcc_legacy;
}

const FW_RFK_PATH = 2;
const FW_RFK_TBL = 3;

pub const PRE_NTFY_V0_SIZE = 128;
pub const PRE_NTFY_V1_SIZE = 76;
pub const PRE_NTFY_V2_SIZE = 84;

/// What the first layout of the notice also carries, read from the card.
pub const PreV0 = struct { ktbl_sel0: u32 = 0, ktbl_sel1: u32 = 0, rfmod0: u32 = 0, rfmod1: u32 = 0 };

/// The notice before a calibration (`rtw89_fw_h2c_rf_pre_ntfy`, layouts 0
/// to 2): the channels each path's calibration tables are for.
pub fn preNtfy(out: []u8, pst: *const phy.State, ver: u8, phy_idx: u8, v0: PreV0) []u8 {
    const len: usize = switch (ver) {
        0 => PRE_NTFY_V0_SIZE,
        1 => PRE_NTFY_V1_SIZE,
        else => PRE_NTFY_V2_SIZE,
    };
    const b = out[0..len];
    @memset(b, 0);
    const m = &pst.rfk_mcc;
    // dbcc.ch[path][tbl], dbcc.band[path][tbl].
    for (0..FW_RFK_PATH) |path| for (0..FW_RFK_TBL) |tbl| {
        put32(b, (path * FW_RFK_TBL + tbl) * 4, m[path].ch[tbl]);
        put32(b, 24 + (path * FW_RFK_TBL + tbl) * 4, m[path].band[tbl]);
    };
    put32(b, 48, @backingInt(pst.cfg.mlo_dbcc_mode));
    for (0..FW_RFK_PATH) |path| {
        const sel = m[path].table_idx;
        put32(b, 52 + path * 4, m[path].ch[sel]);
        put32(b, 60 + path * 4, m[path].band[sel]);
        if (ver >= 2) put32(b, 76 + path * 4, m[path].bw[sel]);
    }
    put32(b, 68, phy_idx);
    const mlo_1_1 = isMlo11(pst.cfg.mlo_dbcc_mode);
    if (ver == 0) {
        const sel = m[0].table_idx;
        put32(b, 72, m[0].band[sel]);
        put32(b, 76, m[0].bw[sel]);
        put32(b, 80, m[0].ch[sel]);
        put32(b, 84, v0.ktbl_sel0);
        put32(b, 88, v0.ktbl_sel1);
        put32(b, 92, v0.rfmod0);
        put32(b, 96, v0.rfmod1);
        put32(b, 100, @intFromBool(mlo_1_1));
        put32(b, 104, pst.rfe_type);
        return b;
    }
    put32(b, 72, @intFromBool(mlo_1_1));
    return b;
}

pub const PRE_NTFY_MCC_V0_SIZE = 36;
pub const PRE_NTFY_MCC_V1_SIZE = 30;

/// The notice of the calibrated channels' RF words
/// (`rtw89_fw_h2c_rf_pre_ntfy_mcc`, layouts 0 and 1).
pub fn preNtfyMcc(out: []u8, pst: *const phy.State, ver: u8, phy_idx: u8) []u8 {
    const m = &pst.rfk_mcc;
    if (ver == 0) {
        const b = out[0..PRE_NTFY_MCC_V0_SIZE];
        @memset(b, 0);
        // tbl_18[tbl][path], cur_18[path].
        for (0..FW_RFK_TBL) |tbl| for (0..FW_RFK_PATH) |path| {
            put32(b, (tbl * FW_RFK_PATH + path) * 4, m[path].rf18[tbl]);
            put32(b, 24 + path * 4, m[path].rf18[m[path].table_idx]);
        };
        put32(b, 32, @backingInt(pst.cfg.mlo_dbcc_mode));
        return b;
    }
    const b = out[0..PRE_NTFY_MCC_V1_SIZE];
    @memset(b, 0);
    // The list is the first path's, shared.
    for (0..FW_RFK_TBL) |tbl| put32(b, tbl * 4, m[0].rf18[tbl]);
    for (0..FW_RFK_PATH) |path| {
        const tbl = m[path].table_idx;
        put32(b, 12 + path * 4, m[0].rf18[tbl]);
        if (path == phy_idx) b[29] = tbl;
    }
    put32(b, 20, @backingInt(pst.cfg.mlo_dbcc_mode));
    put32(b, 24, @intFromBool(isMlo11(pst.cfg.mlo_dbcc_mode)));
    b[28] = phy_idx;
    return b;
}

const EXTRA_GROUP: u32 = 1 << 31;

/// `phy_tssi_get_cck_group`.
fn cckGroup(c: u8) u32 {
    return switch (c) {
        1...2 => 0,
        3...5 => 1,
        6...8 => 2,
        9...11 => 3,
        12...13 => 4,
        14 => 5,
        else => 0,
    };
}

/// `phy_tssi_get_ofdm_group`: a channel between two groups takes the mean
/// of both (the bit says so).
fn ofdmGroup(c: u8) u32 {
    return switch (c) {
        1...2 => 0,
        3...5 => 1,
        6...8 => 2,
        9...11 => 3,
        12...14 => 4,
        36...40 => 5,
        41...43 => EXTRA_GROUP | 5,
        44...48 => 6,
        49...51 => EXTRA_GROUP | 6,
        52...56 => 7,
        57...59 => EXTRA_GROUP | 7,
        60...64 => 8,
        100...104 => 9,
        105...107 => EXTRA_GROUP | 9,
        108...112 => 10,
        113...115 => EXTRA_GROUP | 10,
        116...120 => 11,
        121...123 => EXTRA_GROUP | 11,
        124...128 => 12,
        129...131 => EXTRA_GROUP | 12,
        132...136 => 13,
        137...139 => EXTRA_GROUP | 13,
        140...144 => 14,
        149...153 => 15,
        154...156 => EXTRA_GROUP | 15,
        157...161 => 16,
        162...164 => EXTRA_GROUP | 16,
        165...169 => 17,
        170...172 => EXTRA_GROUP | 17,
        173...177 => 18,
        else => 0,
    };
}

/// `phy_tssi_get_6g_ofdm_group`: Linux's list repeats every 32 channels,
/// four groups each with a shared stretch between neighbours.
fn ofdmGroup6g(c: u8) u32 {
    if (c < 1 or c > 253) return 0;
    const k: u32 = (c - 1) / 32;
    const o = (c - 1) % 32;
    if (o < 5) return 4 * k;
    if (o < 8) return EXTRA_GROUP | (4 * k);
    if (o < 13) return 4 * k + 1;
    if (o < 16) return EXTRA_GROUP | (4 * k + 1);
    if (o < 21) return 4 * k + 2;
    if (o < 24) return EXTRA_GROUP | (4 * k + 2);
    if (o < 29) return 4 * k + 3;
    return 0;
}

/// `phy_tssi_get_ofdm_de`.
pub fn ofdmDe(t: *const Tssi, chan: *const Chan, path: usize) i8 {
    const six = chan.band_type == .g6;
    const g = if (six) ofdmGroup6g(chan.channel) else ofdmGroup(chan.channel);
    const idx = g & ~EXTRA_GROUP;
    const tab: []const i8 = if (six) &t.mcs_6g[path] else &t.mcs[path];
    if (g & EXTRA_GROUP != 0) {
        const a: i32 = tab[idx];
        const b: i32 = tab[idx + 1];
        return @intCast(@divTrunc(a + b, 2));
    }
    return tab[idx];
}

const DELTA_SWINGIDX_SIZE = 30;

/// A row of the file's power tracking tables: table `typ`
/// (`enum rtw89_fw_txpwr_trk_type`), its row `sub`. Null: not in the file.
pub fn trkRow(t: *const phy.Tables, typ: u8, sub: u8) ?*const [DELTA_SWINGIDX_SIZE]i8 {
    const data = t.trk orelse return null;
    var offset: usize = 0;
    var bitmap = t.trk_bitmap;
    var i: u8 = 0;
    while (bitmap != 0) : ({
        i += 1;
        bitmap >>= 1;
    }) {
        if (bitmap & 1 == 0) continue;
        // 6 GHz tables have 4 rows, 5 GHz 3, 2.4 GHz 1.
        const rows: usize = if (i <= 3) 4 else if (i <= 7) 3 else if (i <= 15) 1 else break;
        if (i == typ) {
            if (sub >= rows) return null;
            const at = (offset + sub) * DELTA_SWINGIDX_SIZE;
            if (at + DELTA_SWINGIDX_SIZE > data.len) return null;
            return @ptrCast(data[at..][0..DELTA_SWINGIDX_SIZE]);
        }
        offset += rows;
    }
    return null;
}

pub const TSSI_SIZE = 300;

/// The power detector's calibration (`rtw89_fw_h2c_rf_tssi` with
/// `rtw89_phy_rfk_tssi_fill_fwcmd_efuse_to_de` and `_tmeter_tbl`).
pub fn tssiCmd(out: []u8, pst: *const phy.State, st: *const State, t: *const phy.Tables, chan: *const Chan, phy_idx: u8, mode: u8) []u8 {
    const b = out[0..TSSI_SIZE];
    @memset(b, 0);
    std.mem.writeInt(u16, b[0..2], TSSI_SIZE, .little);
    b[2] = phy_idx;
    b[3] = chan.channel;
    b[4] = @backingInt(chan.band_width);
    b[5] = @backingInt(chan.band_type);
    // The RTL8922A's detector transmits by itself.
    b[6] = 1;
    b[7] = pst.cv;
    b[298] = mode;
    b[299] = pst.rfe_type;

    // The efuse's values. (No trim: nothing gives the RTL8922A one.)
    for (0..2) |i| {
        const trim_de: i32 = 0;
        b[38 + i] = 0;
        const cck_de: i32 = st.tssi.cck[i][cckGroup(chan.channel)];
        const cck_val: u8 = @truncate(@as(u32, @bitCast(cck_de + trim_de)));
        b[10 + i] = cck_val;
        b[12 + i] = cck_val;
        b[14 + i] = @bitCast(@as(i8, @intCast(cck_de)));
        const ofdm_de: i32 = ofdmDe(&st.tssi, chan, i);
        const ofdm_val: u8 = @truncate(@as(u32, @bitCast(ofdm_de + trim_de)));
        // 20, 40, 80, 160 and 320 MHz.
        for ([_]usize{ 18, 20, 22, 24, 26 }) |o| b[o + i] = ofdm_val;
        b[28 + i] = @bitCast(@as(i8, @intCast(ofdm_de)));
    }

    // The thermal table of the channel's part of the band.
    const Sel = struct { a_p: u8, a_n: u8, b_p: u8, b_n: u8, row: u8 };
    const sel: Sel = switch (chan.subband_type) {
        .ch_2g => .{ .a_p = 11, .a_n = 10, .b_p = 9, .b_n = 8, .row = 0 },
        .ch_5g_band_1 => .{ .a_p = 7, .a_n = 6, .b_p = 5, .b_n = 4, .row = 0 },
        .ch_5g_band_3 => .{ .a_p = 7, .a_n = 6, .b_p = 5, .b_n = 4, .row = 1 },
        .ch_5g_band_4 => .{ .a_p = 7, .a_n = 6, .b_p = 5, .b_n = 4, .row = 2 },
        .ch_6g_band_idx0, .ch_6g_band_idx1 => .{ .a_p = 3, .a_n = 2, .b_p = 1, .b_n = 0, .row = 0 },
        .ch_6g_band_idx2, .ch_6g_band_idx3 => .{ .a_p = 3, .a_n = 2, .b_p = 1, .b_n = 0, .row = 1 },
        .ch_6g_band_idx4, .ch_6g_band_idx5 => .{ .a_p = 3, .a_n = 2, .b_p = 1, .b_n = 0, .row = 2 },
        .ch_6g_band_idx6, .ch_6g_band_idx7 => .{ .a_p = 3, .a_n = 2, .b_p = 1, .b_n = 0, .row = 3 },
    };
    const up = [2]?*const [DELTA_SWINGIDX_SIZE]i8{ trkRow(t, sel.a_p, sel.row), trkRow(t, sel.b_p, sel.row) };
    const down = [2]?*const [DELTA_SWINGIDX_SIZE]i8{ trkRow(t, sel.a_n, sel.row), trkRow(t, sel.b_n, sel.row) };
    for (0..2) |path| {
        const thermal = st.tssi.thermal[path];
        const u = up[path];
        const d = down[path];
        if (thermal == 0xff or u == null or d == null) {
            b[40 + path] = 0x38;
            continue;
        }
        b[40 + path] = thermal;
        var thm_ofst: [128]i8 = undefined;
        var i: usize = 0;
        for (0..64) |j| {
            thm_ofst[j] = if (i < DELTA_SWINGIDX_SIZE) u.?[i] else u.?[DELTA_SWINGIDX_SIZE - 1];
            if (i < DELTA_SWINGIDX_SIZE) i += 1;
        }
        i = 1;
        var j: usize = 127;
        while (j >= 64) : (j -= 1) {
            thm_ofst[j] = -%(if (i < DELTA_SWINGIDX_SIZE) d.?[i] else d.?[DELTA_SWINGIDX_SIZE - 1]);
            if (i < DELTA_SWINGIDX_SIZE) i += 1;
        }
        // In words, each with its bytes turned round.
        const f = b[42 + path * 128 ..][0..128];
        var k: usize = 0;
        while (k < 128) : (k += 4) {
            f[k + 0] = @bitCast(thm_ofst[k + 3]);
            f[k + 1] = @bitCast(thm_ofst[k + 2]);
            f[k + 2] = @bitCast(thm_ofst[k + 1]);
            f[k + 3] = @bitCast(thm_ofst[k + 0]);
        }
    }
    return b;
}

/// `rtw89_fw_h2c_rf_iqk`.
pub fn iqkCmd(out: []u8, pst: *const phy.State, st: *const State, chan: *const Chan, phy_idx: u8) []u8 {
    const b = out[0..8];
    @memset(b, 0);
    if (st.feat.iqk_v0) {
        put32(b, 0, phy_idx);
        put32(b, 4, @intFromBool(pst.cfg.dbcc_en));
        return b;
    }
    b[0] = 8;
    b[1] = 0;
    b[2] = phy_idx;
    b[3] = phy.kpath(pst, phy_idx);
    b[4] = @backingInt(chan.band_type);
    b[5] = @backingInt(chan.band_width);
    b[6] = chan.channel;
    b[7] = pst.cv;
    return b;
}

/// `rtw89_fw_h2c_rf_dpk`.
pub fn dpkCmd(out: []u8, chan: *const Chan, phy_idx: u8) []u8 {
    const b = out[0..8];
    b.* = .{ 8, phy_idx, 1, phy.RF_AB, @backingInt(chan.band_type), @backingInt(chan.band_width), chan.channel, 0 };
    return b;
}

/// `rtw89_fw_h2c_rf_txgapk`.
pub fn txgapkCmd(out: []u8, pst: *const phy.State, chan: *const Chan, phy_idx: u8) []u8 {
    const b = out[0..8];
    b.* = .{ 8, 2, phy_idx, phy.RF_AB, @backingInt(chan.band_type), @backingInt(chan.band_width), chan.channel, pst.cv };
    return b;
}

/// `rtw89_fw_h2c_rf_dack`.
pub fn dackCmd(out: []u8, phy_idx: u8) []u8 {
    const b = out[0..3];
    b.* = .{ 3, phy_idx, 0 };
    return b;
}

/// `rtw89_fw_h2c_rf_rxdck`.
pub fn rxdckCmd(out: []u8, st: *const State, chan: *const Chan, phy_idx: u8, is_chl_k: bool) []u8 {
    const len: u8 = if (st.feat.rxdck_v0) 8 else 9;
    const b = out[0..len];
    @memset(b, 0);
    b[0] = len;
    b[1] = phy_idx;
    b[2] = 0;
    b[3] = phy.RF_AB;
    b[4] = @backingInt(chan.band_type);
    b[5] = @backingInt(chan.band_width);
    b[6] = chan.channel;
    b[7] = 0;
    if (!st.feat.rxdck_v0) b[8] = @intFromBool(is_chl_k);
    return b;
}

// Running them. `d` is the driver: `d.io` its register access, `d.radio`
// the radio's state (`phy`, `rfk`, `tables`), `d.sendOutsrc(class, func,
// body)` one command to the firmware, `d.poll(sink)` the RX queue read
// (which hands the firmware's reports to `onReport`).

/// `rtw89_phy_rfk_report_prep`: a report from before is not this one's.
fn prep(st: *State) void {
    st.report = null;
}

/// `rtw89_phy_rfk_report_wait`.
fn wait(d: anytype, sink: anytype, kind: Kind, ms: u32) Result {
    const st: *State = &d.radio.rfk;
    const end = d.io.bus.nowUs() + @as(u64, ms) * 1000;
    var res: Result = undefined;
    while (true) {
        if (st.report) |rep| {
            res = if (rep.state == STATE_OK) .ok else .failed;
            break;
        }
        // The clock each round, also while other packets keep coming;
        // and the firmware's error that resets the rings (the report
        // will not come).
        if (d.io.bus.nowUs() >= end or d.checkHalt()) {
            res = .timeout;
            break;
        }
        if (d.poll(sink) == 0) d.io.delayUs(50);
    }
    st.results[@backingInt(kind)] = res;
    return res;
}

fn sendAndWait(d: anytype, sink: anytype, kind: Kind, func: u32, body: []const u8, ms: u32) Result {
    const st: *State = &d.radio.rfk;
    prep(st);
    d.sendOutsrc(phy.H2C_CL_OUTSRC_RF_FW_RFK, func, body) catch {
        st.results[@backingInt(kind)] = .not_sent;
        return .not_sent;
    };
    return wait(d, sink, kind, ms);
}

/// `rtw89_phy_rfk_pre_ntfy_and_wait`.
pub fn preNtfyAndWait(d: anytype, sink: anytype, phy_idx: u8, ms: u32) Result {
    const st: *State = &d.radio.rfk;
    const pst: *phy.State = &d.radio.phy;
    var buf: [PRE_NTFY_V0_SIZE]u8 = undefined;
    var res: Result = .ok;
    if (st.feat.pre_ntfy) |ver| {
        var v0: PreV0 = .{};
        if (ver == 0) {
            v0.ktbl_sel0 = phy.rmask(&d.io, r.R_COEF_SEL, r.B_COEF_SEL_IQC_V1);
            v0.ktbl_sel1 = phy.rmask(&d.io, r.R_COEF_SEL_C1, r.B_COEF_SEL_IQC_V1);
            v0.rfmod0 = phy.rfRead(&d.io, phy.PATH_A, r.RR_CFGCH, phy.RFREG_MASK);
            v0.rfmod1 = phy.rfRead(&d.io, phy.PATH_B, r.RR_CFGCH, phy.RFREG_MASK);
        }
        prep(st);
        // (Linux waits for the report whether or not the notice went.)
        d.sendOutsrc(phy.H2C_CL_OUTSRC_RF_FW_RFK, H2C_FUNC_RFK_PRE_NOTIFY, preNtfy(&buf, pst, ver, phy_idx, v0)) catch {};
        res = wait(d, sink, .pre_ntfy, ms);
        if (res != .ok) return res;
    }
    if (st.feat.pre_ntfy_mcc) |ver| {
        d.sendOutsrc(phy.H2C_CL_OUTSRC_RF_FW_NOTIFY, H2C_FUNC_OUTSRC_RF_MCC_INFO, preNtfyMcc(&buf, pst, ver, phy_idx)) catch return .not_sent;
    }
    return res;
}

pub fn tssiAndWait(d: anytype, sink: anytype, chan: *const Chan, phy_idx: u8, mode: u8, ms: u32) Result {
    var buf: [TSSI_SIZE]u8 = undefined;
    return sendAndWait(d, sink, .tssi, H2C_FUNC_RFK_TSSI_OFFLOAD, tssiCmd(&buf, &d.radio.phy, &d.radio.rfk, &d.radio.tables, chan, phy_idx, mode), ms);
}

pub fn dackAndWait(d: anytype, sink: anytype, phy_idx: u8, ms: u32) Result {
    var buf: [3]u8 = undefined;
    return sendAndWait(d, sink, .dack, H2C_FUNC_RFK_DACK_OFFLOAD, dackCmd(&buf, phy_idx), ms);
}

pub fn rxdckAndWait(d: anytype, sink: anytype, chan: *const Chan, phy_idx: u8, is_chl_k: bool, ms: u32) Result {
    var buf: [9]u8 = undefined;
    return sendAndWait(d, sink, .rx_dck, H2C_FUNC_RFK_RXDCK_OFFLOAD, rxdckCmd(&buf, &d.radio.rfk, chan, phy_idx, is_chl_k), ms);
}

// How long Linux waits for each, in ms.
pub const MS_PRE_NTFY = 5;
pub const MS_DACK = 58;
pub const MS_RXDCK_INIT = 128;
pub const MS_TXGAPK = 54;
pub const MS_IQK = 84;
pub const MS_TSSI = 20;
pub const MS_DPK = 34;
pub const MS_RXDCK = 32;
pub const MS_TSSI_SCAN = 6;

/// What is calibrated once at start (`rtw8922a_rfk_init_late`): the DACs,
/// and the receivers' DC offset. A calibration that fails or does not
/// answer does not stop the next, as in Linux.
pub fn initLate(d: anytype, sink: anytype) void {
    const pst: *phy.State = &d.radio.phy;
    const chan = phy.entityChans(pst)[0];
    var phy_idx: u8 = 0;
    while (phy_idx < 2) : (phy_idx += 1) {
        if (phy_idx == 1 and !pst.cfg.dbcc_en) break;
        _ = preNtfyAndWait(d, sink, phy_idx, MS_PRE_NTFY);
        _ = dackAndWait(d, sink, phy_idx, MS_DACK);
        _ = rxdckAndWait(d, sink, &chan, phy_idx, false, MS_RXDCK_INIT);
    }
}

/// `_wait_rx_mode`: each path out of transmit mode, waited for at most
/// 5 ms (and gone on with either way).
fn waitRxMode(io: anytype, kpath: u8) void {
    for (0..phy.PATH_NUM) |path| {
        if (kpath & (@as(u8, 1) << @intCast(path)) == 0) continue;
        const end = io.bus.nowUs() + 5000;
        while (true) {
            if (phy.rfRead(io, @intCast(path), r.RR_MOD, r.RR_MOD_MASK) != 2) break;
            if (io.bus.nowUs() >= end) break;
            io.delayUs(2);
        }
    }
}

/// A channel's calibrations, before it is used to join
/// (`rtw8922a_rfk_channel`): transmission held meanwhile.
pub fn channel(d: anytype, sink: anytype, chan: *const Chan, phy_idx: u8) void {
    const io = &d.io;
    const tx_en = phy.stopSchTx(io, phy_idx);
    waitRxMode(io, phy.RF_AB);
    _ = preNtfyAndWait(d, sink, phy_idx, MS_PRE_NTFY);
    var buf: [8]u8 = undefined;
    _ = sendAndWait(d, sink, .txgapk, H2C_FUNC_RFK_TXGAPK_OFFLOAD, txgapkCmd(&buf, &d.radio.phy, chan, phy_idx), MS_TXGAPK);
    _ = sendAndWait(d, sink, .iqk, H2C_FUNC_RFK_IQK_OFFLOAD, iqkCmd(&buf, &d.radio.phy, &d.radio.rfk, chan, phy_idx), MS_IQK);
    _ = tssiAndWait(d, sink, chan, phy_idx, TSSI_NORMAL, MS_TSSI);
    _ = sendAndWait(d, sink, .dpk, H2C_FUNC_RFK_DPK_OFFLOAD, dpkCmd(&buf, chan, phy_idx), MS_DPK);
    // (Linux names the first baseband here whichever the channel is on.)
    _ = rxdckAndWait(d, sink, chan, 0, true, MS_RXDCK);
    phy.resumeSchTx(io, phy_idx, tx_en);
}

/// After a channel set that changed the band, or the first
/// (`rtw8922a_rfk_band_changed`).
pub fn bandChanged(d: anytype, sink: anytype, chan: *const Chan, phy_idx: u8) void {
    _ = tssiAndWait(d, sink, chan, phy_idx, TSSI_SCAN, MS_TSSI_SCAN);
}
