//! The RTL8922AE's firmware halted, or its watchdog ran out: what Linux's
//! `rtw89` reads then (`rtw89_mac_get_err_status` in `mac.c`) and how it
//! classes it (`rtw89_ser_notify` in `ser.c`).
//!
//! Linux recovers by three levels: an L0 error the firmware handles alone
//! (the driver only hears of it); an L1 error by a dance of the driver and
//! the firmware (TX and RX stopped, the rings reset, the firmware told at
//! each step); an L2 error, the watchdog and a firmware crash by
//! restarting the whole card (`ieee80211_restart_hw`). This driver does
//! the first and the last: an L0 error is logged and counted; every other
//! one, L1 included, is taken as Linux takes an L2: the card is powered
//! off, the error reported, and the program ends, so that the kernel
//! takes the radio's station away with its driver. Starting the driver
//! again is the restart.

const std = @import("std");
const regs = @import("rtw89_regs.zig");

/// `RTW89_ERROR_SCENARIO`'s kinds, and the codes they are given.
const SCENARIO_RXI300: u32 = 1;
const SCENARIO_CPU_EXCEPTION: u32 = 2;
const SCENARIO_ASSERTION: u32 = 3;

/// The error codes (`enum mac_ax_err_info`) the classing looks at.
pub const ERR_L0_ERR_CMAC0: u32 = 0x0001;
pub const ERR_L0_ERR_CMAC1: u32 = 0x0002;
pub const ERR_L0_RESET_DONE: u32 = 0x0003;
pub const ERR_L0_PROMOTE_TO_L1: u32 = 0x0010;
pub const ERR_L1_PREERR_DMAC: u32 = 0x0999;
pub const ERR_L1_ERR_DMAC: u32 = 0x1000;
pub const ERR_L1_RESET_DISABLE_DMAC_DONE: u32 = 0x1001;
pub const ERR_L1_RESET_RECOVERY_DONE: u32 = 0x1002;
pub const ERR_L1_PROMOTE_TO_L2: u32 = 0x1010;
pub const ERR_L2_ERR_AH_DMA: u32 = 0x2000;
pub const ERR_L2_ERR_WDT_TIMEOUT_INT: u32 = 0x2599;
pub const ERR_CPU_EXCEPTION: u32 = 0x3000;
pub const ERR_ASSERTION: u32 = 0x4000;
pub const ERR_RXI300: u32 = 0x5000;
const ERR_MAX: u32 = 0x5001;

/// How an error is recovered (`enum ser_evt`, folded).
pub const Level = enum {
    /// The firmware's own (`SER_EV_L0_RESET`).
    l0,
    /// With the driver (`SER_EV_L1_*`, `SER_EV_DO_RECOVERY`,
    /// `SER_EV_MAC_RESET_DONE`).
    l1,
    /// The whole card again (`SER_EV_L2_RESET`).
    l2,
    /// A code Linux does not know (it only warns).
    unknown,
};

/// `rtw89_ser_notify`'s classing.
pub fn level(err: u32) Level {
    return switch (err) {
        ERR_L0_ERR_CMAC0, ERR_L0_ERR_CMAC1, ERR_L0_RESET_DONE => .l0,
        ERR_L1_PREERR_DMAC, ERR_L1_ERR_DMAC, ERR_L0_PROMOTE_TO_L1, ERR_L1_RESET_DISABLE_DMAC_DONE, ERR_L1_RESET_RECOVERY_DONE => .l1,
        else => if (err == ERR_L1_PROMOTE_TO_L2 or (err >= ERR_L2_ERR_AH_DMA and err <= ERR_MAX)) .l2 else .unknown,
    };
}

/// The firmware's error code (`rtw89_mac_get_err_status`, for a firmware
/// below 0.35.100.0, which has no `SER_POST_RECOVER_DMAC`): its control
/// register waited for (up to 100 ms), the code read, both registers
/// cleared, a crash's scenario made its code. Null when none came.
pub fn errStatus(io: anytype) ?u32 {
    const end_us = io.bus.nowUs() + 100_000;
    while (io.r32(regs.HALT_C2H_CTRL) == 0) {
        if (io.bus.nowUs() >= end_us) return null;
        io.delayUs(1000);
    }
    var err = io.r32(regs.HALT_C2H);
    io.w32(regs.HALT_C2H_CTRL, 0);
    switch (err >> 28) {
        SCENARIO_CPU_EXCEPTION => err = ERR_CPU_EXCEPTION,
        SCENARIO_ASSERTION => err = ERR_ASSERTION,
        SCENARIO_RXI300 => err = ERR_RXI300,
        else => {},
    }
    io.w32(regs.HALT_C2H, 0);
    return err;
}

/// What a halt or watchdog interrupt came to: the error code (the
/// watchdog's own for a watchdog) and its level.
pub const Halt = struct {
    err: u32,
    level: Level,

    /// The card must stop: an L1 or L2 error. (An L0 error is the
    /// firmware's; a code Linux does not know it only warns of.)
    pub fn fatal(h: Halt) bool {
        return h.level == .l1 or h.level == .l2;
    }
};

/// The halt bits of an interrupt acted on as Linux's thread does
/// (`rtw89_pci_interrupt_threadfn`): a halt's code read first, then the
/// watchdog's fixed code; the worse of the two. Null for neither, or a
/// halt whose code never came and no watchdog.
pub fn onInterrupt(io: anytype, halt_c2h: bool, watchdog: bool) ?Halt {
    var h: ?Halt = null;
    if (halt_c2h) {
        if (errStatus(io)) |err| h = .{ .err = err, .level = level(err) };
    }
    if (watchdog and (h == null or !h.?.fatal())) h = .{ .err = ERR_L2_ERR_WDT_TIMEOUT_INT, .level = .l2 };
    return h;
}
