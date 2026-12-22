//! The station joining and leaving a network on the RTL8922AE's firmware,
//! as Linux's `rtw89` tells it when mac80211 tells the driver: the BSSID
//! set or cleared (`rtw89_ops_link_info_changed`'s `BSS_CHANGED_BSSID`:
//! the address CAM entry again; before it the channel and its
//! calibrations and the paths let go, as `rtw89_ops_sta_add` does), the
//! association (`rtw89_core_sta_link_assoc` with the station's type
//! mapped to a link, then `__rtw89_ops_bss_link_assoc`'s port update and
//! the channel access parameters mac80211 sets) and its end
//! (`rtw89_core_sta_link_disconnect`). The kernel's station layer says
//! which (`WIFI_TX_LINK`), the driver only follows.
//!
//! The access point is told to the firmware as a peer with 802.11a/b/g's
//! rates (the station layer asks for no more), so nothing of HT, HE or
//! EHT is set: no beamforming, no trigger-based uplink. The firmware's
//! own watch on the beacons (`rtw89_fw_h2c_set_bcn_fltr_cfg`) is not
//! turned on: the kernel's station layer watches the connection, and
//! must hear every beacon for it. The role is not made again: a station
//! keeps the role made when it was added.

const std = @import("std");
const role = @import("rtw89_role.zig");
const port = @import("rtw89_port.zig");
const assoc_mod = @import("rtw89_assoc.zig");

/// What the kernel says of the station's network: its BSSID (zero: none),
/// whether it is associated and with which AID, its channel; and of the
/// association the rates both sides have (bits 0 to 3: 1 to 11 Mb/s; 4
/// to 11: 6 to 54 Mb/s), the slot time, and the BSS's beacon interval
/// and DTIM period once known (0 before).
pub const LinkInfo = struct {
    bssid: [6]u8 = @splat(0),
    aid: u16 = 0,
    assoc: bool = false,
    freq: u32 = 0,
    rates: u16 = 0,
    short_slot: bool = false,
    beacon_int: u16 = 0,
    dtim_period: u8 = 0,
};

/// What of the association the driver keeps, for the rate adaptation's
/// updates and to see what changed.
pub const Bss = struct {
    rates: u16 = 0,
    short_slot: bool = false,
    beacon_int: u16 = 0,
    dtim_period: u8 = 0,
    band_2g: bool = true,
};

const ZERO: [6]u8 = @splat(0);

/// How far the firmware was told of the station's network. A step is
/// several commands, and the link's fields are set before them (the
/// commands' bodies are made from them): these say what the firmware
/// may hold, so that a step one of whose commands failed is done again
/// from its beginning at the next change, not believed done.
pub const State = struct {
    /// The BSSID in `Link.bssid` reached the firmware.
    bssid_told: bool = true,
    /// An association's commands were begun, and all of them sent.
    assoc_begun: bool = false,
    assoc_done: bool = false,
};

/// The station's link brought to `want`, in Linux's order: an association
/// that ended first, then a changed BSSID, then a new association, or
/// what changed of one that goes on. `sink` is the driver's `poll`'s,
/// for what is heard meanwhile.
///
/// A step that failed (a command not taken, or a recovery with the
/// firmware meanwhile, which loses the commands in flight) is an error:
/// the caller tells the kernel, whose station layer leaves the network,
/// and the change that follows does the step again whole: an
/// association half told is first ended, a BSSID not told is told.
pub fn apply(drv: anytype, want: LinkInfo, sink: anytype) !void {
    const recoveries = drv.stats.fw_l1;
    try applySteps(drv, want, sink);
    if (drv.stats.fw_l1 != recoveries) {
        // Which commands the rings' reset took is not known: all of it
        // again.
        drv.link_state.bssid_told = false;
        if (drv.link_state.assoc_begun) drv.link_state.assoc_done = false;
        return error.NoAnswer;
    }
}

