//! `screen-check`: a picture of the screen, taken by QEMU's `screendump`
//! (a binary PPM), held to what libdrm's `modetest` shows, made again
//! from libdrm's rules for the picture's size (`screen.zig`). What the
//! QEMU scenarios `modetest` and the desktops (`scripts/test-qemu.sh`) check
//! their pictures with.
//!
//!   screen-check smpte PICTURE      every pixel the SMPTE pattern's
//!                                   (`modetest -s`)
//!   screen-check flipping PICTURE   every pixel the SMPTE pattern's or
//!                                   the plain one's (`modetest -s -v`,
//!                                   flipping between the two)
//!   screen-check panic PICTURE FONT the SMPTE pattern with the
//!                                   console's text drawn over it in
//!                                   whole cells of the font FONT (a PSF
//!                                   file, the kernel's
//!                                   `src/assets/font.psf`), as a panic
//!                                   draws it; the text is printed, a
//!                                   line for each row of cells that has
//!                                   any of it
//!   screen-check desktop PICTURE N [echo]
//!                                   sway's screen (`desktop.zig`): its
//!                                   bar at the top with the focused
//!                                   workspace's button, N windows side
//!                                   by side with the focused one's share
//!                                   of the width; with `echo`, a line of
//!                                   text in the focused window drawn
//!                                   again, pixel for pixel, further
//!                                   right in an earlier line (a command
//!                                   and what it printed)
//!   screen-check niri PICTURE N [echo]
//!                                   niri's screen (`desktop.zig`): N
//!                                   terminal windows side by side, the
//!                                   last of them focused and scrolled
//!                                   into view (its focus ring whole at
//!                                   the right edge, the leftmost window
//!                                   cut by the left one); with `echo`,
//!                                   as `desktop`'s
//!   screen-check drm PICTURE K W H  a picture of W by H whose every pixel
//!                                   is the DRM test programs' picture K
//!                                   (`tests/user/drm_virtio.zig`)
//!   screen-check frame PICTURE NEXT
//!                                   a frame a client rendered in sway's
//!                                   focused window (`desktop.zig`): 64
//!                                   colours or more inside it, and in
//!                                   NEXT, a later picture, a later
//!                                   frame, other in one pixel in a
//!                                   hundred or more
//!
//! Says what it found on standard output; exits with 0 if the picture is
//! what it should be, 1 if not, 2 for wrong arguments or a file that is
//! no picture (or no font). Linux only, with the system calls
//! themselves, as the other tools.

const std = @import("std");
const linux = std.os.linux;
const screen = @import("screen.zig");
const desktop = @import("desktop.zig");

const gpa = std.heap.page_allocator;

fn out(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "screen-check: " ++ fmt ++ "\n", args) catch return;
    _ = linux.write(1, line.ptr, line.len);
}

fn readFile(path: []const u8) ?[]const u8 {
    var z_buf: [4096]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&z_buf, "{s}", .{path}, 0) catch return null;
    const rc = linux.open(z, .{ .CLOEXEC = true }, 0);
    if (@as(isize, @bitCast(rc)) < 0) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var data: std.ArrayList(u8) = .empty;
    var buf: [65536]u8 = undefined;
    while (true) {
        const got = linux.read(fd, &buf, buf.len);
        if (@as(isize, @bitCast(got)) < 0) return null;
        if (got == 0) break;
        data.appendSlice(gpa, buf[0..got]) catch return null;
    }
    return data.items;
}

