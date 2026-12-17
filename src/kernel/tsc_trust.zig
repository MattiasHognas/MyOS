//! Whether the TSC may be the clock, and the watch over it while it is,
//! as Linux decides both (`arch/x86/kernel/tsc.c`, the vendors' files in
//! `arch/x86/kernel/cpu/`, and the clocksource watchdog of
//! `kernel/time/clocksource.c`): pure functions of what the CPU says and
//! of readings, with no kernel dependencies, tested on the host.
//!
//! **A constant rate.** A TSC that runs at one rate whatever the CPU's
//! speed (Linux's `constant_tsc`) is one the CPU says is invariant (CPUID
//! 0x80000007, EDX bit 8), or one of a vendor and family Linux knows to
//! have it without saying so: Intel's Pentium 4 from Prescott to Cedar
//! Mill and its family 6 from Yonah to Ivy Bridge, Centaur's from family
//! 6 model 15 on, every Zhaoxin. AMD's and Hygon's only by the CPUID bit.
//!
//! **Out of step.** A TSC without a constant rate is taken to be out of
//! step between packages on any vendor but Intel (Linux's
//! `unsynchronized_tsc`): there the TSC is not the clock at all. Within
//! one package it is, as it is on Intel's: QEMU's emulated CPU (`-cpu
//! max` without KVM: AuthenticAMD, family 0, no invariant TSC) with all
//! its virtual CPUs in one socket is such a machine.
//!
//! **Watched.** A TSC the CPU says is invariant, that has
//! `IA32_TSC_ADJUST` to show a change made to it, on at most four
//! packages, is trusted as it is (Linux's `tsc_disable_clocksource_watchdog`).
//! Any other TSC that is the clock is watched (`Watch`): every half second
//! the time it gave since the last look is compared with the HPET's,
//! and a TSC that parts from it is left for good.

const std = @import("std");

/// The CPU's maker, from CPUID's vendor string.
pub const Vendor = enum { intel, amd, hygon, centaur, zhaoxin, other };

/// The vendor whose string CPUID leaf 0 gives in EBX, EDX and ECX.
pub fn vendorOf(ebx: u32, edx: u32, ecx: u32) Vendor {
    var s: [12]u8 = undefined;
    std.mem.writeInt(u32, s[0..4], ebx, .little);
    std.mem.writeInt(u32, s[4..8], edx, .little);
    std.mem.writeInt(u32, s[8..12], ecx, .little);
    const names = [_]struct { []const u8, Vendor }{
        .{ "GenuineIntel", .intel },
        .{ "AuthenticAMD", .amd },
        .{ "HygonGenuine", .hygon },
        .{ "CentaurHauls", .centaur },
        .{ "  Shanghai  ", .zhaoxin },
    };
    for (names) |n| if (std.mem.eql(u8, &s, n[0])) return n[1];
    return .other;
}

/// The family and model CPUID leaf 1's EAX gives, as Linux reads them
/// (`x86_family`, `x86_model`): the extended family added to family 15,
/// the extended model put above the model from family 6 on.
pub fn familyModel(eax: u32) struct { family: u32, model: u32 } {
    var family = (eax >> 8) & 0xf;
    if (family == 0xf) family += (eax >> 20) & 0xff;
    var model = (eax >> 4) & 0xf;
    if (family >= 6) model += ((eax >> 16) & 0xf) << 4;
    return .{ .family = family, .model = model };
}

/// Whether the TSC runs at a constant rate (Linux's `constant_tsc`).
pub fn constantRate(vendor: Vendor, family: u32, model: u32, invariant: bool) bool {
    if (invariant) return true;
    return switch (vendor) {
        .intel => (family == 15 and model >= 0x03 and model <= 0x06) or
            (family == 6 and model >= 0x0e and model <= 0x3a),
        .centaur => (family == 6 and model >= 0xf) or family >= 7,
        .zhaoxin => family >= 6,
        .amd, .hygon, .other => false,
    };
}

