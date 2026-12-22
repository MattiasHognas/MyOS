//! The station's port and its entries in the firmware's tables, as Linux's
//! `rtw89` sets them for a BE chip: the port's registers
//! (`rtw89_mac_port_update` in `mac.c`, at `rtw89_port_base_be`'s
//! registers), and the default CMAC and DMAC tables of its MAC ID
//! (`rtw89_fw_h2c_default_cmac_tbl_g7`, `rtw89_fw_h2c_default_dmac_tbl_v2`
//! in `fw.c`), which `rtw89_mac_vif_init` sends after the address CAM.
//!
//! A station has no beacons of its own to send: its port listens (the
//! BSSID filter and the TSF taken from the AP's beacons once it is
//! joined), its beacon interval the default until it is joined (the
//! station layer does not hand the radio the AP's).

const std = @import("std");
const regs = @import("rtw89_regs.zig");
const role = @import("rtw89_role.zig");

const bit = regs.bit;
const gm = regs.genmask;

/// Port 0's registers (`rtw89_port_base_be`).
pub const PORT_CFG_P0: u32 = 0x10400;
pub const TBTT_PROHIB_P0: u32 = 0x10404;
pub const BCN_AREA_P0: u32 = 0x10408;
pub const BCNERLYINT_CFG_P0: u32 = 0x1040C;
pub const TBTTERLYINT_CFG_P0: u32 = 0x1040E;
pub const TBTT_AGG_P0: u32 = 0x10412;
pub const BCN_SPACE_CFG_P0: u32 = 0x10414;
pub const DTIM_CTRL_P0: u32 = 0x10426;
pub const BCN_CNT_TMR_P0: u32 = 0x10434;
pub const WMTX_MOREDATA_TSFT_STMP_CTL: u32 = 0x10E08;
pub const PTCL_BSS_COLOR_0: u32 = 0x108A0;
pub const MBSSID_CTRL: u32 = 0x10568;
pub const MBSSID_DROP_0: u32 = 0x1083C;
pub const BCN_PSR_RPT_P0: u32 = 0x11484;
pub const P0MB_HGQ_WINDOW_CFG_0: u32 = 0x10590;

/// The port's configuration bits (`B_AX_*`, the same on a BE chip).
pub const RXBCN_RPT_EN = bit(0);
pub const TXBCN_RPT_EN = bit(1);
pub const PORT_FUNC_EN = bit(2);
pub const TSF_UDT_EN = bit(3);
pub const RX_BSSID_FIT_EN = bit(4);
pub const TSFTR_RST = bit(5);
pub const NET_TYPE_MASK = gm(11, 10);
pub const BCNTX_EN = bit(12);
pub const TBTT_PROHIB_EN = bit(13);
pub const BRK_SETUP = bit(16);
const BCN_SPACE_MASK = gm(15, 0);
const UPD_HGQMD = bit(1);
const UPD_TIMIE = bit(0);
const DTIM_NUM_MASK = gm(15, 8);
const TBTT_SETUP_MASK = gm(7, 0);
const TBTT_HOLD_MASK = gm(27, 16);
const BCN_MSK_AREA_MASK = gm(27, 16);
const TBTTERLY_MASK = gm(11, 0);
const TBTT_AGG_NUM_MASK = gm(15, 8);
const BSS_COLOR_P0_MASK = gm(5, 0);
const P0MB_ALL_MASK = gm(23, 1);
const PORT_DROP_4_0_MASK = gm(20, 16);
const BCNERLY_MASK = gm(11, 0);
const BCAID_P0_MASK = gm(10, 0);

/// Linux's defaults (`BCN_INTERVAL`, `BCN_ERLY_DEF`, ...), in TUs or the
/// registers' own units.
pub const BCN_INTERVAL = 100;
const BCN_ERLY_DEF = 160;
const BCN_SETUP_DEF = 2;
const BCN_HOLD_DEF = 200;
const BCN_MASK_DEF = 0;
const TBTT_ERLY_DEF = 5;
const TBTT_AGG_DEF = 1;
const BCN_ERLY_SET_DLY_US = 10 * 2;

/// What the port is set from beyond the station's link: the BSS's beacon
/// interval and DTIM period (0: not known), its BSS colour.
pub const Bss = struct {
    beacon_int: u16 = 0,
    dtim_period: u8 = 0,
    bss_color: u8 = 0,
};

/// A register of the link's band (`rtw89_mac_reg_by_idx`).
fn byBand(l: *const role.Link, off: u32) u32 {
    return off + @as(u32, l.band) * regs.CMAC1_OFFSET;
}

