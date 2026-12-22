//! The RTL8922AE's own trims: what the factory measured of each chip and
//! wrote in its efuse's PHY capability area (the thermal sensor's offset,
//! the power amplifiers' and their drivers' bias), read once and put into
//! the RF registers when the radio starts. Linux's `rtw89` does the same
//! (`rtw8922a_read_phycap` and `rtw8922a_power_trim` in `rtw8922a.c`,
//! `rtw89_parse_phycap_map_be` in `efuse_be.c`).
//!
//! The efuse is only read, through `rtw89_efuse.zig`'s `dump` (which
//! `rtw89_io.zig`'s guard holds to reads); what is written is the RF's
//! bias registers, which a reset clears.

const efuse = @import("rtw89_efuse.zig");
const phy = @import("rtw89_phy.zig");
const r = @import("rtw89_regs_phy.zig");

/// Where the PHY capability area is in the physical efuse, and how long
/// (`rtw8922a_chip_info`'s `phycap_addr`, `phycap_size`).
pub const PHYCAP_ADDR: u32 = 0x1700;
pub const PHYCAP_SIZE = 0x38;

// Each path's bytes in the physical efuse (`rtw8922a_phycap_parsing_*`).
const THM_TRIM_ADDR = [2]u32{ 0x1706, 0x1733 };
const PABIAS_TRIM_ADDR = [2]u32{ 0x1707, 0x1734 };
const PAD_BIAS_TRIM_ADDR = [2]u32{ 0x1708, 0x1735 };
/// Not 0xff: the bias trims were written (`check_pa_pad_trim_addr`).
const CHECK_PA_PAD_TRIM_ADDR: u32 = 0x1700;

const THM_TRIM_POSITIVE_MASK: u8 = 1 << 6;
const THM_TRIM_MAGNITUDE_MASK: u8 = 0x3F;

/// What the area says (`struct rtw89_power_trim_info`, the RTL8922A's
/// part of it).
pub const PowerTrim = struct {
    /// The thermal sensor's offset per path, added to what it reads.
    thermal_trim: [2]i8 = .{ 0, 0 },
    pg_thermal_trim: bool = false,
    /// The power amplifiers' bias per path: 2.4 GHz in bits 3:0, 5 GHz
    /// in 7:4; and their drivers' the same way.
    pa_bias_trim: [2]u8 = .{ 0, 0 },
    pad_bias_trim: [2]u8 = .{ 0, 0 },
    /// The bias trims were written: they are applied.
    pg_pa_bias_trim: bool = false,
};

/// The area's bytes read (`rtw8922a_read_phycap`).
pub fn parsePhycap(map: *const [PHYCAP_SIZE]u8) PowerTrim {
    var t: PowerTrim = .{};
    // `rtw8922a_phycap_parsing_thermal_trim`: the first path whose byte
    // is unwritten ends it, with no trim.
    var pg = true;
    for (0..2) |i| {
        const pg_th = map[THM_TRIM_ADDR[i] - PHYCAP_ADDR];
        if (pg_th == 0xff) {
            t.thermal_trim[i] = 0;
            pg = false;
            break;
        }
        var val: i8 = @intCast(pg_th & THM_TRIM_MAGNITUDE_MASK);
        if (pg_th & THM_TRIM_POSITIVE_MASK == 0) val = -val;
        t.thermal_trim[i] = val;
    }
    t.pg_thermal_trim = pg;
    // `rtw8922a_phycap_parsing_pa_bias_trim`.
    if (map[CHECK_PA_PAD_TRIM_ADDR - PHYCAP_ADDR] != 0xff) t.pg_pa_bias_trim = true;
    for (0..2) |i| t.pa_bias_trim[i] = map[PABIAS_TRIM_ADDR[i] - PHYCAP_ADDR];
    // `rtw8922a_phycap_parsing_pad_bias_trim`.
    for (0..2) |i| t.pad_bias_trim[i] = map[PAD_BIAS_TRIM_ADDR[i] - PHYCAP_ADDR];
    return t;
}

/// The area read from the efuse and parsed (`rtw89_parse_phycap_map_be`:
/// the efuse's own reads, not its DAV part). Linux reads it at probe,
/// with the MAC's partial init done, where the chip version and the
/// thermal calibration are read. `aphy_patch` as for `efuse.dump`.
pub fn readPhycap(io: anytype, aphy_patch: bool) efuse.Error!PowerTrim {
    var map: [PHYCAP_SIZE]u8 = undefined;
    try efuse.dump(io, PHYCAP_ADDR, &map, aphy_patch);
    return parsePhycap(&map);
}

fn rfW(io: anytype, st: *phy.State, path: u8, addr: u32, mask: u32, data: u32) void {
    if (!phy.rfWrite(io, path, addr, mask, data)) st.rf_faults += 1;
}

/// The bias trims put into each path's RF (`rtw8922a_power_trim`): the
/// power amplifiers' (`rtw8922a_pa_bias_trim`), then their drivers'
/// (`rtw8922a_pad_bias_trim`), each only when the efuse has them.
pub fn powerTrim(io: anytype, st: *phy.State, t: *const PowerTrim) void {
    if (!t.pg_pa_bias_trim) return;
    for (0..2) |i| {
        const p: u8 = @intCast(i);
        rfW(io, st, p, r.RR_BIASA, r.RR_BIASA_TXG_V1, t.pa_bias_trim[i] & 0xF);
        rfW(io, st, p, r.RR_BIASA, r.RR_BIASA_TXA_V1, t.pa_bias_trim[i] >> 4);
    }
    for (0..2) |i| {
        const p: u8 = @intCast(i);
        rfW(io, st, p, r.RR_BIASA, r.RR_BIASD_TXG_V1, t.pad_bias_trim[i] & 0xF);
        rfW(io, st, p, r.RR_BIASA, r.RR_BIASD_TXA_V1, t.pad_bias_trim[i] >> 4);
    }
}

/// A path's temperature as the thermal statistics take it
/// (`rtw8922a_get_thermal`). Linux reads the sensor (and adds the path's
/// thermal trim) only for its debug log or a thermal protection, which
/// is set only by a quirk for certain laptops; with neither it gives 80
/// and touches no register, as here.
pub fn thermal(t: *const PowerTrim, path: u8) u8 {
    _ = t;
    _ = path;
    return 80;
}
