//! The RTL8922AE's MAC made ready to send and take frames once its
//! firmware runs: what Linux's `rtw89` does in `rtw89_mac_init` after the
//! download for this chip on PCIe (`sys_init_be`, `trx_init_be` in
//! `mac_be.c`, with the chip's tables of `rtw8922a.c` and `mac.c`).
//!
//! In order: the system's functions (the first CMAC powered and its
//! functions on: the DMAC's and the shared CMAC's are on from the power-on
//! on this chip); the DMAC: the packet memories (DLE) in their normal
//! sizes and quotas for one band (`RTW89_QTA_SCC`), the preload of frames
//! to send, the host's flow control (HFC) over all its channels, the
//! station scheduler, the MPDU processor, the security engine, the table
//! of MPDU information, the MLO tables; the first CMAC: its scheduler,
//! the address CAM cleared, what frames are taken (all, to the host), the
//! NAV, spatial reuse off, the TX and RX protocol's timings, the BA CAM
//! cleared, the longest frame taken, the CSI's pages, the sub-bands, the
//! protocol's thresholds, the queue of reports; then the interrupt masks
//! of both, their error interrupts, and where the release reports of
//! sent frames go.
//!
//! Each step writes only the MAC's registers, through the one write path
//! (`rtw89_io.zig`): none reaches the efuse, none outlives a reset.

const regs = @import("rtw89_regs.zig");
const m = @import("rtw89_regs_mac.zig");
const mac = @import("rtw89_mac.zig");

pub const Error = mac.Error || error{
    /// The host's flow control does not count its pages as set.
    FlowControl,
};

fn replace(v: u32, mask: u32, x: u32) u32 {
    return (v & ~mask) | regs.field(mask, x);
}

/// The DMAC's functions on, as they must be before its parts are set
/// (`rtw89_mac_check_mac_en`, `RTW89_DMAC_SEL`).
fn checkDmac(io: anytype) mac.Error!void {
    const want = regs.MAC_FUNC_EN | regs.DMAC_FUNC_EN_BIT;
    const v = io.r32(regs.DMAC_FUNC_EN);
    if (v == 0xFFFF_FFFF or v & want != want) return error.MacNotEnabled;
}

/// The first CMAC powered and its functions on (`RTW89_CMAC_SEL`).
fn checkCmac(io: anytype) Error!void {
    if (io.r32(regs.FEN_RST_ENABLE) & regs.CMAC0_FEN == 0) return error.MacNotEnabled;
    if (io.r32(regs.CMAC_FUNC_EN) & regs.CMAC_FUNC_EN_SET != regs.CMAC_FUNC_EN_SET) return error.MacNotEnabled;
}

// The system's functions.

/// `sys_init_be` on the RTL8922A: the DMAC's and the shared CMAC's
/// functions are left as the power-on made them; the first CMAC powered
/// (if it is not yet) and its clocks and functions on.
pub fn sysInit(io: anytype) Error!void {
    try checkDmac(io);
    if (io.r32(regs.FEN_RST_ENABLE) & regs.CMAC0_FEN == 0) {
        io.set32(regs.AFE_CTRL1, regs.R_SYM_WLCMAC0_ALL_EN);
        io.clr32(regs.FEN_RST_ENABLE, regs.R_SYM_ISO_CMAC02PP);
        io.set32(regs.FEN_RST_ENABLE, regs.CMAC0_FEN);
    }
    io.set32(regs.CK_EN, regs.CK_EN_SET);
    io.set32(regs.CMAC_FUNC_EN, regs.CMAC_FUNC_EN_SET);
}

// The DMAC.

/// The packet memories' sizes and quotas (`struct rtw89_dle_mem`): WDE's
/// and PLE's page size, linked pages and start, and each queue's least
/// and most pages.
pub const DleConfig = struct {
    wde_page_sel: u32,
    wde_lnk: u32,
    wde_start: u32,
    ple_page_sel: u32,
    ple_lnk: u32,
    ple_start: u32,
    wde_min: [5]u32,
    wde_max: [5]u32,
    ple_min: [13]u32,
    ple_max: [13]u32,
};

/// One band's sizes on PCIe (`rtw8922a_dle_mem_pcie[RTW89_QTA_SCC]`:
/// `wde_size0_v1`, `ple_size0_v1`, `wde_qt0_v1` for both, `ple_qt0` and
/// `ple_qt1`). WDE's third queue is always 0.
pub const DLE_SCC: DleConfig = .{
    .wde_page_sel = regs.WDE_PAGE_SEL_64,
    .wde_lnk = 3328,
    .wde_start = 0,
    .ple_page_sel = regs.PLE_PAGE_SEL_128,
    .ple_lnk = 2688,
    .ple_start = 212992,
    .wde_min = .{ 3302, 6, 0, 0, 20 },
    .wde_max = .{ 3302, 6, 0, 0, 20 },
    .ple_min = .{ 320, 320, 32, 16, 13, 13, 292, 292, 64, 18, 1, 4, 0 },
    .ple_max = .{ 320, 320, 32, 16, 1316, 1316, 1595, 1595, 1367, 1321, 1, 1307, 0 },
};

