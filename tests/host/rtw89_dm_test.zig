//! The RTL8922AE's mechanisms that follow the air (`rtw89_dm.zig`), its
//! own trims (`rtw89_trim.zig`), the sharing of its paths and the
//! calibrations' messages, against the card's model.
//!
//! Every value checked is worked out by hand from Linux's `rtw89`
//! (`phy.c`'s `rtw89_phy_*`, `rtw8922a.c`, `reg.h`'s masks); each case
//! says how.

const std = @import("std");
const rtw = @import("rtw89");
const base = @import("rtw89_test.zig");
const radio = rtw.radio;
const phy = radio.phy;
const ch = radio.ch;
const dm = radio.dm;
const trim = radio.trim;
const rfk = radio.rfk;
const r = radio.regs_phy;

const gpa = std.testing.allocator;

const Sink = struct {
    pub fn frame(_: *Sink, _: []const u8, _: u32, _: i8) void {}
    pub fn scanDone(_: *Sink, _: bool) void {}
    pub fn signal(_: *Sink, _: u8, _: i8) void {}
};

/// A baseband register of PHY `idx`.
fn bbx(fx: *base.Fixture, addr: u32, mask: u32, idx: u8) u32 {
    return phy.ridx(&fx.driver.io, &fx.driver.radio.phy, addr, mask, idx);
}
fn bb(fx: *base.Fixture, addr: u32, mask: u32) u32 {
    return bbx(fx, addr, mask, 0);
}

fn clean(fx: *base.Fixture) !void {
    try std.testing.expectEqual(@as(u32, 0), fx.driver.io.refused);
    try std.testing.expectEqual(@as(u32, 0), fx.model.efuse_programs);
}

/// The counts of one period the tests' noisy air gives, for a period of
/// 59375 units of 32 us (1.9 s, `rtw89_phy_ccx_ms_to_period_unit`).
const noisy: @import("rtw89_radio_model.zig").Env = .{
    .tx = 29688,
    .edcca_excl_cca = 5938,
    .cck_cca_excl_fa = 100,
    .ofdm_cca_excl_fa = 200,
    .cck_fa = 5938,
    .ofdm_fa = 11875,
    .his = .{ 10, 20, 0, 200 },
    .avg = .{ 1, 2, 3, 4 },
    .cca = .{ 40, 80, 0, 0 },
    .total = 1000,
    .edcca = 47500,
};

test "rtw89 dm: the environment monitor is set up on both basebands as Linux sets it" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    for ([_]u8{ 0, 1 }) |i| {
        // `rtw89_phy_ccx_top_setting_init`: on, triggered by the driver,
        // a measurement started, the 20 MHz primary's energy detection.
        try std.testing.expectEqual(@as(u32, 1), bbx(fx, r.R_CCX, r.B_CCX_EN_MSK, i));
        try std.testing.expectEqual(@as(u32, 1), bbx(fx, r.R_CCX, r.B_CCX_TRIG_OPT_MSK, i));
        try std.testing.expectEqual(@as(u32, 1), bbx(fx, r.R_CCX, r.B_MEASUREMENT_TRIG_MSK, i));
        try std.testing.expectEqual(@as(u32, 0), bbx(fx, r.R_CCX, r.B_CCX_EDCCA_OPT_MSK_V1, i));
        // `rtw89_phy_ifs_clm_th_update_check` for INIT in 32 us units
        // (`us >> (2 + 3)`): upper 64, 256, 1024, 4096 us = 2, 8, 32, 128;
        // each lower one above the last upper.
        const lo = [4]u32{ 0, 3, 9, 33 };
        const hi = [4]u32{ 2, 8, 32, 128 };
        for ([_]u32{ r.R_IFS_T1, r.R_IFS_T2, r.R_IFS_T3, r.R_IFS_T4 }, 0..) |a, k| {
            try std.testing.expectEqual(lo[k], bbx(fx, a, r.B_IFS_T_TH_LOW_MSK, i));
            try std.testing.expectEqual(hi[k], bbx(fx, a, r.B_IFS_T_TH_HIGH_MSK, i));
            try std.testing.expectEqual(@as(u32, 1), bbx(fx, a, r.B_IFS_T_EN_MSK, i));
        }
        try std.testing.expectEqual(@as(u32, 1), bbx(fx, r.R_IFS_COUNTER, r.B_IFS_COLLECT_EN, i));
        // No period yet: the track sets it.
        try std.testing.expectEqual(@as(u32, 0), bbx(fx, r.R_IFS_COUNTER, r.B_IFS_CLM_PERIOD_MSK, i));
        // `rtw89_phy_edcca_init`: the collision's turnaround on each.
        try std.testing.expectEqual(@as(u32, 0x29), bbx(fx, r.R_TX_COLLISION_T2R_ST_BE, r.B_TX_COLLISION_T2R_ST_BE_M, i));
        // `rtw89_dcfo_comp_init` on both (`rtw89_phy_set_phy_regs`).
        try std.testing.expectEqual(@as(u32, 1), bbx(fx, r.R_DCFO_OPT_BE, r.B_DCFO_OPT_EN_BE, i));
        try std.testing.expectEqual(@as(u32, 8), bbx(fx, r.R_DCFO_WEIGHT_BE, r.B_DCFO_WEIGHT_MSK_BE, i));
        // `rtw89_phy_dig_reset`: the floors as unlinked, off. The CCK
        // one: min(22, 0) - 16 = -16, less 110 = -126 = 0x82.
        try std.testing.expectEqual(@as(u32, 0), bbx(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_LOWER_BOUND_MSK, i));
        try std.testing.expectEqual(@as(u32, 0), bbx(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_SPATIAL_REUSE_EN_MSK_V1, i));
        try std.testing.expectEqual(@as(u32, 0), bbx(fx, r.R_BMODE_PDTH_EN_V2, r.B_BMODE_PDTH_LIMIT_EN_MSK_V1, i));
        try std.testing.expectEqual(@as(u32, 0x82), bbx(fx, r.R_BMODE_PDTH_V2, r.B_BMODE_PDTH_LOWER_BOUND_MSK_V1, i));
    }
    // PHY 1's copies are 0x1000 above (page 0x0C).
    try std.testing.expectEqual(@as(u32, 128), bb(fx, r.R_IFS_T4 + 0x1000, r.B_IFS_T_TH_HIGH_MSK));
    // `rtw89_phy_cfo_init`: the crystal set to the efuse's trim (0x2A),
    // both of its halves (`rtw89_phy_cfo_set_crystal_cap`).
    try std.testing.expectEqual(@as(u8, 0x2A), fx.model.xtal[r.XTAL_SI_XTAL_SC_XI]);
    try std.testing.expectEqual(@as(u8, 0x2A), fx.model.xtal[r.XTAL_SI_XTAL_SC_XO]);
    const cfo = &fx.driver.radio.dm.cfo;
    try std.testing.expectEqual(@as(u8, 0x2A), cfo.crystal_cap);
    try std.testing.expectEqual(@as(u8, 0x2A + 64), cfo.x_cap_ub);
    try std.testing.expectEqual(@as(u8, 1), cfo.x_cap_lb);
    try std.testing.expectEqual(@as(?u16, null), radio.cfoTimerMs(&fx.driver.radio));
    // The thermal mean: Linux's 80 without its debug log (`ewma_thermal`).
    try std.testing.expectEqual(@as(u32, 80), fx.driver.radio.dm.stat.thermalAvg(0));
    try clean(fx);
}

