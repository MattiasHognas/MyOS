//! The RTL8922AE's MAC brought up to its firmware: the chip's version,
//! its power on and off, the BB MCU's and the DMAC's set-up for the
//! download, the WLAN CPU held and released, and the download's state.
//! Each step is the register sequence Linux's `rtw89` writes, in its
//! order (`rtw8922a.c`, `mac_be.c`, `mac.c`). Every access goes through
//! `rtw89_io.zig`'s `Io`, `io` below.

const regs = @import("rtw89_regs.zig");
const io_mod = @import("rtw89_io.zig");

pub const Error = io_mod.Error || error{
    /// The DMAC is not on (its function bits read back clear).
    MacNotEnabled,
    /// The firmware said its checksum, its signature or the chip's
    /// version is wrong.
    FirmwareRejected,
};

/// The chip's versions (`rtw89_read_chip_ver`, `rtw8922a_read_chip_ver`
/// with the analog die's).
pub const ChipVersion = struct {
    /// The digital die's cut (`hal.cv`).
    cv: u8,
    /// The analog die's (`hal.acv`).
    acv: u8,
    /// The chip's id register (`hal.cid`).
    cid: u8,
    /// The analog die's id (`hal.aid`).
    aid: u16,
};

pub fn readChipVersion(io: anytype) Error!ChipVersion {
    const cv: u8 = @intCast(io.get32(regs.SYS_CFG1, regs.CHIP_VER_MASK));
    const cid: u8 = @intCast(io.get32(regs.SYS_CHIPINFO, regs.HW_ID_MASK));
    const acv = (try io.xtalRead(regs.XtalSi.CV)) & regs.XtalSi.ACV_MASK;
    const lo = try io.xtalRead(regs.XtalSi.CHIP_ID_L);
    const hi = try io.xtalRead(regs.XtalSi.CHIP_ID_H);
    return .{ .cv = cv, .acv = acv, .cid = cid, .aid = @as(u16, hi) << 8 | lo };
}

const PWR_POLL_US = 1000;
const PWR_TIMEOUT_US = 3_000_000;
const RESET_TIMEOUT_US = 2_000_000;

/// Whatever power state the card was left in (by firmware, a crash, a
/// warm reboot), back to off (`rtw89_mac_reset_pwr_state_be`).
pub fn resetPowerState(io: anytype) Error!void {
    var v = io.r32(regs.SYSON_FSM_MON);
    v = (v & regs.WLAN_FSM_MASK) | regs.WLAN_FSM_SET;
    io.w32(regs.SYSON_FSM_MON, v);
    _ = try io.poll32(regs.SYSON_FSM_MON, regs.WLAN_FSM_STATE_MASK, 0, PWR_POLL_US, RESET_TIMEOUT_US);

    const state = io.get32(regs.IC_PWR_STATE, regs.WLMAC_PWR_STE_MASK);
    if (state > regs.MAC_LPS) return;
    io.clr32(regs.HCI_OPT_CTRL, regs.HAXIDMA_IO_EN);
    _ = try io.poll32(regs.HCI_OPT_CTRL, regs.HAXIDMA_IO_ST | regs.HAXIDMA_BACKUP_RESTORE_ST, 0, PWR_POLL_US, RESET_TIMEOUT_US);
    io.clr32(regs.HCI_OPT_CTRL, regs.HCI_WLAN_IO_EN);
    _ = try io.poll32(regs.HCI_OPT_CTRL, regs.HCI_WLAN_IO_ST, 0, PWR_POLL_US, RESET_TIMEOUT_US);
    if (state == regs.MAC_LPS) {
        io.set32(regs.WLLPS_CTRL, regs.FORCE_LEAVE_LPS);
        _ = try io.poll32(regs.IC_PWR_STATE, regs.WLMAC_PWR_STE_MASK, regs.field(regs.WLMAC_PWR_STE_MASK, regs.MAC_ON), PWR_POLL_US, RESET_TIMEOUT_US);
    }
    if (state != regs.MAC_OFF) {
        io.set32(regs.SYS_PW_CTRL, regs.EN_WLON);
        io.set32(regs.SYS_PW_CTRL, regs.APFM_OFFMAC);
        _ = try io.poll32(regs.SYS_PW_CTRL, regs.APFM_OFFMAC, 0, PWR_POLL_US, RESET_TIMEOUT_US);
    }
    if (state == regs.MAC_LPS) io.clr32(regs.WLLPS_CTRL, regs.FORCE_LEAVE_LPS);
    io.clr32(regs.SYS_PW_CTRL, regs.EN_WLON);
    io.clr32(regs.SYS_PW_CTRL, regs.APFM_SWLPS);
}

