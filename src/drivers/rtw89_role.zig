//! The station the RTL8922AE's firmware scans and joins for: its role and
//! MAC ID, and its entries in the address and BSSID CAMs, told to the
//! firmware by the commands Linux's `rtw89` sends when mac80211 adds a
//! station interface (`rtw89_mac_vif_init` in `mac.c`): the MAC ID let go
//! of (`rtw89_fw_h2c_macid_pause`), the role made
//! (`rtw89_fw_h2c_role_maintain`), its join information while it is not
//! joined (`rtw89_fw_h2c_join_info`), and its address CAM entry
//! (`rtw89_fw_h2c_cam`, with the BSSID CAM's in the same command). Their
//! layouts follow the firmware's version (`features`), as Linux's
//! feature table for the RTL8922A gives them.
//!
//! One station: MAC ID 0, port 0, the first band and PHY, address CAM
//! and BSSID CAM entry 0, as Linux gives the first interface. Its port's
//! registers and the firmware's default CMAC and DMAC tables for it are
//! `rtw89_port.zig`'s.

const std = @import("std");
const regs = @import("rtw89_regs.zig");
const fw = @import("rtw89_fw.zig");
const scan = @import("rtw89_scan.zig");
const port = @import("rtw89_port.zig");

pub const H2C_CL_MAC_MEDIA_RPT: u32 = 0x8;
pub const H2C_FUNC_MAC_JOININFO: u32 = 0x0;
pub const H2C_FUNC_MAC_FWROLE_MAINTAIN: u32 = 0x4;
pub const H2C_CL_MAC_ADDR_CAM_UPDATE: u32 = 0x6;
pub const H2C_FUNC_MAC_ADDR_CAM_UPD: u32 = 0x0;
pub const H2C_CL_MAC_FW_OFLD: u32 = 0x9;
pub const H2C_FUNC_MAC_MACID_PAUSE: u32 = 0x8;
pub const H2C_FUNC_MAC_MACID_PAUSE_SLEEP: u32 = 0x28;

/// `enum rtw89_upd_mode`.
pub const ROLE_CREATE: u8 = 0;
pub const ROLE_REMOVE: u8 = 1;
pub const ROLE_INFO_CHANGE: u8 = 3;
pub const ROLE_CON_DISCONN: u8 = 4;
/// `enum rtw89_self_role`, `enum rtw89_wifi_role`, `enum rtw89_net_type`.
pub const SELF_ROLE_CLIENT: u8 = 0;
pub const WIFI_ROLE_STATION: u8 = 1;
pub const NET_TYPE_NO_LINK: u8 = 0;
pub const NET_TYPE_INFRA: u8 = 2;
/// `enum rtw89_fw_sta_type`.
pub const FW_N_AC_STA: u8 = 0;
pub const FW_AX_STA: u8 = 1;
pub const FW_BE_STA: u8 = 2;
/// `enum rtw89_addr_cam_sec_mode`.
pub const SEC_NONE: u8 = 0;
pub const SEC_ALL_UNI: u8 = 1;
pub const SEC_NORMAL: u8 = 2;
pub const SEC_4GROUP: u8 = 3;

/// The security entries an address CAM entry has (`RTW89_SEC_CAM_IN_ADDR_CAM`).
pub const SEC_IN_ADDR_CAM = 7;
/// The sizes of an entry (`ADDR_CAM_ENT_SHORT_SIZE`, `BSSID_CAM_ENT_SIZE`)
/// and the BSSID's bytes matched (`RTW89_BSSID_MATCH_ALL`).
const ADDR_CAM_ENT_SHORT_SIZE: u32 = 0x20;
const BSSID_CAM_ENT_SIZE: u32 = 0x08;
const BSSID_MATCH_ALL: u32 = 0x3F;
/// `IEEE80211_EML_CAP_EML_PADDING_DELAY_256US`, `_EMLSR_TRANSITION_DELAY_256US`.
const EML_PADDING_DELAY_256US: u32 = 4;
const EMLSR_TRANSITION_DELAY_256US: u32 = 5;
const JOININFO_MLO_MODE_MLSR: u32 = 1;

/// What a firmware's commands for a station look like (`RTW89_FW_FEATURE_*`).
pub const Features = struct {
    /// The address CAM command without its update mode (`ADDR_CAM_V0`).
    addr_cam_v0: bool,
    /// MAC IDs paused and put to sleep together (`MACID_PAUSE_SLEEP`).
    macid_pause_sleep: bool,
};

/// The layouts a firmware of version `v` takes (`fw.c`'s table for the
/// RTL8922A: `ADDR_CAM_V0` below 0.35.84.0, `MACID_PAUSE_SLEEP` from
/// 0.34.11.0).
pub fn features(v: fw.Version) Features {
    return .{
        .addr_cam_v0 = v.major == 0 and !scan.atLeast(v, 35, 84, 0),
        .macid_pause_sleep = v.major != 0 or scan.atLeast(v, 34, 11, 0),
    };
}