test "rtw89 dm: the environment monitor's counts read and worked out as Linux does" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    var sink: Sink = .{};
    fx.model.radio.env[0] = noisy;
    fx.model.radio.env[1] = noisy;
    const triggers0 = fx.model.radio.env_triggers;
    // The first track: the measurement started at init (before the
    // counts were set) never ended; nothing read
    // (`rtw89_phy_ifs_clm_get_result` fails), the period set, the next
    // started. Both basebands are in use with the paths shared 1+1.
    radio.track(&fx.driver, &sink, .{});
    const env0 = &fx.driver.radio.dm.bb[0].env;
    try std.testing.expectEqual(dm.ENV_MON_CCX_FAIL, env0.ccx_watchdog_result);
    for ([_]u8{ 0, 1 }) |i| {
        try std.testing.expectEqual(@as(u32, 59375), bbx(fx, r.R_IFS_COUNTER, r.B_IFS_CLM_PERIOD_MSK, i));
        try std.testing.expectEqual(@as(u32, 3), bbx(fx, r.R_IFS_COUNTER, r.B_IFS_CLM_COUNTER_UNIT_MSK, i));
        try std.testing.expectEqual(triggers0[i] + 1, fx.model.radio.env_triggers[i]);
    }
    try std.testing.expect(env0.ccx_ongoing);
    try std.testing.expectEqual(@as(u8, 1), env0.ccx_rac_lv);

    radio.track(&fx.driver, &sink, .{});
    try std.testing.expectEqual(dm.ENV_MON_IFS_CLM | dm.ENV_MON_EDCCA_CLM, env0.ccx_watchdog_result);
    // `rtw89_phy_ccx_get_report`: (count * score + 59375 / 2) / 59375.
    // 29688 sent: (2968800 + 29687) / 59375 = 50.
    try std.testing.expectEqual(@as(u8, 50), env0.ifs_clm_tx_ratio);
    try std.testing.expectEqual(@as(u8, 10), env0.ifs_clm_edcca_excl_cca_ratio);
    try std.testing.expectEqual(@as(u8, 10), env0.ifs_clm_cck_fa_ratio);
    try std.testing.expectEqual(@as(u8, 20), env0.ifs_clm_ofdm_fa_ratio);
    try std.testing.expectEqual(@as(u8, 0), env0.ifs_clm_cck_cca_excl_fa_ratio);
    // In thousandths: (5938000 + 29687) / 59375 = 100, and 200.
    try std.testing.expectEqual(@as(u16, 100), env0.ifs_clm_cck_fa_permil);
    try std.testing.expectEqual(@as(u16, 200), env0.ifs_clm_ofdm_fa_permil);
    // `rtw89_phy_ifs_clm_get_utility`: the mean idle time `idx << 5` us,
    // or 0xffffffff above 127 in the region; the CCA's mean per idle
    // period, (1280 + 5) / 10 = 128 and (2560 + 10) / 20 = 128.
    try std.testing.expectEqualSlices(u32, &.{ 32, 64, 96, 0xffffffff }, &env0.ifs_clm_ifs_avg);
    try std.testing.expectEqualSlices(u32, &.{ 128, 128, 0, 0 }, &env0.ifs_clm_cca_avg);
    try std.testing.expectEqual(@as(u16, 1000), env0.ifs_clm_total_ifs);
    // `rtw89_phy_edcca_clm_get_result`: (4750000 + 29687) / 59375 = 80.
    try std.testing.expectEqual(@as(u8, 80), env0.edcca_clm_ratio);
    try std.testing.expectEqual(@as(u8, 80), fx.driver.radio.dm.bb[1].env.edcca_clm_ratio);

    // The energy detection's count not ready: only the IFS-CLM's taken,
    // the ratio as it was.
    // (The model's next period, read the track after.)
    fx.model.radio.env[0].?.edcca_rdy = false;
    radio.track(&fx.driver, &sink, .{});
    radio.track(&fx.driver, &sink, .{});
    try std.testing.expectEqual(dm.ENV_MON_IFS_CLM, env0.ccx_watchdog_result);
    try std.testing.expectEqual(@as(u8, 80), env0.edcca_clm_ratio);
    // A baseband whose measurement never ends: a failed read each time.
    fx.model.radio.env[0] = null;
    radio.track(&fx.driver, &sink, .{});
    radio.track(&fx.driver, &sink, .{});
    try std.testing.expectEqual(dm.ENV_MON_CCX_FAIL, env0.ccx_watchdog_result);
    try clean(fx);
}

