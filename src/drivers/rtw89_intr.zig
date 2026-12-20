//! The RTL8922AE's interrupts on PCIe, as Linux's `rtw89` takes them for
//! this chip (`rtw89_pci_config_intr_mask_v2`, `rtw89_pci_enable_intr_v2`,
//! `rtw89_pci_disable_intr_v2`, `rtw89_pci_recognize_intrs_v2` in `pci.c`;
//! the bits of `rtw89_pci_isr_be`).
//!
//! One interrupt (MSI) for everything: the card raises it while any
//! status bit under its mask is set. Four masks: which of the three
//! groups reach the interrupt at all (`PCIE_HIMR0`: the firmware's halt
//! and the watchdog in `HIMR0`, the DMA's RX descriptors running out in
//! `HAXI_HIMR00`), and the receive queues' (`PCIE_DMA_IMR_0_V1`: frames
//! and C2H messages in the RX queue, release reports in the RP queue).
//!
//! The handling, Linux's split between its hard handler, its thread and
//! NAPI: the indicator mask cleared, so the interrupt falls; the status
//! read and acknowledged; the queues' status cleared before they are
//! read, so a packet that comes after raises it again; the masks set
//! again at the end.

const regs = @import("rtw89_regs.zig");

pub const HIMR0: u32 = 0x01A0;
pub const HISR0: u32 = 0x01A4;
pub const PCIE_HIMR0: u32 = 0x30B0;
pub const PCIE_HISR: u32 = 0x30B4;
pub const PCIE_DMA_IMR_0_V1: u32 = 0x30B8;
pub const PCIE_DMA_ISR: u32 = 0x30BC;
pub const HAXI_HIMR00: u32 = 0xB0B0;
pub const HAXI_HISR00: u32 = 0xB0B4;

/// `HIMR0`/`HISR0`: the firmware halted with an error to report (its
/// C2H by register), the watchdog ran out.
pub const HALT_C2H_INT = regs.bit(21);
pub const WDT_TIMEOUT_INT = regs.bit(22);
/// `PCIE_HIMR0`/`PCIE_HISR`: the groups.
pub const HS0_IND_INT = regs.bit(0);
pub const HCI_AXIDMA_INT = regs.bit(5);
/// `PCIE_DMA_IMR_0_V1`/`PCIE_DMA_ISR`: the RX queue (RX0P2) and the
/// release reports' queue (RPQ0).
pub const RX_RX0P2 = regs.bit(16);
pub const RX_RPQ0 = regs.bit(17);
/// `HAXI_HIMR00`/`HAXI_HISR00`: no RX descriptor free on channel 0 or 1.
pub const RDU_CH0 = regs.bit(25);
pub const RDU_CH1 = regs.bit(26);

/// What is let through (`struct rtw89_pci`'s `ind_intrs`,
/// `halt_c2h_intrs`, `intrs[2]`).
pub const Mask = struct { ind: u32, halt_c2h: u32, intrs0: u32, intrs1: u32 };

/// `rtw89_pci_default_intr_mask_v2`: running.
pub const DEFAULT: Mask = .{
    .ind = HCI_AXIDMA_INT | HS0_IND_INT,
    .halt_c2h = HALT_C2H_INT | WDT_TIMEOUT_INT,
    .intrs0 = RDU_CH1 | RDU_CH0,
    .intrs1 = RX_RX0P2 | RX_RPQ0,
};

/// `rtw89_pci_recovery_intr_mask_v2`: while the firmware recovers from an
/// error, only its own events.
pub const RECOVERY: Mask = .{ .ind = HS0_IND_INT, .halt_c2h = HALT_C2H_INT | WDT_TIMEOUT_INT, .intrs0 = 0, .intrs1 = 0 };

/// `rtw89_pci_enable_intr_v2`.
pub fn enable(io: anytype, m: *const Mask) void {
    io.w32(HIMR0, m.halt_c2h);
    io.w32(HAXI_HIMR00, m.intrs0);
    io.w32(PCIE_DMA_IMR_0_V1, m.intrs1);
    io.w32(PCIE_HIMR0, m.ind);
}

/// `rtw89_pci_disable_intr_v2`: the indicators and the queues masked; the
/// groups' own masks stay.
pub fn disable(io: anytype) void {
    io.w32(PCIE_HIMR0, 0);
    io.w32(PCIE_DMA_IMR_0_V1, 0);
}

/// What raised it (`struct rtw89_pci_isrs`).
pub const Isrs = struct { ind: u32 = 0, halt_c2h: u32 = 0, isrs0: u32 = 0, isrs1: u32 = 0 };

/// `rtw89_pci_recognize_intrs_v2`: each group's status under the mask,
/// read and acknowledged (each bit cleared by writing it).
pub fn recognize(io: anytype, m: *const Mask) Isrs {
    var s: Isrs = .{};
    s.ind = io.r32(PCIE_HISR) & m.ind;
    if (s.ind & HS0_IND_INT != 0) s.halt_c2h = io.r32(HISR0) & m.halt_c2h;
    if (s.ind & HCI_AXIDMA_INT != 0) s.isrs0 = io.r32(HAXI_HISR00) & m.intrs0;
    s.isrs1 = io.r32(PCIE_DMA_ISR) & m.intrs1;
    if (s.halt_c2h != 0) io.w32(HISR0, s.halt_c2h);
    if (s.isrs0 != 0) io.w32(HAXI_HISR00, s.isrs0);
    if (s.isrs1 != 0) io.w32(PCIE_DMA_ISR, s.isrs1);
    io.w32(PCIE_HISR, s.ind);
    return s;
}

/// A queue's status cleared before it is read (`isr_clear_rpq`,
/// `isr_clear_rxq`).
pub fn clearRpq(io: anytype) void {
    io.w32(PCIE_DMA_ISR, RX_RPQ0);
}
pub fn clearRxq(io: anytype) void {
    io.w32(PCIE_DMA_ISR, RX_RX0P2);
}
