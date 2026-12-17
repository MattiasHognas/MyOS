//! The clocks programs read (`clock_gettime` and the like).
//!
//! **Monotonic time** comes from one of three (`Source`):
//!
//! - **The TSC**, where Linux would make it the clock (`tsc_trust.zig`):
//!   where the CPU's is invariant (it runs at one rate whatever the CPU's
//!   speed and sleep states: CPUID 0x80000007, EDX bit 8), and where it
//!   is not but the CPU is not taken to have TSCs out of step (any
//!   vendor's on one package, Intel's on any number; QEMU's emulated
//!   `-cpu max` is such a CPU). Calibrated at boot -- against the HPET
//!   where there is one, else from the CPUID's leaves 0x15 and 0x16, and
//!   where those say nothing against the PM timer (`pm_timer.zig`) -- and
//!   every CPU's in step with the boot CPU's. Reading it is an
//!   instruction, and programs read it through the vDSO without the
//!   kernel. Under KVM only where it is invariant and KVM says it keeps
//!   the virtual CPUs' TSCs in step (`kvmclock.tscStable`).
//! - **kvmclock**, under KVM otherwise (`kvmclock.zig`):
//!   the TSC turned into the host's time by what KVM keeps for each
//!   virtual CPU, kept in order across CPUs by one latest value (as Linux's
//!   `pvclock_clocksource_read`); programs make the system call, as on
//!   Linux then. 55 ns a `clock_gettime` against the TSC's 16 (Zen 5 host,
//!   2026-12-01).
//! - **The HPET** otherwise: a slow access to a device (a VM exit under a
//!   hypervisor), and runtimes read the clock all the time. Where there
//!   is no HPET (some firmwares hide it) and the TSC is not invariant, the
//!   TSC is the clock and may drift -- the machine has nothing better.
//!
//! **Every CPU's TSC in step.** Every CPU that comes up checks its TSC
//! against the boot CPU's (`syncCpu`, as Linux's `check_tsc_sync_target`):
//! the two read their TSCs in turn under a lock for 2 ms, and no reading
//! may come out earlier than the other CPU's before it. On a machine of
//! its own a CPU out of step is moved into step with `IA32_TSC_ADJUST` (by
//! the offset `tsc_sync.zig` makes of the readings) and checked again; if
//! any reading is still out of order, the HPET is the clock. Under a
//! hypervisor the TSC is not moved: out of step at all, and kvmclock (or
//! the HPET) is the clock.
//!
//! Why, measured (2026-12-01): a thread read the time on one CPU and then
//! an earlier time on another (the clocks case, CI's tests_kvm on a nested
//! AMD EPYC host). The check before this one compared one reading each
//! way with an HPET read between, and let a CPU ahead by microseconds
//! through: moving one on purpose, 8000 cycles (1.8 µs) passed it and the
//! case saw the time go back 1.8 µs. This check finds what the lock shows,
//! but no more: it bounds a CPU's offset by how long a reading takes to
//! reach the boot CPU, and a reading reaches some other CPU faster (two
//! virtual CPUs on host cores closer together, or moved there later).
//! With two CPUs moved 100 cycles (23 ns), one forward and one back, the
//! check saw nothing and the case saw the time go back up to 17 ns
//! between the two; with 200 cycles, 63 ns. In CI, after this check had
//! moved a CPU 88 cycles into step, the case saw 14 ns back.
//! Offsets that small no check can rule out; only KVM knows them, and it
//! says it keeps them all the same (its master clock) or not. On bare
//! metal the TSCs run from one clock from reset, as Linux trusts too.
//!
//! **Watched after bring-up.** A TSC that is the clock without the CPU
//! saying it is invariant and has `IA32_TSC_ADJUST`, on at most four
//! packages, is watched against the HPET as Linux's clocksource watchdog
//! watches it (`tsc_trust.Watch`): every half second on the boot CPU,
//! the time each gave since the last look compared, and a TSC that parts
//! from the HPET is left for it (or for kvmclock) for good. The time goes
//! on from where the TSC's was (`disableTsc`), and programs make the system
//! call from then on. What it does not watch: the TSCs of the CPUs
//! against each other after bring-up (Linux's watchdog compares one CPU
//! with another at each look too), and KVM taking back its word later.
//!
//! The conversion is `ns = base_ns + ((tsc - base_tsc) * mult) >> SHIFT`,
//! with `mult` fixed at calibration: no division when the clock is read.
//!
//! **Wall-clock time** is the RTC's date at boot (`rtc.zig`) plus the
//! monotonic time since; 2026-01-01 if the RTC says nothing usable.