/// How far to shift an APIC ID for its package's number, from what the
/// CPU says of its topology: the last level of leaf 0x0B (its EAX bits
/// 4..0 at the level whose type, ECX bits 15..8, is the last before 0),
/// else AMD's `ApicIdSize` (leaf 0x80000008, ECX bits 15..12) or the
/// number of cores there (bits 7..0, plus one), else the logical
/// processors of leaf 1 (EBX bits 23..16). `levels` is leaf 0x0B's EAX
/// and ECX by subleaf, empty where there is none.
pub fn packageShift(levels: []const [2]u32, amd_ecx: ?u32, leaf1_ebx: u32, htt: bool) u5 {
    var shift: ?u5 = null;
    for (levels) |l| {
        if ((l[1] >> 8) & 0xff == 0) break; // no further level
        shift = @truncate(l[0] & 0x1f);
    }
    if (shift) |s| return s;
    if (amd_ecx) |ecx| {
        const size: u5 = @truncate((ecx >> 12) & 0xf);
        if (size != 0) return size;
        return bitsFor((ecx & 0xff) + 1);
    }
    if (htt) return bitsFor((leaf1_ebx >> 16) & 0xff);
    return 0;
}

/// The bits it takes to number `n` things (0 for one or none).
fn bitsFor(n: u32) u5 {
    if (n <= 1) return 0;
    return @intCast(32 - @clz(n - 1));
}

/// How many packages the CPUs with these APIC IDs are on.
pub fn packages(ids: []const u8, shift: u5) u32 {
    var seen: std.StaticBitSet(256) = .empty;
    var n: u32 = 0;
    for (ids) |id| {
        const p = @as(u32, id) >> shift;
        if (!seen.isSet(p)) {
            seen.set(p);
            n += 1;
        }
    }
    return @max(n, 1);
}

/// What the TSC can be.
pub const Trust = enum {
    /// Not the clock: its CPUs' TSCs are taken to be out of step.
    unsynchronized,
    /// The clock, watched against the HPET (`Watch`).
    watched,
    /// The clock, not watched.
    trusted,
};

/// What the TSC can be on this machine, as Linux decides it
/// (`unsynchronized_tsc`, `check_system_tsc_reliable`). `invariant` is
/// CPUID's bit (constant and not stopped in sleep states, Linux's
/// `constant_tsc` and `nonstop_tsc` both).
pub fn trust(vendor: Vendor, constant: bool, invariant: bool, tsc_adjust: bool, package_count: u32) Trust {
    if (!constant and vendor != .intel and package_count > 1) return .unsynchronized;
    if (constant and invariant and tsc_adjust and package_count <= 4) return .trusted;
    return .watched;
}

/// The watch over the TSC (Linux's clocksource watchdog, its check of
/// the rate): each look reads the HPET, the TSC's time and the HPET
/// again, and compares the time each gave since the last look. They may
/// differ by 1/256 of it (Linux's 4000 ppm for a clock not calibrated as
/// closely as its own refined calibration does, over a second: this one
/// is calibrated over 50 ms) and by how long the reading took. A reading
/// that took over 50 µs (a virtual CPU stopped by its host in between)
/// is made again, up to three times; then the look counts for nothing
/// and the next starts afresh.
pub const Watch = struct {
    /// The HPET's and the TSC's time at the last look, in nanoseconds.
    wd_last: u64 = 0,
    cs_last: u64 = 0,
    /// Whether there was a last look to compare with.
    primed: bool = false,
    /// What the last look compared: the time each gave since the one before.
    wd_delta: u64 = 0,
    cs_delta: u64 = 0,

    /// The longest a reading may take (Linux's `WATCHDOG_READOUT_MAX_NS`).
    pub const READ_MAX_NS: u64 = 50_000;
    /// Readings tried at each look (`WATCHDOG_FREQ_RETRIES`).
    pub const TRIES = 3;
    /// How often it looks (`WATCHDOG_INTERVAL`).
    pub const INTERVAL_NS: u64 = 500_000_000;

    pub const Reading = struct { wd0: u64, cs: u64, wd1: u64 };

    pub const Verdict = enum {
        /// The two kept time together.
        ok,
        /// A first look, or one after a look that counted for nothing.
        reset,
        /// No reading was quick enough.
        timeout,
        /// The TSC parted from the HPET: it is not to be the clock.
        skewed,
    };

    /// One look; `reader.read()` gives a `Reading`.
    pub fn check(self: *Watch, reader: anytype) Verdict {
        for (0..TRIES) |_| {
            const r: Reading = reader.read();
            const took = r.wd1 -| r.wd0;
            if (took > READ_MAX_NS) continue;
            const wd_last = self.wd_last;
            const cs_last = self.cs_last;
            self.wd_last = r.wd0;
            self.cs_last = r.cs;
            if (!self.primed) {
                self.primed = true;
                return .reset;
            }
            const wd_delta = r.wd0 -% wd_last;
            const cs_delta = r.cs -% cs_last;
            self.wd_delta = wd_delta;
            self.cs_delta = cs_delta;
            // (A time that went back is as far off as one can be.)
            if (@as(i64, @bitCast(wd_delta)) < 0 or @as(i64, @bitCast(cs_delta)) < 0) return .skewed;
            const most = @max(wd_delta, cs_delta);
            const apart = if (wd_delta > cs_delta) wd_delta - cs_delta else cs_delta - wd_delta;
            if (apart < (most >> 8) + took) return .ok;
            return .skewed;
        }
        self.primed = false;
        return .timeout;
    }
};

