//! The RTL8922AE's mechanisms that follow the air, as Linux's `rtw89`
//! runs them from its track work every 2 s (`rtw89_track_work` in
//! `core.c`) and sets them up in `rtw89_phy_dm_init` (`phy.c`): the
//! statistics of the station's signal (`rtw89_phy_stat_*`), the
//! environment monitor's counts of the medium's use and false alarms
//! (`rtw89_phy_env_monitor_*`, `rtw89_phy_ifs_clm_*`), the receiver's
//! detection floor that follows them (DIG, `rtw89_phy_dig_*`), the
//! crystal's trim that follows the access point's frequency offset (CFO,
//! `rtw89_phy_cfo_*`), the energy detection threshold (EDCCA,
//! `rtw89_phy_edcca_*`), the transmit path's choice by signal
//! (`rtw89_phy_tx_path_div_*`) and the calibrations' record
//! (`rtw89_core_rfk_track`).
//!
//! Only what applies to the RTL8922A is here (the BE chips' registers,
//! `rtw8922a_chip_info`'s features): it has no gain index control
//! (`support_igi`), no noise histogram (`support_noise`), no DCFO
//! register (`dcfo_comp`), no UL trigger based waveform control and no
//! antenna diversity, each named where Linux checks it. Nothing here
//! sends a command; nothing here touches the efuse. Every function takes
//! the register access, the baseband's state (`rtw89_phy.zig`) and this
//! state.

const std = @import("std");
const r = @import("rtw89_regs_phy.zig");
const phy = @import("rtw89_phy.zig");
const ch = @import("rtw89_chan.zig");
const trim = @import("rtw89_trim.zig");

pub const PHY_NUM = 2;

/// The basebands in use (`rtw89_get_active_phy_bitmap`).
pub fn activeBitmap(st: *const phy.State) u8 {
    if (!st.cfg.dbcc_en) return 1;
    return switch (st.cfg.mlo_dbcc_mode) {
        .m0_plus_2_1rf, .m0_plus_2_2rf => 2,
        .m1_plus_1_1rf, .m1_plus_1_2rf, .m2_plus_2_2rf, .dbcc_legacy => 3,
        else => 1,
    };
}

/// The basebands the chip has in use at all (`rtw89_for_each_capab_bb`).
fn capabNum(st: *const phy.State) u8 {
    return if (st.cfg.dbcc_en) 2 else 1;
}

/// `rtw89_is_mlo_1_1`.
pub fn isMlo11(st: *const phy.State) bool {
    return switch (st.cfg.mlo_dbcc_mode) {
        .m1_plus_1_1rf, .m1_plus_1_2rf, .dbcc_legacy => true,
        else => false,
    };
}

/// `DECLARE_EWMA`'s add: the first value taken whole, then each a
/// `1 / 2^weight_rcp_log2` part (`ilog2` of the declared weight).
fn ewmaAdd(internal: u32, val: u32, comptime precision: u5, comptime weight_rcp_log2: u5) u32 {
    if (internal == 0) return val << precision;
    return ((internal << weight_rcp_log2) - internal + (val << precision)) >> weight_rcp_log2;
}

// The statistics (`rtw89_phy_stat_*`).

pub const Stat = struct {
    /// Each path's temperature mean (`ewma_thermal`,
    /// `DECLARE_EWMA(thermal, 4, 4)`), in its internal form.
    avg_thermal: [2]u32 = .{ 0, 0 },
    last_thermal_max: u8 = 0,

    pub fn thermalAvg(s: *const Stat, path: usize) u32 {
        return s.avg_thermal[path] >> 4;
    }
};

/// `rtw89_phy_stat_thermal_update`.
fn statThermalUpdate(dm: *State, t: *const trim.PowerTrim) void {
    var th_max: u8 = 0;
    for (0..2) |i| {
        const th = trim.thermal(t, @intCast(i));
        if (th != 0) dm.stat.avg_thermal[i] = ewmaAdd(dm.stat.avg_thermal[i], th, 4, 2);
        th_max = @max(th_max, th);
    }
    dm.stat.last_thermal_max = th_max;
}

/// `rtw89_phy_stat_init`. (The packet statistics, the beacons' signal and
/// the path difference it also clears are not kept here: Linux reads
/// them only for its debug files and for chips with `path_diff_update`.)
pub fn statInit(dm: *State, t: *const trim.PowerTrim) void {
    dm.stat = .{};
    statThermalUpdate(dm, t);
}

/// `rtw89_phy_stat_track`. `rssi_avg_raw` is the station's signal mean
/// (`ewma_rssi_read(&rtwsta_link->avg_rssi)`), null when there is no
/// station. The thermal protections do nothing on this chip
/// (`rtw89_phy_thermal_protect_vcore`: no `thermal_prot_vmax`;
/// `rtw89_phy_thermal_protect`: no `thermal_prot_th` without a quirk),
/// and `rtw89_phy_stat_update` only runs when its debug file asks.
pub fn statTrack(dm: *State, st: *const phy.State, t: *const trim.PowerTrim, rssi_avg_raw: ?u8) void {
    statThermalUpdate(dm, t);
    // `rtw89_phy_stat_rssi_update`: the least signal of the stations on
    // each baseband in use; the station's link is on PHY 0.
    const active = activeBitmap(st);
    for (0..PHY_NUM) |i| {
        if (active & (@as(u8, 1) << @intCast(i)) != 0) dm.bb[i].rssi_min = 0xff;
    }
    if (rssi_avg_raw) |rssi| {
        if (rssi < dm.bb[0].rssi_min) dm.bb[0].rssi_min = rssi;
    }
}

// The environment monitor (`rtw89_phy_env_monitor_*`, the IFS-CLM
// counters and the EDCCA-CLM count; `rtw89_ccx_regs_be`).

pub const IFS_CLM_NUM = 4;
// `enum rtw89_ccx_unit`.
const CCX_4_US = 0;
const CCX_8_US = 1;
const CCX_16_US = 2;
const CCX_32_US = 3;
const CCX_US_BASE_RATIO_LOG2 = 2;
const CCX_MAX_PERIOD = 2097;
const CCX_MAX_PERIOD_UNIT = 32;
const MS_TO_4US_RATIO = 250;
const ENV_MNTR_FAIL_DWORD: u32 = 0xffffffff;
const ENV_MNTR_IFSCLM_HIS_MAX = 127;
const PERMIL = 1000;
const PERCENT = 100;
const IFS_CLM_TH0_UPPER = 64;
const IFS_CLM_TH_MUL = 4;
/// `RTW89_CCX_EDCCA_BW20_0`.
const CCX_EDCCA_BW20_0 = 0;
// `enum rtw89_env_racing_lv`.
const RAC_RELEASE = 0;
const RAC_LV_1 = 1;
const RAC_MAX_NUM = 5;
// `enum rtw89_ifs_clm_application`.
pub const IFS_CLM_INIT = 0;
pub const IFS_CLM_BACKGROUND = 1;
// `enum rtw89_env_monitor_result_level`.
pub const ENV_MON_CCX_FAIL: u8 = 0;
pub const ENV_MON_NHM: u8 = 1 << 0;
pub const ENV_MON_IFS_CLM: u8 = 1 << 3;
pub const ENV_MON_EDCCA_CLM: u8 = 1 << 4;
/// The monitor's period in the track (`para.mntr_time`).
const TRACK_MNTR_TIME_MS = 1900;

