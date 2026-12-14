//! Host tests of `tools/screen-check`: the patterns of libdrm's
//! `modetest` made again, a picture of the screen held to them, and the
//! console's text read off a picture where a panic drew it over one.

const std = @import("std");
const testing = std.testing;
const expectEqual = testing.expectEqual;
const screen = @import("screen_check");

/// A PPM of `w` by `h` whose pixels `color` gives.
fn ppm(w: u32, h: u32, color: anytype) ![]u8 {
    const header = try std.fmt.allocPrint(testing.allocator, "P6\n# made here\n{d} {d}\n255\n", .{ w, h });
    defer testing.allocator.free(header);
    const bytes = try testing.allocator.alloc(u8, header.len + @as(usize, w) * h * 3);
    @memcpy(bytes[0..header.len], header);
    for (0..h) |y| for (0..w) |x| {
        const p: u32 = color.at(@intCast(x), @intCast(y), w, h);
        const i = header.len + (y * w + x) * 3;
        bytes[i] = @truncate(p >> 16);
        bytes[i + 1] = @truncate(p >> 8);
        bytes[i + 2] = @truncate(p);
    };
    return bytes;
}

const Smpte = struct {
    fn at(_: Smpte, x: u32, y: u32, w: u32, h: u32) u32 {
        return screen.smpte(x, y, w, h);
    }
};

test "a PPM as QEMU's screendump writes one" {
    const bytes = try ppm(3, 2, Smpte{});
    defer testing.allocator.free(bytes);
    const img = try screen.parsePpm(bytes);
    try expectEqual(@as(u32, 3), img.width);
    try expectEqual(@as(u32, 2), img.height);
    try expectEqual(screen.smpte(2, 1, 3, 2), img.at(2, 1));
    try testing.expectError(error.NotPpm, screen.parsePpm("P5\n1 1\n255\n\x00"));
    try testing.expectError(error.BadHeader, screen.parsePpm("P6\n1 1\n65535\n\x00\x00\x00\x00\x00\x00"));
    try testing.expectError(error.BadHeader, screen.parsePpm("P6\n1 x\n255\n\x00\x00\x00"));
    try testing.expectError(error.Truncated, screen.parsePpm("P6\n2 1\n255\n\x00\x00\x00"));
}

test "the SMPTE pattern as libdrm's fill_smpte_rgb32 lays it out" {
    // 1024 by 768: the top bars to row 511, the middle ones to 596, then
    // the bottom's blocks at 0, 182, 365, 548 (of 731 = 1024 * 5 / 7), the
    // narrow ones from 731 of 146 (1024 / 7) pixels a third, black from
    // 877 (1024 * 6 / 7).
    const w = 1024;
    const h = 768;
    try expectEqual(@as(u32, 0xc0c0c0), screen.smpte(0, 0, w, h)); // grey
    try expectEqual(@as(u32, 0xc0c000), screen.smpte(147, 0, w, h)); // yellow: 147 * 7 / 1024 = 1
    try expectEqual(@as(u32, 0xc0c0c0), screen.smpte(146, 0, w, h));
    try expectEqual(@as(u32, 0x0000c0), screen.smpte(1023, 511, w, h)); // blue, the top's last
    try expectEqual(@as(u32, 0xc0c0c0), screen.smpte(1023, 512, w, h)); // grey, the middle's last
    try expectEqual(@as(u32, 0x0000c0), screen.smpte(0, 596, w, h));
    try expectEqual(@as(u32, 0x00214c), screen.smpte(0, 597, w, h)); // in-phase
    try expectEqual(@as(u32, 0x00214c), screen.smpte(182, 700, w, h));
    try expectEqual(@as(u32, 0xffffff), screen.smpte(183, 700, w, h)); // 183 * 4 / 731 = 1
    try expectEqual(@as(u32, 0x131313), screen.smpte(730, 700, w, h));
    try expectEqual(@as(u32, 0x090909), screen.smpte(731, 700, w, h));
    try expectEqual(@as(u32, 0x131313), screen.smpte(731 + 49, 700, w, h)); // 49 * 3 / 146 = 1
    try expectEqual(@as(u32, 0x1d1d1d), screen.smpte(731 + 98, 700, w, h));
    try expectEqual(@as(u32, 0x131313), screen.smpte(877, 767, w, h));
}