// Tests

const testing = std.testing;

test "vendor strings" {
    // "GenuineIntel" and "AuthenticAMD" as CPUID leaf 0 gives them.
    try testing.expectEqual(Vendor.intel, vendorOf(0x756E_6547, 0x4965_6E69, 0x6C65_746E));
    try testing.expectEqual(Vendor.amd, vendorOf(0x6874_7541, 0x6974_6E65, 0x444D_4163));
    try testing.expectEqual(Vendor.other, vendorOf(0, 0, 0));
}

test "family and model as Linux reads them" {
    // QEMU's `-cpu max` without KVM: EAX 0, family 0.
    try testing.expectEqual(@as(u32, 0), familyModel(0).family);
    // Ivy Bridge (family 6, model 0x3a): 0x000306A9.
    const ivb = familyModel(0x0003_06A9);
    try testing.expectEqual(@as(u32, 6), ivb.family);
    try testing.expectEqual(@as(u32, 0x3a), ivb.model);
    // Zen 5 (family 0x1a): 0x00B40F40, extended family 0x0b.
    try testing.expectEqual(@as(u32, 0x1a), familyModel(0x00B4_0F40).family);
}

test "a constant rate by CPUID, or by vendor and family as Linux takes it" {
    try testing.expect(constantRate(.amd, 0x1a, 0x44, true));
    try testing.expect(!constantRate(.amd, 0, 0, false)); // QEMU's `-cpu max`
    try testing.expect(!constantRate(.amd, 0x17, 0x31, false)); // AMD: only by the bit
    try testing.expect(constantRate(.intel, 6, 0x0e, false)); // Yonah
    try testing.expect(constantRate(.intel, 6, 0x3a, false)); // Ivy Bridge
    try testing.expect(!constantRate(.intel, 6, 0x3c, false)); // Haswell: by the bit
    try testing.expect(!constantRate(.intel, 6, 0x0d, false));
    try testing.expect(constantRate(.intel, 15, 0x03, false)); // Prescott
    try testing.expect(!constantRate(.intel, 15, 0x02, false));
    try testing.expect(constantRate(.centaur, 6, 0xf, false));
    try testing.expect(constantRate(.zhaoxin, 7, 0, false));
}

test "packages from the topology and the APIC IDs" {
    // QEMU's -smp 4 in one socket: leaf 0x0B's levels SMT (shift 0) and
    // core (shift 2), then none.
    const levels = [_][2]u32{ .{ 0, 0x100 }, .{ 2, 0x201 }, .{ 0, 1 } };
    const shift = packageShift(&levels, null, 0, false);
    try testing.expectEqual(@as(u5, 2), shift);
    try testing.expectEqual(@as(u32, 1), packages(&.{ 0, 1, 2, 3 }, shift));
    // Two sockets of two: IDs 0, 1 and 2, 3 with shift 1.
    try testing.expectEqual(@as(u32, 2), packages(&.{ 0, 1, 2, 3 }, 1));
    // AMD without leaf 0x0B: ApicIdSize 3.
    try testing.expectEqual(@as(u5, 3), packageShift(&.{}, 0x3007, 0, false));
    // Nor ApicIdSize: 2 cores take one bit.
    try testing.expectEqual(@as(u5, 1), packageShift(&.{}, 0x0001, 0, false));
    // Only leaf 1: 4 logical processors, two bits.
    try testing.expectEqual(@as(u5, 2), packageShift(&.{}, null, 4 << 16, true));
    try testing.expectEqual(@as(u5, 0), packageShift(&.{}, null, 4 << 16, false));
    try testing.expectEqual(@as(u32, 1), packages(&.{}, 0));
}

