//! What `screen-check` holds a picture of the screen to: the patterns
//! libdrm's `modetest` shows, made again here from the rules of libdrm's
//! `tests/util/pattern.c` (2.4.124) for the one format MyOS's display
//! scans out (`XRGB8888`), and the console's text drawn over one of them
//! by a panic. The picture is QEMU's `screendump`: a binary PPM (`P6`,
//! eight bits a colour), of the screen as the display shows it.
//!
//! Nothing here is a reference image kept beside the code: the patterns
//! depend on the screen's size and on nothing else (no time, no seed),
//! so each is computed for the size the picture has.
//!
//! - SMPTE (`fill_smpte_rgb32`): what `modetest -s` shows. Seven bars
//!   across the top two thirds of the height, seven narrower ones in the
//!   ninth below, and in the rest four wide blocks, three narrow ones
//!   and one to the right edge, each as integer division in C lays them.
//! - Plain (`fill_plain`): every byte 0x77, the other buffer `modetest
//!   -v` flips to.
//! - The console's cells (`src/kernel/console.zig`): 8 by 16 pixels each,
//!   from the top left corner, a glyph of the font in its two colours.
//!
//! No kernel or host dependencies: tested on the host
//! (`tests/host/screen_check_test.zig`).

const std = @import("std");

/// A picture: its size, and its pixels row after row, three bytes each
/// (red, green, blue).
pub const Image = struct {
    width: u32,
    height: u32,
    rgb: []const u8,

    /// The pixel at (`x`, `y`) as 0xRRGGBB.
    pub fn at(img: Image, x: u32, y: u32) u32 {
        const i = (@as(usize, y) * img.width + x) * 3;
        return @as(u32, img.rgb[i]) << 16 | @as(u32, img.rgb[i + 1]) << 8 | img.rgb[i + 2];
    }
};

pub const PpmError = error{ NotPpm, BadHeader, Truncated };

/// The picture in `bytes`, a binary PPM with a largest value of 255: its
/// header's numbers separated by white space and comments (`#` to the
/// end of the line), then one white-space byte, then the pixels.
pub fn parsePpm(bytes: []const u8) PpmError!Image {
    if (bytes.len < 2 or bytes[0] != 'P' or bytes[1] != '6') return error.NotPpm;
    var at: usize = 2;
    var numbers: [3]u32 = undefined;
    for (&numbers) |*n| {
        // White space and comments before the number.
        while (at < bytes.len) {
            if (bytes[at] == '#') {
                while (at < bytes.len and bytes[at] != '\n') at += 1;
            } else if (std.ascii.isWhitespace(bytes[at])) {
                at += 1;
            } else break;
        }
        const start = at;
        while (at < bytes.len and std.ascii.isDigit(bytes[at])) at += 1;
        if (at == start) return error.BadHeader;
        n.* = std.fmt.parseInt(u32, bytes[start..at], 10) catch return error.BadHeader;
    }
    if (at >= bytes.len or !std.ascii.isWhitespace(bytes[at])) return error.BadHeader;
    at += 1;
    const width = numbers[0];
    const height = numbers[1];
    if (width == 0 or height == 0 or numbers[2] != 255) return error.BadHeader;
    const len = @as(u64, width) * height * 3;
    if (bytes.len - at < len) return error.Truncated;
    return .{ .width = width, .height = height, .rgb = bytes[at..][0..@intCast(len)] };
}

/// The colours of `fill_smpte_rgb32`, as 0xRRGGBB (its alphas are not
/// scanned out).
const top = [7]u32{ 0xc0c0c0, 0xc0c000, 0x00c0c0, 0x00c000, 0xc000c0, 0xc00000, 0x0000c0 };
const middle = [7]u32{ 0x0000c0, 0x131313, 0xc000c0, 0x131313, 0x00c0c0, 0x131313, 0xc0c0c0 };
const bottom = [8]u32{ 0x00214c, 0xffffff, 0x32006a, 0x131313, 0x090909, 0x131313, 0x1d1d1d, 0x131313 };

