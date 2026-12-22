//! The RTL8922AE's radio, run: what `rtw89_core_start` does to the
//! baseband and the RF after the MAC's init, a channel set
//! (`rtw89_set_channel`), a channel's calibrations before it is joined
//! on (`rtw89_chip_rfk_channel`), the sharing of the two paths between
//! the basebands as the station's link takes a channel or lets it go
//! (`rtw89_entity_recalc_mlo_dbcc_mode`), the signal of what is
//! received, and the mechanisms that follow the air every 2 s
//! (`rtw89_track_work`'s radio part). The steps are in `rtw89_phy.zig`,
//! `rtw89_txpwr.zig`, `rtw89_rfk.zig`, `rtw89_trim.zig`, `rtw89_dm.zig`
//! and `rtw89_ppdu.zig`; here is their order, which is Linux's.
//!
//! `d` is the driver (`rtw89_driver.zig`): its register access `d.io`,
//! what the bring-up found `d.report`, the efuse's map `d.mem.efuse_map`,
//! this radio's state `d.radio`, `d.sendOutsrc` for a command to the
//! firmware and `d.poll` for the RX queue.
//!
//! What Linux also runs and is not here: Bluetooth coexistence, the rate
//! adaptation (the MAC side's), SAR, power saving, the MLO and beacon
//! tracks, and antenna diversity and the UL trigger based controls, which
//! the RTL8922A does not have.

const std = @import("std");
const regs = @import("rtw89_regs.zig");
const fw = @import("rtw89_fw.zig");
const efuse = @import("rtw89_efuse.zig");
pub const ch = @import("rtw89_chan.zig");
pub const phy = @import("rtw89_phy.zig");
pub const txpwr = @import("rtw89_txpwr.zig");
pub const rfk = @import("rtw89_rfk.zig");
pub const ppdu = @import("rtw89_ppdu.zig");
pub const trim = @import("rtw89_trim.zig");
pub const dm = @import("rtw89_dm.zig");
pub const regs_phy = @import("rtw89_regs_phy.zig");
const r = regs_phy;

pub const Chan = ch.Chan;

/// The signal of what was received, from the PPDU status.
pub const Signal = struct {
    /// Statuses taken, and ones that were not what Linux would take.
    ppdus: u32 = 0,
    bad: u32 = 0,
    /// The last status of a frame to this station.
    last: ?ppdu.Ppdu = null,
    /// The running mean of the frames' to this station, as Linux keeps a
    /// station's (`ewma_rssi`: a sixteenth of each new one), in 1/1024 of
    /// the status's half dB steps. 0: none yet.
    avg_internal: u32 = 0,
    /// Each path's, the same way (`rtwsta_link->rssi`).
    path_internal: [2]u32 = .{ 0, 0 },

    /// The mean in dBm; null before any frame to this station.
    pub fn avgDbm(s: *const Signal) ?i8 {
        if (s.avg_internal == 0) return null;
        return ppdu.rawToDbm(@intCast(s.avg_internal >> 10));
    }

    /// The mean in the status's half dB steps, as Linux's mechanisms read
    /// a station's (`ewma_rssi_read`): 0 before any frame.
    pub fn avgRaw(s: *const Signal) u8 {
        return @truncate(s.avg_internal >> 10);
    }

    /// Each path's the same way.
    pub fn pathRaw(s: *const Signal) [2]u8 {
        return .{ @truncate(s.path_internal[0] >> 10), @truncate(s.path_internal[1] >> 10) };
    }
};

/// `ewma_rssi_add` (`DECLARE_EWMA(rssi, 10, 16)`).
fn ewmaRssiAdd(internal: u32, val: u8) u32 {
    const v: u32 = @as(u32, val) << 10;
    return if (internal == 0) v else (internal * 15 + v) / 16;
}