fn picture(path: []const u8) ?screen.Image {
    const bytes = readFile(path) orelse {
        out("{s}: cannot be read", .{path});
        return null;
    };
    return screen.parsePpm(bytes) catch |e| {
        out("{s}: not a picture QEMU's screendump makes ({s})", .{ path, @errorName(e) });
        return null;
    };
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    if (argv.len < 3) {
        out("usage: screen-check smpte|flipping PICTURE, screen-check panic PICTURE FONT, screen-check desktop|niri PICTURE WINDOWS [echo], or screen-check frame PICTURE NEXT", .{});
        return 2;
    }
    const what = std.mem.span(argv[1]);
    const path = std.mem.span(argv[2]);
    if (std.mem.eql(u8, what, "smpte") or std.mem.eql(u8, what, "flipping")) {
        if (argv.len != 3) return 2;
        const img = picture(path) orelse return 2;
        const flipping = what[0] == 'f';
        const c = screen.compare(img, if (flipping) .flipping else .smpte);
        if (c.first) |m| {
            out("{s}: {d}x{d}, {d} pixels not {s}; the first at ({d}, {d}): #{x:0>6}, not #{x:0>6}", .{
                path, img.width, img.height, c.differ, if (flipping) "the SMPTE pattern's or the plain one's" else "the SMPTE pattern's", m.x, m.y, m.got, m.want,
            });
            return 1;
        }
        if (flipping) {
            out("{s}: {d}x{d}, every pixel the SMPTE pattern's or the plain one's ({d} the plain one's)", .{ path, img.width, img.height, c.plain });
        } else {
            out("{s}: {d}x{d}, every pixel modetest's SMPTE pattern's", .{ path, img.width, img.height });
        }
        return 0;
    }
    if (std.mem.eql(u8, what, "panic")) {
        if (argv.len != 4) return 2;
        const img = picture(path) orelse return 2;
        const font_path = std.mem.span(argv[3]);
        const font = screen.Font.ofPsf(readFile(font_path) orelse "") orelse {
            out("{s}: not a PSF font of glyphs 8 pixels wide", .{font_path});
            return 2;
        };
        const text = gpa.alloc(u8, (img.width / 8 + 1) * (img.height / font.height)) catch return 2;
        const o = screen.readCells(img, font, text);
        out("{s}: {d}x{d}, {d} cells of {d} the SMPTE pattern's, {d} the console's, {d} neither", .{
            path, img.width, img.height, o.picture, o.cols * o.rows, o.console, o.other,
        });
        // The rows with any of the console's text in them.
        var lines = std.mem.splitScalar(u8, text, '\n');
        var row: u32 = 0;
        while (lines.next()) |line| : (row += 1) {
            const shown = std.mem.trim(u8, line, ". ");
            if (shown.len == 0) continue;
            out("row {d}: {s}", .{ row, std.mem.trimEnd(u8, line, ".") });
        }
        return if (o.other == 0 and o.picture != 0 and o.console != 0) 0 else 1;
    }
    if (std.mem.eql(u8, what, "desktop")) {
        if (argv.len != 4 and argv.len != 5) return 2;
        const img = picture(path) orelse return 2;
        const want = std.fmt.parseInt(u32, std.mem.span(argv[3]), 10) catch return 2;
        const echo = argv.len == 5 and std.mem.eql(u8, std.mem.span(argv[4]), "echo");
        const f = desktop.examine(img);
        out("{s}: {d}x{d}, a bar of {d} rows{s}, {d} windows, the focused one's title in row {d} from {d} to {d}, {d} lines of text in it", .{
            path, img.width, img.height, f.bar_height, if (f.workspace_button) " with the focused workspace's button" else " without the focused workspace's button", f.windows, f.title_row, f.x0, f.x1, f.lines,
        });
        if (f.echo) |e| out("the text of line {d} ({d}x{d} pixels) is drawn again in line {d}, {d} pixels to the right", .{ e.later + 1, e.width, e.height, e.earlier + 1, e.shift });
        var ok = f.bar_height >= 12 and f.bar_height <= 48 and f.workspace_button and f.windows == want;
        // Side by side, each window has its share of the width, less the
        // borders.
        ok = ok and f.x1 - f.x0 + 8 >= img.width / want and f.x1 - f.x0 <= img.width / want;
        if (echo) ok = ok and f.echo != null and f.echo.?.shift > 0;
        if (!ok) out("not sway's screen with {d} windows side by side{s}", .{ want, if (echo) " and a line's text echoed in the focused one" else "" });
        return if (ok) 0 else 1;
    }
    if (std.mem.eql(u8, what, "niri")) {
        if (argv.len != 4 and argv.len != 5) return 2;
        const img = picture(path) orelse return 2;
        const want = std.fmt.parseInt(u32, std.mem.span(argv[3]), 10) catch return 2;
        if (want == 0) return 2;
        const echo = argv.len == 5 and std.mem.eql(u8, std.mem.span(argv[4]), "echo");
        const f = desktop.examineNiri(img);
        const ring: []const u8 = if (f.whole_ring) "" else " (not whole)";
        const cut: []const u8 = if (f.cut_left) ", the leftmost cut by the screen's edge" else "";
        out("{s}: {d}x{d}, the focus ring from ({d}, {d}) to ({d}, {d}){s}, {d} windows, {d} of them left of the focused one{s}, {d} lines of text in it", .{ path, img.width, img.height, f.x0, f.y0, f.x1, f.y1, ring, f.windows, f.left_of_focused, cut, f.lines });
        if (f.echo) |e| out("the text of line {d} ({d}x{d} pixels) is drawn again in line {d}, {d} pixels to the right", .{ e.later + 1, e.width, e.height, e.earlier + 1, e.shift });
        // The focused window last of `want` side by side, scrolled into
        // view: all of it on the screen at its right edge (less a gap),
        // and the leftmost window cut by the left one.
        var ok = f.whole_ring and f.windows == want and f.left_of_focused == want - 1 and f.cut_left;
        ok = ok and f.x1 + 32 >= img.width;
        if (echo) ok = ok and f.echo != null and f.echo.?.shift > 0;
        if (!ok) out("not niri's screen with {d} windows side by side, the last focused and scrolled into view{s}", .{ want, if (echo) ", and a line's text echoed in it" else "" });
        return if (ok) 0 else 1;
    }
    if (std.mem.eql(u8, what, "drm")) {
        if (argv.len != 6) return 2;
        const img = picture(path) orelse return 2;
        const k = std.fmt.parseInt(u32, std.mem.span(argv[3]), 10) catch return 2;
        const w = std.fmt.parseInt(u32, std.mem.span(argv[4]), 10) catch return 2;
        const h = std.fmt.parseInt(u32, std.mem.span(argv[5]), 10) catch return 2;
        if (img.width != w or img.height != h) {
            out("{s}: {d}x{d}, not {d}x{d}", .{ path, img.width, img.height, w, h });
            return 1;
        }
        const c = screen.compareDrm(img, k);
        if (c.first) |m| {
            out("{s}: {d}x{d}, {d} pixels not picture {d}'s; the first at ({d}, {d}): #{x:0>6}, not #{x:0>6}", .{ path, img.width, img.height, c.differ, k, m.x, m.y, m.got, m.want });
            return 1;
        }
        out("{s}: {d}x{d}, every pixel picture {d}'s", .{ path, img.width, img.height, k });
        return 0;
    }
    if (std.mem.eql(u8, what, "frame")) {
        if (argv.len != 4) return 2;
        const img = picture(path) orelse return 2;
        const next_path = std.mem.span(argv[3]);
        const next = picture(next_path) orelse return 2;
        const f = desktop.examine(img);
        const a = desktop.inside(img, f) orelse {
            out("{s}: {d}x{d}, no focused window", .{ path, img.width, img.height });
            return 1;
        };
        const n = desktop.colours(img, a);
        out("{s}: {d}x{d}, the focused window's inside {d}x{d} at ({d}, {d}), {d}{s} colours in it", .{
            path, img.width, img.height, a.x1 - a.x0, a.y1 - a.y0, a.x0, a.y0, n, if (n == desktop.MAX_COLOURS) " or more" else "",
        });
        const moved = desktop.changed(img, next, a);
        const all = (a.x1 - a.x0) * (a.y1 - a.y0);
        out("{s}: {d} of its {d} pixels other than in {s}", .{ next_path, moved, all, path });
        const ok = f.bar_height != 0 and n >= desktop.FRAME_COLOURS and moved * desktop.FRAME_MOVED >= all;
        if (!ok) out("no frame a client rendered in the focused window, and another after it", .{});
        return if (ok) 0 else 1;
    }
    out("unknown check: {s}", .{what});
    return 2;
}
