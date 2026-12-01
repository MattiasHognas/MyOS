//! The clocks programs read (`clock_gettime` and the like).
//!
//! **Monotonic time** comes from the TSC where the CPU's is invariant (it
//! runs at one rate whatever the CPU's speed and sleep states: CPUID
//! 0x80000007, EDX bit 8), calibrated against the HPET at boot, and from
//! the HPET otherwise. Reading the TSC is an instruction; reading the
//! HPET is a slow access to a device, and runtimes read the clock all the
//! time. Every CPU that comes up checks that its TSC agrees with the boot
//! CPU's (`checkCpu`); if one does not, every CPU goes back to the HPET.
//!
//! The conversion is `ns = base_ns + ((tsc - base_tsc) * mult) >> SHIFT`,
//! with `mult` fixed at calibration: no division when the clock is read.
//!
//! **Wall-clock time** is the RTC's date at boot (`rtc.zig`) plus the
//! monotonic time since; 2026-01-01 if the RTC says nothing usable.

const std = @import("std");

const cpu = @import("../arch/x86_64/cpu.zig");
const hpet = @import("../drivers/hpet.zig");
const rtc = @import("../drivers/rtc.zig");

const log = std.log.scoped(.clock);

const SHIFT = 32;

/// Where the TSC is used, and its calibration. Written once at boot,
/// before any other CPU runs, and `use_tsc` again only to turn it off.
var use_tsc = std.atomic.Value(bool).init(false);
var base_tsc: u64 = 0;
var base_ns: u64 = 0;
var mult: u64 = 0;
var tsc_hz: u64 = 0;
/// The TSC's rate as measured at boot, even where it is not the clock.
var cycle_hz: u64 = 0;

/// The TSC's rate as measured at boot, for turning counted cycles (CPU
/// time, `getrusage`) into time; 0 if it could not be measured. Where the
/// TSC is not invariant this is only roughly right, as Linux's accounting
/// is then too.
pub fn cycleHz() u64 {
    return cycle_hz;
}

/// Nanoseconds from 1970 to the moment the monotonic clock read 0.
var wall_offset_ns: u64 = 0;
/// 2026-01-01, for a machine whose RTC says nothing usable.
const FALLBACK_EPOCH_SECONDS: u64 = 1_767_225_600;
const NS_PER_SEC: u64 = 1_000_000_000;

