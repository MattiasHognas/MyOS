//! The RTL8922AE's efuse, read only: its words read through the efuse
//! controller, and what the driver takes from them (the chip version,
//! the thermal calibration, the secure-boot key choice, and from the
//! logical map the RF block's board type, crystal calibration and
//! country). Linux's `rtw89` does the same (`efuse_be.c`, `efuse.c`). The
//! parsing is pure; the reads go through `rtw89_io.zig`, which refuses
//! every write that would program a word.

const regs = @import("rtw89_regs.zig");
const io_mod = @import("rtw89_io.zig");

pub const Error = io_mod.Error || error{
    /// An address or length not of whole words, or a map that does not
    /// parse.
    BadMap,
    /// The efuse says the field was never written.
    NotSet,
};

/// Read `out.len` bytes of the efuse from `addr`, 4 at a time: power the
/// efuse's reads on, write each word's address and wait for the ready
/// bit, take the word, and power them off (`dump_physical_efuse_map_ddv`).
/// `aphy_patch`: the chip is not the first cut (`cv != CHIP_CAV`).
pub fn dump(io: anytype, addr: u32, out: []u8, aphy_patch: bool) Error!void {
    if (addr % 4 != 0 or out.len % 4 != 0) return error.BadMap;
    try stateActive(io);
    // Power for the efuse's reads (`enable_efuse_pwr_cut_ddv`).
    io.set8(regs.PMC_DBG_CTRL2, regs.SYSON_DIS_PMCR_WRMSK);
    if (aphy_patch) {
        io.set16(regs.SYS_ISO_CTRL, regs.PWC_EV2EF_S);
        io.delayUs(1000);
        io.set16(regs.SYS_ISO_CTRL, regs.PWC_EV2EF_B);
        io.clr16(regs.SYS_ISO_CTRL, regs.ISO_EB2CORE);
    }
    io.set32(regs.EFUSE_CTRL_2, regs.EF_BURST);
    var i: usize = 0;
    while (i < out.len) : (i += 4) {
        const a: u32 = addr + @as(u32, @intCast(i));
        const before = io.refused;
        io.w32(regs.EFUSE_CTRL, regs.field(regs.EF_ADDR_MASK, a));
        if (io.refused != before) return error.EfuseGuard;
        _ = try io.poll32(regs.EFUSE_CTRL, regs.EF_RDY, regs.EF_RDY, 1, 1_000_000);
        const w = io.r32(regs.EFUSE_CTRL_1);
        out[i] = @truncate(w);
        out[i + 1] = @truncate(w >> 8);
        out[i + 2] = @truncate(w >> 16);
        out[i + 3] = @truncate(w >> 24);
    }
    // And off again (`disable_efuse_pwr_cut_ddv`).
    if (aphy_patch) {
        io.set16(regs.SYS_ISO_CTRL, regs.ISO_EB2CORE);
        io.clr16(regs.SYS_ISO_CTRL, regs.PWC_EV2EF_B);
        io.delayUs(1000);
        io.clr16(regs.SYS_ISO_CTRL, regs.PWC_EV2EF_S);
    }
    io.clr8(regs.PMC_DBG_CTRL2, regs.SYSON_DIS_PMCR_WRMSK);
    io.clr32(regs.EFUSE_CTRL_2, regs.EF_BURST);
    // The efuse's state idle again (`cnv_efuse_state_be(true)`).
    io.set32(regs.WL_BT_PWR_CTRL, regs.BT_DISN_EN);
}

/// The efuse's state made active before a read (`cnv_efuse_state_be`):
/// Bluetooth's power-down release cleared and the whole system awake. A
/// late answer is only warned of by Linux; it is the same here.
fn stateActive(io: anytype) Error!void {
    io.clr32(regs.WL_BT_PWR_CTRL, regs.BT_DISN_EN);
    _ = io.poll32(regs.IC_PWR_STATE, regs.WHOLE_SYS_PWR_STE_MASK, regs.field(regs.WHOLE_SYS_PWR_STE_MASK, regs.SYS_ACT), 50, 5000) catch {};
}

/// The chip version the efuse gives (the high nibble at `EFUSE_FV_OFFSET`;
/// 15 is none): `rtw89_efuse_read_ecv_be`.
pub fn chipVersion(word: [4]u8) ?u8 {
    const v = word[regs.EFUSE_FV_OFFSET & 3] >> 4;
    return if (v == 15) null else v;
}

/// The thermal calibration (`rtw89_efuse_read_thermal_k_be`): null when
/// none was written (its valid bit is 1 while unset).
pub fn thermalK(word: [4]u8) ?i16 {
    const v: u16 = @as(u16, word[0]) | @as(u16, word[1]) << 8;
    if (v & (1 << 9) != 0) return null;
    const k: i16 = @intCast(v & 0xFF);
    return if (v & (1 << 8) != 0) -k else k;
}

/// How the firmware's signature key is chosen, by what the efuse says
/// (`struct rtw89_fw_secure`).
pub const Secure = struct {
    secure_boot: bool = false,
    /// From the selection bytes: which group of keys (`sb_sel_mgn`).
    sb_sel_mgn: u32 = 0,
    /// The device type's index, the customer's and the key's.
    mss_dev_type: u8 = 0,
    mss_cust_idx: u8 = 0,
    mss_key_num: u8 = 0,

    pub const DEV_TYPE_DEF: u8 = 0xF;
};

