//! The page attribute table on this machine: whether the CPU has one, the
//! table given to every CPU (`pat_core.layout`), and the firmware's MTRRs
//! read to say what type the framebuffer ends up with.
//!
//! Every CPU loads the table as the first thing it does with the kernel's
//! page tables (`vmm.enterKernelTables`), the boot CPU before anything is
//! mapped write-combining and the others before they first use the
//! kernel's tables. The sequence is the one Intel's SDM gives for changing
//! the PAT (section "Programming the PAT", which refers to the MTRRs' in
//! "MTRR considerations in MP systems"): caches in no-fill mode (CR0.CD
//! set, NW clear) and written back (WBINVD), the TLBs flushed (global
//! pages off), the MSR written, the new page tables loaded, caches written
//! back and TLBs flushed again, then caches and global pages on.
//!
//! The SDM's procedure for several CPUs also has them all stop and do it
//! together. That is for an entry pages use while it changes: CPUs must
//! never see one page with two types. Here the entries that change (1, 5
//! and 7) are ones no entry of the kernel's page tables uses before every
//! CPU has the new table: the kernel maps with entries 0 and 3 only until
//! the framebuffer, which the boot CPU maps with entry 1 before any other
//! CPU runs kernel code, and which another CPU reaches only through the
//! kernel's tables, loaded right after its own PAT. So each CPU programs
//! its own, alone, and no CPU ever sees a page with a type it did not have
//! the table for. The caches are written back all the same: the boot CPU
//! has drawn on the framebuffer through the bootloader's mapping (Limine
//! maps it write-combining too, with its own table's entry 5).
//!
//! Without a PAT (CPUID.1:EDX bit 16), nothing is written, and the
//! framebuffer is mapped write-back as before: PWT alone would mean
//! write-through there. A CPU without one beside a boot CPU with one is
//! refused when it comes up (`smp.sameSetup`).

const std = @import("std");

const cpu = @import("cpu.zig");
pub const core = @import("pat_core.zig");

/// IA32_PAT.
pub const MSR_PAT: u32 = 0x277;
const MSR_MTRRCAP: u32 = 0xFE;
const MSR_MTRR_DEF_TYPE: u32 = 0x2FF;
const MSR_MTRR_PHYSBASE0: u32 = 0x200;

/// Whether the kernel uses the PAT: the boot CPU has one (`init`).
pub var on = false;

/// Whether this CPU has a PAT.
pub fn cpuHas() bool {
    return cpu.cpuid(1, 0).edx & (1 << 16) != 0;
}

/// On the boot CPU, before the kernel's page tables are built: decide
/// whether they use the PAT.
pub fn init() void {
    on = cpuHas();
}

/// This CPU's IA32_PAT, or 0 if the kernel does not use the PAT or the
/// CPU has none.
pub fn read() u64 {
    return if (on and cpuHas()) cpu.rdmsr(MSR_PAT) else 0;
}

/// The bits a leaf entry (of a 2 MiB page if `huge`) needs to be mapped
/// write-combining; none (write-back) without a PAT.
pub fn writeCombining(huge: bool) u64 {
    return if (on) core.entryBits(core.WC_INDEX, huge) else 0;
}

/// The memory type a leaf entry (of a 2 MiB page if `huge`) asks for:
/// the PAT entry its bits choose, or without a PAT what PCD and PWT mean
/// alone.
pub fn typeOf(e: u64, huge: bool) core.Type {
    if (on) return core.layout[core.indexOf(e, huge)];
    return core.power_on[core.indexOf(e, huge) & 3];
}

/// This CPU's MTRRs, as far as `core.Mtrrs` keeps them.
pub fn readMtrrs() core.Mtrrs {
    var m: core.Mtrrs = .{};
    if (cpu.cpuid(1, 0).edx & (1 << 12) == 0) return m;
    m.supported = true;
    m.def_type = cpu.rdmsr(MSR_MTRR_DEF_TYPE);
    m.count = @min(cpu.rdmsr(MSR_MTRRCAP) & 0xFF, m.base.len);
    for (0..m.count) |i| {
        const msr: u32 = MSR_MTRR_PHYSBASE0 + 2 * @as(u32, @intCast(i));
        m.base[i] = cpu.rdmsr(msr);
        m.mask[i] = cpu.rdmsr(msr + 1);
    }
    return m;
}

/// What the framebuffer at `[start, end)` (physical) is: the type its
/// entries ask for, the MTRRs' type there (null if they disagree or are
/// undefined), and what the two make of it.
pub const Outcome = struct { asked: core.Type, mtrr: ?core.Type, effective: ?core.Type };

pub fn outcome(start: u64, end: u64, asked: core.Type) Outcome {
    const mtrr = core.mtrrTypeOfRange(readMtrrs(), start, end);
    return .{ .asked = asked, .mtrr = mtrr, .effective = if (mtrr) |t| core.effective(t, asked) else null };
}

const log = std.log.scoped(.pat);

/// Say at boot what type the framebuffer at `[start, end)` (physical)
/// has: what its entries ask for, and what the MTRRs make of that. On a
/// real machine the firmware's MTRRs most often make the PCI hole, where
/// the framebuffer is, uncached; write-back entries then left it
/// uncached, write-combining ones make it write-combining. Where the
/// firmware made it write-combining with an MTRR, it was so already.
pub fn logFramebuffer(start: u64, end: u64) void {
    if (start == end) return;
    const asked: core.Type = if (on) core.layout[core.WC_INDEX] else .wb;
    const o = outcome(start, end, asked);
    log.info("framebuffer at 0x{x}, {d} KiB: mapped {s}{s}; the MTRRs say {s} there; so it is {s}", .{
        start,
        (end - start) / 1024,
        asked.name(),
        if (on) "" else " (the CPU has no PAT)",
        if (o.mtrr) |t| t.name() else "different types, or undefined,",
        if (o.effective) |t| t.name() else "not known",
    });
}
