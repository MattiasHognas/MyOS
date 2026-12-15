//! A display's EDID (VESA E-EDID 1.4) made into the modes a connector
//! lists, as Linux's `drm_edid.c` makes them (`drm_edid_connector_add_modes`)
//! and its probe helper sorts them: the detailed timings (the first the
//! preferred one), those of the base block's extension blocks (CEA-861's
//! detailed timings), the established timings I and II, the standard
//! timings and the established timings III, the last three by VESA's DMT
//! timings where this table has the mode (`dmt_modes`) and by the CVT
//! formula where it has not (Linux has every DMT mode; a mode it would
//! take from DMT that is not here gets CVT's timings here, the same size
//! and refresh rate). CEA-861's short video descriptors (modes by their
//! VIC) are not read. Also the size of the display in millimetres and
//! its name.
//!
//! And the modes of a connector that has no EDID
//! (`drm_add_modes_noedid`: every DMT mode up to a size, then one of the
//! given size made preferred, `drm_set_preferred_mode`).
//!
//! No kernel dependencies: tested on the host (`tests/host/edid_test.zig`).

const std = @import("std");
const uapi = @import("uapi.zig");

const ModeInfo = uapi.ModeInfo;
const F = uapi.MODE_FLAG;

pub const BLOCK = 128;
const HEADER = [8]u8{ 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00 };

/// What an EDID says of its display.
pub const Info = struct {
    /// The size of the picture in millimetres (0: not said).
    mm_width: u32 = 0,
    mm_height: u32 = 0,
    /// The display's name (the monitor name descriptor), and its length.
    name: [13]u8 = @splat(0),
    name_len: usize = 0,
};

/// Whether `edid` is one: a whole base block with its header and a sum
/// of 0 (Linux's `drm_edid_block_valid`, without its repairs).
pub fn valid(edid: []const u8) bool {
    if (edid.len < BLOCK) return false;
    if (!std.mem.eql(u8, edid[0..8], &HEADER)) return false;
    var sum: u8 = 0;
    for (edid[0..BLOCK]) |b| sum +%= b;
    return sum == 0;
}

/// The bytes of `edid` that are its blocks, what Linux reads of a
/// display's: a device may give more (QEMU's virtio-gpu says 1024).
pub fn trimmed(edid: []const u8) []const u8 {
    return edid[0 .. blocks(edid) * BLOCK];
}

/// The blocks of `edid` there are bytes for: the base block's count of
/// extensions, as far as the bytes go.
fn blocks(edid: []const u8) usize {
    return @min(1 + @as(usize, edid[126]), edid.len / BLOCK);
}

/// What `edid` says of its display (`valid` first).
pub fn info(edid: []const u8) Info {
    var out: Info = .{ .mm_width = @as(u32, edid[21]) * 10, .mm_height = @as(u32, edid[22]) * 10 };
    for (0..4) |k| {
        const d = edid[54 + 18 * k ..][0..18];
        if (d[0] != 0 or d[1] != 0 or d[3] != 0xFC) continue;
        var n: usize = 0;
        while (n < 13 and d[5 + n] != 0x0A and d[5 + n] != 0) : (n += 1) out.name[n] = d[5 + n];
        out.name_len = n;
    }
    return out;
}