/// The sizes while the firmware is downloaded (`rtw8922a_dle_mem_pcie[RTW89_QTA_DLFW]`:
/// `wde_size3_v1`, `ple_size3_v1`, `wde_qt4` with the normal mode's
/// WLAN CPU quota, `ple_qt9`).
pub const DLE_DLFW: DleConfig = .{
    .wde_page_sel = regs.WDE_PAGE_SEL_64,
    .wde_lnk = 0,
    .wde_start = 0,
    .ple_page_sel = regs.PLE_PAGE_SEL_128,
    .ple_lnk = 2928,
    .ple_start = 212992,
    .wde_min = .{ 0, 6, 0, 0, 0 },
    .wde_max = .{ 0, 6, 0, 0, 0 },
    .ple_min = .{ 0, 0, 32, 256, 0, 0, 0, 0, 0, 0, 1, 0, 0 },
    .ple_max = .{ 0, 0, 32, 256, 0, 0, 0, 0, 0, 0, 1, 0, 0 },
};

/// PLE's pages of 128 bytes.
const PLE_PAGE_SIZE = 128;

/// `rtw89_mac_dle_init`: the memories off, sized, their quotas set, on
/// again, and both ready.
pub fn dleInit(io: anytype, cfg: *const DleConfig) mac.Error!void {
    try checkDmac(io);
    io.clr32(regs.DMAC_FUNC_EN, regs.DLE_WDE_EN | regs.DLE_PLE_EN);
    io.set32(regs.DMAC_CLK_EN, regs.DLE_WDE_CLK_EN | regs.DLE_PLE_CLK_EN);
    var v = io.r32(regs.WDE_PKTBUF_CFG);
    v = replace(v, regs.PAGE_SEL_MASK, cfg.wde_page_sel);
    v = replace(v, regs.START_BOUND_MASK, cfg.wde_start / regs.DLE_BOUND_UNIT);
    v = replace(v, regs.FREE_PAGE_NUM_MASK, cfg.wde_lnk);
    io.w32(regs.WDE_PKTBUF_CFG, v);
    v = io.r32(regs.PLE_PKTBUF_CFG);
    v = replace(v, regs.PAGE_SEL_MASK, cfg.ple_page_sel);
    v = replace(v, regs.START_BOUND_MASK, cfg.ple_start / regs.DLE_BOUND_UNIT);
    v = replace(v, regs.FREE_PAGE_NUM_MASK, cfg.ple_lnk);
    io.w32(regs.PLE_PKTBUF_CFG, v);
    for (cfg.wde_min, cfg.wde_max, 0..) |lo, hi, i| {
        io.w32(regs.WDE_QTA0_CFG + 4 * @as(u32, @intCast(i)), regs.field(regs.QTA_MIN_MASK, lo) | regs.field(regs.QTA_MAX_MASK, hi));
    }
    for (cfg.ple_min, cfg.ple_max, 0..) |lo, hi, i| {
        io.w32(regs.PLE_QTA0_CFG + 4 * @as(u32, @intCast(i)), regs.field(regs.QTA_MIN_MASK, lo) | regs.field(regs.QTA_MAX_MASK, hi));
    }
    io.set32(regs.DMAC_FUNC_EN, regs.DLE_WDE_EN | regs.DLE_PLE_EN);
    _ = try io.poll32(regs.WDE_INI_STATUS, regs.DLE_MGN_INI_RDY, regs.DLE_MGN_INI_RDY, 1, 2000);
    _ = try io.poll32(regs.PLE_INI_STATUS, regs.DLE_MGN_INI_RDY, regs.DLE_MGN_INI_RDY, 1, 2000);
}

/// `preload_init_be` for the first band: room for the frames the MAC
/// loads ahead of their turn.
fn preloadInit(io: anytype) void {
    var v = io.r32(m.TXPKTCTL_B0_PRELD_CFG1);
    v = replace(v, m.B0_PRELD_NXT_TXENDWIN_MASK, m.PRELD_NEXT_WND);
    v = replace(v, m.B0_PRELD_NXT_RSVMINSZ_MASK, m.PRELD_NEXT_MIN_SIZE);
    io.w32(m.TXPKTCTL_B0_PRELD_CFG1, v);
    v = io.r32(m.TXPKTCTL_B0_PRELD_CFG0);
    v = replace(v, m.B0_PRELD_CAM_G0ENTNUM_MASK, m.PRELD_B0_ACQ_ENT_NUM_8922A);
    v = replace(v, m.B0_PRELD_CAM_G1ENTNUM_MASK, m.PRELD_MISCQ_ENT_NUM_8922A);
    v = replace(v, m.B0_PRELD_USEMAXSZ_MASK, m.PRELD_B0_ENT_NUM * m.PRELD_AMSDU_SIZE);
    io.w32(m.TXPKTCTL_B0_PRELD_CFG0, v | m.B0_PRELD_FEN);
}

/// The host's flow control for PCIe (`rtw8922a_hfc_param_ini_pcie`): each
/// of the twelve channels' least and most pages and group, the groups'
/// public pages, and the channels' precise pages (`hfc_prec_cfg_c0`).
const HfcChannel = struct { min: u32, max: u32, grp: u1 };
pub const HFC_CHANNELS = [12]HfcChannel{
    .{ .min = 2, .max = 1641, .grp = 0 }, .{ .min = 2, .max = 1641, .grp = 0 },
    .{ .min = 2, .max = 1641, .grp = 0 }, .{ .min = 2, .max = 1641, .grp = 0 },
    .{ .min = 2, .max = 1641, .grp = 1 }, .{ .min = 2, .max = 1641, .grp = 1 },
    .{ .min = 2, .max = 1641, .grp = 1 }, .{ .min = 2, .max = 1641, .grp = 1 },
    .{ .min = 2, .max = 1641, .grp = 0 }, .{ .min = 2, .max = 1641, .grp = 0 },
    .{ .min = 2, .max = 1641, .grp = 1 }, .{ .min = 2, .max = 1641, .grp = 1 },
};
pub const HFC_GRP0 = 1651;
pub const HFC_GRP1 = 1651;
pub const HFC_PUB_MAX = 3302;
const HFC_CH011_PREC = 2;
const HFC_H2C_PREC = 32;
const MIN_PG_MASK = regs.genmask(12, 0);
const MAX_PG_MASK = regs.genmask(28, 16);
const GRP = regs.bit(31);