fn applySteps(drv: anytype, want: LinkInfo, sink: anytype) !void {
    const l = &drv.link;
    const st = &drv.link_state;
    if (st.assoc_begun and (!st.assoc_done or !want.assoc or !std.mem.eql(u8, &want.bssid, &l.bssid))) {
        // What was handed to the card is sent first (`rtw89_ops_flush`,
        // as mac80211 flushes before it takes a station away): the
        // deauthentication the kernel queued before this change.
        drv.flushTx(sink);
        try disassoc(drv, l, sink);
    }
    if (!st.bssid_told or !std.mem.eql(u8, &want.bssid, &l.bssid)) {
        // The channel and its RF calibration before the first frame to
        // the BSS, as Linux's station add runs `rtw89_chip_rfk_channel`.
        // A frequency of no channel, or one asked for while the firmware
        // scans, is only noted, as the kernel's channel request is.
        const none = std.mem.eql(u8, &want.bssid, &ZERO);
        drv.linkChannel(!none, sink);
        if (want.freq != 0) {
            if (drv.setChannelFreq(want.freq, sink)) {
                _ = drv.calibrate(sink);
                if (!none) drv.stationAdded();
            } else {
                drv.home_freq = want.freq;
                if (!drv.scanning) drv.freq = want.freq;
            }
        }
        l.bssid = want.bssid;
        st.bssid_told = false;
        // The paths as Linux sets them, and only where it does
        // (`rtw89_fw_h2c_init_trx_protect` after a station was added,
        // `rtw89_ops_sta_state`): with the link's channel taken the
        // first PHY has both RF paths and is let go, the second held.
        // Linux sends nothing when the station goes and the sharing is
        // one path each again (its only other call is on leaving the
        // power save this driver does not do, `rtw89_leave_lps`), so
        // the second PHY stays held until the next station: the same
        // here.
        if (!std.mem.eql(u8, &want.bssid, &ZERO)) drv.trxProtect(sink);
        try role.sendCam(drv, l, null, role.ROLE_INFO_CHANGE);
        st.bssid_told = true;
    }
    if (!want.assoc or std.mem.eql(u8, &want.bssid, &ZERO)) return;
    if (!st.assoc_done) return assoc(drv, l, want, sink);
    try changed(drv, l, want);
}

/// `rtw89_vif_type_mapping(true)` and `rtw89_core_sta_link_assoc`'s
/// commands for a station: the association's CMAC table, the join
/// information joined, the address CAM entry with the AID, the rates of
/// the firmware's rate adaptation, the frames it sends by itself; then
/// the port as a link's and the channel access parameters.
fn assoc(drv: anytype, l: *role.Link, want: LinkInfo, sink: anytype) !void {
    const band_2g = want.freq != 0 and want.freq < 3000;
    drv.link_state.assoc_begun = true;
    l.net_type = role.NET_TYPE_INFRA;
    l.self_role = role.SELF_ROLE_CLIENT;
    l.sec_ent_mode = role.SEC_NORMAL;
    l.trigger = false;
    l.aid = want.aid & 0xFFF;
    drv.bss = .{ .rates = want.rates, .short_slot = want.short_slot, .beacon_int = want.beacon_int, .dtim_period = want.dtim_period, .band_2g = band_2g };
    var cb: [port.CCTL_G7_LEN]u8 = undefined;
    try drv.sendH2c(port.H2C_CL_MAC_FR_EXCHG, port.H2C_FUNC_MAC_CCTLINFO_UD_G7, assoc_mod.cmacTable(&cb, l.mac_id, l.port, l.aid, band_2g), false, true);
    var jb: [12]u8 = undefined;
    try drv.sendH2c(role.H2C_CL_MAC_MEDIA_RPT, role.H2C_FUNC_MAC_JOININFO, role.joinInfo(&jb, l, false), false, true);
    try role.sendCam(drv, l, null, role.ROLE_CON_DISCONN);
    try sendRa(drv, assoc_mod.raAssoc(l.mac_id, want.rates, band_2g, drv.rssiRaw()));
    try generalPackets(drv, l, sink);
    port.update(&drv.io, l, .{ .beacon_int = want.beacon_int, .dtim_period = want.dtim_period });
    try sendEdca(drv, l, assoc_mod.legacyParams(band_2g, want.rates), want.short_slot, band_2g);
    drv.link_state.assoc_done = true;
    drv.linkChanged(true);
    drv.stats_join.assocs += 1;
}

/// An association that goes on, with what a beacon gave since or the
/// slot time changed (`BSS_CHANGED_ERP_SLOT`'s `rtw89_conf_tx`).
fn changed(drv: anytype, l: *role.Link, want: LinkInfo) !void {
    const b = &drv.bss;
    if (want.beacon_int != b.beacon_int or want.dtim_period != b.dtim_period) {
        b.beacon_int = want.beacon_int;
        b.dtim_period = want.dtim_period;
        port.setBeacon(&drv.io, l, .{ .beacon_int = want.beacon_int, .dtim_period = want.dtim_period });
        drv.stats_join.beacon_updates += 1;
    }
    if (want.short_slot != b.short_slot) {
        try sendEdca(drv, l, assoc_mod.legacyParams(b.band_2g, b.rates), want.short_slot, b.band_2g);
        b.short_slot = want.short_slot;
    }
    // (Told at the next update of the rate adaptation.)
    b.rates = want.rates;
}