/// The modes of `edid` (`valid` first), into `out` as far as they fit,
/// in the order a connector lists them (`sortModes`), each once. How
/// many there are.
pub fn modes(edid: []const u8, out: []ModeInfo) usize {
    var list: List = .{ .out = out };
    // The detailed timings, the first the preferred one.
    for (0..4) |k| {
        if (detailed(edid[54 + 18 * k ..][0..18])) |m| {
            var mm = m;
            if (list.n == 0) mm.type |= uapi.MODE_TYPE.PREFERRED;
            list.add(mm);
        }
    }
    // Those of CEA-861 extension blocks.
    for (1..blocks(edid)) |b| {
        const ext = edid[b * BLOCK ..][0..BLOCK];
        if (ext[0] != 0x02) continue;
        const start: usize = ext[2];
        if (start < 4 or start > BLOCK - 18) continue;
        var at = start;
        while (at + 18 <= BLOCK - 1) : (at += 18) {
            if (detailed(ext[at..][0..18])) |m| list.add(m);
        }
    }
    // The established timings I and II, and the manufacturer's one.
    const est: u32 = @as(u32, edid[35]) | @as(u32, edid[36]) << 8 | @as(u32, edid[37] & 0x80) << 9;
    for (est_modes, 0..) |e, i| {
        if (est & (@as(u32, 1) << @intCast(i)) != 0) list.add(e.mode());
    }
    // The standard timings.
    for (0..8) |k| {
        if (standard(edid[38 + 2 * k], edid[39 + 2 * k], edid[18], edid[19])) |m| list.add(m);
    }
    // In the descriptors: more standard timings, and the established timings III.
    for (0..4) |k| {
        const d = edid[54 + 18 * k ..][0..18];
        if (d[0] != 0 or d[1] != 0) continue;
        switch (d[3]) {
            0xFA => for (0..6) |s| {
                if (standard(d[5 + 2 * s], d[6 + 2 * s], edid[18], edid[19])) |m| list.add(m);
            },
            0xF7 => for (0..6) |byte| {
                for (0..8) |bit| {
                    if (d[6 + byte] & (@as(u8, 0x80) >> @intCast(bit)) == 0) continue;
                    const i = byte * 8 + bit;
                    if (i >= est3_modes.len) continue;
                    const e = est3_modes[i];
                    list.add(fromTable(e.w, e.h, e.r, e.rb));
                }
            },
            else => {},
        }
    }
    sortModes(out[0..list.n]);
    return list.n;
}

/// The modes of a connector with no EDID, as Linux's virtio-gpu gives
/// them: every DMT mode no larger than `max_w` by `max_h`, and CVT's
/// mode of the host's size `host_w` by `host_h` at 60 Hz added as the
/// preferred one; with no size from the host, DMT's 1024x768 preferred.
/// Sorted. How many.
pub fn modesWithout(max_w: u32, max_h: u32, host_w: u32, host_h: u32, out: []ModeInfo) usize {
    var list: List = .{ .out = out };
    for (dmt_modes) |d| {
        const m = d.mode();
        if (m.hdisplay <= max_w and m.vdisplay <= max_h and m.flags & F.INTERLACE == 0) list.add(m);
    }
    if (host_w == 0 or host_h == 0) {
        for (list.out[0..list.n]) |*m| {
            if (m.hdisplay == 1024 and m.vdisplay == 768) m.type |= uapi.MODE_TYPE.PREFERRED;
        }
    } else {
        var pref = cvt(host_w, host_h, 60, false);
        pref.type |= uapi.MODE_TYPE.PREFERRED;
        list.add(pref);
    }
    sortModes(out[0..list.n]);
    return list.n;
}

const List = struct {
    out: []ModeInfo,
    n: usize = 0,

    /// At the end, unless it is there already (Linux merges the same mode
    /// found twice), or there is no room.
    fn add(l: *List, m: ModeInfo) void {
        for (l.out[0..l.n]) |*have| {
            if (same(have, &m)) {
                have.type |= m.type & uapi.MODE_TYPE.PREFERRED;
                return;
            }
        }
        if (l.n == l.out.len) return;
        l.out[l.n] = m;
        l.n += 1;
    }
};

fn same(a: *const ModeInfo, b: *const ModeInfo) bool {
    return a.clock == b.clock and a.hdisplay == b.hdisplay and a.hsync_start == b.hsync_start and
        a.hsync_end == b.hsync_end and a.htotal == b.htotal and a.vdisplay == b.vdisplay and
        a.vsync_start == b.vsync_start and a.vsync_end == b.vsync_end and a.vtotal == b.vtotal and
        a.flags == b.flags;
}

/// The order a connector's modes are listed in (`drm_mode_sort`,
/// `drm_mode_compare`): the preferred first, then the larger, then the
/// faster refreshing, then the faster clock.
pub fn sortModes(list: []ModeInfo) void {
    std.sort.insertion(ModeInfo, list, {}, before);
}