const XtalStep = struct { off: u8, val: u8, mask: u8 };

fn xtalSteps(io: anytype, steps: []const XtalStep) Error!void {
    for (steps) |s| try io.xtalWrite(s.off, s.val, s.mask);
}

const X = regs.XtalSi;

/// The MAC's power on (`rtw8922a_pwr_on_func`): the power state machine,
/// the host interface's I/O, the analog parts by XTAL SI, and the DMAC's
/// and CMAC's functions.
pub fn powerOnFunc(io: anytype, cv: u8) Error!void {
    io.clr32(regs.SYS_PW_CTRL, regs.AFSM_WLSUS_EN | regs.AFSM_PCIE_SUS_EN);
    io.set32(regs.SYS_PW_CTRL, regs.DIS_WLBT_PDNSUSEN_SOPC);
    io.set32(regs.WLLPS_CTRL, regs.DIS_WLBT_LPSEN_LOPC);
    io.clr32(regs.SYS_PW_CTRL, regs.APDM_HPDN);
    io.clr32(regs.SYS_PW_CTRL, regs.APFM_SWLPS);
    _ = try io.poll32(regs.SYS_PW_CTRL, regs.RDY_SYSPWR, regs.RDY_SYSPWR, PWR_POLL_US, PWR_TIMEOUT_US);
    io.set32(regs.SYS_PW_CTRL, regs.EN_WLON);
    io.set32(regs.WLRESUME_CTRL, regs.LPSROP_CMAC0 | regs.LPSROP_CMAC1);
    io.set32(regs.SYS_PW_CTRL, regs.APFN_ONMAC);
    _ = try io.poll32(regs.SYS_PW_CTRL, regs.APFN_ONMAC, 0, PWR_POLL_US, PWR_TIMEOUT_US);
    io.clr32(regs.AFE_ON_CTRL1, regs.REG_CK_MON_CK960M_EN);
    io.set8(regs.ANAPAR_POW_MAC, regs.POW_PC_LDO_PORT0 | regs.POW_PC_LDO_PORT1);
    io.clr32(regs.FEN_RST_ENABLE, regs.R_SYM_ISO_ADDA_P02PP | regs.R_SYM_ISO_ADDA_P12PP);
    io.set8(regs.PLATFORM_ENABLE, regs.PLATFORM_EN);
    io.set32(regs.HCI_OPT_CTRL, regs.HAXIDMA_IO_EN);
    _ = try io.poll32(regs.HCI_OPT_CTRL, regs.HAXIDMA_IO_ST, regs.HAXIDMA_IO_ST, PWR_POLL_US, PWR_TIMEOUT_US);
    _ = try io.poll32(regs.HCI_OPT_CTRL, regs.HAXIDMA_BACKUP_RESTORE_ST, 0, PWR_POLL_US, PWR_TIMEOUT_US);
    io.set32(regs.HCI_OPT_CTRL, regs.HCI_WLAN_IO_EN);
    _ = try io.poll32(regs.HCI_OPT_CTRL, regs.HCI_WLAN_IO_ST, regs.HCI_WLAN_IO_ST, PWR_POLL_US, PWR_TIMEOUT_US);
    io.clr32(regs.SYS_SDIO_CTRL, regs.PCIE_FORCE_IBX_EN);

    try xtalSteps(io, &.{ .{ .off = X.PLL, .val = 0x02, .mask = 0x02 }, .{ .off = X.PLL, .val = 0x01, .mask = 0x01 } });
    io.set32(regs.SYS_ADIE_PAD_PWR_CTRL, regs.SYM_PADPDN_WL_RFC1_1P3);
    try io.xtalWrite(X.ANAPAR_WL, 0x40, 0x40);
    io.set32(regs.SYS_ADIE_PAD_PWR_CTRL, regs.SYM_PADPDN_WL_RFC0_1P3);
    try xtalSteps(io, &.{
        .{ .off = X.ANAPAR_WL, .val = 0x20, .mask = 0x20 },
        .{ .off = X.ANAPAR_WL, .val = 0x04, .mask = 0x04 },
        .{ .off = X.ANAPAR_WL, .val = 0x08, .mask = 0x08 },
        .{ .off = X.ANAPAR_WL, .val = 0x00, .mask = 0x10 },
        .{ .off = X.WL_RFC_S0, .val = 0xEB, .mask = 0xFF },
        .{ .off = X.WL_RFC_S1, .val = 0xEB, .mask = 0xFF },
        .{ .off = X.ANAPAR_WL, .val = 0x01, .mask = 0x01 },
        .{ .off = X.ANAPAR_WL, .val = 0x02, .mask = 0x02 },
        .{ .off = X.ANAPAR_WL, .val = 0x00, .mask = 0x80 },
        .{ .off = X.XREF_RF1, .val = 0x00, .mask = 0x40 },
        .{ .off = X.XREF_RF2, .val = 0x00, .mask = 0x40 },
        .{ .off = X.PLL_1, .val = 0x40, .mask = 0x60 },
        .{ .off = X.SRAM_CTRL, .val = 0x00, .mask = X.SRAM_DIS },
    });

    if (cv != regs.CHIP_CAV) {
        io.set32(regs.PMC_DBG_CTRL2, regs.SYSON_DIS_PMCR_WRMSK);
        io.set32(regs.SYS_ISO_CTRL, regs.ISO_EB2CORE);
        io.clr32(regs.SYS_ISO_CTRL, regs.PWC_EV2EF_B);
        io.delayUs(1000);
        io.clr32(regs.SYS_ISO_CTRL, regs.PWC_EV2EF_S);
        io.clr32(regs.PMC_DBG_CTRL2, regs.SYSON_DIS_PMCR_WRMSK);
    }

    io.set32(regs.DMAC_FUNC_EN, regs.MAC_FUNC_EN | regs.DMAC_FUNC_EN_BIT | regs.MPDU_PROC_EN |
        regs.WD_RLS_EN | regs.DLE_WDE_EN | regs.TXPKT_CTRL_EN | regs.STA_SCH_EN |
        regs.DLE_PLE_EN | regs.PKT_BUF_EN | regs.DMAC_TBL_EN | regs.PKT_IN_EN |
        regs.DLE_CPUIO_EN | regs.DISPATCHER_EN | regs.BBRPT_EN | regs.MAC_SEC_EN |
        regs.H_AXIDMA_EN | regs.DMAC_MLO_EN | regs.PLRLS_EN | regs.P_AXIDMA_EN |
        regs.DLE_DATACPUIO_EN | regs.LTR_CTL_EN);
    io.set32(regs.CMAC_SHARE_FUNC_EN, regs.CMAC_SHARE_EN | regs.RESPBA_EN | regs.ADDRSRCH_EN | regs.BTCOEX_EN);
    io.set32(regs.CMAC_FUNC_EN, regs.CMAC_EN | regs.CMAC_TXEN | regs.CMAC_RXEN |
        regs.SIGB_EN | regs.PHYINTF_EN | regs.CMAC_DMA_EN | regs.PTCLTOP_EN |
        regs.SCHEDULER_EN | regs.TMAC_EN | regs.RMAC_EN | regs.TXTIME_EN | regs.RESP_PKTCTL_EN);
    io.set32(regs.FEN_RST_ENABLE, regs.FEN_BB_IP_RSTN | regs.FEN_BBPLAT_RSTB);
}

