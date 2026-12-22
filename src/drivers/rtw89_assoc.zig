//! What the RTL8922AE's firmware is told of the access point a station
//! is associated with, as Linux's `rtw89` tells it for a peer that has
//! 802.11a/b/g's rates only (the kernel's station layer asks for no
//! more): the CMAC table of the association
//! (`rtw89_fw_h2c_assoc_cmac_tbl_g7`), the rates the firmware's rate
//! adaptation may use (`rtw89_phy_ra_assoc`, `rtw89_phy_ra_update` and
//! `rtw89_fw_h2c_ra`), the channel access parameters
//! (`rtw89_fw_h2c_set_edca`, with what mac80211 sets for a BSS without
//! WMM), the frames the firmware sends by itself (`rtw89_fw_h2c_general_pkt`:
//! a PS-Poll and the two null frames), and the transmit and receive
//! paths let go per PHY (`rtw89_fw_h2c_trx_protect`).
//!
//! Each body is built here from plain values, the driver sends them
//! (`rtw89_join.zig`).

const std = @import("std");
const regs = @import("rtw89_regs.zig");
const port = @import("rtw89_port.zig");

const f = regs.field;
const gm = regs.genmask;
const bit = regs.bit;

fn put(out: []u8, i: usize, v: u32) void {
    std.mem.writeInt(u32, out[4 * i ..][0..4], v, .little);
}

/// `enum rtw89_hw_rate`: what retries fall back to.
const HW_RATE_CCK1: u32 = 0x0;
const HW_RATE_OFDM6: u32 = 0x4;

/// The association's CMAC table for `mac_id` on `port_id`
/// (`rtw89_fw_h2c_assoc_cmac_tbl_g7` for a station's access point that
/// is neither HE nor EHT): no rate fallback of RTS and data by the
/// table, the lowest retry rate of RTS (1 Mb/s at 2.4 GHz, else
/// 6 Mb/s), the retry limits of the table not used, the port, no
/// nominal padding, the AID with the uplink bit, and a BSR queue size
/// of the old format. `aid` is 0 once the association has ended.
pub fn cmacTable(out: *[port.CCTL_G7_LEN]u8, mac_id: u8, port_id: u8, aid: u16, band_2g: bool) []u8 {
    @memset(out, 0);
    const w = struct {
        fn at(i: usize) usize {
            return 1 + i;
        }
    }.at;
    const m = struct {
        fn at(i: usize) usize {
            return 17 + i;
        }
    }.at;
    put(out, 0, f(gm(6, 0), mac_id) | bit(7));
    put(out, w(0), bit(25) | bit(26));
    put(out, m(0), bit(25) | bit(26));
    put(out, w(1), f(gm(31, 28), if (band_2g) HW_RATE_CCK1 else HW_RATE_OFDM6));
    put(out, m(1), gm(31, 28));
    put(out, m(2), bit(6));
    put(out, m(3), bit(30));
    put(out, w(4), f(gm(2, 0), port_id));
    put(out, m(4), gm(2, 0));
    put(out, m(5), gm(9, 0));
    put(out, w(6), f(gm(11, 0), aid) | bit(31));
    put(out, m(6), gm(11, 0) | bit(31));
    put(out, m(8), bit(1));
    return out;
}

// Rate adaptation.

pub const H2C_CL_OUTSRC_RA: u32 = 0x1;
pub const H2C_FUNC_OUTSRC_RA_MACIDCFG: u32 = 0x0;
/// `struct rtw89_h2c_ra_v1`.
pub const RA_LEN = 24;

/// `enum rtw89_ra_mode`.
pub const RA_MODE_CCK: u8 = 1;
pub const RA_MODE_OFDM: u8 = 2;

const RA_MASK_CCK: u64 = 0x00F;
const RA_MASK_OFDM: u64 = 0xFF0;
const RA_MASK_SUBCCK: u64 = 0x5;

/// What the firmware's rate adaptation is told of a peer
/// (`struct rtw89_ra_info`, the parts a legacy peer sets).
pub const Ra = struct {
    mode: u8 = 0,
    mac_id: u8 = 0,
    mask: u64 = 0,
    /// `enum rtw89_band`.
    band: u8 = 0,
    init_rate_lv: u8 = 0,
    upd_all: bool = false,
    upd_mask: bool = false,
};

/// `rtw89_phy_ra_mask_rssi` with its state 0: the lowest rates taken
/// away as the signal (`rssi`, in half dB above -110 dBm) is stronger.
pub fn raMaskRssi(rssi: u8) u64 {
    const floor = [_]u8{ 30, 44, 48, 52, 56, 60, 100 };
    const db = rssi >> 1;
    var lv: usize = 0;
    for (floor, 0..) |t, i| {
        // (`RA_FLOOR_UP_GAP`.)
        if (db < t + 3) {
            lv = i;
            break;
        }
    }
    return switch (lv) {
        0 => 0xffff_ffff_ffff_ffff,
        1 => 0xffff_ffff_ffff_fff0,
        2 => 0xffff_ffff_ffff_efe0,
        3 => 0xffff_ffff_ffff_cfc0,
        4 => 0xffff_ffff_ffff_8f80,
        else => 0xffff_ffff_ffff_0f00,
    };
}

