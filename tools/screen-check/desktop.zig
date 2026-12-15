//! What `screen-check desktop` finds in a picture of sway's screen, by
//! the colours of sway's own configuration (Debian's `/etc/sway/config`
//! and sway's defaults) and foot's, and by nothing of any font: the bar
//! across the top, its focused workspace's button, the windows' title
//! bars below it (the focused one's and the others'), the lines of text
//! in the focused window, and whether a line's text is drawn again in an
//! earlier line at another place, pixel for pixel (a command typed and
//! what it printed: `echo WORDS | tee FILE` shows WORDS twice).
//!
//! No kernel or host dependencies: tested on the host
//! (`tests/host/screen_check_test.zig`).

const std = @import("std");

/// The colours, as 0xRRGGBB.
pub const color = struct {
    /// The bar's background (`bar { colors { background #323232 } }`).
    pub const bar = 0x323232;
    /// A focused window's title and border, and the focused workspace's
    /// button (`client.focused`, `focused_workspace`: #285577).
    pub const focused = 0x285577;
    /// An unfocused window's title (`client.unfocused`), and one that
    /// had the focus last in its container (`client.focused_inactive`).
    pub const unfocused = 0x222222;
    pub const focused_inactive = 0x5f676a;
    /// foot's background.
    pub const terminal = 0x242424;
};

/// What `examine` found.
pub const Found = struct {
    /// Rows of the bar from the top (0: none).
    bar_height: u32 = 0,
    /// Whether the bar has the focused workspace's button at its left.
    workspace_button: bool = false,
    /// The focused window's title bar: its row, and its columns
    /// `[x0, x1)`; `x1 == 0` for none.
    title_row: u32 = 0,
    x0: u32 = 0,
    x1: u32 = 0,
    /// Windows with a title bar in that row: the focused one and the
    /// others.
    windows: u32 = 0,
    /// The lines of text in the focused window (runs of rows with
    /// anything but its background in them).
    lines: u32 = 0,
    /// A line whose text is drawn again in an earlier line: which two
    /// (from 0, at the top), the text's size, and how far to the right
    /// the earlier copy is.
    echo: ?Echo = null,
};

pub const Echo = struct { earlier: u32, later: u32, width: u32, height: u32, shift: i32 };

/// The most lines of text `examine` looks at.
const MAX_LINES = 64;

const Band = struct { y0: u32, y1: u32, x0: u32, x1: u32 };

/// What the picture shows of sway's screen: `img` is a `screen.Image`
/// (its `width`, `height`, `rgb` and `at`).
pub fn examine(img: anytype) Found {
    var f: Found = .{};
    const w = img.width;
    const h = img.height;
    if (w < 64 or h < 64) return f;
    // The bar: rows from the top whose middle is its colour.
    while (f.bar_height < h and img.at(w / 2, f.bar_height) == color.bar) f.bar_height += 1;
    for (0..f.bar_height) |y| {
        for (0..@min(w, 100)) |x| {
            if (img.at(@intCast(x), @intCast(y)) == color.focused) f.workspace_button = true;
        }
    }
    // The focused title bar: the first row below the bar with a run of
    // the focused colour a quarter of the screen wide or more.
    var y = f.bar_height;
    while (y < h / 2) : (y += 1) {
        const run = longestRun(img, y, color.focused);
        if (run[1] - run[0] < w / 4) continue;
        f.title_row = y;
        f.x0 = run[0];
        f.x1 = run[1];
        break;
    }
    if (f.x1 == 0) return f;
    f.windows = 1 + runsOf(img, f.title_row, color.unfocused, w / 8) + runsOf(img, f.title_row, color.focused_inactive, w / 8);
    // The focused window's text: below its title, where its background
    // starts, between its borders (the columns of that background in its
    // first row), down to its bottom border.
    const mid = f.x0 + (f.x1 - f.x0) / 2;
    var top = f.title_row;
    while (top < h and img.at(mid, top) != color.terminal) top += 1;
    if (top == h) return f;
    var left = mid;
    while (left > f.x0 and img.at(left - 1, top) == color.terminal) left -= 1;
    var right = mid;
    while (right < w and img.at(right, top) == color.terminal) right += 1;
    if (right <= left + 8) return f;
    var bands: [MAX_LINES]Band = undefined;
    var n: u32 = 0;
    var in_band = false;
    y = top;
    while (y < h and img.at(left, y) != color.focused) : (y += 1) {
        var bx0: u32 = right;
        var bx1: u32 = left;
        for (left..right) |xu| {
            const x: u32 = @intCast(xu);
            if (img.at(x, y) == color.terminal) continue;
            bx0 = @min(bx0, x);
            bx1 = @max(bx1, x + 1);
        }
        const ink = bx1 > bx0;
        if (ink and !in_band) {
            if (n == MAX_LINES) break;
            bands[n] = .{ .y0 = y, .y1 = y + 1, .x0 = bx0, .x1 = bx1 };
            n += 1;
        } else if (ink) {
            const b = &bands[n - 1];
            b.y1 = y + 1;
            b.x0 = @min(b.x0, bx0);
            b.x1 = @max(b.x1, bx1);
        }
        in_band = ink;
    }
    f.lines = n;
    // A later line's text found again in an earlier one, elsewhere.
    var later: u32 = 1;
    while (later < n) : (later += 1) {
        const t = bands[later];
        if (t.x1 - t.x0 < 30) continue; // a prompt and its cursor, say
        var earlier: u32 = 0;
        while (earlier < later) : (earlier += 1) {
            if (findCopy(img, t, bands[earlier], left, right)) |shift| {
                f.echo = .{ .earlier = earlier, .later = later, .width = t.x1 - t.x0, .height = t.y1 - t.y0, .shift = shift };
                return f;
            }
        }
    }
    return f;
}

