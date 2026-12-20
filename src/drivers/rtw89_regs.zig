//! The RTL8922AE's registers the driver uses (`rtw89_*.zig`), with their
//! bits: the addresses and values are the card's, as Linux's `rtw89`
//! names them (`reg.h`, `pci.h`, `mac.h`), taken as used and no more.
//! Imports nothing.
//!
//! What is not here on purpose: any bit that makes the efuse controller
//! program a word. The efuse is the card's one-time memory (its MAC
//! address, calibration, the secure-boot key choice); a word written there
//! is there for ever. The driver only reads it, and `rtw89_io.zig`
//! refuses any write that would program it.

pub fn bit(comptime n: u5) u32 {
    return @as(u32, 1) << n;
}

/// A mask of bits `lo` to `hi`, both included.
pub fn genmask(comptime hi: u5, comptime lo: u5) u32 {
    return (@as(u32, 0xFFFF_FFFF) >> (31 - hi)) & ~((@as(u32, 1) << lo) - 1);
}

/// `v` put in the field `mask` (`FIELD_PREP`).
pub fn field(mask: u32, v: u32) u32 {
    return (v << @intCast(@ctz(mask))) & mask;
}

/// The field `mask` of `v` (`FIELD_GET`).
pub fn get(mask: u32, v: u32) u32 {
    return (v & mask) >> @intCast(@ctz(mask));
}

// The PCI ids it drives: the RTL8922AE and its variant.
pub const VENDOR_REALTEK: u16 = 0x10EC;
pub const DEVICE_8922AE: u16 = 0x8922;
pub const DEVICE_8922AE_VS: u16 = 0x892B;
/// The BAR its registers are in.
pub const BAR: u8 = 2;

// System control, power.
pub const SYS_ISO_CTRL: u32 = 0x0000;
pub const PWC_EV2EF_B = bit(15);
pub const PWC_EV2EF_S = bit(14);
pub const ISO_EB2CORE = bit(8);

pub const SYS_PW_CTRL: u32 = 0x0004;
pub const XTAL_OFF_A_DIE = bit(22);
pub const DIS_WLBT_PDNSUSEN_SOPC = bit(18);
pub const RDY_SYSPWR = bit(17);
pub const EN_WLON = bit(16);
pub const APDM_HPDN = bit(15);
pub const PSUS_OFF_CAPC_EN = bit(14);
pub const AFSM_PCIE_SUS_EN = bit(12);
pub const AFSM_WLSUS_EN = bit(11);
pub const APFM_SWLPS = bit(10);
pub const APFM_OFFMAC = bit(9);
pub const APFN_ONMAC = bit(8);

pub const SYS_CLK_CTRL: u32 = 0x0008;
pub const CPU_CLK_EN = bit(14);

pub const SYS_WL_EFUSE_CTRL: u32 = 0x000A;
pub const AUTOLOAD_SUS = bit(5);

pub const SYS_PAGE_CLK_GATED: u32 = 0x000C;
pub const CPHY_POWER_READY_CHK = bit(24);
pub const PCIE_PRST_DEBUNC_PERIOD_MASK = genmask(23, 22);
pub const SYM_PRST_DEBUNC_SEL = bit(21);
pub const CPHY_AUXCLK_OP = bit(20);
pub const SOP_OFFPOOBS_PC = bit(18);

pub const ANAPAR_POW_MAC: u32 = 0x0016;
pub const POW_PC_LDO_PORT0: u32 = bit(2);
pub const POW_PC_LDO_PORT1: u32 = bit(3);

pub const SYS_ADIE_PAD_PWR_CTRL: u32 = 0x0018;
pub const SYM_PADPDN_WL_RFC1_1P3 = bit(6);
pub const SYM_PADPDN_WL_RFC0_1P3 = bit(5);

/// The efuse's controller: the word's address and, when it has read it,
/// `EF_RDY`. Reading a word is writing its address with `EF_RDY` clear;
/// the same register written with `EF_RDY` set (or another mode) programs
/// one, which the driver never does (`rtw89_io.zig`).
pub const EFUSE_CTRL: u32 = 0x0030;
pub const EF_MODE_SEL_MASK = genmask(31, 30);
pub const EF_RDY = bit(29);
pub const EF_ADDR_MASK = genmask(15, 0);
/// The word read (and the word a program would write: never written).
pub const EFUSE_CTRL_1: u32 = 0x0034;

