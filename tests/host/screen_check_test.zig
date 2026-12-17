//! Host tests of `tools/screen-check`: the patterns of libdrm's
//! `modetest` made again, a picture of the screen held to them, and the
//! console's text read off a picture where a panic drew it over one;
//! sway's screen as `desktop.zig` finds it, and a client's frame in it.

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

const desktop = @import("screen_desktop");

/// sway's screen as `desktop.examine` knows it, made small: the bar, two
/// windows side by side, the right one focused, with lines of text in
/// it: `glyphs` at (170, 40) and (220, 40), and at (170, 50) the same
/// unless `differ`.
const Sway = struct {
    differ: bool = false,

    fn glyphs(x: u32, y: u32) ?u32 {
        if (x >= 36 or y >= 6) return null;
        return if ((x * 7 + y * 3) % 5 < 2) 0xffffff else if ((x + y) % 3 == 0) 0x9a9a9a else null;
    }

    fn at(s: Sway, x: u32, y: u32, w: u32, h: u32) u32 {
        if (y < 20) return if (x >= 2 and x < 20 and y > 2 and y < 18) desktop.color.focused else desktop.color.bar;
        if (y >= h - 2) return if (x >= w / 2) desktop.color.focused else desktop.color.unfocused;
        if (x == w / 2) return 0x4c7899;
        if (y < 34) return if (x > w / 2) desktop.color.focused else desktop.color.unfocused;
        if (x < w / 2) return desktop.color.terminal;
        if (x <= w / 2 + 1 or x >= w - 2) return desktop.color.focused;
        if (y >= 40 and y < 46) {
            if (x >= 170 and x < 206) if (glyphs(x - 170, y - 40)) |c| return c;
            if (x >= 220 and x < 256) if (glyphs(x - 220, y - 40)) |c| return c;
        }
        if (y >= 50 and y < 56 and x >= 170 and x < 206) {
            if (s.differ and x == 175 and y == 52) return 0x123456;
            if (glyphs(x - 170, y - 50)) |c| return c;
        }
        return desktop.color.terminal;
    }
};

test "sway's screen: the bar, two windows, a line's text echoed in the focused one" {
    const bytes = try ppm(320, 200, Sway{});
    defer testing.allocator.free(bytes);
    const f = desktop.examine(try screen.parsePpm(bytes));
    try expectEqual(@as(u32, 20), f.bar_height);
    try testing.expect(f.workspace_button);
    try expectEqual(@as(u32, 20), f.title_row);
    try expectEqual(@as(u32, 161), f.x0);
    try expectEqual(@as(u32, 320), f.x1);
    try expectEqual(@as(u32, 2), f.windows);
    try expectEqual(@as(u32, 2), f.lines);
    const e = f.echo orelse return error.NoEcho;
    try expectEqual(@as(u32, 0), e.earlier);
    try expectEqual(@as(u32, 1), e.later);
    try expectEqual(@as(i32, 50), e.shift);
    // One pixel otherwise, and it is no copy.
    const other = try ppm(320, 200, Sway{ .differ = true });
    defer testing.allocator.free(other);
    const g = desktop.examine(try screen.parsePpm(other));
    try expectEqual(@as(u32, 2), g.lines);
    try expectEqual(@as(?desktop.Echo, null), g.echo);
    // A screen of one colour is none of it.
    const blank = try ppm(320, 200, struct {
        fn at(_: @This(), _: u32, _: u32, _: u32, _: u32) u32 {
            return 0;
        }
    }{});
    defer testing.allocator.free(blank);
    const b = desktop.examine(try screen.parsePpm(blank));
    try expectEqual(@as(u32, 0), b.bar_height);
    try expectEqual(@as(u32, 0), b.windows);
}

const Drm = struct {
    k: u32,
    fn at(d: Drm, x: u32, y: u32, _: u32, _: u32) u32 {
        return screen.drmPicture(x, y, d.k);
    }
};

test "a picture of the DRM test programs', and one with a pixel wrong" {
    const bytes = try ppm(40, 30, Drm{ .k = 3 });
    defer testing.allocator.free(bytes);
    const img = try screen.parsePpm(bytes);
    try expectEqual(@as(u64, 0), screen.compareDrm(img, 3).differ);
    // Another picture's: most of its pixels differ.
    try testing.expect(screen.compareDrm(img, 4).differ > 40 * 30 / 2);
    const header_len = bytes.len - 40 * 30 * 3;
    bytes[header_len + (7 * 40 + 5) * 3] ^= 0xFF;
    const c = screen.compareDrm(try screen.parsePpm(bytes), 3);
    try expectEqual(@as(u64, 1), c.differ);
    try expectEqual(@as(u32, 5), c.first.?.x);
    try expectEqual(@as(u32, 7), c.first.?.y);
    // As /test/drm_virtio draws it.
    try expectEqual(@as(u32, 0x55 << 16 | 0x3C << 8 | 31), screen.drmPicture(0, 0, 1));
}

/// sway's screen with a client's frame in the focused window: `Sway`'s
/// bar and windows, the inside of the right one a gradient moved by
/// `shift` pixels, as a cube turns between two pictures.
const Rendered = struct {
    shift: u32 = 0,

    fn at(r: Rendered, x: u32, y: u32, w: u32, h: u32) u32 {
        const s: Sway = .{};
        const c = s.at(x, y, w, h);
        if (c != desktop.color.terminal or x < w / 2 or y < 34) return c;
        return ((x + r.shift) * 3 & 0xff) << 16 | (y * 5 & 0xff) << 8 | ((x + y) & 0xff);
    }
};

