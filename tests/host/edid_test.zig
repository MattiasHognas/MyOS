//! The modes of an EDID (`src/kernel/drm/edid.zig`): what a connector of
//! virtio-gpu lists, as Linux's `drm_edid.c` makes them.

const std = @import("std");
const kms = @import("drm_kms");
const edid = kms.edid;
const uapi = kms.uapi;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn name(m: *const uapi.ModeInfo) []const u8 {
    return std.mem.sliceTo(&m.name, 0);
}

/// A detailed timing descriptor of `m`'s timings.
fn detailedOf(m: uapi.ModeInfo, mm_w: u32, mm_h: u32) [18]u8 {
    var d: [18]u8 = @splat(0);
    std.mem.writeInt(u16, d[0..2], @intCast(m.clock / 10), .little);
    const hblank: u32 = m.htotal - m.hdisplay;
    const vblank: u32 = m.vtotal - m.vdisplay;
    const hso: u32 = m.hsync_start - m.hdisplay;
    const hspw: u32 = m.hsync_end - m.hsync_start;
    const vso: u32 = m.vsync_start - m.vdisplay;
    const vspw: u32 = m.vsync_end - m.vsync_start;
    d[2] = @truncate(m.hdisplay);
    d[3] = @truncate(hblank);
    d[4] = @truncate((m.hdisplay >> 8) << 4 | (hblank >> 8));
    d[5] = @truncate(m.vdisplay);
    d[6] = @truncate(vblank);
    d[7] = @truncate((m.vdisplay >> 8) << 4 | (vblank >> 8));
    d[8] = @truncate(hso);
    d[9] = @truncate(hspw);
    d[10] = @truncate((vso & 0xF) << 4 | (vspw & 0xF));
    d[11] = @truncate((hso >> 8) << 6 | (hspw >> 8) << 4 | (vso >> 4) << 2 | (vspw >> 4));
    d[12] = @truncate(mm_w);
    d[13] = @truncate(mm_h);
    d[14] = @truncate((mm_w >> 8) << 4 | (mm_h >> 8));
    // Digital separate sync, the polarities of `m`.
    d[17] = 0x18 | (if (m.flags & uapi.MODE_FLAG.PVSYNC != 0) @as(u8, 4) else 0) | (if (m.flags & uapi.MODE_FLAG.PHSYNC != 0) @as(u8, 2) else 0);
    return d;
}

/// A whole EDID 1.4 base block: a display of 1280x800 preferred (its
/// CVT timings), 64 by 40 cm, named "TEST", with 640x480@60 and
/// 800x600@60 established, 1024x768@60 standard (4:3), and 1920x1080@60
/// and 1280x1024@60 in an established timings III descriptor.
fn makeEdid() [128]u8 {
    var e: [128]u8 = @splat(0);
    @memcpy(e[0..8], &[_]u8{ 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00 });
    e[18] = 1;
    e[19] = 4;
    e[21] = 64;
    e[22] = 40;
    e[35] = 0x20 | 0x01; // 640x480@60 (bit 5), 800x600@60 (bit 0)
    // Standard timings: 1024x768@60 (4:3), the rest unused.
    e[38] = 1024 / 8 - 31;
    e[39] = 0x40 | 0;
    var k: usize = 40;
    while (k < 54) : (k += 2) {
        e[k] = 1;
        e[k + 1] = 1;
    }
    const pref = edid.cvt(1280, 800, 60, false);
    @memcpy(e[54..72], &detailedOf(pref, 640, 400));
    // The display's name.
    @memcpy(e[72..77], &[_]u8{ 0, 0, 0, 0xFC, 0 });
    @memcpy(e[77..90], "TEST\n        ");
    // Established timings III: 1280x1024@60 (byte 7 bit 1), 1360x768@60
    // (byte 8 bit 7).
    @memcpy(e[90..96], &[_]u8{ 0, 0, 0, 0xF7, 0, 10 });
    e[96 + 1] = 0x02;
    e[96 + 2] = 0x80;
    // An unused descriptor.
    @memcpy(e[108..113], &[_]u8{ 0, 0, 0, 0x10, 0 });
    var sum: u8 = 0;
    for (e[0..127]) |b| sum +%= b;
    e[127] = 0 -% sum;
    return e;
}

test "EDID: a valid block, and what is not one" {
    var e = makeEdid();
    try expect(edid.valid(&e));
    try expect(!edid.valid(e[0..100]));
    e[127] +%= 1;
    try expect(!edid.valid(&e));
}

test "EDID: the display's size and name" {
    const e = makeEdid();
    const i = edid.info(&e);
    try expectEqual(@as(u32, 640), i.mm_width);
    try expectEqual(@as(u32, 400), i.mm_height);
    try expectEqualStrings("TEST", i.name[0..i.name_len]);
}