test "a picture held to the pattern: the same, one pixel other, a flip half done" {
    const bytes = try ppm(64, 48, Smpte{});
    defer testing.allocator.free(bytes);
    var img = try screen.parsePpm(bytes);
    var c = screen.compare(img, .smpte);
    try expectEqual(@as(u64, 0), c.differ);
    try expectEqual(@as(?screen.Miss, null), c.first);
    // One pixel other.
    const i = bytes.len - img.rgb.len + (10 * 64 + 5) * 3;
    bytes[i] ^= 1;
    img = try screen.parsePpm(bytes);
    c = screen.compare(img, .smpte);
    try expectEqual(@as(u64, 1), c.differ);
    try expectEqual(@as(u32, 5), c.first.?.x);
    try expectEqual(@as(u32, 10), c.first.?.y);
    try expectEqual(screen.smpte(5, 10, 64, 48), c.first.?.want);
    // The plain pattern over the first rows: no SMPTE, but flipping.
    bytes[i] ^= 1;
    @memset(bytes[bytes.len - img.rgb.len ..][0 .. 64 * 3 * 4], 0x77);
    img = try screen.parsePpm(bytes);
    try expectEqual(@as(u64, 64 * 4), screen.compare(img, .smpte).differ);
    c = screen.compare(img, .flipping);
    try expectEqual(@as(u64, 0), c.differ);
    try expectEqual(@as(u64, 64 * 4), c.plain);
}

/// A font of 4-pixel-high glyphs: character c's rows are c, c+1, c+2,
/// c+3 (so each glyph is its own), but ' ' is blank, as glyph 0 is.
fn testFont(buf: *[4 + 256 * 4]u8) screen.Font {
    buf[0] = 0x36;
    buf[1] = 0x04;
    buf[2] = 0;
    buf[3] = 4;
    for (0..256) |c| for (0..4) |r| {
        buf[4 + c * 4 + r] = if (c == ' ' or c == 0) 0 else @truncate(c + r);
    };
    return screen.Font.ofPsf(buf).?;
}

/// The SMPTE pattern with the console's characters `text` (a row of
/// cells from the top left) drawn over it in `font`.
const Over = struct {
    font: screen.Font,
    text: []const u8,
    fn at(o: Over, x: u32, y: u32, w: u32, h: u32) u32 {
        const cx = x / 8;
        const cy = y / o.font.height;
        if (cy != 0 or cx >= o.text.len) return screen.smpte(x, y, w, h);
        const bits = o.font.glyphs[@as(usize, o.text[cx]) * o.font.height + y % o.font.height];
        return if (bits & (@as(u8, 0x80) >> @intCast(x % 8)) != 0) screen.CONSOLE_FG else screen.CONSOLE_BG;
    }
};

test "the console's text read off the pattern it was drawn over" {
    var font_buf: [4 + 256 * 4]u8 = undefined;
    const font = testFont(&font_buf);
    const bytes = try ppm(64, 16, Over{ .font = font, .text = "PANIC: x" });
    defer testing.allocator.free(bytes);
    const img = try screen.parsePpm(bytes);
    var text: [(64 / 8 + 1) * 4]u8 = undefined;
    const o = screen.readCells(img, font, &text);
    try expectEqual(@as(u32, 8), o.cols);
    try expectEqual(@as(u32, 4), o.rows);
    try expectEqual(@as(u64, 8), o.console);
    try expectEqual(@as(u64, 24), o.picture);
    try expectEqual(@as(u64, 0), o.other);
    try testing.expectEqualStrings("PANIC: x\n........\n", text[0..18]);
    // A cell of another colour is neither the picture's nor the console's.
    const i = bytes.len - img.rgb.len + (5 * 64 + 9) * 3; // in the second row of cells, the second cell
    bytes[i] = 0x42;
    const o2 = screen.readCells(try screen.parsePpm(bytes), font, &text);
    try expectEqual(@as(u64, 1), o2.other);
    try expectEqual(@as(u8, '?'), text[9 + 1]);
}

test "a PSF font: version 1, version 2, and what is none" {
    var buf: [4 + 256 * 4]u8 = undefined;
    _ = testFont(&buf);
    try expectEqual(@as(u32, 4), screen.Font.ofPsf(&buf).?.height);
    var v2: [32 + 256 * 16]u8 = @splat(0);
    std.mem.writeInt(u32, v2[0..4], 0x864ab572, .little);
    std.mem.writeInt(u32, v2[8..12], 32, .little); // header size
    std.mem.writeInt(u32, v2[16..20], 256, .little); // glyphs
    std.mem.writeInt(u32, v2[20..24], 16, .little); // bytes a glyph
    std.mem.writeInt(u32, v2[24..28], 16, .little); // height
    std.mem.writeInt(u32, v2[28..32], 8, .little); // width
    try expectEqual(@as(u32, 16), screen.Font.ofPsf(&v2).?.height);
    std.mem.writeInt(u32, v2[28..32], 9, .little);
    try expectEqual(@as(?screen.Font, null), screen.Font.ofPsf(&v2));
    try expectEqual(@as(?screen.Font, null), screen.Font.ofPsf("not a font"));
}
