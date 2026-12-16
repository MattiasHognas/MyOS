//! PCI bus enumeration, configuration space access, and the binding of
//! drivers to the devices found.
//!
//! Uses the legacy I/O port mechanism (0xCF8 address / 0xCFC data). `scan`
//! records up to 64 devices at boot. A driver registers what it matches --
//! vendor and device ids, or a class -- and a probe function; `bind` then
//! calls each probe with every device found that it matches, so no boot
//! code has to know which drivers the machine has. `find` and `findId`
//! remain for lookups outside the binding.

const std = @import("std");

const cpu = @import("../arch/x86_64/cpu.zig");
const driver = @import("driver.zig");
const SpinLock = @import("../kernel/sync/spinlock.zig").SpinLock;

const log = std.log.scoped(.pci);

/// The address port and the data port are one pair for the whole
/// machine: an access is the address written, then the data moved, and
/// two CPUs doing that at once (two driver processes asking for their
/// devices' configuration) would read or write each other's register.
var config_lock: SpinLock = .{ .rank = .pci_config };

var found: [64]Device = undefined;
var count: usize = 0;
/// Which of `found` a driver in the kernel matched (`bind`): those are
/// never handed to a process.
var bound: [64]bool = @splat(false);

/// A PCI function found by `scan`: its bus address, IDs and class codes
/// -- the device the driver interface describes, so the drivers the PCI
/// core binds are handed the very type they are written against.
pub const Device = driver.Device;

/// Read the 32-bit configuration register at offset `off` (rounded down to a
/// multiple of 4) of function `bus:dev.func`.
fn readRaw(bus: u8, dev: u8, func: u8, off: u8) u32 {
    const held = config_lock.acquire();
    defer config_lock.release(held);
    cpu.outl(0xCF8, 0x8000_0000 | (@as(u32, bus) << 16) | (@as(u32, dev) << 11) |
        (@as(u32, func) << 8) | (off & 0xFC));
    return cpu.inl(0xCFC);
}

/// Read the 32-bit configuration register at offset `off` (rounded down to a
/// multiple of 4) of device `d`.
pub fn read32(d: Device, off: u8) u32 {
    return readRaw(d.bus, d.dev, d.func, off);
}

/// Write `val` to the 32-bit configuration register at offset `off` (rounded
/// down to a multiple of 4) of device `d`.
pub fn write32(d: Device, off: u8, val: u32) void {
    const held = config_lock.acquire();
    defer config_lock.release(held);
    cpu.outl(0xCF8, 0x8000_0000 | (@as(u32, d.bus) << 16) | (@as(u32, d.dev) << 11) |
        (@as(u32, d.func) << 8) | (off & 0xFC));
    cpu.outl(0xCFC, val);
}

/// Brute-force scan every bus, device and function, print each one found and
/// record up to 64 of them for `find`. Call once at boot.
pub fn scan() void {
    for (0..256) |b| for (0..32) |d| for (0..8) |f| {
        const bus: u8 = @intCast(b);
        const dev: u8 = @intCast(d);
        const func: u8 = @intCast(f);

        const id = readRaw(bus, dev, func, 0x00);
        if (id & 0xFFFF == 0xFFFF) {
            if (func == 0) break; // no device in this slot at all
            continue;
        }
        const class = readRaw(bus, dev, func, 0x08);
        if (count < found.len) {
            found[count] = .{
                .bus = bus,
                .dev = dev,
                .func = func,
                .vendor = @truncate(id),
                .device = @truncate(id >> 16),
                .class = @truncate(class >> 24),
                .subclass = @truncate(class >> 16),
                .progif = @truncate(class >> 8),
            };
            const x = found[count];
            log.info("{x:0>2}:{x:0>2}.{d} {x:0>4}:{x:0>4} class {x:0>2}.{x:0>2}.{x:0>2}", .{ bus, dev, func, x.vendor, x.device, x.class, x.subclass, x.progif });
            count += 1;
        }
        // Function 0 says whether functions 1-7 exist (header type bit 7).
        if (func == 0 and (readRaw(bus, dev, 0, 0x0C) >> 16) & 0x80 == 0) break;
    };
}

/// Return the first scanned device with the given class, subclass and
/// programming interface, or null if there is none. Requires `scan`.
pub fn find(class: u8, subclass: u8, progif: u8) ?Device {
    for (found[0..count]) |d| {
        if (d.class == class and d.subclass == subclass and d.progif == progif) return d;
    }
    return null;
}

/// Return the physical address of memory BAR `idx` of device `d`.
/// 64-bit BARs are combined with the following BAR register.
pub fn bar(d: Device, idx: u8) u64 {
    const lo = read32(d, 0x10 + idx * 4);
    const addr: u64 = lo & 0xFFFF_FFF0;
    if ((lo >> 1) & 0b11 == 0b10) return addr | (@as(u64, read32(d, 0x14 + idx * 4)) << 32);
    return addr;
}

/// The first scanned device with vendor `vendor` and one of `ids`, or null.
pub fn findId(vendor: u16, ids: []const u16) ?Device {
    for (found[0..count]) |d| {
        if (d.vendor != vendor) continue;
        for (ids) |id| if (d.device == id) return d;
    }
    return null;
}

/// A byte of the device's configuration space.
pub fn read8(d: Device, off: u8) u8 {
    return @truncate(read32(d, off) >> @intCast((off & 3) * 8));
}

/// A 16-bit word of the device's configuration space.
pub fn read16(d: Device, off: u8) u16 {
    return @truncate(read32(d, off) >> @intCast((off & 2) * 8));
}