test "what the TSC can be" {
    // QEMU's `-cpu max`, one socket: the clock, watched.
    try testing.expectEqual(Trust.watched, trust(.amd, false, false, false, 1));
    // The same on two sockets: out of step.
    try testing.expectEqual(Trust.unsynchronized, trust(.amd, false, false, false, 2));
    // Intel's are taken to be in step across packages.
    try testing.expectEqual(Trust.watched, trust(.intel, false, false, false, 2));
    // Invariant with IA32_TSC_ADJUST on up to four packages: trusted.
    try testing.expectEqual(Trust.trusted, trust(.amd, true, true, true, 4));
    try testing.expectEqual(Trust.watched, trust(.amd, true, true, true, 5));
    try testing.expectEqual(Trust.watched, trust(.amd, true, true, false, 1));
    // A constant rate by family alone (it may stop in sleep): watched.
    try testing.expectEqual(Trust.watched, trust(.intel, true, false, true, 1));
}

const Script = struct {
    readings: []const Watch.Reading,
    at: usize = 0,
    fn read(self: *Script) Watch.Reading {
        const r = self.readings[self.at];
        self.at += 1;
        return r;
    }
};

test "the watch: in step, a slow reading, a TSC that parts" {
    var w: Watch = .{};
    var s: Script = .{
        .readings = &.{
            .{ .wd0 = 1000, .cs = 1010, .wd1 = 1020 }, // first: reset
            // Half a second later, 1 ms apart: within 500 ms / 256 (1.95 ms).
            .{ .wd0 = 500_001_000, .cs = 501_001_010, .wd1 = 500_001_020 },
            // Too slow twice, then quick: 2.5 ms apart now, and so parted.
            .{ .wd0 = 1_000_000_000, .cs = 0, .wd1 = 1_000_060_000 },
            .{ .wd0 = 1_000_100_000, .cs = 0, .wd1 = 1_000_200_000 },
            .{ .wd0 = 1_000_300_000, .cs = 1_003_800_010, .wd1 = 1_000_300_020 },
        },
    };
    try testing.expectEqual(Watch.Verdict.reset, w.check(&s));
    try testing.expectEqual(Watch.Verdict.ok, w.check(&s));
    try testing.expectEqual(Watch.Verdict.skewed, w.check(&s));
}

test "the watch: no quick reading, and it starts afresh" {
    var w: Watch = .{};
    var s: Script = .{
        .readings = &.{
            .{ .wd0 = 0, .cs = 0, .wd1 = 10 },
            .{ .wd0 = 100, .cs = 100, .wd1 = 100_000 },
            .{ .wd0 = 200_000, .cs = 0, .wd1 = 300_000 },
            .{ .wd0 = 400_000, .cs = 0, .wd1 = 500_000 },
            // A stop of 10 s in between: compared with nothing, so no verdict.
            .{ .wd0 = 10_000_000_000, .cs = 20_000_000_000, .wd1 = 10_000_000_010 },
            .{ .wd0 = 10_500_000_000, .cs = 20_500_000_000, .wd1 = 10_500_000_010 },
        },
    };
    try testing.expectEqual(Watch.Verdict.reset, w.check(&s));
    try testing.expectEqual(Watch.Verdict.timeout, w.check(&s));
    try testing.expectEqual(Watch.Verdict.reset, w.check(&s));
    try testing.expectEqual(Watch.Verdict.ok, w.check(&s));
}

test "the watch: a time that went back" {
    var w: Watch = .{};
    var s: Script = .{ .readings = &.{
        .{ .wd0 = 1_000_000, .cs = 5_000_000, .wd1 = 1_000_010 },
        .{ .wd0 = 2_000_000, .cs = 4_000_000, .wd1 = 2_000_010 },
    } };
    try testing.expectEqual(Watch.Verdict.reset, w.check(&s));
    try testing.expectEqual(Watch.Verdict.skewed, w.check(&s));
}