test "EDID: the modes, the preferred first, then by size and refresh" {
    const e = makeEdid();
    var out: [32]uapi.ModeInfo = undefined;
    const n = edid.modes(&e, &out);
    const want = [_][]const u8{ "1280x800", "1360x768", "1280x1024", "1024x768", "800x600", "640x480" };
    // 1280x1024 is larger than 1360x768 by area: listed before it.
    const order = [_][]const u8{ "1280x800", "1280x1024", "1360x768", "1024x768", "800x600", "640x480" };
    try expectEqual(want.len, n);
    for (order, out[0..n]) |w, *m| try expectEqualStrings(w, name(m));
    try expect(out[0].type & uapi.MODE_TYPE.PREFERRED != 0);
    for (out[1..n]) |*m| try expect(m.type & uapi.MODE_TYPE.PREFERRED == 0);
    for (out[0..n]) |*m| {
        try expect(m.type & uapi.MODE_TYPE.DRIVER != 0);
        try expectEqual(@as(u32, 60), m.vrefresh);
    }
    // DMT's 1024x768@60, from the standard timing.
    const xga = out[3];
    try expectEqual(@as(u32, 65000), xga.clock);
    try expectEqual(@as(u16, 1344), xga.htotal);
    try expectEqual(@as(u16, 806), xga.vtotal);
    try expectEqual(uapi.MODE_FLAG.NHSYNC | uapi.MODE_FLAG.NVSYNC, xga.flags);
}

test "EDID: a detailed timing read back as written" {
    const m = edid.cvt(1920, 1080, 60, false);
    const d = detailedOf(m, 0, 0);
    const back = edid.detailed(&d).?;
    try expectEqual(m.clock, back.clock);
    try expectEqual(m.hdisplay, back.hdisplay);
    try expectEqual(m.hsync_start, back.hsync_start);
    try expectEqual(m.hsync_end, back.hsync_end);
    try expectEqual(m.htotal, back.htotal);
    try expectEqual(m.vdisplay, back.vdisplay);
    try expectEqual(m.vsync_start, back.vsync_start);
    try expectEqual(m.vsync_end, back.vsync_end);
    try expectEqual(m.vtotal, back.vtotal);
    try expectEqual(m.flags, back.flags);
    // Not a mode: a descriptor of another kind.
    var other: [18]u8 = @splat(0);
    other[3] = 0xFC;
    try expectEqual(null, edid.detailed(&other));
}

test "CVT: the timings Linux's drm_cvt_mode gives" {
    // 1024x768@60 (CVT 0.79M3, as `cvt` gives it): 63.50 MHz, 1328 by 798.
    const m = edid.cvt(1024, 768, 60, false);
    try expectEqual(@as(u32, 63500), m.clock);
    try expectEqual(@as(u16, 1072), m.hsync_start);
    try expectEqual(@as(u16, 1176), m.hsync_end);
    try expectEqual(@as(u16, 1328), m.htotal);
    try expectEqual(@as(u16, 771), m.vsync_start);
    try expectEqual(@as(u16, 775), m.vsync_end);
    try expectEqual(@as(u16, 798), m.vtotal);
    try expectEqual(uapi.MODE_FLAG.NHSYNC | uapi.MODE_FLAG.PVSYNC, m.flags);
    // 1920x1080@60: 173.00 MHz, 2576 by 1120.
    const fhd = edid.cvt(1920, 1080, 60, false);
    try expectEqual(@as(u32, 173000), fhd.clock);
    try expectEqual(@as(u16, 2576), fhd.htotal);
    try expectEqual(@as(u16, 1120), fhd.vtotal);
    // Reduced blanking, 1920x1200@60 (CVT-RB): 154.00 MHz, 2080 by 1235.
    const rb = edid.cvt(1920, 1200, 60, true);
    try expectEqual(@as(u32, 154000), rb.clock);
    try expectEqual(@as(u16, 2080), rb.htotal);
    try expectEqual(@as(u16, 1235), rb.vtotal);
}

test "standard timings: unused ones, the aspect ratios, and 1366x768" {
    try expectEqual(null, edid.standard(0x01, 0x01, 1, 4));
    const wide = edid.standard(1280 / 8 - 31, 0x00, 1, 4).?; // 16:10
    try expectEqualStrings("1280x800", name(&wide));
    const old = edid.standard(1280 / 8 - 31, 0x00, 1, 2).?; // 1:1 before 1.3
    try expectEqualStrings("1280x1280", name(&old));
    const hd = edid.standard(1920 / 8 - 31, 0xC0, 1, 4).?; // 16:9
    try expectEqualStrings("1920x1080", name(&hd));
    try expectEqual(@as(u32, 148500), hd.clock); // DMT's
    const mended = edid.standard(1360 / 8 - 31, 0xC0, 1, 4).?;
    try expectEqualStrings("1366x768", name(&mended));
}