/// `struct rtw89_env_monitor_info`, without the noise histogram the
/// chip does not have.
pub const Env = struct {
    ccx_watchdog_result: u8 = 0,
    ccx_ongoing: bool = false,
    ccx_rac_lv: u8 = RAC_RELEASE,
    ifs_clm_mntr_time: u16 = 0,
    ifs_clm_app: u8 = IFS_CLM_BACKGROUND,
    ccx_period: u16 = 0,
    ccx_unit_idx: u8 = CCX_32_US,
    ifs_clm_th_l: [IFS_CLM_NUM]u16 = @splat(0),
    ifs_clm_th_h: [IFS_CLM_NUM]u16 = @splat(0),
    ifs_clm_tx: u16 = 0,
    ifs_clm_edcca_excl_cca: u16 = 0,
    ifs_clm_ofdmfa: u16 = 0,
    ifs_clm_ofdmcca_excl_fa: u16 = 0,
    ifs_clm_cckfa: u16 = 0,
    ifs_clm_cckcca_excl_fa: u16 = 0,
    ifs_clm_total_ifs: u16 = 0,
    ifs_clm_his: [IFS_CLM_NUM]u16 = @splat(0),
    ifs_clm_avg: [IFS_CLM_NUM]u16 = @splat(0),
    ifs_clm_cca: [IFS_CLM_NUM]u16 = @splat(0),
    ifs_clm_tx_ratio: u8 = 0,
    ifs_clm_edcca_excl_cca_ratio: u8 = 0,
    ifs_clm_cck_fa_ratio: u8 = 0,
    ifs_clm_ofdm_fa_ratio: u8 = 0,
    ifs_clm_cck_cca_excl_fa_ratio: u8 = 0,
    ifs_clm_ofdm_cca_excl_fa_ratio: u8 = 0,
    ifs_clm_cck_fa_permil: u16 = 0,
    ifs_clm_ofdm_fa_permil: u16 = 0,
    ifs_clm_ifs_avg: [IFS_CLM_NUM]u32 = @splat(0),
    ifs_clm_cca_avg: [IFS_CLM_NUM]u32 = @splat(0),
    edcca_clm_ratio: u8 = 0,
};

const ifs_t_addr = [IFS_CLM_NUM]u32{ r.R_IFS_T1, r.R_IFS_T2, r.R_IFS_T3, r.R_IFS_T4 };

/// `rtw89_phy_ccx_us_to_idx`, `rtw89_phy_ccx_idx_to_us`.
fn usToIdx(env: *const Env, us: u32) u16 {
    return @truncate(us >> @intCast(CCX_US_BASE_RATIO_LOG2 + env.ccx_unit_idx));
}
fn idxToUs(env: *const Env, idx: u32) u32 {
    return idx << @intCast(CCX_US_BASE_RATIO_LOG2 + env.ccx_unit_idx);
}

/// `rtw89_phy_ccx_top_setting_init`.
fn ccxTopSettingInit(io: anytype, st: *const phy.State, env: *Env, phy_idx: u8) void {
    env.ccx_ongoing = false;
    env.ccx_rac_lv = RAC_RELEASE;
    env.ccx_period = 0;
    env.ccx_unit_idx = CCX_32_US;
    phy.widx(io, st, r.R_CCX, r.B_CCX_EN_MSK, 1, phy_idx);
    phy.widx(io, st, r.R_CCX, r.B_CCX_TRIG_OPT_MSK, 1, phy_idx);
    phy.widx(io, st, r.R_CCX, r.B_MEASUREMENT_TRIG_MSK, 1, phy_idx);
    phy.widx(io, st, r.R_CCX, r.B_CCX_EDCCA_OPT_MSK_V1, CCX_EDCCA_BW20_0, phy_idx);
}

/// `rtw89_phy_ifs_clm_th_update_check`: the four regions' thresholds
/// worked out again when the application changes (each a multiple of the
/// one before, from 64 us), in the monitor's units.
fn ifsClmThUpdateCheck(env: *Env, app: u8) bool {
    if (env.ifs_clm_app == app) return false;
    // Every application but the manual debug one has these.
    var th_h_us: [IFS_CLM_NUM]u32 = @splat(0);
    env.ifs_clm_th_l[0] = 0;
    th_h_us[0] = IFS_CLM_TH0_UPPER;
    env.ifs_clm_th_h[0] = usToIdx(env, th_h_us[0]);
    for (1..IFS_CLM_NUM) |i| {
        env.ifs_clm_th_l[i] = env.ifs_clm_th_h[i - 1] +% 1;
        th_h_us[i] = th_h_us[i - 1] * IFS_CLM_TH_MUL;
        env.ifs_clm_th_h[i] = usToIdx(env, th_h_us[i]);
    }
    return true;
}

/// `rtw89_phy_ifs_clm_set_th_reg`.
fn ifsClmSetThReg(io: anytype, st: *const phy.State, env: *const Env, phy_idx: u8) void {
    for (0..IFS_CLM_NUM) |i| phy.widx(io, st, ifs_t_addr[i], r.B_IFS_T_TH_LOW_MSK, env.ifs_clm_th_l[i], phy_idx);
    for (0..IFS_CLM_NUM) |i| phy.widx(io, st, ifs_t_addr[i], r.B_IFS_T_TH_HIGH_MSK, env.ifs_clm_th_h[i], phy_idx);
}

/// `rtw89_phy_ifs_clm_setting_init`.
fn ifsClmSettingInit(io: anytype, st: *const phy.State, env: *Env, phy_idx: u8) void {
    env.ifs_clm_app = IFS_CLM_BACKGROUND;
    env.ifs_clm_mntr_time = 0;
    if (ifsClmThUpdateCheck(env, IFS_CLM_INIT)) ifsClmSetThReg(io, st, env, phy_idx);
    phy.widx(io, st, r.R_IFS_COUNTER, r.B_IFS_COLLECT_EN, 1, phy_idx);
    for (ifs_t_addr) |a| phy.widx(io, st, a, r.B_IFS_T_EN_MSK, 1, phy_idx);
}

/// `rtw89_phy_env_monitor_init`, for each baseband the chip has in use.
pub fn envMonitorInit(io: anytype, st: *const phy.State, dm: *State) void {
    for (0..capabNum(st)) |i| {
        const env = &dm.bb[i].env;
        ccxTopSettingInit(io, st, env, @intCast(i));
        ifsClmSettingInit(io, st, env, @intCast(i));
    }
}

/// `rtw89_phy_ccx_get_report`: a count as a part of `score` of the
/// period, rounded, below `score`.
fn ccxGetReport(env: *const Env, report: u16, score: u16) u16 {
    const numer: u32 = @as(u32, report) * score + (env.ccx_period >> 1);
    var ret: u16 = 0;
    if (env.ccx_period != 0) ret = @truncate(numer / env.ccx_period);
    return if (ret >= score) score - 1 else ret;
}

/// `rtw89_phy_ifs_clm_get_utility`.
fn ifsClmGetUtility(env: *Env) void {
    env.ifs_clm_tx_ratio = @truncate(ccxGetReport(env, env.ifs_clm_tx, PERCENT));
    env.ifs_clm_edcca_excl_cca_ratio = @truncate(ccxGetReport(env, env.ifs_clm_edcca_excl_cca, PERCENT));
    env.ifs_clm_cck_fa_ratio = @truncate(ccxGetReport(env, env.ifs_clm_cckfa, PERCENT));
    env.ifs_clm_ofdm_fa_ratio = @truncate(ccxGetReport(env, env.ifs_clm_ofdmfa, PERCENT));
    env.ifs_clm_cck_cca_excl_fa_ratio = @truncate(ccxGetReport(env, env.ifs_clm_cckcca_excl_fa, PERCENT));
    env.ifs_clm_ofdm_cca_excl_fa_ratio = @truncate(ccxGetReport(env, env.ifs_clm_ofdmcca_excl_fa, PERCENT));
    env.ifs_clm_cck_fa_permil = ccxGetReport(env, env.ifs_clm_cckfa, PERMIL);
    env.ifs_clm_ofdm_fa_permil = ccxGetReport(env, env.ifs_clm_ofdmfa, PERMIL);
    for (0..IFS_CLM_NUM) |i| {
        env.ifs_clm_ifs_avg[i] = if (env.ifs_clm_his[i] > ENV_MNTR_IFSCLM_HIS_MAX)
            ENV_MNTR_FAIL_DWORD
        else
            idxToUs(env, env.ifs_clm_avg[i]);
        var res = idxToUs(env, env.ifs_clm_cca[i]);
        res += env.ifs_clm_his[i] >> 1;
        res = if (env.ifs_clm_his[i] != 0) res / env.ifs_clm_his[i] else 0;
        env.ifs_clm_cca_avg[i] = res;
    }
}

fn rd16(io: anytype, st: *const phy.State, addr: u32, mask: u32, phy_idx: u8) u16 {
    return @truncate(phy.ridx(io, st, addr, mask, phy_idx));
}