const std = @import("std");

const cpu = @import("../arch/x86_64/cpu.zig");
const hpet = @import("../drivers/hpet.zig");
const pm_timer = @import("../drivers/pm_timer.zig");
const rtc = @import("../drivers/rtc.zig");
const tsc_sync = @import("tsc_sync.zig");
const tsc_trust = @import("tsc_trust.zig");
const kvmclock = @import("../arch/x86_64/kvmclock.zig");
const acpi = @import("../firmware/acpi.zig");
const timer = @import("timer.zig");
const build_options = @import("build_options");

const log = std.log.scoped(.clock);

const SHIFT = 32;

/// What the monotonic clock is read from.
pub const Source = enum(u8) { hpet, tsc, kvmclock };

/// The clock's source, and the TSC's calibration. Written once at boot,
/// before any other CPU runs, and `source` again only to leave the TSC.
var source = std.atomic.Value(Source).init(.hpet);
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
/// The same, as taken when the clock was set up, and kept: the time the
/// system started, which the image's files have (`bootWallNanos`).
var boot_wall_ns: u64 = 0;
/// 2026-01-01, for a machine whose RTC says nothing usable.
const FALLBACK_EPOCH_SECONDS: u64 = 1_767_225_600;
const NS_PER_SEC: u64 = 1_000_000_000;

/// Busy-wait for at least `ns` nanoseconds on the clock's source. Does
/// not yield the CPU. (The LAPIC timer's calibration waits with it.)
pub fn sleepNs(ns: u64) void {
    const end = nanos() + ns;
    while (nanos() < end) std.atomic.spinLoopHint();
}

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