pub const GPIO_MUXCFG: u32 = 0x0040;
pub const BOOT_MODE = bit(19);

pub const WL_BT_PWR_CTRL: u32 = 0x0068;
pub const BT_DISN_EN = bit(16);

pub const SYS_SDIO_CTRL: u32 = 0x0070;
pub const PCIE_DIS_L2_CTRL_LDO_HCI = bit(15);
pub const PCIE_DIS_L2_RTK_PERST = bit(14);
pub const PCIE_FORCE_IBX_EN = bit(12);

pub const HCI_OPT_CTRL: u32 = 0x0074;
pub const HCI_WLAN_IO_ST = bit(31);
pub const HCI_WLAN_IO_EN = bit(28);
pub const HAXIDMA_IO_ST = bit(27);
pub const HAXIDMA_BACKUP_RESTORE_ST = bit(26);
pub const HAXIDMA_IO_EN = bit(24);
pub const WAKE_CTRL = bit(23);

pub const FEN_RST_ENABLE: u32 = 0x0084;
pub const R_SYM_ISO_ADDA_P12PP = bit(21);
pub const R_SYM_ISO_ADDA_P02PP = bit(20);
pub const BOOT_RDY0 = bit(2);
pub const FEN_BB_IP_RSTN = bit(1);
pub const FEN_BBPLAT_RSTB = bit(0);

pub const PLATFORM_ENABLE: u32 = 0x0088;
pub const HOLD_AFTER_RESET = bit(11);
pub const WCPU_EN = bit(1);
pub const PLATFORM_EN = bit(0);

pub const WLLPS_CTRL: u32 = 0x0090;
pub const FORCE_LEAVE_LPS = bit(3);
pub const DIS_WLBT_LPSEN_LOPC = bit(1);

pub const WLRESUME_CTRL: u32 = 0x0094;
pub const LPSROP_CMAC1 = bit(13);
pub const LPSROP_CMAC0 = bit(12);

pub const SYSON_FSM_MON: u32 = 0x00A0;
pub const WLAN_FSM_MASK: u32 = 0xFF_FFFF;
pub const WLAN_FSM_SET: u32 = 0x400_0000;
pub const WLAN_FSM_STATE_MASK: u32 = 0x1FF;

/// The efuse's timing and test settings. Of its bits the driver changes
/// two: `EF_BURST` around its reads and `R_SYM_AUTOLOAD_WITH_PMC_SEL` (how
/// the card loads its efuse after power-up); the others (the program and
/// test modes) never (`rtw89_io.zig`).
pub const EFUSE_CTRL_2: u32 = 0x00A4;
pub const R_SYM_AUTOLOAD_WITH_PMC_SEL = bit(24);
pub const EF_BURST = bit(19);

pub const SCOREBOARD: u32 = 0x00AC;
pub const NOTIFY_TP_MAJOR: u8 = 0x81;
pub const NOTIFY_PWR_MAJOR: u8 = 0x80;

pub const PMC_DBG_CTRL2: u32 = 0x00CC;
pub const SYSON_DIS_PMCR_WRMSK: u32 = bit(2);

pub const MEM_PWR_CTRL: u32 = 0x00D0;
pub const MEM_BBMCU0_DS = bit(17);

pub const SYS_CFG1: u32 = 0x00F0;
pub const CHIP_VER_MASK = genmask(15, 12);
pub const SYS_CHIPINFO: u32 = 0x00FC;
pub const HW_ID_MASK = genmask(7, 0);

// The WLAN CPU and its firmware's download.
pub const HALT_H2C_CTRL: u32 = 0x0160;
pub const HALT_C2H_CTRL: u32 = 0x0164;
pub const HALT_H2C: u32 = 0x0168;
pub const HALT_C2H: u32 = 0x016C;
pub const SYS_CFG5: u32 = 0x0170;
pub const WDT_WAKE_PCIE_EN = bit(10);
pub const WDT_WAKE_USB_EN = bit(9);
pub const SECURE_BOOT_MALLOC_INFO: u32 = 0x0184;
pub const FW_AUTO_CAL_DELAY: u32 = 0x0188;
pub const WCPU_FW_DELAY_COUNT_VALID = bit(15);
pub const WCPU_FW_DELAY_COUNT_MASK = genmask(14, 0);
pub const FWS0IMR: u32 = 0x0190;
pub const FWS0ISR: u32 = 0x0194;
pub const FS_GPIOA_INT = bit(10);
pub const HISR0: u32 = 0x01A4;
pub const HALT_C2H_INT = bit(21);