/// The MAC's power off (`rtw8922a_pwr_off_func`), the steps of the power
/// on undone.
pub fn powerOffFunc(io: anytype) Error!void {
    try xtalSteps(io, &.{
        .{ .off = X.ANAPAR_WL, .val = 0x10, .mask = 0x10 },
        .{ .off = X.ANAPAR_WL, .val = 0x00, .mask = 0x08 },
        .{ .off = X.ANAPAR_WL, .val = 0x00, .mask = 0x04 },
        .{ .off = X.WL_RFC_S0, .val = 0xC6, .mask = 0xFF },
        .{ .off = X.WL_RFC_S1, .val = 0xC6, .mask = 0xFF },
        .{ .off = X.ANAPAR_WL, .val = 0x80, .mask = 0x80 },
        .{ .off = X.ANAPAR_WL, .val = 0x00, .mask = 0x02 },
        .{ .off = X.ANAPAR_WL, .val = 0x00, .mask = 0x01 },
        .{ .off = X.PLL, .val = 0x02, .mask = 0xFF },
        .{ .off = X.PLL, .val = 0x00, .mask = 0xFF },
    });
    io.set32(regs.FEN_RST_ENABLE, regs.R_SYM_ISO_ADDA_P02PP | regs.R_SYM_ISO_ADDA_P12PP);
    io.clr8(regs.ANAPAR_POW_MAC, regs.POW_PC_LDO_PORT0 | regs.POW_PC_LDO_PORT1);
    io.set32(regs.SYS_PW_CTRL, regs.EN_WLON);
    io.clr8(regs.FEN_RST_ENABLE, regs.FEN_BB_IP_RSTN | regs.FEN_BBPLAT_RSTB);
    io.clr32(regs.SYS_ADIE_PAD_PWR_CTRL, regs.SYM_PADPDN_WL_RFC0_1P3);
    try io.xtalWrite(X.ANAPAR_WL, 0, 0x20);
    io.clr32(regs.SYS_ADIE_PAD_PWR_CTRL, regs.SYM_PADPDN_WL_RFC1_1P3);
    try io.xtalWrite(X.ANAPAR_WL, 0, 0x40);
    io.clr32(regs.HCI_OPT_CTRL, regs.HAXIDMA_IO_EN);
    _ = try io.poll32(regs.HCI_OPT_CTRL, regs.HAXIDMA_IO_ST, 0, PWR_POLL_US, PWR_TIMEOUT_US);
    _ = try io.poll32(regs.HCI_OPT_CTRL, regs.HAXIDMA_BACKUP_RESTORE_ST, 0, PWR_POLL_US, PWR_TIMEOUT_US);
    io.clr32(regs.HCI_OPT_CTRL, regs.HCI_WLAN_IO_EN);
    _ = try io.poll32(regs.HCI_OPT_CTRL, regs.HCI_WLAN_IO_ST, 0, PWR_POLL_US, PWR_TIMEOUT_US);
    io.set32(regs.SYS_PW_CTRL, regs.APFM_OFFMAC);
    _ = try io.poll32(regs.SYS_PW_CTRL, regs.APFM_OFFMAC, 0, PWR_POLL_US, PWR_TIMEOUT_US);
    io.w32(regs.WLLPS_CTRL, 0x0000_A1B2);
    io.clr32(regs.SYS_PW_CTRL, regs.XTAL_OFF_A_DIE);
    io.set32(regs.SYS_PW_CTRL, regs.APFM_SWLPS);
    io.w32(regs.UDM1, 0);
}