fn before(_: void, a: ModeInfo, b: ModeInfo) bool {
    const ap = a.type & uapi.MODE_TYPE.PREFERRED != 0;
    const bp = b.type & uapi.MODE_TYPE.PREFERRED != 0;
    if (ap != bp) return ap;
    const aa = @as(u64, a.hdisplay) * a.vdisplay;
    const ba = @as(u64, b.hdisplay) * b.vdisplay;
    if (aa != ba) return aa > ba;
    if (a.vrefresh != b.vrefresh) return a.vrefresh > b.vrefresh;
    return a.clock > b.clock;
}

/// The refresh rate of `m` in Hz (`drm_mode_vrefresh`).
fn refresh(m: *const ModeInfo) u32 {
    const den = @as(u64, m.htotal) * m.vtotal;
    if (den == 0) return 0;
    var num = @as(u64, m.clock) * 1000;
    var d = den;
    if (m.flags & F.INTERLACE != 0) num *= 2;
    if (m.flags & F.DBLSCAN != 0) d *= 2;
    return @intCast((num + d / 2) / d);
}

/// A mode's name and refresh rate, as Linux names one
/// (`drm_mode_set_name`: the size, and `i` for an interlaced one), its
/// type the driver's.
fn finish(m: *ModeInfo) void {
    m.type |= uapi.MODE_TYPE.DRIVER;
    m.vrefresh = refresh(m);
    m.name = @splat(0);
    _ = std.fmt.bufPrint(&m.name, "{d}x{d}{s}", .{ m.hdisplay, m.vdisplay, if (m.flags & F.INTERLACE != 0) "i" else "" }) catch {};
}

/// The mode of an 18-byte detailed timing descriptor, or null if it is
/// another descriptor or no mode (`drm_mode_detailed`).
pub fn detailed(d: *const [18]u8) ?ModeInfo {
    const clock = @as(u32, std.mem.readInt(u16, d[0..2], .little)) * 10;
    if (clock == 0) return null;
    const hactive = @as(u32, d[2]) | @as(u32, d[4] & 0xF0) << 4;
    const hblank = @as(u32, d[3]) | @as(u32, d[4] & 0x0F) << 8;
    const vactive = @as(u32, d[5]) | @as(u32, d[7] & 0xF0) << 4;
    const vblank = @as(u32, d[6]) | @as(u32, d[7] & 0x0F) << 8;
    const hso = @as(u32, d[8]) | @as(u32, d[11] & 0xC0) << 2;
    const hspw = @as(u32, d[9]) | @as(u32, d[11] & 0x30) << 4;
    const vso = @as(u32, d[10] >> 4) | @as(u32, d[11] & 0x0C) << 2;
    const vspw = @as(u32, d[10] & 0x0F) | @as(u32, d[11] & 0x03) << 4;
    // Linux refuses these (too small to be a mode), and stereo ones.
    if (hactive < 64 or vactive < 64) return null;
    if (d[17] & 0x60 != 0) return null;
    if (hspw == 0 or vspw == 0) return null;
    var m: ModeInfo = .{
        .clock = clock,
        .hdisplay = @intCast(hactive),
        .hsync_start = @intCast(hactive + hso),
        .hsync_end = @intCast(hactive + hso + hspw),
        .htotal = @intCast(hactive + hblank),
        .vdisplay = @intCast(vactive),
        .vsync_start = @intCast(vactive + vso),
        .vsync_end = @intCast(vactive + vso + vspw),
        .vtotal = @intCast(vactive + vblank),
    };
    // Some displays get these wrong: as Linux mends them.
    if (m.hsync_end > m.htotal) m.htotal = m.hsync_end + 1;
    if (m.vsync_end > m.vtotal) m.vtotal = m.vsync_end + 1;
    // Digital separate sync says each polarity; otherwise negative.
    if (d[17] & 0x18 == 0x18) {
        m.flags |= if (d[17] & 0x02 != 0) F.PHSYNC else F.NHSYNC;
        m.flags |= if (d[17] & 0x04 != 0) F.PVSYNC else F.NVSYNC;
    } else m.flags |= F.NHSYNC | F.NVSYNC;
    if (d[17] & 0x80 != 0) {
        // An interlaced mode's vertical timings are of a field.
        m.flags |= F.INTERLACE;
        m.vdisplay *= 2;
        m.vsync_start *= 2;
        m.vsync_end *= 2;
        m.vtotal = m.vtotal * 2 | 1;
    }
    finish(&m);
    return m;
}