const SB_SEL_MGN = [_]u32{ 0x8000100, 0xC000180 };

/// The index of the key selection `sel` (`get_sb_cryp_sel_idx`): its
/// low byte a form whose bits mirror each other with one nibble clear,
/// its high byte an index and its complement. Null when it is neither.
fn cryptSelIndex(sel: u16) ?u16 {
    const form: u8 = @truncate(sel);
    const idx: u8 = @truncate(sel >> 8);
    var value: u16 = 0;
    var zeros: u8 = 0;
    var i: u3 = 0;
    while (i < 4) : (i += 1) {
        const lo = form & (@as(u8, 1) << i) != 0;
        const hi = form & (@as(u8, 1) << (7 - i)) != 0;
        if (lo != hi) return null;
        if (lo) continue;
        zeros += 1;
        if (zeros > 1) return null;
        value = @as(u16, i) * 16;
    }
    const low = idx & 0x0F;
    const high = idx >> 4;
    if (low ^ high != 0xF) return null;
    return value + low;
}

/// The device type's index of the efuse's type nibble (`get_mss_dev_type_idx`).
fn devTypeIndex(t: u8) ?u8 {
    return switch (t) {
        0xC => 0,
        0xA => 1,
        0x9 => 2,
        0x6 => 3,
        0xF => Secure.DEV_TYPE_DEF,
        else => null,
    };
}

/// The secure-boot choice from the four efuse bytes at `EFUSE_SEC_START`
/// (`rtw89_efuse_read_fw_secure_be`): no secure boot when the selection
/// is unwritten or does not parse.
pub fn secure(map: [4]u8) Secure {
    var s: Secure = .{};
    const sel: u16 = @as(u16, map[2]) | @as(u16, map[3]) << 8;
    if (sel == 0xFFFF) return s;
    const idx = cryptSelIndex(sel) orelse return s;
    if (idx >= SB_SEL_MGN.len) return s;
    s.sb_sel_mgn = SB_SEL_MGN[idx];
    const b1 = map[0];
    const b2 = map[1];
    s.mss_dev_type = devTypeIndex(b1 & 0x0F) orelse return s;
    s.mss_cust_idx = 0x1F - ((b1 >> 4) | ((b2 >> 6) & 1) << 4);
    s.mss_key_num = 0xF - (b2 & 0x0F);
    s.secure_boot = true;
    return s;
}

/// A block of the logical map: where in it (its page and offset) and how
/// large (`struct rtw89_efuse_block_cfg`).
pub const Block = struct { page: u8, offset: u32, size: u32 };
/// The RTL8922A's RF block (`rtw8922a_efuse_blocks[RTW89_EFUSE_BLOCK_RF]`).
pub const BLOCK_RF: Block = .{ .page = 1, .offset = 0, .size = 0x240 };
/// Bytes at the start of the physical map before its entries.
const SEC_CTRL_SIZE = 4;

/// The logical block `blk` from the physical map `phy` into `out`
/// (`blk.size` bytes, 0xFF where nothing was written): its entries are a
/// three-byte header (page, block, which of four words follow) and the
/// words, until an unwritten header (`rtw89_eeprom_parser_be`).
pub fn logical(phy: []const u8, blk: Block, out: []u8) Error!void {
    if (out.len < blk.size) return error.BadMap;
    @memset(out[0..blk.size], 0xFF);
    const min = blk.offset & ~@as(u32, 1);
    const max = (blk.offset + blk.size + 1) & ~@as(u32, 1);
    var p: usize = SEC_CTRL_SIZE;
    while (p + 2 < phy.len) {
        const h1 = phy[p];
        const h2 = phy[p + 1];
        const h3 = phy[p + 2];
        if (h1 == 0xFF or h2 == 0xFF or h3 == 0xFF) break;
        p += 3;
        const hdr: u32 = @as(u32, h1) << 16 | @as(u32, h2) << 8 | h3;
        const page = regs.get(regs.genmask(19, 17), hdr);
        const block = regs.get(regs.genmask(16, 4), hdr);
        const word_en = hdr & 0xF;
        // The largest logical block, 0x10000 bytes, of 8-byte blocks.
        if (block >= 0x10000 >> 3) return error.BadMap;
        var i: u5 = 0;
        while (i < 4) : (i += 1) {
            if (word_en & (@as(u32, 1) << i) != 0) continue;
            if (p + 1 >= phy.len) return error.BadMap;
            const log: u32 = (block << 3) + (@as(u32, i) << 1);
            if (page == blk.page and log >= min and log < max) {
                const v0 = phy[p];
                const v1 = phy[p + 1];
                if (log == min and blk.offset > min) {
                    out[log - blk.offset + 1] = v1;
                } else if (log + 2 == max and blk.offset + blk.size < max) {
                    out[log - blk.offset] = v0;
                } else {
                    out[log - blk.offset] = v0;
                    out[log - blk.offset + 1] = v1;
                }
            }
            p += 2;
        }
    }
}

/// What the driver takes from the RF block (`rtw8922a_read_efuse_rf`):
/// the offsets are those of `struct rtw8922a_efuse`.
pub const Rf = struct {
    country: [2]u8,
    xtal_k: u8,
    rfe_type: u8,
};

pub fn rf(block: []const u8) Rf {
    return .{
        .country = .{ block[0], block[1] },
        .xtal_k = block[0xB9],
        .rfe_type = block[0xCA],
    };
}