/// Write a 16-bit word of the configuration space (the other half of its
/// 32-bit word kept).
pub fn write16(d: Device, off: u8, val: u16) void {
    const shift: u5 = @intCast((off & 2) * 8);
    const old = read32(d, off);
    write32(d, off, (old & ~(@as(u32, 0xFFFF) << shift)) | (@as(u32, val) << shift));
}

/// The offset of the next capability of `d` with ID `id` after the one at
/// `after` (0: from the first), or null. Capabilities are a list in
/// configuration space from offset 0x34, there when status bit 4 is set.
pub fn findCap(d: Device, id: u8, after: u8) ?u8 {
    if (read16(d, 0x06) & (1 << 4) == 0) return null;
    var at: u8 = if (after == 0) read8(d, 0x34) & 0xFC else read8(d, after + 1) & 0xFC;
    var hops: usize = 0;
    while (at != 0 and hops < 48) : (hops += 1) {
        if (read8(d, at) == id) return at;
        at = read8(d, at + 1) & 0xFC;
    }
    return null;
}

/// Enable memory space decoding and bus mastering for `d`, so it responds to
/// MMIO accesses and can perform DMA.
pub fn enableBusMaster(d: Device) void {
    write32(d, 0x04, read32(d, 0x04) | 0b110);
}

/// What a driver matches, as the driver interface describes it: a
/// driver declares the match it is found by (`MATCH`).
pub const Match = driver.Match;

/// What the PCI core tells a driver's probe about the machine, as the
/// driver interface describes it.
pub const Boot = driver.Boot;

/// A driver: what it matches, and what the PCI core calls with each device
/// found that it matches, with the interface of the driver (`driver.zig`).
pub const Driver = struct {
    match: Match,
    probe: *const fn (api: *const driver.Api, d: Device, boot: Boot) void,
};

/// The most drivers registered: a machine's worth of controllers, with
/// room for the ones a second card and a hub add.
const MAX_DRIVERS = 8;

var registry: [MAX_DRIVERS]Driver = undefined;
var n_drivers: usize = 0;

/// Add a driver to the registry, for `bind` to call its probe with every
/// device found that it matches. Call before `bind`; a driver registered
/// twice is called twice.
pub fn register(d: Driver) void {
    if (n_drivers >= registry.len) {
        log.warn("driver registry full: a driver was not registered", .{});
        return;
    }
    registry[n_drivers] = d;
    n_drivers += 1;
}

/// Whether `dev` is one of what `m` names.
pub fn matches(m: Match, dev: Device) bool {
    return switch (m) {
        .ids => |i| dev.vendor == i.vendor and std.mem.indexOfScalar(u16, i.ids, dev.device) != null,
        .class => |c| dev.class == c.class and dev.subclass == c.subclass and dev.progif == c.progif,
    };
}

/// Call each registered driver's probe for each device found that it
/// matches, the drivers in the order they were registered, with the
/// interface of the drivers. Call once, after `scan`.
pub fn bind(boot: Boot, api: *const driver.Api) void {
    for (registry[0..n_drivers]) |drv| {
        for (found[0..count], 0..) |*dev, i| {
            if (matches(drv.match, dev.*)) {
                bound[i] = true;
                drv.probe(api, dev.*, boot);
            }
        }
    }
}

/// The driver in the kernel that matched `d` does not drive it (a
/// second controller of a driver that has one): it is no longer bound,
/// and can be handed to a process (`kernel/pcidev.zig`).
pub fn unbind(d: Device) void {
    for (found[0..count], 0..) |f, i| {
        if (f.bus == d.bus and f.dev == d.dev and f.func == d.func) bound[i] = false;
    }
}

/// Every device the scan found.
pub fn devices() []const Device {
    return found[0..count];
}

/// Whether a driver in the kernel matched `d` (`bind`).
pub fn isBound(d: Device) bool {
    for (found[0..count], 0..) |f, i| {
        if (f.bus == d.bus and f.dev == d.dev and f.func == d.func) return bound[i];
    }
    return false;
}

/// The size of BAR `idx` of `d` and whether it is I/O space, found as
/// the specification says: all ones written, what reads back is the
/// size's mask, the BAR put back. Memory and I/O decoding are off while
/// it is done. 0 for a BAR that is not there (or the upper half of a
/// 64-bit one).
pub fn barSize(d: Device, idx: u8) struct { size: u64, io: bool, is64: bool } {
    const off = 0x10 + idx * 4;
    const lo = read32(d, off);
    const io = lo & 1 != 0;
    const is64 = !io and (lo >> 1) & 0b11 == 0b10;
    const command = read16(d, 0x04);
    write16(d, 0x04, command & ~@as(u16, 0b11));
    defer write16(d, 0x04, command);
    write32(d, off, 0xFFFF_FFFF);
    var mask: u64 = read32(d, off) & if (io) @as(u32, 0xFFFF_FFFC) else 0xFFFF_FFF0;
    write32(d, off, lo);
    if (is64 and idx < 5) {
        const hi = read32(d, off + 4);
        write32(d, off + 4, 0xFFFF_FFFF);
        mask |= @as(u64, read32(d, off + 4)) << 32;
        write32(d, off + 4, hi);
    } else if (!io) mask |= 0xFFFF_FFFF_0000_0000;
    if (io) mask |= 0xFFFF_FFFF_FFFF_0000;
    if (mask == 0 or mask == 0xFFFF_FFFF_FFFF_0000 or mask == 0xFFFF_FFFF_0000_0000) return .{ .size = 0, .io = io, .is64 = is64 };
    return .{ .size = ~mask +% 1, .io = io, .is64 = is64 };
}