/// `rtw89_phy_ifs_clm_get_result`. False: the measurement is not done.
fn ifsClmGetResult(io: anytype, st: *const phy.State, env: *Env, phy_idx: u8) bool {
    if (phy.ridx(io, st, r.R_IFSCNT_V1, r.B_IFSCNT_DONE_MSK, phy_idx) == 0) return false;
    env.ifs_clm_tx = rd16(io, st, r.R_IFS_CLM_TX_CNT_V1, r.B_IFS_CLM_TX_CNT_MSK, phy_idx);
    env.ifs_clm_edcca_excl_cca = rd16(io, st, r.R_IFS_CLM_TX_CNT_V1, r.B_IFS_CLM_EDCCA_EXCLUDE_CCA_FA_MSK, phy_idx);
    env.ifs_clm_cckcca_excl_fa = rd16(io, st, r.R_IFS_CLM_CCA_V1, r.B_IFS_CLM_CCKCCA_EXCLUDE_FA_MSK, phy_idx);
    env.ifs_clm_ofdmcca_excl_fa = rd16(io, st, r.R_IFS_CLM_CCA_V1, r.B_IFS_CLM_OFDMCCA_EXCLUDE_FA_MSK, phy_idx);
    env.ifs_clm_cckfa = rd16(io, st, r.R_IFS_CLM_FA_V1, r.B_IFS_CLM_CCK_FA_MSK, phy_idx);
    env.ifs_clm_ofdmfa = rd16(io, st, r.R_IFS_CLM_FA_V1, r.B_IFS_CLM_OFDM_FA_MSK, phy_idx);
    env.ifs_clm_his[0] = rd16(io, st, r.R_IFS_HIS_V1, r.B_IFS_T1_HIS_MSK, phy_idx);
    env.ifs_clm_his[1] = rd16(io, st, r.R_IFS_HIS_V1, r.B_IFS_T2_HIS_MSK, phy_idx);
    env.ifs_clm_his[2] = rd16(io, st, r.R_IFS_HIS_V1, r.B_IFS_T3_HIS_MSK, phy_idx);
    env.ifs_clm_his[3] = rd16(io, st, r.R_IFS_HIS_V1, r.B_IFS_T4_HIS_MSK, phy_idx);
    env.ifs_clm_avg[0] = rd16(io, st, r.R_IFS_AVG_L_V1, r.B_IFS_LO_MSK, phy_idx);
    env.ifs_clm_avg[1] = rd16(io, st, r.R_IFS_AVG_L_V1, r.B_IFS_HI_MSK, phy_idx);
    env.ifs_clm_avg[2] = rd16(io, st, r.R_IFS_AVG_H_V1, r.B_IFS_LO_MSK, phy_idx);
    env.ifs_clm_avg[3] = rd16(io, st, r.R_IFS_AVG_H_V1, r.B_IFS_HI_MSK, phy_idx);
    env.ifs_clm_cca[0] = rd16(io, st, r.R_IFS_CCA_L_V1, r.B_IFS_LO_MSK, phy_idx);
    env.ifs_clm_cca[1] = rd16(io, st, r.R_IFS_CCA_L_V1, r.B_IFS_HI_MSK, phy_idx);
    env.ifs_clm_cca[2] = rd16(io, st, r.R_IFS_CCA_H_V1, r.B_IFS_LO_MSK, phy_idx);
    env.ifs_clm_cca[3] = rd16(io, st, r.R_IFS_CCA_H_V1, r.B_IFS_HI_MSK, phy_idx);
    env.ifs_clm_total_ifs = rd16(io, st, r.R_IFSCNT_V1, r.B_IFSCNT_TOTAL_CNT_MSK, phy_idx);
    ifsClmGetUtility(env);
    return true;
}

/// `rtw89_phy_edcca_clm_get_result`.
fn edccaClmGetResult(io: anytype, st: *const phy.State, env: *Env, phy_idx: u8) bool {
    if (phy.ridx(io, st, r.R_CLM_EDCCA_RDY_V1, r.B_CLM_EDCCA_RDY, phy_idx) == 0) return false;
    const val = rd16(io, st, r.R_CLM_EDCCA_RESULT_V1, r.B_CLM_EDCCA_RESULT, phy_idx);
    env.edcca_clm_ratio = @truncate(ccxGetReport(env, val, PERCENT));
    return true;
}

/// `rtw89_phy_ccx_racing_ctrl`. False: a measurement of a level not
/// below runs.
fn ccxRacingCtrl(env: *Env, level: u8) bool {
    if (level >= RAC_MAX_NUM) return false;
    if (env.ccx_ongoing) {
        if (level <= env.ccx_rac_lv) return false;
        env.ccx_ongoing = false;
    }
    env.ccx_rac_lv = level;
    return true;
}

/// `rtw89_phy_ccx_ms_to_period_unit`.
fn msToPeriodUnit(time_ms_in: u16) struct { period: u32, unit_idx: u8 } {
    const time_ms: u32 = @min(time_ms_in, CCX_MAX_PERIOD);
    const quotient: u8 = @truncate(CCX_MAX_PERIOD_UNIT * time_ms / CCX_MAX_PERIOD);
    const idx: u8 = if (quotient < 4) CCX_4_US else if (quotient < 8) CCX_8_US else if (quotient < 16) CCX_16_US else CCX_32_US;
    return .{ .period = (time_ms * MS_TO_4US_RATIO) >> @intCast(idx), .unit_idx = idx };
}

/// `rtw89_phy_ifs_clm_set`. False: not set (Linux's error).
fn ifsClmSet(io: anytype, st: *const phy.State, env: *Env, phy_idx: u8, mntr_time: u16, rac_lv: u8, app: u8) bool {
    if (mntr_time == 0) return false;
    if (!ccxRacingCtrl(env, rac_lv)) return false;
    if (mntr_time != env.ifs_clm_mntr_time) {
        const pu = msToPeriodUnit(mntr_time);
        phy.widx(io, st, r.R_IFS_COUNTER, r.B_IFS_CLM_PERIOD_MSK, pu.period, phy_idx);
        phy.widx(io, st, r.R_IFS_COUNTER, r.B_IFS_CLM_COUNTER_UNIT_MSK, pu.unit_idx, phy_idx);
        env.ifs_clm_mntr_time = mntr_time;
        env.ccx_period = @truncate(pu.period);
        env.ccx_unit_idx = pu.unit_idx;
    }
    if (ifsClmThUpdateCheck(env, app)) {
        env.ifs_clm_app = app;
        ifsClmSetThReg(io, st, env, phy_idx);
    }
    return true;
}

/// `rtw89_phy_ccx_trigger`: the counters cleared and a measurement
/// started (the noise histogram's part is for chips that have one).
fn ccxTrigger(io: anytype, st: *const phy.State, env: *Env, phy_idx: u8) void {
    phy.widx(io, st, r.R_IFS_COUNTER, r.B_IFS_COUNTER_CLR_MSK, 0, phy_idx);
    phy.widx(io, st, r.R_CCX, r.B_MEASUREMENT_TRIG_MSK, 0, phy_idx);
    phy.widx(io, st, r.R_IFS_COUNTER, r.B_IFS_COUNTER_CLR_MSK, 1, phy_idx);
    phy.widx(io, st, r.R_CCX, r.B_MEASUREMENT_TRIG_MSK, 1, phy_idx);
    env.ccx_ongoing = true;
}

/// `__rtw89_phy_env_monitor_track`: the last period's counts read, and
/// the next started.
fn envMonitorTrackBb(io: anytype, st: *const phy.State, env: *Env, phy_idx: u8) void {
    env.ccx_watchdog_result = ENV_MON_CCX_FAIL;
    if (ifsClmGetResult(io, st, env, phy_idx)) env.ccx_watchdog_result |= ENV_MON_IFS_CLM;
    if (edccaClmGetResult(io, st, env, phy_idx)) env.ccx_watchdog_result |= ENV_MON_EDCCA_CLM;
    // `rtw89_phy_ccx_racing_release`.
    env.ccx_ongoing = false;
    env.ccx_rac_lv = RAC_RELEASE;
    env.ifs_clm_app = IFS_CLM_BACKGROUND;
    var chk_result: u8 = ENV_MON_CCX_FAIL;
    if (ifsClmSet(io, st, env, phy_idx, TRACK_MNTR_TIME_MS, RAC_LV_1, IFS_CLM_BACKGROUND)) chk_result |= ENV_MON_IFS_CLM;
    if (chk_result != 0) ccxTrigger(io, st, env, phy_idx);
}

