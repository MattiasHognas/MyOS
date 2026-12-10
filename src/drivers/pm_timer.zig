//! ACPI Power Management timer: the counter every ACPI machine has, a
//! 24-bit one at the rate the spec fixes, 3.579545 MHz, at the port the
//! FADT's PM timer block gives.
//!
//! Used where there is no HPET: the TSC's rate is measured against it
//! (`clock.zig`) when the CPUID's leaves say nothing. A reading is taken
//! three times and the consistent one kept, as Linux does: broken
//! chipsets (ICH4, PIIX4, PIIX4E) do not latch the counter.

const std = @import("std");
const acpi = @import("../firmware/acpi.zig");
const cpu = @import("../arch/x86_64/cpu.zig");

/// The rate the ACPI spec fixes the PM timer's counter at, in ticks a
/// second; Linux's `PMTMR_TICKS_PER_SEC`.
pub const HZ: u64 = 3_579_545;

/// The counter is 24 bits, as Linux limits it (`ACPI_PM_MASK`) and QEMU
/// keeps it: it turns over every ~4.7 s.
pub const MASK: u32 = (1 << 24) - 1;

/// Whether `init` found the PM timer.
pub var present: bool = false;

var port: u16 = 0;

/// Find the PM timer through the FADT's PM timer block, a 32-bit port in
/// the packed table. Says nothing when there is none: `present` is.
pub fn init() void {
    const f = acpi.findTable("FACP") orelse return;
    if (f.len < 0x50) return; // the PM timer block's port
    const p = std.mem.readInt(u32, f[0x4C..][0..4], .little);
    if (p == 0) return;
    port = @truncate(p);
    present = true;
}

/// One reading of the counter, masked to its 24 bits: three readings, the
/// consistent one kept, because broken chipsets (ICH4, PIIX4, PIIX4E) do
/// not latch the counter (Linux's `acpi_pm_read_verified`).
pub fn raw() u32 {
    var v1: u32 = 0;
    var v2: u32 = 0;
    var v3: u32 = 0;
    // Bounded, where Linux's loop is not: a chipset that never gives
    // three readings in order gets the middle one.
    for (0..1024) |_| {
        v1 = cpu.inl(port);
        v2 = cpu.inl(port);
        v3 = cpu.inl(port);
        if (!((v1 > v2 and v1 < v3) or (v2 > v3 and v2 < v1) or (v3 > v1 and v3 < v2))) {
            return v2 & MASK;
        }
    }
    return v2 & MASK;
}