/// `rtw89_mac_hfc_init(rtwdev, true, true, true)`: the flow control off,
/// its channels and groups set, on with the H2C channel's, and the
/// public pages as the card counts them checked.
pub fn hfcInit(io: anytype) Error!void {
    try checkDmac(io);
    hfcEnable(io, false, false);
    for (HFC_CHANNELS, 0..) |c, ch| {
        const v = regs.field(MIN_PG_MASK, c.min) | regs.field(MAX_PG_MASK, c.max) | (if (c.grp == 1) GRP else 0);
        io.w32(m.CH0_PAGE_CTRL + 4 * @as(u32, @intCast(ch)), v);
    }
    io.w32(m.PUB_PAGE_CTRL1, regs.field(m.PUBPG_G0_MASK, HFC_GRP0) | regs.field(m.PUBPG_G1_MASK, HFC_GRP1));
    io.w32(m.WP_PAGE_CTRL2, 0);
    io.w32(regs.CH_PAGE_CTRL, regs.field(m.PREC_PAGE_CH011_V1_MASK, HFC_CH011_PREC) | regs.field(m.PREC_PAGE_CH12_V1_MASK, HFC_H2C_PREC));
    io.w32(m.PUB_PAGE_CTRL2, regs.field(m.PUBPG_ALL_MASK, HFC_PUB_MAX));
    io.w32(m.WP_PAGE_CTRL1, 0);
    // Packet-on-host mode, no full conditions.
    var v = io.r32(regs.HCI_FC_CTRL);
    v &= ~(m.HCI_FC_MODE_MASK | m.HCI_FC_WD_FULL_COND_MASK | m.HCI_FC_CH12_FULL_COND_MASK |
        m.HCI_FC_WP_CH07_FULL_COND_MASK | m.HCI_FC_WP_CH811_FULL_COND_MASK);
    io.w32(regs.HCI_FC_CTRL, v);
    hfcEnable(io, true, true);
    io.delayUs(10);
    // (`hfc_upd_mix_info`: what the groups use and what is free make the
    // public pages, or the flow control is not as set.)
    const used = io.r32(m.PUB_PAGE_INFO1);
    const aval = regs.get(m.PUB_AVAL_PG_MASK, io.r32(m.PUB_PAGE_INFO2));
    if (regs.get(m.G0_USE_PG_MASK, used) + regs.get(m.G1_USE_PG_MASK, used) + aval != HFC_PUB_MAX) return error.FlowControl;
}

fn hfcEnable(io: anytype, en: bool, h2c_en: bool) void {
    var v = io.r32(regs.HCI_FC_CTRL);
    v = if (en) v | regs.HCI_FC_EN else v & ~regs.HCI_FC_EN;
    v = if (h2c_en) v | regs.HCI_FC_CH12_EN else v & ~regs.HCI_FC_CH12_EN;
    io.w32(regs.HCI_FC_CTRL, v);
}

/// `sta_sch_init_be`: the station scheduler on, its init waited for.
fn staSchInit(io: anytype) Error!void {
    io.set8(m.SS_CTRL, m.SS_EN);
    _ = try io.poll32(m.SS_CTRL, m.SS_INIT_DONE, m.SS_INIT_DONE, 1, m.TRXCFG_WAIT_CNT);
    io.set32(m.SS_CTRL, m.WARM_INIT);
    io.clr32(m.SS_CTRL, m.BAND_TRIG_EN | m.BAND1_TRIG_EN);
}

/// `mpdu_proc_init_be`: the FCS appended, A-MSDUs cut, sequence numbers
/// and ack policy by the hardware, headers not converted, and what the
/// WLAN CPU is given.
fn mpduProcInit(io: anytype) void {
    io.set32(m.MPDU_PROC, m.APPEND_FCS);
    io.w32(m.CUT_AMSDU_CTRL, m.TRXCFG_MPDU_PROC_CUT_CTRL | m.CA_CHK_ADDRCAM_EN);
    var v = io.r32(m.HDR_SHCUT_SETTING);
    v |= m.TX_HW_SEQ_EN | m.TX_HW_ACK_POLICY_EN | m.TX_MAC_MPDU_PROC_EN;
    v &= ~m.TX_ADDR_MLD_TO_LIK;
    io.set32(m.HDR_SHCUT_SETTING, v);
    io.w32(m.RX_HDRTRNS, m.TRXCFG_MPDU_PROC_RX_HDR_CONV | m.HC_ADDR_HIT_EN);
    v = io.r32(m.DISP_FWD_WLAN_0);
    v = replace(v, m.FWD_WLAN_CPU_TYPE_0_DATA_MASK, 1);
    v = replace(v, m.FWD_WLAN_CPU_TYPE_0_MNG_MASK, 1);
    v = replace(v, m.FWD_WLAN_CPU_TYPE_0_CTL_MASK, 1);
    v = replace(v, m.FWD_WLAN_CPU_TYPE_1_MASK, 1);
    io.w32(m.DISP_FWD_WLAN_0, v);
}

