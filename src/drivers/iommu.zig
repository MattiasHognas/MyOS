//! The IOMMU, which holds a device's DMA to the memory it was given:
//! Intel's VT-d (`vtd.zig`) or AMD's AMD-Vi (`amdvi.zig`), whichever the
//! firmware's ACPI tables describe (DMAR or IVRS), behind one interface,
//! so that what hands devices to processes (`kernel/pcidev.zig`) is not
//! told which it has. The units are found at boot and left as the
//! firmware left them; translation is turned on the first time a device
//! is handed to a process, and from then on:
//!
//! - a device handed to a process is a domain of its own, whose page
//!   table maps only the memory the process was given for DMA, at the
//!   bus addresses the kernel chose (`attach`, `map`); anything else it
//!   reads or writes is stopped, and the unit records a fault, which the
//!   kernel logs and counts for the device (`report`);
//! - every other device the PCI scan found is passed through
//!   untranslated (Linux's `iommu=pt`): the drivers in the kernel see
//!   physical addresses as before;
//! - interrupts are not remapped: a device's MSI goes through as it is.

const std = @import("std");

const vtd = @import("vtd.zig");
const amdvi = @import("amdvi.zig");
const pci = @import("pci.zig");

const log = std.log.scoped(.iommu);

/// A device's domain: its unit, its id, and its page table.
pub const Domain = struct {
    unit: u8,
    did: u16,
    /// The top table, physical.
    table: u64,
    levels: u3,
};

pub const Error = error{ NoUnit, OutOfMemory, NoDomain, Busy, Range };

/// A DMA the IOMMU stopped: the device by its source id (bus, device,
/// function, `sourceId`), the page of the bus address, the unit's
/// reason (VT-d's fault reason; AMD-Vi's event code and flags), and
/// whether it was a write.
pub const Fault = struct {
    source: u16,
    address: u64,
    reason: u16,
    write: bool,
};

/// Called with each fault a unit records, from its interrupt (set by
/// `kernel/pcidev.zig`).
pub var on_fault: ?*const fn (f: Fault) void = null;

/// Which IOMMU the machine has, if any.
pub const Vendor = enum { none, vtd, amdvi };
var kind: Vendor = .none;

pub fn vendor() Vendor {
    return kind;
}

/// Find the units: VT-d's if the firmware describes any, else AMD-Vi's.
/// Nothing is turned on. Call after the PCI scan, once.
pub fn init() void {
    if (vtd.init()) {
        kind = .vtd;
    } else if (amdvi.init()) {
        kind = .amdvi;
    }
}

/// Whether a unit covers `d`, so that its DMA can be confined.
pub fn covers(d: pci.Device) bool {
    return switch (kind) {
        .none => false,
        .vtd => vtd.covers(d),
        .amdvi => amdvi.covers(d),
    };
}

/// `d` made a domain of its own, with nothing mapped: every DMA it
/// makes faults until memory is mapped for it. Translation is turned on
/// if it was not, every other device passed through.
pub fn attach(d: pci.Device) Error!Domain {
    return switch (kind) {
        .none => error.NoUnit,
        .vtd => vtd.attach(d),
        .amdvi => amdvi.attach(d),
    };
}

/// The page at `phys` mapped at the bus address `iova` of the domain,
/// for the device to read and, if `write`, to write. `Busy` if
/// something is mapped there already.
pub fn map(dom: *const Domain, iova: u64, phys: u64, write: bool) Error!void {
    return switch (kind) {
        .none => error.NoUnit,
        .vtd => vtd.map(dom, iova, phys, write),
        .amdvi => amdvi.map(dom, iova, phys, write),
    };
}

/// The device's domain taken down: from now on every DMA it makes is
/// stopped and recorded, the caches invalidated, its page tables freed.
/// The memory that was mapped is the caller's to free, after this.
pub fn detach(dom: *const Domain, d: pci.Device) void {
    switch (kind) {
        .none => {},
        .vtd => vtd.detach(dom, d),
        .amdvi => amdvi.detach(dom, d),
    }
}

/// How many domains of devices handed to processes there are now, on
/// every unit.
pub fn domainsInUse() usize {
    return switch (kind) {
        .none => 0,
        .vtd => vtd.domainsInUse(),
        .amdvi => amdvi.domainsInUse(),
    };
}

/// A device's source id, as faults name it: bus, device, function.
pub fn sourceId(bus: u8, dev: u8, func: u8) u16 {
    return (@as(u16, bus) << 8) | (@as(u16, dev & 31) << 3) | (func & 7);
}

/// A fault a unit recorded, from its interrupt: logged (unless
/// `quiet`: one like the fault before it, which the unit's driver
/// counts and logs once), and told to `on_fault`.
pub fn report(f: Fault, quiet: bool) void {
    if (!quiet) log.warn("DMA fault: {x:0>2}:{x:0>2}.{d} {s} 0x{x}: reason 0x{x}", .{
        f.source >> 8,                         (f.source >> 3) & 31, f.source & 7,
        if (f.write) "writing" else "reading", f.address,            f.reason,
    });
    if (on_fault) |cb| cb(f);
}