/// What the TSC can be on this machine (`tsc_trust.trust`), from what
/// the CPU says and the CPUs the firmware lists.
fn trustHere() tsc_trust.Trust {
    const v0 = cpu.cpuid(0, 0);
    const vendor = tsc_trust.vendorOf(v0.ebx, v0.edx, v0.ecx);
    const l1 = cpu.cpuid(1, 0);
    const fm = tsc_trust.familyModel(l1.eax);
    const invariant = invariantTsc();
    const constant = tsc_trust.constantRate(vendor, fm.family, fm.model, invariant);
    var levels: [8][2]u32 = undefined;
    var n: usize = 0;
    if (v0.eax >= 0x0B and cpu.cpuid(0x0B, 0).ebx != 0) {
        while (n < levels.len) {
            const l = cpu.cpuid(0x0B, @intCast(n));
            levels[n] = .{ l.eax, l.ecx };
            n += 1;
            if ((l.ecx >> 8) & 0xff == 0) break;
        }
    }
    const amd_ecx: ?u32 = if (vendor != .intel and cpu.cpuid(0x8000_0000, 0).eax >= 0x8000_0008) cpu.cpuid(0x8000_0008, 0).ecx else null;
    const shift = tsc_trust.packageShift(levels[0..n], amd_ecx, l1.ebx, l1.edx & (1 << 28) != 0);
    const package_count = tsc_trust.packages(acpi.cpu_ids[0..acpi.cpu_count], shift);
    const t = tsc_trust.trust(vendor, constant, invariant, hasTscAdjust(), package_count);
    log.info("TSC: {s} family {x} model {x}, {d} package(s), {s}constant rate: {s}", .{
        @tagName(vendor), fm.family, fm.model, package_count, if (constant) "" else "no ", @tagName(t),
    });
    return t;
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

/// Whether the CPU is Intel's: the TSC-rate leaves 0x15 and 0x16 are
/// Intel's (Linux checks the vendor the same way).
fn intelCpuid() bool {
    const v = cpu.cpuid(0, 0);
    // "GenuineIntel", as the vendor string's three registers hold it.
    return v.ebx == 0x756E_6547 and v.edx == 0x4965_6E69 and v.ecx == 0x6C65_746E;
}

/// The TSC's rate from the CPUID's leaves, as Linux's `native_calibrate_tsc`
/// does: leaf 0x15 gives the ratio of the TSC to the core crystal (the
/// denominator in EAX, the numerator in EBX) and, where it reports one
/// (ECX), the crystal's frequency in Hz; leaf 0x16 gives the processor's
/// base frequency in MHz, and the TSC runs at it. Null where the leaves
/// say nothing.
fn tscRateCpuid() ?u64 {
    if (!intelCpuid()) return null;
    if (cpu.cpuid(0, 0).eax < 0x15) return null;
    const r15 = cpu.cpuid(0x15, 0);
    if (r15.eax == 0 or r15.ebx == 0) return null; // no ratio
    if (r15.ecx != 0) {
        // The crystal reported: the rate follows from the ratio.
        return @intCast(@as(u128, r15.ecx) * r15.ebx / r15.eax);
    }
    if (cpu.cpuid(0, 0).eax < 0x16) return null;
    const r16 = cpu.cpuid(0x16, 0);
    if (r16.eax == 0) return null;
    // The base frequency: the TSC runs at it (Linux takes the crystal
    // from the two leaves the same way, to the same rate).
    return @as(u64, r16.eax) * 1_000_000;
}

/// The TSC's rate measured against the PM timer: five windows of 10 ms
/// of PM timer time, the TSC counted in each, and the middle rate kept --
/// a stop of the CPU by its host (KVM) inside a window puts that window's
/// rate off, and the median of five takes two of them out. Null where
/// there is no PM timer or it does not run.
fn tscRatePmTimer() ?u64 {
    if (!pm_timer.present) return null;
    var rates: [5]u64 = undefined;
    var n: usize = 0;
    while (n < rates.len) {
        const want: u32 = @intCast(pm_timer.HZ / 100); // ~10 ms of ticks
        const p1 = pm_timer.raw();
        const t1 = rdtsc();
        var p2 = p1;
        var spins: u32 = 0;
        while (((p2 -% p1) & pm_timer.MASK) < want) {
            p2 = pm_timer.raw();
            std.atomic.spinLoopHint();
            spins += 1;
            if (spins > 10_000_000) return null; // the counter does not run
        }
        const t2 = rdtsc();
        rates[n] = @intCast(@as(u128, t2 -% t1) * pm_timer.HZ / ((p2 -% p1) & pm_timer.MASK));
        n += 1;
    }
    // The median of five, by insertion sort. Not `std.mem.sort`: for this
    // it pulls in a block sort whose frame is over twelve kilobytes
    // (`sort.block`, check-frames: 12752 bytes) -- a kernel stack that
    // big in one frame steps over the guard page.
    for (1..rates.len) |i| {
        const v = rates[i];
        var j = i;
        while (j > 0 and rates[j - 1] > v) : (j -= 1) {
            rates[j] = rates[j - 1];
        }
        rates[j] = v;
    }
    return rates[rates.len / 2];
}

/// Calibrate the TSC -- against the HPET where there is one (over 50 ms),
/// else from the CPUID's leaves and where those say nothing against the
/// PM timer -- and read the RTC. Once, on the boot CPU, after `hpet.init`
/// and `pm_timer.init`.
pub fn init() void {
    kvm = kvmclock.init();
    {
        var t1: u64 = 0; // the TSC at the end of the measurement
        var ref_ns: u64 = 0; // the clock's reading there: where the HPET's is, else 0
        var hz: u64 = 0; // the TSC's rate the measurement gave

        if (hpet.present) {
            const a = tscBesideHpet();
            hpet.sleepNs(50_000_000);
            const b = tscBesideHpet();
            t1 = b.tsc;
            ref_ns = b.hpet;
            const ticks = b.tsc -% a.tsc;
            const ns = b.hpet - a.hpet;
            if (ticks > 0 and ns > 0) hz = @intCast(@as(u128, ticks) * NS_PER_SEC / ns);
        } else {
            hz = tscRateCpuid() orelse tscRatePmTimer() orelse 0;
        }

        // The rate, whether or not the TSC can be the clock: what the
        // counters of CPU time, kept in TSC cycles, are turned into time
        // with (`cycleHz`). Where the TSC is not invariant this is only
        // roughly right, as Linux's accounting is then too.
        if (hz != 0) {
            cycle_hz = hz;
            mult = @intCast((@as(u128, NS_PER_SEC) << SHIFT) / hz);
            base_tsc = t1;
            base_ns = ref_ns;
        }
        if (kvm) {
            // KVM's time, counted from where the clock's is.
            kvm_offset = ref_ns -% kvmclock.timeAt(t1);
        }
        const trust = trustHere();
        if (invariantTsc() and hz != 0) {
            tsc_hz = hz;
            if (kvm and !kvmclock.tscStable()) {
                source.store(.kvmclock, .release);
                log.info("TSC: invariant, {d} MHz; KVM does not say the CPUs' TSCs are in step: the monotonic clock is kvmclock", .{hz / 1_000_000});
            } else {
                source.store(.tsc, .release);
                watched = trust == .watched and hpet.present;
                log.info("TSC: invariant, {d} MHz, the monotonic clock{s}{s}", .{
                    hz / 1_000_000,
                    if (kvm) " (KVM keeps the CPUs' TSCs in step)" else "",
                    if (watched) ", watched against the HPET" else "",
                });
            }
        } else if (kvm) {
            source.store(.kvmclock, .release);
            log.info("TSC: not invariant; the monotonic clock is kvmclock", .{});
        } else if (hpet.present and hz != 0 and trust != .unsynchronized) {
            // As Linux: rated above the HPET, and watched against it.
            source.store(.tsc, .release);
            watched = true;
            log.info("TSC: not invariant, {d} MHz; the monotonic clock, watched against the HPET", .{hz / 1_000_000});
        } else if (hpet.present) {
            log.info("TSC: not invariant{s}; the monotonic clock is the HPET", .{if (trust == .unsynchronized) " and taken to be out of step between packages" else ""});
        } else if (hz != 0) {
            // No HPET and the TSC not invariant: the TSC is the clock,
            // which may drift -- the machine has nothing better.
            source.store(.tsc, .release);
            log.warn("TSC: not invariant and no HPET; the monotonic clock is the TSC, which may drift", .{});
        } else {
            @panic("no HPET, no PM timer, and the TSC's rate unknown; the machine has no clock");
        }
    }

    const now_ns = nanos();
    const secs = rtc.readUnixSeconds() orelse blk: {
        log.warn("RTC: no usable date; the wall clock starts at 2026-01-01", .{});
        break :blk FALLBACK_EPOCH_SECONDS;
    };
    wall_offset_ns = secs * NS_PER_SEC -| now_ns;
    boot_wall_ns = wall_offset_ns;
}

/// Nanoseconds since boot (more exactly: since the HPET started), on any
/// CPU, never less than a moment before on any CPU.
pub fn nanos() u64 {
    return switch (source.load(.acquire)) {
        .tsc => tscNanos(),
        .kvmclock => kvmNanos(),
        .hpet => hpetNanos(),
    };
}

/// What is added to the HPET's time (wrapping: it may be negative) where
/// the TSC was left for it after bring-up, for the time to go on from
/// where the TSC's was; and whether that happened. Written before the
/// source is (`disableTsc`), read after it.
var hpet_offset: u64 = 0;
var hpet_floored = false;
/// The latest time `hpetNanos` gave on any CPU, once the TSC was left.
var hpet_last = std.atomic.Value(u64).init(0);

/// The HPET's time. Where the TSC was the clock before, never earlier
/// than any time given since it was left: a reading of the TSC begun
/// before that on another CPU may come out a moment later than the
/// HPET's first.
fn hpetNanos() u64 {
    const raw = hpet.nanos() +% hpet_offset;
    if (!hpet_floored) return raw;
    var last = hpet_last.load(.acquire);
    while (raw > last) last = hpet_last.cmpxchgWeak(last, raw, .acq_rel, .acquire) orelse return raw;
    return last;
}

fn tscNanos() u64 {
    const d = rdtsc() -% base_tsc;
    return base_ns + @as(u64, @intCast((@as(u128, d) * mult) >> SHIFT));
}

/// Whether kvmclock is there (`kvmclock.init`), and what is added to its
/// time to count from where the HPET's does.
var kvm = false;
var kvm_offset: u64 = 0;
/// The latest time `kvmNanos` gave on any CPU.
var kvm_last = std.atomic.Value(u64).init(0);

/// kvmclock's time, never earlier than any it gave before on any CPU:
/// KVM's readings on two CPUs are not in step where it does not keep
/// their TSCs in step, so the latest is kept in one place every CPU
/// reads and moves forward, and a reading behind it gives it instead
/// (Linux's `pvclock_clocksource_read`). Programs cannot share that
/// value, so they make the system call (`vdsoState`).
fn kvmNanos() u64 {
    const flags = cpu.saveAndDisableInterrupts();
    const raw = if (kvmclock.readyHere()) kvmclock.read(rdtsc) +% kvm_offset else tscNanos(); // (a CPU coming up, before `syncCpu`)
    cpu.restoreInterrupts(flags);
    var last = kvm_last.load(.acquire);
    while (raw > last) last = kvm_last.cmpxchgWeak(last, raw, .acq_rel, .acquire) orelse return raw;
    return last;
}

/// The TSC's value `ns` nanoseconds from now on this CPU, for a timer set
/// by TSC deadline (`apic.timerOneShot`). Where the TSC is invariant
/// (`tscHz`), whether or not it is the clock: only this CPU's TSC counts.
pub fn tscAfter(ns: u64) u64 {
    const cycles: u64 = @intCast(@min(@as(u128, ns) * tsc_hz / NS_PER_SEC, std.math.maxInt(u64) / 2));
    return rdtsc() +| cycles;
}

/// Nanoseconds since 1970: the wall clock.
pub fn wallNanos() u64 {
    return wall_offset_ns + nanos();
}

/// When the system started, in nanoseconds since 1970: one value, taken
/// once, so that what has that time (the image's files, `btime`) is
/// the same at every look. (`wallNanos() - nanos()` is not: the two
/// readings are moments apart.)
pub fn bootWallNanos() u64 {
    return boot_wall_ns;
}

/// Whether the monotonic clock is the TSC (for tests and the boot log).
pub fn usingTsc() bool {
    return source.load(.acquire) == .tsc;
}

/// What the monotonic clock is read from.
pub fn clockSource() Source {
    return source.load(.acquire);
}

/// The TSC's rate in Hz where it is invariant, 0 where not: for what
/// counts time in one CPU's TSC (a timer's deadline, polling, cycles
/// counted), which holds whether or not the CPUs' TSCs are in step and
/// the TSC is the clock.
pub fn tscHz() u64 {
    return tsc_hz;
}

/// kvmclock's time as `nanos` gives it there, or null where there is no
/// kvmclock (for the tests: under KVM, whatever the clock is).
pub fn kvmclockNanos() ?u64 {
    return if (kvm) kvmNanos() else null;
}

// The TSCs of the CPUs, in step (`tsc_sync.zig` makes what of the readings)

/// How long the boot CPU and a CPU coming up read their TSCs in turn
/// (`syncCpu`): 2 ms, Linux's `loop_timeout` for a CPU that shares its
/// package with others.
const SYNC_NS = 2_000_000;
/// Where the two CPUs are in a run (`tsc_sync.Handshake`).
var sync_step: tsc_sync.Handshake = .{};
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
            if (sync_step.over()) return;
        } else if (now -% start > cycles) {
            sync_step.end();
            return;
        }
    }
}