/// `rtw89_mac_port_update` for port 0 of a station (no AP's beacons to
/// drop, no other port to keep the TSF of).
pub fn update(io: anytype, l: *const role.Link, bss: Bss) void {
    const cfg = byBand(l, PORT_CFG_P0);
    const infra = l.net_type == role.NET_TYPE_INFRA;
    const bcn_int: u32 = if (bss.beacon_int != 0) bss.beacon_int else BCN_INTERVAL;

    // `func_sw`: a port already on is stopped first, after a beacon
    // interval, and its TSF reset.
    if (io.r32(cfg) & PORT_FUNC_EN != 0) {
        io.delayUs((@as(u64, bss.beacon_int) + 1) * 1000);
        io.clr32(cfg, PORT_FUNC_EN | BRK_SETUP);
        io.set32(cfg, TSFTR_RST);
        io.w32(byBand(l, BCN_CNT_TMR_P0), 0);
    }
    io.clr32(cfg, TXBCN_RPT_EN);
    io.clr32(cfg, RXBCN_RPT_EN);
    io.mask32(cfg, NET_TYPE_MASK, l.net_type);
    // `bcn_prct`: on with any link.
    if (l.net_type != role.NET_TYPE_NO_LINK) io.set32(cfg, TBTT_PROHIB_EN | BRK_SETUP) else io.clr32(cfg, TBTT_PROHIB_EN | BRK_SETUP);
    // `rx_sw` and `rx_sync_by_nettype`: the BSSID filter and the TSF's
    // update from beacons, joined.
    if (infra) io.set32(cfg, RX_BSSID_FIT_EN) else io.clr32(cfg, RX_BSSID_FIT_EN);
    if (infra) io.set32(cfg, TSF_UDT_EN) else io.clr32(cfg, TSF_UDT_EN);
    // `tx_sw_by_nettype`: a station sends no beacons.
    io.clr32(cfg, BCNTX_EN);
    io.mask32(byBand(l, BCN_SPACE_CFG_P0), BCN_SPACE_MASK, bcn_int);
    // `hiq_win`: no high queue window for a station.
    io.w8(byBand(l, P0MB_HGQ_WINDOW_CFG_0), 0);
    // `hiq_dtim`.
    io.set8(byBand(l, WMTX_MOREDATA_TSFT_STMP_CTL), UPD_HGQMD | UPD_TIMIE);
    io.mask16(byBand(l, DTIM_CTRL_P0), DTIM_NUM_MASK, bss.dtim_period);
    // `hiq_drop`: port 0's drop bits cleared.
    const drop = byBand(l, MBSSID_DROP_0);
    io.w32(drop, io.r32(drop) & ~regs.field(PORT_DROP_4_0_MASK, 1) & ~bit(0));
    io.mask32(byBand(l, TBTT_PROHIB_P0), TBTT_SETUP_MASK, BCN_SETUP_DEF);
    io.mask32(byBand(l, TBTT_PROHIB_P0), TBTT_HOLD_MASK, BCN_HOLD_DEF);
    io.mask32(byBand(l, BCN_AREA_P0), BCN_MSK_AREA_MASK, BCN_MASK_DEF);
    io.mask16(byBand(l, TBTTERLYINT_CFG_P0), TBTTERLY_MASK, TBTT_ERLY_DEF);
    io.mask16(byBand(l, TBTT_AGG_P0), TBTT_AGG_NUM_MASK, TBTT_AGG_DEF);
    io.mask32(byBand(l, PTCL_BSS_COLOR_0), BSS_COLOR_P0_MASK, bss.bss_color);
    // `mbssid`: port 0's multiple BSSIDs off.
    io.clr32(byBand(l, MBSSID_CTRL), P0MB_ALL_MASK);
    io.set32(cfg, PORT_FUNC_EN);
    // (`tsf_resync_all`: only with APs of its own.)
    io.delayUs(BCN_ERLY_SET_DLY_US);
    io.mask32(byBand(l, BCNERLYINT_CFG_P0), BCNERLY_MASK, BCN_ERLY_DEF);
    // `bcn_psr_rpt`: a transmitted BSSID's index, 0.
    io.mask32(byBand(l, BCN_PSR_RPT_P0), BCAID_P0_MASK, 0);
}

/// The port's TSF taken from the access point's beacons or not
/// (`rtw89_mac_port_cfg_rx_sync`): off while a scan hears other
/// networks' beacons.
pub fn rxSync(io: anytype, l: *const role.Link, on: bool) void {
    const cfg = byBand(l, PORT_CFG_P0);
    if (on) io.set32(cfg, TSF_UDT_EN) else io.clr32(cfg, TSF_UDT_EN);
}

