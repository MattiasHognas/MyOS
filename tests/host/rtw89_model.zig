//! A model of the RTL8922AE for the driver's host tests: its registers as
//! memory, with the behaviour the driver waits on (power states, the
//! XTAL SI port, the efuse controller's reads, the DLE's ready bits, the
//! H2C ring and the firmware's download), and rules on the order of what
//! the driver writes. A rule broken is a violation, recorded with the
//! write that broke it; an efuse program command reaching the card is
//! counted on its own (`efuse_programs`).
//!
//! The rules are those of the card as Linux's `rtw89` drives it: the
//! analog parts written only while the host interface's I/O is on, the
//! packet memories set up only with the DMAC on, the rings given to the
//! card only while its DMA is off, H2C commands only once the CPU's path
//! for them is ready, download data only once the header was taken, the
//! efuse read only with its power cut released; a band's CMAC written
//! only once it is powered and on (the second band's at its own
//! registers, `band1_offset` above the first's), the packet memories'
//! quotas changed only while they are off, the firmware told of the
//! second band only once its CMAC and BB are on, a station's join and
//! CAM entries only for a role made, and an address CAM entry pointing
//! only at security CAM entries the firmware was given.
//!
//! Its interrupt: the status bits of `rtw89_intr.zig` under their masks
//! raise it, each rise counted as one MSI (`irqs`).

const std = @import("std");
const rtw = @import("rtw89");
const regs = rtw.regs;
const mr = rtw.regs_mac;
const intr = rtw.intr;
const radio_model = @import("rtw89_radio_model.zig");

pub const Write = struct { off: u32, width: u8, value: u32 };

pub const SPACE = 0x40000;