/// `rtw89_phy_env_monitor_track`, for each baseband in use.
pub fn envMonitorTrack(io: anytype, st: *const phy.State, dm: *State) void {
    const active = activeBitmap(st);
    for (0..PHY_NUM) |i| {
        if (active & (@as(u8, 1) << @intCast(i)) == 0) continue;
        envMonitorTrackBb(io, st, &dm.bb[i].env, @intCast(i));
    }
}

// The receiver's detection floor (DIG, `rtw89_phy_dig_*`, with
// `rtw8922a_dig_regs`). The chip has no initial gain index control
// (`support_igi` is only the RTL8852A's first cuts'), so the gain tables
// are never read and the LNA, TIA and RXB indexes never written
// (`rtw89_phy_dig_update_gain_para`, `rtw89_phy_dig_set_igi_cr`,
// `rtw89_phy_dig_config_igi` return at once); the SDAGC's following of
// the PAGC is the AX chips' (`rtw89_phy_dig_sdagc_follow_pagc_config`).

const FA_TH_NUM = 4;
const IGI_RSSI_TH_NUM = 5;
const LNA_IDX_MAX = 6;
const TIA_IDX_MAX = 1;
const RXB_IDX_MAX = 31;
const IGI_RSSI_MAX = 110;
const PD_TH_MAX_RSSI = 70;
const PD_TH_MIN_RSSI = 8;
const CCKPD_TH_MIN_RSSI = -18;
const PD_TH_BW160_CMP_VAL = 9;
const PD_TH_BW80_CMP_VAL = 6;
const PD_TH_BW40_CMP_VAL = 3;
const PD_TH_BW20_CMP_VAL = 0;
const IGI_OFFSET_MAX = 25;
const IGI_OFFSET_MUL = 2;
const IGI_RSSI_MIN = 10;
const ABS_IGI_MIN = 0xc;
const RSSI_NOLINK: u8 = 22;
const igi_rssi_th = [IGI_RSSI_TH_NUM]u8{ 68, 84, 90, 98, 104 };
const fa_th_2g = [FA_TH_NUM]u16{ 22, 44, 66, 88 };
const fa_th_5g = [FA_TH_NUM]u16{ 4, 8, 12, 16 };
const fa_th_nolink = [FA_TH_NUM]u16{ 196, 352, 440, 528 };
const PD_LOW_TH_OFFSET = 16;
const DYNAMIC_IGI_MIN = 0x20;
const IGI_MAX_PERFORMANCE_MODE = 0x5a;
const DYNAMIC_PD_THRESHOLD_MAX = 0;
/// `RTW89_DIAG_BB_PD_MAX_PERIOD`.
const DIAG_BB_PD_MAX_PERIOD = 5;

// `enum rtw89_dig_noisy_level`.
pub const NOISY_LEVEL0: i8 = -1;
pub const NOISY_LEVEL1: i8 = 0;
pub const NOISY_LEVEL2: i8 = 1;
pub const NOISY_LEVEL3: i8 = 2;
pub const NOISY_LEVEL_MAX: i8 = 3;

/// `struct rtw89_agc_gaincode_set`.
pub const Gaincode = struct { lna_idx: u8 = 0, tia_idx: u8 = 0, rxb_idx: u8 = 0 };

/// `struct rtw89_dig_info`, without the gain tables the chip does not
/// read.
pub const Dig = struct {
    cur_gaincode: Gaincode = .{},
    force_gaincode_idx_en: bool = false,
    force_gaincode: Gaincode = .{},
    noisy_lv: i8 = NOISY_LEVEL0,
    igi_rssi_th: [IGI_RSSI_TH_NUM]u8 = @splat(0),
    fa_th: [FA_TH_NUM]u16 = @splat(0),
    igi_rssi: u8 = 0,
    igi_fa_rssi: u8 = 0,
    fa_rssi_ofst: u8 = 0,
    dyn_igi_max: u8 = 0,
    dyn_igi_min: u8 = 0,
    dyn_pd_th_en: bool = false,
    dyn_pd_th_max: u8 = 0,
    dyn_pd_max_cnt: u8 = 0,
    pd_low_th_ofst: u8 = 0,
    bak_dig: u32 = 0,
    is_linked_pre: bool = false,
    bypass_dig: bool = false,
    pause_dig: bool = false,
    /// Tracks in which the floor stayed at its highest in a noisy air
    /// while linked (`diag_bb_cnt[RTW89_DIAG_BB_PD]`).
    diag_pd: u32 = 0,
};

/// `rtw89_phy_dig_update_rssi_info`.
fn digUpdateRssiInfo(dig: *Dig, rssi_min: u8, linked: bool) void {
    dig.igi_rssi = if (linked) rssi_min >> 1 else RSSI_NOLINK;
}

/// `rtw89_phy_dig_update_para`: the band's false alarm thresholds.
fn digUpdatePara(dig: *Dig, chan: *const ch.Chan, linked: bool) void {
    switch (chan.band_type) {
        .g2 => {
            dig.fa_th = if (linked) fa_th_2g else fa_th_nolink;
            dig.force_gaincode_idx_en = false;
        },
        else => {
            dig.fa_th = if (linked) fa_th_5g else fa_th_nolink;
            dig.force_gaincode_idx_en = true;
        },
    }
    dig.dyn_pd_th_en = true;
    dig.igi_rssi_th = igi_rssi_th;
}

/// `rtw89_phy_dig_para_reset`.
fn digParaReset(dig: *Dig) void {
    dig.cur_gaincode = .{ .lna_idx = LNA_IDX_MAX, .tia_idx = TIA_IDX_MAX, .rxb_idx = RXB_IDX_MAX };
    dig.force_gaincode = .{ .lna_idx = LNA_IDX_MAX, .tia_idx = TIA_IDX_MAX, .rxb_idx = RXB_IDX_MAX };
    dig.dyn_igi_max = IGI_MAX_PERFORMANCE_MODE;
    dig.dyn_igi_min = DYNAMIC_IGI_MIN;
    dig.dyn_pd_th_max = DYNAMIC_PD_THRESHOLD_MAX;
    dig.dyn_pd_max_cnt = 0;
    dig.pd_low_th_ofst = PD_LOW_TH_OFFSET;
    dig.is_linked_pre = false;
}

/// `rtw89_phy_dig_cal_under_region` (a BE chip: no sub-band filter's).
fn digUnderRegion(dig: *const Dig, chan: *const ch.Chan) u8 {
    return dig.pd_low_th_ofst + switch (chan.band_width) {
        .w40 => @as(u8, PD_TH_BW40_CMP_VAL),
        .w80 => PD_TH_BW80_CMP_VAL,
        .w160 => PD_TH_BW160_CMP_VAL,
        else => PD_TH_BW20_CMP_VAL,
    };
}

/// `rtw89_phy_dig_dyn_pd_th` (and `__rtw89_phy_dig_dyn_pd_th`): the OFDM
/// detection floor, and the CCK one (`support_cckpd` holds on this chip).
fn digDynPdTh(io: anytype, st: *const phy.State, dig: *Dig, chan: *const ch.Chan, rssi: u8, enable: bool, phy_idx: u8) void {
    const under = digUnderRegion(dig, chan);
    dig.dyn_pd_th_max = dig.igi_rssi;
    const final_rssi = @min(rssi, dig.igi_rssi);
    const ofdm_cca_th = std.math.clamp(final_rssi, PD_TH_MIN_RSSI + under, PD_TH_MAX_RSSI + under);
    const pd_val: u32 = if (enable) (ofdm_cca_th - under - PD_TH_MIN_RSSI) >> 1 else 0;
    dig.bak_dig = pd_val;
    phy.widx(io, st, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_LOWER_BOUND_MSK, pd_val, phy_idx);
    phy.widx(io, st, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_SPATIAL_REUSE_EN_MSK_V1, @intFromBool(enable), phy_idx);

    const diff: i32 = @as(i32, final_rssi) - under;
    const cck_cca_th: i32 = @max(@as(i32, @as(i8, @truncate(diff))), CCKPD_TH_MIN_RSSI);
    const cck_pd: u32 = phy.sv(cck_cca_th - IGI_RSSI_MAX);
    phy.widx(io, st, r.R_BMODE_PDTH_EN_V2, r.B_BMODE_PDTH_LIMIT_EN_MSK_V1, @intFromBool(enable), phy_idx);
    phy.widx(io, st, r.R_BMODE_PDTH_V2, r.B_BMODE_PDTH_LOWER_BOUND_MSK_V1, cck_pd, phy_idx);
}