pub const WCPU_FW_CTRL: u32 = 0x01E0;
pub const RUN_ENV_MASK = genmask(31, 30);
pub const WCPU_FWDL_STATUS_MASK = genmask(29, 26);
pub const WDT_PLT_RST_EN = bit(17);
pub const BBMCU1_FWDL_EN = bit(12);
pub const BBMCU0_FWDL_EN = bit(11);
pub const DATACPU_FWDL_EN = bit(10);
pub const WLANCPU_FWDL_EN = bit(9);
pub const WCPU_ROM_CUT_GET = bit(8);
pub const WCPU_ROM_CUT_VAL_MASK = genmask(7, 4);
pub const H2C_PATH_RDY = bit(1);
pub const DLFW_PATH_RDY = bit(0);
pub const BOOT_REASON: u32 = 0x01E6;
pub const BOOT_REASON_MASK: u32 = genmask(2, 0);

pub const UDM0: u32 = 0x01F0;
pub const UDM1: u32 = 0x01F4;
pub const UDM2: u32 = 0x01F8;

pub const AFE_ON_CTRL1: u32 = 0x0244;
pub const REG_CK_MON_CK960M_EN = bit(28);

/// The serial port to the crystal's and analog parts' own registers
/// (XTAL SI): an offset, a value and its mask, and the command bit that
/// clears when it is done.
pub const WLAN_XTAL_SI_CTRL: u32 = 0x0270;
pub const XTAL_SI_CMD_POLL = bit(31);
pub const XTAL_SI_CHIPID_MASK = genmask(30, 28);
pub const XTAL_SI_MODE_MASK = genmask(25, 24);
pub const XTAL_SI_BITMASK_MASK = genmask(23, 16);
pub const XTAL_SI_DATA_MASK = genmask(15, 8);
pub const XTAL_SI_ADDR_MASK = genmask(7, 0);
pub const XTAL_SI_NORMAL_WRITE: u32 = 0;
pub const XTAL_SI_NORMAL_READ: u32 = 1;

/// The XTAL SI's own registers the driver uses.
pub const XtalSi = struct {
    pub const XREF_RF1: u8 = 0x2D;
    pub const XREF_RF2: u8 = 0x2E;
    pub const CV: u8 = 0x41;
    pub const ACV_MASK: u8 = 0x0F;
    /// The port to the analog die's efuse (address low, control and
    /// mode, the byte read): the RTL8922A has no efuse there, and the
    /// driver never touches it (`rtw89_io.zig` refuses).
    pub const EFUSE_LOW_ADDR: u8 = 0x62;
    pub const EFUSE_CTRL: u8 = 0x63;
    pub const EFUSE_READ_VAL: u8 = 0x7A;
    pub const WL_RFC_S0: u8 = 0x80;
    pub const WL_RFC_S1: u8 = 0x81;
    pub const ANAPAR_WL: u8 = 0x90;
    pub const SRAM_CTRL: u8 = 0xA1;
    pub const SRAM_DIS: u8 = 1 << 1;
    pub const PLL: u8 = 0xE0;
    pub const PLL_1: u8 = 0xE1;
    pub const CHIP_ID_L: u8 = 0xFD;
    pub const CHIP_ID_H: u8 = 0xFE;
};

pub const IC_PWR_STATE: u32 = 0x03F0;
pub const WHOLE_SYS_PWR_STE_MASK = genmask(25, 16);
pub const WLMAC_PWR_STE_MASK = genmask(9, 8);
pub const MAC_OFF: u32 = 0;
pub const MAC_ON: u32 = 1;
pub const MAC_LPS: u32 = 2;
pub const SYS_ACT: u32 = 0x220;
pub const WLCPU_PORT_PC: u32 = 0x03FC;

pub const DCPU_PLATFORM_ENABLE: u32 = 0x0888;
pub const DCPU_PLATFORM_EN = bit(0);