/// `rtw89_phy_ra_sta_update` for a peer with the rates `rates` (bits 0
/// to 3: 1, 2, 5.5, 11 Mb/s; 4 to 11: 6 to 54 Mb/s) on a 2.4 or 5 GHz
/// channel, heard with `rssi` (half dB above -110 dBm, the running
/// mean; 0: not heard yet).
pub fn raOf(mac_id: u8, rates: u16, band_2g: bool, rssi: u8) Ra {
    var mask: u64 = rates & (RA_MASK_CCK | RA_MASK_OFDM);
    var mode: u8 = 0;
    if (band_2g) {
        if (mask & RA_MASK_CCK != 0) mode |= RA_MODE_CCK;
        if (mask & RA_MASK_OFDM != 0) mode |= RA_MODE_OFDM;
    } else {
        // (mac80211 has no CCK rates at 5 GHz: its rates are shifted up.)
        mask &= RA_MASK_OFDM;
        mode |= RA_MODE_OFDM;
    }
    const bak = mask;
    if (mode & RA_MODE_OFDM != 0) mask &= RA_MASK_OFDM | RA_MASK_SUBCCK;
    if (mode != RA_MODE_CCK) mask &= raMaskRssi(rssi);
    // `rtw89_phy_ra_mask_recover`: never no rate at all.
    if (mask == 0) mask = bak;
    return .{ .mode = mode, .mac_id = mac_id, .mask = mask, .band = if (band_2g) 0 else 1 };
}

/// `rtw89_phy_ra_assoc`'s additions: where the firmware starts from by
/// the signal, and everything taken anew.
pub fn raAssoc(mac_id: u8, rates: u16, band_2g: bool, rssi: u8) Ra {
    var ra = raOf(mac_id, rates, band_2g, rssi);
    const db = rssi >> 1;
    ra.init_rate_lv = if (db > 40) 1 else if (db > 20) 2 else if (db > 1) 3 else 0;
    ra.upd_all = true;
    return ra;
}

/// `rtw89_phy_ra_update_sta_link` with the rates changed, as the
/// driver's watch sends it every two seconds.
pub fn raUpdate(mac_id: u8, rates: u16, band_2g: bool, rssi: u8) Ra {
    var ra = raOf(mac_id, rates, band_2g, rssi);
    ra.upd_mask = true;
    return ra;
}

/// `rtw89_fw_h2c_ra`'s body for a BE chip: 20 MHz, one spatial stream.
pub fn raBody(out: *[RA_LEN]u8, ra: Ra) []u8 {
    @memset(out, 0);
    var w0 = f(gm(5, 1), ra.mode) | f(gm(15, 8), ra.mac_id) | f(gm(19, 18), ra.init_rate_lv);
    if (ra.upd_all) w0 |= bit(20);
    if (ra.upd_mask) w0 |= bit(31);
    put(out, 0, w0);
    put(out, 1, @truncate(ra.mask));
    put(out, 2, @as(u32, @truncate(ra.mask >> 32)) & gm(30, 0));
    put(out, 3, f(gm(30, 29), ra.band));
    put(out, 4, f(gm(6, 0), ra.mode));
    return out;
}

// Channel access.

pub const H2C_CL_MAC_FW_OFLD: u32 = 0x9;
pub const H2C_FUNC_USR_EDCA: u32 = 0xF;
/// `H2C_EDCA_LEN`: the two words set and a third left zero.
pub const EDCA_LEN = 12;

/// mac80211's access categories in its order (VO, VI, BE, BK) as the
/// firmware numbers them (`ac_to_fw_idx`).
pub const AC_TO_FW = [4]u8{ 3, 2, 0, 1 };

/// One access category's parameters as mac80211 hands them.
pub const TxParams = struct {
    cw_min: u16,
    cw_max: u16 = 1023,
    aifsn: u8 = 2,
    txop: u16 = 0,
};

/// What mac80211 sets for every access category of a BSS without WMM
/// (`ieee80211_set_wmm_default` with `enable_qos` false): the contention
/// window of 802.11b where the BSS has none of 802.11g's rates at
/// 2.4 GHz, else 802.11a/g's.
pub fn legacyParams(band_2g: bool, rates: u16) TxParams {
    const only_b = band_2g and rates & RA_MASK_OFDM == 0;
    return .{ .cw_min = if (only_b) 31 else 15 };
}