test "a client's frame in the focused window: its inside, its colours, a later frame other" {
    const text = try ppm(320, 200, Sway{});
    defer testing.allocator.free(text);
    const t = try screen.parsePpm(text);
    const a = desktop.inside(t, desktop.examine(t)) orelse return error.NoWindow;
    try expectEqual(desktop.Area{ .x0 = 163, .x1 = 318, .y0 = 34, .y1 = 198 }, a);
    // A terminal's lines: its background and its text's few shades.
    try expectEqual(@as(u32, 3), desktop.colours(t, a));
    const frame = try ppm(320, 200, Rendered{});
    defer testing.allocator.free(frame);
    const f = try screen.parsePpm(frame);
    try expectEqual(a, desktop.inside(f, desktop.examine(f)).?);
    try testing.expect(desktop.colours(f, a) >= desktop.FRAME_COLOURS);
    try expectEqual(@as(u32, desktop.MAX_COLOURS), desktop.colours(f, a));
    // The same frame again moves nothing; the next moves most of it.
    try expectEqual(@as(u32, 0), desktop.changed(f, f, a));
    const next = try ppm(320, 200, Rendered{ .shift = 1 });
    defer testing.allocator.free(next);
    const n = try screen.parsePpm(next);
    try testing.expect(desktop.changed(f, n, a) * desktop.FRAME_MOVED >= (a.x1 - a.x0) * (a.y1 - a.y0));
    // A screen with no focused window has no inside.
    const blank = try ppm(320, 200, struct {
        fn at(_: @This(), _: u32, _: u32, _: u32, _: u32) u32 {
            return 0;
        }
    }{});
    defer testing.allocator.free(blank);
    const b = try screen.parsePpm(blank);
    try expectEqual(@as(?desktop.Area, null), desktop.inside(b, desktop.examine(b)));
}

/// niri's screen as `desktop.examineNiri` knows it, made small: a
/// background, two terminal windows in columns, the right one ringed (4
/// pixels; a pixel of it missing with `broken_ring`), with
/// `Sway.glyphs` at (180, 40) and (230, 40), and at (180, 50); with
/// `third`, a strip of the terminal's colour between them too narrow
/// for a window. The left one is cut by the screen's left edge, as a
/// column the view scrolled past, unless `not_scrolled`.
const NiriScreen = struct {
    broken_ring: bool = false,
    third: bool = false,
    not_scrolled: bool = false,

    fn at(s: NiriScreen, x: u32, y: u32, _: u32, _: u32) u32 {
        const bg = 0x404040;
        if (y < 8 or y >= 192) return bg;
        // The left window, partly off the screen's left edge as a
        // column scrolled out of view (or all of it on the screen).
        if (x < 148) return if (!s.not_scrolled or x >= 4) desktop.color.terminal else bg;
        if (s.third and x >= 150 and x < 158) return desktop.color.terminal;
        if (x < 160 or x >= 316) return bg;
        // The focused window's ring.
        if (x < 164 or x >= 312 or y < 12 or y >= 188) {
            if (s.broken_ring and x == 315 and y == 191) return bg;
            return desktop.niri_color.ring;
        }
        if (y >= 40 and y < 46) {
            if (x >= 180 and x < 216) if (Sway.glyphs(x - 180, y - 40)) |c| return c;
            if (x >= 230 and x < 266) if (Sway.glyphs(x - 230, y - 40)) |c| return c;
        }
        if (y >= 50 and y < 56 and x >= 180 and x < 216) if (Sway.glyphs(x - 180, y - 50)) |c| return c;
        return desktop.color.terminal;
    }
};

test "niri's screen: two windows in columns, the right one ringed and scrolled into view, a line's text echoed in it" {
    const bytes = try ppm(320, 200, NiriScreen{});
    defer testing.allocator.free(bytes);
    const f = desktop.examineNiri(try screen.parsePpm(bytes));
    try expectEqual(@as(u32, 160), f.x0);
    try expectEqual(@as(u32, 316), f.x1);
    try expectEqual(@as(u32, 8), f.y0);
    try expectEqual(@as(u32, 192), f.y1);
    try testing.expect(f.whole_ring);
    try expectEqual(@as(u32, 2), f.windows);
    try expectEqual(@as(u32, 1), f.left_of_focused);
    try testing.expect(f.cut_left);
    try expectEqual(@as(u32, 2), f.lines);
    const e = f.echo orelse return error.NoEcho;
    try expectEqual(@as(i32, 50), e.shift);
    // A ring with a pixel missing is not whole.
    const broken = try ppm(320, 200, NiriScreen{ .broken_ring = true });
    defer testing.allocator.free(broken);
    try testing.expect(!desktop.examineNiri(try screen.parsePpm(broken)).whole_ring);
    // A strip of the terminal's colour too narrow for a window is none.
    const strip = try ppm(320, 200, NiriScreen{ .third = true });
    defer testing.allocator.free(strip);
    try expectEqual(@as(u32, 2), desktop.examineNiri(try screen.parsePpm(strip)).windows);
    // Both windows whole on the screen: nothing scrolled.
    const whole = try ppm(320, 200, NiriScreen{ .not_scrolled = true });
    defer testing.allocator.free(whole);
    try testing.expect(!desktop.examineNiri(try screen.parsePpm(whole)).cut_left);
    // A screen of one colour has no ring.
    const blank = try ppm(320, 200, struct {
        fn at(_: @This(), _: u32, _: u32, _: u32, _: u32) u32 {
            return 0;
        }
    }{});
    defer testing.allocator.free(blank);
    const b = desktop.examineNiri(try screen.parsePpm(blank));
    try expectEqual(@as(u32, 0), b.x1);
    try expectEqual(@as(u32, 0), b.windows);
}