// The PCIe glue.
pub const PCIE_FRZ_CLK: u32 = 0x3004;
pub const PCIE_EN_AUX_CLK = bit(0);
pub const PCIE_PS_CTRL: u32 = 0x3008;
pub const CMAC_EXIT_L1_EN = bit(7);
pub const PCIE_MIX_CFG: u32 = 0x300C;
pub const RTK_ASPM_CTRL_MASK = genmask(17, 16);
pub const PCIE_LAT_CTRL: u32 = 0x3044;
pub const SYM_AUX_CLK_SEL = bit(15);
pub const WLAN_WDT_TMR: u32 = 0x3054;
pub const AXIDMA_WDT_TMR: u32 = 0x3060;
pub const AON_WDT_TMR: u32 = 0x306C;
pub const LOCAL_WDT_TMR: u32 = 0x3084;
pub const MDIO_WDT_TMR: u32 = 0x3090;
pub const LA_MODE_WDT_TMR: u32 = 0x309C;
pub const L1_2_CTRL_HCILDO: u32 = 0x3110;
pub const PCIE_DIS_L1_2_CTRL_HCILDO = bit(0);
pub const PL1_DBG_INFO: u32 = 0x3120;
pub const WDT_AR_TMR: u32 = 0x3144;
pub const WDT_AW_TMR: u32 = 0x3150;
pub const WDT_W_TMR: u32 = 0x315C;
pub const WDT_B_TMR: u32 = 0x3164;
pub const WDT_R_TMR: u32 = 0x316C;
pub const SER_PL1_CTRL: u32 = 0x34A8;
pub const PL1_SER_PL1_EN = bit(31);
pub const PL1_TIMER_UNIT_MASK = genmask(19, 17);
pub const PCIE_SER_TIMER_UNIT: u32 = 0x2;
pub const REG_PL1_MASK: u32 = 0x34B0;
pub const SER_PCLKREQ_ACK_MASK = bit(5);
pub const SER_PM_CLK_MASK = bit(4);
pub const SER_LTSSM_IMR = bit(3);
pub const SER_PM_MASTER_IMR = bit(2);
pub const SER_L1SUB_IMR = bit(1);
pub const SER_PMU_IMR = bit(0);
pub const REG_PL1_ISR: u32 = 0x34B4;

/// The PCIe PHY's registers, 16 bits each, per generation of the link.
pub const RAC_LANE0_G1: u32 = 0x3800;
pub const RAC_LANE0_G2: u32 = 0x3900;
pub const RAC_MULT: u32 = 2;
pub const RAC_ANA03: u32 = 0x03;
pub const OOBS_SEN_MASK = genmask(5, 1);
pub const RAC_ANA09: u32 = 0x09;
pub const BAC_OOBS_SEL = bit(4);
pub const RAC_ANA0B: u32 = 0x0B;
pub const MANUAL_LVL_MASK = genmask(8, 5);
pub const RAC_ANA0D: u32 = 0x0D;
pub const OFFSET_CAL_MODE = bit(13);
pub const BAC_RX_TEST_EN = bit(6);
pub const RAC_ANA10: u32 = 0x10;
pub const ADDR_SEL_MASK = genmask(9, 4);
pub const ADDR_SEL_VAL: u32 = 0x3C;
pub const PCIE_BIT_PINOUT_DIS = bit(3);
pub const RAC_ANA19: u32 = 0x19;
pub const PCIE_BIT_RD_SEL = bit(2);
pub const RAC_ANA1F: u32 = 0x1F;
pub const OOBS_LEVEL_MASK = genmask(12, 8);
pub const OFFSET_CAL_MASK = genmask(7, 4);

/// The BB MCU's registers seen from the host.
pub const BBMCU_ADDR_OFFSET: u32 = 0x30000;

// The host interface's DMA engine.
pub const HCI_FUNC_EN: u32 = 0x7880;
pub const HCI_RXDMA_EN = bit(1);
pub const HCI_TXDMA_EN = bit(0);
pub const BOOT_DBG: u32 = 0x78F0;