/// The BSS's beacon interval and DTIM period written alone, when a
/// beacon gave them after the association (the fields
/// `rtw89_mac_port_cfg_bcn_intv` and `rtw89_mac_port_cfg_hiq_dtim`
/// write). Linux has both from mac80211 at the association; the kernel's
/// station layer learns them from the first beacons after it.
pub fn setBeacon(io: anytype, l: *const role.Link, bss: Bss) void {
    if (bss.beacon_int != 0) io.mask32(byBand(l, BCN_SPACE_CFG_P0), BCN_SPACE_MASK, bss.beacon_int);
    if (bss.dtim_period != 0) io.mask16(byBand(l, DTIM_CTRL_P0), DTIM_NUM_MASK, bss.dtim_period);
}

pub const H2C_CL_MAC_FR_EXCHG: u32 = 0x5;
pub const H2C_FUNC_MAC_DCTLINFO_UD_V2: u32 = 0xc;
pub const H2C_FUNC_MAC_CCTLINFO_UD_G7: u32 = 0x11;

/// `struct rtw89_h2c_cctlinfo_ud_g7`: c0, w0 to w15, m0 to m15.
pub const CCTL_G7_LEN = 33 * 4;
/// `struct rtw89_h2c_dctlinfo_ud_v2`, the same shape.
pub const DCTL_V2_LEN = 33 * 4;

fn put(out: []u8, i: usize, v: u32) void {
    std.mem.writeInt(u32, out[4 * i ..][0..4], v, .little);
}
fn w(i: usize) usize {
    return 1 + i;
}
fn m(i: usize) usize {
    return 17 + i;
}

const f = regs.field;

/// `rtw89_fw_h2c_default_cmac_tbl_g7`'s body for `mac_id`: OFDM 6 for
/// data, its retries and RTS, the nominal padding, the response rate;
/// no management report (`tx_rpt_enabled` is USB's).
pub fn defaultCmac(out: *[CCTL_G7_LEN]u8, mac_id: u8) []u8 {
    @memset(out, 0);
    put(out, 0, f(gm(6, 0), mac_id) | bit(7));
    put(out, w(0), f(gm(11, 0), 4));
    put(out, m(0), gm(31, 20) | gm(18, 0));
    put(out, w(1), f(gm(11, 0), 4) | f(gm(27, 16), 0xa) | f(gm(31, 28), 4));
    put(out, m(1), 0xFFFF_FFFF);
    put(out, m(2), 0xFFFF_FFFF);
    put(out, m(3), 0xFFFF_FFFF);
    put(out, w(4), f(gm(31, 16), 0xFFFF));
    put(out, m(4), gm(31, 14) | gm(12, 0));
    put(out, w(5), f(gm(1, 0), 2) | f(gm(3, 2), 2) | f(gm(5, 4), 2) | f(gm(7, 6), 2) | f(gm(9, 8), 2));
    put(out, m(5), gm(31, 16) | gm(14, 0));
    put(out, w(6), f(gm(23, 12), 0xb));
    put(out, m(6), bit(31) | gm(23, 0));
    put(out, w(7), f(gm(2, 0), 1) | f(gm(5, 3), 1) | f(gm(9, 8), 1) | bit(15) | f(gm(27, 16), 0xb));
    put(out, m(7), gm(31, 29) | gm(27, 13) | gm(11, 0));
    put(out, m(8), gm(15, 0));
    put(out, m(14), 0xFFFF_FFFF);
    put(out, m(15), gm(27, 0));
    return out;
}

/// `rtw89_fw_h2c_default_dmac_tbl_v2`'s body for `mac_id`: every field
/// of words 0 to 12 cleared.
pub fn defaultDmac(out: *[DCTL_V2_LEN]u8, mac_id: u8) []u8 {
    @memset(out, 0);
    put(out, 0, f(gm(6, 0), mac_id) | bit(7));
    const masks = [13]u32{
        0xFFFF_FFFF,          0xFFFF_FFFF, 0xFFFF_FFFF, 0xFFFF_FFFF, gm(31, 5),
        gm(31, 8) | gm(3, 0), 0xFFFF_FFFF, 0xFFFF_FFFF, 0xFFFF_FFFF, 0xFFFF_FFFF,
        0xFFFF_FFFF,          0xFFFF_FFFF, gm(15, 0),
    };
    for (masks, 0..) |x, i| put(out, m(i), x);
    return out;
}

/// The default tables sent for the link's MAC ID, as Linux sends them:
/// the CMAC's with its end acknowledged, the DMAC's without.
pub fn sendDefaultTables(drv: anytype, l: *const role.Link) !void {
    var c: [CCTL_G7_LEN]u8 = undefined;
    try drv.sendH2c(H2C_CL_MAC_FR_EXCHG, H2C_FUNC_MAC_CCTLINFO_UD_G7, defaultCmac(&c, l.mac_id), false, true);
    var d: [DCTL_V2_LEN]u8 = undefined;
    try drv.sendH2c(H2C_CL_MAC_FR_EXCHG, H2C_FUNC_MAC_DCTLINFO_UD_V2, defaultDmac(&d, l.mac_id), false, false);
}