/// `rtw89_phy_dig_reset`.
fn digReset(io: anytype, st: *const phy.State, dig: *Dig, chan: *const ch.Chan, linked: bool, phy_idx: u8) void {
    dig.bypass_dig = false;
    digParaReset(dig);
    digDynPdTh(io, st, dig, chan, RSSI_NOLINK, false, phy_idx);
    digUpdatePara(dig, chan, linked);
}

/// `rtw89_phy_dig_init`, for each baseband the chip has in use.
pub fn digInit(io: anytype, st: *const phy.State, dm: *State) void {
    const chans = phy.entityChans(st);
    for (0..capabNum(st)) |i| digReset(io, st, &dm.bb[i].dig, &chans[i], dm.assoc, @intCast(i));
}

/// `rtw89_phy_dig_igi_offset_by_env`: the offset raised by the false
/// alarms' level, or let down.
fn digIgiOffsetByEnv(dig: *Dig, env: *const Env) void {
    const fa_ratio: u16 = env.ifs_clm_cck_fa_permil +% env.ifs_clm_ofdm_fa_permil;
    const noisy_lv: i8 = if (fa_ratio < dig.fa_th[0])
        NOISY_LEVEL0
    else if (fa_ratio < dig.fa_th[1])
        NOISY_LEVEL1
    else if (fa_ratio < dig.fa_th[2])
        NOISY_LEVEL2
    else if (fa_ratio < dig.fa_th[3])
        NOISY_LEVEL3
    else
        NOISY_LEVEL_MAX;
    var igi_offset: u8 = dig.fa_rssi_ofst;
    if (noisy_lv == NOISY_LEVEL0 and igi_offset < 2) {
        igi_offset = 0;
    } else {
        const v: i32 = @as(i32, igi_offset) + @as(i32, noisy_lv) * IGI_OFFSET_MUL;
        igi_offset = @truncate(@as(u32, @bitCast(v)));
    }
    dig.fa_rssi_ofst = @min(igi_offset, IGI_OFFSET_MAX);
    dig.noisy_lv = noisy_lv;
}

/// `rtw89_phy_dig_diag`.
fn digDiag(dig: *Dig, linked: bool) void {
    if (dig.dyn_igi_max != dig.igi_fa_rssi or dig.noisy_lv < NOISY_LEVEL_MAX) {
        dig.dyn_pd_max_cnt = 0;
        return;
    }
    dig.dyn_pd_max_cnt +%= 1;
    if (dig.dyn_pd_max_cnt < DIAG_BB_PD_MAX_PERIOD or !linked) return;
    dig.diag_pd += 1;
}

/// `rtw89_phy_cal_igi_fa_rssi`.
fn calIgiFaRssi(dig: *Dig, env: *const Env, linked: bool) void {
    digIgiOffsetByEnv(dig, env);
    const igi_min: u8 = @intCast(@max(@as(i32, dig.igi_rssi) - IGI_RSSI_MIN, 0));
    dig.dyn_igi_max = @min(igi_min + IGI_OFFSET_MAX, IGI_MAX_PERFORMANCE_MODE);
    dig.dyn_igi_min = @max(igi_min, ABS_IGI_MIN);
    if (dig.dyn_igi_max >= dig.dyn_igi_min) {
        dig.igi_fa_rssi +%= dig.fa_rssi_ofst;
        dig.igi_fa_rssi = std.math.clamp(dig.igi_fa_rssi, dig.dyn_igi_min, dig.dyn_igi_max);
    } else {
        dig.igi_fa_rssi = dig.dyn_igi_max;
    }
    digDiag(dig, linked);
}

/// `__rtw89_phy_dig`. (Never in MCC here: one link.)
fn digBb(io: anytype, st: *const phy.State, bb: *Bb, chan: *const ch.Chan, linked: bool, phy_idx: u8) void {
    const dig = &bb.dig;
    if (dig.bypass_dig) {
        dig.bypass_dig = false;
        return;
    }
    digUpdateRssiInfo(dig, bb.rssi_min, linked);
    if (dig.pause_dig) return;
    if (dig.is_linked_pre != linked) {
        // First connected, or first disconnected.
        digUpdatePara(dig, chan, linked);
        dig.igi_fa_rssi = dig.igi_rssi;
    }
    dig.is_linked_pre = linked;
    calIgiFaRssi(dig, &bb.env, linked);
    digDynPdTh(io, st, dig, chan, dig.igi_fa_rssi, dig.dyn_pd_th_en, phy_idx);
}

/// `rtw89_phy_dig`, for each baseband in use.
pub fn digTrack(io: anytype, st: *const phy.State, dm: *State, linked: bool) void {
    const active = activeBitmap(st);
    const chans = phy.entityChans(st);
    for (0..PHY_NUM) |i| {
        if (active & (@as(u8, 1) << @intCast(i)) == 0) continue;
        digBb(io, st, &dm.bb[i], &chans[i], linked, @intCast(i));
    }
}

/// `rtw89_phy_dig_ctrl`: the gain control held with its floor at 0, or
/// let go with the last floor (`restore`) or 0, the spatial reuse on
/// when linked.
fn digCtrl(io: anytype, st: *const phy.State, dig: *Dig, pause: bool, restore: bool, linked: bool, phy_idx: u8) void {
    if (dig.pause_dig == pause) return;
    const en = if (pause) false else linked;
    const pd_val: u32 = if (pause) 0 else if (restore) dig.bak_dig else 0;
    phy.widx(io, st, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_LOWER_BOUND_MSK, pd_val, phy_idx);
    phy.widx(io, st, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_SPATIAL_REUSE_EN_MSK_V1, @intFromBool(en), phy_idx);
    dig.pause_dig = pause;
}

/// `rtw89_phy_dig_suspend`.
pub fn digSuspend(io: anytype, st: *const phy.State, dm: *State) void {
    const active = activeBitmap(st);
    for (0..PHY_NUM) |i| {
        if (active & (@as(u8, 1) << @intCast(i)) == 0) continue;
        digCtrl(io, st, &dm.bb[i].dig, true, false, dm.assoc, @intCast(i));
    }
}

/// `rtw89_phy_dig_resume`.
pub fn digResume(io: anytype, st: *const phy.State, dm: *State, restore: bool) void {
    const active = activeBitmap(st);
    for (0..PHY_NUM) |i| {
        if (active & (@as(u8, 1) << @intCast(i)) == 0) continue;
        digCtrl(io, st, &dm.bb[i].dig, false, restore, dm.assoc, @intCast(i));
    }
}

/// What `rtw89_core_scan_complete` sets: the next track's gain control
/// passed over, for each baseband in use.
pub fn digBypass(st: *const phy.State, dm: *State) void {
    const active = activeBitmap(st);
    for (0..PHY_NUM) |i| {
        if (active & (@as(u8, 1) << @intCast(i)) != 0) dm.bb[i].dig.bypass_dig = true;
    }
}

// The crystal's trim by the frequency offset (CFO, `rtw89_phy_cfo_*`).
// The RTL8922A takes the offset from the frequency domain
// (`cfo_src_fd`), sets the crystal through the XTAL SI and has no DCFO
// register (`dcfo_comp` is null, so `rtw89_dcfo_comp` writes nothing).

