//! Text console on the bootloader's framebuffer, which the kernel maps
//! write-combining (`arch/x86_64/vmm.zig`).
//!
//! Renders characters with a PSF1/PSF2 bitmap font embedded at compile time,
//! wraps at the right edge and scrolls when the cursor passes the last row.
//!
//! The few escape sequences of a VT100 that programs use most are
//! understood (`ansi_core.zig` parses them): moving the cursor (`ESC[H`,
//! `ESC[<row>;<col>H`, `ESC[<n>A` to `D`), erasing the screen and the line
//! (`ESC[2J`, `ESC[J`, `ESC[K`), and carriage return. Colours and the rest
//! are swallowed, not drawn.
//!
//! The screen is shared with DRM (`drm/drm.zig`): while a program shows
//! its picture through it, the console keeps its cells and draws nothing,
//! and draws them all again when it has the screen back. A panic takes
//! the screen back at once and draws over the picture.

const std = @import("std");

const limine = @import("../boot/limine.zig");
const ansi = @import("ansi_core.zig");

var fb: [*]u32 = undefined;
var stride: usize = 0; // pixels per row
var cols: usize = 0;
var rows: usize = 0;
var col: usize = 0;
var row: usize = 0;
const fg: u32 = 0xE0E0E0;
const bg: u32 = 0x101820;

/// Glyph size in pixels, bytes per glyph and the glyph bitmaps.
const Font = struct { w: usize, h: usize, bpg: usize, glyphs: []const u8 };

/// The console font, parsed at compile time; a bad font file is a compile error.
const font: Font = blk: {
    const d = @embedFile("../assets/font.psf");
    if (d[0] == 0x36 and d[1] == 0x04) { // PSF1
        break :blk .{ .w = 8, .h = d[3], .bpg = d[3], .glyphs = d[4..] };
    }
    if (std.mem.readInt(u32, d[0..4], .little) == 0x864ab572) { // PSF2
        const r = struct {
            fn f(b: []const u8, o: usize) usize {
                return std.mem.readInt(u32, b[o..][0..4], .little);
            }
        }.f;
        break :blk .{ .w = r(d, 28), .h = r(d, 24), .bpg = r(d, 20), .glyphs = d[r(d, 8)..] };
    }
    @compileError("font.psf is not a PSF font");
};

/// True once `init` has run and `putc` may be called.
pub var ready = false;

/// The character in each cell, row after row, `cols` to a row: what the
/// screen shows, 0 for an empty cell. Scrolling draws the screen anew
/// from it, each cell whose character changes, instead of copying the
/// framebuffer onto itself: reading a write-combining framebuffer is not
/// cached, and a copy of the whole screen took 11 ms instead of 51 us
/// (`docs/development.md`). Linux's console does the same where reading
/// the framebuffer is slow (fbcon's `SCROLL_REDRAW`).
var cells: [MAX_CELLS]u8 = @splat(0);
/// Room for a 4K screen in 8x16 cells (480 by 135). A screen with more
/// cells than that has its rows cut to fit, and one wider than
/// `MAX_COLS` its columns.
const MAX_CELLS = 64 * 1024;
/// The widest row kept: an 8K screen in 8-pixel cells.
const MAX_COLS = 1024;

/// Whether the space's glyph is empty: then a space is kept as an empty
/// cell, and erased and blank cells look alike to a scroll.
const space_is_empty = blk: {
    @setEvalBranchQuota(10_000);
    for (font.glyphs[' ' * font.bpg ..][0..font.bpg]) |b| {
        if (b != 0) break :blk false;
    }
    break :blk true;
};

/// The eight pixels of a glyph's row of eight, for each byte of the bitmap.
const row_pixels: [256][8]u32 = blk: {
    @setEvalBranchQuota(10_000);
    var t: [256][8]u32 = undefined;
    for (0..256) |b| {
        for (0..8) |x| t[b][x] = if (b & (0x80 >> x) != 0) fg else bg;
    }
    break :blk t;
};

/// Draw character `c` at character cell (`cx`, `cy`), overwriting the
/// whole cell, and keep it in `cells`.
fn drawGlyph(c: u8, cx: usize, cy: usize) void {
    const kept: u8 = if (c == ' ' and space_is_empty) 0 else c;
    cells[cy * cols + cx] = kept;
    paint(kept, cx, cy);
}