test "rtw89 dm: the paths go to band 0 when the link takes its channel, and back" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    var sink: Sink = .{};
    const st = &fx.driver.radio.phy;
    // Before any channel: only the choice changes, nothing is written.
    const before = fx.model.writes.items.len;
    radio.setMloMode(&fx.driver, radio.linkMode(true), &sink);
    try std.testing.expectEqual(phy.Mode.m2_plus_0_1rf, st.cfg.mlo_dbcc_mode);
    try std.testing.expectEqual(before, fx.model.writes.items.len);
    try std.testing.expectEqual(@as(u8, 1), dm.activeBitmap(st));
    radio.setMloMode(&fx.driver, radio.linkMode(false), &sink);
    try std.testing.expectEqual(phy.Mode.m1_plus_1_1rf, st.cfg.mlo_dbcc_mode);
    try std.testing.expectEqual(@as(u8, 3), dm.activeBitmap(st));

    // On a channel: set again with the new sharing. `rtw8922a_ctrl_mlo`
    // for 2+0: the DBCC off, its FA on; for 1+1 the other way.
    fx.driver.setChannel(ch.create(36, 36, .g5, .w20), &sink);
    try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_DBCC, r.B_DBCC_EN));
    try std.testing.expectEqual(@as(u32, 0), bb(fx, r.R_DBCC_FA, r.B_DBCC_FA));
    radio.setMloMode(&fx.driver, radio.linkMode(true), &sink);
    try std.testing.expectEqual(@as(u32, 0), bb(fx, r.R_DBCC, r.B_DBCC_EN));
    try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_DBCC_FA, r.B_DBCC_FA));
    try std.testing.expectEqual(@as(u8, 36), st.chan[0].?.channel);
    // Now only PHY 0's monitor runs.
    const t = fx.model.radio.env_triggers;
    radio.track(&fx.driver, &sink, .{});
    try std.testing.expectEqual(t[0] + 1, fx.model.radio.env_triggers[0]);
    try std.testing.expectEqual(t[1], fx.model.radio.env_triggers[1]);
    radio.setMloMode(&fx.driver, radio.linkMode(false), &sink);
    try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_DBCC, r.B_DBCC_EN));
    try std.testing.expectEqual(@as(u32, 0), bb(fx, r.R_DBCC_FA, r.B_DBCC_FA));
    try clean(fx);
}

test "rtw89 dm: the detection floor and the energy detection follow the signal and the false alarms" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    var sink: Sink = .{};
    fx.driver.setChannel(ch.create(6, 6, .g2, .w20), &sink);
    radio.setMloMode(&fx.driver, radio.linkMode(true), &sink);
    fx.model.radio.env[0] = noisy;
    const d = &fx.driver.radio.dm;
    const dig = &d.bb[0].dig;

    // Joining: held (`rtw89_phy_dig_suspend`), floor 0, reuse off.
    radio.stationAdded(&fx.driver);
    try std.testing.expect(dig.pause_dig);
    try std.testing.expectEqual(@as(u32, 0), bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_LOWER_BOUND_MSK));
    // Associated: let go with floor 0 and reuse still off, as Linux's
    // resume runs before the station counts.
    radio.linkChanged(&fx.driver, true);
    try std.testing.expect(!dig.pause_dig and d.assoc);
    try std.testing.expectEqual(@as(u32, 0), bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_SPATIAL_REUSE_EN_MSK_V1));

    // A track at -50 dBm (120 half dB above -110), the air's counts not in
    // yet: first connected, 2.4 GHz's linked thresholds. igi_rssi 60;
    // the bounds 50 + 25 = 75 and 50; the floor (60 - 16 - 8) / 2 = 18
    // with reuse; the CCK one 60 - 16 - 110 = -66 = 0xBE.
    radio.track(&fx.driver, &sink, .{ .assoc = true, .rssi_avg_raw = 120 });
    try std.testing.expectEqual(@as(u8, 120), d.bb[0].rssi_min);
    try std.testing.expectEqual(@as(u8, 60), dig.igi_rssi);
    try std.testing.expectEqual(@as(u8, 60), dig.igi_fa_rssi);
    try std.testing.expectEqualSlices(u16, &.{ 22, 44, 66, 88 }, &dig.fa_th);
    try std.testing.expectEqual(dm.NOISY_LEVEL0, dig.noisy_lv);
    try std.testing.expectEqual(@as(u8, 75), dig.dyn_igi_max);
    try std.testing.expectEqual(@as(u8, 50), dig.dyn_igi_min);
    try std.testing.expectEqual(@as(u32, 18), bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_LOWER_BOUND_MSK));
    try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_SPATIAL_REUSE_EN_MSK_V1));
    try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_BMODE_PDTH_EN_V2, r.B_BMODE_PDTH_LIMIT_EN_MSK_V1));
    try std.testing.expectEqual(@as(u32, 0xBE), bb(fx, r.R_BMODE_PDTH_V2, r.B_BMODE_PDTH_LOWER_BOUND_MSK_V1));
    // `rtw89_phy_edcca_get_thre_by_rssi`: 60 - 110 + 128 - 3 = 75.
    try std.testing.expectEqual(@as(u32, 75), bb(fx, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK0));
    try std.testing.expectEqual(@as(u32, 75), bb(fx, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK1));
    try std.testing.expectEqual(@as(u32, 75), bb(fx, r.R_SEG0R_PPDU_LVL_BE, r.B_EDCCA_LVL_MSK1));

    // The noisy air read (300 false alarms in a thousand, above 88): the
    // highest level, the offset 0 + 3 * 2 = 6, 60 + 6 = 66, but the floor
    // stays at the signal's 60.
    radio.track(&fx.driver, &sink, .{ .assoc = true, .rssi_avg_raw = 120 });
    try std.testing.expectEqual(dm.NOISY_LEVEL_MAX, dig.noisy_lv);
    try std.testing.expectEqual(@as(u8, 6), dig.fa_rssi_ofst);
    try std.testing.expectEqual(@as(u8, 66), dig.igi_fa_rssi);
    try std.testing.expectEqual(@as(u32, 18), bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_LOWER_BOUND_MSK));

    // Stronger, -30 dBm (160): igi_rssi 80, the bounds 70..90, the offset
    // 12, 66 + 12 = 78: the floor (78 - 24) / 2 = 27, the CCK one
    // 78 - 16 - 110 = -48 = 0xD0; the energy detection 80 + 15 = 95.
    radio.track(&fx.driver, &sink, .{ .assoc = true, .rssi_avg_raw = 160 });
    try std.testing.expectEqual(@as(u8, 12), dig.fa_rssi_ofst);
    try std.testing.expectEqual(@as(u8, 78), dig.igi_fa_rssi);
    try std.testing.expectEqual(@as(u8, 90), dig.dyn_igi_max);
    try std.testing.expectEqual(@as(u8, 70), dig.dyn_igi_min);
    try std.testing.expectEqual(@as(u32, 27), bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_LOWER_BOUND_MSK));
    try std.testing.expectEqual(@as(u32, 0xD0), bb(fx, r.R_BMODE_PDTH_V2, r.B_BMODE_PDTH_LOWER_BOUND_MSK_V1));
    try std.testing.expectEqual(@as(u32, 95), bb(fx, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK0));
    // Much sent while the air was busy by energy (80 > 50): diagnosed.
    // The offset 18, 78 + 18 above 90: the floor at min(90, 80) = 80,
    // (80 - 24) / 2 = 28.
    radio.track(&fx.driver, &sink, .{ .assoc = true, .rssi_avg_raw = 160, .tx_throughput_mbps = 20 });
    try std.testing.expectEqual(@as(u32, 1), d.bb[0].edcca.diag);

    // A scan: the energy detection kept and raised to 249, the gain
    // control held; after it put back, the next track passed over, then
    // let go with its last floor.
    const floor = bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_LOWER_BOUND_MSK);
    radio.scanStarted(&fx.driver);
    try std.testing.expectEqual(@as(u32, 249), bb(fx, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK0));
    try std.testing.expectEqual(@as(u32, 249), bb(fx, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK1));
    try std.testing.expectEqual(@as(u32, 249), bb(fx, r.R_SEG0R_PPDU_LVL_BE, r.B_EDCCA_LVL_MSK1));
    try std.testing.expectEqual(@as(u32, 0), bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_LOWER_BOUND_MSK));
    try std.testing.expectEqual(@as(u32, 0), bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_SPATIAL_REUSE_EN_MSK_V1));
    radio.scanEnded(&fx.driver);
    try std.testing.expectEqual(@as(u32, 95), bb(fx, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK0));
    try std.testing.expectEqual(@as(u32, 95), bb(fx, r.R_SEG0R_PPDU_LVL_BE, r.B_EDCCA_LVL_MSK1));
    try std.testing.expectEqual(floor, bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_LOWER_BOUND_MSK));
    try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_SPATIAL_REUSE_EN_MSK_V1));
    try std.testing.expect(dig.bypass_dig);
    const fa_before = dig.igi_fa_rssi;
    radio.track(&fx.driver, &sink, .{ .assoc = true, .rssi_avg_raw = 200 });
    try std.testing.expect(!dig.bypass_dig);
    try std.testing.expectEqual(fa_before, dig.igi_fa_rssi);
    try std.testing.expectEqual(floor, bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_LOWER_BOUND_MSK));

    // A signal at the floor of what is heard (0: no frame yet), then
    // weak: the energy detection's lowest, 66.
    radio.track(&fx.driver, &sink, .{ .assoc = true, .rssi_avg_raw = 0 });
    try std.testing.expectEqual(@as(u32, 66), bb(fx, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK0));
    radio.track(&fx.driver, &sink, .{ .assoc = true, .rssi_avg_raw = 20 });
    try std.testing.expectEqual(@as(u32, 66), bb(fx, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK0));

    // (The two weak tracks took the offset to 24, then 25, its top.)
    // Left, no station: first disconnected, the unlinked thresholds
    // (300 is level 1 of 196, 352, ...: the offset kept at 25), igi_rssi
    // 22, the bounds 37 and 12, 22 + 25 = 47 held to 37; the floor
    // clamp(min(37, 22), 24, 86) = 24 gives 0, the CCK one
    // 22 - 16 - 110 = -104 = 0x98; the energy detection 249.
    radio.linkChanged(&fx.driver, false);
    try std.testing.expect(!d.assoc);
    const writes = fx.model.writes.items.len;
    radio.track(&fx.driver, &sink, .{});
    try std.testing.expect(fx.model.writes.items.len > writes);
    try std.testing.expectEqual(@as(u8, 0xff), d.bb[0].rssi_min);
    try std.testing.expectEqual(@as(u8, 22), dig.igi_rssi);
    try std.testing.expectEqualSlices(u16, &.{ 196, 352, 440, 528 }, &dig.fa_th);
    try std.testing.expectEqual(dm.NOISY_LEVEL1, dig.noisy_lv);
    try std.testing.expectEqual(@as(u8, 25), dig.fa_rssi_ofst);
    try std.testing.expectEqual(@as(u8, 37), dig.igi_fa_rssi);
    try std.testing.expectEqual(@as(u32, 0), bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_LOWER_BOUND_MSK));
    try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_SPATIAL_REUSE_EN_MSK_V1));
    try std.testing.expectEqual(@as(u32, 0x98), bb(fx, r.R_BMODE_PDTH_V2, r.B_BMODE_PDTH_LOWER_BOUND_MSK_V1));
    try std.testing.expectEqual(@as(u32, 249), bb(fx, r.R_SEG0R_EDCCA_LVL_BE, r.B_EDCCA_LVL_MSK0));
    try clean(fx);
}