pub const Radio = struct {
    phy: phy.State = .{},
    tx: txpwr.State = .{},
    rfk: rfk.State = .{},
    tables: phy.Tables = .{},
    /// `init` ran through.
    ready: bool = false,
    /// A channel was set on the baseband (`rtw89_get_entity_state`).
    entity_active: [2]bool = .{ false, false },
    signal: Signal = .{},
    /// The chip's own trims from its efuse (`readPhycap`); none until it
    /// is read, as Linux has them when the efuse has none.
    pwr_trim: trim.PowerTrim = .{},
    /// The mechanisms that follow the air.
    dm: dm.State = .{},
};

/// The chip's own trims read from its efuse into `d.radio` (what
/// `rtw89_parse_phycap_map_be` reads at probe). Kept through `init`.
pub fn readPhycap(d: anytype) efuse.Error!void {
    d.radio.pwr_trim = try trim.readPhycap(&d.io, d.report.chip.cv != regs.CHIP_CAV);
}

/// The baseband and RF made ready after the MAC's init
/// (`rtw89_core_start` from `rtw89_chip_reset_bb_rf` on). `file` is the
/// firmware file, whose tables are used as long as the radio is: it stays
/// in memory. `sink` is `d.poll`'s.
pub fn init(d: anytype, file: []const u8, sink: anytype) fw.Error!void {
    const io = &d.io;
    const rad: *Radio = &d.radio;
    const cfg = rad.phy.cfg;
    const pwr_trim = rad.pwr_trim;
    const tx_path_diversity = rad.dm.tx_path_diversity;
    const antenna_tx = rad.dm.antenna_tx;
    rad.* = .{};
    const st = &rad.phy;
    st.cfg = cfg;
    st.cv = d.report.chip.cv;
    st.rfe_type = d.report.rf.rfe_type;
    rad.pwr_trim = pwr_trim;
    rad.dm.tx_path_diversity = tx_path_diversity;
    rad.dm.antenna_tx = antenna_tx;

    rad.tables = try phy.Tables.find(file, st.rfe_type, d.report.chip.aid);
    txpwr.loadByrate(&rad.tx, &rad.tables.byrate);
    txpwr.initRegd(&rad.tx, &rad.tables, d.report.rf.country);
    rad.rfk.feat = rfk.features(d.report.fw_version);
    st.rfk_shared_tbl = rad.rfk.feat.pre_ntfy_mcc != null and rad.rfk.feat.pre_ntfy_mcc.? >= 1;
    if (d.mem.efuse_map.len >= regs.EFUSE_PHYSICAL_SIZE + efuse.BLOCK_RF.size) {
        const rf_block = d.mem.efuse_map[regs.EFUSE_PHYSICAL_SIZE..][0..efuse.BLOCK_RF.size];
        st.efuse_gain = phy.parseEfuseGain(rf_block);
        rad.rfk.tssi = rfk.parseEfuseTssi(rf_block);
    }

    // `rtw89_chip_reset_bb_rf`: off, and on as the MAC's init left it.
    io.clr8(r.R_BE_FEN_RST_ENABLE, r.B_BE_FEN_BBPLAT_RSTB | r.B_BE_FEN_BB_IP_RSTN);
    io.set8(r.R_BE_FEN_RST_ENABLE, r.B_BE_FEN_BBPLAT_RSTB | r.B_BE_FEN_BB_IP_RSTN);
    io.w32(r.R_BE_DMAC_SYS_CR32B, 0x7FF97FF9);

    phy.initBbReg(io, st, &rad.tables);
    phy.bbPostinit(io, st, 0);
    if (st.cfg.dbcc_en) phy.bbPostinit(io, st, 1);
    phy.initRfReg(io, st, &rad.tables, d);

    // `rtw89_phy_dm_init`.
    dm.statInit(&rad.dm, &rad.pwr_trim);
    phy.bbSethw(io, st);
    dm.envMonitorInit(io, st, &rad.dm);
    phy.physParsingInit(io, st, 0);
    if (st.cfg.dbcc_en) phy.physParsingInit(io, st, 1);
    dm.digInit(io, st, &rad.dm);
    dm.cfoInit(io, st, &rad.dm, d.report.rf.xtal_k);
    var mac_idx: u8 = 0;
    while (mac_idx < 2) : (mac_idx += 1) {
        if (mac_idx == 1 and !st.cfg.dbcc_en) break;
        phy.bbWrapInit(io, mac_idx);
        if (st.cfg.dbcc_en) phy.bbWrapListenPath(io);
        phy.bbWrapUlPwr(io);
    }
    dm.edccaInit(io, st, &rad.dm);
    phy.chInfoInit(io, st);
    // The UL trigger based info and antenna diversity are not this
    // chip's (`rtw89_phy_ul_tb_info_init`, `rtw89_phy_antdiv_init`).
    phy.rfkHwInit(io, st);
    phy.initRfNctl(io, st, &rad.tables);
    // `rtw8922a_rfk_init`.
    st.rfk_mcc = .{ .{}, .{} };
    txpwr.setRef(io, st, 0);
    if (st.cfg.dbcc_en) txpwr.setRef(io, st, 1);
    trim.powerTrim(io, st, &rad.pwr_trim);
    phy.cfgTxrxPath(io, st);

    mac_idx = 0;
    while (mac_idx < 2) : (mac_idx += 1) {
        if (mac_idx == 1 and !st.cfg.dbcc_en) break;
        phy.cfgPpduStatus(io, mac_idx, true);
        phy.cfgPhyRpt(io, mac_idx, true);
    }

    rfk.initLate(d, sink);
    rad.ready = true;
}

