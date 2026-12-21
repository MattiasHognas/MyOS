//! Every PCI device the scan found, in `/sys` as Linux's sysfs lays it
//! out (`drivers/pci/pci-sysfs.c`): its directory
//! `/sys/devices/pci0000:00/<slot>` with `vendor`, `device`, `class`,
//! `revision`, `subsystem_vendor`, `subsystem_device` and `uevent`, the
//! link `subsystem` to the bus and, where a driver program runs for it,
//! `driver` to the driver's directory; the link
//! `/sys/bus/pci/devices/<slot>` to the device's directory; and
//! `/sys/bus/pci/drivers/<name>/<slot>` back to it. What `lspci` and an
//! installer that looks for hardware (MyOS's `firmware`) read.
//!
//! Only what this core is given: the kernel's side (`fs/sysfs.zig`) asks
//! the display card's and the served DRM nodes' layouts first, which
//! keep theirs for their own devices, and leaves out of a listing here
//! what they list. Imports nothing of the kernel's, so the host's tests
//! lay out devices of their own (`tests/host/pci_sysfs_test.zig`).

const std = @import("std");

/// The most devices: as many as the scan keeps (`drivers/pci.zig`).
pub const MAX_DEVS = 64;
/// The longest driver name kept.
pub const NAME_MAX = 24;

/// What `/sys` says of one device.
pub const Ids = struct {
    vendor: u16,
    device: u16,
    /// Class, subclass and programming interface, as Linux's `class`.
    class: u32,
    revision: u8,
    subsystem_vendor: u16 = 0,
    subsystem_device: u16 = 0,
};

/// A device: its ids, its slot's name (`0000:01:00.0`) and the paths and
/// link targets made from it, kept so a link's target is memory that
/// stays.
pub const Dev = struct {
    ids: Ids,
    slot: [12]u8 = undefined,
    dir_buf: [40]u8 = undefined,
    dir_len: usize = 0,
    bus_link_buf: [48]u8 = undefined,
    bus_link_len: usize = 0,
    driver: [NAME_MAX]u8 = undefined,
    driver_len: usize = 0,
    driver_link_buf: [48]u8 = undefined,
    driver_link_len: usize = 0,
    back_link_buf: [56]u8 = undefined,
    back_link_len: usize = 0,

    /// The device at `bus`:`dev`.`func` of segment 0 with `ids`.
    pub fn make(bus: u8, dev: u8, func: u8, ids: Ids) Dev {
        var d: Dev = .{ .ids = ids };
        _ = std.fmt.bufPrint(&d.slot, "0000:{x:0>2}:{x:0>2}.{x}", .{ bus, dev, func }) catch unreachable;
        d.dir_len = (std.fmt.bufPrint(&d.dir_buf, DEVICES ++ "/{s}", .{&d.slot}) catch unreachable).len;
        d.bus_link_len = (std.fmt.bufPrint(&d.bus_link_buf, "../../../devices/pci0000:00/{s}", .{&d.slot}) catch unreachable).len;
        d.back_link_len = (std.fmt.bufPrint(&d.back_link_buf, "../../../../devices/pci0000:00/{s}", .{&d.slot}) catch unreachable).len;
        return d;
    }

    /// The driver that runs for it: a driver program's name. A name
    /// longer than `NAME_MAX`, or with a `/`, is not kept.
    pub fn setDriver(d: *Dev, name: []const u8) void {
        if (name.len == 0 or name.len > NAME_MAX or std.mem.indexOfScalar(u8, name, '/') != null) return;
        @memcpy(d.driver[0..name.len], name);
        d.driver_len = name.len;
        d.driver_link_len = (std.fmt.bufPrint(&d.driver_link_buf, "../../../bus/pci/drivers/{s}", .{name}) catch unreachable).len;
    }

    pub fn dir(d: *const Dev) []const u8 {
        return d.dir_buf[0..d.dir_len];
    }
    pub fn driverName(d: *const Dev) ?[]const u8 {
        return if (d.driver_len == 0) null else d.driver[0..d.driver_len];
    }
};

pub const DEVICES = "/sys/devices/pci0000:00";
const BUS = "/sys/bus/pci";
const BUS_DEVICES = BUS ++ "/devices";
const BUS_DRIVERS = BUS ++ "/drivers";
const TO_BUS = "../../../bus/pci";

/// A device's files, by their number in a file's argument.
pub const File = enum(u3) {
    vendor,
    device,
    class,
    revision,
    subsystem_vendor,
    subsystem_device,
    uevent,
};

