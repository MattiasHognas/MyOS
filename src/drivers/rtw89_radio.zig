//! The RTL8922AE's radio, run: what `rtw89_core_start` does to the
//! baseband and the RF after the MAC's init, a channel set
//! (`rtw89_set_channel`), a channel's calibrations before it is joined
//! on (`rtw89_chip_rfk_channel`), and the signal of what is received.
//! The steps are in `rtw89_phy.zig`, `rtw89_txpwr.zig`, `rtw89_rfk.zig`
//! and `rtw89_ppdu.zig`; here is their order, which is Linux's.
//!
//! `d` is the driver (`rtw89_driver.zig`): its register access `d.io`,
//! what the bring-up found `d.report`, the efuse's map `d.mem.efuse_map`,
//! this radio's state `d.radio`, `d.sendOutsrc` for a command to the
//! firmware and `d.poll` for the RX queue.
//!
//! What Linux also runs at start and is not here: the dynamic mechanisms
//! (DIG, CFO tracking, EDCCA, the environment monitor, antenna
//! diversity), the thermal and PA bias trims of the chip's own efuse, and
//! Bluetooth coexistence.

const std = @import("std");
const regs = @import("rtw89_regs.zig");
const fw = @import("rtw89_fw.zig");
const efuse = @import("rtw89_efuse.zig");
pub const ch = @import("rtw89_chan.zig");
pub const phy = @import("rtw89_phy.zig");
pub const txpwr = @import("rtw89_txpwr.zig");
pub const rfk = @import("rtw89_rfk.zig");
pub const ppdu = @import("rtw89_ppdu.zig");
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

    /// The mean in dBm; null before any frame to this station.
    pub fn avgDbm(s: *const Signal) ?i8 {
        if (s.avg_internal == 0) return null;
        return ppdu.rawToDbm(@intCast(s.avg_internal >> 10));
    }
};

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
};

/// The baseband and RF made ready after the MAC's init
/// (`rtw89_core_start` from `rtw89_chip_reset_bb_rf` on). `file` is the
/// firmware file, whose tables are used as long as the radio is: it stays
/// in memory. `sink` is `d.poll`'s.
pub fn init(d: anytype, file: []const u8, sink: anytype) fw.Error!void {
    const io = &d.io;
    const rad: *Radio = &d.radio;
    const cfg = rad.phy.cfg;
    rad.* = .{};
    const st = &rad.phy;
    st.cfg = cfg;
    st.cv = d.report.chip.cv;
    st.rfe_type = d.report.rf.rfe_type;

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
    phy.bbSethw(io, st);
    phy.physParsingInit(io, st, 0);
    if (st.cfg.dbcc_en) phy.physParsingInit(io, st, 1);
    var mac_idx: u8 = 0;
    while (mac_idx < 2) : (mac_idx += 1) {
        if (mac_idx == 1 and !st.cfg.dbcc_en) break;
        phy.bbWrapInit(io, mac_idx);
        if (st.cfg.dbcc_en) phy.bbWrapListenPath(io);
        phy.bbWrapUlPwr(io);
    }
    phy.chInfoInit(io, st);
    phy.rfkHwInit(io, st);
    phy.initRfNctl(io, st, &rad.tables);
    // `rtw8922a_rfk_init`.
    st.rfk_mcc = .{ .{}, .{} };
    txpwr.setRef(io, st, 0);
    if (st.cfg.dbcc_en) txpwr.setRef(io, st, 1);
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
    if (!p.to_self) return p;
    s.last = p;
    // `ewma_rssi_add` (`DECLARE_EWMA(rssi, 10, 16)`).
    const v: u32 = @as(u32, p.rssi_avg) << 10;
    s.avg_internal = if (s.avg_internal == 0) v else (s.avg_internal * 15 + v) / 16;
    return p;
}
