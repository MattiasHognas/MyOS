//! The RTL8922AE's second band (DBCC: two MACs and two PHYs at once), as
//! Linux's `rtw89` enables it on every BE chip while the MAC is set up
//! (`band1_enable_be` in `mac_be.c`, from `trx_init_be`; `rtw89_core_init`
//! sets `dbcc_en` and the `RTW89_QTA_DBCC` quotas for these chips).
//!
//! In order: the first band's sender idle; the packet memories' quotas
//! given again and the pages the first band may use counted anew; the
//! second band's preload; its CMAC powered, its clocks and functions on,
//! and set up as the first (`cmacInit` at its registers, `band1_offset`
//! above the first's); its BB out of reset; its CMAC's interrupt masks.
//! The firmware is told after (`H2C_FUNC_NOTIFY_DBCC`, `notifyBody`).
//!
//! Only the MAC's registers are written, through the one write path
//! (`rtw89_io.zig`).

const regs = @import("rtw89_regs.zig");
const init = @import("rtw89_init.zig");

pub const Error = init.Error;

/// The firmware's command (`rtw89_fw_h2c_notify_dbcc`: class
/// `H2C_CL_MAC_MEDIA_RPT`, a done acknowledgement asked for).
pub const H2C_CL_MAC_MEDIA_RPT: u32 = 0x8;
pub const H2C_FUNC_NOTIFY_DBCC: u32 = 0x5;

/// The second band's CMAC power and BB reset bits (`B_BE_FEN_BB1*`).
pub const FEN_BB1PLAT_RSTB = regs.bit(8);
pub const FEN_BB1_IP_RSTN = regs.bit(9);

/// A band's sender, busy while it sends (`R_BE_PTCL_TX_CTN_SEL`).
const PTCL_TX_CTN_SEL: u32 = 0x108EC;
const PTCL_BUSY = regs.bit(7);

/// PLE's count of available pages per quota (`R_BE_PLE_BUFMGN_CTL`).
pub const PLE_BUFMGN_CTL: u32 = 0x9010;
pub const PLE_AVAL_UPD_REQ = regs.bit(29);
pub const PLE_AVAL_UPD_QTAID_MASK = regs.genmask(27, 24);
/// `enum rtw89_mac_dle_ple_quota_id`.
pub const PLE_QTAID_B0_TXPL: u32 = 0;
pub const PLE_QTAID_B1_TXPL: u32 = 1;
pub const PLE_QTAID_CMAC0_RX: u32 = 6;
pub const PLE_QTAID_CMAC1_RX: u32 = 7;

/// The firmware command's body: on or off.
pub fn notifyBody(en: bool) [4]u8 {
    return .{ @intFromBool(en), 0, 0, 0 };
}

/// `tx_idle_poll_band_be`: the band's CMAC on and its sender idle (every
/// 30 us, for at most 66 ms).
pub fn txIdlePoll(io: anytype, b: init.Band) Error!void {
    try init.checkCmac(io, b);
    const r = init.bandReg(PTCL_TX_CTN_SEL, b);
    const end = io.bus.nowUs() + 66_000;
    while (io.r8(r) & PTCL_BUSY != 0) {
        if (io.bus.nowUs() >= end) return error.Timeout;
        io.delayUs(30);
    }
}

/// `dle_upd_qta_aval_page_be` for PLE: the card counts a quota's pages
/// anew.
fn updateAvail(io: anytype, qtaid: u32) Error!void {
    io.mask32(PLE_BUFMGN_CTL, PLE_AVAL_UPD_QTAID_MASK, qtaid);
    io.set32(PLE_BUFMGN_CTL, PLE_AVAL_UPD_REQ);
    _ = try io.poll32(PLE_BUFMGN_CTL, PLE_AVAL_UPD_REQ, 0, 1, 2000);
}

/// `rtw89_mac_dle_quota_change`: the quotas of the mode given again (the
/// DBCC table is the one the DLE was set up with), and the first band's
/// TX and RX pages counted anew with the second on, the second's with it
/// off (`dle_quota_change_be`).
pub fn quotaChange(io: anytype, cfg: *const init.DleConfig, band1_en: bool) Error!void {
    init.quotaCfg(io, cfg);
    if (band1_en) {
        try updateAvail(io, PLE_QTAID_B0_TXPL);
        try updateAvail(io, PLE_QTAID_CMAC0_RX);
    } else {
        try updateAvail(io, PLE_QTAID_B1_TXPL);
        try updateAvail(io, PLE_QTAID_CMAC1_RX);
    }
}

/// `cmac_pwr_en_be(RTW89_MAC_1, true)`: the second CMAC's power on, if
/// it is not.
fn cmac1PowerOn(io: anytype) void {
    if (io.r32(regs.FEN_RST_ENABLE) & regs.CMAC1_FEN != 0) return;
    io.set32(regs.AFE_CTRL1, regs.R_SYM_WLCMAC1_ALL_EN);
    io.clr32(regs.FEN_RST_ENABLE, regs.R_SYM_ISO_CMAC12PP);
    io.set32(regs.FEN_RST_ENABLE, regs.CMAC1_FEN);
}

/// `cmac_func_en_be(RTW89_MAC_1, true)`: its clocks and functions.
fn cmac1FuncOn(io: anytype) void {
    io.set32(init.bandReg(regs.CK_EN, 1), regs.CK_EN_SET);
    io.set32(init.bandReg(regs.CMAC_FUNC_EN, 1), regs.CMAC_FUNC_EN_SET);
}

/// `band1_enable_be`.
pub fn band1Enable(io: anytype, cv: u8) Error!void {
    try txIdlePoll(io, 0);
    try quotaChange(io, &init.DLE_SCC, true);
    init.preloadInit(io, 1);
    cmac1PowerOn(io);
    cmac1FuncOn(io);
    try init.cmacInit(io, cv, 1);
    // `dbcc_bb_ctrl_be(true)`.
    io.set32(regs.FEN_RST_ENABLE, FEN_BB1PLAT_RSTB | FEN_BB1_IP_RSTN);
    init.enableImr(io, &init.IMR_CMAC, 1);
}