/// The longest run of `c` in row `y`, as `[x0, x1)`.
fn longestRun(img: anytype, y: u32, c: u32) [2]u32 {
    var best: [2]u32 = .{ 0, 0 };
    var x: u32 = 0;
    while (x < img.width) {
        if (img.at(x, y) != c) {
            x += 1;
            continue;
        }
        const start = x;
        while (x < img.width and img.at(x, y) == c) x += 1;
        if (x - start > best[1] - best[0]) best = .{ start, x };
    }
    return best;
}

/// How many runs of `c` at least `least` long row `y` has.
fn runsOf(img: anytype, y: u32, c: u32, least: u32) u32 {
    var count: u32 = 0;
    var x: u32 = 0;
    while (x < img.width) {
        if (img.at(x, y) != c) {
            x += 1;
            continue;
        }
        const start = x;
        while (x < img.width and img.at(x, y) == c) x += 1;
        if (x - start >= least) count += 1;
    }
    return count;
}

/// Where in the rows of `in` (and as many again above and below it) the
/// pixels of `text`'s box are drawn again, at another column than its
/// own: how far to the right of it (negative: to the left).
fn findCopy(img: anytype, text: Band, in: Band, left: u32, right: u32) ?i32 {
    const tw = text.x1 - text.x0;
    const th = text.y1 - text.y0;
    const span = in.y1 - in.y0;
    const ya = in.y0 -| span;
    const yb = @min(in.y1 + span, img.height);
    if (yb < ya + th or right < left + tw) return null;
    var py = ya;
    while (py + th <= yb) : (py += 1) {
        var px = left;
        while (px + tw <= right) : (px += 1) {
            if (px == text.x0) continue;
            if (sameBox(img, text.x0, text.y0, px, py, tw, th)) return @as(i32, @intCast(px)) - @as(i32, @intCast(text.x0));
        }
    }
    return null;
}

fn sameBox(img: anytype, ax: u32, ay: u32, bx: u32, by: u32, w: u32, h: u32) bool {
    for (0..h) |dy| {
        const ra = (@as(usize, ay + @as(u32, @intCast(dy))) * img.width + ax) * 3;
        const rb = (@as(usize, by + @as(u32, @intCast(dy))) * img.width + bx) * 3;
        if (!std.mem.eql(u8, img.rgb[ra..][0 .. w * 3], img.rgb[rb..][0 .. w * 3])) return false;
    }
    return true;
}