/// After a power on: Bluetooth's coexistence told Wi-Fi is up, and the
/// always-on GPIO interrupt masked and cleared (`rtw89_mac_power_switch`
/// on, its end).
pub fn afterPowerOn(io: anytype) void {
    io.w8(regs.SCOREBOARD + 3, regs.NOTIFY_TP_MAJOR);
    io.clr32(regs.FWS0IMR, regs.FS_GPIOA_INT);
    io.set32(regs.FWS0ISR, regs.FS_GPIOA_INT);
}

/// After a power off: coexistence told Wi-Fi is down.
pub fn afterPowerOff(io: anytype) void {
    io.w8(regs.SCOREBOARD + 3, regs.NOTIFY_PWR_MAJOR);
}

/// The DMAC's and CMAC's functions after a power on (`mac_func_en_be`):
/// on the RTL8922A only the CMACs whose function bit is already set get
/// their power and clocks.
pub fn macFuncEnable(io: anytype) void {
    const fen = io.r32(regs.FEN_RST_ENABLE);
    if (fen & regs.CMAC0_FEN != 0) {
        io.set32(regs.AFE_CTRL1, regs.R_SYM_WLCMAC0_ALL_EN);
        io.clr32(regs.FEN_RST_ENABLE, regs.R_SYM_ISO_CMAC02PP);
        io.set32(regs.FEN_RST_ENABLE, regs.CMAC0_FEN);
        io.set32(regs.CK_EN, regs.CK_EN_SET);
        io.set32(regs.CMAC_FUNC_EN, regs.CMAC_FUNC_EN_SET);
    }
    if (fen & regs.CMAC1_FEN != 0) {
        io.set32(regs.AFE_CTRL1, regs.R_SYM_WLCMAC1_ALL_EN);
        io.clr32(regs.FEN_RST_ENABLE, regs.R_SYM_ISO_CMAC12PP);
        io.set32(regs.FEN_RST_ENABLE, regs.CMAC1_FEN);
        io.set32(regs.CK_EN + regs.CMAC1_OFFSET, regs.CK_EN_SET);
        io.set32(regs.CMAC_FUNC_EN + regs.CMAC1_OFFSET, regs.CMAC_FUNC_EN_SET);
    }
}