/// The station as the firmware is told of it (`struct rtw89_vif_link`,
/// with its address and BSSID CAM entries).
pub const Link = struct {
    mac_id: u8 = 0,
    port: u8 = 0,
    /// The band (`mac_idx`) and PHY it is on.
    band: u8 = 0,
    phy: u8 = 0,
    wifi_role: u8 = WIFI_ROLE_STATION,
    self_role: u8 = SELF_ROLE_CLIENT,
    net_type: u8 = NET_TYPE_NO_LINK,
    wmm: u8 = 0,
    trigger: bool = false,
    sta_type: u8 = FW_N_AC_STA,
    aid: u16 = 0,
    mac_addr: [6]u8 = @splat(0),
    bssid: [6]u8 = @splat(0),
    /// Its entries in the CAMs, while it has them.
    addr_cam_idx: u8 = 0,
    bssid_cam_idx: u8 = 0,
    cam_valid: bool = false,
    /// The address CAM entry's security part: how its seven entries are
    /// used, which are in use, each's key id and security CAM entry.
    sec_ent_mode: u8 = SEC_NORMAL,
    sec_map: u8 = 0,
    sec_keyid: [SEC_IN_ADDR_CAM]u8 = @splat(0),
    sec_ent: [SEC_IN_ADDR_CAM]u8 = @splat(0),
};

fn put(out: []u8, i: usize, v: u32) void {
    std.mem.writeInt(u32, out[4 * i ..][0..4], v, .little);
}

const f = regs.field;
const gm = regs.genmask;

/// `rtw89_fw_h2c_role_maintain`'s body.
pub fn roleMaintain(out: *[4]u8, l: *const Link, upd_mode: u8) []u8 {
    put(out, 0, f(gm(7, 0), l.mac_id) | f(gm(9, 8), l.self_role) | f(gm(12, 10), upd_mode) |
        f(gm(16, 13), l.wifi_role) | f(gm(18, 17), l.band) | f(gm(21, 19), l.port));
    return out;
}

/// `rtw89_fw_h2c_join_info`'s body in its BE form (`struct rtw89_h2c_join_v1`):
/// `dis_conn` while not joined. One link, not MLD: its own main MAC ID,
/// awake at the start.
pub fn joinInfo(out: *[12]u8, l: *const Link, dis_conn: bool) []u8 {
    put(out, 0, f(gm(7, 0), l.mac_id) | f(regs.bit(8), @intFromBool(dis_conn)) | f(regs.bit(9), l.band) |
        f(gm(11, 10), l.wmm) | f(regs.bit(12), @intFromBool(l.trigger)) | f(gm(23, 21), l.port) |
        f(gm(25, 24), l.net_type) | f(gm(29, 26), l.wifi_role) | f(gm(31, 30), l.self_role));
    put(out, 1, f(gm(2, 0), l.sta_type) | f(gm(11, 4), l.mac_id) | f(regs.bit(12), JOININFO_MLO_MODE_MLSR) |
        f(gm(18, 16), EML_PADDING_DELAY_256US) | f(gm(21, 19), EMLSR_TRANSITION_DELAY_256US));
    put(out, 2, 0);
    return out;
}

/// The address CAM command's longest body (`struct rtw89_h2c_addr_cam`).
pub const ADDR_CAM_MAX = 64;

fn hash(a: [6]u8) u32 {
    var h: u8 = 0;
    for (a) |b| h ^= b;
    return h;
}

/// `rtw89_fw_h2c_cam`'s body for the station (no peer: the peer address
/// is its BSSID), sent from `sma` (a scan's address, else its own):
/// `rtw89_cam_fill_addr_cam_info` (`addrcam_ver` 0) and
/// `rtw89_cam_fill_bssid_cam_info`, and the update mode where the
/// firmware takes it.
pub fn addrCam(out: *[ADDR_CAM_MAX]u8, l: *const Link, sma_opt: ?[6]u8, upd_mode: u8, ft: Features) []u8 {
    @memset(out, 0);
    const sma = sma_opt orelse l.mac_addr;
    const tma = l.bssid;
    const valid: u32 = @intFromBool(l.cam_valid);
    put(out, 1, f(gm(7, 0), l.addr_cam_idx) | f(gm(23, 16), ADDR_CAM_ENT_SHORT_SIZE));
    put(out, 2, valid | f(gm(2, 1), l.net_type) | f(regs.bit(7), l.phy) |
        f(gm(23, 16), hash(sma)) | f(gm(31, 24), hash(tma)));
    put(out, 3, f(gm(5, 0), l.bssid_cam_idx));
    put(out, 4, std.mem.readInt(u32, sma[0..4], .little));
    put(out, 5, @as(u32, sma[4]) | @as(u32, sma[5]) << 8 | @as(u32, tma[0]) << 16 | @as(u32, tma[1]) << 24);
    put(out, 6, std.mem.readInt(u32, tma[2..6], .little));
    put(out, 8, f(gm(7, 0), l.mac_id) | f(gm(10, 8), l.port) | f(gm(13, 11), l.port) |
        f(regs.bit(14), @intFromBool(l.trigger)));
    var w9: u32 = f(gm(17, 16), l.sec_ent_mode);
    if (l.net_type == NET_TYPE_INFRA) w9 |= f(gm(11, 0), l.aid & 0xFFF);
    inline for (0..SEC_IN_ADDR_CAM) |i| w9 |= f(gm(19 + 2 * i, 18 + 2 * i), l.sec_keyid[i]);
    put(out, 9, w9);
    put(out, 10, @as(u32, l.sec_map) | @as(u32, l.sec_ent[0]) << 8 | @as(u32, l.sec_ent[1]) << 16 | @as(u32, l.sec_ent[2]) << 24);
    put(out, 11, std.mem.readInt(u32, l.sec_ent[3..7], .little));
    put(out, 12, f(gm(7, 0), l.bssid_cam_idx) | f(gm(23, 16), BSSID_CAM_ENT_SIZE));
    put(out, 13, valid | f(regs.bit(1), l.phy) | f(gm(7, 2), BSSID_MATCH_ALL) |
        @as(u32, l.bssid[0]) << 16 | @as(u32, l.bssid[1]) << 24);
    put(out, 14, std.mem.readInt(u32, l.bssid[2..6], .little));
    if (ft.addr_cam_v0) return out[0..60];
    put(out, 15, f(gm(2, 0), upd_mode));
    return out[0..64];
}

