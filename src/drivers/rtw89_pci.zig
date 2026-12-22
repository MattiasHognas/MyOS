//! The RTL8922AE's PCIe side: its DMA rings in memory, the host
//! interface's set-up before the firmware (`rtw89_pci_ops_mac_pre_init_be`
//! in Linux's `pci_be.c`, with `rtw89_pci_reset_trx_rings` of `pci.c`),
//! and the H2C channel (TX channel 12), whose packets carry the firmware
//! and, after it, the commands to it.
//!
//! The rings: thirteen TX rings of 8-byte descriptors (length, the high
//! bits of the address, the low bits), two RX rings (the RX queue and the
//! release reports) of 8-byte descriptors that point at their buffers. An
//! H2C packet is a 24-byte descriptor (its length and type) and its body;
//! the TX descriptor points at it. The host writes the channel's index
//! (`kick`); the card's index, above it in the same register, follows as
//! it takes them.

const std = @import("std");
const regs = @import("rtw89_regs.zig");
const io_mod = @import("rtw89_io.zig");
const m = @import("rtw89_regs_mac.zig");

pub const Error = io_mod.Error || error{
    /// The DMA memory given is smaller than the rings need.
    NoMemory,
    /// The H2C ring stayed full: the card took nothing.
    RingFull,
    /// A packet larger than its slot.
    TooLarge,
    /// A register of the link read back as the link's error value.
    LinkUnreadable,
};

pub const TX_CHANNELS = 13;
pub const CH_H2C = 12;
pub const RX_CHANNELS = 2;
pub const RXQ = 0;
pub const RPQ = 1;
/// Descriptors a TX ring holds (`RTW89_PCI_TXBD_NUM_MAX`).
pub const TX_LEN = 256;
/// Descriptors an RX ring holds: Linux's 256 would be 6 MiB of buffers;
/// 64 is enough until data flows.
pub const RX_LEN = 64;
pub const BD_SIZE = 8;
/// An RX buffer (`RTW89_PCI_RX_BUF_SIZE`), and its stride in memory.
pub const RX_BUF_SIZE = 11454 + 40 + 4;
pub const RX_BUF_STRIDE = 11520;
/// The H2C descriptor before the body (`struct rtw89_rxdesc_short_v2`).
pub const H2C_DESC_SIZE = 24;
/// The H2C packets in flight at once, each in a slot of its own.
pub const H2C_SLOTS = 32;
pub const H2C_SLOT_SIZE = 4096;
/// The descriptor's packet types (`RTW89_CORE_RX_TYPE_H2C`, `_FWDL`).
pub const TYPE_H2C: u32 = 13;
pub const TYPE_FWDL: u32 = 14;
const RPKT_LEN_MASK = regs.genmask(13, 0);
const RPKT_TYPE_MASK = regs.genmask(29, 24);
const TXBD_OPT_LS: u16 = 1 << 14;
const BD_OPT_DMA_HI_MASK: u32 = regs.genmask(13, 6);
/// An RX buffer's info word (`struct rtw89_pci_rxbd_info`).
const RXBD_LS: u32 = regs.bit(14);
const RXBD_WRITE_SIZE = regs.genmask(13, 0);
const RXBD_TAG = regs.genmask(28, 16);

/// DMA memory: what the card sees (`iova`) and what the driver writes.
pub const Region = struct {
    iova: u64,
    mem: []u8,
};

/// Bytes of the descriptor rings, all in one region.
pub const RINGS_SIZE = TX_CHANNELS * TX_LEN * BD_SIZE + RX_CHANNELS * RX_LEN * BD_SIZE;
/// Bytes of the RX buffers, one region.
pub const RX_BUFS_SIZE = RX_CHANNELS * RX_LEN * RX_BUF_STRIDE;
/// Bytes of the H2C slots, one region.
pub const H2C_SIZE = H2C_SLOTS * H2C_SLOT_SIZE;

fn txRingOffset(ch: usize) usize {
    return ch * TX_LEN * BD_SIZE;
}
fn rxRingOffset(ch: usize) usize {
    return TX_CHANNELS * TX_LEN * BD_SIZE + ch * RX_LEN * BD_SIZE;
}