/// The host's DMA on (`rtw89_mac_ctrl_hci_dma_trx`, and the same bits as
/// `rtw89_mac_hci_func_en_be`).
pub fn hciDmaEnable(io: anytype) void {
    io.set32(regs.HCI_FUNC_EN, regs.HCI_TXDMA_EN | regs.HCI_RXDMA_EN);
}

/// The BB MCU's registers before its firmware (`bb_mcu0_init_reg`).
const BBMCU0_INIT = [_][2]u32{
    .{ 0x6990, 0x0000_0000 }, .{ 0x6994, 0x0000_0000 }, .{ 0x6998, 0x0000_0000 },
    .{ 0x6820, 0xFFFF_FFFE }, .{ 0x6800, 0xC000_0FFE }, .{ 0x6808, 0x7654_3210 },
    .{ 0x6814, 0xBFBF_B000 }, .{ 0x6818, 0x0478_C009 }, .{ 0x6800, 0xC000_0FFF },
    .{ 0x6820, 0xFFFF_FFFF },
};

/// The baseband of PHY 0 held for its MCU's firmware
/// (`rtw8922a_bb_preinit`).
pub fn bbPreinit(io: anytype) void {
    io.mask32(regs.DMAC_SYS_CR32B, regs.DMAC_BB_PHY0_MASK, 0x7FF9);
    io.mask32(regs.FEN_RST_ENABLE, regs.FEN_BB_IP_RSTN, 0);
    io.mask32(regs.FEN_RST_ENABLE, regs.FEN_BBPLAT_RSTB, 0);
    io.mask32(regs.FEN_RST_ENABLE, regs.FEN_BB_IP_RSTN, 1);
    io.mask32(regs.FEN_RST_ENABLE, regs.BOOT_RDY0, 0);
    io.mask32(regs.MEM_PWR_CTRL, regs.MEM_BBMCU0_DS, 0);
    io.delayUs(1);
    for (BBMCU0_INIT) |r| io.w32(r[0] + regs.BBMCU_ADDR_OFFSET, r[1]);
}

