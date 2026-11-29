//! `head [-n count] [file...]`: the first lines of each file (10 unless
//! told), or of standard input.

const std = @import("std");
const u = @import("util");

var buf: [4096]u8 = undefined;

/// Copy the first `lines` lines of `fd` to standard output; false (after
/// saying why) if it cannot be read.
fn head(fd: usize, name: []const u8, lines: u64) bool {
    var left = lines;
    var out: u.Out = .{ .fd = 1 };
    defer out.flush();
    while (left > 0) {
        const n = u.read(fd, &buf);
        if (u.isErr(n)) {
            if (u.errnoOf(n) == 4) continue; // EINTR
            u.complain("head", name, n);
            return false;
        }
        if (n == 0) break;
        // Up to and with the last newline that is wanted.
        var end: usize = 0;
        while (end < n and left > 0) : (end += 1) {
            if (buf[end] == '\n') left -= 1;
        }
        out.write(buf[0..end]);
    }
    return true;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const args = init.args.vector;
    var lines: u64 = 10;
    var first: usize = 1;
    if (args.len > 2 and u.eql(u.span(args[1]), "-n")) {
        const text = u.span(args[2]);
        lines = std.fmt.parseInt(u64, text, 10) catch {
            u.print(2, "head: invalid number of lines: '{s}'\n", .{text});
            return 1;
        };
        first = 3;
    }
    if (first == args.len) return if (head(0, "-", lines)) 0 else 1;
    var status: u8 = 0;
    for (args[first..], 0..) |a, i| {
        const name = u.span(a);
        const fd = u.open(a, u.O.RDONLY, 0);
        if (u.isErr(fd)) {
            u.print(2, "head: cannot open '{s}' for reading: {s}\n", .{ name, u.message(u.errnoOf(fd)) });
            status = 1;
            continue;
        }
        defer u.close(fd);
        if (args.len - first > 1) u.print(1, "{s}==> {s} <==\n", .{ if (i > 0) "\n" else "", name });
        if (!head(fd, name, lines)) status = 1;
    }
    return status;
}