/// A channel set (`rtw89_set_channel`): transmission and reception held,
/// the MAC, the baseband and the RF put on the channel, its transmit
/// power written, and all let go again.
pub fn setChannel(d: anytype, chan: Chan, sink: anytype) void {
    const rad: *Radio = &d.radio;
    const st = &rad.phy;
    const band_changed = if (st.chan[0]) |old| old.band_type != chan.band_type else false;
    // One link: both basebands' channel is the link's.
    st.chan = .{ chan, chan };
    setChannelOn(d, &chan, 0, 0, band_changed, sink);
    if (st.cfg.dbcc_en) setChannelOn(d, &chan, 1, 1, band_changed, sink);
}

/// `__rtw89_set_channel`.
fn setChannelOn(d: anytype, chan: *const Chan, mac_idx: u8, phy_idx: u8, band_changed: bool, sink: anytype) void {
    const io = &d.io;
    const rad: *Radio = &d.radio;
    const st = &rad.phy;
    const tx_en = phy.setChannelEnter(io, st, chan, mac_idx, phy_idx);
    // `rtw8922a_set_channel`.
    phy.setChannelMac(io, chan, mac_idx);
    phy.setChannelBb(io, st, chan, phy_idx);
    phy.setChannelRf(io, st, chan, phy_idx);
    txpwr.setTxpwr(io, st, &rad.tx, &rad.tables, chan, phy_idx);
    phy.setChannelLeave(io, st, chan, mac_idx, phy_idx, tx_en);
    if (!rad.entity_active[phy_idx] or band_changed) rfk.bandChanged(d, sink, chan, phy_idx);
    rad.entity_active[phy_idx] = true;
}

/// The calibrations of the channel that is set, before joining a network
/// on it (`rtw89_chip_rfk_channel`). False: no channel is set.
pub fn calibrate(d: anytype, sink: anytype) bool {
    const rad: *Radio = &d.radio;
    const chan = rad.phy.chan[0] orelse return false;
    rfk.channel(d, sink, &chan, 0);
    return true;
}

/// The transmit power written again, after the country changed
/// (`rtw89_core_set_chip_txpwr`).
pub fn setCountry(d: anytype, alpha2: [2]u8) void {
    const rad: *Radio = &d.radio;
    txpwr.setCountry(&rad.tx, &rad.tables, alpha2);
    const chan = rad.phy.chan[0] orelse return;
    txpwr.setTxpwr(&d.io, &rad.phy, &rad.tx, &rad.tables, &chan, 0);
    if (rad.phy.cfg.dbcc_en) txpwr.setTxpwr(&d.io, &rad.phy, &rad.tx, &rad.tables, &chan, 1);
}

