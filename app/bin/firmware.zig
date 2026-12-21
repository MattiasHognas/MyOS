//! `firmware`: the device firmware of the hardware this machine has,
//! fetched from upstream linux-firmware, as Debian's installer installs
//! the firmware packages of the devices it finds.
//!
//!   firmware [list]          the table's packages, which devices here
//!                            each is for, and whether its files are in
//!                            place
//!   firmware fetch           the files of every package a device here
//!                            is for, fetched where they are not in place
//!
//! The devices are the PCI devices of `/sys/bus/pci/devices` (their
//! `vendor`, `device` and `class`). The table is the one built into the
//! program (`app/firmware.list`): each package's devices, its
//! files with their SHA-256 at a pinned commit of linux-firmware, and the
//! licence they are given under, which goes beside them; the files come
//! over https from git.kernel.org, or from GitLab's official mirror where
//! that fails, by MyOS's own fetcher (`app/http_get.zig`), checked
//! against the CA bundle (`/etc/ssl/certs/ca-certificates.crt`, or the
//! one `SSL_CERT_FILE` names). How each file is fetched and checked, and
//! why nothing is left of one that fails, is in `app/firmware.zig`.
//!
//! They go to `/usr/lib/firmware/updates`, which Linux's drivers read
//! before `/usr/lib/firmware`, and which is MyOS's own: on the state
//! volume, the same directory under every userland
//! (`src/kernel/fs/sysdisk.zig`), kept when a userland is removed.
//! Fetching needs user 0. Where MyOS runs from memory (from its ISO) it
//! is refused: nothing written there outlasts the machine's run.
//!
//! For tests and trying it elsewhere: `--table FILE` another table,
//! `--device VVVV:DDDD[:CCSS]` (as often as wanted) the devices in place
//! of the machine's, `--root DIR` another directory for the files.
//!
//! Exit status: 0 when every file wanted is in place (or none is
//! wanted), 1 when one could not be fetched (said why; what was fetched
//! stays, and a second run fetches the rest), 2 for wrong arguments.

const std = @import("std");
const linux = std.os.linux;
const u = @import("util");
const http = @import("http_get");
const text = @import("net_text");
const fw = @import("firmware");

const NAME = "firmware";
const USAGE =
    "usage: firmware [list] [--table FILE] [--device VVVV:DDDD[:CCSS]]... [--root DIR]\n" ++
    "       firmware fetch [--table FILE] [--device VVVV:DDDD[:CCSS]]... [--root DIR]\n";
const TABLE = @embedFile("firmware_list");
const PCI_DEVICES = "/sys/bus/pci/devices";
const TABLE_MAX = 64 * 1024;
const MAX_DEVICES = 64;

// Not on the stack: the client's buffers are 100 KiB.
var client: http.Client = .{};
var table: fw.Table = .{};
var table_buf: [TABLE_MAX]u8 = undefined;

/// A device found, with its slot's name (empty for one given on the
/// command line).
const Found = struct { dev: fw.Device, slot: [16]u8 = undefined, slot_len: usize = 0 };
var found: [MAX_DEVICES]Found = undefined;
var ids: [MAX_DEVICES]fw.Device = undefined;
var n_found: usize = 0;

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    for (init.environ.block.slice) |entry| {
        const e = u.span(entry orelse continue);
        if (std.mem.startsWith(u8, e, "SSL_CERT_FILE=") and e.len > "SSL_CERT_FILE=".len) client.ca_file = entry.? + "SSL_CERT_FILE=".len;
    }
    var fetching = false;
    var table_path: ?[*:0]const u8 = null;
    var root: ?[*:0]const u8 = null;
    var given = false;
    var i: usize = 1;
    if (argv.len > 1) {
        const first = u.span(argv[1]);
        if (u.eql(first, "fetch")) {
            fetching = true;
            i = 2;
        } else if (u.eql(first, "list")) i = 2;
    }
    while (i < argv.len) : (i += 2) {
        const a = u.span(argv[i]);
        if (i + 1 == argv.len) return usage();
        if (u.eql(a, "--table")) {
            table_path = argv[i + 1];
        } else if (u.eql(a, "--root")) {
            root = argv[i + 1];
        } else if (u.eql(a, "--device")) {
            const d = fw.parseDevice(u.span(argv[i + 1])) orelse {
                u.print(2, NAME ++ ": --device {s}: not VVVV:DDDD or VVVV:DDDD:CCSS (hexadecimal)\n", .{u.span(argv[i + 1])});
                return 2;
            };
            if (n_found == MAX_DEVICES) return usage();
            found[n_found] = .{ .dev = d };
            n_found += 1;
            given = true;
        } else return usage();
    }
    const table_text = if (table_path) |p| readFile(p) orelse return 1 else TABLE;
    fw.parse(table_text, &table) catch |e| {
        u.print(2, NAME ++ ": {s}, line {d}: {s}\n", .{ if (table_path) |p| u.span(p) else "the built-in table", table.bad_line, switch (e) {
            error.BadLine => "not a line of a table",
            error.TooMany => "more than a table holds",
            error.Incomplete => "a commit, a source, or a package's match or file is missing",
        } });
        return 1;
    };
    if (!given) scanDevices();
    for (found[0..n_found], 0..) |f, k| ids[k] = f.dev;
    if (!fetching) return list(root orelse fw.DIR);
    return fetch(root);
}