fn optHi(iova: u64) u16 {
    return @intCast(regs.field(BD_OPT_DMA_HI_MASK, @truncate(iova >> 32)));
}

pub const Rings = struct {
    rings: Region,
    rx_bufs: Region,
    h2c: Region,
    tx_wp: [TX_CHANNELS]u32 = @splat(0),
    tx_rp: [TX_CHANNELS]u32 = @splat(0),
    rx_wp: [RX_CHANNELS]u32 = @splat(0),
    rx_rp: [RX_CHANNELS]u32 = @splat(0),
    /// The tag the next RX buffer must carry (1 to 0x1FFF, then round).
    rx_tag: [RX_CHANNELS]u32 = @splat(1),
    /// RX buffers dropped: a tag that never came right, or a packet in
    /// more than one buffer.
    rx_dropped: u32 = 0,

    /// The rings over their memory, the RX descriptors pointing at their
    /// buffers (`rtw89_pci_init_rx_bd`).
    pub fn init(rings: Region, rx_bufs: Region, h2c: Region) Error!Rings {
        if (rings.mem.len < RINGS_SIZE or rx_bufs.mem.len < RX_BUFS_SIZE or h2c.mem.len < H2C_SIZE)
            return error.NoMemory;
        @memset(rings.mem[0..RINGS_SIZE], 0);
        var r: Rings = .{ .rings = rings, .rx_bufs = rx_bufs, .h2c = h2c };
        for (0..RX_CHANNELS) |ch| {
            for (0..RX_LEN) |i| {
                const buf = rx_bufs.iova + (ch * RX_LEN + i) * RX_BUF_STRIDE;
                r.writeBd(rxRingOffset(ch) + i * BD_SIZE, RX_BUF_SIZE, optHi(buf), @truncate(buf));
            }
        }
        return r;
    }

    fn writeBd(r: *Rings, off: usize, len: u16, opt: u16, lo: u32) void {
        const b = r.rings.mem[off..][0..BD_SIZE];
        std.mem.writeInt(u16, b[0..2], len, .little);
        std.mem.writeInt(u16, b[2..4], opt, .little);
        std.mem.writeInt(u32, b[4..8], lo, .little);
    }

    pub fn txRingIova(r: *const Rings, ch: usize) u64 {
        return r.rings.iova + txRingOffset(ch);
    }
    pub fn rxRingIova(r: *const Rings, ch: usize) u64 {
        return r.rings.iova + rxRingOffset(ch);
    }

    /// The rings' places and sizes given to the card, its indices zeroed
    /// (`rtw89_pci_reset_trx_rings`): the RX rings' host index is their
    /// last (the ring is full of empty buffers).
    pub fn reset(r: *Rings, io: anytype) void {
        for (0..TX_CHANNELS) |ch| {
            const c: u32 = @intCast(ch);
            r.tx_wp[ch] = 0;
            r.tx_rp[ch] = 0;
            io.w16(regs.txbdNum(c), TX_LEN);
            const iova = r.txRingIova(ch);
            io.w32(regs.txbdDesaL(c), @truncate(iova));
            io.w32(regs.txbdDesaL(c) + 4, @truncate(iova >> 32));
        }
        for (0..RX_CHANNELS) |ch| {
            const c: u32 = @intCast(ch);
            r.rx_wp[ch] = RX_LEN - 1;
            r.rx_rp[ch] = 0;
            r.rx_tag[ch] = 1;
            io.w16(regs.rxbdNum(c), RX_LEN);
            const iova = r.rxRingIova(ch);
            io.w32(regs.rxbdDesaL(c), @truncate(iova));
            io.w32(regs.rxbdDesaL(c) + 4, @truncate(iova >> 32));
            io.w16(regs.rxbdIdx(c), @intCast(r.rx_wp[ch]));
        }
        // The write pointers' high-address selectors, 16 of a byte each
        // (`rtw89_pci_init_wp_16sel`).
        var i: u32 = 0;
        while (i < 16) : (i += 4) {
            io.w32(regs.WP_ADDR_H_SEL0_3 + i, i | (i + 1) << 8 | (i + 2) << 16 | (i + 3) << 24);
        }
    }

    /// How many H2C packets the card has taken since the last look
    /// (`rtw89_pci_txbd_recalc`): its index read, the slots freed.
    pub fn reclaimH2c(r: *Rings, io: anytype) u32 {
        const idx = io.r32(regs.txbdIdx(CH_H2C));
        const hw: u32 = regs.get(regs.TXBD_HW_IDX_MASK, idx) % TX_LEN;
        const rp = r.tx_rp[CH_H2C];
        const n = if (hw >= rp) hw - rp else TX_LEN - (rp - hw);
        r.tx_rp[CH_H2C] = hw;
        return n;
    }

    /// The RX buffers the card has filled on channel `ch` since the last
    /// look (`rtw89_pci_rxbd_recalc`, the ring "full" when its indices are
    /// equal: the host's index is the last buffer it gave back).
    pub fn rxPending(r: *Rings, io: anytype, ch: usize) u32 {
        const idx = io.r32(regs.rxbdIdx(@intCast(ch)));
        const hw: u32 = regs.get(regs.TXBD_HW_IDX_MASK, idx) % RX_LEN;
        const next = (r.rx_wp[ch] + 1) % RX_LEN;
        r.rx_rp[ch] = hw;
        return if (hw >= next) hw - next else RX_LEN - (next - hw);
    }

    /// The next filled RX buffer's bytes after its 4-byte info (the RX
    /// descriptor and the packet), or null when it is to be dropped; each
    /// call moves past one buffer (`rtw89_pci_rxbd_deliver_skbs`). The card
    /// writes the info word last, with a tag counting up: a buffer whose
    /// tag is not yet the expected one is looked at again, up to 1000
    /// times. Give the buffers back with `rxDone`.
    pub fn rxNext(r: *Rings, io: anytype, ch: usize) ?[]const u8 {
        const at = (r.rx_wp[ch] + 1) % RX_LEN;
        r.rx_wp[ch] = at;
        const buf = r.rx_bufs.mem[(ch * RX_LEN + at) * RX_BUF_STRIDE ..][0..RX_BUF_SIZE];
        const word: *align(1) const volatile u32 = @ptrCast(&buf[0]);
        var info = std.mem.littleToNative(u32, word.*);
        var tries: u32 = 0;
        while (regs.get(RXBD_TAG, info) != r.rx_tag[ch] and tries < 1000) : (tries += 1) {
            io.delayUs(1);
            info = std.mem.littleToNative(u32, word.*);
        }
        r.rx_tag[ch] = regs.get(RXBD_TAG, info) % 0x1FFF + 1;
        const len = regs.get(RXBD_WRITE_SIZE, info);
        // (The first-segment bit is not kept by this chip: a buffer not
        // also the last is a packet in more than one, which does not
        // happen with buffers of the longest frame.)
        if (tries == 1000 or info & RXBD_LS == 0 or len < 4 or len > RX_BUF_SIZE - 4) {
            r.rx_dropped += 1;
            return null;
        }
        return buf[4..][0..len];
    }

    /// The buffers taken given back to the card (`rtw89_pci_rxbd_deliver`).
    pub fn rxDone(r: *Rings, io: anytype, ch: usize) void {
        io.w16(regs.rxbdIdx(@intCast(ch)), @intCast(r.rx_wp[ch]));
    }

    /// The descriptors of TX channel `ch` the card has taken since the
    /// last look (`rtw89_pci_txbd_recalc`).
    pub fn reclaimTx(r: *Rings, io: anytype, ch: usize) u32 {
        const idx = io.r32(regs.txbdIdx(@intCast(ch)));
        const hw: u32 = regs.get(regs.TXBD_HW_IDX_MASK, idx) % TX_LEN;
        const rp = r.tx_rp[ch];
        r.tx_rp[ch] = hw;
        return if (hw >= rp) hw - rp else TX_LEN - (rp - hw);
    }

    /// The descriptors of TX channel `ch` free (`rtw89_pci_get_avail_txbd_num`:
    /// one is always left empty).
    pub fn txAvail(r: *const Rings, ch: usize) u32 {
        const wp = r.tx_wp[ch];
        const rp = r.tx_rp[ch];
        const used = if (wp >= rp) wp - rp else TX_LEN - (rp - wp);
        return TX_LEN - 1 - used;
    }

    /// One WD page put on TX channel `ch` (`rtw89_pci_txbd_submit`): its
    /// descriptor, the host index moved on (`rtw89_pci_tx_kick_off`).
    pub fn submitTx(r: *Rings, io: anytype, ch: usize, iova: u64, len: u16) void {
        const wp = r.tx_wp[ch];
        r.writeBd(txRingOffset(ch) + wp * BD_SIZE, len, TXBD_OPT_LS | optHi(iova), @truncate(iova));
        r.tx_wp[ch] = (wp + 1) % TX_LEN;
        io.w16(regs.txbdIdx(@intCast(ch)), @intCast(r.tx_wp[ch]));
    }

    fn h2cInFlight(r: *const Rings) u32 {
        const wp = r.tx_wp[CH_H2C];
        const rp = r.tx_rp[CH_H2C];
        return if (wp >= rp) wp - rp else TX_LEN - (rp - wp);
    }

    /// One H2C packet sent: its descriptor and body (`head` then `body`)
    /// in the next slot, its TX descriptor, the host index moved on
    /// (`rtw89_pci_fwcmd_submit`, `rtw89_pci_ops_tx_kick_off`). Waits up
    /// to `timeout_us` for a free slot.
    pub fn sendH2c(r: *Rings, io: anytype, head: []const u8, body: []const u8, fwdl: bool, timeout_us: u64) Error!void {
        const len = head.len + body.len;
        if (H2C_DESC_SIZE + len > H2C_SLOT_SIZE) return error.TooLarge;
        const end = io.bus.nowUs() + timeout_us;
        while (h2cInFlight(r) >= H2C_SLOTS - 1) {
            _ = r.reclaimH2c(io);
            if (h2cInFlight(r) < H2C_SLOTS - 1) break;
            if (io.bus.nowUs() >= end) return error.RingFull;
            io.delayUs(10);
        }
        const wp = r.tx_wp[CH_H2C];
        const slot = wp % H2C_SLOTS;
        const buf = r.h2c.mem[slot * H2C_SLOT_SIZE ..][0 .. H2C_DESC_SIZE + len];
        @memset(buf[0..H2C_DESC_SIZE], 0);
        const dword0 = regs.field(RPKT_LEN_MASK, @intCast(len)) |
            regs.field(RPKT_TYPE_MASK, if (fwdl) TYPE_FWDL else TYPE_H2C);
        std.mem.writeInt(u32, buf[0..4], dword0, .little);
        @memcpy(buf[H2C_DESC_SIZE..][0..head.len], head);
        @memcpy(buf[H2C_DESC_SIZE + head.len ..][0..body.len], body);
        const iova = r.h2c.iova + slot * H2C_SLOT_SIZE;
        r.writeBd(txRingOffset(CH_H2C) + wp * BD_SIZE, @intCast(buf.len), TXBD_OPT_LS | optHi(iova), @truncate(iova));
        r.tx_wp[CH_H2C] = (wp + 1) % TX_LEN;
        io.w16(regs.txbdIdx(CH_H2C), @intCast(r.tx_wp[CH_H2C]));
    }
};

