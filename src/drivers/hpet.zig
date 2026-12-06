//! High Precision Event Timer driver.
//!
//! Only the free-running main counter is used, as a monotonic clock for
//! timeouts and for calibrating the LAPIC timer.

const std = @import("std");

const vmm = @import("../arch/x86_64/vmm.zig");
const acpi = @import("../firmware/acpi.zig");

const log = std.log.scoped(.hpet);

var base: usize = 0;
var period_fs: u64 = 0; // femtoseconds per counter tick

/// Whether `init` found the HPET and started its counter. A machine
/// without one (some firmwares hide it) leaves it false, and the clocks
/// go without it.
pub var present: bool = false;

/// Return a pointer to the 64-bit HPET register at byte offset `off`.
fn reg(off: usize) *volatile u64 {
    return @ptrFromInt(base + off);
}

/// Find the HPET through its ACPI table, map its registers, read the counter
/// period and start the main counter. Requires `acpi.init` and `vmm.init` to
/// have run. Where there is no HPET table, nothing is started and
/// `present` stays false; the clocks go without it.
pub fn init() void {
    const t = acpi.findTable("HPET") orelse {
        log.info("no HPET; the clocks go without it", .{});
        return;
    };
    const phys = std.mem.readInt(u64, t[44..52], .little); // address field of the table
    base = vmm.mapMmio(phys, 0x400);

    period_fs = reg(0x000).* >> 32; // capabilities: upper 32 bits = period
    reg(0x010).* |= 1; // configuration: bit 0 = start the counter
    present = true;
}

/// Return the number of nanoseconds since the HPET counter was started by `init`.
pub fn nanos() u64 {
    // u128 so the multiplication can't overflow after a few hours of uptime
    return @intCast(@as(u128, reg(0x0F0).*) * period_fs / 1_000_000);
}

/// Busy-wait for at least `ns` nanoseconds. Does not yield the CPU.
pub fn sleepNs(ns: u64) void {
    const end = nanos() + ns;
    while (nanos() < end) std.atomic.spinLoopHint();
}