/// The boot CPU's half of `syncCpu`, called again and again while it
/// waits for a CPU to come up.
pub fn answerSync() void {
    if (!sync_step.pending()) return;
    sync_last = 0;
    sync_last_new = false;
    sync_run = .{};
    sync_step.begin();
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
/// come out earlier than the other CPU's before it. That bounds the
/// offset by how fast the lock goes between these two CPUs now, not
/// between any two at any time (the file's header). On a machine of its own, where the CPU has `IA32_TSC_ADJUST`, a
/// TSC out of step is moved by the offset measured (`tsc_sync.Run.offset`)
/// and checked again, once, as Linux does; if any reading is still out of
/// order, or it cannot be moved, the TSC is not the clock, here or
/// anywhere. Under a hypervisor it is not moved: a virtual CPU out of
/// step at all, or one KVM does not say is in step, and the clock is
/// kvmclock (or the HPET). A run in which the lock did not go both ways
/// is made again. Under KVM this CPU's kvmclock is set up first, whatever
/// the clock is.
pub fn syncCpu(apic_id: u32) void {
    if (kvm and !kvmclock.initCpu()) disableTsc("a CPU has no kvmclock");
    if (!usingTsc()) return;
    if (kvm and !kvmclock.tscStable()) {
        disableTsc("KVM does not say a CPU's TSC is in step");
        return;
    }
    const can_move = hasTscAdjust() and !underHypervisor();
    var moved: i64 = 0;
    var runs: u32 = 0;
    var run: tsc_sync.Run = .{};
    while (true) {
        sync_step.ask();
        // (Taken up, not necessarily still being read: this CPU may have
        // been stopped by its host past the boot CPU's whole part.)
        while (!sync_step.begun()) std.atomic.spinLoopHint();
        warpLoop(true);
        run = sync_run;
        sync_step.finish();
        runs += 1;
        if (run.warped()) log.warn("TSC: CPU with APIC ID {d} out of step with the boot CPU: {d} ns behind, {d} ns ahead", .{ apic_id, cyclesToNs(run.behind()), cyclesToNs(run.ahead()) });
        switch (tsc_sync.verdict(run, runs, moved != 0, can_move)) {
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
    disableTsc(if (run.complete())
        "a CPU's TSC is out of step with the boot CPU's"
    else
        "a CPU's TSC could not be checked against the boot CPU's (the lock never went both ways in a run)");
}

/// Whether the kernel runs under a hypervisor (CPUID.01H:ECX bit 31).
fn underHypervisor() bool {
    return cpu.cpuid(1, 0).ecx & (1 << 31) != 0;
}

/// Leave the TSC for kvmclock where there is one, else the HPET, on every
/// CPU, saying why: while CPUs come up, or when the watch sees it part
/// from the HPET (`watchLook`). Once; the time goes on from where the
/// TSC's is, and programs make the system call from then on.
pub fn disableTsc(why: []const u8) void {
    if (source.load(.acquire) != .tsc) return;
    if (leaving.swap(true, .acq_rel)) return;
    // Programs make the system call first, and the kernel leaves the
    // TSC only then: a program that read the kernel's new time can no
    // longer read the TSC's after it, which may be behind by the drift
    // that made it be left (`vdsoState` says no TSC while `leaving`).
    @import("vdso.zig").update();
    const flags = cpu.saveAndDisableInterrupts();
    const to: Source = if (kvm) .kvmclock else .hpet;
    // The new clock read first and the TSC after it, and the new clock
    // set to the TSC's time then: from that moment on it is never behind
    // the TSC (it may be ahead by how long the two readings took, a step
    // forward of a few microseconds), so no time the TSC gave on any CPU
    // before the switch is later than one the new clock gives after it.
    // (The TSC read first and the HPET after, the HPET's time came out
    // behind by the HPET's read, microseconds under the emulator, and a
    // program saw the time go back: the case "the TSC left for the
    // HPET", 1 run in 50 on four CPUs.)
    if (to == .kvmclock) {
        // Moved forward to the TSC's time where KVM's is behind; held by
        // the latest value given (`kvmNanos`) where it is ahead.
        const k: ?u64 = if (kvmclock.readyHere()) kvmclock.timeAt(rdtsc()) +% kvm_offset else null;
        const now = tscNanos();
        left_at = now;
        if (k) |kv| {
            if (now > kv) kvm_offset +%= now - kv;
        }
        _ = kvm_last.fetchMax(now, .acq_rel);
    } else {
        const h = hpet.nanos();
        const now = tscNanos();
        left_at = now;
        hpet_offset = now -% h;
        hpet_last.store(now, .release);
        hpet_floored = true;
    }
    source.store(to, .release);
    cpu.restoreInterrupts(flags);
    log.warn("TSC: {s}; the monotonic clock is {s}", .{ why, if (to == .kvmclock) "kvmclock" else "the HPET" });
}

/// Set once the TSC is being left (`disableTsc`), so that it is left once.
var leaving = std.atomic.Value(bool).init(false);
/// The TSC's time when it was left (0: not left).
var left_at: u64 = 0;

// The watch over the TSC (`tsc_trust.Watch`), on the boot CPU

/// Whether the TSC is to be watched while it is the clock.
var watched = false;
var watch: tsc_trust.Watch = .{};
var watch_timer: timer.Timer = .{ .callback = &watchLook };
/// Test kernel: from what TSC time on the watch reads the TSC as running
/// a fifth fast (`testSkewWatch`); 0 for not.
var watch_skew_from = std.atomic.Value(u64).init(0);

/// Start the watch where the TSC is the clock and is to be watched. Once,
/// on the boot CPU, once the CPUs are up and timers run.
pub fn startWatch() void {
    if (!watched or !usingTsc()) return;
    log.info("TSC: watched against the HPET every {d} ms", .{tsc_trust.Watch.INTERVAL_NS / 1_000_000});
    timer.addAt(&watch_timer, nanos() + tsc_trust.Watch.INTERVAL_NS);
}

/// Whether the watch runs (for the tests).
pub fn watching() bool {
    return watched and usingTsc();
}

const WatchReader = struct {
    pub fn read(_: WatchReader) tsc_trust.Watch.Reading {
        const wd0 = hpet.nanos();
        const cs = if (comptime build_options.is_test) testSkewed(tscNanos()) else tscNanos();
        const wd1 = hpet.nanos();
        return .{ .wd0 = wd0, .cs = cs, .wd1 = wd1 };
    }
};

/// One look, in the boot CPU's timer interrupt: the TSC left if it parted
/// from the HPET, else the next look armed.
fn watchLook(_: *timer.Timer) void {
    if (!usingTsc()) return;
    switch (watch.check(WatchReader{})) {
        .skewed => {
            log.warn("TSC: {d} ns over the last look, the HPET {d} ns", .{ watch.cs_delta, watch.wd_delta });
            disableTsc("it parted from the HPET");
            return;
        },
        .ok, .reset, .timeout => {},
    }
    timer.addAt(&watch_timer, nanos() + tsc_trust.Watch.INTERVAL_NS);
}

/// Test kernel: make the TSC, as the watch reads it, run a fifth faster
/// from now on, as a TSC that parted from the HPET would: whenever the
/// watch looks (and however often a look counts for nothing), the time
/// since its last look is a fifth longer than the HPET's.
pub fn testSkewWatch() void {
    comptime std.debug.assert(build_options.is_test);
    watch_skew_from.store(tscNanos(), .monotonic);
}

fn testSkewed(cs: u64) u64 {
    const from = watch_skew_from.load(.monotonic);
    return if (from != 0 and cs > from) cs + (cs - from) / 5 else cs;
}

/// When the TSC was left, by the clock after it; 0 if it was not.
pub fn testLeftAt() u64 {
    comptime std.debug.assert(build_options.is_test);
    return left_at;
}

/// Test kernel: the TSC made the clock again after the watch left it,
/// going on from the time now, and watched again, for the cases after.
pub fn testRestoreTsc() void {
    comptime std.debug.assert(build_options.is_test);
    watch_skew_from.store(0, .monotonic);
    if (usingTsc()) return;
    const flags = cpu.saveAndDisableInterrupts();
    const now = nanos();
    base_tsc = rdtsc();
    base_ns = now + 1;
    left_at = 0;
    watch = .{};
    source.store(.tsc, .release);
    leaving.store(false, .release);
    cpu.restoreInterrupts(flags);
    @import("vdso.zig").update();
    _ = timer.cancel(&watch_timer);
    timer.addAt(&watch_timer, nanos() + tsc_trust.Watch.INTERVAL_NS);
}

/// What the vDSO computes the time from (`vdso.zig`): the TSC's base and
/// rate as `nanos` uses them, and the wall clock's offset.
pub fn vdsoState() struct { tsc: bool, tsc_base: u64, ns_base: u64, mult: u64, shift: u32, realtime_offset: i64 } {
    return .{
        .tsc = usingTsc() and !leaving.load(.acquire),
        .tsc_base = base_tsc,
        .ns_base = base_ns,
        .mult = mult,
        .shift = SHIFT,
        .realtime_offset = @intCast(wall_offset_ns),
    };
}