fn checkMacEnabled(io: anytype) Error!void {
    const want = regs.MAC_FUNC_EN | regs.DMAC_FUNC_EN_BIT;
    const v = io.r32(regs.DMAC_FUNC_EN);
    if (v == 0xFFFF_FFFF or v == 0xDEAD_BEEF or v & want != want) return error.MacNotEnabled;
}

/// The packet memories' quotas while the firmware is downloaded
/// (`rtw8922a_dle_mem_pcie[RTW89_QTA_DLFW]`): WDE's least and most pages
/// of its five queues (the WLAN CPU's from the normal mode's), PLE's of
/// its thirteen.
const WDE_QTA_DLFW = [5][2]u32{ .{ 0, 0 }, .{ 6, 6 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } };
const PLE_QTA_DLFW = [13]u32{ 0, 0, 32, 256, 0, 0, 0, 0, 0, 0, 1, 0, 0 };
/// The H2C channel's pages while the firmware is downloaded
/// (`hfc_prec_cfg_c2`): 256, which its 6-bit field cannot hold; Linux
/// writes it masked, which is 0, and so does this.
const H2C_PREC_DLFW: u32 = 256;

/// The DMAC made ready for the download (`rtw89_mac_dmac_pre_init`): the
/// host's DMA, the DMA mode, the packet memories (DLE) in their download
/// sizes, and the host's flow control (HFC) for the H2C channel alone.
pub fn dmacPreInit(io: anytype) Error!void {
    hciDmaEnable(io);
    io.mask32(regs.HAXI_INIT_CFG1, regs.DMA_MODE_MASK, regs.DMA_MOD_PCIE_NO_DATA_CPU);
    io.clr32(regs.HAXI_DMA_STOP1, regs.TX_STOP1_MASK);
    io.set32(regs.DMAC_TABLE_CTRL, regs.DMAC_ADDR_MODE);

    // DLE (`rtw89_mac_dle_init`, `RTW89_QTA_DLFW`).
    try checkMacEnabled(io);
    io.clr32(regs.DMAC_FUNC_EN, regs.DLE_WDE_EN | regs.DLE_PLE_EN);
    io.set32(regs.DMAC_CLK_EN, regs.DLE_WDE_CLK_EN | regs.DLE_PLE_CLK_EN);
    var v = io.r32(regs.WDE_PKTBUF_CFG);
    v = replace(v, regs.PAGE_SEL_MASK, regs.WDE_PAGE_SEL_64);
    v = replace(v, regs.START_BOUND_MASK, 0);
    v = replace(v, regs.FREE_PAGE_NUM_MASK, 0);
    io.w32(regs.WDE_PKTBUF_CFG, v);
    v = io.r32(regs.PLE_PKTBUF_CFG);
    v = replace(v, regs.PAGE_SEL_MASK, regs.PLE_PAGE_SEL_128);
    v = replace(v, regs.START_BOUND_MASK, 212992 / regs.DLE_BOUND_UNIT);
    v = replace(v, regs.FREE_PAGE_NUM_MASK, 2928);
    io.w32(regs.PLE_PKTBUF_CFG, v);
    for (WDE_QTA_DLFW, 0..) |q, i| {
        io.w32(regs.WDE_QTA0_CFG + 4 * @as(u32, @intCast(i)), regs.field(regs.QTA_MIN_MASK, q[0]) | regs.field(regs.QTA_MAX_MASK, q[1]));
    }
    for (PLE_QTA_DLFW, 0..) |q, i| {
        io.w32(regs.PLE_QTA0_CFG + 4 * @as(u32, @intCast(i)), regs.field(regs.QTA_MIN_MASK, q) | regs.field(regs.QTA_MAX_MASK, q));
    }
    io.set32(regs.DMAC_FUNC_EN, regs.DLE_WDE_EN | regs.DLE_PLE_EN);
    _ = try io.poll32(regs.WDE_INI_STATUS, regs.DLE_MGN_INI_RDY, regs.DLE_MGN_INI_RDY, 1, 2000);
    _ = try io.poll32(regs.PLE_INI_STATUS, regs.DLE_MGN_INI_RDY, regs.DLE_MGN_INI_RDY, 1, 2000);

    // HFC (`rtw89_mac_hfc_init(reset, !en, h2c_en)`).
    try checkMacEnabled(io);
    hfcEnable(io, false, false);
    io.w32(regs.CH_PAGE_CTRL, regs.field(regs.PREC_PAGE_CH12_MASK, H2C_PREC_DLFW));
    hfcEnable(io, false, true);
}