/// The mode of a two-byte standard timing (`drm_mode_std`), or null for
/// an unused one. `version`, `revision`: the EDID's (`edid[18]`,
/// `edid[19]`): before 1.3, an aspect ratio of 0 is 1:1, not 16:10.
pub fn standard(b0: u8, b1: u8, version: u8, revision: u8) ?ModeInfo {
    if ((b0 == 0x01 and b1 == 0x01) or (b0 == 0x00 and b1 == 0x00) or (b0 == 0x20 and b1 == 0x20)) return null;
    const w: u32 = (@as(u32, b0) + 31) * 8;
    const r: u32 = @as(u32, b1 & 0x3F) + 60;
    const h: u32 = switch (b1 >> 6) {
        0 => if (version > 1 or revision >= 3) w * 10 / 16 else w,
        1 => w * 3 / 4,
        2 => w * 4 / 5,
        else => w * 9 / 16,
    };
    // Linux's mend of a common mistake: 1360x765 is 1366x768.
    if (w == 1360 and h == 765 and r == 60) return fromTable(1366, 768, 60, false);
    return fromTable(@intCast(w), @intCast(h), @intCast(r), false);
}

/// The DMT mode of this size and rate (reduced blanking or not), or CVT's.
fn fromTable(w: u16, h: u16, r: u16, rb: bool) ModeInfo {
    for (dmt_modes) |d| {
        if (d.w == w and d.h == h and d.r == r and d.rb == rb) return d.mode();
    }
    return cvt(w, h, r, rb);
}

/// The mode the VESA CVT formula makes of a size and refresh rate, not
/// interlaced, without margins (`drm_cvt_mode`).
pub fn cvt(hdisplay: u32, vdisplay: u32, vrefresh: u32, reduced: bool) ModeInfo {
    const HV = 1000;
    const H_GRAN = 8;
    const MIN_V_PORCH = 3;
    const MIN_V_BPORCH = 6;
    const CLOCK_STEP = 250;
    const hd = hdisplay - hdisplay % H_GRAN;
    const vd = vdisplay;
    // The width of the vertical sync by the aspect ratio.
    const vsync: u32 = if (vd % 3 == 0 and vd * 4 / 3 == hd)
        4
    else if (vd % 9 == 0 and vd * 16 / 9 == hd)
        5
    else if (vd % 10 == 0 and vd * 16 / 10 == hd)
        6
    else if ((vd % 4 == 0 and vd * 5 / 4 == hd) or (vd % 9 == 0 and vd * 15 / 9 == hd))
        7
    else
        10;
    var m: ModeInfo = .{ .hdisplay = @intCast(hd), .vdisplay = @intCast(vd) };
    var htotal: u64 = 0;
    var vtotal: u64 = 0;
    var hperiod: u64 = 0;
    if (!reduced) {
        const MIN_VSYNC_BP = 550;
        const HSYNC_PERCENTAGE = 8;
        const tmp1: u64 = HV * 1000000 - MIN_VSYNC_BP * HV * @as(u64, vrefresh);
        const tmp2: u64 = (vd + MIN_V_PORCH) * 2;
        hperiod = tmp1 * 2 / (tmp2 * vrefresh);
        const t = MIN_VSYNC_BP * HV / hperiod + 1;
        const vsync_bp: u64 = if (t < vsync + MIN_V_PORCH) vsync + MIN_V_PORCH else t;
        vtotal = vd + vsync_bp + MIN_V_PORCH;
        // The ideal blanking, C' less M' times the line's period.
        const M_PRIME = 300;
        const C_PRIME = 30;
        var hblank_pct: i64 = C_PRIME * HV - @as(i64, @intCast(M_PRIME * hperiod / 1000));
        if (hblank_pct < 20 * HV) hblank_pct = 20 * HV;
        var hblank: u64 = @intCast(@divTrunc(@as(i64, hd) * hblank_pct, 100 * HV - hblank_pct));
        hblank -= hblank % (2 * H_GRAN);
        htotal = hd + hblank;
        m.hsync_end = @intCast(hd + hblank / 2);
        var hsync_w = htotal * HSYNC_PERCENTAGE / 100;
        hsync_w -= hsync_w % H_GRAN;
        m.hsync_start = @intCast(m.hsync_end - hsync_w);
        m.vsync_start = @intCast(vd + MIN_V_PORCH);
        m.vsync_end = @intCast(vd + MIN_V_PORCH + vsync);
        m.flags = F.NHSYNC | F.PVSYNC;
    } else {
        const RB_MIN_VBLANK = 460;
        const RB_H_SYNC = 32;
        const RB_H_BLANK = 160;
        const RB_VFPORCH = 3;
        const tmp1: u64 = HV * 1000000 - RB_MIN_VBLANK * HV * @as(u64, vrefresh);
        hperiod = tmp1 / (vrefresh * vd);
        var vbilines = RB_MIN_VBLANK * HV / hperiod + 1;
        if (vbilines < RB_VFPORCH + vsync + MIN_V_BPORCH) vbilines = RB_VFPORCH + vsync + MIN_V_BPORCH;
        vtotal = vd + vbilines;
        htotal = hd + RB_H_BLANK;
        m.hsync_end = @intCast(hd + RB_H_BLANK / 2);
        m.hsync_start = @intCast(hd + RB_H_BLANK / 2 - RB_H_SYNC);
        m.vsync_start = @intCast(vd + RB_VFPORCH);
        m.vsync_end = @intCast(vd + RB_VFPORCH + vsync);
        m.flags = F.PHSYNC | F.NVSYNC;
    }
    m.htotal = @intCast(htotal);
    m.vtotal = @intCast(vtotal);
    var clock: u64 = if (!reduced) htotal * HV * 1000 / hperiod else @as(u64, vrefresh) * htotal * vtotal / 1000;
    clock -= clock % CLOCK_STEP;
    m.clock = @intCast(clock);
    finish(&m);
    return m;
}