/// Draw what cell (`cx`, `cy`) holds when it holds `c` (0: nothing).
fn paint(c: u8, cx: usize, cy: usize) void {
    if (!on_screen) return;
    const glyph = font.glyphs[@as(usize, c) * font.bpg ..][0..font.bpg];
    const bytes_per_row = (font.w + 7) / 8;
    for (0..font.h) |y| {
        const line = fb + (cy * font.h + y) * stride + cx * font.w;
        if (c == 0) {
            @memset(line[0..font.w], bg);
        } else if (font.w == 8) {
            line[0..8].* = row_pixels[glyph[y]];
        } else for (0..font.w) |x| {
            const bit = @as(u8, 0x80) >> @intCast(x % 8);
            const on = (glyph[y * bytes_per_row + x / 8] & bit) != 0;
            line[x] = if (on) fg else bg;
        }
    }
}

/// Move every text row up by one and clear the bottom row: in `cells`,
/// and on the screen each cell whose character changes. Nothing is read
/// from the framebuffer.
pub fn scroll() void {
    for (0..rows - 1) |r| {
        const now = cells[r * cols ..][0..cols];
        const next = cells[(r + 1) * cols ..][0..cols];
        var changed: usize = 0;
        for (now, next, 0..) |c, n, x| {
            if (c == n) continue;
            todo[changed] = @intCast(x);
            changed += 1;
        }
        @memcpy(now, next);
        repaint(r, todo[0..changed]);
    }
    eraseCells(rows - 1, 0, cols);
}

/// The cells of a row `scroll` draws anew.
var todo: [MAX_COLS]u16 = undefined;

/// Draw the cells `which` of text row `r` from `cells`, a line of pixels
/// at a time: on a write-combining framebuffer, writes to neighbouring
/// cells then fill whole lines of the CPU's buffers.
fn repaint(r: usize, which: []const u16) void {
    if (which.len == 0 or !on_screen) return;
    if (font.w != 8) {
        for (which) |x| paint(cells[r * cols + x], x, r);
        return;
    }
    // The hot loop of a scroll: unchecked, since every index is in range
    // by construction, and the checks cost more than the work in a
    // Debug build.
    @setRuntimeSafety(false);
    const row_cells = cells[r * cols ..].ptr;
    var line = fb + r * font.h * stride;
    for (0..font.h) |y| {
        for (which) |x| {
            const c = row_cells[x];
            const bits = if (c == 0) 0 else font.glyphs[@as(usize, c) * font.bpg + y];
            (line + @as(usize, x) * 8)[0..8].* = row_pixels[bits];
        }
        line += stride;
    }
}

/// Write one character at the cursor and advance it.
///
/// `\n` moves to the start of the next line and backspace (0x08) moves the
/// cursor one cell left without erasing. Lines wrap at the right edge and the
/// screen scrolls at the bottom. Requires `init` (check `ready`).
pub fn putc(c: u8) void {
    switch (escape.feed(c)) {
        .print => {},
        .swallow => return,
        .command => |cmd| return run(cmd),
    }
    if (c == '\r') {
        col = 0;
        return;
    }
    if (c == 0x08) {
        if (col > 0) col -= 1;
        return;
    }
    if (c == '\n') {
        col = 0;
        row += 1;
    } else {
        drawGlyph(c, col, row);
        col += 1;
        if (col == cols) {
            col = 0;
            row += 1;
        }
    }
    if (row == rows) {
        scroll();
        row = rows - 1;
    }
}

/// The escape sequence being read, if any.
var escape: ansi.Parser = .{};

/// Do what an escape sequence asks.
fn run(cmd: ansi.Command) void {
    switch (cmd) {
        .cursor_to => |at| {
            row = @min(at.row, rows - 1);
            col = @min(at.col, cols - 1);
        },
        .cursor_up => |n| row -|= n,
        .cursor_down => |n| row = @min(row + n, rows - 1),
        .cursor_right => |n| col = @min(col + n, cols - 1),
        .cursor_left => |n| col -|= n,
        .erase_screen => eraseRows(0),
        .erase_below => {
            eraseCells(row, col, cols);
            eraseRows(row + 1);
        },
        .erase_line_right => eraseCells(row, col, cols),
        .erase_line => eraseCells(row, 0, cols),
    }
}