/// The chip facts the PCIe set-up depends on.
pub const Chip = struct { cv: u8 };

/// The host interface made ready for the firmware's download
/// (`rtw89_pci_ops_mac_pre_init_be`), the rings given to the card on the
/// way. The two PCIe config-space writes Linux makes around it (the
/// completion timeout, ASPM's L1) are not here: config space is the
/// kernel's, given read only.
pub fn preInit(io: anytype, rings: *Rings, chip: Chip) Error!void {
    // I/O recovery's watchdogs (`rtw89_pci_set_io_rcy_be`).
    for ([_]u32{ regs.AON_WDT_TMR, regs.MDIO_WDT_TMR, regs.LA_MODE_WDT_TMR, regs.WDT_AR_TMR, regs.WDT_AW_TMR, regs.WDT_W_TMR, regs.WDT_B_TMR, regs.WDT_R_TMR }) |r| {
        io.w32(r, 0x800);
    }
    io.w32(regs.WLAN_WDT_TMR, 0x27100);
    io.w32(regs.AXIDMA_WDT_TMR, 0x27100);
    io.w32(regs.LOCAL_WDT_TMR, 0x1E848);
    io.set32(regs.HCI_OPT_CTRL, regs.WAKE_CTRL);
    io.set32(regs.HAXI_DMA_STOP1, regs.STOP_WPDMA);
    trxDma(io, false);
    clearIndices(io);
    _ = try io.poll32(regs.HAXI_DMA_BUSY1, regs.DMA_BUSY1_CHECK, 0, 10, 1000);
    _ = try io.poll32(regs.HAXI_DMA_BUSY1, regs.RXQ0_BUSY | regs.RPQ0_BUSY, 0, 10, 1000);

    // The DMA's mode (`rtw89_pci_mode_op_be`): packet RX descriptors,
    // 256-byte TX and 128-byte RX bursts, 8 tags, 256 ns WD periods.
    var init1 = io.r32(regs.HAXI_INIT_CFG1);
    const rxapp = io.r32(regs.RX_APPEND_MODE);
    var exp = io.r32(regs.HAXI_EXP_CTRL);
    init1 = replace(init1, regs.RXQ_RXBD_MODE_MASK, 0);
    init1 = replace(init1, regs.MAX_TXDMA_MASK, 2);
    init1 = replace(init1, regs.MAX_RXDMA_MASK, 1);
    exp = replace(exp, regs.MAX_TAG_NUM_MASK, 7);
    init1 = replace(init1, regs.CFG_WD_PERIOD_IDLE_MASK, 1);
    init1 = replace(init1, regs.CFG_WD_PERIOD_ACTIVE_MASK, 1);
    io.w32(regs.HAXI_INIT_CFG1, init1);
    io.w32(regs.RX_APPEND_MODE, rxapp);
    io.w32(regs.HAXI_EXP_CTRL, exp);

    rings.reset(io);

    io.set32(regs.HAXI_INIT_CFG1, regs.SET_BDRAM_BOUND);
    _ = try io.poll32(regs.HAXI_INIT_CFG1, regs.SET_BDRAM_BOUND, 0, 50, 500_000);

    // PERST's debounce (`rtw89_pci_debounce_be`).
    var v = io.r32(regs.SYS_PAGE_CLK_GATED);
    v = replace(v, regs.PCIE_PRST_DEBUNC_PERIOD_MASK, 0) | regs.SYM_PRST_DEBUNC_SEL;
    io.w32(regs.SYS_PAGE_CLK_GATED, v);
    // The LDO's low power (`rtw89_pci_ldo_low_pwr_be`).
    io.set32(regs.SYS_PW_CTRL, regs.PSUS_OFF_CAPC_EN);
    io.set32(regs.SYS_PAGE_CLK_GATED, regs.SOP_OFFPOOBS_PC | regs.CPHY_AUXCLK_OP | regs.CPHY_POWER_READY_CHK);
    io.clr32(regs.SYS_SDIO_CTRL, regs.PCIE_FORCE_IBX_EN | regs.PCIE_DIS_L2_RTK_PERST | regs.PCIE_DIS_L2_CTRL_LDO_HCI);
    io.clr32(regs.L1_2_CTRL_HCILDO, regs.PCIE_DIS_L1_2_CTRL_HCILDO);
    // `rtw89_pci_pcie_setting_be`.
    io.set32(regs.PCIE_FRZ_CLK, regs.PCIE_EN_AUX_CLK);
    io.clr32(regs.PCIE_PS_CTRL, regs.CMAC_EXIT_L1_EN);
    if (chip.cv != regs.CHIP_CAV) {
        io.set32(regs.EFUSE_CTRL_2, regs.R_SYM_AUTOLOAD_WITH_PMC_SEL);
        io.set32(regs.PCIE_LAT_CTRL, regs.SYM_AUX_CLK_SEL);
    }
    try serSetting(io, chip);
    // TX channels 0-11 stopped (13 and 14 too), the firmware's 12 open.
    io.w32(regs.HAXI_DMA_STOP1, io.r32(regs.HAXI_DMA_STOP1) | regs.stopCh(13) | regs.stopCh(14) | (regs.TX_STOP1_MASK & regs.genmask(11, 0)));
    io.clr32(regs.HAXI_DMA_STOP1, regs.stopCh(12));
    trxDma(io, true);
}