/// A DMT mode: its size, rate, whether its blanking is reduced, and its
/// timings (clock in kHz; the horizontal and vertical sync's start, end,
/// and the total; the sync polarities: true is positive).
const Dmt = struct {
    w: u16,
    h: u16,
    r: u16,
    rb: bool = false,
    clock: u32,
    hs: u16,
    he: u16,
    ht: u16,
    vs: u16,
    ve: u16,
    vt: u16,
    hp: bool,
    vp: bool,
    interlace: bool = false,

    fn mode(d: Dmt) ModeInfo {
        var m: ModeInfo = .{
            .clock = d.clock,
            .hdisplay = d.w,
            .hsync_start = d.hs,
            .hsync_end = d.he,
            .htotal = d.ht,
            .vdisplay = d.h,
            .vsync_start = d.vs,
            .vsync_end = d.ve,
            .vtotal = d.vt,
            .flags = (if (d.hp) F.PHSYNC else F.NHSYNC) | (if (d.vp) F.PVSYNC else F.NVSYNC) | (if (d.interlace) F.INTERLACE else 0),
        };
        finish(&m);
        return m;
    }
};

/// The DMT modes this table has (of VESA's DMT 1.0 rev 13, which
/// Linux's `drm_dmt_modes` has whole): the established ones and the most
/// common of the rest.
const dmt_modes = [_]Dmt{
    .{ .w = 640, .h = 480, .r = 60, .clock = 25175, .hs = 656, .he = 752, .ht = 800, .vs = 490, .ve = 492, .vt = 525, .hp = false, .vp = false },
    .{ .w = 640, .h = 480, .r = 72, .clock = 31500, .hs = 664, .he = 704, .ht = 832, .vs = 489, .ve = 492, .vt = 520, .hp = false, .vp = false },
    .{ .w = 640, .h = 480, .r = 75, .clock = 31500, .hs = 656, .he = 720, .ht = 840, .vs = 481, .ve = 484, .vt = 500, .hp = false, .vp = false },
    .{ .w = 800, .h = 600, .r = 56, .clock = 36000, .hs = 824, .he = 896, .ht = 1024, .vs = 601, .ve = 603, .vt = 625, .hp = true, .vp = true },
    .{ .w = 800, .h = 600, .r = 60, .clock = 40000, .hs = 840, .he = 968, .ht = 1056, .vs = 601, .ve = 605, .vt = 628, .hp = true, .vp = true },
    .{ .w = 800, .h = 600, .r = 72, .clock = 50000, .hs = 856, .he = 976, .ht = 1040, .vs = 637, .ve = 643, .vt = 666, .hp = true, .vp = true },
    .{ .w = 800, .h = 600, .r = 75, .clock = 49500, .hs = 816, .he = 896, .ht = 1056, .vs = 601, .ve = 604, .vt = 625, .hp = true, .vp = true },
    .{ .w = 848, .h = 480, .r = 60, .clock = 33750, .hs = 864, .he = 976, .ht = 1088, .vs = 486, .ve = 494, .vt = 517, .hp = true, .vp = true },
    .{ .w = 1024, .h = 768, .r = 43, .clock = 44900, .hs = 1032, .he = 1208, .ht = 1264, .vs = 768, .ve = 776, .vt = 817, .hp = true, .vp = true, .interlace = true },
    .{ .w = 1024, .h = 768, .r = 60, .clock = 65000, .hs = 1048, .he = 1184, .ht = 1344, .vs = 771, .ve = 777, .vt = 806, .hp = false, .vp = false },
    .{ .w = 1024, .h = 768, .r = 70, .clock = 75000, .hs = 1048, .he = 1184, .ht = 1328, .vs = 771, .ve = 777, .vt = 806, .hp = false, .vp = false },
    .{ .w = 1024, .h = 768, .r = 75, .clock = 78750, .hs = 1040, .he = 1136, .ht = 1312, .vs = 769, .ve = 772, .vt = 800, .hp = true, .vp = true },
    .{ .w = 1152, .h = 864, .r = 75, .clock = 108000, .hs = 1216, .he = 1344, .ht = 1600, .vs = 865, .ve = 868, .vt = 900, .hp = true, .vp = true },
    .{ .w = 1280, .h = 720, .r = 60, .clock = 74250, .hs = 1390, .he = 1430, .ht = 1650, .vs = 725, .ve = 730, .vt = 750, .hp = true, .vp = true },
    .{ .w = 1280, .h = 768, .r = 60, .clock = 79500, .hs = 1344, .he = 1472, .ht = 1664, .vs = 771, .ve = 778, .vt = 798, .hp = false, .vp = true },
    .{ .w = 1280, .h = 800, .r = 60, .clock = 83500, .hs = 1352, .he = 1480, .ht = 1680, .vs = 803, .ve = 809, .vt = 831, .hp = false, .vp = true },
    .{ .w = 1280, .h = 960, .r = 60, .clock = 108000, .hs = 1376, .he = 1488, .ht = 1800, .vs = 961, .ve = 964, .vt = 1000, .hp = true, .vp = true },
    .{ .w = 1280, .h = 1024, .r = 60, .clock = 108000, .hs = 1328, .he = 1440, .ht = 1688, .vs = 1025, .ve = 1028, .vt = 1066, .hp = true, .vp = true },
    .{ .w = 1280, .h = 1024, .r = 75, .clock = 135000, .hs = 1296, .he = 1440, .ht = 1688, .vs = 1025, .ve = 1028, .vt = 1066, .hp = true, .vp = true },
    .{ .w = 1360, .h = 768, .r = 60, .clock = 85500, .hs = 1424, .he = 1536, .ht = 1792, .vs = 771, .ve = 777, .vt = 795, .hp = true, .vp = true },
    .{ .w = 1366, .h = 768, .r = 60, .clock = 85500, .hs = 1436, .he = 1579, .ht = 1792, .vs = 771, .ve = 774, .vt = 798, .hp = true, .vp = true },
    .{ .w = 1400, .h = 1050, .r = 60, .clock = 121750, .hs = 1488, .he = 1632, .ht = 1864, .vs = 1053, .ve = 1057, .vt = 1089, .hp = false, .vp = true },
    .{ .w = 1440, .h = 900, .r = 60, .clock = 106500, .hs = 1520, .he = 1672, .ht = 1904, .vs = 903, .ve = 909, .vt = 934, .hp = false, .vp = true },
    .{ .w = 1600, .h = 1200, .r = 60, .clock = 162000, .hs = 1664, .he = 1856, .ht = 2160, .vs = 1201, .ve = 1204, .vt = 1250, .hp = true, .vp = true },
    .{ .w = 1680, .h = 1050, .r = 60, .clock = 146250, .hs = 1784, .he = 1960, .ht = 2240, .vs = 1053, .ve = 1059, .vt = 1089, .hp = false, .vp = true },
    .{ .w = 1920, .h = 1080, .r = 60, .clock = 148500, .hs = 2008, .he = 2052, .ht = 2200, .vs = 1084, .ve = 1089, .vt = 1125, .hp = true, .vp = true },
    .{ .w = 1920, .h = 1200, .r = 60, .clock = 193250, .hs = 2056, .he = 2256, .ht = 2592, .vs = 1203, .ve = 1209, .vt = 1245, .hp = false, .vp = true },
};