test "no EDID: every DMT mode up to the most, CVT's of the host's size preferred" {
    var out: [64]uapi.ModeInfo = undefined;
    const n = edid.modesWithout(1280, 1024, 1100, 700, &out);
    // CVT's width is a multiple of 8, as Linux's drm_cvt_mode makes it.
    try expectEqualStrings("1096x700", name(&out[0]));
    try expect(out[0].type & uapi.MODE_TYPE.PREFERRED != 0);
    for (out[1..n]) |*m| {
        try expect(m.hdisplay <= 1280 and m.vdisplay <= 1024);
        try expect(m.flags & uapi.MODE_FLAG.INTERLACE == 0);
        try expect(m.type & uapi.MODE_TYPE.PREFERRED == 0);
    }
    // A size DMT has too: CVT's mode beside DMT's, CVT's preferred.
    var k = edid.modesWithout(8192, 8192, 1024, 768, &out);
    try expectEqualStrings("1024x768", name(&out[0]));
    try expectEqual(@as(u32, 63500), out[0].clock);
    var xga: usize = 0;
    for (out[0..k]) |*m| xga += @intFromBool(m.hdisplay == 1024 and m.vdisplay == 768 and m.vrefresh == 60);
    try expectEqual(@as(usize, 2), xga);
    // No size from the host: DMT's 1024x768 preferred, at every
    // refresh it has (drm_set_preferred_mode marks each), the fastest first.
    k = edid.modesWithout(8192, 8192, 0, 0, &out);
    var preferred: usize = 0;
    for (out[0..k]) |*m| {
        if (m.type & uapi.MODE_TYPE.PREFERRED == 0) continue;
        preferred += 1;
        try expectEqualStrings("1024x768", name(m));
    }
    try expect(preferred >= 2);
    try expectEqualStrings("1024x768", name(&out[0]));
    try expect(out[0].vrefresh > 60);
}

test "the modes are cut to the room given" {
    const e = makeEdid();
    var out: [2]uapi.ModeInfo = undefined;
    try expectEqual(@as(usize, 2), edid.modes(&e, &out));
}

test "EDID: its blocks alone, of a device that gives more bytes" {
    var bytes: [1024]u8 = @splat(0);
    const e = makeEdid();
    @memcpy(bytes[0..128], &e);
    try expectEqual(@as(usize, 128), edid.trimmed(&bytes).len);
    bytes[126] = 1; // one extension (the sum no matter here)
    try expectEqual(@as(usize, 256), edid.trimmed(&bytes).len);
    try expectEqual(@as(usize, 128), edid.trimmed(bytes[0..200]).len);
}

// Real EDIDs, and ones that are broken.

const samples = @import("edid_samples.zig");

test "EDID: Linux's DVI test EDID: one 1080p mode, its name and size" {
    const e = &samples.dvi_1080p;
    try expect(edid.valid(e));
    try expectEqual(@as(usize, 128), edid.trimmed(e).len);
    const i = edid.info(e);
    try expectEqualStrings("Test EDID", i.name[0..i.name_len]);
    try expectEqual(@as(u32, 1600), i.mm_width);
    try expectEqual(@as(u32, 900), i.mm_height);
    var out: [16]uapi.ModeInfo = undefined;
    try expectEqual(@as(usize, 1), edid.modes(e, &out));
    const m = out[0];
    try expectEqualStrings("1920x1080", name(&m));
    try expectEqual(@as(u32, 148_500), m.clock);
    try expectEqual(@as(u16, 2008), m.hsync_start);
    try expectEqual(@as(u16, 2052), m.hsync_end);
    try expectEqual(@as(u16, 2200), m.htotal);
    try expectEqual(@as(u16, 1084), m.vsync_start);
    try expectEqual(@as(u16, 1089), m.vsync_end);
    try expectEqual(@as(u16, 1125), m.vtotal);
    try expectEqual(@as(u32, 60), m.vrefresh);
    try expectEqual(uapi.MODE_FLAG.PHSYNC | uapi.MODE_FLAG.PVSYNC, m.flags);
    try expect(m.type & uapi.MODE_TYPE.PREFERRED != 0);
}