fn usage() u8 {
    u.print(2, USAGE, .{});
    return 2;
}

/// The PCI devices of `/sys/bus/pci/devices`.
fn scanDevices() void {
    const dir = u.open(PCI_DEVICES, u.O.RDONLY | u.O.DIRECTORY | u.O.CLOEXEC, 0);
    if (u.isErr(dir)) return;
    defer u.close(dir);
    var buf: [4096]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(@intCast(dir), &buf, buf.len);
        if (u.isErr(n) or n == 0) return;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, buf[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(buf[at + 19 .. at + reclen], 0);
            at += reclen;
            if (name.len == 0 or name[0] == '.' or name.len > 16) continue;
            const d = readDevice(name) orelse continue;
            if (n_found == MAX_DEVICES) return;
            found[n_found] = .{ .dev = d, .slot_len = name.len };
            @memcpy(found[n_found].slot[0..name.len], name);
            n_found += 1;
        }
    }
}

fn readDevice(slot: []const u8) ?fw.Device {
    var v: [16]u8 = undefined;
    var d: [16]u8 = undefined;
    var c: [16]u8 = undefined;
    const vendor = attribute(slot, "vendor", &v) orelse return null;
    const device = attribute(slot, "device", &d) orelse return null;
    const class = attribute(slot, "class", &c) orelse return null;
    return fw.deviceOf(vendor, device, class);
}

fn attribute(slot: []const u8, comptime name: []const u8, buf: []u8) ?[]const u8 {
    var path_buf: [96]u8 = undefined;
    const path = u.bufZ(&path_buf, PCI_DEVICES ++ "/{s}/" ++ name, .{slot}) catch return null;
    const fd = u.open(path, u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) return null;
    defer u.close(fd);
    const n = u.read(fd, buf);
    if (u.isErr(n)) return null;
    return buf[0..n];
}

fn readFile(path: [*:0]const u8) ?[]const u8 {
    const fd = u.open(path, u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) {
        u.complain(NAME, u.span(path), fd);
        return null;
    }
    defer u.close(fd);
    var have: usize = 0;
    while (have < table_buf.len) {
        const n = u.read(fd, table_buf[have..]);
        if (u.isErr(n)) {
            if (u.errnoOf(n) == 4) continue;
            u.complain(NAME, u.span(path), n);
            return null;
        }
        if (n == 0) return table_buf[0..have];
        have += n;
    }
    u.print(2, NAME ++ ": {s}: longer than {d} bytes\n", .{ u.span(path), TABLE_MAX });
    return null;
}

/// The devices of `found` the package `p` is for, said after `prefix`.
fn sayDevices(out: *u.Out, p: fw.Package) void {
    var first = true;
    for (found[0..n_found]) |f| {
        for (table.matchesOf(p)) |m| if (m.matches(f.dev)) {
            out.print("{s}{s}{s}{x:0>4}:{x:0>4}{s}", .{
                if (first) "" else ", ",
                f.slot[0..f.slot_len],
                if (f.slot_len == 0) "" else " (",
                f.dev.vendor,
                f.dev.device,
                if (f.slot_len == 0) "" else ")",
            });
            first = false;
            break;
        };
    }
}

fn list(root: [*:0]const u8) u8 {
    var out: u.Out = .{ .fd = 1 };
    defer out.flush();
    const dir: i32 = blk: {
        const rc = u.open(root, u.O.RDONLY | u.O.DIRECTORY | u.O.CLOEXEC, 0);
        break :blk if (u.isErr(rc)) -1 else @intCast(rc);
    };
    defer if (dir >= 0) u.close(@intCast(dir));
    for (table.packageList()) |p| {
        out.print("{s}: ", .{p.name});
        if (table.wanted(p, ids[0..n_found])) {
            out.write("for ");
            sayDevices(&out, p);
            out.write("\n");
        } else out.write("no device here\n");
        for (table.filesOf(p)) |f| {
            const here = dir >= 0 and fw.isRight(dir, f);
            out.print("  {s}{s}: {s}\n", .{ f.dest, if (f.licence) " (licence)" else "", if (here) "in place" else "not in place" });
        }
    }
    return 0;
}