/// The PCIe link's error recovery (`rtw89_pci_ser_setting_be`, the
/// RTL8922A's part).
fn serSetting(io: anytype, chip: Chip) Error!void {
    io.w32(regs.PL1_DBG_INFO, 0);
    const imr_all = regs.SER_PMU_IMR | regs.SER_L1SUB_IMR | regs.SER_PM_MASTER_IMR |
        regs.SER_LTSSM_IMR | regs.SER_PM_CLK_MASK | regs.SER_PCLKREQ_ACK_MASK;
    io.clr32(regs.SER_PL1_CTRL, regs.PL1_SER_PL1_EN);
    if (chip.cv == regs.CHIP_CAV or chip.cv == regs.CHIP_CBV) {
        io.mask32(regs.SER_PL1_CTRL, regs.PL1_TIMER_UNIT_MASK, regs.PCIE_SER_TIMER_UNIT);
        io.w32(regs.REG_PL1_MASK, io.r32(regs.REG_PL1_MASK) & ~imr_all);
        return;
    }
    // A late clear is only warned of in Linux.
    _ = io.poll32(regs.REG_PL1_ISR, 0xFFFF_FFFF, 0, 1, 1000) catch {};
    io.mask32(regs.SER_PL1_CTRL, regs.PL1_TIMER_UNIT_MASK, regs.PCIE_SER_TIMER_UNIT);
    io.set32(regs.SER_PL1_CTRL, regs.PL1_SER_PL1_EN);
    io.w32(regs.REG_PL1_MASK, (io.r32(regs.REG_PL1_MASK) | (imr_all & ~regs.SER_L1SUB_IMR)) & ~regs.SER_L1SUB_IMR);
}

