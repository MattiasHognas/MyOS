//! Turn wireless-regdb's `db.txt` into the table of countries the kernel
//! builds in (`src/kernel/net/regdom.zig` imports it as `regdb`): what
//! `zig build` runs, `regdb <db.txt> <out.zig>`.
//!
//! `db.txt` beside this file is wireless-regdb's release 2026.09.03 as
//! it was published (https://www.kernel.org/pub/software/network/
//! wireless-regdb/wireless-regdb-2026.09.03.tar.xz, SHA-256
//! b22e0901227b820cd1c280abe681a15b773a5103a5e10dc442e94ebb34cbf58d, as
//! the release's `sha256sums.asc` says), under its ISC licence
//! (`LICENSE` beside it). The file's own SHA-256 is checked here, so the
//! table is never made from a copy changed by hand: a new release is
//! taken by replacing the file and `DB_SHA256` together.
//!
//! Linux only, with the system calls themselves, as `tools/mkgpt`.

const std = @import("std");
const linux = std.os.linux;
const parse = @import("parse.zig");

pub const DB_SHA256 = "b71c815bd90c284131a27ab5af6fb4951b3580dc8af83345f31fcd34c5cd0581";

fn ok(rc: usize) ?usize {
    return if (@as(isize, @bitCast(rc)) < 0 and @as(isize, @bitCast(rc)) > -4096) null else rc;
}

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "regdb: " ++ fmt ++ "\n", args) catch return;
    _ = linux.write(2, line.ptr, line.len);
}

var text: [256 * 1024]u8 = undefined;
var out: [512 * 1024]u8 = undefined;
var countries: [400]parse.Country = undefined;
var rules: [4000]parse.Rule = undefined;

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    if (argv.len != 3) {
        say("usage: regdb <db.txt> <out.zig>", .{});
        return 2;
    }
    const in_fd: i32 = @intCast(ok(linux.open(std.mem.span(argv[1]), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0)) orelse {
        say("cannot open {s}", .{argv[1]});
        return 3;
    });
    var len: usize = 0;
    while (true) {
        if (len == text.len) {
            say("{s} is too long", .{argv[1]});
            return 3;
        }
        const n = ok(linux.read(in_fd, text[len..].ptr, text.len - len)) orelse return 3;
        if (n == 0) break;
        len += n;
    }
    _ = linux.close(in_fd);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text[0..len], &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &hex, DB_SHA256)) {
        say("{s}: SHA-256 {s}, not the pinned release's {s}", .{ argv[1], &hex, DB_SHA256 });
        return 4;
    }

    var line: usize = 0;
    const got = parse.parse(text[0..len], &countries, &rules, &line) catch |e| {
        say("{s}:{d}: {s}", .{ argv[1], line, @errorName(e) });
        return 5;
    };
    var w: std.Io.Writer = .fixed(&out);
    parse.writeTable(&w, countries[0..got.countries], rules[0..got.rules],
        \\//! Made by `tools/regdb` from wireless-regdb's db.txt (release
        \\//! 2026.09.03): do not edit.
    ) catch {
        say("the table is too long", .{});
        return 5;
    };

    const out_fd: i32 = @intCast(ok(linux.open(std.mem.span(argv[2]), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644)) orelse {
        say("cannot make {s}", .{argv[2]});
        return 3;
    });
    defer _ = linux.close(out_fd);
    var done: usize = 0;
    while (done < w.end) done += ok(linux.write(out_fd, out[done..w.end].ptr, w.end - done)) orelse return 3;
    return 0;
}