/// The TSC, read after everything before it (`lfence`, written as bytes:
/// the kernel is built without SSE2). A plain `rdtsc` may be done ahead
/// of earlier loads, and a time read after seeing another CPU's later one
/// would then come out earlier than it: Linux's `rdtsc_ordered`.
pub inline fn rdtsc() u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile (".byte 0x0f, 0xae, 0xe8\nrdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

/// Whether the CPU says its TSC is invariant.
fn invariantTsc() bool {
    if (cpu.cpuid(0x8000_0000, 0).eax < 0x8000_0007) return false;
    return cpu.cpuid(0x8000_0007, 0).edx & (1 << 8) != 0;
}

/// The TSC and the HPET read at one moment, as nearly as can be: the HPET
/// read between two readings of the TSC, taken as read halfway between
/// them, and again (up to 64 times) while those two are more than 20 µs
/// apart; the closest of all is kept. The readings are not one
/// instruction: reading the HPET leaves a virtual machine, and its host
/// can keep the CPU stopped there for a millisecond and more. Read once,
/// one after the other, such a stop at either end of the 50 ms measured
/// put the TSC's rate off by 2% and more for the whole run (the clocks
/// test, which compares the clock with the HPET to 0.5%, failed so in CI
/// now and then, 2026-11-30).
fn tscBesideHpet() struct { tsc: u64, hpet: u64 } {
    var best_tsc: u64 = 0;
    var best_hpet: u64 = 0;
    var best_gap: u64 = std.math.maxInt(u64);
    for (0..64) |_| {
        const t0 = rdtsc();
        const h = hpet.nanos();
        const t1 = rdtsc();
        const gap = t1 -% t0;
        if (gap < best_gap) {
            best_gap = gap;
            best_tsc = t0 +% gap / 2;
            best_hpet = h;
        }
        // (In cycles, the rate not being known yet: 20 µs at 4 GHz and
        // more at less, which is as good.)
        if (best_gap <= 80_000) break;
    }
    return .{ .tsc = best_tsc, .hpet = best_hpet };
}

/// Calibrate the TSC against the HPET (over 50 ms), and read the RTC.
/// Once, on the boot CPU, after `hpet.init`.
pub fn init() void {
    {
        const a = tscBesideHpet();
        hpet.sleepNs(50_000_000);
        const b = tscBesideHpet();
        const t1 = b.tsc;
        const h1 = b.hpet;
        const ticks = b.tsc -% a.tsc;
        const ns = b.hpet - a.hpet;
        // The rate, whether or not the TSC can be the clock: what the
        // counters of CPU time, kept in TSC cycles, are turned into time
        // with (`cycleHz`).
        if (ticks > 0 and ns > 0) cycle_hz = @intCast(@as(u128, ticks) * NS_PER_SEC / ns);
        if (invariantTsc() and ticks > 0 and ns > 0) {
            tsc_hz = @intCast(@as(u128, ticks) * NS_PER_SEC / ns);
            mult = @intCast((@as(u128, ns) << SHIFT) / ticks);
            base_tsc = t1;
            base_ns = h1;
            use_tsc.store(true, .release);
            log.info("TSC: invariant, {d} MHz, the monotonic clock", .{tsc_hz / 1_000_000});
        } else log.info("TSC: not invariant; the monotonic clock is the HPET", .{});
    }

    const now_ns = nanos();
    const secs = rtc.readUnixSeconds() orelse blk: {
        log.warn("RTC: no usable date; the wall clock starts at 2026-01-01", .{});
        break :blk FALLBACK_EPOCH_SECONDS;
    };
    wall_offset_ns = secs * NS_PER_SEC -| now_ns;
}

/// Nanoseconds since boot (more exactly: since the HPET started), on any
/// CPU, never less than a moment before on the same CPU.
pub fn nanos() u64 {
    if (use_tsc.load(.acquire)) {
        const d = rdtsc() -% base_tsc;
        return base_ns + @as(u64, @intCast((@as(u128, d) * mult) >> SHIFT));
    }
    return hpet.nanos();
}

/// The TSC's value `ns` nanoseconds from now, for a timer set by TSC
/// deadline (`apic.timerOneShot`). Only while the TSC is the clock.
pub fn tscAfter(ns: u64) u64 {
    const cycles: u64 = @intCast(@min(@as(u128, ns) * tsc_hz / NS_PER_SEC, std.math.maxInt(u64) / 2));
    return rdtsc() +| cycles;
}

/// Nanoseconds since 1970: the wall clock.
pub fn wallNanos() u64 {
    return wall_offset_ns + nanos();
}

/// Whether the monotonic clock is the TSC (for tests and the boot log).
pub fn usingTsc() bool {
    return use_tsc.load(.acquire);
}

/// The TSC's rate in Hz, 0 if it is not used.
pub fn tscHz() u64 {
    return if (usingTsc()) tsc_hz else 0;
}

/// On a CPU that has just come up, while the boot CPU waits for it: check
/// that its TSC runs with the boot CPU's (`boot_tsc` is what the boot CPU
/// read last, just before this CPU read its own; they must not be more
/// than a few microseconds apart, and never in the wrong order). If they
/// are not, the TSC is not used, here or anywhere.
pub fn checkCpu(boot_tsc: u64) void {
    if (!usingTsc()) return;
    const mine = rdtsc();
    const behind = mine < boot_tsc;
    const apart_ns = if (behind) 0 else @as(u64, @intCast(((@as(u128, mine - boot_tsc)) * mult) >> SHIFT));
    if (behind) disableTsc("a CPU's TSC is behind the boot CPU's");
    if (apart_ns > 5_000_000) disableTsc("a CPU's TSC is far ahead of the boot CPU's"); // 5 ms: far more than the handshake takes
}

/// Go back to the HPET, on every CPU, saying why. Only while CPUs come up,
/// before any program has read the clock.
pub fn disableTsc(why: []const u8) void {
    if (!use_tsc.swap(false, .acq_rel)) return;
    log.warn("TSC: {s}; the monotonic clock is the HPET", .{why});
    @import("vdso.zig").update(); // programs make the system call from now on
}

/// What the vDSO computes the time from (`vdso.zig`): the TSC's base and
/// rate as `nanos` uses them, and the wall clock's offset.
pub fn vdsoState() struct { tsc: bool, tsc_base: u64, ns_base: u64, mult: u64, shift: u32, realtime_offset: i64 } {
    return .{
        .tsc = use_tsc.load(.acquire),
        .tsc_base = base_tsc,
        .ns_base = base_ns,
        .mult = mult,
        .shift = SHIFT,
        .realtime_offset = @intCast(wall_offset_ns),
    };
}