/// `sec_eng_init_be`: the security engine's clocks, encryption on send
/// and decryption on receipt (unicast, group, management), ICV and MIC
/// appended.
fn secEngInit(io: anytype) void {
    var v = io.r32(m.SEC_ENG_CTRL);
    v |= m.CLK_EN_CGCMP | m.CLK_EN_WAPI | m.CLK_EN_WEP_TKIP | m.SEC_TX_ENC | m.SEC_RX_DEC |
        m.MC_DEC | m.BC_DEC | m.BMC_MGNT_DEC | m.UC_MGNT_DEC | m.SEC_PRE_ENQUE_TX;
    io.w32(m.SEC_ENG_CTRL, v);
    io.set32(m.SEC_MPDU_PROC, m.APPEND_ICV | m.APPEND_MIC);
}

/// `txpktctrl_init_be`: the table of MPDU information in PLE's reserved
/// pages, after its linked ones (`rtw89_mac_get_dle_rsvd_qt_cfg`).
fn txPktCtrlInit(io: anytype, cfg: *const DleConfig) void {
    var v = io.r32(m.TXPKTCTL_MPDUINFO_CFG);
    v = replace(v, m.MPDUINFO_PKTID_MASK, cfg.ple_lnk);
    v = replace(v, m.MPDUINFO_B1_BADDR_MASK, m.MPDU_INFO_B1_OFST);
    io.w32(m.TXPKTCTL_MPDUINFO_CFG, v | m.MPDUINFO_FEN);
}

/// `mlo_init_be`: the MLO tables made again (a timeout is told, not an
/// error, as Linux has it), links changed by the hardware, each MACID's
/// queues checked.
fn mloInit(io: anytype) bool {
    var v = io.r32(m.MLO_INIT_CTL);
    v |= m.MLO_TABLE_REINIT;
    io.w32(m.MLO_INIT_CTL, v);
    io.w32(m.MLO_INIT_CTL, v & ~m.MLO_TABLE_REINIT);
    const done = if (io.poll32(m.MLO_INIT_CTL, m.MLO_TABLE_INIT_DONE, m.MLO_TABLE_INIT_DONE, 1, 1000)) |_| true else |_| false;
    io.set32(m.SS_CTRL, m.MLO_HW_CHGLINK_EN);
    io.set32(m.CMAC_SHARE_ACQCHK_CFG_0, m.R_MACID_ACQ_CHK_EN);
    return done;
}

/// `dmac_init_be`.
fn dmacInit(io: anytype, r: *Report) Error!void {
    try dleInit(io, &DLE_SCC);
    preloadInit(io);
    try hfcInit(io);
    try checkDmac(io);
    try staSchInit(io);
    mpduProcInit(io);
    secEngInit(io);
    txPktCtrlInit(io, &DLE_SCC);
    r.mlo_timeout = !mloInit(io);
}

// The first CMAC.

/// `scheduler_init_be`: when it may send (CCA, EDCCA, NAV), its
/// pre-backoff, the beacon queue's EDCA.
fn schedulerInit(io: anytype) void {
    io.set32(m.MISC_1, m.EN_TX_FINISH_PRD_RESP);
    io.w32(m.HE_CTN_CHK_CCA_NAV, m.HE_CTN_CHK_CCA_P20 | m.HE_CTN_CHK_EDCCA_P20 |
        m.HE_CTN_CHK_CCA_BITMAP | m.HE_CTN_CHK_EDCCA_BITMAP | m.HE_CTN_CHK_NO_GNT_WL |
        m.HE_CTN_CHK_BASIC_NAV | m.HE_CTN_CHK_INTRA_NAV | m.HE_CTN_CHK_TX_NAV);
    io.w32(m.HE_SIFS_CHK_CCA_NAV, m.HE_SIFS_CHK_EDCCA_P20 | m.HE_SIFS_CHK_EDCCA_BITMAP | m.HE_SIFS_CHK_NO_GNT_WL);
    io.w32(m.TB_CHK_CCA_NAV, m.TB_CHK_EDCCA_BITMAP | m.TB_CHK_NO_GNT_WL | m.TB_CHK_BASIC_NAV);
    io.clr32(m.CCA_CFG_0, m.NO_GNT_WL_EN);
    io.mask32(m.PREBKF_CFG_0, m.PREBKF_TIME_MASK, m.SCH_PREBKF_24US);
    io.mask32(m.CTN_CFG_0, m.PREBKF_TIME_NONAC_MASK, m.SCH_PREBKF_24US);
    io.mask32(m.EDCA_BCNQ_PARAM, m.BCNQ_CW_MASK, 0x32);
    io.mask32(m.EDCA_BCNQ_PARAM, m.BCNQ_AIFS_MASK, m.BCN_IFS_25US);
}

/// `addr_cam_init_be`: the address CAM on over its range and cleared.
fn addrCamInit(io: anytype) Error!void {
    var v = io.r32(m.ADDR_CAM_CTRL);
    v = replace(v, m.ADDR_CAM_RANGE_MASK, m.ADDR_CAM_SERCH_RANGE);
    io.w32(m.ADDR_CAM_CTRL, v | m.ADDR_CAM_EN | m.ADDR_CAM_CLR);
    _ = try io.poll32(m.ADDR_CAM_CTRL, m.ADDR_CAM_CLR, 0, 1, m.TRXCFG_WAIT_CNT);
}