/// A PPDU status packet taken (`rtw89_core_rx_process_ppdu_sts`): what it
/// says kept, and returned for the station it is of.
pub fn onPpdu(rad: *Radio, pkt: []const u8, desc: ppdu.Desc) ?ppdu.Ppdu {
    const s = &rad.signal;
    const p = ppdu.parse(pkt, desc) orelse {
        s.bad += 1;
        return null;
    };
    s.ppdus += 1;
    // `rtw89_core_parse_phy_status_ie01`'s `rtw89_phy_cfo_parse`.
    if (p.cfo) |cfo| dm.cfoParse(&rad.dm, cfo, p.mac_id);
    if (!p.to_self) return p;
    s.last = p;
    s.avg_internal = ewmaRssiAdd(s.avg_internal, p.rssi_avg);
    for (0..2) |i| s.path_internal[i] = ewmaRssiAdd(s.path_internal[i], p.rssi[i]);
    return p;
}

// The sharing of the paths (`rtw89_entity_recalc_mlo_dbcc_mode`).

/// The sharing Linux picks for the one station link
/// (`rtw89_entity_sel_mlo_dbcc_mode`): both paths on band 0 (2+0) while
/// the link has its channel (from `rtw89_chanctx_ops_assign_vif`, before
/// it authenticates, until `rtw89_chanctx_ops_unassign_vif` after it
/// leaves), and one path per band (1+1, the chip's start) when no link
/// has one. A legacy station is one link of one non-MLD interface: there
/// is no other case.
pub fn linkMode(link_has_channel: bool) phy.Mode {
    return if (link_has_channel) .m2_plus_0_1rf else .m1_plus_1_1rf;
}

/// The sharing changed, and put into the basebands and the RF as Linux
/// does: by setting the channel again (`rtw89_set_channel` runs
/// `rtw89_entity_recalc` and then each baseband's channel, whose
/// `rtw8922a_set_channel_help` writes the sharing: `rtw8922a_ctrl_mlo`,
/// the digital power compensation, the synthesizers in
/// `rtw8922a_rfk_mlo_ctrl`). With no channel set yet it takes effect at
/// the first. The basebands in use, and so the mechanisms' and the
/// calibrations' paths (`rtw89_phy_get_kpath`), follow it.
pub fn setMloMode(d: anytype, mode: phy.Mode, sink: anytype) void {
    const rad: *Radio = &d.radio;
    rad.phy.cfg.mlo_dbcc_mode = mode;
    const chan = rad.phy.chan[0] orelse return;
    setChannel(d, chan, sink);
}

// The mechanisms that follow the air.

/// What the track needs of the MAC side's station.
pub const TrackLink = struct {
    /// The station is associated (Linux's `total_sta_assoc > 0`).
    assoc: bool = false,
    /// The station's signal mean in the PPDU status's half dB steps above
    /// -110 dBm (`d.radio.signal.avgRaw()`, which is 0 before its first
    /// frame, as Linux's `ewma_rssi_read` is); null when there is no
    /// station, from before joining begins (`rtw89_core_sta_link_add`)
    /// to after leaving.
    rssi_avg_raw: ?u8 = null,
    /// What was sent in the last 2 s, in Mbit/s (`stats.tx_throughput`):
    /// above 100 the frequency offset is followed every 250 ms
    /// (`cfoTimerMs`).
    tx_throughput_mbps: u32 = 0,
};