pub const CFO_TRACK_MAX_USER = 64;
const CFO_TRK_ENABLE_TH = 2 << 2;
const CFO_TRK_STOP_TH_4 = 30 << 2;
const CFO_TRK_STOP_TH_3 = 20 << 2;
const CFO_TRK_STOP_TH_2 = 10 << 2;
const CFO_TRK_STOP_TH_1 = 3 << 2;
const CFO_TRK_STOP_TH = 2 << 2;
const CFO_SW_COMP_FINE_TUNE = 2 << 2;
const CFO_PERIOD_CNT = 15;
const CFO_BOUND = 64;
const CFO_TP_UPPER = 100;
const CFO_TP_LOWER = 50;
pub const CFO_COMP_PERIOD = 250;
const CFO_TF_CNT_TH = 300;
/// `dcfo_comp_sft` of the chip.
const DCFO_COMP_SFT = 0;

// `enum rtw89_phy_cfo_status`.
pub const DCFO_STATE_NORMAL: u8 = 0;
pub const DCFO_STATE_ENHANCE: u8 = 1;
pub const DCFO_STATE_HOLD: u8 = 2;

/// `struct rtw89_cfo_tracking_info`.
pub const Cfo = struct {
    cfo_timer_ms: u16 = 0,
    cfo_trig_by_timer_en: bool = false,
    phy_cfo_status: u8 = DCFO_STATE_NORMAL,
    /// `RTW89_CFO_UL_OFDMA_ACC_ENABLE`.
    ul_ofdma_acc_en: bool = true,
    phy_cfo_trk_cnt: u8 = 0,
    is_adjust: bool = false,
    crystal_cap: u8 = 0,
    crystal_cap_default: u8 = 0,
    def_x_cap: u8 = 0,
    x_cap_ofst: i8 = 0,
    cfo_tail: [CFO_TRACK_MAX_USER]i32 = @splat(0),
    cfo_cnt: [CFO_TRACK_MAX_USER]u16 = @splat(0),
    cfo_avg_pre: i32 = 0,
    cfo_avg: [CFO_TRACK_MAX_USER]i32 = @splat(0),
    pre_cfo_avg: [CFO_TRACK_MAX_USER]i32 = @splat(0),
    dcfo_avg: i32 = 0,
    dcfo_avg_pre: i32 = 0,
    packet_count: u32 = 0,
    packet_count_pre: u32 = 0,
    divergence_lock_en: bool = false,
    x_cap_lb: u8 = 0,
    x_cap_ub: u8 = 0,
    lock_cnt: u8 = 0,
    /// Offsets of a MAC ID beyond the table (Linux warns of each).
    out_of_range: u32 = 0,
    /// XTAL SI accesses that did not end in time.
    xtal_faults: u32 = 0,
};

/// `phy_div`: 0 for a divisor of 0.
fn phyDiv(a: i32, b: i32) i32 {
    return if (b != 0) @divTrunc(a, b) else 0;
}

/// `rtw89_phy_cfo_set_crystal_cap`: written to both of the crystal's
/// trims and read back (`rtw89_mac_write_xtal_si`, `_read_xtal_si`).
fn setCrystalCap(io: anytype, cfo: *Cfo, crystal_cap: u8, force: bool) void {
    if (!force and cfo.crystal_cap == crystal_cap) return;
    io.xtalWrite(r.XTAL_SI_XTAL_SC_XO, crystal_cap, r.XTAL_SC_XO_MASK) catch {
        cfo.xtal_faults += 1;
    };
    io.xtalWrite(r.XTAL_SI_XTAL_SC_XI, crystal_cap, r.XTAL_SC_XI_MASK) catch {
        cfo.xtal_faults += 1;
    };
    // A read that fails keeps the value just written. (Linux keeps the 0
    // its variable began with: the next step would then start from a
    // capacitance the crystal does not have, and jump.)
    _ = io.xtalRead(r.XTAL_SI_XTAL_SC_XO) catch blk: {
        cfo.xtal_faults += 1;
        break :blk crystal_cap;
    };
    const sc_xi = io.xtalRead(r.XTAL_SI_XTAL_SC_XI) catch blk: {
        cfo.xtal_faults += 1;
        break :blk crystal_cap;
    };
    cfo.crystal_cap = sc_xi;
    cfo.x_cap_ofst = @truncate(@as(i32, cfo.crystal_cap) - cfo.def_x_cap);
}

/// `rtw89_phy_cfo_reset`: one step back toward the efuse's trim.
fn cfoReset(io: anytype, cfo: *Cfo) void {
    cfo.def_x_cap = cfo.crystal_cap_default & r.B_AX_XTAL_SC_MASK;
    cfo.is_adjust = false;
    if (cfo.crystal_cap == cfo.def_x_cap) return;
    var cap = cfo.crystal_cap;
    if (cap > cfo.def_x_cap) cap -%= 1 else cap +%= 1;
    setCrystalCap(io, cfo, cap, false);
}

/// `rtw89_phy_cfo_init`: the crystal set to the efuse's trim (`xtal_cap`,
/// the RF block's `xtal_k`), and the compensation's weight
/// (`rtw89_dcfo_comp_init`, a BE chip's part).
pub fn cfoInit(io: anytype, st: *const phy.State, dm: *State, xtal_cap: u8) void {
    const cfo = &dm.cfo;
    cfo.crystal_cap_default = xtal_cap & r.B_AX_XTAL_SC_MASK;
    cfo.crystal_cap = cfo.crystal_cap_default;
    cfo.def_x_cap = cfo.crystal_cap;
    cfo.x_cap_ub = @intCast(@min(@as(i32, cfo.def_x_cap) + CFO_BOUND, 0x7f));
    cfo.x_cap_lb = @intCast(@max(@as(i32, cfo.def_x_cap) - CFO_BOUND, 0x1));
    setCrystalCap(io, cfo, cfo.crystal_cap_default, true);
    phy.setRegs(io, st, r.R_DCFO_OPT_BE, r.B_DCFO_OPT_EN_BE, 1);
    phy.setRegs(io, st, r.R_DCFO_WEIGHT_BE, r.B_DCFO_WEIGHT_MSK_BE, 8);
    cfo.cfo_timer_ms = 2000;
    cfo.cfo_trig_by_timer_en = false;
    cfo.phy_cfo_trk_cnt = 0;
    cfo.phy_cfo_status = DCFO_STATE_NORMAL;
    cfo.ul_ofdma_acc_en = true;
}

/// `rtw89_phy_cfo_crystal_cap_adjust`: the crystal moved by the offset,
/// in kHz times 4, between the thresholds that start and stop it.
fn cfoCrystalCapAdjust(io: anytype, cfo: *Cfo, curr_cfo: i32) void {
    if (curr_cfo == 0) return;
    const cfo_abs: u32 = @abs(curr_cfo);
    if (!cfo.is_adjust) {
        if (cfo_abs > CFO_TRK_ENABLE_TH) cfo.is_adjust = true;
    } else {
        if (cfo_abs <= CFO_TRK_STOP_TH) cfo.is_adjust = false;
    }
    if (!cfo.is_adjust) return;
    const sign: i32 = if (curr_cfo > 0) 1 else -1;
    var crystal_cap: i32 = cfo.crystal_cap;
    if (cfo_abs > CFO_TRK_STOP_TH_4) {
        crystal_cap += 3 * sign;
    } else if (cfo_abs > CFO_TRK_STOP_TH_3) {
        crystal_cap += 3 * sign;
    } else if (cfo_abs > CFO_TRK_STOP_TH_2) {
        crystal_cap += 1 * sign;
    } else if (cfo_abs > CFO_TRK_STOP_TH_1) {
        crystal_cap += 1 * sign;
    } else return;
    crystal_cap = std.math.clamp(crystal_cap, 0, 127);
    setCrystalCap(io, cfo, @intCast(crystal_cap), false);
}