/// `rx_fltr_init_be`: every management, control and data frame to the
/// host, the default filter, the PLCP's checks.
fn rxFilterInit(io: anytype) void {
    io.w32(m.MGNT_FLTR, m.RX_FLTR_FRAME_ACCEPT_BE);
    io.w32(m.CTRL_FLTR, m.RX_FLTR_FRAME_ACCEPT_BE);
    io.w32(m.DATA_FLTR, m.RX_FLTR_FRAME_ACCEPT_BE);
    io.w32(m.RX_FLTR_OPT, m.DEFAULT_BE_RX_FLTR);
    io.w16(m.PLCP_HDR_FLTR, @intCast(m.HE_SIGB_CRC_CHK | m.VHT_MU_SIGB_CRC_CHK | m.VHT_SU_SIGB_CRC_CHK |
        m.SIGA_CRC_CHK | m.LSIG_PARITY_CHK_EN | m.CCK_SIG_CHK | m.CCK_CRC_CHK));
}

/// `nav_ctrl_init_be`: the NAV from trigger frames, its upper bound 25 ms.
fn navInit(io: anytype) void {
    var v = io.r32(m.WMAC_NAV_CTL);
    v &= ~m.WMAC_PLCP_UP_NAV_EN;
    v |= m.WMAC_TF_UP_NAV_EN | m.WMAC_NAV_UPPER_EN;
    io.w32(m.WMAC_NAV_CTL, replace(v, m.WMAC_NAV_UPPER_MASK, m.NAV_25MS));
    io.clr32(m.SPECIAL_TX_SETTING, m.BMC_NAV_PROTECT);
    io.set32(m.TRXPTCL_RESP_0, m.WMAC_MBA_DUR_FORCE);
}

/// `spatial_reuse_init_be`: off.
fn spatialReuseInit(io: anytype) void {
    io.clr8(m.RX_SR_CTRL, m.SR_EN | m.SR_CTRL_PLCP_EN);
    io.set8(m.BSSID_SRC_CTRL, m.PLCP_SRC_EN);
}

/// `tmac_init_be`.
fn tmacInit(io: anytype) void {
    io.clr32(m.TB_PPDU_CTRL, m.QOSNULL_UPD_MUEDCA_EN);
    io.mask32(m.WMTX_TCR_BE_4, m.EHT_HE_PPDU_4XLTF_ZLD_USTIMER_MASK, 0x12);
    io.mask32(m.WMTX_TCR_BE_4, m.EHT_HE_PPDU_2XLTF_ZLD_USTIMER_MASK, 0xe);
}

/// `trxptcl_init_be`: no loopback, the PHY interface on, SIFS, the
/// responses' checks, the response rates as the card had them.
fn trxPtclInit(io: anytype, cv: u8) void {
    var v = io.r32(m.MAC_LOOPBACK);
    v = replace(v, m.MACLBK_PLCP_DLY_MASK, m.MACLBK_PLCP_DLY_DEF);
    io.w32(m.MAC_LOOPBACK, v & ~m.MACLBK_EN);
    io.set32(regs.CMAC_FUNC_EN, regs.PHYINTF_EN);
    v = io.r32(m.TRXPTCL_RESP_0);
    v = replace(v, m.WMAC_SPEC_SIFS_CCK_MASK, m.WMAC_SPEC_SIFS_CCK);
    v = replace(v, m.WMAC_SPEC_SIFS_OFDM_MASK, m.WMAC_SPEC_SIFS_OFDM_1115E);
    io.w32(m.TRXPTCL_RESP_0, v);
    io.clr32(m.WMAC_ACK_BA_RESP_LEGACY, m.ACK_BA_RESP_LEGACY_CHK_EDCCA);
    io.clr32(m.WMAC_ACK_BA_RESP_HE, m.ACK_BA_RESP_HE_CHK_EDCCA);
    io.clr32(m.WMAC_ACK_BA_RESP_EHT_LEG_PUNC, m.ACK_BA_EHT_LEG_PUNC_CHK_EDCCA);
    io.set32(m.RXTRIG_TEST_USER_2, m.RXTRIG_FCSCHK_EN);
    v = io.r32(m.TRXPTCL_RESP_1);
    v &= m.FTM_RRSR_RATE_EN_MASK | m.WMAC_RESP_DOPPLEB_BE_EN | m.WMAC_RESP_DCM_EN | m.WMAC_RESP_REF_RATE_MASK;
    io.w32(m.TRXPTCL_RESP_1, v);
    // (`rtw8922a_rrsr_cfgs.ref_rate`.)
    io.mask32(m.TRXPTCL_RESP_1, m.WMAC_RESP_REF_RATE_SEL, 0);
    v = io.r32(m.PTCL_RRSR1);
    io.w32(m.PTCL_RRSR1, v & (m.RRSR_RATE_EN_MASK | m.RRSR_CCK_MASK | m.RSC_MASK));
    v = io.r32(m.PTCL_RRSR0);
    io.w32(m.PTCL_RRSR0, v & (m.RRSR_OFDM_MASK | m.RRSR_HT_MASK | m.RRSR_VHT_MASK | m.RRSR_HE_MASK));
    if (cv == CHIP_CAV) io.mask32(m.PTCL_RRSR1, m.RSC_MASK, 1);
}

/// The first cut of the chip (`CHIP_CAV`).
const CHIP_CAV: u8 = 0;