/// The host's TX and RX DMA and its AXI master on or off
/// (`rtw89_pci_ctrl_trxdma_pcie_be`, all three the same way).
fn trxDma(io: anytype, on: bool) void {
    var v = io.r32(regs.HAXI_INIT_CFG1);
    if (on) {
        v = (v | regs.TXDMA_EN | regs.RXDMA_EN) & ~regs.STOP_AXI_MST;
    } else {
        v = (v & ~(regs.TXDMA_EN | regs.RXDMA_EN)) | regs.STOP_AXI_MST;
    }
    io.w32(regs.HAXI_INIT_CFG1, v);
    if (on) io.mask32(regs.HAXI_MST_WDT_TIMEOUT_SEL, regs.HAXI_MST_WDT_TIMEOUT_SEL_MASK, 4);
}

/// Every ring's indices cleared (`rtw89_pci_clr_idx_all_be`).
fn clearIndices(io: anytype) void {
    io.w32(regs.TXBD_RWPTR_CLR1, regs.CLR_ALL_IDX_MASK);
    io.w32(regs.RXBD_RWPTR_CLR1, regs.CLR_RXQ0_IDX | regs.CLR_RPQ0_IDX);
    io.w16(regs.rxbdIdx(RXQ), RX_LEN - 1);
    io.w16(regs.rxbdIdx(RPQ), RX_LEN - 1);
}