/// Clear the cells `[from, to)` of text row `r`.
fn eraseCells(r: usize, from: usize, to: usize) void {
    @memset(cells[r * cols + from .. r * cols + to], 0);
    if (!on_screen) return;
    for (0..font.h) |y| {
        const line = fb + (r * font.h + y) * stride;
        @memset(line[from * font.w .. to * font.w], bg);
    }
}

/// Clear the text rows from `first` to the last.
fn eraseRows(first: usize) void {
    if (first >= rows) return;
    @memset(cells[first * cols .. rows * cols], 0);
    if (!on_screen) return;
    @memset(fb[first * stride * font.h .. stride * font.h * rows], bg);
}

/// Set up the console on framebuffer `f`, clear the screen and set `ready`.
/// Panics if the framebuffer is not 32 bits per pixel.
pub fn init(f: *const limine.Framebuffer) void {
    if (f.bpp != 32) @panic("framebuffer is not 32 bpp");
    fb = @ptrCast(@alignCast(f.address));
    stride = f.pitch / 4;
    cols = @min(f.width / font.w, MAX_COLS);
    rows = @min(f.height / font.h, MAX_CELLS / @max(cols, 1));
    height = f.height;
    fill();
    ready = true;
}

/// Rows of pixels on the screen.
var height: usize = 0;

/// Clear the screen: paint every pixel of it in the background colour.
pub fn fill() void {
    @memset(cells[0 .. rows * cols], 0);
    if (!on_screen) return;
    @memset(fb[0 .. stride * height], bg);
}

/// Whether the console draws on the screen. Not while DRM shows a
/// program's picture there (`drm/drm.zig`): the console then keeps the
/// characters of its cells, and the cursor, and draws nothing.
var on_screen = true;

/// Give the screen up to DRM. Under the console lock.
pub fn leaveScreen() void {
    on_screen = false;
}

/// Take the screen back from DRM, and draw every cell on it anew. Under
/// the console lock.
pub fn returnToScreen() void {
    if (on_screen) return;
    on_screen = true;
    if (!ready) return;
    @memset(fb[0 .. stride * height], bg);
    for (0..rows) |r| {
        var n: usize = 0;
        for (cells[r * cols ..][0..cols], 0..) |c, x| {
            if (c == 0) continue;
            todo[n] = @intCast(x);
            n += 1;
        }
        repaint(r, todo[0..n]);
    }
    flush();
}

/// For a panic or a kernel fault (`seizeConsole`): the screen is the
/// console's again whoever had it, and what is printed from now on is
/// drawn over what DRM showed. Takes no lock: the other CPUs are halted.
pub fn takeForPanic() void {
    on_screen = true;
}

/// Whether the console draws on the screen now (tests).
pub fn isOnScreen() bool {
    return on_screen;
}

/// The framebuffer's bytes, as the console draws on them.
pub fn pixels() []u8 {
    return @as([*]u8, @ptrCast(fb))[0 .. stride * height * 4];
}

/// Send what has been drawn on to the screen. The framebuffer is
/// write-combining (`arch/x86_64/pat.zig`): writes wait in the CPU's
/// buffers until a fence or a serializing instruction, and a CPU that
/// halts after a panic's last line must not keep it there.
pub fn flush() void {
    asm volatile ("sfence" ::: .{ .memory = true });
}

/// The screen's size in character cells.
pub fn size() struct { cols: usize, rows: usize } {
    return .{ .cols = cols, .rows = rows };
}

/// Whether cell (`cx`, `cy`) shows `c` on the screen, pixel for pixel
/// (tests: a scroll draws from `cells`, never from the screen). Reads the
/// framebuffer, which is slow.
pub fn shows(c: u8, cx: usize, cy: usize) bool {
    const glyph = font.glyphs[@as(usize, c) * font.bpg ..][0..font.bpg];
    const bytes_per_row = (font.w + 7) / 8;
    for (0..font.h) |y| {
        const line = fb + (cy * font.h + y) * stride + cx * font.w;
        for (0..font.w) |x| {
            const on = c != 0 and (glyph[y * bytes_per_row + x / 8] & (@as(u8, 0x80) >> @intCast(x % 8))) != 0;
            if (line[x] != (if (on) fg else bg)) return false;
        }
    }
    return true;
}