/// `rtw89_phy_average_cfo_calc`: one station, its offsets' mean.
fn averageCfoCalc(cfo: *Cfo) i32 {
    var khz_all: i32 = 0;
    var cnt_all: i32 = 0;
    var all_avg: i32 = 0;
    for (0..CFO_TRACK_MAX_USER) |i| {
        if (cfo.cfo_cnt[i] == 0) continue;
        khz_all +%= cfo.cfo_tail[i];
        cnt_all += cfo.cfo_cnt[i];
        all_avg = phyDiv(khz_all, cnt_all);
        cfo.pre_cfo_avg[i] = cfo.cfo_avg[i];
        cfo.dcfo_avg = phyDiv(khz_all << DCFO_COMP_SFT, cnt_all);
    }
    return all_avg;
}

/// `rtw89_phy_cfo_statistics_reset`.
fn cfoStatisticsReset(cfo: *Cfo) void {
    cfo.cfo_tail = @splat(0);
    cfo.cfo_cnt = @splat(0);
    cfo.packet_count = 0;
    cfo.packet_count_pre = 0;
    cfo.cfo_avg_pre = 0;
}

/// `rtw89_phy_cfo_dm`. With one station only (`total_sta_assoc` is 0 or
/// 1 for the one link); `rtw89_phy_multi_sta_cfo_calc` is for more.
fn cfoDm(io: anytype, st: *const phy.State, cfo: *Cfo, assoc: bool) void {
    cfo.dcfo_avg = 0;
    if (!assoc or isMlo11(st)) {
        cfoReset(io, cfo);
        return;
    }
    if (cfo.packet_count == 0) return;
    if (cfo.packet_count == cfo.packet_count_pre) return;
    const new_cfo = averageCfoCalc(cfo);
    if (cfo.divergence_lock_en) {
        cfo.lock_cnt +%= 1;
        if (cfo.lock_cnt > CFO_PERIOD_CNT) {
            cfo.divergence_lock_en = false;
            cfo.lock_cnt = 0;
        } else {
            cfoReset(io, cfo);
        }
        return;
    }
    if (cfo.crystal_cap >= cfo.x_cap_ub or cfo.crystal_cap <= cfo.x_cap_lb) {
        cfo.divergence_lock_en = true;
        cfoReset(io, cfo);
        return;
    }
    const pre_x_cap = cfo.crystal_cap;
    cfoCrystalCapAdjust(io, cfo, new_cfo);
    cfo.cfo_avg_pre = new_cfo;
    cfo.dcfo_avg_pre = cfo.dcfo_avg;
    if (cfo.crystal_cap != pre_x_cap) {
        if (cfo.dcfo_avg > 0) {
            cfo.dcfo_avg -= CFO_SW_COMP_FINE_TUNE << DCFO_COMP_SFT;
        } else {
            cfo.dcfo_avg += CFO_SW_COMP_FINE_TUNE << DCFO_COMP_SFT;
        }
    }
    // `rtw89_dcfo_comp`: no register on this chip.
    cfoStatisticsReset(cfo);
}

/// `rtw89_phy_cfo_track`. `tx_throughput_mbps` is the last period's
/// (`stats.tx_throughput`). A legacy station is never sent trigger
/// frames (`stats.rx_tf_periodic` stays 0), so the hold state is never
/// reached. With much traffic the offset is followed every
/// `CFO_COMP_PERIOD` ms by `cfoTrackWork` and not here.
pub fn cfoTrack(io: anytype, st: *const phy.State, dm: *State, tx_throughput_mbps: u32) void {
    const cfo = &dm.cfo;
    const rx_tf_periodic: u32 = 0;
    const is_ul_ofdma = rx_tf_periodic > CFO_TF_CNT_TH;
    const ofdma_acc_en = cfo.ul_ofdma_acc_en and is_ul_ofdma;
    switch (cfo.phy_cfo_status) {
        DCFO_STATE_NORMAL => if (tx_throughput_mbps >= CFO_TP_UPPER) {
            cfo.phy_cfo_status = DCFO_STATE_ENHANCE;
            cfo.cfo_trig_by_timer_en = true;
            cfo.cfo_timer_ms = CFO_COMP_PERIOD;
        },
        DCFO_STATE_ENHANCE => {
            if (tx_throughput_mbps <= CFO_TP_LOWER) {
                cfo.phy_cfo_status = DCFO_STATE_NORMAL;
            } else if (ofdma_acc_en and cfo.phy_cfo_trk_cnt >= CFO_PERIOD_CNT) {
                cfo.phy_cfo_status = DCFO_STATE_HOLD;
            } else {
                cfo.phy_cfo_trk_cnt +%= 1;
            }
            if (cfo.phy_cfo_status == DCFO_STATE_NORMAL) {
                cfo.phy_cfo_trk_cnt = 0;
                cfo.cfo_trig_by_timer_en = false;
            }
        },
        DCFO_STATE_HOLD => {
            if (tx_throughput_mbps <= CFO_TP_LOWER) {
                cfo.phy_cfo_status = DCFO_STATE_NORMAL;
                cfo.phy_cfo_trk_cnt = 0;
                cfo.cfo_trig_by_timer_en = false;
            } else {
                cfo.phy_cfo_trk_cnt +%= 1;
            }
        },
        else => {
            cfo.phy_cfo_status = DCFO_STATE_NORMAL;
            cfo.phy_cfo_trk_cnt = 0;
        },
    }
    if (cfo.cfo_trig_by_timer_en) return;
    cfoDm(io, st, cfo, dm.assoc);
}

/// `rtw89_phy_cfo_track_work`: while the track has handed the offset to
/// the timer, its step. Null from `cfoTimerMs`: nothing to run.
pub fn cfoTrackWork(io: anytype, st: *const phy.State, dm: *State) void {
    if (!dm.cfo.cfo_trig_by_timer_en) return;
    cfoDm(io, st, &dm.cfo, dm.assoc);
}

/// How long until `cfoTrackWork` is to run again; null while the track
/// does it.
pub fn cfoTimerMs(dm: *const State) ?u16 {
    return if (dm.cfo.cfo_trig_by_timer_en) dm.cfo.cfo_timer_ms else null;
}

/// `rtw89_phy_cfo_parse`: a PPDU's offset to the station `mac_id` added
/// to its sum.
pub fn cfoParse(dm: *State, cfo_val: i16, mac_id: u8) void {
    const cfo = &dm.cfo;
    if (mac_id >= CFO_TRACK_MAX_USER) {
        cfo.out_of_range += 1;
        return;
    }
    cfo.cfo_tail[mac_id] +%= cfo_val;
    cfo.cfo_cnt[mac_id] +%= 1;
    cfo.packet_count +%= 1;
}

// The energy detection threshold (EDCCA, `rtw89_phy_edcca_*`, with
// `rtw8922a_edcca_regs`).

const EDCCA_MAX = 249;
const EDCCA_TH_L2H_LB = 66;
const EDCCA_TH_REF = 3;
const EDCCA_UNIT_CONVER = 128;
const RSSI_UNIT_CONVER = 110;
/// `RTW89_DIAG_BB_EDCCA_RATIO_TH`, `RTW89_DIAG_BB_EDCCA_TX_TH`.
const DIAG_BB_EDCCA_RATIO_TH = 50;
const DIAG_BB_EDCCA_TX_TH = 10;

/// `struct rtw89_edcca_bak`.
pub const Edcca = struct {
    a: u8 = 0,
    p: u8 = 0,
    ppdu: u8 = 0,
    th_old: u8 = 0,
    /// Tracks with much sent while the air was busy by energy
    /// (`diag_bb_cnt[RTW89_DIAG_BB_EDCCA]`).
    diag: u32 = 0,
};

/// `rtw89_phy_edcca_init`, for each baseband the chip has in use: the
/// first cut's fixes, and the collision's turnaround.
pub fn edccaInit(io: anytype, st: *const phy.State, dm: *State) void {
    for (0..capabNum(st)) |i| {
        dm.bb[i].edcca = .{};
        if (st.cv == 0) {
            // `CHIP_CAV`.
            phy.setRegs(io, st, r.R_TXGATING, r.B_TXGATING_EN, 0);
            phy.setRegs(io, st, r.R_CTLTOP, r.B_CTLTOP_VAL, 2);
            phy.setRegs(io, st, r.R_CTLTOP, r.B_CTLTOP_ON, 1);
            phy.setRegs(io, st, r.R_SPOOF_CG, r.B_SPOOF_CG_EN, 0);
            phy.setRegs(io, st, r.R_DFS_FFT_CG, r.B_DFS_CG_EN, 0);
            phy.setRegs(io, st, r.R_DFS_FFT_CG, r.B_DFS_FFT_EN, 0);
            phy.setRegs(io, st, r.R_SEGSND, r.B_SEGSND_EN, 0);
            phy.setRegs(io, st, r.R_SEGSND, r.B_SEGSND_EN, 1);
            phy.setRegs(io, st, r.R_DFS_FFT_CG, r.B_DFS_FFT_EN, 1);
        }
        phy.widx(io, st, r.R_TX_COLLISION_T2R_ST_BE, r.B_TX_COLLISION_T2R_ST_BE_M, 0x29, @intCast(i));
    }
}