fn replace(v: u32, mask: u32, x: u32) u32 {
    return (v & ~mask) | regs.field(mask, x);
}

/// The host interface after the MAC's init (`rtw89_pci_ops_mac_post_init_be`):
/// the link's latency reporting on, the AXI master on, the write-pointer
/// DMA and every TX channel open (13 and 14 stay stopped), and the RX
/// interrupts moderated: one per half ring or after 2 ms.
pub fn postInit(io: anytype) Error!void {
    try ltrSet(io);
    io.clr32(regs.HAXI_INIT_CFG1, regs.STOP_AXI_MST);
    io.mask32(regs.HAXI_MST_WDT_TIMEOUT_SEL, regs.HAXI_MST_WDT_TIMEOUT_SEL_MASK, 4);
    io.clr32(regs.HAXI_DMA_STOP1, regs.STOP_WPDMA);
    var v = io.r32(regs.HAXI_DMA_STOP1) | regs.stopCh(13) | regs.stopCh(14);
    v &= ~(regs.TX_STOP1_MASK & regs.genmask(11, 0));
    io.w32(regs.HAXI_DMA_STOP1, v);
    io.clr32(regs.HAXI_DMA_STOP1, regs.stopCh(12));
    io.mask32(m.PCIE_MIT0_TMR, m.PCIE_MIT0_RX_TMR_MASK, MIT0_TMR_UNIT_1MS);
    v = io.r32(m.PCIE_MIT0_CNT);
    v = replace(v, m.PCIE_RX_MIT0_CNT_MASK, @min(255, RX_LEN / 2));
    v = replace(v, m.PCIE_RX_MIT0_TMR_CNT_MASK, 2);
    io.w32(m.PCIE_MIT0_CNT, v);
}