/// `rst_bacam_be`: the BA CAM cleared.
fn resetBaCam(io: anytype) Error!void {
    io.mask32(m.RESPBA_CAM_CTRL, m.BACAM_RST_MASK, m.BACAM_RST_ALL);
    _ = try io.poll32(m.RESPBA_CAM_CTRL, m.BACAM_RST_MASK, regs.field(m.BACAM_RST_MASK, m.BACAM_RST_DONE), 1, 1000);
}

/// The longest frame taken, in units of 512 bytes: the pages PLE gives a
/// band's received frames (its `cma0_dma` quota), at most 127, at most
/// 11454 bytes and a unit (`rmac_init_be`).
pub fn rxMaxLen(cfg: *const DleConfig) u32 {
    const pages: u32 = @min(cfg.ple_min[6], 127);
    return @min(pages * PLE_PAGE_SIZE, 11454 + 512) / 512;
}

/// `rmac_init_be`: the BA CAM cleared, the receive deadlock's watch, the
/// longest frame taken, the PLCP's checks.
fn rmacInit(io: anytype) Error!void {
    try resetBaCam(io);
    var v: u32 = io.r16(m.DLK_PROTECT_CTL);
    v = replace(v, m.RX_DLK_DATA_TIME_MASK, m.TRXCFG_RMAC_DATA_TO);
    v = replace(v, m.RX_DLK_CCA_TIME_MASK, m.TRXCFG_RMAC_CCA_TO);
    io.w16(m.DLK_PROTECT_CTL, @truncate(v | m.RX_DLK_RST_EN));
    io.mask32(m.RX_FLTR_OPT, m.RX_MPDU_MAX_LEN_MASK, rxMaxLen(&DLE_SCC));
    io.clr8(m.PLCP_HDR_FLTR, m.VHT_SU_SIGB_CRC_CHK);
    io.set16(m.RCR, m.BUSY_CHKSN);
    io.set16(m.RX_PLCP_EXT_OPTION_1, m.PLCP_SU_PSDU_LEN_SRC);
}

/// `resp_pktctl_init_be`: the CSI's reserved pages, after the MPDU
/// information's, one page more than its quota.
fn respPktCtlInit(io: anytype, cfg: *const DleConfig) void {
    io.mask32(m.RESP_CSI_RESERVED_PAGE, m.CSI_RESERVED_START_PAGE_MASK, cfg.ple_lnk + PLE_RSVD_MPDU_INFO);
    io.mask32(m.RESP_CSI_RESERVED_PAGE, m.CSI_RESERVED_PAGE_NUM_MASK, PLE_RSVD_B0_CSI + 1);
}

/// PLE's reserved pages (`ple_rsvd_qt0`): the MPDU information's, the
/// first band's CSI's.
const PLE_RSVD_MPDU_INFO = 2;
const PLE_RSVD_B0_CSI = 107;

/// `cmac_com_init_be`: the sub-bands of each width.
fn cmacComInit(io: anytype) void {
    var v = io.r32(m.TX_SUB_BAND_VALUE);
    v = replace(v, m.TXSB_20M_MASK, m.TXSB_20M_8);
    v = replace(v, m.TXSB_40M_MASK, m.TXSB_40M_4);
    v = replace(v, m.TXSB_80M_MASK, m.TXSB_80M_2);
    v = replace(v, m.TXSB_160M_MASK, m.TXSB_160M_1);
    io.w32(m.TX_SUB_BAND_VALUE, v);
}

/// `ptcl_init_be`: CTS-to-self above 1 KiB, the TX arbiter's timeout, the
/// TX modes, the longest A-MPDU.
fn ptclInit(io: anytype) void {
    var v = io.r32(m.SIFS_SETTING);
    v = replace(v, m.HW_CTS2SELF_PKT_LEN_TH_MASK, m.CTS2S_TH_1K);
    v = replace(v, m.HW_CTS2SELF_PKT_LEN_TH_TWW_MASK, m.CTS2S_TH_SEC_256B);
    io.w32(m.SIFS_SETTING, v | m.HW_CTS2SELF_EN);
    v = io.r32(m.PTCL_FSM_MON);
    v = replace(v, m.PTCL_TX_ARB_TO_THR_MASK, m.PTCL_TO_2MS);
    io.w32(m.PTCL_FSM_MON, v & ~m.PTCL_TX_ARB_TO_MODE);
    var b: u32 = io.r8(m.PTCL_COMMON_SETTING_0);
    b |= m.CMAC_TX_MODE_0 | m.CMAC_TX_MODE_1;
    b &= ~(m.PTCL_TRIGGER_SS_EN_0 | m.PTCL_TRIGGER_SS_EN_1 | m.PTCL_TRIGGER_SS_EN_UL);
    io.w8(m.PTCL_COMMON_SETTING_0, @truncate(b));
    io.mask32(m.AMPDU_AGG_LIMIT, m.AMPDU_MAX_TIME_MASK, m.AMPDU_MAX_TIME);
}

/// `cmac_dma_init_be`: the queue the WLAN CPU's reports go to.
fn cmacDmaInit(io: anytype) void {
    var v = io.r32(m.RX_CTRL_1);
    v = replace(v, m.RXDMA_TXRPT_QUEUE_ID_SW_MASK, m.WLCPU_RXCH2_QID);
    v = replace(v, m.RXDMA_F2PCMDRPT_QUEUE_ID_SW_MASK, m.WLCPU_RXCH2_QID);
    io.w32(m.RX_CTRL_1, v);
}