/// The files in a listing's order, with their names.
const files = [_]struct { []const u8, File }{
    .{ "class", .class },
    .{ "device", .device },
    .{ "revision", .revision },
    .{ "subsystem_device", .subsystem_device },
    .{ "subsystem_vendor", .subsystem_vendor },
    .{ "uevent", .uevent },
    .{ "vendor", .vendor },
};

/// A file's argument: the device's place and the file. Two of the
/// kernel's file kinds share them (`group`), four files each, so a
/// device's place fits in six bits.
pub fn argOf(index: usize, f: File) struct { group: u1, arg: u8 } {
    const v: u3 = @backingInt(f);
    return .{ .group = @intCast(v >> 2), .arg = @intCast(index << 2 | (v & 3)) };
}

/// The device's place and the file of an argument of `group`.
pub fn fileOf(group: u1, arg: u8) ?struct { index: usize, file: File } {
    const v: u3 = @intCast(@as(u3, group) << 2 | (arg & 3));
    if (v > @backingInt(File.uevent)) return null;
    return .{ .index = arg >> 2, .file = @fromBackingInt(v) };
}

pub const Node = union(enum) {
    directory,
    file: struct { group: u1, arg: u8 },
    /// The link's target: memory of the device's, which stays.
    link: []const u8,
};

/// What the absolute, normalized `path` is among `devs`' entries: null
/// if it is none of theirs (the caller looks elsewhere),
/// `error.NotFound` in a device's directory naming nothing.
pub fn find(devs: []const Dev, path: []const u8) error{NotFound}!?Node {
    if (devs.len == 0) return null;
    if (same(path, DEVICES) or same(path, BUS) or same(path, BUS_DEVICES) or same(path, BUS_DRIVERS)) return .directory;
    for (devs, 0..) |*d, i| {
        if (in(path, BUS_DEVICES ++ "/", &d.slot)) return .{ .link = d.bus_link_buf[0..d.bus_link_len] };
        if (d.driverName()) |name| {
            if (in(path, BUS_DRIVERS ++ "/", name)) return .directory;
            if (begins(path, BUS_DRIVERS ++ "/") and path.len == BUS_DRIVERS.len + 1 + name.len + 1 + d.slot.len and
                same(path[BUS_DRIVERS.len + 1 ..][0..name.len], name) and path[BUS_DRIVERS.len + 1 + name.len] == '/' and
                same(path[path.len - d.slot.len ..], &d.slot))
                return .{ .link = d.back_link_buf[0..d.back_link_len] };
        }
        const dir = d.dir();
        if (same(path, dir)) return .directory;
        if (!begins(path, dir) or path.len == dir.len or path[dir.len] != '/') continue;
        const rest = path[dir.len + 1 ..];
        for (files) |f| if (same(rest, f[0])) {
            const a = argOf(i, f[1]);
            return .{ .file = .{ .group = a.group, .arg = a.arg } };
        };
        if (same(rest, "subsystem")) return .{ .link = TO_BUS };
        if (same(rest, "driver")) if (d.driver_len != 0) return .{ .link = d.driver_link_buf[0..d.driver_link_len] };
        return error.NotFound;
    }
    // A driver's directory that names no device of its.
    if (begins(path, BUS_DRIVERS ++ "/")) {
        for (devs) |*d| if (d.driverName()) |name| {
            const rest = path[BUS_DRIVERS.len + 1 ..];
            if (begins(rest, name) and rest.len > name.len and rest[name.len] == '/') return error.NotFound;
        };
    }
    return null;
}

/// An entry of a listing: its name (memory of the device's, or the
/// program's) and kind.
pub const Entry = struct {
    name: []const u8,
    kind: enum { directory, file, link },
};

/// The entry at `at.*` of the directory `dir` among `devs`' entries,
/// with `at` moved past it; null after the last.
pub fn next(devs: []const Dev, dir: []const u8, at: *u64) ?Entry {
    while (true) {
        const e = entryAt(devs, dir, at.*) orelse return null;
        at.* += 1;
        if (e.name.len != 0) return e;
    }
}

