//! What `screen-check desktop` finds in a picture of sway's screen (and
//! `screen-check niri` in niri's, `examineNiri`), by
//! the colours of sway's own configuration (Debian's `/etc/sway/config`
//! and sway's defaults) and foot's, and by nothing of any font: the bar
//! across the top, its focused workspace's button, the windows' title
//! bars below it (the focused one's and the others'), the lines of text
//! in the focused window, and whether a line's text is drawn again in an
//! earlier line at another place, pixel for pixel (a command typed and
//! what it printed: `echo WORDS | tee FILE` shows WORDS twice); and for
//! `screen-check frame`, whether the focused window holds a frame a
//! client rendered (some colours, and a later picture another frame).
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
    // Down to its bottom border.
    var bottom = top;
    while (bottom < h and img.at(left, bottom) != color.focused) bottom += 1;
    const t = textIn(img, left, right, top, bottom);
    f.lines = t.lines;
    f.echo = t.echo;
    return f;
}

/// What `screen-check niri` finds in a picture of niri's screen, by the
/// layout the scenario's configuration gives it: no bar and no title
/// bars, windows in columns side by side, the focused one ringed in
/// `ring` (`focus-ring`'s `active-color`, `width` 4), the windows
/// drawing no decorations of their own (`prefer-no-csd`).
pub const Niri = struct {
    /// The focus ring's box, `[x0, x1)` by `[y0, y1)`; `x1 == 0` for none.
    x0: u32 = 0,
    x1: u32 = 0,
    y0: u32 = 0,
    y1: u32 = 0,
    /// Whether every pixel of the box's edge, `RING_WIDTH` deep, is the
    /// ring's.
    whole_ring: bool = false,
    /// Terminal windows seen side by side across a row near the bottom
    /// of the focused one.
    windows: u32 = 0,
    /// Of them, how many are to the left of the focused one.
    left_of_focused: u32 = 0,
    /// Whether the leftmost of them is cut by the screen's left edge: the
    /// view scrolled right past part of it.
    cut_left: bool = false,
    lines: u32 = 0,
    echo: ?Echo = null,
};

pub const niri_color = struct {
    pub const ring = 0x7fc8ff;
};
pub const RING_WIDTH = 4;

pub fn examineNiri(img: anytype) Niri {
    var f: Niri = .{};
    const w = img.width;
    const h = img.height;
    if (w < 64 or h < 64) return f;
    var x0: u32 = w;
    var x1: u32 = 0;
    var y0: u32 = h;
    var y1: u32 = 0;
    for (0..h) |yu| {
        const y: u32 = @intCast(yu);
        for (0..w) |xu| {
            const x: u32 = @intCast(xu);
            if (img.at(x, y) != niri_color.ring) continue;
            x0 = @min(x0, x);
            x1 = @max(x1, x + 1);
            y0 = @min(y0, y);
            y1 = @max(y1, y + 1);
        }
    }
    if (x1 <= x0 + 4 * RING_WIDTH or y1 <= y0 + 4 * RING_WIDTH) return f;
    f.x0 = x0;
    f.x1 = x1;
    f.y0 = y0;
    f.y1 = y1;
    // The ring: its rows at the top and bottom, its columns at the sides.
    f.whole_ring = true;
    for (0..RING_WIDTH) |du| {
        const d: u32 = @intCast(du);
        var x = x0;
        while (x < x1) : (x += 1) {
            if (img.at(x, y0 + d) != niri_color.ring or img.at(x, y1 - 1 - d) != niri_color.ring) f.whole_ring = false;
        }
        var y = y0;
        while (y < y1) : (y += 1) {
            if (img.at(x0 + d, y) != niri_color.ring or img.at(x1 - 1 - d, y) != niri_color.ring) f.whole_ring = false;
        }
    }
    const left = x0 + RING_WIDTH;
    const right = x1 - RING_WIDTH;
    const top = y0 + RING_WIDTH;
    const bottom = y1 - RING_WIDTH;
    // The windows: runs of the terminal's background an eighth of the
    // screen wide or more, in a row just above the focused one's bottom
    // (below its text).
    const row = bottom - 2;
    var x: u32 = 0;
    while (x < w) {
        if (img.at(x, row) != color.terminal) {
            x += 1;
            continue;
        }
        const start = x;
        while (x < w and img.at(x, row) == color.terminal) x += 1;
        if (x - start < w / 8) continue;
        if (f.windows == 0 and start == 0) f.cut_left = true;
        f.windows += 1;
        if (x <= x0) f.left_of_focused += 1;
    }
    const t = textIn(img, left, right, top, bottom);
    f.lines = t.lines;
    f.echo = t.echo;
    return f;
}