/// `cmac_init_be` for the first CMAC.
fn cmacInit(io: anytype, cv: u8) Error!void {
    try checkCmac(io);
    schedulerInit(io);
    try addrCamInit(io);
    rxFilterInit(io);
    navInit(io);
    spatialReuseInit(io);
    tmacInit(io);
    trxPtclInit(io, cv);
    try rmacInit(io);
    respPktCtlInit(io, &DLE_SCC);
    cmacComInit(io);
    ptclInit(io);
    cmacDmaInit(io);
}

// The interrupt masks.

/// A mask register and the bits it clears and sets (`struct rtw89_reg_imr`).
const Imr = struct { reg: u32, clr: u32, set: u32 };

/// `rtw8922a_imr_dmac_regs`.
pub const IMR_DMAC = [_]Imr{
    .{ .reg = m.DISP_HOST_IMR, .clr = m.DISP_HOST_IMR_CLR, .set = m.DISP_HOST_IMR_SET },
    .{ .reg = m.DISP_CPU_IMR, .clr = m.DISP_CPU_IMR_CLR, .set = m.DISP_CPU_IMR_SET },
    .{ .reg = m.DISP_OTHER_IMR, .clr = m.DISP_OTHER_IMR_CLR, .set = m.DISP_OTHER_IMR_SET },
    .{ .reg = m.PKTIN_ERR_IMR, .clr = m.PKTIN_ERR_IMR_CLR, .set = m.PKTIN_ERR_IMR_SET },
    .{ .reg = m.INTERRUPT_MASK_REG, .clr = m.INTERRUPT_MASK_REG_CLR, .set = m.INTERRUPT_MASK_REG_SET },
    .{ .reg = m.MLO_ERR_IDCT_IMR, .clr = m.MLO_ERR_IDCT_IMR_CLR, .set = m.MLO_ERR_IDCT_IMR_SET },
    .{ .reg = m.MPDU_TX_ERR_IMR, .clr = m.MPDU_TX_ERR_IMR_CLR, .set = m.MPDU_TX_ERR_IMR_SET },
    .{ .reg = m.MPDU_RX_ERR_IMR, .clr = m.MPDU_RX_ERR_IMR_CLR, .set = m.MPDU_RX_ERR_IMR_SET },
    .{ .reg = m.SEC_ERROR_IMR, .clr = m.SEC_ERROR_IMR_CLR, .set = m.SEC_ERROR_IMR_SET },
    .{ .reg = m.CPUIO_ERR_IMR, .clr = m.CPUIO_ERR_IMR_CLR, .set = m.CPUIO_ERR_IMR_SET },
    .{ .reg = m.WDE_ERR_IMR, .clr = m.WDE_ERR_IMR_CLR, .set = m.WDE_ERR_IMR_SET },
    .{ .reg = m.WDE_ERR1_IMR, .clr = m.WDE_ERR1_IMR_CLR, .set = m.WDE_ERR1_IMR_SET },
    .{ .reg = m.PLE_ERR_IMR, .clr = m.PLE_ERR_IMR_CLR, .set = m.PLE_ERR_IMR_SET },
    .{ .reg = m.PLE_ERRFLAG1_IMR, .clr = m.PLE_ERRFLAG1_IMR_CLR, .set = m.PLE_ERRFLAG1_IMR_SET },
    .{ .reg = m.WDRLS_ERR_IMR, .clr = m.WDRLS_ERR_IMR_CLR, .set = m.WDRLS_ERR_IMR_SET },
    .{ .reg = m.TXPKTCTL_B0_ERRFLAG_IMR, .clr = m.TXPKTCTL_B0_ERRFLAG_IMR_CLR, .set = m.TXPKTCTL_B0_ERRFLAG_IMR_SET },
    .{ .reg = m.TXPKTCTL_B1_ERRFLAG_IMR, .clr = m.TXPKTCTL_B1_ERRFLAG_IMR_CLR, .set = m.TXPKTCTL_B1_ERRFLAG_IMR_SET },
    .{ .reg = m.BBRPT_COM_ERR_IMR, .clr = m.BBRPT_COM_ERR_IMR_CLR, .set = m.BBRPT_COM_ERR_IMR_SET },
    .{ .reg = m.BBRPT_CHINFO_ERR_IMR, .clr = m.BBRPT_CHINFO_ERR_IMR_CLR, .set = m.BBRPT_CHINFO_ERR_IMR_SET },
    .{ .reg = m.BBRPT_DFS_ERR_IMR, .clr = m.BBRPT_DFS_ERR_IMR_CLR, .set = m.BBRPT_DFS_ERR_IMR_SET },
    .{ .reg = m.LA_ERRFLAG_IMR, .clr = m.LA_ERRFLAG_IMR_CLR, .set = m.LA_ERRFLAG_IMR_SET },
    .{ .reg = m.CH_INFO_DBGFLAG_IMR, .clr = m.CH_INFO_DBGFLAG_IMR_CLR, .set = m.CH_INFO_DBGFLAG_IMR_SET },
    .{ .reg = m.PLRLS_ERR_IMR, .clr = m.PLRLS_ERR_IMR_CLR, .set = m.PLRLS_ERR_IMR_SET },
    .{ .reg = m.HAXI_IDCT_MSK, .clr = m.HAXI_IDCT_MSK_CLR, .set = m.HAXI_IDCT_MSK_SET },
};