const MIT0_TMR_UNIT_1MS = 0;

/// A register the link could not read (`rtw89_pci_ltr_is_err_reg_val`).
fn ltrBad(v: u32) bool {
    return v == 0xFFFF_FFFF or v == 0xEAEA_EAEA;
}

/// The host's DMA and its AXI master on or off (`rtw89_pci_ctrl_dma_all`).
pub fn ctrlDmaAll(io: anytype, on: bool) void {
    if (on) io.clr32(regs.HAXI_INIT_CFG1, regs.STOP_AXI_MST) else io.set32(regs.HAXI_INIT_CFG1, regs.STOP_AXI_MST);
    if (on) io.set32(regs.HAXI_INIT_CFG1, regs.TXDMA_EN | regs.RXDMA_EN) else io.clr32(regs.HAXI_INIT_CFG1, regs.TXDMA_EN | regs.RXDMA_EN);
}

/// The AXI master busy (`B_BE_HAXI_MST_BUSY`).
const HAXI_MST_BUSY = regs.bit(31);

/// `rtw89_pci_poll_io_idle_be`.
fn pollIoIdle(io: anytype) Error!void {
    _ = try io.poll32(regs.HAXI_DMA_BUSY1, HAXI_MST_BUSY, 0, 10, 1000);
}

/// `rtw89_mac_ctrl_hci_dma_trx`.
fn hciDmaTrx(io: anytype, on: bool) void {
    if (on) io.set32(regs.HCI_FUNC_EN, regs.HCI_TXDMA_EN | regs.HCI_RXDMA_EN) else io.clr32(regs.HCI_FUNC_EN, regs.HCI_TXDMA_EN | regs.HCI_RXDMA_EN);
}

/// The first step of the recovery from an error the firmware recovers
/// from with the driver (`rtw89_pci_lv1rst_stop_dma_be`): the DMA
/// stopped and waited for; if it stays busy, the MAC's side of it off
/// and on, and waited for once more.
pub fn lv1StopDma(io: anytype) Error!void {
    ctrlDmaAll(io, false);
    pollIoIdle(io) catch {
        hciDmaTrx(io, false);
        hciDmaTrx(io, true);
        try pollIoIdle(io);
    };
}

/// The recovery's second step (`rtw89_pci_lv1rst_start_dma_be`): the
/// MAC's side of the DMA off and on, every index cleared, the buffer
/// descriptors' bounds set again, and the DMA on.
pub fn lv1StartDma(io: anytype) Error!void {
    hciDmaTrx(io, false);
    hciDmaTrx(io, true);
    clearIndices(io);
    io.set32(regs.HAXI_INIT_CFG1, regs.SET_BDRAM_BOUND);
    _ = try io.poll32(regs.HAXI_INIT_CFG1, regs.SET_BDRAM_BOUND, 0, 50, 500_000);
    ctrlDmaAll(io, true);
}

/// The host interface let go before the power is taken
/// (`rtw89_pci_ops_deinit`): the latency reporting off (a link that
/// cannot be read is left), the DMA off, the indices cleared.
pub fn deinit(io: anytype) void {
    ltrOff(io);
    ctrlDmaAll(io, false);
    clearIndices(io);
}