test "rtw89 dm: on 5 GHz the thresholds are the band's, at 80 MHz the floor's region wider" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    var sink: Sink = .{};
    fx.driver.setChannel(ch.create(42, 36, .g5, .w80), &sink);
    radio.setMloMode(&fx.driver, radio.linkMode(true), &sink);
    radio.linkChanged(&fx.driver, true);
    // -40 dBm (140): igi_rssi 70, the region 16 + 6 = 22: the floor
    // (70 - 22 - 8) / 2 = 20, the CCK one 70 - 22 - 110 = -62 = 0xC2.
    radio.track(&fx.driver, &sink, .{ .assoc = true, .rssi_avg_raw = 140 });
    const dig = &fx.driver.radio.dm.bb[0].dig;
    try std.testing.expectEqualSlices(u16, &.{ 4, 8, 12, 16 }, &dig.fa_th);
    try std.testing.expect(dig.force_gaincode_idx_en);
    try std.testing.expectEqual(@as(u32, 20), bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_LOWER_BOUND_MSK));
    try std.testing.expectEqual(@as(u32, 0xC2), bb(fx, r.R_BMODE_PDTH_V2, r.B_BMODE_PDTH_LOWER_BOUND_MSK_V1));
    // A very strong signal (-5 dBm, 210): igi_rssi 105, the bounds cross
    // (95 above the highest, 90): 90, the floor (90 - 22 - 8) / 2 = 30.
    for (0..6) |_| radio.track(&fx.driver, &sink, .{ .assoc = true, .rssi_avg_raw = 210 });
    try std.testing.expectEqual(@as(u8, 90), dig.dyn_igi_max);
    try std.testing.expectEqual(@as(u32, (90 - 22 - 8) >> 1), bb(fx, r.R_SEG0R_PD_V2, r.B_SEG0R_PD_LOWER_BOUND_MSK));
    try clean(fx);
}