fn hfcEnable(io: anytype, en: bool, h2c_en: bool) void {
    var v = io.r32(regs.HCI_FC_CTRL);
    v = if (en) v | regs.HCI_FC_EN else v & ~regs.HCI_FC_EN;
    v = if (h2c_en) v | regs.HCI_FC_CH12_EN else v & ~regs.HCI_FC_CH12_EN;
    io.w32(regs.HCI_FC_CTRL, v);
}

fn replace(v: u32, mask: u32, x: u32) u32 {
    return (v & ~mask) | regs.field(mask, x);
}

/// The firmware's start not held by a calibration delay
/// (`rtw89_mac_fwdl_preconfig_be`).
pub fn fwdlPreconfig(io: anytype) void {
    io.clr32(regs.FW_AUTO_CAL_DELAY, regs.WCPU_FW_DELAY_COUNT_VALID);
    io.mask32(regs.FW_AUTO_CAL_DELAY, regs.WCPU_FW_DELAY_COUNT_MASK, 0);
}

/// The WLAN CPU held in reset (`rtw89_mac_disable_cpu_be`).
pub fn disableCpu(io: anytype) void {
    io.clr32(regs.PLATFORM_ENABLE, regs.WCPU_EN);
    io.set32(regs.PLATFORM_ENABLE, regs.HOLD_AFTER_RESET);
    io.set32(regs.PLATFORM_ENABLE, regs.WCPU_EN);
    io.w32(regs.WCPU_FW_CTRL, io.r32(regs.WCPU_FW_CTRL) & regs.RUN_ENV_MASK);
    io.set32(regs.DCPU_PLATFORM_ENABLE, regs.DCPU_PLATFORM_EN);
    io.w32(regs.UDM0, 0);
    io.w32(regs.HALT_C2H, 0);
    io.w32(regs.UDM2, 0);
}

/// What the WLAN CPU's debug registers held before its boot (Linux only
/// warns of them): left for the log.
pub const BootLeftovers = struct { halt_c2h: u32, udm1: u32, udm2: u32 };

