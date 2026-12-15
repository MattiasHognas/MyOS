//! MSI: a PCI device's interrupt as one message it writes to the local
//! APIC of a CPU, set in its configuration space (MSI-X, `msix.zig`, has
//! a table in a BAR instead). One vector is used, whatever the device
//! offers: a device handed to a process gets one event for its
//! interrupts, and reads what happened from its own registers.

const pci = @import("pci.zig");

const CAP_MSI: u8 = 0x05;
const CAP_MSIX: u8 = 0x11;

/// The device's MSI capability's offset, if it has one.
pub fn find(d: pci.Device) ?u8 {
    return pci.findCap(d, CAP_MSI, 0);
}

/// Point the device's MSI at `vector` on the CPU with the local APIC
/// `apic_id` (fixed delivery, edge, one vector), and turn it on (and
/// its legacy interrupt line off).
pub fn route(d: pci.Device, cap: u8, vector: u8, apic_id: u32) void {
    const control = pci.read16(d, cap + 2);
    pci.write16(d, cap + 2, control & ~@as(u16, 1 | (7 << 4))); // off, one vector, while it changes
    pci.write32(d, cap + 4, 0xFEE0_0000 | (apic_id << 12));
    const is64 = control & (1 << 7) != 0;
    if (is64) {
        pci.write32(d, cap + 8, 0);
        pci.write16(d, cap + 12, vector);
    } else pci.write16(d, cap + 8, vector);
    // Per-vector masking, where the device has it: vector 0 unmasked.
    if (control & (1 << 8) != 0) pci.write32(d, cap + if (is64) @as(u8, 16) else 12, 0);
    pci.write16(d, cap + 2, (control & ~@as(u16, 7 << 4)) | 1);
    pci.write16(d, 0x04, pci.read16(d, 0x04) | (1 << 10)); // INTx off
}

/// Turn the device's MSI and MSI-X off, whichever it has: it sends no
/// more messages.
pub fn disableAll(d: pci.Device) void {
    if (pci.findCap(d, CAP_MSI, 0)) |cap| pci.write16(d, cap + 2, pci.read16(d, cap + 2) & ~@as(u16, 1));
    if (pci.findCap(d, CAP_MSIX, 0)) |cap| pci.write16(d, cap + 2, pci.read16(d, cap + 2) & ~@as(u16, 1 << 15));
}
