//! Memory types: the page attribute table (PAT) every CPU is given, how a
//! page-table entry names one of its entries, and what the firmware's
//! MTRRs make of the type a page asks for. Pure functions of numbers; no
//! kernel dependencies, tested on the host. `pat.zig` reads the CPU.
//!
//! A leaf entry picks one of the PAT's eight entries with three bits: PWT
//! (bit 3) and PCD (bit 4) as the low two, and the PAT bit as the high
//! one. That bit is bit 7 in an entry of a 4 KiB page, but bit 12 in an
//! entry of a 2 MiB page, where bit 7 says the entry is a 2 MiB page.
//!
//! The table is Linux's (`arch/x86/mm/pat/memtype.c`): write-back,
//! write-combining, UC-, uncached, then write-back, write-protect, UC-,
//! write-through. Entries 0, 2 and 3 keep the meaning they have at power-on
//! and without a PAT (PWT and PCD alone): write-back for ordinary memory,
//! uncached for device registers (PCD and PWT, `vmm.mapMmio`). Entry 1,
//! write-through at power-on, is write-combining: so a write-combining
//! mapping needs no PAT bit, and is the same in both sizes of page.
//! Changed are entries 1, 5 and 7, which no mapping of the kernel used
//! when they are changed (see `pat.zig` for what that allows).

/// A memory type, as the PAT and the MTRRs encode it.
pub const Type = enum(u8) {
    /// Uncached: every access goes to memory, in order (device registers).
    uc = 0,
    /// Write-combining: not cached; writes are gathered in the CPU's
    /// buffers and go out in bursts, in no fixed order (framebuffers).
    wc = 1,
    /// Write-through: cached for reads, every write goes to memory too.
    wt = 4,
    /// Write-protect: cached for reads, writes go to memory uncached.
    wp = 5,
    /// Write-back: cached (ordinary memory).
    wb = 6,
    /// Uncached, unless an MTRR says write-combining (PAT only).
    uc_minus = 7,
    _,

    pub fn name(t: Type) []const u8 {
        return switch (t) {
            .uc => "uncached",
            .wc => "write-combining",
            .wt => "write-through",
            .wp => "write-protect",
            .wb => "write-back",
            .uc_minus => "UC-",
            _ => "reserved",
        };
    }
};

/// The PAT every CPU is given, entry 0 first.
pub const layout = [8]Type{ .wb, .wc, .uc_minus, .uc, .wb, .wp, .uc_minus, .wt };

/// The PAT a CPU has at power-on and after a reset.
pub const power_on = [8]Type{ .wb, .wt, .uc_minus, .uc, .wb, .wt, .uc_minus, .uc };

/// The PAT entry write-combining mappings use.
pub const WC_INDEX: u3 = 1;

/// The value of the IA32_PAT MSR for `entries`: entry i in byte i.
pub fn msrValue(entries: [8]Type) u64 {
    var v: u64 = 0;
    for (entries, 0..) |t, i| v |= @as(u64, @backingInt(t)) << @intCast(8 * i);
    return v;
}

/// The type entry `index` of the PAT MSR value `pat` holds.
pub fn entryOf(pat: u64, index: u3) Type {
    return @fromBackingInt(@intCast(@as(u8, @truncate(pat >> (@as(u6, index) * 8))) & 7));
}

/// The value written to IA32_PAT.
pub const MSR_VALUE: u64 = msrValue(layout);

const PWT: u64 = 1 << 3;
const PCD: u64 = 1 << 4;
const PAT_4K: u64 = 1 << 7;
const PAT_2M: u64 = 1 << 12;

/// Every bit of a leaf entry that takes part in choosing the PAT entry.
pub fn cacheMask(huge: bool) u64 {
    return PWT | PCD | (if (huge) PAT_2M else PAT_4K);
}

/// The bits of a leaf entry (of a 2 MiB page if `huge`) that choose PAT
/// entry `index`.
pub fn entryBits(index: u3, huge: bool) u64 {
    var bits: u64 = 0;
    if (index & 1 != 0) bits |= PWT;
    if (index & 2 != 0) bits |= PCD;
    if (index & 4 != 0) bits |= if (huge) PAT_2M else PAT_4K;
    return bits;
}

