//! `userland-list [--comment TEXT]... [--needed-by WANTED] ARCHIVE PACKAGES
//! NAMES`: the list `userland install debian` fetches by, on standard
//! output, for the image to carry (`app/userlands/debian.list`; `list.zig`
//! says what is in it).
//!
//! - ARCHIVE: the archive at the seed's snapshot,
//!   `http://snapshot.debian.org/archive/debian/<SNAPSHOT>/`, written into
//!   the list as where to fetch from.
//! - PACKAGES: that archive's `dists/<suite>/main/binary-amd64/Packages`,
//!   or `Packages.xz` as the archive has it (decompressed here).
//! - NAMES: `<name> <version>` lines, as `tools/seed/packages.txt`.
//! - `--comment TEXT`: a line for the list's head, as many as given.
//! - `--needed-by WANTED`: another list instead, of the same form: the
//!   packages the names in the file WANTED (`#` lines are comments) need
//!   beyond those of NAMES, themselves included, which is what `apt-get
//!   install --no-install-recommends` of them fetches into a tree that
//!   has NAMES (`list.needed` says how it is found). It is the list of
//!   the archive CI's `apt` is served (`tools/archive/packages.list`).
//!
//! Exits with 1, naming them, if a package of NAMES is not in PACKAGES at
//! its version, or one that WANTED needs is in nothing of PACKAGES; 2 for
//! wrong arguments.

const std = @import("std");
const linux = std.os.linux;
const list = @import("list.zig");

const gpa = std.heap.page_allocator;

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "userland-list: " ++ fmt ++ "\n", args) catch return;
    _ = linux.write(2, line.ptr, line.len);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    var comments: std.ArrayList([]const u8) = .empty;
    var needed_by: ?[]const u8 = null;
    var plain: [3][]const u8 = undefined;
    var n: usize = 0;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = std.mem.span(argv[i]);
        if (std.mem.eql(u8, a, "--comment") and i + 1 < argv.len) {
            comments.append(gpa, std.mem.span(argv[i + 1])) catch return 1;
            i += 1;
        } else if (std.mem.eql(u8, a, "--needed-by") and i + 1 < argv.len) {
            needed_by = std.mem.span(argv[i + 1]);
            i += 1;
        } else if (n < plain.len and !std.mem.startsWith(u8, a, "--")) {
            plain[n] = a;
            n += 1;
        } else n = plain.len + 1;
    }
    if (n != plain.len) {
        say("usage: userland-list [--comment TEXT]... [--needed-by WANTED] ARCHIVE PACKAGES NAMES", .{});
        return 2;
    }
    const packages = readFile(plain[1]) orelse return 1;
    const index = if (std.mem.startsWith(u8, packages, "\xFD7zXZ\x00")) unxz(packages) orelse return 1 else packages;
    var names = readFile(plain[2]) orelse return 1;

    var missing: std.ArrayList([]const u8) = .empty;
    if (needed_by) |path| {
        const file = readFile(path) orelse return 1;
        // The names alone, without the file's comment lines.
        var wanted: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, file, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            wanted.appendSlice(gpa, line) catch return 1;
            wanted.append(gpa, '\n') catch return 1;
        }
        names = list.needed(gpa, index, names, wanted.items, &missing) catch |e| {
            if (e == error.Missing) {
                for (missing.items) |m| say("{s}: nothing in {s} has that name or provides it", .{ m, plain[1] });
            } else say("{s}", .{@errorName(e)});
            return 1;
        };
    }

    var out: std.Io.Writer.Allocating = .init(gpa);
    list.write(&out.writer, plain[0], comments.items, index, names, &missing, gpa) catch |e| {
        if (e == error.Missing) {
            for (missing.items) |m| say("{s}: not in {s} at the version {s} names", .{ m, plain[1], plain[2] });
        } else say("{s}", .{@errorName(e)});
        return 1;
    };
    const bytes = out.written();
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = linux.write(1, bytes[done..].ptr, bytes.len - done);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS or rc == 0) return 1;
        done += rc;
    }
    return 0;
}

fn readFile(path: []const u8) ?[]const u8 {
    var zbuf: [4096]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0) catch return null;
    const rc = linux.open(z, .{ .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) {
        say("{s}: {s}", .{ path, @tagName(linux.errno(rc)) });
        return null;
    }
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var data: std.ArrayList(u8) = .empty;
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const got = linux.read(fd, &buf, buf.len);
        if (linux.errno(got) == .INTR) continue;
        if (linux.errno(got) != .SUCCESS) {
            say("{s}: {s}", .{ path, @tagName(linux.errno(got)) });
            return null;
        }
        if (got == 0) return data.items;
        data.appendSlice(gpa, buf[0..got]) catch return null;
    }
}

fn unxz(bytes: []const u8) ?[]const u8 {
    var in: std.Io.Reader = .fixed(bytes);
    var d = std.compress.xz.Decompress.init(&in, gpa, &.{}) catch {
        say("PACKAGES: not an xz stream", .{});
        return null;
    };
    var out: std.Io.Writer.Allocating = .init(gpa);
    _ = d.reader.streamRemaining(&out.writer) catch {
        say("PACKAGES: its xz stream is damaged", .{});
        return null;
    };
    return out.written();
}
