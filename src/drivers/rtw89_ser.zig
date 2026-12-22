//! The RTL8922AE's firmware halted, or its watchdog ran out: what Linux's
//! `rtw89` reads then (`rtw89_mac_get_err_status` in `mac.c`) and how it
//! classes it (`rtw89_ser_notify` in `ser.c`).
//!
//! Linux recovers by three levels: an L0 error the firmware handles alone
//! (the driver only hears of it); an L1 error by a dance of the driver and
//! the firmware (TX and RX stopped, the rings reset, the firmware told at
//! each step: `recoverL1`, Linux's state machine in `ser.c` run in one
//! go); an L2 error, the watchdog and a firmware crash by restarting the
//! whole card (`ieee80211_restart_hw`). For the last, and for an L1
//! recovery the firmware does not follow, the card is powered off, the
//! error reported, and the program ends, so that the kernel takes the
//! radio's station away with its driver. Starting the driver again is
//! the restart.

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

    /// The card must stop: an L2 error. (An L0 error is the firmware's,
    /// an L1 error is recovered from with it; a code Linux does not know
    /// it only warns of.)
    pub fn fatal(h: Halt) bool {
        return h.level == .l2;
    }
};

/// What the driver tells the firmware of a recovery (`enum
/// mac_ax_err_info`'s set values): its DMA is stopped (M2), it may go
/// on (M4), and the answer to an error told ahead (after M0).
pub const SET_L1_DISABLE_EN: u32 = 0x0001;
pub const SET_L1_RCVY_EN: u32 = 0x0002;
pub const SET_L1_RESET_START_DMAC: u32 = 0x000A;
const HALT_H2C_TRIGGER: u32 = 1;

/// `rtw89_mac_set_err_status`: the firmware's last message taken (up to
/// 100 ms), then the new one written and, unless it is a step of a
/// recovery that began with an error told ahead (`quiet`), announced.
pub fn setErrStatus(io: anytype, err: u32, quiet: bool) error{Timeout}!void {
    _ = io.poll32(regs.HALT_H2C_CTRL, 0xFFFF_FFFF, 0, 1000, 100_000) catch return error.Timeout;
    io.w32(regs.HALT_H2C, err);
    if (quiet) return;
    io.w32(regs.HALT_H2C_CTRL, HALT_H2C_TRIGGER);
}

/// Whether an error code begins a recovery with the driver
/// (`ser_idle_st_hdl`'s `SER_EV_L1_RESET_PREPARE` and `SER_EV_L1_RESET`):
/// the codes of its later steps begin nothing by themselves.
pub fn startsL1(err: u32) bool {
    return err == ERR_L1_PREERR_DMAC or err == ERR_L1_ERR_DMAC or err == ERR_L0_PROMOTE_TO_L1;
}

/// How long each step of the firmware's is waited for (`ser_set_alarm`).
pub const STEP_TIMEOUT_US: u64 = 1_000_000;

/// How a recovery ended.
pub const Outcome = enum {
    recovered,
    /// The DMA did not stop.
    dma_stuck,
    /// The firmware did not go on in time (M1, M3 or M5 missing), or told
    /// an error of the next level meanwhile.
    no_m1,
    no_m3,
    no_m5,
};

/// The recovery from an L1 error `err` (`ser_l1_reset_pre_st_hdl`,
/// `ser_reset_trx_st_hdl`, `ser_do_hci_st_hdl`): `hooks` are the
/// driver's parts of it.
///
/// `prehandle` is Linux's `ser->prehandle_l1`, kept by the caller for as
/// long as the driver runs: set by the first error that was told ahead
/// (`ser_l1_reset_pre_st_hdl`) and never cleared again (nothing in
/// `ser.c` does), so that from then on every recovery's M2 and M4 are
/// written without the trigger (`rtw89_mac_set_err_status`), also one
/// whose error came without being told ahead. Deciding it for each
/// recovery would trigger there where Linux does not.
///
/// `hooks.stopDma()` and `hooks.startDma()` are the PCIe side's two
/// steps, `hooks.resetTrx()` gives the rings back to the card and drops
/// what was in flight, `hooks.event(timeout_us)` waits for the firmware's
/// next error code (null: none came), `hooks.enableErrImr()` lets the
/// error interrupts through again.
pub fn recoverL1(io: anytype, err: u32, prehandle: *bool, hooks: anytype) Outcome {
    if (err == ERR_L1_PREERR_DMAC) {
        // The error told ahead: answered, and the error itself waited for.
        prehandle.* = true;
        setErrStatus(io, SET_L1_RESET_START_DMAC, false) catch {};
        if (!waitFor(io, hooks, ERR_L1_ERR_DMAC, ERR_L0_PROMOTE_TO_L1)) return .no_m1;
    }
    hooks.stopDma() catch return .dma_stuck;
    hooks.resetTrx();
    setErrStatus(io, SET_L1_DISABLE_EN, prehandle.*) catch {};
    const m3 = waitFor(io, hooks, ERR_L1_RESET_DISABLE_DMAC_DONE, ERR_L1_RESET_DISABLE_DMAC_DONE);
    // (Leaving the state: the DMA on again whatever came.)
    const started = if (hooks.startDma()) |_| true else |_| false;
    if (!m3) return .no_m3;
    setErrStatus(io, SET_L1_RCVY_EN, prehandle.*) catch {};
    if (!waitFor(io, hooks, ERR_L1_RESET_RECOVERY_DONE, ERR_L1_RESET_RECOVERY_DONE)) return .no_m5;
    hooks.enableErrImr();
    return if (started) .recovered else .dma_stuck;
}

/// The firmware's code `a` or `b` waited for, any other passed over (as
/// Linux's states pass over the events they have no case for).
fn waitFor(io: anytype, hooks: anytype, a: u32, b: u32) bool {
    const end = io.bus.nowUs() + STEP_TIMEOUT_US;
    while (true) {
        const now = io.bus.nowUs();
        if (now >= end) return false;
        const e = hooks.event(end - now) orelse return false;
        if (e == a or e == b) return true;
    }
}

/// The halt bits of an interrupt acted on as Linux's thread does
/// (`rtw89_pci_interrupt_threadfn`): a halt's code read first, then the
/// watchdog's fixed code; the worse of the two. Null for neither, or a
/// halt whose code never came and no watchdog.
pub fn onInterrupt(io: anytype, halt_c2h: bool, watchdog: bool) ?Halt {
    var h: ?Halt = null;
    if (halt_c2h) {
        if (errStatus(io)) |err| h = .{ .err = err, .level = level(err) };
    }
    if (watchdog and (h == null or h.?.level != .l2)) h = .{ .err = ERR_L2_ERR_WDT_TIMEOUT_INT, .level = .l2 };
    return h;
}