/// A mode of a table of sizes and rates: the established timings III's.
const Sized = struct { w: u16, h: u16, r: u16, rb: bool = false };

/// The established timings I and II, by their bit (Linux's
/// `edid_est_modes`, whose order is the bits'): all DMT modes.
const Est = struct {
    w: u16,
    h: u16,
    r: u16,
    clock: u32,
    hs: u16,
    he: u16,
    ht: u16,
    vs: u16,
    ve: u16,
    vt: u16,
    hp: bool,
    vp: bool,
    interlace: bool = false,

    fn mode(e: Est) ModeInfo {
        return (Dmt{ .w = e.w, .h = e.h, .r = e.r, .clock = e.clock, .hs = e.hs, .he = e.he, .ht = e.ht, .vs = e.vs, .ve = e.ve, .vt = e.vt, .hp = e.hp, .vp = e.vp, .interlace = e.interlace }).mode();
    }
};

const est_modes = [_]Est{
    .{ .w = 800, .h = 600, .r = 60, .clock = 40000, .hs = 840, .he = 968, .ht = 1056, .vs = 601, .ve = 605, .vt = 628, .hp = true, .vp = true },
    .{ .w = 800, .h = 600, .r = 56, .clock = 36000, .hs = 824, .he = 896, .ht = 1024, .vs = 601, .ve = 603, .vt = 625, .hp = true, .vp = true },
    .{ .w = 640, .h = 480, .r = 75, .clock = 31500, .hs = 656, .he = 720, .ht = 840, .vs = 481, .ve = 484, .vt = 500, .hp = false, .vp = false },
    .{ .w = 640, .h = 480, .r = 72, .clock = 31500, .hs = 664, .he = 704, .ht = 832, .vs = 489, .ve = 492, .vt = 520, .hp = false, .vp = false },
    .{ .w = 640, .h = 480, .r = 67, .clock = 30240, .hs = 704, .he = 768, .ht = 864, .vs = 483, .ve = 486, .vt = 525, .hp = false, .vp = false },
    .{ .w = 640, .h = 480, .r = 60, .clock = 25175, .hs = 656, .he = 752, .ht = 800, .vs = 490, .ve = 492, .vt = 525, .hp = false, .vp = false },
    .{ .w = 720, .h = 400, .r = 88, .clock = 35500, .hs = 738, .he = 846, .ht = 900, .vs = 421, .ve = 423, .vt = 449, .hp = false, .vp = false },
    .{ .w = 720, .h = 400, .r = 70, .clock = 28320, .hs = 738, .he = 846, .ht = 900, .vs = 412, .ve = 414, .vt = 449, .hp = false, .vp = true },
    .{ .w = 1280, .h = 1024, .r = 75, .clock = 135000, .hs = 1296, .he = 1440, .ht = 1688, .vs = 1025, .ve = 1028, .vt = 1066, .hp = true, .vp = true },
    .{ .w = 1024, .h = 768, .r = 75, .clock = 78750, .hs = 1040, .he = 1136, .ht = 1312, .vs = 769, .ve = 772, .vt = 800, .hp = true, .vp = true },
    .{ .w = 1024, .h = 768, .r = 70, .clock = 75000, .hs = 1048, .he = 1184, .ht = 1328, .vs = 771, .ve = 777, .vt = 806, .hp = false, .vp = false },
    .{ .w = 1024, .h = 768, .r = 60, .clock = 65000, .hs = 1048, .he = 1184, .ht = 1344, .vs = 771, .ve = 777, .vt = 806, .hp = false, .vp = false },
    .{ .w = 1024, .h = 768, .r = 43, .clock = 44900, .hs = 1032, .he = 1208, .ht = 1264, .vs = 768, .ve = 776, .vt = 817, .hp = true, .vp = true, .interlace = true },
    .{ .w = 832, .h = 624, .r = 75, .clock = 57284, .hs = 864, .he = 928, .ht = 1152, .vs = 625, .ve = 628, .vt = 667, .hp = false, .vp = false },
    .{ .w = 800, .h = 600, .r = 75, .clock = 49500, .hs = 816, .he = 896, .ht = 1056, .vs = 601, .ve = 604, .vt = 625, .hp = true, .vp = true },
    .{ .w = 800, .h = 600, .r = 72, .clock = 50000, .hs = 856, .he = 976, .ht = 1040, .vs = 637, .ve = 643, .vt = 666, .hp = true, .vp = true },
    .{ .w = 1152, .h = 864, .r = 75, .clock = 108000, .hs = 1216, .he = 1344, .ht = 1600, .vs = 865, .ve = 868, .vt = 900, .hp = true, .vp = true },
};

