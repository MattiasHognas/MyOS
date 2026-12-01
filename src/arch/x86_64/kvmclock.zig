//! KVM's clock for its guests (kvmclock, Linux's `arch/x86/kernel/kvmclock.c`).
//!
//! Each CPU gives KVM the address of 32 bytes of its own memory (the MSR
//! `MSR_KVM_SYSTEM_TIME_NEW`), and KVM keeps there what turns that virtual
//! CPU's TSC into nanoseconds of the host's clock: a TSC value, the time
//! at it and a multiplier (`pvclock_vcpu_time_info`). KVM rewrites it
//! when it must, bumping `version` to odd while it does.
//!
//! What it says besides, in `flags`: `PVCLOCK_TSC_STABLE_BIT`, set while
//! KVM keeps every virtual CPU's TSC in step with the others (its "master
//! clock": the host's TSC is trusted and every vCPU has the same offset
//! from it). That is what `clock.zig` asks before it takes the TSC as the
//! clock under KVM; only where KVM says that it can say it at all
//! (`KVM_FEATURE_CLOCKSOURCE_STABLE_BIT` in KVM's CPUID leaf), as Linux.
//!
//! Without the bit the readings of two vCPUs are not in step, and neither
//! are their TSCs: the clock keeps them in order with one value every CPU
//! updates (`clock.zig`), as Linux's `pvclock_clocksource_read` does.

const std = @import("std");

const cpu = @import("cpu.zig");
const percpu = @import("percpu.zig");
const pmm = @import("../../kernel/pmm.zig");

const log = std.log.scoped(.kvmclock);

const MSR_KVM_SYSTEM_TIME_NEW: u32 = 0x4b56_4d01;
/// KVM's CPUID leaf 0x40000001, EAX: the MSRs above, and the stable bit.
const KVM_FEATURE_CLOCKSOURCE2: u32 = 1 << 3;
const KVM_FEATURE_CLOCKSOURCE_STABLE_BIT: u32 = 1 << 24;
const PVCLOCK_TSC_STABLE_BIT: u8 = 1 << 0;

/// `pvclock_vcpu_time_info`, as KVM writes it.
pub const Info = extern struct {
    version: u32,
    pad0: u32,
    tsc_timestamp: u64,
    system_time: u64,
    tsc_to_system_mul: u32,
    tsc_shift: i8,
    flags: u8,
    pad: [2]u8,
};
comptime {
    std.debug.assert(@sizeOf(Info) == 32);
}

/// A page of `Info`s, one a CPU, at most `SLOTS` CPUs (Linux's
/// `hv_clock_boot` is a page as well). 0 where there is no kvmclock.
var page: u64 = 0;
const SLOTS = 4096 / @sizeOf(Info);
var next_slot = std.atomic.Value(u32).init(0);
/// Whether KVM's `flags` say anything about the TSC.
var stable_bit_valid = false;

/// The KVM CPUID leaves' base, or null if this is not KVM.
fn kvmBase() ?u32 {
    if (cpu.cpuid(1, 0).ecx & (1 << 31) == 0) return null; // no hypervisor
    // At 0x40000000, or after Hyper-V's leaves where KVM shows both.
    for ([_]u32{ 0x4000_0000, 0x4000_0100 }) |base| {
        const r = cpu.cpuid(base, 0);
        if (r.ebx == 0x4b4d_564b and r.ecx == 0x564b_4d56 and r.edx == 0x4d and (r.eax == 0 or r.eax >= base + 1)) return base; // "KVMKVMKVM\0\0\0"
    }
    return null;
}

/// Find kvmclock, and give KVM the boot CPU's `Info`. Once, on the boot
/// CPU, after `pmm.init`. False if there is no kvmclock.
pub fn init() bool {
    const base = kvmBase() orelse return false;
    const features = cpu.cpuid(base + 1, 0).eax;
    if (features & KVM_FEATURE_CLOCKSOURCE2 == 0) return false;
    page = pmm.allocZeroed() orelse return false;
    stable_bit_valid = features & KVM_FEATURE_CLOCKSOURCE_STABLE_BIT != 0;
    return initCpu();
}

/// Give KVM this CPU's `Info` (every CPU, as it comes up). False if there
/// is no kvmclock or no slot left.
pub fn initCpu() bool {
    if (page == 0) return false;
    const slot = next_slot.fetchAdd(1, .monotonic);
    if (slot >= SLOTS) {
        log.err("no kvmclock for more than {d} CPUs", .{SLOTS});
        return false;
    }
    const phys = page + slot * @sizeOf(Info);
    cpu.wrmsr(MSR_KVM_SYSTEM_TIME_NEW, phys | 1); // bit 0: on
    percpu.current().pvclock = @ptrCast(pmm.physToVirt(phys));
    return true;
}

/// Whether this CPU has its `Info`.
pub fn readyHere() bool {
    return percpu.current().pvclock != null;
}

/// Whether KVM says it keeps the virtual CPUs' TSCs in step (as read on
/// this CPU, which must have its `Info`).
pub fn tscStable() bool {
    if (!stable_bit_valid) return false;
    const info: *const volatile Info = @ptrCast(@alignCast(percpu.current().pvclock.?));
    return info.flags & PVCLOCK_TSC_STABLE_BIT != 0;
}

/// `delta` TSC cycles as nanoseconds by `info`'s scale.
pub fn scale(delta: u64, mul: u32, shift: i8) u64 {
    const d = if (shift < 0) delta >> @intCast(-@as(i16, shift)) else delta << @intCast(shift);
    return @truncate((@as(u128, d) * mul) >> 32);
}

/// KVM's time on this CPU, in nanoseconds of the host's clock: not in step
/// with another CPU's unless `tscStable`. With interrupts off, on a CPU
/// that has its `Info`; `tsc` reads the TSC in order (`clock.rdtsc`).
pub fn read(comptime tsc: anytype) u64 {
    return readAt(tsc, 0);
}

/// What `read` would have said when this CPU's TSC read `at`.
pub fn timeAt(at: u64) u64 {
    return readAt(null, at);
}

inline fn readAt(comptime tsc: anytype, at: u64) u64 {
    const info: *const volatile Info = @ptrCast(@alignCast(percpu.current().pvclock.?));
    while (true) {
        const version = info.version;
        // (x86 does not move loads ahead of loads; the compiler must not
        // either.)
        asm volatile ("" ::: .{ .memory = true });
        const ts = info.tsc_timestamp;
        const sys = info.system_time;
        const mul = info.tsc_to_system_mul;
        const shift = info.tsc_shift;
        const now = if (@TypeOf(tsc) == @TypeOf(null)) at else tsc();
        asm volatile ("" ::: .{ .memory = true });
        if (version & 1 != 0 or info.version != version) continue;
        return sys +% scale(now -% ts, mul, shift);
    }
}