/// `____rtw89_conf_tx_edca`'s value: the TXOP limit, the two windows as
/// exponents, and the AIFS in microseconds (`rtw89_aifsn_to_aifs`).
pub fn edcaParam(p: TxParams, short_slot: bool, band_2g: bool) u32 {
    const slot: u32 = if (short_slot) 9 else 20;
    const sifs: u32 = if (band_2g) 10 else 16;
    const aifs = @as(u32, p.aifsn) * slot + sifs;
    const ecw_max: u32 = std.math.log2_int(u32, @as(u32, p.cw_max) + 1);
    const ecw_min: u32 = std.math.log2_int(u32, @as(u32, p.cw_min) + 1);
    return f(gm(26, 16), p.txop) | f(gm(15, 12), ecw_max) | f(gm(11, 8), ecw_min) | f(gm(7, 0), aifs & 0xFF);
}

/// `rtw89_fw_h2c_set_edca`'s body: the firmware's access category `ac`
/// on `band`, its value.
pub fn edcaBody(out: *[EDCA_LEN]u8, band: u8, ac: u8, param: u32) []u8 {
    put(out, 0, f(bit(3), band) | f(gm(6, 5), ac));
    put(out, 1, param);
    put(out, 2, 0);
    return out;
}

// The transmit and receive paths of a PHY.

pub const H2C_FUNC_TRX_PROTECT: u32 = 0x34;
/// `struct rtw89_h2c_trx_protect`: c0, c1, w0, m0, w1, m1.
pub const TRX_PROTECT_LEN = 24;

/// `rtw89_fw_h2c_trx_protect`'s body for PHY `phy`: reception, the PPDU
/// status, every transmit queue, channel information and DFS on or off.
pub fn trxProtectBody(out: *[TRX_PROTECT_LEN]u8, phy: u8, enable: bool) []u8 {
    const en: u32 = @intFromBool(enable);
    put(out, 0, f(gm(2, 0), @as(u32, 1) << @intCast(phy)));
    put(out, 1, en | en << 4 | bit(16) | bit(20));
    put(out, 2, if (enable) gm(19, 0) else 0);
    put(out, 3, gm(19, 0));
    put(out, 4, en | en << 1);
    put(out, 5, bit(0) | bit(1));
    return out;
}

// The frames the firmware sends by itself.

pub const H2C_CL_FW_INFO: u32 = 0x0;
pub const H2C_FUNC_MAC_GENERAL_PKT: u32 = 0x1;
/// `H2C_GENERAL_PKT_LEN`: a word and a half.
pub const GENERAL_PKT_LEN = 6;
/// `H2C_GENERAL_PKT_ID_UND`: no such packet.
pub const PKT_UND: u8 = 0xFF;

/// `rtw89_fw_h2c_general_pkt`'s body: the packets (as given to the
/// firmware by `H2C_FUNC_PACKET_OFLD`) that are the PS-Poll, the null
/// frame and the QoS null frame of `mac_id`.
pub fn generalPktBody(out: *[GENERAL_PKT_LEN]u8, mac_id: u8, ps_poll: u8, null_id: u8, qos_null: u8) []u8 {
    put(out, 0, @as(u32, mac_id) | f(gm(15, 8), PKT_UND) | f(gm(23, 16), ps_poll) | f(gm(31, 24), null_id));
    out[4] = qos_null;
    out[5] = PKT_UND;
    return out;
}

/// A PS-Poll of the station `own` with `aid` to `bssid`
/// (`ieee80211_pspoll_get`).
pub fn psPoll(out: *[16]u8, own: [6]u8, bssid: [6]u8, aid: u16) []u8 {
    out[0] = 0xA4;
    out[1] = 0;
    std.mem.writeInt(u16, out[2..4], aid | 0xC000, .little);
    @memcpy(out[4..10], &bssid);
    @memcpy(out[10..16], &own);
    return out;
}

/// A null frame to the access point, QoS (TID 7) or not
/// (`ieee80211_nullfunc_get`).
pub fn nullFrame(out: *[26]u8, own: [6]u8, bssid: [6]u8, qos: bool) []u8 {
    @memset(out, 0);
    out[0] = if (qos) 0xC8 else 0x48;
    out[1] = 0x01;
    @memcpy(out[4..10], &bssid);
    @memcpy(out[10..16], &own);
    @memcpy(out[16..22], &bssid);
    if (!qos) return out[0..24];
    out[24] = 7;
    return out;
}

/// What was told, counted.
pub const Stats = struct {
    ra: u32 = 0,
    edca: u32 = 0,
    trx_protect: u32 = 0,
    /// The firmware gave no answer to a path's command (Linux only
    /// notes it).
    trx_protect_unanswered: u32 = 0,
    general_pkts: u32 = 0,
};