/// The lines of text on a terminal's background in `[left, right)` by
/// `[top, bottom)`, and a later line's text drawn again in an earlier
/// one at another place.
const Text = struct { lines: u32 = 0, echo: ?Echo = null };

fn textIn(img: anytype, left: u32, right: u32, top: u32, bottom: u32) Text {
    var bands: [MAX_LINES]Band = undefined;
    var n: u32 = 0;
    var in_band = false;
    var r: Text = .{};
    var y = top;
    while (y < bottom) : (y += 1) {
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
    r.lines = n;
    // A later line's text found again in an earlier one, elsewhere.
    var later: u32 = 1;
    while (later < n) : (later += 1) {
        const t = bands[later];
        if (t.x1 - t.x0 < 30) continue; // a prompt and its cursor, say
        var earlier: u32 = 0;
        while (earlier < later) : (earlier += 1) {
            if (findCopy(img, t, bands[earlier], left, right)) |shift| {
                r.echo = .{ .earlier = earlier, .later = later, .width = t.x1 - t.x0, .height = t.y1 - t.y0, .shift = shift };
                return r;
            }
        }
    }
    return r;
}

/// The focused window's inside: below its title bar, within its borders,
/// as `[x0, x1)` by `[y0, y1)`; null where `examine` found no focused
/// window.
pub const Area = struct { x0: u32, x1: u32, y0: u32, y1: u32 };

/// sway's focused border (`client.focused`'s border, #4c7899), drawn
/// around the title bar.
const focused_border = 0x4c7899;

pub fn inside(img: anytype, f: Found) ?Area {
    if (f.x1 == 0 or f.x1 - f.x0 < 16) return null;
    // Down the middle of the title bar (its text is at its left) past
    // its colour and its border's.
    const mid = f.x0 + (f.x1 - f.x0) / 2;
    var y = f.title_row;
    while (y < img.height and (img.at(mid, y) == color.focused or img.at(mid, y) == focused_border)) y += 1;
    // Within the window's borders (two pixels, as Debian's sway draws
    // them), and above the bottom one.
    if (y + 4 >= img.height) return null;
    return .{ .x0 = f.x0 + 2, .x1 = f.x1 - 2, .y0 = y, .y1 = img.height - 2 };
}

/// The most colours `colours` counts.
pub const MAX_COLOURS = 1024;

/// What `screen-check frame` holds a frame to: this many colours or
/// more (not one plain colour; a grey model shaded has some 250, a
/// terminal with a few lines some 150, so colours alone tell no frame
/// from text), and a later picture with one pixel in this many of the
/// area or more other (the scene moves; a terminal stays as it is).
pub const FRAME_COLOURS = 64;
pub const FRAME_MOVED = 100;

/// How many colours the area has (counted up to `MAX_COLOURS`): a frame
/// a client rendered has its gradients' and textures' many, a terminal
/// its background and the shades of its text's edges, an empty window
/// one.
pub fn colours(img: anytype, a: Area) u32 {
    // A table of the colours seen, open addressed, four times as large
    // as it may get full; a slot holds a colour plus one (0: empty).
    const SLOTS = 4 * MAX_COLOURS;
    var seen: [SLOTS]u32 = @splat(0);
    var n: u32 = 0;
    var y = a.y0;
    while (y < a.y1) : (y += 1) {
        var x = a.x0;
        while (x < a.x1) : (x += 1) {
            const c = img.at(x, y) + 1;
            var i = (c *% 2654435761) % SLOTS;
            while (seen[i] != 0 and seen[i] != c) i = (i + 1) % SLOTS;
            if (seen[i] == c) continue;
            seen[i] = c;
            n += 1;
            if (n == MAX_COLOURS) return n;
        }
    }
    return n;
}

/// How many pixels of the area differ between two pictures of the same
/// size: a client that draws one frame after another moves them.
pub fn changed(a_img: anytype, b_img: anytype, a: Area) u32 {
    if (a_img.width != b_img.width or a_img.height != b_img.height) return (a.x1 - a.x0) * (a.y1 - a.y0);
    var n: u32 = 0;
    var y = a.y0;
    while (y < a.y1) : (y += 1) {
        var x = a.x0;
        while (x < a.x1) : (x += 1) {
            if (a_img.at(x, y) != b_img.at(x, y)) n += 1;
        }
    }
    return n;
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