test "rtw89 dm: the crystal follows the access point's frequency offset" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    var sink: Sink = .{};
    fx.driver.setChannel(ch.create(36, 36, .g5, .w20), &sink);
    const d = &fx.driver.radio.dm;
    const cfo = &d.cfo;
    const link: radio.TrackLink = .{ .assoc = true, .rssi_avg_raw = 120 };
    radio.linkChanged(&fx.driver, true);

    // Paths shared 1+1 (`rtw89_is_mlo_1_1`): reset, nothing moved.
    for (0..4) |_| dm.cfoParse(d, 200, 0);
    radio.track(&fx.driver, &sink, link);
    try std.testing.expectEqual(@as(u8, 0x2A), cfo.crystal_cap);

    radio.setMloMode(&fx.driver, radio.linkMode(true), &sink);
    // A mean of 200 (above 120): 3 up, both halves.
    radio.track(&fx.driver, &sink, link);
    try std.testing.expect(cfo.is_adjust);
    try std.testing.expectEqual(@as(u8, 0x2D), cfo.crystal_cap);
    try std.testing.expectEqual(@as(i8, 3), cfo.x_cap_ofst);
    try std.testing.expectEqual(@as(u8, 0x2D), fx.model.xtal[r.XTAL_SI_XTAL_SC_XI]);
    try std.testing.expectEqual(@as(u8, 0x2D), fx.model.xtal[r.XTAL_SI_XTAL_SC_XO]);
    try std.testing.expectEqual(@as(u32, 0), cfo.packet_count);
    // No frames since: nothing.
    radio.track(&fx.driver, &sink, link);
    try std.testing.expectEqual(@as(u8, 0x2D), cfo.crystal_cap);
    // -50 (above 40): 1 down. 5 (within 8): the adjustment stops.
    dm.cfoParse(d, -40, 0);
    dm.cfoParse(d, -60, 0);
    radio.track(&fx.driver, &sink, link);
    try std.testing.expectEqual(@as(u8, 0x2C), cfo.crystal_cap);
    dm.cfoParse(d, 5, 0);
    radio.track(&fx.driver, &sink, link);
    try std.testing.expect(!cfo.is_adjust);
    try std.testing.expectEqual(@as(u8, 0x2C), cfo.crystal_cap);
    // 10 (above 8 to start again, but within 12): started, not moved.
    dm.cfoParse(d, 10, 0);
    radio.track(&fx.driver, &sink, link);
    try std.testing.expect(cfo.is_adjust);
    try std.testing.expectEqual(@as(u8, 0x2C), cfo.crystal_cap);

    // Much sent: the timer's 250 ms steps take over; the track does not
    // move the crystal, the timer's step does.
    radio.track(&fx.driver, &sink, .{ .assoc = true, .rssi_avg_raw = 120, .tx_throughput_mbps = 150 });
    try std.testing.expectEqual(@as(?u16, 250), radio.cfoTimerMs(&fx.driver.radio));
    try std.testing.expectEqual(dm.DCFO_STATE_ENHANCE, cfo.phy_cfo_status);
    dm.cfoParse(d, 100, 0);
    radio.track(&fx.driver, &sink, .{ .assoc = true, .rssi_avg_raw = 120, .tx_throughput_mbps = 150 });
    try std.testing.expectEqual(@as(u8, 0x2C), cfo.crystal_cap);
    radio.cfoTrackWork(&fx.driver);
    try std.testing.expectEqual(@as(u8, 0x2F), cfo.crystal_cap);
    // Little sent again: back to the track.
    radio.track(&fx.driver, &sink, .{ .assoc = true, .rssi_avg_raw = 120, .tx_throughput_mbps = 40 });
    try std.testing.expectEqual(@as(?u16, null), radio.cfoTimerMs(&fx.driver.radio));
    try std.testing.expectEqual(dm.DCFO_STATE_NORMAL, cfo.phy_cfo_status);
    dm.cfoParse(d, 100, 0);
    radio.cfoTrackWork(&fx.driver);
    try std.testing.expectEqual(@as(u8, 0x2F), cfo.crystal_cap);

    // Left: one step back toward the efuse's trim each track.
    radio.linkChanged(&fx.driver, false);
    radio.track(&fx.driver, &sink, .{});
    try std.testing.expectEqual(@as(u8, 0x2E), cfo.crystal_cap);
    for (0..10) |_| radio.track(&fx.driver, &sink, .{});
    try std.testing.expectEqual(@as(u8, 0x2A), cfo.crystal_cap);
    try std.testing.expectEqual(@as(u8, 0x2A), fx.model.xtal[r.XTAL_SI_XTAL_SC_XI]);
    try std.testing.expectEqual(@as(u32, 0), cfo.xtal_faults);
    try clean(fx);
}

test "rtw89 dm: a crystal whose read back fails keeps the value written, and the next step goes on from it" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    var sink: Sink = .{};
    fx.driver.setChannel(ch.create(36, 36, .g5, .w20), &sink);
    radio.setMloMode(&fx.driver, radio.linkMode(true), &sink);
    radio.linkChanged(&fx.driver, true);
    const d = &fx.driver.radio.dm;
    const cfo = &d.cfo;
    const link: radio.TrackLink = .{ .assoc = true, .rssi_avg_raw = 120 };
    dm.cfoParse(d, 2000, 0);
    radio.track(&fx.driver, &sink, link);
    try std.testing.expectEqual(@as(u8, 45), cfo.crystal_cap);
    try std.testing.expectEqual(@as(u32, 0), cfo.xtal_faults);
    // The writes go through, the reads back do not: what was written is
    // what the crystal has (not 0, from where the next step would jump).
    fx.model.xtal_read_stuck = true;
    dm.cfoParse(d, 2000, 0);
    radio.track(&fx.driver, &sink, link);
    try std.testing.expectEqual(@as(u8, 48), fx.model.xtal[r.XTAL_SI_XTAL_SC_XI]);
    try std.testing.expectEqual(@as(u8, 48), cfo.crystal_cap);
    try std.testing.expectEqual(@as(i8, 6), cfo.x_cap_ofst);
    try std.testing.expectEqual(@as(u32, 2), cfo.xtal_faults);
    fx.model.xtal_read_stuck = false;
    dm.cfoParse(d, 2000, 0);
    radio.track(&fx.driver, &sink, link);
    try std.testing.expectEqual(@as(u8, 51), cfo.crystal_cap);
    try std.testing.expectEqual(@as(u8, 51), fx.model.xtal[r.XTAL_SI_XTAL_SC_XO]);
}

