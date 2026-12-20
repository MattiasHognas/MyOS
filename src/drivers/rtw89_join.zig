//! The station joining and leaving a network on the RTL8922AE's firmware,
//! as Linux's `rtw89` tells it when mac80211 tells the driver: the BSSID
//! set or cleared (`rtw89_ops_link_info_changed`'s `BSS_CHANGED_BSSID`:
//! the address CAM entry again), the association
//! (`rtw89_core_sta_link_assoc` with the station's type mapped to a link,
//! then `__rtw89_ops_bss_link_assoc`'s port update) and its end
//! (`rtw89_core_sta_link_disassoc`). The kernel's station layer says
//! which (`WIFI_TX_LINK`), the driver only follows.
//!
//! Linux sends more at an association than is here: the CMAC table of
//! the association (`rtw89_fw_h2c_assoc_cmac_tbl_g7`) and the firmware's
//! rate adaptation (`rtw89_phy_ra_assoc`), which need the AP's rates and
//! capabilities the station layer does not hand the radio; until then
//! data goes at the default table's rate. The role is not made again: a
//! station keeps the role made when it was added.

const std = @import("std");
const role = @import("rtw89_role.zig");
const port = @import("rtw89_port.zig");

/// What the kernel says of the station's network: its BSSID (zero: none),
/// whether it is associated and with which AID, its channel.
pub const LinkInfo = struct {
    bssid: [6]u8 = @splat(0),
    aid: u16 = 0,
    assoc: bool = false,
    freq: u32 = 0,
};

const ZERO: [6]u8 = @splat(0);

/// The station's link brought to `want`, in Linux's order: an association
/// that ended first, then a changed BSSID, then a new association.
/// `sink` is the driver's `poll`'s, for what is heard meanwhile.
pub fn apply(drv: anytype, want: LinkInfo, sink: anytype) !void {
    const l = &drv.link;
    const was_assoc = l.net_type == role.NET_TYPE_INFRA;
    if (was_assoc and (!want.assoc or !std.mem.eql(u8, &want.bssid, &l.bssid))) try disassoc(drv, l);
    if (!std.mem.eql(u8, &want.bssid, &l.bssid)) {
        // The channel and its RF calibration before the first frame to
        // the BSS, as Linux's station add runs `rtw89_chip_rfk_channel`.
        // A frequency of no channel, or one asked for while the firmware
        // scans, is only noted, as the kernel's channel request is.
        if (want.freq != 0) {
            if (drv.setChannelFreq(want.freq, sink)) {
                _ = drv.calibrate(sink);
            } else {
                drv.home_freq = want.freq;
                if (!drv.scanning) drv.freq = want.freq;
            }
        }
        l.bssid = want.bssid;
        try role.sendCam(drv, l, null, role.ROLE_INFO_CHANGE);
    }
    if (want.assoc and l.net_type != role.NET_TYPE_INFRA and !std.mem.eql(u8, &want.bssid, &ZERO)) try assoc(drv, l, want.aid);
}

/// `rtw89_vif_type_mapping(true)` and `rtw89_core_sta_link_assoc`'s
/// commands for a station: the join information joined, the address CAM
/// entry with the AID; then the port as a link's.
fn assoc(drv: anytype, l: *role.Link, aid: u16) !void {
    l.net_type = role.NET_TYPE_INFRA;
    l.self_role = role.SELF_ROLE_CLIENT;
    l.sec_ent_mode = role.SEC_NORMAL;
    l.trigger = false;
    l.aid = aid & 0xFFF;
    var jb: [12]u8 = undefined;
    try drv.sendH2c(role.H2C_CL_MAC_MEDIA_RPT, role.H2C_FUNC_MAC_JOININFO, role.joinInfo(&jb, l, false), false, true);
    try role.sendCam(drv, l, null, role.ROLE_CON_DISCONN);
    port.update(&drv.io, l, .{});
    drv.stats_join.assocs += 1;
}

/// `rtw89_core_sta_link_disassoc` for a station: unlinked, the join
/// information and the address CAM entry told so.
fn disassoc(drv: anytype, l: *role.Link) !void {
    l.net_type = role.NET_TYPE_NO_LINK;
    l.trigger = false;
    var jb: [12]u8 = undefined;
    try drv.sendH2c(role.H2C_CL_MAC_MEDIA_RPT, role.H2C_FUNC_MAC_JOININFO, role.joinInfo(&jb, l, true), false, true);
    try role.sendCam(drv, l, null, role.ROLE_CON_DISCONN);
    l.aid = 0;
    drv.stats_join.disassocs += 1;
}

/// What joining did, counted.
pub const Stats = struct {
    assocs: u32 = 0,
    disassocs: u32 = 0,
};