/// `rtw89_phy_config_edcca`: for a scan the thresholds kept and raised to
/// their highest, after it put back.
pub fn configEdcca(io: anytype, st: *const phy.State, dm: *State, phy_idx: u8, scan: bool) void {
    const bak = &dm.bb[phy_idx].edcca;
    if (scan) {
        bak.a = @truncate(phy.ridx(io, st, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK0, phy_idx));
        bak.p = @truncate(phy.ridx(io, st, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK1, phy_idx));
        bak.ppdu = @truncate(phy.ridx(io, st, r.R_SEG0R_PPDU_LVL_BE, r.B_EDCCA_LVL_MSK1, phy_idx));
        phy.widx(io, st, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK0, EDCCA_MAX, phy_idx);
        phy.widx(io, st, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK1, EDCCA_MAX, phy_idx);
        phy.widx(io, st, r.R_SEG0R_PPDU_LVL_BE, r.B_EDCCA_LVL_MSK1, EDCCA_MAX, phy_idx);
    } else {
        phy.widx(io, st, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK0, bak.a, phy_idx);
        phy.widx(io, st, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK1, bak.p, phy_idx);
        phy.widx(io, st, r.R_SEG0R_PPDU_LVL_BE, r.B_EDCCA_LVL_MSK1, bak.ppdu, phy_idx);
    }
}

/// `rtw89_phy_edcca_get_thre_by_rssi`: the highest unlinked, else the
/// weakest station's signal less 3 dB in the detector's units, not below
/// its floor.
fn edccaThreByRssi(rssi_min_raw: u8, linked: bool) u8 {
    if (!linked) return EDCCA_MAX;
    const rssi_min: i32 = rssi_min_raw >> 1;
    const th: u8 = @truncate(@as(u32, @bitCast(rssi_min - RSSI_UNIT_CONVER + EDCCA_UNIT_CONVER - EDCCA_TH_REF)));
    return @max(th, EDCCA_TH_L2H_LB);
}

/// `rtw89_phy_edcca_thre_calc`.
fn edccaThreCalc(io: anytype, st: *const phy.State, bb: *Bb, linked: bool, phy_idx: u8) void {
    const th = edccaThreByRssi(bb.rssi_min, linked);
    if (th == bb.edcca.th_old) return;
    bb.edcca.th_old = th;
    phy.widx(io, st, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK0, th, phy_idx);
    phy.widx(io, st, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK1, th, phy_idx);
    phy.widx(io, st, r.R_SEG0R_PPDU_LVL_BE, r.B_EDCCA_LVL_MSK1, th, phy_idx);
}

/// `rtw89_phy_edcca_track`, for each baseband in use: the threshold,
/// and the diagnosis. (`rtw89_phy_edcca_log` only runs for its debug
/// log.)
pub fn edccaTrack(io: anytype, st: *const phy.State, dm: *State, linked: bool, tx_throughput_mbps: u32) void {
    const active = activeBitmap(st);
    for (0..PHY_NUM) |i| {
        if (active & (@as(u8, 1) << @intCast(i)) == 0) continue;
        const bb = &dm.bb[i];
        edccaThreCalc(io, st, bb, linked, @intCast(i));
        // `rtw89_phy_edcca_diag`.
        if (tx_throughput_mbps > DIAG_BB_EDCCA_TX_TH and bb.env.edcca_clm_ratio > DIAG_BB_EDCCA_RATIO_TH) bb.edcca.diag += 1;
    }
}

// The transmit path's choice by signal (`rtw89_phy_tx_path_div_*`), for
// a card whose firmware says it sends one stream from two antennas
// (`hal->tx_path_diversity`, from the PHY capability the MAC side reads).

/// `RTW89_TX_DIV_RSSI_RAW_TH`.
const TX_DIV_RSSI_RAW_TH = 2 << 1;

/// The path the station's signal says to send on (RF_A or RF_B), or null
/// to keep it (`__rtw89_phy_tx_path_div_sta_iter`): not on, no station,
/// the paths within the threshold, or the path already chosen.
pub fn txPathDivPick(dm: *const State, rssi_path: ?[2]u8) ?u8 {
    if (!dm.tx_path_diversity) return null;
    const rssi = rssi_path orelse return null;
    const candidate: u8 = if (@as(u32, rssi[0]) > @as(u32, rssi[1]) + TX_DIV_RSSI_RAW_TH)
        phy.RF_A
    else if (@as(u32, rssi[1]) > @as(u32, rssi[0]) + TX_DIV_RSSI_RAW_TH)
        phy.RF_B
    else
        return null;
    if (dm.antenna_tx == candidate) return null;
    return candidate;
}

/// The chosen path's RF modes, written after `antenna_tx` is set to it
/// and the station's CMAC table has it (`rtw89_fw_h2c_txpath_cmac_tbl`).
pub fn txPathDivRfMode(io: anytype, ant: u8) void {
    if (ant == phy.RF_A) {
        phy.wmask(io, r.R_P0_RFMODE, r.B_P0_RFMODE_MUX, 0x12);
        phy.wmask(io, r.R_P1_RFMODE, r.B_P1_RFMODE_MUX, 0x11);
    } else if (ant == phy.RF_B) {
        phy.wmask(io, r.R_P0_RFMODE, r.B_P0_RFMODE_MUX, 0x11);
        phy.wmask(io, r.R_P1_RFMODE, r.B_P1_RFMODE_MUX, 0x12);
    }
}

// The calibrations' track (`rtw89_core_rfk_track`): the chip's own
// (`rtw8922a_rfk_track`) is empty; the power detector's codes recorded.

/// `RTW89_RFK_RECORD_HISTORY_NR`, `RTW89_RFK_RECORD_PATH_NR`.
pub const RFK_RECORD_HISTORY_NR = 10;
pub const RFK_RECORD_PATH_NR = 2;

/// `rtw89_core_rfk_tssi_record`.
pub fn rfkTrack(io: anytype, dm: *State) void {
    const i = dm.record_tssi_idx;
    dm.record_tssi_idx = (dm.record_tssi_idx + 1) % RFK_RECORD_HISTORY_NR;
    for (0..RFK_RECORD_PATH_NR) |path| {
        const addr = r.R_RFK_TSSI_CODE_8922A + 0x100 * @as(u32, @intCast(path));
        dm.tssi_code[i][path] = io.get32(addr, r.B_RFK_TSSI_CODE_8922A);
    }
}

/// One baseband's mechanisms (`struct rtw89_bb_ctx`'s part).
pub const Bb = struct {
    env: Env = .{},
    dig: Dig = .{},
    edcca: Edcca = .{},
    /// The weakest station's signal on it, in half dB (`ch_info.rssi_min`).
    rssi_min: u8 = 0xff,
};

pub const State = struct {
    bb: [PHY_NUM]Bb = .{ .{}, .{} },
    stat: Stat = .{},
    cfo: Cfo = .{},
    /// A station is associated (Linux's `total_sta_assoc > 0`).
    assoc: bool = false,
    /// The firmware said one stream from two antennas (`hal->tx_path_diversity`)
    /// and the path that is chosen (`hal->antenna_tx`, 0: none).
    tx_path_diversity: bool = false,
    antenna_tx: u8 = 0,
    tssi_code: [RFK_RECORD_HISTORY_NR][RFK_RECORD_PATH_NR]u32 = @splat(@splat(0)),
    record_tssi_idx: u8 = 0,
    /// Tracks run.
    tracks: u32 = 0,
};