/// A failure of one source, said before the next is tried.
fn sayFailure(_: ?*anyopaque, url: []const u8, f: fw.Failure) void {
    switch (f) {
        .none => {},
        .fetch => |e| {
            if (e.err == error.Status) {
                u.print(2, NAME ++ ": {s}: the server answers {d}\n", .{ url, e.status });
            } else u.print(2, NAME ++ ": {s}: {s}{s}\n", .{ url, fw.describe(e.err), detail(e.err) });
        },
        .wrong => |sum| u.print(2, NAME ++ ": {s}: its SHA-256 is {s}, not the table's; refused\n", .{ url, &std.fmt.bytesToHex(sum, .lower) }),
        .too_long => u.print(2, NAME ++ ": {s}: longer than {d} MiB; refused\n", .{ url, fw.FILE_MAX >> 20 }),
        .local => |e| u.print(2, NAME ++ ": {s}: it could not be written: {s}\n", .{ url, u.message(e) }),
    }
}

var detail_buf: [256]u8 = undefined;

fn detail(e: http.Error) []const u8 {
    return switch (e) {
        error.Untrusted, error.Tls => if (client.tls_error.len == 0) "" else std.fmt.bufPrint(&detail_buf, " ({s})", .{client.tls_error}) catch "",
        error.NoBundle => std.fmt.bufPrint(&detail_buf, " ({s})", .{u.span(client.ca_file)}) catch "",
        else => "",
    };
}

fn fetch(root_arg: ?[*:0]const u8) u8 {
    if (linux.geteuid() != 0) {
        u.print(2, NAME ++ ": fetching firmware needs user 0 (root)\n", .{});
        return 1;
    }
    if (root_arg == null and !u.rootKept()) {
        u.print(2, NAME ++ ": MyOS runs from memory here (its ISO): the firmware would be gone at the next start. Install MyOS onto a disk (myos-install) and fetch it there. Nothing was done.\n", .{});
        return 1;
    }
    var wanted: usize = 0;
    for (table.packageList()) |p| {
        if (table.wanted(p, ids[0..n_found])) wanted += 1;
    }
    if (wanted == 0) {
        u.print(1, NAME ++ ": no device here needs firmware of the table\n", .{});
        return 0;
    }
    const root = root_arg orelse fw.DIR;
    if (root_arg == null and !madePath(fw.DIR)) return 1;
    const dir_rc = u.open(root, u.O.RDONLY | u.O.DIRECTORY | u.O.CLOEXEC, 0);
    if (u.isErr(dir_rc)) {
        u.complain(NAME, u.span(root), dir_rc);
        return 1;
    }
    const dir: i32 = @intCast(dir_rc);
    defer u.close(@intCast(dir));
    // One fetch into the directory at a time: they share its temporary file.
    const locked = linux.flock(dir, 2 | 4); // LOCK_EX | LOCK_NB
    if (linux.errno(locked) == .AGAIN) {
        u.print(2, NAME ++ ": another fetch works in {s}\n", .{u.span(root)});
        return 1;
    }
    var fetcher: fw.Fetcher(http.Client) = .{ .getter = &client, .dir = dir, .table = &table, .on_failure = sayFailure };
    var fetched: usize = 0;
    var kept: usize = 0;
    var failed: usize = 0;
    for (table.packageList()) |p| {
        if (!table.wanted(p, ids[0..n_found])) continue;
        {
            var out: u.Out = .{ .fd = 1 };
            out.print(NAME ++ ": {s} for ", .{p.name});
            sayDevices(&out, p);
            out.write("\n");
            out.flush();
        }
        for (table.filesOf(p)) |f| {
            switch (fetcher.fetch(f)) {
                .kept => {
                    kept += 1;
                    u.print(1, NAME ++ ": {s} is in place\n", .{f.dest});
                },
                .fetched => {
                    fetched += 1;
                    const host = if (text.parseUrl(fetcher.url)) |url| url.authority else |_| fetcher.url;
                    u.print(1, NAME ++ ": fetched {s} from {s}\n", .{ f.dest, host });
                },
                .failed => {
                    failed += 1;
                    u.print(2, NAME ++ ": {s}: no source gave it as the table says; nothing of it is left\n", .{f.dest});
                },
            }
        }
    }
    u.print(1, NAME ++ ": fetched {d}, in place already {d}, not fetched {d} (in {s})\n", .{ fetched, kept, failed, u.span(root) });
    return if (failed == 0) 0 else 1;
}

/// Every directory of the absolute `path`, made where it is not there.
fn madePath(path: []const u8) bool {
    var buf: [256]u8 = undefined;
    var at: usize = 1;
    while (at <= path.len) {
        const end = std.mem.indexOfScalarPos(u8, path, at, '/') orelse path.len;
        const part = u.bufZ(&buf, "{s}", .{path[0..end]}) catch return false;
        const rc = linux.mkdir(part, 0o755);
        if (linux.errno(rc) != .SUCCESS and linux.errno(rc) != .EXIST) {
            u.complain(NAME, path[0..end], rc);
            return false;
        }
        at = end + 1;
    }
    return true;
}