// The DMAC and its memories (DLE: WDE and PLE).
pub const DMAC_FUNC_EN: u32 = 0x8400;
pub const MAC_FUNC_EN = bit(30);
pub const DMAC_FUNC_EN_BIT = bit(29);
pub const MPDU_PROC_EN = bit(28);
pub const WD_RLS_EN = bit(27);
pub const DLE_WDE_EN = bit(26);
pub const TXPKT_CTRL_EN = bit(25);
pub const STA_SCH_EN = bit(24);
pub const DLE_PLE_EN = bit(23);
pub const PKT_BUF_EN = bit(22);
pub const DMAC_TBL_EN = bit(21);
pub const PKT_IN_EN = bit(20);
pub const DLE_CPUIO_EN = bit(19);
pub const DISPATCHER_EN = bit(18);
pub const BBRPT_EN = bit(17);
pub const MAC_SEC_EN = bit(16);
pub const H_AXIDMA_EN = bit(14);
pub const DMAC_MLO_EN = bit(11);
pub const PLRLS_EN = bit(10);
pub const P_AXIDMA_EN = bit(9);
pub const DLE_DATACPUIO_EN = bit(8);
pub const LTR_CTL_EN = bit(7);
pub const DMAC_CLK_EN: u32 = 0x8404;
pub const DLE_WDE_CLK_EN = bit(26);
pub const DLE_PLE_CLK_EN = bit(23);
pub const DMAC_TABLE_CTRL: u32 = 0x8420;
pub const DMAC_ADDR_MODE = bit(12);
pub const DMAC_SYS_CR32B: u32 = 0x842C;
pub const DMAC_BB_PHY0_MASK = genmask(15, 0);
pub const RX_APPEND_MODE: u32 = 0x8920;

pub const WDE_PKTBUF_CFG: u32 = 0x8C08;
pub const PLE_PKTBUF_CFG: u32 = 0x9008;
pub const PAGE_SEL_MASK = genmask(1, 0);
pub const START_BOUND_MASK = genmask(14, 8);
pub const FREE_PAGE_NUM_MASK = genmask(28, 16);
pub const WDE_PAGE_SEL_64: u32 = 0;
pub const PLE_PAGE_SEL_128: u32 = 1;
pub const DLE_BOUND_UNIT: u32 = 8 * 1024;
/// The quota of queue `i` of each memory: its least and most pages.
pub const WDE_QTA0_CFG: u32 = 0x8C40;
pub const PLE_QTA0_CFG: u32 = 0x9040;
pub const QTA_MIN_MASK = genmask(11, 0);
pub const QTA_MAX_MASK = genmask(27, 16);
pub const WDE_INI_STATUS: u32 = 0x8D00;
pub const PLE_INI_STATUS: u32 = 0x9100;
/// Both of a memory's managers ready.
pub const DLE_MGN_INI_RDY: u32 = bit(1) | bit(0);

pub const CMAC_SHARE_FUNC_EN: u32 = 0xE000;
pub const CMAC_SHARE_EN = bit(30);
pub const RESPBA_EN = bit(2);
pub const ADDRSRCH_EN = bit(1);
pub const BTCOEX_EN = bit(0);
pub const CMAC_FUNC_EN: u32 = 0x10000;
pub const CMAC_EN = bit(30);
pub const CMAC_TXEN = bit(29);
pub const CMAC_RXEN = bit(28);
pub const TXTIME_EN = bit(8);
pub const RESP_PKTCTL_EN = bit(7);
pub const SIGB_EN = bit(6);
pub const PHYINTF_EN = bit(5);
pub const CMAC_DMA_EN = bit(4);
pub const PTCLTOP_EN = bit(3);
pub const SCHEDULER_EN = bit(2);
pub const TMAC_EN = bit(1);
pub const RMAC_EN = bit(0);

// The host's DMA rings (HAXI).
pub const HAXI_INIT_CFG1: u32 = 0xB000;
pub const CFG_WD_PERIOD_IDLE_MASK = genmask(31, 28);
pub const CFG_WD_PERIOD_ACTIVE_MASK = genmask(27, 24);
pub const SET_BDRAM_BOUND = bit(16);
pub const RXQ_RXBD_MODE_MASK = genmask(12, 11);
pub const DMA_MODE_MASK = genmask(10, 8);
pub const DMA_MOD_PCIE_NO_DATA_CPU: u32 = 0;
pub const STOP_AXI_MST = bit(7);
pub const RXDMA_EN = bit(5);
pub const TXDMA_EN = bit(4);
pub const MAX_RXDMA_MASK = genmask(3, 2);
pub const MAX_TXDMA_MASK = genmask(1, 0);
pub const HAXI_DMA_STOP1: u32 = 0xB010;
pub const STOP_WPDMA = bit(31);
/// Channel `n`'s stop bit (`STOP_CHn`), and all 15.
pub fn stopCh(n: u5) u32 {
    return @as(u32, 1) << n;
}
pub const TX_STOP1_MASK: u32 = 0x7FFF;
pub const TXBD_RWPTR_CLR1: u32 = 0xB014;
pub const CLR_ALL_IDX_MASK: u32 = 0x7FFF;
pub const RXBD_RWPTR_CLR1: u32 = 0xB018;
pub const CLR_RXQ0_IDX = bit(0);
pub const CLR_RPQ0_IDX = bit(1);
pub const HAXI_DMA_BUSY1: u32 = 0xB01C;
pub const DMA_BUSY1_CHECK: u32 = 0x7FFF;
pub const RXQ0_BUSY = bit(16);
pub const RPQ0_BUSY = bit(17);
pub const HAXI_EXP_CTRL: u32 = 0xB020;
pub const MAX_TAG_NUM_MASK = genmask(3, 0);
pub const HAXI_MST_WDT_TIMEOUT_SEL: u32 = 0xB02C;
pub const HAXI_MST_WDT_TIMEOUT_SEL_MASK = genmask(4, 0);