test "EDID: Linux's HDMI test EDIDs: the extension block counted, the 4K mode preferred" {
    var out: [16]uapi.ModeInfo = undefined;
    const h = &samples.hdmi_1080p_200mhz;
    try expect(edid.valid(h));
    try expectEqual(@as(usize, 256), edid.trimmed(h).len);
    // Its detailed timing, and the established 640x480.
    try expectEqual(@as(usize, 2), edid.modes(edid.trimmed(h), &out));
    try expectEqualStrings("1920x1080", name(&out[0]));
    try expectEqualStrings("640x480", name(&out[1]));
    const k = &samples.hdmi_4k_340mhz;
    try expect(edid.valid(k));
    const n = edid.modes(edid.trimmed(k), &out);
    try expectEqual(@as(usize, 2), n);
    try expectEqualStrings("3840x2160", name(&out[0]));
    try expectEqual(@as(u32, 297_000), out[0].clock);
    try expectEqual(@as(u32, 30), out[0].vrefresh);
    try expect(out[0].type & uapi.MODE_TYPE.PREFERRED != 0);
    try expectEqualStrings("640x480", name(&out[1]));
    try expectEqual(@as(u32, 960), edid.info(k).mm_width);
}

test "EDID: broken ones: a wrong sum, cut short, a wrong header, more extensions than bytes" {
    var e = samples.dvi_1080p;
    e[127] +%= 1;
    try expect(!edid.valid(&e));
    try expect(!edid.valid(samples.dvi_1080p[0..127]));
    try expect(!edid.valid(&.{}));
    e = samples.dvi_1080p;
    e[0] = 0x01;
    e[127] -%= 1; // the sum right again, the header not
    try expect(!edid.valid(&e));
    // An extension count of 255 with one block of bytes: the block alone.
    e = samples.dvi_1080p;
    e[126] = 255;
    e[127] -%= 255;
    try expect(edid.valid(&e));
    try expectEqual(@as(usize, 128), edid.trimmed(&e).len);
    var out: [16]uapi.ModeInfo = undefined;
    try expectEqual(@as(usize, 1), edid.modes(edid.trimmed(&e), &out));
    // The second block cut: only what is whole.
    try expectEqual(@as(usize, 128), edid.trimmed(samples.hdmi_4k_340mhz[0..200]).len);
}

test "EDID: a detailed timing of no mode: a clock of 0, too small, stereo, no sync width" {
    var d: [18]u8 = samples.dvi_1080p[54..72].*;
    try expect(edid.detailed(&d) != null);
    var z = d;
    z[0] = 0;
    z[1] = 0;
    try expect(edid.detailed(&z) == null);
    var s = d;
    s[2] = 32; // 32 wide
    s[4] &= 0x0f;
    try expect(edid.detailed(&s) == null);
    var st = d;
    st[17] |= 0x20;
    try expect(edid.detailed(&st) == null);
    var w = d;
    w[9] = 0;
    w[11] &= 0xcf;
    try expect(edid.detailed(&w) == null);
    // The base block with only such descriptors and nothing else: no modes.
    var e = samples.dvi_1080p;
    e[54] = 0;
    e[55] = 0;
    var sum: u8 = 0;
    for (e[0..127]) |b| sum +%= b;
    e[127] = 0 -% sum;
    try expect(edid.valid(&e));
    var out: [16]uapi.ModeInfo = undefined;
    try expectEqual(@as(usize, 0), edid.modes(&e, &out));
}

test "EDID: 20,000 random EDIDs with a right header and sum: read without fault, every mode in order" {
    var rng = std.Random.DefaultPrng.init(0xed1d);
    const rand = rng.random();
    var bytes: [1024]u8 = undefined;
    var out: [64]uapi.ModeInfo = undefined;
    for (0..20_000) |_| {
        rand.bytes(&bytes);
        @memcpy(bytes[0..8], samples.dvi_1080p[0..8]);
        // Extension blocks that say CTA-861 now and then.
        for (1..8) |b| if (rand.boolean()) {
            bytes[b * 128] = 0x02;
        };
        var sum: u8 = 0;
        for (bytes[0..127]) |b| sum +%= b;
        bytes[127] = 0 -% sum;
        const len = rand.uintLessThan(usize, bytes.len + 1);
        const e = bytes[0..len];
        if (!edid.valid(e)) continue;
        _ = edid.info(e);
        const n = edid.modes(edid.trimmed(e), &out);
        for (out[0..n]) |m| {
            try expect(m.hdisplay <= m.hsync_start and m.hsync_start <= m.hsync_end and m.hsync_end <= m.htotal);
            try expect(m.vdisplay <= m.vsync_start and m.vsync_start <= m.vsync_end and m.vsync_end <= m.vtotal);
            try expect(m.clock != 0);
        }
    }
}
