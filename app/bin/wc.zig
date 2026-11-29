//! `wc [-l] [-w] [-c] [file...]`: lines, words and bytes of each file (or
//! of standard input), and their total for more than one.

const std = @import("std");
const u = @import("util");

const Counts = struct { lines: u64 = 0, words: u64 = 0, bytes: u64 = 0 };

var show_lines = false;
var show_words = false;
var show_bytes = false;
var buf: [16384]u8 = undefined;

/// Count what `fd` gives until its end; null (after saying why) if it
/// cannot be read.
fn count(fd: usize, name: []const u8) ?Counts {
    var c: Counts = .{};
    var in_word = false;
    while (true) {
        const n = u.read(fd, &buf);
        if (u.isErr(n)) {
            if (u.errnoOf(n) == 4) continue; // EINTR
            u.complain("wc", name, n);
            return null;
        }
        if (n == 0) return c;
        c.bytes += n;
        for (buf[0..n]) |ch| {
            if (ch == '\n') c.lines += 1;
            if (std.ascii.isWhitespace(ch)) {
                in_word = false;
            } else if (!in_word) {
                in_word = true;
                c.words += 1;
            }
        }
    }
}

/// One line of numbers, each seven wide as the usual `wc` prints them,
/// and the name they are of.
fn show(c: Counts, name: ?[]const u8) void {
    var out: u.Out = .{ .fd = 1 };
    if (show_lines) out.print("{d:>7}", .{c.lines});
    if (show_words) out.print(" {d:>7}", .{c.words});
    if (show_bytes) out.print(" {d:>7}", .{c.bytes});
    if (name) |n| out.print(" {s}", .{n});
    out.write("\n");
    out.flush();
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const args = init.args.vector;
    var first: usize = 1;
    while (first < args.len) : (first += 1) {
        const a = u.span(args[first]);
        if (a.len < 2 or a[0] != '-') break;
        for (a[1..]) |flag| switch (flag) {
            'l' => show_lines = true,
            'w' => show_words = true,
            'c' => show_bytes = true,
            else => {
                u.print(2, "wc: invalid option -- '{c}'\n", .{flag});
                return 1;
            },
        };
    }
    if (!show_lines and !show_words and !show_bytes) {
        show_lines = true;
        show_words = true;
        show_bytes = true;
    }
    if (first == args.len) {
        show(count(0, "-") orelse return 1, null);
        return 0;
    }
    var status: u8 = 0;
    var total: Counts = .{};
    var files: usize = 0;
    for (args[first..]) |a| {
        const name = u.span(a);
        const fd = u.open(a, u.O.RDONLY, 0);
        if (u.isErr(fd)) {
            u.complain("wc", name, fd);
            status = 1;
            continue;
        }
        defer u.close(fd);
        const c = count(fd, name) orelse {
            status = 1;
            continue;
        };
        show(c, name);
        total.lines += c.lines;
        total.words += c.words;
        total.bytes += c.bytes;
        files += 1;
    }
    if (files > 1) show(total, "total");
    return status;
}