/// Channel `ch`'s ring registers (TX 0-12, RX 0 the RXQ and 1 the RPQ):
/// how many descriptors, the host's index (and above it the card's), and
/// the ring's bus address.
pub fn txbdNum(ch: u32) u32 {
    return 0xB030 + 2 * ch;
}
pub fn txbdIdx(ch: u32) u32 {
    return 0xB100 + 4 * ch;
}
pub fn txbdDesaL(ch: u32) u32 {
    return 0xB200 + 8 * ch;
}
pub fn rxbdNum(ch: u32) u32 {
    return 0xB050 + 2 * ch;
}
pub fn rxbdIdx(ch: u32) u32 {
    return 0xB160 + 4 * ch;
}
pub fn rxbdDesaL(ch: u32) u32 {
    return 0xB300 + 8 * ch;
}
/// The card's index in a TX ring's index register.
pub const TXBD_HW_IDX_MASK = genmask(27, 16);
pub const WP_ADDR_H_SEL0_3: u32 = 0xB420;

// The host's flow control of its channels' pages (HFC).
pub const HCI_FC_CTRL: u32 = 0xB700;
pub const HCI_FC_CH12_EN = bit(3);
pub const HCI_FC_EN = bit(0);
pub const CH_PAGE_CTRL: u32 = 0xB704;
pub const PREC_PAGE_CH12_MASK = genmask(21, 16);

// The chip versions (`enum rtw89_cv`).
pub const CHIP_CAV: u8 = 0;
pub const CHIP_CBV: u8 = 1;
pub const CHIP_CCV: u8 = 2;

// The efuse's map: where the RTL8922A keeps what the driver reads, by
// physical address.
pub const EFUSE_PHYSICAL_SIZE: u32 = 0x1300;
/// The secure-boot choice: the external part number, the serial number,
/// and two bytes of key selection.
pub const EFUSE_SEC_START: u32 = 0x1580;
pub const EFUSE_SEC_SIZE: u32 = 4;
/// The chip version (the high nibble), and the thermal calibration.
pub const EFUSE_FV_OFFSET: u32 = 0x17CA;
pub const EFUSE_THERMAL_K_OFFSET: u32 = 0x17CC;
/// The card's MAC address, which the card loads from its efuse at
/// power-up (so a register read, not an efuse read).
pub const EFUSE_MAC_ADDR_PCIE: u32 = 0x3104;

// The CMACs' power and clocks (`cmac_pwr_en_be`, `cmac_func_en_be`).
pub const AFE_CTRL1: u32 = 0x0024;
pub const R_SYM_WLCMAC0_ALL_EN: u32 = genmask(28, 24);
pub const R_SYM_WLCMAC1_ALL_EN: u32 = genmask(4, 0);
pub const R_SYM_ISO_CMAC12PP = bit(25);
pub const R_SYM_ISO_CMAC02PP = bit(24);
pub const CMAC1_FEN = bit(17);
pub const CMAC0_FEN = bit(16);
pub const CK_EN: u32 = 0x10004;
pub const CK_EN_SET: u32 = bit(30) | genmask(8, 0);
pub const CMAC_CRPRT = bit(31);
pub const CMAC_FUNC_EN_SET: u32 = CMAC_EN | CMAC_TXEN | CMAC_RXEN | PHYINTF_EN |
    CMAC_DMA_EN | PTCLTOP_EN | SCHEDULER_EN | TMAC_EN | RMAC_EN | CMAC_CRPRT |
    TXTIME_EN | RESP_PKTCTL_EN | SIGB_EN;
/// The second CMAC's registers: the first's, this far on.
pub const CMAC1_OFFSET: u32 = 0x4000;