/// `rtw8922a_imr_cmac_regs` (the fourth takes the TX flags' bits, as
/// Linux has it).
pub const IMR_CMAC = [_]Imr{
    .{ .reg = m.RESP_IMR, .clr = m.RESP_IMR_CLR, .set = m.RESP_IMR_SET },
    .{ .reg = m.RX_ERROR_FLAG_IMR, .clr = m.RX_ERROR_FLAG_IMR_CLR, .set = m.RX_ERROR_FLAG_IMR_SET },
    .{ .reg = m.TX_ERROR_FLAG_IMR, .clr = m.TX_ERROR_FLAG_IMR_CLR, .set = m.TX_ERROR_FLAG_IMR_SET },
    .{ .reg = m.RX_ERROR_FLAG_IMR_1, .clr = m.TX_ERROR_FLAG_IMR_1_CLR, .set = m.TX_ERROR_FLAG_IMR_1_SET },
    .{ .reg = m.PTCL_IMR1, .clr = m.PTCL_IMR1_CLR, .set = m.PTCL_IMR1_SET },
    .{ .reg = m.PTCL_IMR0, .clr = m.PTCL_IMR0_CLR, .set = m.PTCL_IMR0_SET },
    .{ .reg = m.PTCL_IMR_2, .clr = m.PTCL_IMR_2_CLR, .set = m.PTCL_IMR_2_SET },
    .{ .reg = m.SCHEDULE_ERR_IMR, .clr = m.SCHEDULE_ERR_IMR_CLR, .set = m.SCHEDULE_ERR_IMR_SET },
    .{ .reg = m.C0_TXPWR_IMR, .clr = m.C0_TXPWR_IMR_CLR, .set = m.C0_TXPWR_IMR_SET },
    .{ .reg = m.TRXPTCL_ERROR_INDICA_MASK, .clr = m.TRXPTCL_ERROR_INDICA_MASK_CLR, .set = m.TRXPTCL_ERROR_INDICA_MASK_SET },
    .{ .reg = m.RX_ERR_IMR, .clr = m.RX_ERR_IMR_CLR, .set = m.RX_ERR_IMR_SET },
    .{ .reg = m.PHYINFO_ERR_IMR_V1, .clr = m.PHYINFO_ERR_IMR_V1_CLR, .set = m.PHYINFO_ERR_IMR_V1_SET },
};

fn enableImr(io: anytype, table: []const Imr) void {
    for (table) |e| io.w32(e.reg, (io.r32(e.reg) & ~e.clr) | e.set);
}

/// `err_imr_ctrl_be(true)`: every error interrupt of the DMAC (but its
/// no-TX one) and of the first CMAC.
fn errImrEnable(io: anytype) void {
    io.w32(m.DMAC_ERR_IMR, m.DMAC_ERR_IMR_EN & ~m.DMAC_NOTX_ERR_INT_EN);
    io.w32(m.CMAC_ERR_IMR, m.CMAC0_ERR_IMR_EN);
}

/// `set_host_rpr_be`: the release reports of frames sent, in the
/// packet-on-host mode, to their queue: sent, out of retries, out of
/// time, a MACID gone; 30 to a report, or after 255.
fn hostRprInit(io: anytype) void {
    io.mask32(m.WDRLS_CFG, m.WDRLS_MODE_MASK, RPR_MODE_POH);
    io.mask32(m.RLSRPT0_CFG0, m.RLSRPT0_QID_MASK, m.WDRLS_DEST_QID_POH);
    var v = io.r32(m.RLSRPT0_CFG1);
    v = replace(v, m.RLSRPT0_FLTR_MAP_MASK, m.WDRLS_FLTR_TXOK | m.WDRLS_FLTR_RTYLMT | m.WDRLS_FLTR_LIFTIM | m.WDRLS_FLTR_MACID);
    v = replace(v, m.RLSRPT0_AGGNUM_MASK, 30);
    v = replace(v, m.RLSRPT0_TO_MASK, 255);
    io.w32(m.RLSRPT0_CFG1, v);
}

const RPR_MODE_POH = 0;

/// What the init found that is not an error.
pub const Report = struct {
    /// The MLO tables did not say they were made again in time.
    mlo_timeout: bool = false,
};

/// `trx_init_be` for one band on PCIe: the DMAC, the first CMAC, their
/// interrupt masks and error interrupts, the release reports, and the
/// RTS check of the serving bandwidth off.
pub fn trxInit(io: anytype, cv: u8) Error!Report {
    var r: Report = .{};
    try dmacInit(io, &r);
    try cmacInit(io, cv);
    enableImr(io, &IMR_DMAC);
    enableImr(io, &IMR_CMAC);
    errImrEnable(io);
    hostRprInit(io);
    io.clr32(m.RSP_CHK_SIG, m.RSP_STATIC_RTS_CHK_SERV_BW_EN);
    return r;
}

/// The BB and RF out of reset, both PHYs' BB on (`rtw8922a_mac_enable_bb_rf`).
pub fn enableBbRf(io: anytype) void {
    io.set8(regs.FEN_RST_ENABLE, regs.FEN_BBPLAT_RSTB | regs.FEN_BB_IP_RSTN);
    io.w32(regs.DMAC_SYS_CR32B, 0x7FF9_7FF9);
}

/// `rtw89_mac_init`'s part after the download: the BB and RF enabled,
/// the system's functions, then the paths of frames.
pub fn macInit(io: anytype, cv: u8) Error!Report {
    enableBbRf(io);
    try sysInit(io);
    return trxInit(io, cv);
}