pub const Model = struct {
    gpa: std.mem.Allocator,
    reg: []u8,
    writes: std.ArrayList(Write) = .empty,
    violations: std.ArrayList([]const u8) = .empty,
    efuse_programs: u32 = 0,
    now: u64 = 0,

    /// The card's state at the start.
    cv: u8 = regs.CHIP_CBV,
    mac_state: u32 = regs.MAC_OFF,
    efuse: [0x2000]u8 = @splat(0xFF),
    xtal: [256]u8 = @splat(0),
    mac_addr: [6]u8 = .{ 0x00, 0xE0, 0x4C, 0x89, 0x22, 0x01 },

    /// The DMA memory the driver was given, for the H2C ring's packets.
    dma: []const rtw.pci.Region = &.{},

    /// The download as the card saw it.
    h2c_rp: u32 = 0,
    headers: std.ArrayList([]u8) = .empty,
    /// The bytes of each firmware's sections, in order (0: the WLAN CPU's,
    /// 1: the BB MCU's).
    data: [2]std.ArrayList(u8) = .{ .empty, .empty },
    expect: [2]usize = .{ 0, 0 },
    stage: u8 = 0,
    boots: u32 = 0,
    /// Fail the next `fail_downloads` downloads with a checksum error.
    fail_downloads: u32 = 0,
    /// The flow control reports one page fewer than it has.
    hfc_lies: bool = false,

    /// The firmware at work: the RX queue it fills, what it was told.
    pending: std.ArrayList([]u8) = .empty,
    rx_hw: u32 = 0,
    rx_tag: u32 = 1,
    cmds: std.ArrayList(Cmd) = .empty,
    pkts: [256]?u16 = @splat(null),
    chans: [64]ScanChan = undefined,
    n_chans: usize = 0,
    /// A scan started waits for its stop (to test an abort).
    scan_hold: bool = false,
    scan_held: bool = false,
    /// An access point the scan hears: on its channel, its frame (a
    /// beacon or probe response) with its signal's raw value.
    ap_ch: u8 = 0,
    ap_frame: []const u8 = &.{},
    ap_rssi_raw: u16 = 0,
    /// Answer no command (the firmware hung).
    mute: bool = false,
    /// The RF registers and the calibrations (`rtw89_radio_model.zig`).
    radio: radio_model.Radio = .{},

    /// The second band and the station as the firmware was told of them.
    dbcc_on: bool = false,
    /// The quotas PLE counted its available pages of, in order.
    aval_updates: std.ArrayList(u8) = .empty,
    /// A band's sender busy (to test its idle poll).
    ptcl_busy: bool = false,
    roles: [128]bool = @splat(false),
    joins: u32 = 0,
    /// The address CAM entries: valid, their MAC ID, security entries in
    /// use and each's security CAM entry.
    acam: [128]AddrCam = @splat(.{}),
    /// The security CAM's entries the firmware was given, with their key
    /// words.
    scam: [32]?[4]u32 = @splat(null),
    dctls: u32 = 0,
    /// The address CAM command's length this firmware takes.
    addr_cam_len: usize = 60,
    /// Refuse (done acknowledgement with an error) commands of this class.
    refuse_class: ?u8 = null,
    /// MSIs raised, and whether the interrupt is up now.
    irqs: u32 = 0,
    irq_up: bool = false,

    /// Frames sent on the data and management channels, as the card took
    /// them; the status their release reports give; reports held back
    /// (to fill the slots); the release reports queue's packets.
    tx_rp: [13]u32 = @splat(0),
    sent: std.ArrayList(TxFrame) = .empty,
    tx_status: u8 = 0,
    hold_rpp: bool = false,
    held: std.ArrayList(u32) = .empty,
    rpq_pending: std.ArrayList([]u8) = .empty,
    rpq_hw: u32 = 0,
    rpq_tag: u32 = 1,
    /// The third word of the next frame's RX descriptor (its decryption
    /// and aggregation flags).
    next_d3: u32 = 0,
    /// Default CMAC tables taken.
    cctls: u32 = 0,
    /// Each PHY's paths as the firmware was last told (null: never), and
    /// whether it answers that command (a firmware that does not know it
    /// says nothing).
    trx_protect: [2]?bool = .{ null, null },
    trx_protect_answers: bool = true,
    /// The contention parameters per access category (the firmware's
    /// numbering) as last given, and how many were.
    edca: [4]?u32 = @splat(null),
    edcas: u32 = 0,
    /// The packets the firmware sends by itself for a MAC ID (PS-Poll,
    /// null, QoS null), as last told.
    general: ?[3]u8 = null,
    /// The operating channel of the last scan started (null: none).
    scan_opch: ?[5]u32 = null,
    scan_w0: u32 = 0,
    /// A recovery with the driver: the steps the firmware has taken, and
    /// the step it stops answering at (0: none).
    l1_steps: u8 = 0,
    l1_stuck_at: u8 = 0,
    /// The error is told ahead (`ERR_L1_PREERR_DMAC`): the firmware then
    /// reads the driver's steps without their trigger.
    l1_ahead: bool = false,
    /// The DMA busy for ever (a recovery's stop cannot end).
    dma_busy: bool = false,
    /// A frame heard again each time the host gives RX buffers back (the
    /// RX queue never stays empty).
    flood: ?[]const u8 = null,
    /// The crystal's serial interface answers no read.
    xtal_read_stuck: bool = false,

    pub fn init(gpa: std.mem.Allocator) !*Model {
        const m = try gpa.create(Model);
        m.* = .{ .gpa = gpa, .reg = try gpa.alloc(u8, SPACE) };
        @memset(m.reg, 0);
        return m;
    }

    pub fn deinit(m: *Model) void {
        for (m.headers.items) |h| m.gpa.free(h);
        m.headers.deinit(m.gpa);
        m.data[0].deinit(m.gpa);
        m.data[1].deinit(m.gpa);
        for (m.pending.items) |p| m.gpa.free(p);
        m.pending.deinit(m.gpa);
        for (m.cmds.items) |c| m.gpa.free(c.body);
        m.cmds.deinit(m.gpa);
        m.aval_updates.deinit(m.gpa);
        for (m.sent.items) |s| m.gpa.free(s.frame);
        m.sent.deinit(m.gpa);
        m.held.deinit(m.gpa);
        for (m.rpq_pending.items) |p| m.gpa.free(p);
        m.rpq_pending.deinit(m.gpa);
        m.radio.deinit(m.gpa);
        m.writes.deinit(m.gpa);
        m.violations.deinit(m.gpa);
        m.gpa.free(m.reg);
        m.gpa.destroy(m);
    }

    /// Every register at a random value (the efuse's and the guarded
    /// ones aside): the driver must not depend on what it did not write.
    pub fn randomize(m: *Model, seed: u64) void {
        var prng = std.Random.DefaultPrng.init(seed);
        prng.random().bytes(m.reg);
        for ([_]u32{ regs.EFUSE_CTRL, regs.EFUSE_CTRL_1, regs.WLAN_XTAL_SI_CTRL, regs.HAXI_DMA_BUSY1, regs.REG_PL1_ISR, regs.WCPU_FW_CTRL, regs.SYSON_FSM_MON, regs.HCI_OPT_CTRL, regs.SYS_PW_CTRL, regs.PLATFORM_ENABLE, regs.HAXI_INIT_CFG1, regs.FEN_RST_ENABLE }) |r| raw(m, r, 0);
        var i: u32 = 0;
        while (i < TX_IDX_END) : (i += 4) raw(m, regs.txbdIdx(0) + i, 0);
    }

    const TX_IDX_END = 13 * 4;

    fn raw(m: *Model, off: u32, v: u32) void {
        std.mem.writeInt(u32, m.reg[off..][0..4], v, .little);
    }
    fn get(m: *Model, off: u32) u32 {
        return std.mem.readInt(u32, m.reg[off..][0..4], .little);
    }

    fn violate(m: *Model, what: []const u8) void {
        m.violations.append(m.gpa, what) catch {};
    }

    // The bus.

    pub fn read8(m: *Model, off: u32) u8 {
        const v = m.read32(off & ~@as(u32, 3));
        return @truncate(v >> @intCast(8 * (off & 3)));
    }
    pub fn read16(m: *Model, off: u32) u16 {
        const v = m.read32(off & ~@as(u32, 3));
        return @truncate(v >> @intCast(8 * (off & 2)));
    }
    pub fn read32(m: *Model, off: u32) u32 {
        return switch (off) {
            regs.SYS_CFG1 => (m.get(off) & ~regs.CHIP_VER_MASK) | regs.field(regs.CHIP_VER_MASK, m.cv),
            regs.SYS_CHIPINFO => (m.get(off) & ~regs.HW_ID_MASK) | 0x50,
            regs.SYS_PW_CTRL => m.get(off) | regs.RDY_SYSPWR,
            regs.IC_PWR_STATE => (m.get(off) & ~(regs.WHOLE_SYS_PWR_STE_MASK | regs.WLMAC_PWR_STE_MASK)) |
                regs.field(regs.WHOLE_SYS_PWR_STE_MASK, regs.SYS_ACT) | regs.field(regs.WLMAC_PWR_STE_MASK, m.mac_state),
            regs.SYS_WL_EFUSE_CTRL & ~@as(u32, 3) => m.get(off) | (regs.AUTOLOAD_SUS << 16),
            regs.EFUSE_MAC_ADDR_PCIE => @as(u32, m.mac_addr[0]) | @as(u32, m.mac_addr[1]) << 8 | @as(u32, m.mac_addr[2]) << 16 | @as(u32, m.mac_addr[3]) << 24,
            regs.EFUSE_MAC_ADDR_PCIE + 4 => (m.get(off) & 0xFFFF_0000) | @as(u32, m.mac_addr[4]) | @as(u32, m.mac_addr[5]) << 8,
            PTCL_TX_CTN_SEL => (m.get(off) & ~@as(u32, 0x80)) | @as(u32, if (m.ptcl_busy) 0x80 else 0),
            regs.HAXI_DMA_BUSY1 => if (m.dma_busy) 0xFFFF_FFFF else m.get(off),
            intr.PCIE_HISR => m.indicators(),
            else => m.get(off),
        };
    }

    pub fn write8(m: *Model, off: u32, v: u8) void {
        m.store(off, 1, v);
    }
    pub fn write16(m: *Model, off: u32, v: u16) void {
        m.store(off, 2, v);
    }
    pub fn write32(m: *Model, off: u32, v: u32) void {
        m.store(off, 4, v);
    }
    pub fn delayUs(m: *Model, us: u64) void {
        m.now += us;
    }
    pub fn nowUs(m: *Model) u64 {
        m.now += 1;
        return m.now;
    }

    fn store(m: *Model, off: u32, width: u8, v: u32) void {
        m.writes.append(m.gpa, .{ .off = off, .width = width, .value = v }) catch {};
        if (off + width > SPACE) return m.violate("write outside the registers");
        const base = off & ~@as(u32, 3);
        const old = m.get(base);
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        @memcpy(m.reg[off..][0..width], b[0..width]);
        const new = m.get(base);
        m.check(base, old, new, off);
        m.behave(base, old, new, off, width);
        m.updateIrq();
    }

    const PTCL_TX_CTN_SEL: u32 = 0x108EC;

    // The interrupt.

    /// `PCIE_HISR` as the card shows it: a group's bit while it has a
    /// status bit under its mask.
    fn indicators(m: *Model) u32 {
        var v: u32 = 0;
        if (m.get(intr.HISR0) & m.get(intr.HIMR0) != 0) v |= intr.HS0_IND_INT;
        if (m.get(intr.HAXI_HISR00) & m.get(intr.HAXI_HIMR00) != 0) v |= intr.HCI_AXIDMA_INT;
        return v;
    }

    /// The interrupt up while an indicator under `PCIE_HIMR0` or a queue's
    /// status under its mask is set; each rise an MSI.
    fn updateIrq(m: *Model) void {
        const up = m.indicators() & m.get(intr.PCIE_HIMR0) != 0 or
            m.get(intr.PCIE_DMA_ISR) & m.get(intr.PCIE_DMA_IMR_0_V1) != 0;
        if (up and !m.irq_up) m.irqs += 1;
        m.irq_up = up;
    }

    /// A status bit set by the card.
    fn raiseStatus(m: *Model, reg: u32, bits: u32) void {
        m.raw(reg, m.get(reg) | bits);
        m.updateIrq();
    }

    /// The firmware halted with an error to report.
    pub fn halt(m: *Model) void {
        m.raiseStatus(intr.HISR0, intr.HALT_C2H_INT);
    }

    /// The order rules (see the file's head).
    fn check(m: *Model, base: u32, old: u32, new: u32, off: u32) void {
        _ = off;
        switch (base) {
            regs.EFUSE_CTRL => if (new & (regs.EF_RDY | regs.EF_MODE_SEL_MASK) != 0) {
                m.efuse_programs += 1;
            } else {
                const ok = m.get(regs.EFUSE_CTRL_2) & regs.EF_BURST != 0 and
                    m.get(regs.PMC_DBG_CTRL2) & regs.SYSON_DIS_PMCR_WRMSK != 0 and
                    m.get(regs.WL_BT_PWR_CTRL) & regs.BT_DISN_EN == 0;
                if (!ok) m.violate("efuse read without its power cut released");
            },
            regs.EFUSE_CTRL_1 => m.efuse_programs += 1,
            regs.EFUSE_CTRL_2 => if ((old ^ new) & ~(regs.EF_BURST | regs.R_SYM_AUTOLOAD_WITH_PMC_SEL) != 0) {
                m.efuse_programs += 1;
            },
            regs.WLAN_XTAL_SI_CTRL => if (new & regs.XTAL_SI_CMD_POLL != 0) {
                const addr = regs.get(regs.XTAL_SI_ADDR_MASK, new);
                if (addr == regs.XtalSi.EFUSE_LOW_ADDR or addr == regs.XtalSi.EFUSE_CTRL or addr == regs.XtalSi.EFUSE_READ_VAL)
                    m.efuse_programs += 1;
                const writes = regs.get(regs.XTAL_SI_MODE_MASK, new) == regs.XTAL_SI_NORMAL_WRITE;
                if (writes and m.get(regs.HCI_OPT_CTRL) & regs.HCI_WLAN_IO_EN == 0)
                    m.violate("XTAL SI written with the host interface's I/O off");
            },
            regs.WDE_PKTBUF_CFG, regs.PLE_PKTBUF_CFG, regs.CH_PAGE_CTRL => {
                const want = regs.MAC_FUNC_EN | regs.DMAC_FUNC_EN_BIT;
                if (m.get(regs.DMAC_FUNC_EN) & want != want) m.violate("DLE or HFC set up with the DMAC off");
            },
            else => {},
        }
        if (isRingReg(base) and m.get(regs.HAXI_INIT_CFG1) & (regs.TXDMA_EN | regs.RXDMA_EN) != 0)
            m.violate("a ring given to the card while its DMA runs");
        if (base >= regs.BBMCU_ADDR_OFFSET + 0x6800 and base < regs.BBMCU_ADDR_OFFSET + 0x7000 and
            m.get(regs.DMAC_SYS_CR32B) & 0xFFFF != 0x7FF9)
            m.violate("BB MCU written before its preinit");
        if (base >= 0x10000 and base < 0x18000) {
            const band: u32 = if (base >= 0x10000 + regs.CMAC1_OFFSET) 1 else 0;
            const at = band * regs.CMAC1_OFFSET;
            if (base != regs.CMAC_FUNC_EN + at and base != regs.CK_EN + at) {
                const fen = if (band == 0) regs.CMAC0_FEN else regs.CMAC1_FEN;
                const on = m.get(regs.FEN_RST_ENABLE) & fen != 0 and
                    m.get(regs.CMAC_FUNC_EN + at) & regs.CMAC_FUNC_EN_SET == regs.CMAC_FUNC_EN_SET;
                if (!on) m.violate(if (band == 0) "CMAC register written before its power and functions" else "second CMAC's register written before its power and functions");
            }
        }
        const hfc = (base >= mr.CH0_PAGE_CTRL and base < mr.CH0_PAGE_CTRL + 48) or base == mr.PUB_PAGE_CTRL1 or
            base == mr.PUB_PAGE_CTRL2 or base == mr.WP_PAGE_CTRL1 or base == mr.WP_PAGE_CTRL2;
        if (hfc and m.get(regs.HCI_FC_CTRL) & regs.HCI_FC_EN != 0) m.violate("flow control set while it runs");
        const quota = (base >= regs.WDE_QTA0_CFG and base < regs.WDE_QTA0_CFG + 20) or
            (base >= regs.PLE_QTA0_CFG and base < regs.PLE_QTA0_CFG + 52);
        // (Given again unchanged while they run is the quota change's way.)
        if (quota and old != new and m.get(regs.DMAC_FUNC_EN) & (regs.DLE_WDE_EN | regs.DLE_PLE_EN) != 0) m.violate("DLE quota changed while it runs");
        if (base >= 0x8000 and base < regs.BBMCU_ADDR_OFFSET and m.mac_state != regs.MAC_ON)
            m.violate("MAC register written with the MAC off");
    }

    fn isRingReg(base: u32) bool {
        if (base >= regs.txbdNum(0) and base < regs.rxbdNum(2)) return true;
        if (base >= regs.txbdDesaL(0) and base < regs.txbdDesaL(13)) return true;
        if (base >= regs.rxbdDesaL(0) and base < regs.rxbdDesaL(2)) return true;
        return false;
    }

    /// The card's answers.
    fn behave(m: *Model, base: u32, old: u32, new: u32, off: u32, width: u8) void {
        switch (base) {
            regs.SYS_PW_CTRL => {
                var v = new;
                if (new & regs.APFN_ONMAC != 0) m.mac_state = regs.MAC_ON;
                if (new & regs.APFM_OFFMAC != 0) m.mac_state = regs.MAC_OFF;
                v &= ~(regs.APFN_ONMAC | regs.APFM_OFFMAC);
                m.raw(base, v);
            },
            regs.HCI_OPT_CTRL => {
                var v = new & ~(regs.HAXIDMA_IO_ST | regs.HCI_WLAN_IO_ST | regs.HAXIDMA_BACKUP_RESTORE_ST);
                if (new & regs.HAXIDMA_IO_EN != 0) v |= regs.HAXIDMA_IO_ST;
                if (new & regs.HCI_WLAN_IO_EN != 0) v |= regs.HCI_WLAN_IO_ST;
                m.raw(base, v);
            },
            regs.SYSON_FSM_MON => m.raw(base, new & ~regs.WLAN_FSM_STATE_MASK),
            regs.WLLPS_CTRL => if (new & regs.FORCE_LEAVE_LPS != 0 and m.mac_state == regs.MAC_LPS) {
                m.mac_state = regs.MAC_ON;
            },
            regs.WLAN_XTAL_SI_CTRL => if (new & regs.XTAL_SI_CMD_POLL != 0) {
                const addr: u8 = @intCast(regs.get(regs.XTAL_SI_ADDR_MASK, new));
                var v = new & ~regs.XTAL_SI_CMD_POLL;
                if (regs.get(regs.XTAL_SI_MODE_MASK, new) == regs.XTAL_SI_NORMAL_READ) {
                    if (m.xtal_read_stuck) v = new & ~regs.XTAL_SI_DATA_MASK;
                    if (!m.xtal_read_stuck) v = (v & ~regs.XTAL_SI_DATA_MASK) | regs.field(regs.XTAL_SI_DATA_MASK, m.xtal[addr]);
                } else {
                    const mask: u8 = @intCast(regs.get(regs.XTAL_SI_BITMASK_MASK, new));
                    const data: u8 = @intCast(regs.get(regs.XTAL_SI_DATA_MASK, new));
                    m.xtal[addr] = (m.xtal[addr] & ~mask) | (data & mask);
                }
                m.raw(base, v);
            },
            regs.EFUSE_CTRL => if (new & (regs.EF_RDY | regs.EF_MODE_SEL_MASK) == 0) {
                const a = regs.get(regs.EF_ADDR_MASK, new);
                const w = if (a + 4 <= m.efuse.len) std.mem.readInt(u32, m.efuse[a..][0..4], .little) else 0xFFFF_FFFF;
                m.raw(regs.EFUSE_CTRL_1, w);
                m.raw(base, new | regs.EF_RDY);
            },
            regs.DMAC_FUNC_EN => {
                const both = regs.DLE_WDE_EN | regs.DLE_PLE_EN;
                const rdy: u32 = if (new & both == both) regs.DLE_MGN_INI_RDY else 0;
                m.raw(regs.WDE_INI_STATUS, rdy);
                m.raw(regs.PLE_INI_STATUS, rdy);
            },
            regs.HAXI_INIT_CFG1 => m.raw(base, new & ~regs.SET_BDRAM_BOUND),
            regs.TXBD_RWPTR_CLR1 => {
                for (m.tx_rp[0..rtw.pci.CH_H2C], 0..) |*p, ch| {
                    if (new >> @intCast(ch) & 1 != 0) p.* = 0;
                }
                // (The firmware commands' channel with the others.)
                if (new >> rtw.pci.CH_H2C & 1 != 0) {
                    m.h2c_rp = 0;
                    m.raw(regs.txbdIdx(rtw.pci.CH_H2C), 0);
                }
            },
            regs.RXBD_RWPTR_CLR1 => {
                m.rx_hw = 0;
                m.rx_tag = 1;
                m.rpq_hw = 0;
                m.rpq_tag = 1;
                m.raw(regs.rxbdIdx(rtw.pci.RXQ), 0);
                m.raw(regs.rxbdIdx(rtw.pci.RPQ), 0);
            },
            // The MAC's own init: its parts say they are done.
            mr.SS_CTRL => if (new & mr.SS_EN != 0) m.raw(base, new | mr.SS_INIT_DONE),
            mr.MLO_INIT_CTL => if (old & mr.MLO_TABLE_REINIT != 0 and new & mr.MLO_TABLE_REINIT == 0) {
                m.raw(base, new | mr.MLO_TABLE_INIT_DONE);
            },
            mr.ADDR_CAM_CTRL, mr.ADDR_CAM_CTRL + regs.CMAC1_OFFSET => m.raw(base, new & ~mr.ADDR_CAM_CLR),
            rtw.dbcc.PLE_BUFMGN_CTL => if (new & rtw.dbcc.PLE_AVAL_UPD_REQ != 0) {
                m.aval_updates.append(m.gpa, @intCast(regs.get(rtw.dbcc.PLE_AVAL_UPD_QTAID_MASK, new))) catch {};
                m.raw(base, new & ~rtw.dbcc.PLE_AVAL_UPD_REQ);
            },
            // A recovery's steps (see `l1Step`).
            regs.HALT_H2C_CTRL => if (new & 1 != 0) {
                m.raw(base, 0);
                m.l1Step(m.get(regs.HALT_H2C));
            },
            regs.HALT_H2C => if (m.l1_ahead and new != rtw.ser.SET_L1_RESET_START_DMAC) m.l1Step(new),
            // Status bits cleared by writing them.
            intr.HISR0, intr.HAXI_HISR00, intr.PCIE_DMA_ISR => m.raw(base, old & ~new),
            intr.PCIE_HISR => m.raw(base, 0),
            mr.RESPBA_CAM_CTRL => m.raw(base, (new & ~mr.BACAM_RST_MASK) | regs.field(mr.BACAM_RST_MASK, mr.BACAM_RST_DONE)),
            regs.HCI_FC_CTRL => if (new & regs.HCI_FC_EN != 0) {
                m.raw(mr.PUB_PAGE_INFO1, 0);
                m.raw(mr.PUB_PAGE_INFO2, regs.get(mr.PUBPG_ALL_MASK, m.get(mr.PUB_PAGE_CTRL2)) - @intFromBool(m.hfc_lies));
            },
            regs.PLATFORM_ENABLE => {
                const rose = old & regs.WCPU_EN == 0 and new & regs.WCPU_EN != 0;
                if (rose and new & regs.HOLD_AFTER_RESET == 0 and m.get(regs.WCPU_FW_CTRL) & regs.WLANCPU_FWDL_EN != 0) {
                    // The CPU boots into its download ROM.
                    m.boots += 1;
                    m.stage = 0;
                    m.data[0].clearRetainingCapacity();
                    m.data[1].clearRetainingCapacity();
                    m.raw(regs.WCPU_FW_CTRL, m.get(regs.WCPU_FW_CTRL) | regs.H2C_PATH_RDY);
                }
            },
            else => {},
        }
        m.radio.wrote(m.gpa, m.reg, base, old, m.get(base));
        if (base == regs.txbdIdx(rtw.pci.CH_H2C) and off == base and width == 2) m.kick(@truncate(new));
        if (base == regs.rxbdIdx(rtw.pci.RXQ) and off == base and width == 2) {
            m.deliver();
            if (m.flood) |f| if (m.pending.items.len == 0) m.frame(f, 4 * 50);
        }
        if (base == regs.rxbdIdx(rtw.pci.RPQ) and off == base and width == 2) m.deliverRpq();
        if (base >= regs.txbdIdx(0) and base < regs.txbdIdx(rtw.pci.CH_H2C) and off == base and width == 2) m.txKick((base - regs.txbdIdx(0)) / 4, @truncate(new));
    }

    /// A step of a recovery the driver told: the firmware's answer, its
    /// next error code, unless it is stuck there.
    fn l1Step(m: *Model, step: u32) void {
        const answer: u32 = switch (step) {
            rtw.ser.SET_L1_RESET_START_DMAC => rtw.ser.ERR_L1_ERR_DMAC,
            rtw.ser.SET_L1_DISABLE_EN => rtw.ser.ERR_L1_RESET_DISABLE_DMAC_DONE,
            rtw.ser.SET_L1_RCVY_EN => rtw.ser.ERR_L1_RESET_RECOVERY_DONE,
            else => return m.violate("an unknown step told to the firmware"),
        };
        if (step == rtw.ser.SET_L1_DISABLE_EN and m.get(regs.HAXI_INIT_CFG1) & (regs.TXDMA_EN | regs.RXDMA_EN) != 0)
            m.violate("recovery's reset told with the DMA running");
        m.l1_steps += 1;
        if (m.l1_stuck_at == m.l1_steps) return;
        m.haltWith(answer);
    }

    /// The H2C ring's new host index: the card takes each packet.
    fn kick(m: *Model, wp: u16) void {
        const hci = m.get(regs.HCI_FUNC_EN) & regs.HCI_TXDMA_EN != 0;
        const dma = m.get(regs.HAXI_INIT_CFG1) & regs.TXDMA_EN != 0;
        const open = m.get(regs.HAXI_DMA_STOP1) & regs.stopCh(12) == 0;
        if (!hci or !dma or !open) {
            m.violate("H2C kicked with its DMA off or its channel stopped");
            return;
        }
        const base_l = m.get(regs.txbdDesaL(rtw.pci.CH_H2C));
        const base_h = m.get(regs.txbdDesaL(rtw.pci.CH_H2C) + 4);
        const ring = @as(u64, base_h) << 32 | base_l;
        while (m.h2c_rp != wp) {
            const bd = m.dmaSlice(ring + m.h2c_rp * 8, 8) orelse return m.violate("H2C ring not in DMA memory");
            const len = std.mem.readInt(u16, bd[0..2], .little);
            const opt = std.mem.readInt(u16, bd[2..4], .little);
            const lo = std.mem.readInt(u32, bd[4..8], .little);
            const hi: u64 = regs.get(regs.genmask(13, 6), opt);
            const pkt = m.dmaSlice(hi << 32 | lo, len) orelse return m.violate("H2C packet not in DMA memory");
            m.take(pkt);
            m.h2c_rp = (m.h2c_rp + 1) % rtw.pci.TX_LEN;
        }
        const idx = regs.txbdIdx(rtw.pci.CH_H2C);
        m.raw(idx, (m.get(idx) & ~regs.TXBD_HW_IDX_MASK) | regs.field(regs.TXBD_HW_IDX_MASK, m.h2c_rp));
    }

    fn dmaSlice(m: *Model, iova: u64, len: usize) ?[]const u8 {
        for (m.dma) |r| {
            if (iova >= r.iova and iova + len <= r.iova + r.mem.len) {
                const at: usize = @intCast(iova - r.iova);
                return r.mem[at..][0..len];
            }
        }
        return null;
    }

    fn take(m: *Model, pkt: []const u8) void {
        const d0 = std.mem.readInt(u32, pkt[0..4], .little);
        const len = d0 & 0x3FFF;
        const kind = regs.get(regs.genmask(29, 24), d0);
        if (len + 24 != pkt.len) return m.violate("H2C descriptor's length wrong");
        const body = pkt[24..];
        var ctrl = m.get(regs.WCPU_FW_CTRL);
        if (kind == rtw.pci.TYPE_H2C and m.stage == 2) return m.command(body);
        if (kind == rtw.pci.TYPE_H2C) {
            if (ctrl & regs.H2C_PATH_RDY == 0) return m.violate("H2C before its path was ready");
            const h0 = std.mem.readInt(u32, body[0..4], .little);
            const h1 = std.mem.readInt(u32, body[4..8], .little);
            if (h0 & 3 != 1 or regs.get(regs.genmask(7, 2), h0) != 3 or regs.get(regs.genmask(15, 8), h0) != 0)
                return m.violate("H2C not the firmware header's");
            if (regs.get(regs.genmask(13, 0), h1) != body.len) return m.violate("H2C header's length wrong");
            if (m.stage > 1) return m.violate("a third firmware header");
            const hdr = m.gpa.dupe(u8, body[8..]) catch return;
            m.headers.append(m.gpa, hdr) catch return;
            m.expect[m.stage] = sectionBytes(hdr);
            m.raw(regs.WCPU_FW_CTRL, ctrl | regs.DLFW_PATH_RDY);
        } else if (kind == rtw.pci.TYPE_FWDL) {
            if (ctrl & regs.DLFW_PATH_RDY == 0) return m.violate("download data before its header");
            if (m.stage > 1) return m.violate("download data after both firmwares");
            const s = m.stage;
            m.data[s].appendSlice(m.gpa, body) catch return;
            if (m.data[s].items.len >= m.expect[s]) {
                if (m.data[s].items.len > m.expect[s]) m.violate("more download data than the header said");
                ctrl &= ~regs.DLFW_PATH_RDY;
                ctrl &= ~(if (s == 0) regs.WLANCPU_FWDL_EN else regs.BBMCU0_FWDL_EN);
                m.stage += 1;
                if (m.stage == 2) {
                    const st: u32 = if (m.fail_downloads > 0) 4 else 3;
                    if (m.fail_downloads > 0) m.fail_downloads -= 1;
                    ctrl = (ctrl & ~regs.WCPU_FWDL_STATUS_MASK) | regs.field(regs.WCPU_FWDL_STATUS_MASK, st);
                }
                m.raw(regs.WCPU_FW_CTRL, ctrl);
            }
        } else m.violate("H2C packet of an unknown type");
    }

    /// The section bytes a downloaded header announces.
    fn sectionBytes(hdr: []const u8) usize {
        const w6 = std.mem.readInt(u32, hdr[24..28], .little);
        const n = regs.get(regs.genmask(15, 8), w6);
        var total: usize = 0;
        for (0..n) |i| {
            const w1 = std.mem.readInt(u32, hdr[48 + 16 * i + 4 ..][0..4], .little);
            total += regs.get(regs.genmask(23, 0), w1);
            if (w1 & regs.bit(28) != 0) total += 8;
        }
        return total;
    }

    // The firmware at work.

    /// A command as the firmware took it; `at`: the writes made before it.
    pub const Cmd = struct { class: u8, func: u8, seq: u8, len: u32, rack: bool, dack: bool, body: []u8, at: usize };
    pub const AddrCam = struct { valid: bool = false, mac_id: u8 = 0, sec_map: u8 = 0, sec_ent: [7]u8 = @splat(0) };
    pub const ScanChan = struct { ch: u8, band: u8, dfs: bool, pkt_ids: [8]u8, period: u32, w1: u32 };

    /// An H2C command to the running firmware: recorded, and answered as
    /// the firmware does (packet offloads, a scan's channels and start).
    fn command(m: *Model, body: []const u8) void {
        if (body.len < 8) return m.violate("H2C command shorter than its header");
        const h0 = std.mem.readInt(u32, body[0..4], .little);
        const h1 = std.mem.readInt(u32, body[4..8], .little);
        if (regs.get(regs.genmask(13, 0), h1) != body.len) return m.violate("H2C header's length wrong");
        const cat: u8 = @intCast(h0 & 3);
        const class: u8 = @intCast(regs.get(regs.genmask(7, 2), h0));
        const func: u8 = @intCast(regs.get(regs.genmask(15, 8), h0));
        const seq: u8 = @intCast(h0 >> 24);
        if (cat == 2) return m.radio.command(m, class, func, body[8..]);
        const b = body[8..];
        const copy = m.gpa.dupe(u8, b) catch return;
        m.cmds.append(m.gpa, .{ .class = class, .func = func, .seq = seq, .len = @intCast(b.len), .rack = h1 & regs.bit(14) != 0, .dack = h1 & regs.bit(15) != 0, .body = copy, .at = m.writes.items.len }) catch m.gpa.free(copy);
        if (m.mute or cat != 1) return;
        if (class != rtw.scan.H2C_CL_MAC_FW_OFLD) {
            const ok = m.station(class, func, b);
            if (h1 & regs.bit(15) != 0) m.doneAckOf(class, func, seq, if (ok and m.refuse_class != class) 0 else 1);
            return;
        }
        switch (func) {
            rtw.scan.H2C_FUNC_PACKET_OFLD => {
                const w = std.mem.readInt(u32, b[0..4], .little);
                const id: u8 = @truncate(w);
                const op: u8 = @intCast(regs.get(regs.genmask(10, 8), w));
                const len: u16 = @intCast(w >> 16);
                if (op == rtw.scan.PKT_OFLD_ADD) {
                    if (len + 4 != b.len) m.violate("packet offload's length wrong");
                    const taken = m.pkts[id] == null and len >= 10;
                    if (taken) m.pkts[id] = len;
                    m.c2h(1, 2, .{ id | @as(u32, op) << 8 | @as(u32, if (taken) len else 0) << 16, 0 });
                } else {
                    if (m.pkts[id] == null) m.violate("a packet deleted that was not added");
                    m.pkts[id] = null;
                    m.c2h(1, 2, .{ id | @as(u32, op) << 8, 0 });
                }
            },
            rtw.scan.H2C_FUNC_ADD_SCANOFLD_CH => {
                const n = b[0];
                if (b[1] != 8 or b.len != 4 + @as(usize, n) * 32) m.violate("scan list's size wrong");
                m.n_chans = 0;
                for (0..n) |i| {
                    const e = b[4 + 32 * i ..][0..32];
                    const w0 = std.mem.readInt(u32, e[0..4], .little);
                    const w1 = std.mem.readInt(u32, e[4..8], .little);
                    var c: ScanChan = .{ .ch = @intCast(w0 >> 24), .band = @intCast(regs.get(regs.genmask(4, 3), w1)), .dfs = w1 & regs.bit(5) != 0, .pkt_ids = e[12..20].*, .period = std.mem.readInt(u32, e[28..32], .little), .w1 = w1 };
                    for (c.pkt_ids) |id| if (id != 0xFF and m.pkts[id] == null) m.violate("a channel probes with a packet not added");
                    if (regs.get(regs.genmask(23, 16), w0) != c.ch) m.violate("scan channel's centre not its primary");
                    c.period = if (c.period == 0) w0 & 0xFF else c.period;
                    m.chans[i] = c;
                    m.n_chans += 1;
                }
                m.doneAck(func, seq, 0);
            },
            rtw.scan.H2C_FUNC_SCANOFLD_BE => {
                const w0 = std.mem.readInt(u32, b[0..4], .little);
                const start = w0 & 3 == 1;
                m.doneAck(func, seq, 0);
                if (!start) {
                    if (m.scan_held) m.scanRsp(0, 5, 1);
                    m.scan_held = false;
                    return;
                }
                const n_opch = regs.get(regs.genmask(15, 8), std.mem.readInt(u32, b[4..8], .little));
                if (b.len != 40 + 20 * n_opch or n_opch > 1) m.violate("scan command's size not this firmware's");
                if (std.mem.readInt(u32, b[36..40], .little) != 10 | 1 << 8 | 5 << 16) m.violate("scan command's part sizes wrong");
                const opch_end = regs.get(regs.genmask(31, 24), std.mem.readInt(u32, b[8..12], .little));
                if (opch_end != @as(u32, if (n_opch == 0) 0xFF else 0)) m.violate("scan command's last operating channel wrong");
                m.scan_w0 = w0;
                m.scan_opch = if (n_opch == 1) .{ word(b, 10), word(b, 11), word(b, 12), word(b, 13), word(b, 14) } else null;
                if (m.n_chans == 0) m.violate("scan started with no channels");
                if (m.scan_hold) {
                    m.scan_held = true;
                    return;
                }
                for (m.chans[0..m.n_chans]) |c| {
                    m.scanRsp(c.ch, 3, 0);
                    if (c.ch == m.ap_ch and m.ap_frame.len != 0) m.frame(m.ap_frame, m.ap_rssi_raw);
                    m.scanRsp(c.ch, 4, 0);
                }
                m.n_chans = 0;
                m.scanRsp(0, 5, 1);
            },
            rtw.assoc.H2C_FUNC_TRX_PROTECT => {
                if (b.len != rtw.assoc.TRX_PROTECT_LEN) m.violate("paths' command's size wrong");
                const bands = word(b, 0) & 7;
                const on = word(b, 1) & 1 != 0;
                for (0..2) |i| {
                    if (bands >> @intCast(i) & 1 != 0) m.trx_protect[i] = on;
                }
                if (m.trx_protect_answers) m.doneAck(func, seq, 0);
            },
            rtw.assoc.H2C_FUNC_USR_EDCA => {
                if (b.len != rtw.assoc.EDCA_LEN) m.violate("contention parameters' size wrong");
                const w0 = word(b, 0);
                if (w0 & 0x13 != 0) m.violate("contention parameters not the EDCA's of the first WMM");
                const ac = regs.get(regs.genmask(6, 5), w0);
                m.edca[ac] = word(b, 1);
                m.edcas += 1;
            },
            else => {},
        }
    }

    fn doneAck(m: *Model, func: u8, seq: u8, ret: u8) void {
        m.doneAckOf(rtw.scan.H2C_CL_MAC_FW_OFLD, func, seq, ret);
    }

    fn doneAckOf(m: *Model, class: u8, func: u8, seq: u8, ret: u8) void {
        m.c2h(0, 1, .{ 1 | @as(u32, class) << 2 | @as(u32, func) << 8 | @as(u32, ret) << 16 | @as(u32, seq) << 24, 0 });
    }

    fn word(b: []const u8, i: usize) u32 {
        return std.mem.readInt(u32, b[4 * i ..][0..4], .little);
    }

    /// The commands for the second band, the station and its keys: their
    /// sizes, and their order (see the file's head). Whether it was taken.
    fn station(m: *Model, class: u8, func: u8, b: []const u8) bool {
        switch (class) {
            rtw.assoc.H2C_CL_FW_INFO => if (func == rtw.assoc.H2C_FUNC_MAC_GENERAL_PKT) {
                if (b.len != rtw.assoc.GENERAL_PKT_LEN) return m.bad("general packets' size wrong");
                const w0 = word(b, 0);
                if (!m.roles[w0 & 0x7F]) return m.bad("general packets for a role not made");
                const ids = [3]u8{ @truncate(w0 >> 16), @truncate(w0 >> 24), b[4] };
                for (ids) |id| if (id != 0xFF and m.pkts[id] == null) return m.bad("a general packet not added");
                m.general = ids;
            },
            rtw.dbcc.H2C_CL_MAC_MEDIA_RPT => switch (func) {
                rtw.dbcc.H2C_FUNC_NOTIFY_DBCC => {
                    if (b.len != 4) return m.bad("DBCC notice's size wrong");
                    const bb1 = rtw.dbcc.FEN_BB1PLAT_RSTB | rtw.dbcc.FEN_BB1_IP_RSTN;
                    const fen = m.get(regs.FEN_RST_ENABLE);
                    if (word(b, 0) & 1 != 0 and (fen & regs.CMAC1_FEN == 0 or fen & bb1 != bb1))
                        return m.bad("firmware told of the second band before its CMAC and BB");
                    m.dbcc_on = word(b, 0) & 1 != 0;
                },
                rtw.role.H2C_FUNC_MAC_FWROLE_MAINTAIN => {
                    if (b.len != 4) return m.bad("role command's size wrong");
                    const id = word(b, 0) & 0x7F;
                    const mode = regs.get(regs.genmask(12, 10), word(b, 0));
                    if (mode == rtw.role.ROLE_CREATE) {
                        if (m.roles[id]) return m.bad("a role made twice");
                        m.roles[id] = true;
                    } else if (mode == rtw.role.ROLE_REMOVE) {
                        if (!m.roles[id]) return m.bad("a role removed that was not made");
                        m.roles[id] = false;
                    }
                },
                rtw.role.H2C_FUNC_MAC_JOININFO => {
                    if (b.len != 12) return m.bad("join information not in its BE form");
                    if (!m.roles[word(b, 0) & 0x7F]) return m.bad("join information for a role not made");
                    m.joins += 1;
                },
                else => {},
            },
            rtw.role.H2C_CL_MAC_ADDR_CAM_UPDATE => {
                if (b.len != m.addr_cam_len) return m.bad("address CAM command not this firmware's size");
                const idx = word(b, 1) & 0xFF;
                const valid = word(b, 2) & 1 != 0;
                const id: u8 = @truncate(word(b, 8));
                if (valid and !m.roles[id]) return m.bad("address CAM entry for a role not made");
                const map: u8 = @truncate(word(b, 10));
                var ent: [7]u8 = undefined;
                ent[0] = @truncate(word(b, 10) >> 8);
                ent[1] = @truncate(word(b, 10) >> 16);
                ent[2] = @truncate(word(b, 10) >> 24);
                for (0..4) |i| ent[3 + i] = @truncate(word(b, 11) >> @intCast(8 * i));
                for (0..7) |i| {
                    if (map >> @intCast(i) & 1 != 0 and (ent[i] >= 32 or m.scam[ent[i]] == null))
                        return m.bad("address CAM entry points at a security entry not given");
                }
                m.acam[idx] = .{ .valid = valid, .mac_id = id, .sec_map = map, .sec_ent = ent };
            },
            rtw.cam.H2C_CL_MAC_SEC_CAM => {
                if (b.len != 24) return m.bad("security CAM command's size wrong");
                const idx = word(b, 0) & 0xFF;
                if (idx >= 32) return m.bad("security CAM entry out of range");
                m.scam[idx] = .{ word(b, 2), word(b, 3), word(b, 4), word(b, 5) };
            },
            rtw.cam.H2C_CL_MAC_FR_EXCHG => {
                if (func == rtw.cam.H2C_FUNC_MAC_DCTLINFO_UD_V2 and b.len != rtw.cam.DCTL_V2_LEN) return m.bad("DMAC table command's size wrong");
                if (!m.roles[word(b, 0) & 0x7F]) return m.bad("a MAC ID's table before its role");
                if (func == rtw.port.H2C_FUNC_MAC_CCTLINFO_UD_G7) {
                    if (b.len != rtw.port.CCTL_G7_LEN) return m.bad("CMAC table command's size wrong");
                    m.cctls += 1;
                } else m.dctls += 1;
            },
            else => {},
        }
        return true;
    }

    fn bad(m: *Model, what: []const u8) bool {
        m.violate(what);
        return false;
    }

    fn scanRsp(m: *Model, ch: u8, reason: u32, status: u32) void {
        const band: u32 = if (ch > 14) 1 else 0;
        m.c2hScan(.{ ch | reason << 16 | status << 20, 0, 0, band << 24, 0, 0, 0 });
    }

    /// A C2H message: header (category MAC), `w2` on.
    fn c2h(m: *Model, class: u32, func: u32, w: [2]u32) void {
        var p: [16]u8 = undefined;
        std.mem.writeInt(u32, p[0..4], 1 | class << 2 | func << 8, .little);
        std.mem.writeInt(u32, p[4..8], 16, .little);
        std.mem.writeInt(u32, p[8..12], w[0], .little);
        std.mem.writeInt(u32, p[12..16], w[1], .little);
        m.queue(10, &p, null);
    }

    fn c2hScan(m: *Model, w: [7]u32) void {
        var p: [36]u8 = undefined;
        std.mem.writeInt(u32, p[0..4], 1 | 1 << 2 | 9 << 8, .little);
        std.mem.writeInt(u32, p[4..8], 36, .little);
        for (w, 0..) |x, i| std.mem.writeInt(u32, p[8 + 4 * i ..][0..4], x, .little);
        m.queue(10, &p, null);
    }

    /// A log line of the firmware's (`RTW89_MAC_C2H_FUNC_C2H_LOG`).
    pub fn c2hLog(m: *Model) void {
        m.c2h(0, 2, .{ 0x6f6c, 0 });
    }

    /// A frame heard, with its PHY report's signal.
    pub fn frame(m: *Model, f: []const u8, rssi_raw: u16) void {
        m.queue(0, f, rssi_raw);
    }

    /// A packet for the RX queue: its descriptor (short, with a PHY
    /// report when there is a signal) and the packet, sent when a buffer
    /// is free.
    pub fn queue(m: *Model, kind: u32, pkt: []const u8, rssi_raw: ?u16) void {
        const phy: usize = if (rssi_raw != null) 8 else 0;
        const buf = m.gpa.alloc(u8, 24 + phy + pkt.len) catch return;
        @memset(buf, 0);
        const d0 = @as(u32, @intCast(pkt.len)) | kind << 24 | @as(u32, if (phy != 0) 1 else 0) << 22;
        std.mem.writeInt(u32, buf[0..4], d0, .little);
        std.mem.writeInt(u32, buf[12..16], m.next_d3, .little);
        m.next_d3 = 0;
        if (rssi_raw) |r| std.mem.writeInt(u32, buf[24..28], r, .little);
        @memcpy(buf[24 + phy ..], pkt);
        m.pending.append(m.gpa, buf) catch return m.gpa.free(buf);
        m.deliver();
    }

    /// A whole RX buffer for the RX queue: descriptor and packet.
    pub fn queueRaw(m: *Model, bytes: []const u8) void {
        const buf = m.gpa.dupe(u8, bytes) catch return;
        m.pending.append(m.gpa, buf) catch return m.gpa.free(buf);
        m.deliver();
    }

    /// The pending packets put in the RX buffers the host has given back
    /// (the ring full when the card's index reaches the host's).
    fn deliver(m: *Model) void {
        const idx_reg = regs.rxbdIdx(rtw.pci.RXQ);
        const base_l = m.get(regs.rxbdDesaL(rtw.pci.RXQ));
        const base_h = m.get(regs.rxbdDesaL(rtw.pci.RXQ) + 4);
        const ring = @as(u64, base_h) << 32 | base_l;
        while (m.pending.items.len > 0) {
            const host = m.get(idx_reg) & 0xFFF;
            if (m.rx_hw == host) return;
            const bd = m.dmaSlice(ring + m.rx_hw * 8, 8) orelse return m.violate("RX ring not in DMA memory");
            const len = std.mem.readInt(u16, bd[0..2], .little);
            const opt = std.mem.readInt(u16, bd[2..4], .little);
            const lo = std.mem.readInt(u32, bd[4..8], .little);
            const hi: u64 = regs.get(regs.genmask(13, 6), opt);
            const p = m.pending.orderedRemove(0);
            defer m.gpa.free(p);
            if (p.len + 4 > len) return m.violate("RX buffer smaller than a packet");
            const dst = m.dmaMut(hi << 32 | lo, p.len + 4) orelse return m.violate("RX buffer not in DMA memory");
            @memcpy(dst[4..], p);
            const info = @as(u32, @intCast(p.len)) | regs.bit(14) | m.rx_tag << 16;
            std.mem.writeInt(u32, dst[0..4], info, .little);
            m.rx_tag = m.rx_tag % 0x1FFF + 1;
            m.rx_hw = (m.rx_hw + 1) % rtw.pci.RX_LEN;
            m.raw(idx_reg, (m.get(idx_reg) & 0xFFFF) | m.rx_hw << 16);
            m.raiseStatus(intr.PCIE_DMA_ISR, intr.RX_RX0P2);
        }
    }

    fn dmaMut(m: *Model, iova: u64, len: usize) ?[]u8 {
        for (m.dma) |r| {
            if (iova >= r.iova and iova + len <= r.iova + r.mem.len) {
                const at: usize = @intCast(iova - r.iova);
                return r.mem[at..][0..len];
            }
        }
        return null;
    }

    // Frames sent.

    /// A frame as the card took it: its channel, its WD (body and info),
    /// its page's sequence number, its bytes gathered from its address
    /// entries.
    pub const TxFrame = struct { ch: u32, wd: [64]u8, seq: u16, frame: []u8 };

    /// A TX channel's new host index: each WD page taken, its frame
    /// gathered, a release report for it queued (or held back).
    fn txKick(m: *Model, ch: u32, wp: u16) void {
        const hci = m.get(regs.HCI_FUNC_EN) & regs.HCI_TXDMA_EN != 0;
        const dma = m.get(regs.HAXI_INIT_CFG1) & regs.TXDMA_EN != 0;
        const open = m.get(regs.HAXI_DMA_STOP1) & regs.stopCh(@intCast(ch)) == 0;
        if (!hci or !dma or !open) return m.violate("TX kicked with its DMA off or its channel stopped");
        const ring = @as(u64, m.get(regs.txbdDesaL(ch) + 4)) << 32 | m.get(regs.txbdDesaL(ch));
        while (m.tx_rp[ch] != wp) {
            const bd = m.dmaSlice(ring + m.tx_rp[ch] * 8, 8) orelse return m.violate("TX ring not in DMA memory");
            const len = std.mem.readInt(u16, bd[0..2], .little);
            const opt = std.mem.readInt(u16, bd[2..4], .little);
            const lo = std.mem.readInt(u32, bd[4..8], .little);
            const hi: u64 = regs.get(regs.genmask(13, 6), opt);
            m.tx_rp[ch] = (m.tx_rp[ch] + 1) % rtw.pci.TX_LEN;
            const page = m.dmaSlice(hi << 32 | lo, len) orelse return m.violate("WD page not in DMA memory");
            m.takeWd(ch, page);
        }
        const idx = regs.txbdIdx(ch);
        m.raw(idx, (m.get(idx) & ~regs.TXBD_HW_IDX_MASK) | regs.field(regs.TXBD_HW_IDX_MASK, m.tx_rp[ch]));
    }

    fn takeWd(m: *Model, ch: u32, page: []const u8) void {
        if (page.len < 64 + 8 + 6) return m.violate("WD page shorter than its parts");
        const w0 = word(page, 0);
        if (regs.get(regs.genmask(19, 16), w0) != ch) m.violate("WD's channel not the ring's");
        if (w0 & regs.bit(22) == 0 or w0 & regs.bit(7) == 0) m.violate("WD without its info or page bit");
        const n = regs.get(regs.genmask(31, 26), word(page, 1));
        if (64 + 8 + n * 6 != page.len) return m.violate("WD page's length not its parts'");
        const seq0 = std.mem.readInt(u16, page[64..66], .little);
        if (seq0 & 0x8000 == 0) m.violate("WD page's sequence not valid");
        var bytes: std.ArrayList(u8) = .empty;
        for (0..n) |i| {
            const e = page[72 + 6 * i ..][0..6];
            const lo = std.mem.readInt(u16, e[0..2], .little);
            const dma = @as(u64, (lo >> 11) & 0xF) << 32 | @as(u64, std.mem.readInt(u16, e[4..6], .little)) << 16 | std.mem.readInt(u16, e[2..4], .little);
            const piece = m.dmaSlice(dma, lo & 0x7FF) orelse {
                bytes.deinit(m.gpa);
                return m.violate("frame not in DMA memory");
            };
            bytes.appendSlice(m.gpa, piece) catch return;
            if ((lo & 0x8000 != 0) != (i + 1 == n)) m.violate("address entry's last bit wrong");
        }
        const size = regs.get(regs.genmask(13, 0), word(page, 2));
        if (size != bytes.items.len) m.violate("WD's packet size not its frame's");
        var tf: TxFrame = .{ .ch = ch, .wd = undefined, .seq = seq0 & 0x7FFF, .frame = bytes.toOwnedSlice(m.gpa) catch return };
        @memcpy(&tf.wd, page[0..64]);
        m.sent.append(m.gpa, tf) catch return m.gpa.free(tf.frame);
        const qsel = regs.get(regs.genmask(22, 17), word(page, 2));
        const macid = regs.get(regs.genmask(31, 24), word(page, 2));
        const rpp = @as(u32, tf.seq) << 16 | @as(u32, m.tx_status) << 13 | qsel << 8 | macid;
        if (m.hold_rpp) {
            m.held.append(m.gpa, rpp) catch {};
        } else m.releaseReports(&.{rpp});
    }

    /// Release reports sent, in one buffer of the release reports' queue.
    pub fn releaseReports(m: *Model, rpps: []const u32) void {
        const buf = m.gpa.alloc(u8, 24 + 4 * rpps.len) catch return;
        @memset(buf, 0);
        std.mem.writeInt(u32, buf[0..4], @as(u32, @intCast(4 * rpps.len)) | 2 << 24, .little);
        for (rpps, 0..) |r, i| std.mem.writeInt(u32, buf[24 + 4 * i ..][0..4], r, .little);
        m.rpq_pending.append(m.gpa, buf) catch return m.gpa.free(buf);
        m.deliverRpq();
    }

    /// The held reports let go, in one buffer.
    pub fn releaseHeld(m: *Model) void {
        m.hold_rpp = false;
        m.releaseReports(m.held.items);
        m.held.clearRetainingCapacity();
    }

    /// The release reports' packets put in the buffers given back.
    fn deliverRpq(m: *Model) void {
        const idx_reg = regs.rxbdIdx(rtw.pci.RPQ);
        const ring = @as(u64, m.get(regs.rxbdDesaL(rtw.pci.RPQ) + 4)) << 32 | m.get(regs.rxbdDesaL(rtw.pci.RPQ));
        while (m.rpq_pending.items.len > 0) {
            const host = m.get(idx_reg) & 0xFFF;
            if (m.rpq_hw == host) return;
            const bd = m.dmaSlice(ring + m.rpq_hw * 8, 8) orelse return m.violate("RP ring not in DMA memory");
            const opt = std.mem.readInt(u16, bd[2..4], .little);
            const lo = std.mem.readInt(u32, bd[4..8], .little);
            const hi: u64 = regs.get(regs.genmask(13, 6), opt);
            const p = m.rpq_pending.orderedRemove(0);
            defer m.gpa.free(p);
            const dst = m.dmaMut(hi << 32 | lo, p.len + 4) orelse return m.violate("RP buffer not in DMA memory");
            @memcpy(dst[4..], p);
            std.mem.writeInt(u32, dst[0..4], @as(u32, @intCast(p.len)) | regs.bit(14) | m.rpq_tag << 16, .little);
            m.rpq_tag = m.rpq_tag % 0x1FFF + 1;
            m.rpq_hw = (m.rpq_hw + 1) % rtw.pci.RX_LEN;
            m.raw(idx_reg, (m.get(idx_reg) & 0xFFFF) | m.rpq_hw << 16);
            m.raiseStatus(intr.PCIE_DMA_ISR, intr.RX_RPQ0);
        }
    }

    /// The firmware halted with error code `err`, or its watchdog ran
    /// out.
    pub fn haltWith(m: *Model, err: u32) void {
        m.raw(regs.HALT_C2H, err);
        m.raw(regs.HALT_C2H_CTRL, 1);
        m.raiseStatus(intr.HISR0, intr.HALT_C2H_INT);
    }
    pub fn watchdog(m: *Model) void {
        m.raiseStatus(intr.HISR0, intr.WDT_TIMEOUT_INT);
    }
};