test "rtw89 dm: a crystal at its bound is locked and walked back" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    var sink: Sink = .{};
    fx.driver.setChannel(ch.create(36, 36, .g5, .w20), &sink);
    radio.setMloMode(&fx.driver, radio.linkMode(true), &sink);
    radio.linkChanged(&fx.driver, true);
    const d = &fx.driver.radio.dm;
    const cfo = &d.cfo;
    const link: radio.TrackLink = .{ .assoc = true, .rssi_avg_raw = 120 };
    // An offset beyond what the crystal can make up: 3 up each time from
    // 42, past the bound 106 after 22 (108).
    for (0..22) |_| {
        dm.cfoParse(d, 2000, 0);
        radio.track(&fx.driver, &sink, link);
    }
    try std.testing.expectEqual(@as(u8, 108), cfo.crystal_cap);
    // At the bound: locked, a step back.
    dm.cfoParse(d, 2000, 0);
    radio.track(&fx.driver, &sink, link);
    try std.testing.expect(cfo.divergence_lock_en);
    try std.testing.expectEqual(@as(u8, 107), cfo.crystal_cap);
    // Locked for 15 more tracks with frames, a step back each; the 16th
    // unlocks.
    for (0..15) |_| {
        dm.cfoParse(d, 2000, 0);
        radio.track(&fx.driver, &sink, link);
    }
    try std.testing.expectEqual(@as(u8, 92), cfo.crystal_cap);
    try std.testing.expect(cfo.divergence_lock_en);
    dm.cfoParse(d, 2000, 0);
    radio.track(&fx.driver, &sink, link);
    try std.testing.expect(!cfo.divergence_lock_en);
    try std.testing.expectEqual(@as(u8, 92), cfo.crystal_cap);
    try clean(fx);
}

fn rfmodeWrites(fx: *base.Fixture) usize {
    var n: usize = 0;
    for (fx.model.writes.items) |w| {
        if (w.off == phy.CR_BASE + r.R_P0_RFMODE or w.off == phy.CR_BASE + r.R_P1_RFMODE) n += 1;
    }
    return n;
}

test "rtw89 dm: the transmit path follows the stronger path when the firmware says to" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    var sink: Sink = .{};
    const rad = &fx.driver.radio;
    const link: radio.TrackLink = .{ .assoc = true, .rssi_avg_raw = 120 };
    // Not on (`hal->tx_path_diversity` false): nothing.
    rad.signal.path_internal = .{ 100 << 10, 80 << 10 };
    radio.track(&fx.driver, &sink, link);
    try std.testing.expectEqual(@as(u8, 0), rad.dm.antenna_tx);

    rad.dm.tx_path_diversity = true;
    // Path A more than 4 above B: RF_A, `R_P0_RFMODE` 0x12, P1 0x11.
    radio.track(&fx.driver, &sink, link);
    try std.testing.expectEqual(phy.RF_A, rad.dm.antenna_tx);
    try std.testing.expectEqual(@as(u32, 0x12), bb(fx, r.R_P0_RFMODE, r.B_P0_RFMODE_MUX));
    try std.testing.expectEqual(@as(u32, 0x11), bb(fx, r.R_P1_RFMODE, r.B_P1_RFMODE_MUX));
    // The same again: nothing written.
    const before = rfmodeWrites(fx);
    radio.track(&fx.driver, &sink, link);
    const after = rfmodeWrites(fx);
    try std.testing.expectEqual(before, after);
    // Within 4 of each other: kept.
    rad.signal.path_internal = .{ 90 << 10, 94 << 10 };
    radio.track(&fx.driver, &sink, link);
    try std.testing.expectEqual(phy.RF_A, rad.dm.antenna_tx);
    // B stronger: RF_B, the muxes the other way.
    rad.signal.path_internal = .{ 90 << 10, 95 << 10 };
    radio.track(&fx.driver, &sink, link);
    try std.testing.expectEqual(phy.RF_B, rad.dm.antenna_tx);
    try std.testing.expectEqual(@as(u32, 0x11), bb(fx, r.R_P0_RFMODE, r.B_P0_RFMODE_MUX));
    try std.testing.expectEqual(@as(u32, 0x12), bb(fx, r.R_P1_RFMODE, r.B_P1_RFMODE_MUX));
    // No station: nothing.
    rad.signal.path_internal = .{ 100 << 10, 80 << 10 };
    radio.track(&fx.driver, &sink, .{});
    try std.testing.expectEqual(phy.RF_B, rad.dm.antenna_tx);
    // Kept through a restart, as Linux's `hal` keeps it.
    var none: Sink = .{};
    try radio.init(&fx.driver, s0.file, &none);
    try std.testing.expect(rad.dm.tx_path_diversity);
    try clean(fx);
}

test "rtw89 dm: the power detector's codes are recorded each track, ten deep" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    var sink: Sink = .{};
    const io = &fx.driver.io;
    const d = &fx.driver.radio.dm;
    for (0..12) |k| {
        io.mask32(r.R_RFK_TSSI_CODE_8922A, r.B_RFK_TSSI_CODE_8922A, @intCast(0x100 + k));
        io.mask32(r.R_RFK_TSSI_CODE_8922A + 0x100, r.B_RFK_TSSI_CODE_8922A, @intCast(0x80 + k));
        radio.track(&fx.driver, &sink, .{});
    }
    // Twelve tracks: slots 0 and 1 hold the 11th and 12th.
    try std.testing.expectEqual(@as(u8, 2), d.record_tssi_idx);
    try std.testing.expectEqual([2]u32{ 0x10A, 0x8A }, d.tssi_code[0]);
    try std.testing.expectEqual([2]u32{ 0x10B, 0x8B }, d.tssi_code[1]);
    try std.testing.expectEqual([2]u32{ 0x102, 0x82 }, d.tssi_code[2]);
    try std.testing.expectEqual(@as(u32, 12), d.tracks);
    try clean(fx);
}

test "rtw89 dm: before the radio is up, the track does nothing" {
    const fx = try base.Fixture.init();
    defer fx.deinit();
    var sink: Sink = .{};
    const n = fx.model.writes.items.len;
    radio.track(&fx.driver, &sink, .{ .assoc = true, .rssi_avg_raw = 100 });
    radio.cfoTrackWork(&fx.driver);
    try std.testing.expectEqual(n, fx.model.writes.items.len);
}