/// `rtw89_pci_ltr_set_v2(false)`: as `ltrSet`, the hardware's decision
/// and every port's off.
fn ltrOff(io: anytype) void {
    var ctrl0 = io.r32(m.LTR_CTRL_0);
    const cfg0 = io.r32(m.LTR_CFG_0);
    const cfg1 = io.r32(m.LTR_CFG_1);
    var dec = io.r32(m.LTR_DECISION_CTRL_V1);
    for ([_]u32{ ctrl0, cfg0, cfg1, dec, io.r32(m.LTR_LATENCY_IDX3_V1), io.r32(m.LTR_LATENCY_IDX1_V1), io.r32(m.LTR_LATENCY_IDX0_V1) }) |x| {
        if (ltrBad(x)) return;
    }
    dec &= ~(m.ENABLE_LTR_CTL_DECISION | m.LTR_HW_DEC_EN_V1 | LTR_EN_PORT_V1_MASK);
    ctrl0 &= ~m.LTR_HW_EN;
    ltrWrite(io, ctrl0, cfg0, cfg1, dec);
}

/// `B_BE_LTR_EN_PORT_V1_MASK`.
const LTR_EN_PORT_V1_MASK = regs.genmask(6, 4);

/// `rtw89_pci_ltr_set_v2(true)`: the latency the card reports to the
/// link, by the hardware, 500 us apart, idle after 3.2 ms.
fn ltrSet(io: anytype) Error!void {
    var ctrl0 = io.r32(m.LTR_CTRL_0);
    const cfg0 = io.r32(m.LTR_CFG_0);
    const cfg1 = io.r32(m.LTR_CFG_1);
    var dec = io.r32(m.LTR_DECISION_CTRL_V1);
    for ([_]u32{ ctrl0, cfg0, cfg1, dec, io.r32(m.LTR_LATENCY_IDX3_V1), io.r32(m.LTR_LATENCY_IDX1_V1), io.r32(m.LTR_LATENCY_IDX0_V1) }) |x| {
        if (ltrBad(x)) return error.LinkUnreadable;
    }
    dec |= m.ENABLE_LTR_CTL_DECISION | m.LTR_HW_DEC_EN_V1;
    ctrl0 |= m.LTR_HW_EN;
    ltrWrite(io, ctrl0, cfg0, cfg1, dec);
}

/// What `rtw89_pci_ltr_set_v2` writes either way.
fn ltrWrite(io: anytype, ctrl0: u32, cfg0_in: u32, cfg1_in: u32, dec_in: u32) void {
    var cfg0 = cfg0_in;
    var cfg1 = cfg1_in;
    var dec = dec_in;
    dec = replace(dec, m.LTR_SPACE_IDX_MASK, LTR_SPC_500US);
    cfg0 = replace(cfg0, m.LTR_IDLE_TIMER_IDX_MASK, LTR_IDLE_TIMER_3_2MS);
    cfg1 = replace(cfg1, m.LTR_CMAC0_RX_USE_PG_TH_MASK, 0xC0);
    cfg1 = replace(cfg1, m.LTR_CMAC1_RX_USE_PG_TH_MASK, 0xC0);
    cfg0 = replace(cfg0, m.LTR_IDX_ACTIVE_MASK, 1);
    cfg0 = replace(cfg0, m.LTR_IDX_IDLE_MASK, 3);
    dec = replace(dec, m.LTR_IDX_DISABLE_V1_MASK, 0);
    io.w32(m.LTR_LATENCY_IDX3_V1, 0x9003_9003);
    io.w32(m.LTR_LATENCY_IDX1_V1, 0x880B_880B);
    io.w32(m.LTR_LATENCY_IDX0_V1, 0);
    io.w32(m.LTR_DECISION_CTRL_V1, dec);
    io.w32(m.LTR_CFG_0, cfg0);
    io.w32(m.LTR_CFG_1, cfg1);
    io.w32(m.LTR_CTRL_0, ctrl0);
}

const LTR_SPC_500US = 2;
const LTR_IDLE_TIMER_3_2MS = 7;