/// The colour of `modetest`'s SMPTE pattern at (`x`, `y`) on a screen of
/// `w` by `h`, as `fill_smpte_rgb32` computes it, in C's unsigned
/// arithmetic.
pub fn smpte(x: u32, y: u32, w: u32, h: u32) u32 {
    if (y < h * 6 / 9) return top[x * 7 / w];
    if (y < h * 7 / 9) return middle[x * 7 / w];
    if (x < w * 5 / 7) return bottom[x * 4 / (w * 5 / 7)];
    if (x < w * 6 / 7) return bottom[(x - w * 5 / 7) * 3 / (w / 7) + 4];
    return bottom[7];
}

/// The colour of `fill_plain` for `XRGB8888`: every byte 0x77.
pub const PLAIN: u32 = 0x777777;

/// Which picture the screen is held to.
pub const Pattern = enum {
    /// `modetest -s`: the SMPTE pattern.
    smpte,
    /// `modetest -s -v`: flipping between the SMPTE pattern and the plain
    /// one; each pixel is one of the two at its place (a picture taken
    /// while a flip is copied may have rows of both).
    flipping,
};

/// A pixel that is not what it should be.
pub const Miss = struct { x: u32, y: u32, got: u32, want: u32 };

/// How a picture compares with a pattern: how many of its pixels are
/// not the pattern's, and the first of them.
pub const Compared = struct {
    differ: u64 = 0,
    first: ?Miss = null,
    /// `flipping`: how many pixels are the plain pattern's (not also the
    /// SMPTE one's).
    plain: u64 = 0,
};

pub fn compare(img: Image, pattern: Pattern) Compared {
    var c: Compared = .{};
    for (0..img.height) |yy| {
        const y: u32 = @intCast(yy);
        for (0..img.width) |xx| {
            const x: u32 = @intCast(xx);
            const got = img.at(x, y);
            const want = smpte(x, y, img.width, img.height);
            if (got == want) continue;
            if (pattern == .flipping and got == PLAIN) {
                c.plain += 1;
                continue;
            }
            c.differ += 1;
            if (c.first == null) c.first = .{ .x = x, .y = y, .got = got, .want = want };
        }
    }
    return c;
}

/// The picture `k` the DRM test programs draw (`tests/user/drm.zig`,
/// `drm_virtio.zig`): a pixel of its own at every place.
pub fn drmPicture(x: u32, y: u32, k: u32) u32 {
    const r = (x *% 7 +% y *% 13 +% k *% 0x55) & 0xFF;
    const g = (x ^ y ^ (k *% 0x3C)) & 0xFF;
    const b = (y +% k *% 31 +% (x >> 3)) & 0xFF;
    return r << 16 | g << 8 | b;
}

/// How a picture compares with the DRM test programs' picture `k`.
pub fn compareDrm(img: Image, k: u32) Compared {
    var c: Compared = .{};
    for (0..img.height) |yy| {
        const y: u32 = @intCast(yy);
        for (0..img.width) |xx| {
            const x: u32 = @intCast(xx);
            const got = img.at(x, y);
            const want = drmPicture(x, y, k);
            if (got == want) continue;
            c.differ += 1;
            if (c.first == null) c.first = .{ .x = x, .y = y, .got = got, .want = want };
        }
    }
    return c;
}

