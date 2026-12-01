//! MSI-X: a PCI device's interrupts as messages it writes to the local
//! APIC of a CPU, one per table entry, without the I/O APIC's lines (and
//! without the ACPI tables that say how those are wired, which would need
//! an AML interpreter). Each entry of the device's table names a CPU and
//! a vector; a driver points the entries it uses at its handler's vector.

const std = @import("std");

const pci = @import("pci.zig");
const vmm = @import("../arch/x86_64/vmm.zig");

const CAP_MSIX: u8 = 0x11;

/// A device's MSI-X table, mapped: one vector per entry.
pub const Table = struct {
    dev: pci.Device,
    cap: u8,
    entries: [*]volatile u32,
    size: u16,
};

/// Find `d`'s MSI-X capability and map its table; null if it has none.
pub fn find(d: pci.Device) ?Table {
    const cap = pci.findCap(d, CAP_MSIX, 0) orelse return null;
    const control = pci.read16(d, cap + 2);
    const where = pci.read32(d, cap + 4);
    const bir: u8 = @truncate(where & 7);
    const offset = where & ~@as(u32, 7);
    const size: u16 = (control & 0x7FF) + 1;
    const virt = vmm.mapMmio(pci.bar(d, bir) + offset, @as(usize, size) * 16);
    return .{ .dev = d, .cap = cap, .entries = @ptrFromInt(virt), .size = size };
}

/// Point entry `index` at `vector` on the CPU with the local APIC
/// `apic_id` (fixed delivery, edge), and unmask it.
pub fn route(t: Table, index: u16, vector: u8, apic_id: u32) void {
    const e = t.entries + @as(usize, index) * 4;
    e[3] = 1; // masked while it changes
    e[0] = 0xFEE0_0000 | (apic_id << 12);
    e[1] = 0;
    e[2] = vector;
    e[3] = 0;
}

/// Turn MSI-X on for the device (and its legacy interrupt line off).
pub fn enable(t: Table) void {
    const control = pci.read16(t.dev, t.cap + 2);
    pci.write16(t.dev, t.cap + 2, (control | (1 << 15)) & ~@as(u16, 1 << 14));
    pci.write16(t.dev, 0x04, pci.read16(t.dev, 0x04) | (1 << 10)); // INTx off
}