/// The MAC ID command's longest body (`struct rtw89_fw_macid_pause_sleep_grp`).
pub const MACID_PAUSE_MAX = 256;

/// `rtw89_fw_h2c_macid_pause` for `mac_id`: its function and body.
pub fn macidPause(out: *[MACID_PAUSE_MAX]u8, mac_id: u8, pause: bool, ft: Features) struct { func: u32, body: []u8 } {
    @memset(out, 0);
    const grp: usize = mac_id >> 5;
    const set = @as(u32, 1) << @intCast(mac_id & 31);
    if (ft.macid_pause_sleep) {
        // n[0]: pause, pause mask, sleep, sleep mask: four groups each.
        put(out, 4 + grp, set);
        put(out, 12 + grp, set);
        if (pause) {
            put(out, grp, set);
            put(out, 8 + grp, set);
        }
        return .{ .func = H2C_FUNC_MAC_MACID_PAUSE_SLEEP, .body = out[0..256] };
    }
    put(out, 4 + grp, set);
    if (pause) put(out, grp, set);
    return .{ .func = H2C_FUNC_MAC_MACID_PAUSE, .body = out[0..32] };
}

/// The station made on the firmware (`rtw89_mac_vif_init`): its port,
/// its MAC ID let go of, its role, its join information unjoined, its
/// CAM entries, its default CMAC and DMAC tables. `drv` sends the
/// commands (`sendH2c`) with the acknowledgements Linux asks for.
pub fn add(drv: anytype, l: *Link, mac_addr: [6]u8) !void {
    const ft = drv.role_features;
    l.* = .{ .mac_addr = mac_addr };
    port.update(&drv.io, l, .{});
    var pb: [MACID_PAUSE_MAX]u8 = undefined;
    const p = macidPause(&pb, l.mac_id, false, ft);
    try drv.sendH2c(H2C_CL_MAC_FW_OFLD, p.func, p.body, true, false);
    var rb: [4]u8 = undefined;
    try drv.sendH2c(H2C_CL_MAC_MEDIA_RPT, H2C_FUNC_MAC_FWROLE_MAINTAIN, roleMaintain(&rb, l, ROLE_CREATE), false, true);
    var jb: [12]u8 = undefined;
    try drv.sendH2c(H2C_CL_MAC_MEDIA_RPT, H2C_FUNC_MAC_JOININFO, joinInfo(&jb, l, true), false, true);
    l.cam_valid = true;
    try sendCam(drv, l, null, ROLE_CREATE);
    try port.sendDefaultTables(drv, l);
}

/// The station taken off the firmware (`rtw89_mac_vif_deinit`): its role
/// removed, its CAM entries let go of.
pub fn remove(drv: anytype, l: *Link) !void {
    var rb: [4]u8 = undefined;
    try drv.sendH2c(H2C_CL_MAC_MEDIA_RPT, H2C_FUNC_MAC_FWROLE_MAINTAIN, roleMaintain(&rb, l, ROLE_REMOVE), false, true);
    l.cam_valid = false;
    try sendCam(drv, l, null, ROLE_REMOVE);
}

/// The station's address CAM entry sent (`rtw89_fw_h2c_cam`).
pub fn sendCam(drv: anytype, l: *const Link, sma: ?[6]u8, upd_mode: u8) !void {
    var b: [ADDR_CAM_MAX]u8 = undefined;
    try drv.sendH2c(H2C_CL_MAC_ADDR_CAM_UPDATE, H2C_FUNC_MAC_ADDR_CAM_UPD, addrCam(&b, l, sma, upd_mode, drv.role_features), false, true);
}