test "rtw89 dm: the first cut's energy detection fixes, in Linux's order" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    var st = fx.driver.radio.phy;
    st.cv = 0;
    var state: dm.State = .{};
    const from = fx.model.writes.items.len;
    dm.edccaInit(&fx.driver.io, &st, &state);
    // `rtw89_phy_edcca_init` per baseband: nine fixes on both
    // (`rtw89_phy_set_phy_regs`: PHY 1's 0x1000 above for pages 0x0C and
    // 0x6A, the same register for 0x00 and 0x10), then the turnaround.
    const fixes = [_]u32{ 0x0C74, 0x1008, 0x1008, 0x00B4, 0x00B8, 0x00B8, 0x6A14, 0x6A14, 0x00B8 };
    var want: [2 * (fixes.len * 2 + 1)]u32 = undefined;
    var k: usize = 0;
    for (0..2) |i| {
        for (fixes) |a| {
            want[k] = phy.CR_BASE + a;
            want[k + 1] = phy.CR_BASE + a + phy.phy1Offset(a);
            k += 2;
        }
        want[k] = phy.CR_BASE + r.R_TX_COLLISION_T2R_ST_BE + if (i == 1) @as(u32, 0x1000) else 0;
        k += 1;
    }
    var got: std.ArrayList(u32) = .empty;
    defer got.deinit(gpa);
    for (fx.model.writes.items[from..]) |w| try got.append(gpa, w.off);
    try std.testing.expectEqualSlices(u32, &want, got.items);
    try std.testing.expectEqual(@as(u32, 2), bb(fx, r.R_CTLTOP, r.B_CTLTOP_VAL));
    try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_CTLTOP, r.B_CTLTOP_ON));
    try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_SEGSND, r.B_SEGSND_EN));
    try std.testing.expectEqual(@as(u32, 1), bb(fx, r.R_DFS_FFT_CG, r.B_DFS_FFT_EN));
    try std.testing.expectEqual(@as(u32, 0), bb(fx, r.R_DFS_FFT_CG, r.B_DFS_CG_EN));
    try clean(fx);
}

/// The PHY capability bytes of the tests' chip, at their efuse addresses.
fn fillPhycap(m: anytype) void {
    m.efuse[0x1700] = 0x00; // the bias trims were written
    m.efuse[0x1706] = 0x45; // path A's thermal: +5
    m.efuse[0x1733] = 0x03; // path B's: -3
    m.efuse[0x1707] = 0x5A; // PA bias A: 2.4 GHz 0xA, 5 GHz 0x5
    m.efuse[0x1734] = 0x21;
    m.efuse[0x1708] = 0x3C; // PAD bias A: 0xC, 0x3
    m.efuse[0x1735] = 0x87;
}

test "rtw89 dm: the chip's own trims read from its efuse and put into the RF" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    fillPhycap(fx.model);
    try radio.readPhycap(&fx.driver);
    const t = fx.driver.radio.pwr_trim;
    try std.testing.expect(t.pg_thermal_trim and t.pg_pa_bias_trim);
    try std.testing.expectEqual([2]i8{ 5, -3 }, t.thermal_trim);
    try std.testing.expectEqual([2]u8{ 0x5A, 0x21 }, t.pa_bias_trim);
    try std.testing.expectEqual([2]u8{ 0x3C, 0x87 }, t.pad_bias_trim);

    // The radio started again: `rtw8922a_power_trim` after the power
    // reference, path A then B for the PA bias, then the same for the
    // PAD's, each field written alone into RF 0x60 (the rest kept).
    const from = fx.model.radio.rf_writes.items.len;
    var none: Sink = .{};
    try radio.init(&fx.driver, s0.file, &none);
    var got: std.ArrayList(@import("rtw89_radio_model.zig").RfWrite) = .empty;
    defer got.deinit(gpa);
    for (fx.model.radio.rf_writes.items[from..]) |w| if (w.addr == r.RR_BIASA) try got.append(gpa, w);
    try std.testing.expectEqual(@as(usize, 8), got.items.len);
    const want = [_]struct { path: u8, mask: u32, field: u32 }{
        .{ .path = 0, .mask = r.RR_BIASA_TXG_V1, .field = 0xA },
        .{ .path = 0, .mask = r.RR_BIASA_TXA_V1, .field = 0x5 },
        .{ .path = 1, .mask = r.RR_BIASA_TXG_V1, .field = 0x1 },
        .{ .path = 1, .mask = r.RR_BIASA_TXA_V1, .field = 0x2 },
        .{ .path = 0, .mask = r.RR_BIASD_TXG_V1, .field = 0xC },
        .{ .path = 0, .mask = r.RR_BIASD_TXA_V1, .field = 0x3 },
        .{ .path = 1, .mask = r.RR_BIASD_TXG_V1, .field = 0x7 },
        .{ .path = 1, .mask = r.RR_BIASD_TXA_V1, .field = 0x8 },
    };
    for (want, got.items) |w, g| {
        try std.testing.expectEqual(w.path, g.path);
        try std.testing.expectEqual(w.field, (g.value & w.mask) >> @intCast(@ctz(w.mask)));
    }
    try std.testing.expectEqual(@as(u32, 0x35CA), fx.model.radio.rf[0][r.RR_BIASA] & 0xFFFF);
    try std.testing.expectEqual(@as(u32, 0x8271), fx.model.radio.rf[1][r.RR_BIASA] & 0xFFFF);
    // Kept for the next start.
    try std.testing.expect(fx.driver.radio.pwr_trim.pg_pa_bias_trim);
    try std.testing.expectEqual(@as(u32, 0), fx.driver.radio.phy.rf_faults);
    try clean(fx);
}

test "rtw89 dm: no trims when the efuse has none" {
    const s0 = try base.started();
    defer gpa.free(s0.file);
    defer s0.fx.deinit();
    const fx = s0.fx;
    // An efuse with nothing written there (0xff): Linux's "no PG".
    try radio.readPhycap(&fx.driver);
    const t = fx.driver.radio.pwr_trim;
    try std.testing.expect(!t.pg_thermal_trim and !t.pg_pa_bias_trim);
    try std.testing.expectEqual([2]i8{ 0, 0 }, t.thermal_trim);
    const from = fx.model.radio.rf_writes.items.len;
    var none: Sink = .{};
    try radio.init(&fx.driver, s0.file, &none);
    for (fx.model.radio.rf_writes.items[from..]) |w| try std.testing.expect(w.addr != r.RR_BIASA);
    try clean(fx);
}

