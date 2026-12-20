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
//! efuse read only with its power cut released.

const std = @import("std");
const rtw = @import("rtw89");
const regs = rtw.regs;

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
                    v = (v & ~regs.XTAL_SI_DATA_MASK) | regs.field(regs.XTAL_SI_DATA_MASK, m.xtal[addr]);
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
        if (base == regs.txbdIdx(rtw.pci.CH_H2C) and off == base and width == 2) m.kick(@truncate(new));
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
};