/// The PAT entry the leaf entry `e` (of a 2 MiB page if `huge`) chooses.
pub fn indexOf(e: u64, huge: bool) u3 {
    var i: u3 = 0;
    if (e & PWT != 0) i |= 1;
    if (e & PCD != 0) i |= 2;
    if (e & (if (huge) PAT_2M else PAT_4K) != 0) i |= 4;
    return i;
}

/// The firmware's MTRRs as read from a CPU: enough of them to say the
/// type of memory above the first MiB (the fixed ranges below it are not
/// read: nothing this is asked about lives there).
pub const Mtrrs = struct {
    /// The CPU has MTRRs (CPUID.1:EDX bit 12). Without them the page's
    /// type is the PAT's alone.
    supported: bool = false,
    /// IA32_MTRR_DEF_TYPE.
    def_type: u64 = 0,
    /// IA32_MTRR_PHYSBASEn and IA32_MTRR_PHYSMASKn, as many as the CPU
    /// has (IA32_MTRRCAP's count), at most 16 read.
    base: [16]u64 = @splat(0),
    mask: [16]u64 = @splat(0),
    count: usize = 0,
};

const DEF_ENABLED: u64 = 1 << 11;
const MASK_VALID: u64 = 1 << 11;
const ADDR_BITS: u64 = 0x000F_FFFF_FFFF_F000;

/// The type the MTRRs give the 4 KiB page at physical address `phys`, as
/// the SDM's rules for overlapping ranges say (section "MTRR precedences"):
/// none matching, the default type; one, its type; several, uncached if
/// one is, write-through if they are write-through and write-back;
/// otherwise the CPU's behaviour is undefined, and this is null. Without
/// MTRRs, write-back (the PAT's type stands). With them turned off,
/// uncached.
pub fn mtrrType(m: Mtrrs, phys: u64) ?Type {
    if (!m.supported) return .wb;
    if (m.def_type & DEF_ENABLED == 0) return .uc;
    var seen_uc = false;
    var seen_wt = false;
    var seen_wb = false;
    var other: ?Type = null;
    var matches: usize = 0;
    for (m.base[0..m.count], m.mask[0..m.count]) |base, mask| {
        if (mask & MASK_VALID == 0) continue;
        const bits = mask & ADDR_BITS;
        if (phys & bits != base & bits) continue;
        matches += 1;
        const t: Type = @fromBackingInt(@intCast(@as(u8, @truncate(base))));
        switch (t) {
            .uc => seen_uc = true,
            .wt => seen_wt = true,
            .wb => seen_wb = true,
            else => {
                if (other != null and other.? != t) return null;
                other = t;
            },
        }
    }
    if (matches == 0) return @fromBackingInt(@intCast(@as(u8, @truncate(m.def_type))));
    if (seen_uc) return .uc;
    if (other) |t| return if (seen_wt or seen_wb) null else t;
    if (seen_wt) return .wt;
    return .wb;
}

/// The type the pages `[start, end)` have by the MTRRs, if they all have
/// the same one; null if they differ, or if any is undefined.
pub fn mtrrTypeOfRange(m: Mtrrs, start: u64, end: u64) ?Type {
    var p = start & ~@as(u64, 0xFFF);
    const first = mtrrType(m, p) orelse return null;
    while (p < end) : (p += 0x1000) {
        if (mtrrType(m, p) != first) return null;
    }
    return first;
}

/// The type a page has where the MTRRs say `mtrr` and its entry chooses
/// the PAT's `pat` (Intel's SDM, "Effective page-level memory types for
/// Pentium III and more recent processor families"; AMD's manual
/// combines them the same way for these). Only for the PAT types the
/// kernel maps with: write-back, write-combining, UC- and uncached; null
/// for the others.
pub fn effective(mtrr: Type, pat: Type) ?Type {
    return switch (pat) {
        // Write-combining, whatever the MTRRs say.
        .wc => .wc,
        .uc => .uc,
        // UC- is uncached, except where an MTRR asks for write-combining.
        .uc_minus => if (mtrr == .wc) .wc else .uc,
        // Write-back takes the MTRR's type.
        .wb => mtrr,
        else => null,
    };
}