/// The radio's part of `rtw89_track_work`, to be run every 2 s while no
/// scan runs, in Linux's order: the statistics, the environment monitor,
/// the gain control, the calibrations' record, the frequency offset, the
/// transmit path, the energy detection. (The rate adaptation between
/// the calibrations and the frequency offset is the MAC side's; antenna
/// diversity (`rtw89_phy_antdiv_track`: no `ant_diversity` with two RF
/// paths) and the UL trigger based control (`rtw89_phy_ul_tb_ctrl_track`:
/// neither `ul_tb_waveform_ctrl` nor `ul_tb_pwr_diff`) return at once on
/// this chip.) The transmit path is sent to the firmware with
/// `d.setTxPath(antenna)` when the driver has it.
pub fn track(d: anytype, sink: anytype, link: TrackLink) void {
    _ = sink;
    const io = &d.io;
    const rad: *Radio = &d.radio;
    const st = &rad.phy;
    if (!rad.ready) return;
    rad.dm.assoc = link.assoc;
    rad.dm.tracks += 1;
    dm.statTrack(&rad.dm, st, &rad.pwr_trim, link.rssi_avg_raw);
    dm.envMonitorTrack(io, st, &rad.dm);
    dm.digTrack(io, st, &rad.dm, link.assoc);
    // `rtw89_core_rfk_track` (never in MCC here).
    dm.rfkTrack(io, &rad.dm);
    dm.cfoTrack(io, st, &rad.dm, link.tx_throughput_mbps);
    // `rtw89_phy_tx_path_div_track`: the station's paths, when there is
    // one; the CMAC table first, then the RF modes.
    const paths: ?[2]u8 = if (link.rssi_avg_raw != null) rad.signal.pathRaw() else null;
    if (dm.txPathDivPick(&rad.dm, paths)) |ant| {
        rad.dm.antenna_tx = ant;
        if (@hasDecl(@TypeOf(d.*), "setTxPath")) d.setTxPath(ant);
        dm.txPathDivRfMode(io, ant);
    }
    dm.edccaTrack(io, st, &rad.dm, link.assoc, link.tx_throughput_mbps);
}

/// The frequency offset's own step (`rtw89_phy_cfo_track_work`), to be
/// run `cfoTimerMs` after the last while that is not null.
pub fn cfoTrackWork(d: anytype) void {
    const rad: *Radio = &d.radio;
    if (!rad.ready) return;
    dm.cfoTrackWork(&d.io, &rad.phy, &rad.dm);
}

/// How long until `cfoTrackWork` is due; null: the track does its part.
pub fn cfoTimerMs(rad: *const Radio) ?u16 {
    return dm.cfoTimerMs(&rad.dm);
}

/// A station is about to be joined (`rtw89_core_sta_link_add` for a
/// station, after its channel's calibrations): the gain control held
/// (`rtw89_phy_dig_suspend`).
pub fn stationAdded(d: anytype) void {
    const rad: *Radio = &d.radio;
    dm.digSuspend(&d.io, &rad.phy, &rad.dm);
}

/// The station associated, or left (`rtw89_core_sta_link_assoc`,
/// `__rtw89_ops_sta_disassoc`). On association the gain control is let
/// go with its floor at 0 (`rtw89_phy_dig_resume(false)`), and, as in
/// Linux, before the station counts as associated, so the spatial reuse
/// stays off until the next track's first connected step; then it
/// counts. Leaving only stops the count: the next track's gain control
/// takes its first disconnected step and the frequency offset's goes
/// back toward the efuse's trim. Nothing else is reset.
pub fn linkChanged(d: anytype, assoc: bool) void {
    const rad: *Radio = &d.radio;
    if (assoc) dm.digResume(&d.io, &rad.phy, &rad.dm, false);
    rad.dm.assoc = assoc;
}

/// A scan by the firmware starts (`rtw89_hw_scan_start`): the energy
/// detection raised to its highest for the scan (`rtw89_core_scan_start`'s
/// `rtw89_phy_config_edcca`, on the station's baseband, PHY 0), then the
/// gain control held.
pub fn scanStarted(d: anytype) void {
    const rad: *Radio = &d.radio;
    dm.configEdcca(&d.io, &rad.phy, &rad.dm, 0, true);
    dm.digSuspend(&d.io, &rad.phy, &rad.dm);
}

/// The scan ended (`rtw89_hw_scan_complete_cb`): the energy detection's
/// thresholds put back and the next track's gain control passed over
/// (`rtw89_core_scan_complete`), then the gain control let go with its
/// last floor (`rtw89_phy_dig_resume(true)`).
pub fn scanEnded(d: anytype) void {
    const rad: *Radio = &d.radio;
    dm.configEdcca(&d.io, &rad.phy, &rad.dm, 0, false);
    dm.digBypass(&rad.phy, &rad.dm);
    dm.digResume(&d.io, &rad.phy, &rad.dm, true);
}