/// The WLAN CPU started in download mode, with the BB MCU's download
/// (`rtw89_mac_fwdl_enable_wcpu_be` with `dlfw`, `include_bb`).
pub fn enableWcpu(io: anytype, cv: u8) BootLeftovers {
    io.set32(regs.WCPU_FW_CTRL, regs.WLANCPU_FWDL_EN | regs.BBMCU0_FWDL_EN);
    const left: BootLeftovers = .{
        .halt_c2h = io.r32(regs.HALT_C2H),
        .udm1 = io.r32(regs.UDM1),
        .udm2 = io.r32(regs.UDM2),
    };
    io.w32(regs.UDM1, 0);
    io.w32(regs.UDM2, 0);
    io.w32(regs.BOOT_DBG, 0);
    io.w32(regs.HALT_H2C, 0);
    io.w32(regs.HALT_C2H, 0);
    io.w32(regs.HALT_H2C_CTRL, 0);
    io.w32(regs.HALT_C2H_CTRL, 0);
    _ = io.r32(regs.HISR0);
    io.w32(regs.HISR0, regs.HALT_C2H_INT);
    io.set32(regs.SYS_CLK_CTRL, regs.CPU_CLK_EN);
    io.clr32(regs.SYS_CFG5, regs.WDT_WAKE_PCIE_EN | regs.WDT_WAKE_USB_EN);
    io.clr32(regs.WCPU_FW_CTRL, regs.WDT_PLT_RST_EN | regs.WCPU_ROM_CUT_GET);
    io.w32(regs.SECURE_BOOT_MALLOC_INFO, 0);
    io.clr32(regs.GPIO_MUXCFG, regs.BOOT_MODE);
    io.mask32(regs.WCPU_FW_CTRL, regs.WCPU_ROM_CUT_VAL_MASK, @as(u32, cv) + 1);
    io.mask16(regs.BOOT_REASON, regs.BOOT_REASON_MASK, 0);
    io.clr32(regs.PLATFORM_ENABLE, regs.WCPU_EN);
    io.clr32(regs.PLATFORM_ENABLE, regs.HOLD_AFTER_RESET);
    io.set32(regs.PLATFORM_ENABLE, regs.WCPU_EN);
    return left;
}

/// Wait for the CPU's path for H2C commands (`h2c`) or for the
/// download's data (`rtw89_fwdl_check_path_ready_be`).
pub fn waitPathReady(io: anytype, h2c: bool) Error!void {
    const bit = if (h2c) regs.H2C_PATH_RDY else regs.DLFW_PATH_RDY;
    _ = try io.poll32(regs.WCPU_FW_CTRL, bit, bit, 1, 1_000_000);
}

/// What the download waits for (`enum rtw89_fwdl_check_type`).
pub const Check = enum { wcpu_fwdl_done, bb0_fwdl_done, freertos_done };

/// The download's states (`enum rtw89_fwdl_status`).
pub const FWDL_INIT_RDY: u8 = 7;
const FWDL_CHECKSUM_FAIL: u8 = 2;
const FWDL_SECURITY_FAIL: u8 = 3;
const FWDL_CV_NOT_MATCH: u8 = 4;
/// The register's state field to `enum rtw89_fwdl_status` (`fwdl_status_map`).
const STATUS_MAP = [_]u8{ 0, 1, 6, 7, 2, 3, 3, 4, 5, 5 };

/// The download's state as `check` sees it (`fwdl_get_status_be`).
pub fn fwdlStatus(io: anytype, check: Check) u8 {
    const v = io.r32(regs.WCPU_FW_CTRL);
    const pass = switch (check) {
        .wcpu_fwdl_done => v & regs.WLANCPU_FWDL_EN == 0,
        .bb0_fwdl_done => v & regs.BBMCU0_FWDL_EN == 0,
        .freertos_done => false,
    };
    if (pass) return FWDL_INIT_RDY;
    const st = regs.get(regs.WCPU_FWDL_STATUS_MASK, v);
    return if (st < STATUS_MAP.len) STATUS_MAP[st] else @intCast(st);
}

/// How long the download's states are waited for (`FWDL_WAIT_CNT`, in
/// microseconds).
pub const FWDL_WAIT_US = 400_000;

/// Wait until `check` reads ready (`rtw89_fw_check_rdy`).
pub fn checkReady(io: anytype, check: Check) Error!void {
    const end = io.bus.nowUs() + FWDL_WAIT_US;
    while (true) {
        const st = fwdlStatus(io, check);
        if (st == FWDL_INIT_RDY) return;
        if (io.bus.nowUs() >= end) {
            return switch (st) {
                FWDL_CHECKSUM_FAIL, FWDL_SECURITY_FAIL, FWDL_CV_NOT_MATCH => error.FirmwareRejected,
                else => error.Timeout,
            };
        }
        io.delayUs(1);
    }
}
