//! `seed-debs SEED OUTDIR [ARCHIVE]`: the packages of the seed (a tar
//! archive of Debian's first tree, `zig-out/seed/seed.tar`) as `.deb`
//! files in OUTDIR, made from the tree and `dpkg`'s database in it
//! (`debs.zig` says how, and what they are and are not), with the list
//! `userland install debian --list` takes for them, `OUTDIR/seed.list`
//! (`app/deb.zig`), whose `archive` line is ARCHIVE (default
//! `http://archive.invalid/`: the scenario gives the host's with
//! `--archive`).
//!
//! For the QEMU scenario `userland` (`scripts/test-qemu.sh`), which
//! serves OUTDIR to the machine under test in place of Debian's archive.
//! Nothing it makes is published or kept.
//!
//! Exits with 1 if the seed cannot be read or a file not written; 2 for
//! wrong arguments.

const std = @import("std");
const linux = std.os.linux;
const debs = @import("debs.zig");

var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
const gpa = arena_state.allocator();

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "seed-debs: " ++ fmt ++ "\n", args) catch return;
    _ = linux.write(2, line.ptr, line.len);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    if (argv.len != 3 and argv.len != 4) {
        say("usage: seed-debs SEED OUTDIR [ARCHIVE]", .{});
        return 2;
    }
    const out_dir = std.mem.span(argv[2]);
    const archive: []const u8 = if (argv.len == 4) std.mem.span(argv[3]) else "http://archive.invalid/";
    const tar = mapFile(argv[1]) orelse return 1;
    const seed = debs.readSeed(gpa, tar) catch |e| {
        say("{s}: {s}", .{ std.mem.span(argv[1]), @errorName(e) });
        return 1;
    };
    const status = debs.statusOf(&seed) catch {
        say("{s}: no var/lib/dpkg/status in it: not an installed Debian tree", .{std.mem.span(argv[1])});
        return 1;
    };
    const packages = debs.packages(gpa, status) catch return 1;
    if (packages.len == 0) {
        say("{s}: its dpkg database has no installed package", .{std.mem.span(argv[1])});
        return 1;
    }

    var list: std.ArrayList(u8) = .empty;
    list.print(gpa, "# The seed's packages, made into .deb files again from its tree\n# (tools/seed-debs): for the QEMU scenario userland.\narchive {s}\n", .{archive}) catch return 1;
    var bytes: u64 = 0;
    var left_out: usize = 0;
    for (packages) |p| {
        const deb = debs.makeDeb(gpa, &seed, p, &left_out) catch |e| {
            say("{s}: {s}", .{ p.name, @errorName(e) });
            return 1;
        };
        const file = p.fileName(gpa) catch return 1;
        if (!writeFile(out_dir, file, deb)) return 1;
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(deb, &sum, .{});
        list.print(gpa, "{s} {s} {d} {s} pool/{s}\n", .{ p.name, p.version, deb.len, &std.fmt.bytesToHex(sum, .lower), file }) catch return 1;
        bytes += deb.len;
    }
    if (!writeFile(out_dir, "seed.list", list.items)) return 1;
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "seed-debs: {d} packages, {d} KiB, in {s}; {d} names of their lists are not in the seed (left out when it was made)\n", .{ packages.len, bytes >> 10, out_dir, left_out }) catch return 0;
    _ = linux.write(1, line.ptr, line.len);
    return 0;
}

fn mapFile(path: [*:0]const u8) ?[]const u8 {
    const rc = linux.open(path, .{ .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) {
        say("{s}: {s}", .{ std.mem.span(path), @tagName(linux.errno(rc)) });
        return null;
    }
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    const end = linux.lseek(fd, 0, linux.SEEK.END);
    if (linux.errno(end) != .SUCCESS or end == 0) {
        say("{s}: empty, or not a file", .{std.mem.span(path)});
        return null;
    }
    const mapped = linux.mmap(null, end, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    if (linux.errno(mapped) != .SUCCESS) {
        say("{s}: {s}", .{ std.mem.span(path), @tagName(linux.errno(mapped)) });
        return null;
    }
    return @as([*]const u8, @ptrFromInt(mapped))[0..end];
}

fn writeFile(dir: []const u8, name: []const u8, bytes: []const u8) bool {
    var zbuf: [4096]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&zbuf, "{s}/{s}", .{ dir, name }, 0) catch return false;
    const rc = linux.open(z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(rc) != .SUCCESS) {
        say("{s}: {s}", .{ z, @tagName(linux.errno(rc)) });
        return false;
    }
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var done: usize = 0;
    while (done < bytes.len) {
        const n = linux.write(fd, bytes[done..].ptr, bytes.len - done);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) {
            say("{s}: {s}", .{ z, @tagName(linux.errno(n)) });
            return false;
        }
        done += n;
    }
    return true;
}