/// `rtw89_core_sta_link_disconnect` for a station: unlinked, the frames
/// the firmware sent by itself taken back, the CMAC table, the join
/// information and the address CAM entry told so; then mac80211's
/// channel access parameters of no BSS.
fn disassoc(drv: anytype, l: *role.Link, sink: anytype) !void {
    drv.link_state.assoc_done = false;
    l.net_type = role.NET_TYPE_NO_LINK;
    l.trigger = false;
    releaseGeneralPackets(drv, sink);
    var cb: [port.CCTL_G7_LEN]u8 = undefined;
    try drv.sendH2c(port.H2C_CL_MAC_FR_EXCHG, port.H2C_FUNC_MAC_CCTLINFO_UD_G7, assoc_mod.cmacTable(&cb, l.mac_id, l.port, l.aid, drv.bss.band_2g), false, true);
    var jb: [12]u8 = undefined;
    try drv.sendH2c(role.H2C_CL_MAC_MEDIA_RPT, role.H2C_FUNC_MAC_JOININFO, role.joinInfo(&jb, l, true), false, true);
    try role.sendCam(drv, l, null, role.ROLE_CON_DISCONN);
    l.aid = 0;
    const band_2g = drv.bss.band_2g;
    drv.bss = .{ .band_2g = band_2g };
    try sendEdca(drv, l, assoc_mod.legacyParams(band_2g, 0), false, band_2g);
    drv.link_state.assoc_begun = false;
    drv.linkChanged(false);
    drv.stats_join.disassocs += 1;
}

/// One command of the firmware's rate adaptation.
pub fn sendRa(drv: anytype, ra: assoc_mod.Ra) !void {
    var b: [assoc_mod.RA_LEN]u8 = undefined;
    try drv.sendOutsrc(assoc_mod.H2C_CL_OUTSRC_RA, assoc_mod.H2C_FUNC_OUTSRC_RA_MACIDCFG, assoc_mod.raBody(&b, ra));
    drv.stats_assoc.ra += 1;
}

/// The four access categories' parameters (`rtw89_conf_tx`), in
/// mac80211's order.
pub fn sendEdca(drv: anytype, l: *const role.Link, p: assoc_mod.TxParams, short_slot: bool, band_2g: bool) !void {
    const v = assoc_mod.edcaParam(p, short_slot, band_2g);
    for (assoc_mod.AC_TO_FW) |ac| {
        var b: [assoc_mod.EDCA_LEN]u8 = undefined;
        try drv.sendH2c(assoc_mod.H2C_CL_MAC_FW_OFLD, assoc_mod.H2C_FUNC_USR_EDCA, assoc_mod.edcaBody(&b, l.band, ac, v), false, true);
        drv.stats_assoc.edca += 1;
    }
}

/// `rtw89_fw_h2c_general_pkt`: a PS-Poll, a null frame and a QoS null
/// frame given to the firmware as packets, and which they are. A packet
/// the firmware does not take is told as none, as Linux leaves it.
fn generalPackets(drv: anytype, l: *const role.Link, sink: anytype) !void {
    var poll: [16]u8 = undefined;
    var nul: [26]u8 = undefined;
    var ids: [3]u8 = @splat(assoc_mod.PKT_UND);
    ids[0] = drv.addPacket(assoc_mod.psPoll(&poll, l.mac_addr, l.bssid, l.aid), sink) catch assoc_mod.PKT_UND;
    ids[1] = drv.addPacket(assoc_mod.nullFrame(&nul, l.mac_addr, l.bssid, false), sink) catch assoc_mod.PKT_UND;
    ids[2] = drv.addPacket(assoc_mod.nullFrame(&nul, l.mac_addr, l.bssid, true), sink) catch assoc_mod.PKT_UND;
    drv.general_pkts = ids;
    var b: [assoc_mod.GENERAL_PKT_LEN]u8 = undefined;
    try drv.sendH2c(assoc_mod.H2C_CL_FW_INFO, assoc_mod.H2C_FUNC_MAC_GENERAL_PKT, assoc_mod.generalPktBody(&b, l.mac_id, ids[0], ids[1], ids[2]), false, true);
    drv.stats_assoc.general_pkts += 1;
}

/// `rtw89_fw_release_general_pkt_list_vif`, the firmware told.
fn releaseGeneralPackets(drv: anytype, sink: anytype) void {
    for (&drv.general_pkts) |*id| {
        if (id.* != assoc_mod.PKT_UND) drv.delPacket(id.*, sink);
        id.* = assoc_mod.PKT_UND;
    }
}

/// What joining did, counted.
pub const Stats = struct {
    assocs: u32 = 0,
    disassocs: u32 = 0,
    /// A beacon interval or DTIM period written after the association.
    beacon_updates: u32 = 0,
    /// Changes of the link that did not go through (told to the kernel).
    failed: u32 = 0,
};
