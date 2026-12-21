//! The PCI devices the scan found, as `/sys` shows them
//! (`pci_sysfs.zig` lays them out; `fs/sysfs.zig` asks it after the
//! display card's and the served DRM nodes' layouts). Made once at boot,
//! after the scan (`init`); the driver programs started for the devices
//! named as they are found (`setDriver`), before the first process.

const std = @import("std");
const pci = @import("../drivers/pci.zig");
const heap = @import("heap.zig");
pub const core = @import("pci_sysfs.zig");

var devs: [core.MAX_DEVS]core.Dev = undefined;
var count: usize = 0;

/// Every device the scan found, with what its configuration space says
/// beyond the scan's ids: its revision and, for an ordinary device
/// (header type 0), its subsystem's ids.
pub fn init() void {
    count = 0;
    for (pci.devices()) |d| {
        if (count == devs.len) break;
        const class_word = pci.read32(d, 0x08);
        const header = pci.read8(d, 0x0e) & 0x7f;
        const sub = if (header == 0) pci.read32(d, 0x2c) else 0;
        devs[count] = core.Dev.make(d.bus, d.dev, d.func, .{
            .vendor = d.vendor,
            .device = d.device,
            .class = class_word >> 8,
            .revision = @truncate(class_word),
            .subsystem_vendor = @truncate(sub),
            .subsystem_device = @truncate(sub >> 16),
        });
        count += 1;
    }
}

/// The driver program `name` runs for `d`.
pub fn setDriver(d: pci.Device, name: []const u8) void {
    for (devs[0..count]) |*e| {
        if (std.mem.eql(u8, &e.slot, &slotOf(d))) return e.setDriver(name);
    }
}

fn slotOf(d: pci.Device) [12]u8 {
    var s: [12]u8 = undefined;
    _ = std.fmt.bufPrint(&s, "0000:{x:0>2}:{x:0>2}.{x}", .{ d.bus, d.dev, d.func }) catch unreachable;
    return s;
}

pub fn all() []const core.Dev {
    return devs[0..count];
}

/// What `path` is among the devices' entries (`core.find`).
pub fn find(path: []const u8) error{NotFound}!?core.Node {
    return core.find(all(), path);
}

/// The next entry of `dir` among the devices' (`core.next`).
pub fn next(dir: []const u8, at: *u64) ?core.Entry {
    return core.next(all(), dir, at);
}

/// The text of the file of `group` and `arg` (`core.argOf`).
pub fn sysText(group: u1, arg: u8) error{OutOfMemory}![]u8 {
    const a = heap.allocator;
    const which = core.fileOf(group, arg) orelse return a.dupe(u8, "");
    if (which.index >= count) return a.dupe(u8, "");
    var buf: [320]u8 = undefined;
    return a.dupe(u8, core.text(&devs[which.index], which.file, &buf));
}

/// The device whose `uevent` the file of `group` and `arg` is, for a
/// write of it; null for another file.
pub fn ueventDevice(group: u1, arg: u8) ?[]const u8 {
    const which = core.fileOf(group, arg) orelse return null;
    if (which.file != .uevent or which.index >= count) return null;
    return devs[which.index].dir()["/sys".len..];
}