/// The established timings III (a display descriptor of tag 0xF7), by
/// bit from the first byte's highest (Linux's `est3_modes`).
const est3_modes = [_]Sized{
    .{ .w = 640, .h = 350, .r = 85 },               .{ .w = 640, .h = 400, .r = 85 },
    .{ .w = 720, .h = 400, .r = 85 },               .{ .w = 640, .h = 480, .r = 85 },
    .{ .w = 848, .h = 480, .r = 60 },               .{ .w = 800, .h = 600, .r = 85 },
    .{ .w = 1024, .h = 768, .r = 85 },              .{ .w = 1152, .h = 864, .r = 75 },
    .{ .w = 1280, .h = 768, .r = 60, .rb = true },  .{ .w = 1280, .h = 768, .r = 60 },
    .{ .w = 1280, .h = 768, .r = 75 },              .{ .w = 1280, .h = 768, .r = 85 },
    .{ .w = 1280, .h = 960, .r = 60 },              .{ .w = 1280, .h = 960, .r = 85 },
    .{ .w = 1280, .h = 1024, .r = 60 },             .{ .w = 1280, .h = 1024, .r = 85 },
    .{ .w = 1360, .h = 768, .r = 60 },              .{ .w = 1440, .h = 900, .r = 60, .rb = true },
    .{ .w = 1440, .h = 900, .r = 60 },              .{ .w = 1440, .h = 900, .r = 75 },
    .{ .w = 1440, .h = 900, .r = 85 },              .{ .w = 1400, .h = 1050, .r = 60, .rb = true },
    .{ .w = 1400, .h = 1050, .r = 60 },             .{ .w = 1400, .h = 1050, .r = 75 },
    .{ .w = 1400, .h = 1050, .r = 85 },             .{ .w = 1680, .h = 1050, .r = 60, .rb = true },
    .{ .w = 1680, .h = 1050, .r = 60 },             .{ .w = 1680, .h = 1050, .r = 75 },
    .{ .w = 1680, .h = 1050, .r = 85 },             .{ .w = 1600, .h = 1200, .r = 60 },
    .{ .w = 1600, .h = 1200, .r = 65 },             .{ .w = 1600, .h = 1200, .r = 70 },
    .{ .w = 1600, .h = 1200, .r = 75 },             .{ .w = 1600, .h = 1200, .r = 85 },
    .{ .w = 1792, .h = 1344, .r = 60 },             .{ .w = 1792, .h = 1344, .r = 75 },
    .{ .w = 1856, .h = 1392, .r = 60 },             .{ .w = 1856, .h = 1392, .r = 75 },
    .{ .w = 1920, .h = 1200, .r = 60, .rb = true }, .{ .w = 1920, .h = 1200, .r = 60 },
    .{ .w = 1920, .h = 1200, .r = 75 },             .{ .w = 1920, .h = 1200, .r = 85 },
    .{ .w = 1920, .h = 1440, .r = 60 },             .{ .w = 1920, .h = 1440, .r = 75 },
};