test "rtw89 dm: the PHY capability bytes as Linux parses them" {
    var map: [trim.PHYCAP_SIZE]u8 = @splat(0xff);
    // Path A's thermal byte unwritten: none for either, B not read.
    map[0x33] = 0x05;
    var t = trim.parsePhycap(&map);
    try std.testing.expect(!t.pg_thermal_trim);
    try std.testing.expectEqual([2]i8{ 0, 0 }, t.thermal_trim);
    // Path B's unwritten: A's kept, none in all.
    map[0x06] = 0x7F; // +63
    map[0x33] = 0xff;
    t = trim.parsePhycap(&map);
    try std.testing.expect(!t.pg_thermal_trim);
    try std.testing.expectEqual([2]i8{ 63, 0 }, t.thermal_trim);
    // Negative without bit 6: 0x3F is -63; 0x00 is 0.
    map[0x06] = 0x3F;
    map[0x33] = 0x00;
    t = trim.parsePhycap(&map);
    try std.testing.expect(t.pg_thermal_trim);
    try std.testing.expectEqual([2]i8{ -63, 0 }, t.thermal_trim);
    // The bias trims are taken whatever their bytes, applied only when
    // the check byte is written.
    try std.testing.expect(!t.pg_pa_bias_trim);
    map[0] = 0x12;
    t = trim.parsePhycap(&map);
    try std.testing.expect(t.pg_pa_bias_trim);
    try std.testing.expectEqual([2]u8{ 0xff, 0xff }, t.pa_bias_trim);
}

/// A calibration log message's body: entries of a type, a length and
/// their content.
fn logBody(out: []u8, entries: []const struct { typ: u8, len: u16, have: usize }) []u8 {
    var at: usize = 0;
    for (entries) |e| {
        out[at] = e.typ;
        std.mem.writeInt(u16, out[at + 1 ..][0..2], e.len, .little);
        @memset(out[at + 3 ..][0..e.have], 0x41);
        at += 3 + e.have;
    }
    return out[0..at];
}

test "rtw89 dm: the calibrations' log messages counted by kind, never read past their end" {
    var st: rfk.State = .{};
    var buf: [64]u8 = undefined;
    // An IQK log of a run's step and a report.
    var body = logBody(&buf, &.{ .{ .typ = 0, .len = 4, .have = 4 }, .{ .typ = 1, .len = 2, .have = 2 } });
    try std.testing.expect(rfk.onC2h(&st, rfk.C2H_CLASS_RFK_LOG, rfk.LOG_FUNC_IQK, body));
    try std.testing.expectEqual(@as(u32, 1), st.logs.msgs[rfk.LOG_FUNC_IQK]);
    try std.testing.expectEqual(@as(u32, 1), st.logs.runs);
    try std.testing.expectEqual(@as(u32, 1), st.logs.rpts);
    // A DPK log whose entry says more than is there: not read.
    body = logBody(&buf, &.{.{ .typ = 0, .len = 20, .have = 5 }});
    try std.testing.expect(rfk.onC2h(&st, rfk.C2H_CLASS_RFK_LOG, rfk.LOG_FUNC_DPK, body));
    try std.testing.expectEqual(@as(u32, 1), st.logs.msgs[rfk.LOG_FUNC_DPK]);
    try std.testing.expectEqual(@as(u32, 1), st.logs.runs);
    try std.testing.expectEqual(@as(u32, 1), st.logs.bad);
    // A length that would wrap Linux's 16-bit sum is longer than what is
    // there too.
    body = logBody(&buf, &.{.{ .typ = 0, .len = 0xFFFF, .have = 5 }});
    _ = rfk.onC2h(&st, rfk.C2H_CLASS_RFK_LOG, rfk.LOG_FUNC_TSSI, body);
    try std.testing.expectEqual(@as(u32, 2), st.logs.bad);
    // An entry of another type ends it, the rest not read.
    body = logBody(&buf, &.{ .{ .typ = 7, .len = 1, .have = 1 }, .{ .typ = 0, .len = 1, .have = 1 } });
    _ = rfk.onC2h(&st, rfk.C2H_CLASS_RFK_LOG, rfk.LOG_FUNC_DACK, body);
    try std.testing.expectEqual(@as(u32, 1), st.logs.runs);
    try std.testing.expectEqual(@as(u32, 3), st.logs.bad);
    // Three bytes or fewer: no entry. Empty: none.
    _ = rfk.onC2h(&st, rfk.C2H_CLASS_RFK_LOG, rfk.LOG_FUNC_RXDCK, &.{ 0, 0, 0 });
    _ = rfk.onC2h(&st, rfk.C2H_CLASS_RFK_LOG, rfk.LOG_FUNC_TXGAPK, &.{});
    try std.testing.expectEqual(@as(u32, 1), st.logs.msgs[rfk.LOG_FUNC_RXDCK]);
    try std.testing.expectEqual(@as(u32, 1), st.logs.msgs[rfk.LOG_FUNC_TXGAPK]);
    try std.testing.expectEqual(@as(u32, 1), st.logs.runs);
    // Each kind Linux handles is its own count; 6 has no handler.
    for ([_]u8{ rfk.LOG_FUNC_TAS_PWR, rfk.LOG_FUNC_TXIQK, rfk.LOG_FUNC_CIM3K }) |f| {
        _ = rfk.onC2h(&st, rfk.C2H_CLASS_RFK_LOG, f, &.{});
        try std.testing.expectEqual(@as(u32, 1), st.logs.msgs[f]);
    }
    _ = rfk.onC2h(&st, rfk.C2H_CLASS_RFK_LOG, 6, &.{});
    _ = rfk.onC2h(&st, rfk.C2H_CLASS_RFK_LOG, 0x20, &.{});
    try std.testing.expectEqual(@as(u32, 2), st.logs.unhandled);
    try std.testing.expectEqual(@as(u32, 0), st.logs.msgs[6]);

    // The reports: the state taken as before, the TAS's counted.
    try std.testing.expect(rfk.onC2h(&st, rfk.C2H_CLASS_RFK_REPORT, rfk.C2H_FUNC_RFK_REPORT_STATE, &.{ rfk.STATE_OK, 3 }));
    try std.testing.expectEqual(@as(u8, 3), st.report.?.version);
    _ = rfk.onC2h(&st, rfk.C2H_CLASS_RFK_REPORT, rfk.C2H_FUNC_RFK_REPORT_TAS_PWR, &.{ 1, 2, 3, 4 });
    try std.testing.expectEqual(@as(u32, 1), st.logs.tas_reports);
    // Another class is not the calibrations'.
    try std.testing.expect(!rfk.onC2h(&st, 0x1, 0, &.{}));
}
