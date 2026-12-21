//! Host tests for every PCI device in `/sys` (`src/kernel/pci_sysfs.zig`):
//! the paths of a device's directory, its files and links, the bus's
//! links and the drivers' directories, the listings, and the files'
//! texts as Linux's sysfs writes them. A machine's devices read through
//! the kernel's `/sys` are the QEMU scenarios' (`userland`, `userdriver`,
//! `virgl`).

const std = @import("std");
const ps = @import("pci_sysfs");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

fn devices() [3]ps.Dev {
    var d: [3]ps.Dev = .{
        ps.Dev.make(0, 0, 0, .{ .vendor = 0x8086, .device = 0x29c0, .class = 0x060000, .revision = 0 }),
        ps.Dev.make(0, 3, 0, .{ .vendor = 0x1af4, .device = 0x1041, .class = 0x020000, .revision = 1, .subsystem_vendor = 0x1af4, .subsystem_device = 0x1100 }),
        ps.Dev.make(1, 0, 0, .{ .vendor = 0x10de, .device = 0x2c05, .class = 0x030000, .revision = 0xa1, .subsystem_vendor = 0x1458, .subsystem_device = 0x4191 }),
    };
    d[1].setDriver("virtio-net");
    return d;
}

fn link(node: ?ps.Node) []const u8 {
    return node.?.link;
}

test "a device's directory, its files and links, and the bus's link to it" {
    const d = devices();
    try expectEqual(ps.Node.directory, (try ps.find(&d, "/sys/devices/pci0000:00")).?);
    try expectEqual(ps.Node.directory, (try ps.find(&d, "/sys/bus/pci/devices")).?);
    try expectEqual(ps.Node.directory, (try ps.find(&d, "/sys/devices/pci0000:00/0000:01:00.0")).?);
    try expectEqualStrings("../../../devices/pci0000:00/0000:01:00.0", link(try ps.find(&d, "/sys/bus/pci/devices/0000:01:00.0")));
    try expectEqualStrings("../../../bus/pci", link(try ps.find(&d, "/sys/devices/pci0000:00/0000:01:00.0/subsystem")));
    const vendor = (try ps.find(&d, "/sys/devices/pci0000:00/0000:01:00.0/vendor")).?.file;
    const which = ps.fileOf(vendor.group, vendor.arg).?;
    try expectEqual(@as(usize, 2), which.index);
    try expectEqual(ps.File.vendor, which.file);
    // Every file's argument names it again, whichever of the two kinds.
    for (std.enums.values(ps.File)) |f| {
        const a = ps.argOf(63, f);
        const back = ps.fileOf(a.group, a.arg).?;
        try expectEqual(@as(usize, 63), back.index);
        try expectEqual(f, back.file);
    }
    // Without a driver there is no `driver`; a name that is none, not found.
    try expectError(error.NotFound, ps.find(&d, "/sys/devices/pci0000:00/0000:01:00.0/driver"));
    try expectError(error.NotFound, ps.find(&d, "/sys/devices/pci0000:00/0000:01:00.0/config"));
    // Paths of no device's: for the caller to look elsewhere.
    try expect((try ps.find(&d, "/sys/bus/pci/devices/0000:02:00.0")) == null);
    try expect((try ps.find(&d, "/sys/class/drm")) == null);
    try expect((try ps.find(&.{}, "/sys/bus/pci/devices")) == null);
}

test "a driver program's device: its driver link, and the driver's directory" {
    const d = devices();
    try expectEqualStrings("../../../bus/pci/drivers/virtio-net", link(try ps.find(&d, "/sys/devices/pci0000:00/0000:00:03.0/driver")));
    try expectEqual(ps.Node.directory, (try ps.find(&d, "/sys/bus/pci/drivers")).?);
    try expectEqual(ps.Node.directory, (try ps.find(&d, "/sys/bus/pci/drivers/virtio-net")).?);
    try expectEqualStrings("../../../../devices/pci0000:00/0000:00:03.0", link(try ps.find(&d, "/sys/bus/pci/drivers/virtio-net/0000:00:03.0")));
    try expectError(error.NotFound, ps.find(&d, "/sys/bus/pci/drivers/virtio-net/0000:01:00.0"));
    try expect((try ps.find(&d, "/sys/bus/pci/drivers/nvme")) == null);
}

fn names(d: []const ps.Dev, dir: []const u8, buf: []u8) []const u8 {
    var at: u64 = 0;
    var len: usize = 0;
    while (ps.next(d, dir, &at)) |e| {
        @memcpy(buf[len..][0..e.name.len], e.name);
        len += e.name.len;
        buf[len] = ' ';
        len += 1;
    }
    return buf[0..len];
}

test "the listings" {
    var d = devices();
    var buf: [512]u8 = undefined;
    try expectEqualStrings("0000:00:00.0 0000:00:03.0 0000:01:00.0 ", names(&d, "/sys/devices/pci0000:00", &buf));
    try expectEqualStrings("0000:00:00.0 0000:00:03.0 0000:01:00.0 ", names(&d, "/sys/bus/pci/devices", &buf));
    try expectEqualStrings("devices drivers ", names(&d, "/sys/bus/pci", &buf));
    try expectEqualStrings("pci ", names(&d, "/sys/bus", &buf));
    try expectEqualStrings("pci0000:00 ", names(&d, "/sys/devices", &buf));
    try expectEqualStrings("class device revision subsystem subsystem_device subsystem_vendor uevent vendor ", names(&d, "/sys/devices/pci0000:00/0000:01:00.0", &buf));
    try expectEqualStrings("class device driver revision subsystem subsystem_device subsystem_vendor uevent vendor ", names(&d, "/sys/devices/pci0000:00/0000:00:03.0", &buf));
    // Each driver once, with its devices.
    d[2].setDriver("virtio-net");
    try expectEqualStrings("virtio-net ", names(&d, "/sys/bus/pci/drivers", &buf));
    try expectEqualStrings("0000:00:03.0 0000:01:00.0 ", names(&d, "/sys/bus/pci/drivers/virtio-net", &buf));
    try expectEqualStrings("", names(&.{}, "/sys/bus/pci/devices", &buf));
}

test "the files' texts, as Linux's sysfs writes them" {
    const d = devices();
    var buf: [320]u8 = undefined;
    try expectEqualStrings("0x10de\n", ps.text(&d[2], .vendor, &buf));
    try expectEqualStrings("0x2c05\n", ps.text(&d[2], .device, &buf));
    try expectEqualStrings("0x030000\n", ps.text(&d[2], .class, &buf));
    try expectEqualStrings("0xa1\n", ps.text(&d[2], .revision, &buf));
    try expectEqualStrings("0x1458\n", ps.text(&d[2], .subsystem_vendor, &buf));
    try expectEqualStrings("0x4191\n", ps.text(&d[2], .subsystem_device, &buf));
    try expectEqualStrings("PCI_CLASS=30000\nPCI_ID=10DE:2C05\nPCI_SUBSYS_ID=1458:4191\nPCI_SLOT_NAME=0000:01:00.0\nMODALIAS=pci:v000010DEd00002C05sv00001458sd00004191bc03sc00i00\n", ps.text(&d[2], .uevent, &buf));
    try expect(std.mem.startsWith(u8, ps.text(&d[1], .uevent, &buf), "DRIVER=virtio-net\nPCI_CLASS=20000\n"));
}