/// A console font: 8 pixels wide, `height` high, a glyph of `height`
/// bytes for each of the first 256 characters (what the console draws
/// a byte with).
pub const Font = struct {
    height: u32,
    glyphs: []const u8,

    /// The font of a PSF file, version 1 or 2, of glyphs 8 pixels wide;
    /// null for any other.
    pub fn ofPsf(d: []const u8) ?Font {
        if (d.len >= 4 and d[0] == 0x36 and d[1] == 0x04) {
            const h = d[3];
            if (h == 0 or d.len < 4 + 256 * @as(usize, h)) return null;
            return .{ .height = h, .glyphs = d[4..] };
        }
        if (d.len < 32 or std.mem.readInt(u32, d[0..4], .little) != 0x864ab572) return null;
        const offset = std.mem.readInt(u32, d[8..12], .little);
        const count = std.mem.readInt(u32, d[16..20], .little);
        const bpg = std.mem.readInt(u32, d[20..24], .little);
        const h = std.mem.readInt(u32, d[24..28], .little);
        const w = std.mem.readInt(u32, d[28..32], .little);
        if (w != 8 or bpg != h or h == 0 or count < 256) return null;
        if (d.len < offset or d.len - offset < 256 * @as(usize, h)) return null;
        return .{ .height = h, .glyphs = d[offset..] };
    }

    fn glyph(f: Font, c: u8) []const u8 {
        return f.glyphs[@as(usize, c) * f.height ..][0..f.height];
    }
};

/// The console's colours (`console.zig`'s `fg` and `bg`).
pub const CONSOLE_FG: u32 = 0xE0E0E0;
pub const CONSOLE_BG: u32 = 0x101820;

/// A cell of the screen, as `readCells` found it.
pub const Cell = union(enum) {
    /// Every pixel the SMPTE pattern's.
    picture,
    /// The console's: the character whose glyph it shows (the lowest of
    /// those with that glyph: a space for an empty cell).
    char: u8,
    /// Neither.
    other,
};

/// The cell at column `cx`, row `cy` of the console's grid on `img`.
pub fn cellAt(img: Image, font: Font, cx: u32, cy: u32) Cell {
    const x0 = cx * 8;
    const y0 = cy * font.height;
    var picture = true;
    var console = true;
    var rows: [32]u8 = @splat(0);
    for (0..font.height) |dy| {
        const y = y0 + @as(u32, @intCast(dy));
        for (0..8) |dx| {
            const x = x0 + @as(u32, @intCast(dx));
            const p = img.at(x, y);
            if (p != smpte(x, y, img.width, img.height)) picture = false;
            if (p == CONSOLE_FG) {
                if (dy < rows.len) rows[dy] |= @as(u8, 0x80) >> @intCast(dx);
            } else if (p != CONSOLE_BG) console = false;
        }
    }
    if (picture) return .picture;
    if (!console or font.height > rows.len) return .other;
    // The lowest character with that glyph, a space first: the console
    // draws an empty cell as one, and many fonts' first glyphs are blank
    // too.
    if (std.mem.eql(u8, rows[0..font.height], font.glyph(' '))) return .{ .char = ' ' };
    for (0..256) |c| {
        if (std.mem.eql(u8, rows[0..font.height], font.glyph(@intCast(c)))) return .{ .char = @intCast(c) };
    }
    return .other;
}

/// What a picture with the console's text drawn over the SMPTE pattern
/// shows: how many cells are the picture's, how many the console's, and
/// how many neither (none, if it is what a panic over the pattern
/// draws); the console's text, a line of `cols` characters for each row
/// (`.` for a cell of the picture, `?` for one that is neither) into
/// `text`.
pub const Over = struct { picture: u64 = 0, console: u64 = 0, other: u64 = 0, cols: u32, rows: u32 };

pub fn readCells(img: Image, font: Font, text: []u8) Over {
    const cols = img.width / 8;
    const rows = img.height / font.height;
    var o: Over = .{ .cols = cols, .rows = rows };
    for (0..rows) |cy| {
        for (0..cols) |cx| {
            const cell = cellAt(img, font, @intCast(cx), @intCast(cy));
            const ch: u8 = switch (cell) {
                .picture => '.',
                .char => |c| if (c >= 0x20 and c < 0x7f) c else '?',
                .other => '?',
            };
            switch (cell) {
                .picture => o.picture += 1,
                .char => o.console += 1,
                .other => o.other += 1,
            }
            const i = cy * (cols + 1) + cx;
            if (i < text.len) text[i] = ch;
        }
        const end = cy * (cols + 1) + cols;
        if (end < text.len) text[end] = '\n';
    }
    return o;
}
