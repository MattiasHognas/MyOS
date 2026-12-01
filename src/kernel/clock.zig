//! The clocks programs read (`clock_gettime` and the like).
//!
//! **Monotonic time** comes from the TSC where the CPU's is invariant (it
//! runs at one rate whatever the CPU's speed and sleep states: CPUID
//! 0x80000007, EDX bit 8), calibrated against the HPET at boot, and from
//! the HPET otherwise. Reading the TSC is an instruction; reading the
//! HPET is a slow access to a device, and runtimes read the clock all the
//! time. Every CPU that comes up checks that its TSC is in step with the
//! boot CPU's (`syncCpu`, as Linux's `check_tsc_sync_target`): the two
//! read their TSCs in turn under a lock for 2 ms, and no reading may come
//! out earlier than the other CPU's before it. One out of step is moved
//! into step with `IA32_TSC_ADJUST` (by the offset `tsc_sync.zig` makes
//! of the readings) and checked again; if it cannot be, every CPU goes
//! back to the HPET. Programs read the same TSC through the vDSO, so what
//! holds here holds there.
//!
//! What it is for: a thread read the time on one CPU and then an earlier
//! time on another (the clocks case, CI's tests_kvm on a nested AMD EPYC
//! host, 2026-12-01; no amounts were printed then). KVM gives each
//! virtual CPU its own TSC offset, exactly the same only where it trusts
//! the host's TSC, and the check before this one could not see a small
//! one: it compared one reading each way, and on the boot CPU an HPET
//! read (a VM exit of microseconds) came between, so a CPU ahead by less
//! than that passed. Moving a CPU's TSC on purpose (`IA32_TSC_ADJUST`,
//! 2026-12-01): 400 cycles (90 ns) and 8000 cycles (1.8 µs) ahead both
//! passed it, and the clocks case then failed every time, the time going
//! back 50 to 75 ns and 1.8 µs. This check finds both and moves the CPU
//! into step, to within about 60 cycles, which no thread can see: a
//! reading takes longer than that to reach another CPU.
//!
//! What it does not do: watch the TSCs after bring-up (Linux's clocksource
//! watchdog, against the HPET), for a host that lets its guests' TSCs drift
//! apart later; and it compares each CPU with the boot CPU only, as Linux
//! does, so two others each just inside the latency each way could still
//! be twice that apart.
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
const tsc_sync = @import("tsc_sync.zig");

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

// ---------------------------------------------------------------------------
// The TSCs of the CPUs, in step (`tsc_sync.zig` makes what of the readings)

/// How long the boot CPU and a CPU coming up read their TSCs in turn
/// (`syncCpu`): 2 ms, Linux's `loop_timeout` for a CPU that shares its
/// package with others.
const SYNC_NS = 2_000_000;
/// The steps of a run, in `sync_step`: 1 the new CPU is ready and asks
/// for one; 2 both read; 3 the boot CPU is done reading; 0 the new CPU is
/// done with the run.
var sync_step = std.atomic.Value(u32).init(0);
/// Taken around each reading of the TSC, so that the readings of both
/// CPUs are in one order, the lock's; and what it guards: the last
/// reading, whether the new CPU made it, and what the run saw so far.
var sync_lock = std.atomic.Value(u32).init(0);
var sync_last: u64 = 0;
var sync_last_new = false;
var sync_run: tsc_sync.Run = .{};

/// One CPU's half of a run: read the TSC under the lock, again and again,
/// each reading after the one before it on either CPU, and note what it
/// shows (`tsc_sync.Run.note`). The boot CPU says when to stop.
fn warpLoop(new: bool) void {
    const start = rdtsc();
    const cycles: u64 = @intCast(@as(u128, SYNC_NS) * cycle_hz / NS_PER_SEC);
    while (true) {
        while (sync_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
        const now = rdtsc(); // after the lock is taken (its lfence)
        sync_run.note(sync_last, sync_last_new, now, new);
        sync_last = now;
        sync_last_new = new;
        sync_lock.store(0, .release);
        if (new) {
            if (sync_step.load(.acquire) == 3) return;
        } else if (now -% start > cycles) {
            sync_step.store(3, .release);
            return;
        }
    }
}

/// The boot CPU's half of `syncCpu`, called again and again while it
/// waits for a CPU to come up.
pub fn answerSync() void {
    if (sync_step.load(.acquire) != 1) return;
    sync_last = 0;
    sync_last_new = false;
    sync_run = .{};
    sync_step.store(2, .release);
    warpLoop(false);
}

/// Whether the CPU has `IA32_TSC_ADJUST` (CPUID.07H:EBX bit 1): writing it
/// moves the TSC by as much as the write changes it. KVM emulates it.
fn hasTscAdjust() bool {
    if (cpu.cpuid(0, 0).eax < 7) return false;
    return cpu.cpuid(7, 0).ebx & (1 << 1) != 0;
}
const IA32_TSC_ADJUST: u32 = 0x3B;

fn cyclesToNs(cycles: u64) u64 {
    return @intCast(@min((@as(u128, cycles) * mult) >> SHIFT, std.math.maxInt(u64)));
}

/// On a CPU that has just come up, while the boot CPU waits for it in
/// `answerSync`: check that its TSC runs in step with the boot CPU's, as
/// Linux's `check_tsc_sync_target` does. The two read their TSCs in turn
/// for 2 ms, each reading after the other's by a lock, and no reading may
/// come out earlier than the other CPU's before it. A thread that sees
/// another's time learns it through memory, as the lock is handed on
/// here, so an offset too small to show here cannot show to threads
/// either. Where the CPU has `IA32_TSC_ADJUST`, a TSC out of step is moved
/// by the offset measured (`tsc_sync.Run.offset`) and checked again, once,
/// as Linux does; if it is still out of step, or cannot be moved, the TSC
/// is not used, here or anywhere. A run in which the lock did not go both
/// ways is made again.
pub fn syncCpu(apic_id: u32) void {
    if (!usingTsc()) return;
    var moved: i64 = 0;
    var runs: u32 = 0;
    while (true) {
        sync_step.store(1, .release);
        while (sync_step.load(.acquire) != 2) std.atomic.spinLoopHint();
        warpLoop(true);
        const run = sync_run;
        sync_step.store(0, .release);
        runs += 1;
        if (run.warped()) log.warn("TSC: CPU with APIC ID {d} out of step with the boot CPU: {d} ns behind, {d} ns ahead", .{ apic_id, cyclesToNs(run.behind()), cyclesToNs(run.ahead()) });
        switch (tsc_sync.verdict(run, runs, moved != 0, hasTscAdjust())) {
            .in_step => {
                if (moved != 0) log.info("TSC: CPU with APIC ID {d} moved by {d} cycles into step with the boot CPU", .{ apic_id, moved });
                return;
            },
            .again => {},
            .move => |by| {
                moved = by;
                cpu.wrmsr(IA32_TSC_ADJUST, cpu.rdmsr(IA32_TSC_ADJUST) +% @as(u64, @bitCast(by)));
            },
            .give_up => break,
        }
    }
    disableTsc("a CPU's TSC is out of step with the boot CPU's");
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