/// The `k`th entry of `dir`; one with an empty name stands for an entry
/// that is left out (a driver listed already), and null is the end.
fn entryAt(devs: []const Dev, dir: []const u8, k: u64) ?Entry {
    if (devs.len == 0) return null;
    if (same(dir, "/sys/devices")) return if (k == 0) .{ .name = "pci0000:00", .kind = .directory } else null;
    if (same(dir, "/sys/bus")) return if (k == 0) .{ .name = "pci", .kind = .directory } else null;
    if (same(dir, BUS)) return switch (k) {
        0 => .{ .name = "devices", .kind = .directory },
        1 => .{ .name = "drivers", .kind = .directory },
        else => null,
    };
    if (same(dir, DEVICES)) return if (k < devs.len) .{ .name = &devs[@intCast(k)].slot, .kind = .directory } else null;
    if (same(dir, BUS_DEVICES)) return if (k < devs.len) .{ .name = &devs[@intCast(k)].slot, .kind = .link } else null;
    if (same(dir, BUS_DRIVERS)) {
        if (k >= devs.len) return null;
        const d = &devs[@intCast(k)];
        const name = d.driverName() orelse return .{ .name = "", .kind = .directory };
        // Each driver once: at its first device.
        for (devs[0..@intCast(k)]) |*e| if (e.driverName()) |other| if (same(other, name)) return .{ .name = "", .kind = .directory };
        return .{ .name = name, .kind = .directory };
    }
    if (begins(dir, BUS_DRIVERS ++ "/")) {
        const name = dir[BUS_DRIVERS.len + 1 ..];
        if (k >= devs.len) return null;
        const d = &devs[@intCast(k)];
        const of = d.driverName() orelse return .{ .name = "", .kind = .link };
        return .{ .name = if (same(of, name)) &d.slot else "", .kind = .link };
    }
    for (devs) |*d| if (same(dir, d.dir())) {
        // In the order of their names, as the other layouts here have them.
        const list = [_]Entry{
            .{ .name = "class", .kind = .file },
            .{ .name = "device", .kind = .file },
            .{ .name = "driver", .kind = .link },
            .{ .name = "revision", .kind = .file },
            .{ .name = "subsystem", .kind = .link },
            .{ .name = "subsystem_device", .kind = .file },
            .{ .name = "subsystem_vendor", .kind = .file },
            .{ .name = "uevent", .kind = .file },
            .{ .name = "vendor", .kind = .file },
        };
        if (k >= list.len) return null;
        if (k == 2 and d.driver_len == 0) return .{ .name = "", .kind = .link };
        return list[@intCast(k)];
    };
    return null;
}

/// The text of the file `f` of `d`, as Linux's sysfs has it, into `buf`.
pub fn text(d: *const Dev, f: File, buf: []u8) []const u8 {
    const ids = d.ids;
    return switch (f) {
        .vendor => std.fmt.bufPrint(buf, "0x{x:0>4}\n", .{ids.vendor}),
        .device => std.fmt.bufPrint(buf, "0x{x:0>4}\n", .{ids.device}),
        .subsystem_vendor => std.fmt.bufPrint(buf, "0x{x:0>4}\n", .{ids.subsystem_vendor}),
        .subsystem_device => std.fmt.bufPrint(buf, "0x{x:0>4}\n", .{ids.subsystem_device}),
        .class => std.fmt.bufPrint(buf, "0x{x:0>6}\n", .{ids.class}),
        .revision => std.fmt.bufPrint(buf, "0x{x:0>2}\n", .{ids.revision}),
        .uevent => uevent(d, buf),
    } catch buf[0..0];
}

fn uevent(d: *const Dev, buf: []u8) ![]const u8 {
    const ids = d.ids;
    var at: usize = 0;
    if (d.driverName()) |name| at = (try std.fmt.bufPrint(buf, "DRIVER={s}\n", .{name})).len;
    const rest = try std.fmt.bufPrint(buf[at..], "PCI_CLASS={X}\nPCI_ID={X:0>4}:{X:0>4}\nPCI_SUBSYS_ID={X:0>4}:{X:0>4}\nPCI_SLOT_NAME={s}\nMODALIAS=pci:v{X:0>8}d{X:0>8}sv{X:0>8}sd{X:0>8}bc{X:0>2}sc{X:0>2}i{X:0>2}\n", .{
        ids.class,                     ids.vendor, ids.device,           ids.subsystem_vendor, ids.subsystem_device,                &d.slot,
        ids.vendor,                    ids.device, ids.subsystem_vendor, ids.subsystem_device, @as(u8, @truncate(ids.class >> 16)), @as(u8, @truncate(ids.class >> 8)),
        @as(u8, @truncate(ids.class)),
    });
    return buf[0 .. at + rest.len];
}

/// Whether `path` is `prefix` and `name`.
fn in(path: []const u8, comptime prefix: []const u8, name: []const u8) bool {
    return path.len == prefix.len + name.len and begins(path, prefix) and same(path[prefix.len..], name);
}

/// As `fs/sysfs.zig`'s: a loop of its own, small in a Debug build's
/// stack, deep under a walk.
fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

fn begins(t: []const u8, prefix: []const u8) bool {
    return t.len >= prefix.len and same(t[0..prefix.len], prefix);
}
