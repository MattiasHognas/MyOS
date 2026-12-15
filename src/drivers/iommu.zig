//! The IOMMU: Intel's VT-d, which holds a device's DMA to the memory it
//! was given. The units are found in the ACPI table DMAR at boot and
//! left as the firmware left them; translation is turned on the first
//! time a device is handed to a process (`kernel/pcidev.zig`), and from
//! then on:
//!
//! - a device handed to a process is a domain of its own, whose page
//!   table maps only the memory the process was given for DMA, at the
//!   bus addresses the kernel chose (`attach`, `map`); anything else it
//!   reads or writes is stopped, and the unit records a fault, which the
//!   kernel logs and counts for the device (`onFault`);
//! - every other device the PCI scan found is passed through
//!   untranslated (Linux's `iommu=pt`): the drivers in the kernel see
//!   physical addresses as before;
//! - interrupts are not remapped: a device's MSI goes through as it is.
//!
//! The tables are the legacy mode's (a root table, a context table per
//! bus, page tables of four levels or three), invalidated through the
//! registers, never a queue. The encodings are in `vtd_core.zig`. AMD's
//! IOMMU is not driven: on a machine with only that, no device can be
//! handed to a process.

const std = @import("std");

const vtd = @import("vtd_core.zig");
const pci = @import("pci.zig");
const acpi = @import("../firmware/acpi.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const idt = @import("../arch/x86_64/idt.zig");
const apic = @import("../arch/x86_64/apic.zig");
const pmm = @import("../kernel/pmm.zig");
const SpinLock = @import("../kernel/sync/spinlock.zig").SpinLock;

const log = std.log.scoped(.iommu);

const MAX_UNITS = 4;

/// A unit as the kernel drives it.
const Hw = struct {
    regs: usize,
    cap: vtd.Cap,
    ecap: vtd.Ecap,
    /// The page-table depth used for its domains.
    levels: u3,
    /// Its root table (physical), once translation is on.
    root: u64 = 0,
    /// The domain ids given out: 1 is the devices passed through, a
    /// device handed to a process takes the lowest free above it.
    dids: [4]u64 = .{ 0b11, 0, 0, 0 },
};

var units: [MAX_UNITS]vtd.Unit = undefined;
var hw: [MAX_UNITS]Hw = undefined;
var n_units: usize = 0;
var fault_vector: u8 = 0;

/// Held while tables and registers change. Taken inside a handed-out
/// device's lock (`kernel/pcidev.zig`).
var lock: SpinLock = .{ .rank = .condition_nested };

/// Called with each fault a unit records, from its interrupt (set by
/// `kernel/pcidev.zig`).
pub var on_fault: ?*const fn (f: vtd.Fault) void = null;

/// Find the units: the DMAR table read, each unit's registers mapped
/// and its capabilities read. Nothing is turned on. Call after the PCI
/// scan, once.
pub fn init() void {
    const table = acpi.findTable("DMAR") orelse return;
    const dmar = vtd.parseDmar(table, &units) orelse {
        log.warn("the DMAR table cannot be read", .{});
        return;
    };
    for (units[0..dmar.count]) |u| {
        const i = n_units;
        const regs = vmm.mapMmio(u.base, 4096);
        const cap = vtd.Cap.of(read64(regs, vtd.REG_CAP));
        const ecap = vtd.Ecap.of(read64(regs, vtd.REG_ECAP));
        const levels = vtd.levelsFor(cap.sagaw) orelse {
            log.warn("unit at 0x{x}: no page-table depth this driver walks", .{u.base});
            continue;
        };
        if (read32(regs, vtd.REG_GSTS) & vtd.GCMD_TE != 0) {
            log.warn("unit at 0x{x}: translation already on; left alone", .{u.base});
            continue;
        }
        units[i] = u;
        hw[i] = .{ .regs = regs, .cap = cap, .ecap = ecap, .levels = levels };
        n_units += 1;
        log.info("VT-d at 0x{x}: {d}-bit bus addresses, {d} domains{s}{s}", .{
            u.base,                                          @as(u32, 12) + 9 * @as(u32, levels),                           cap.domains,
            if (ecap.pass_through) ", pass-through" else "", if (ecap.interrupt_remapping) ", interrupt remapping" else "",
        });
    }
}

/// Whether a unit covers `d`, so that its DMA can be confined.
pub fn covers(d: pci.Device) bool {
    return unitOf(d) != null;
}

fn unitOf(d: pci.Device) ?usize {
    const i = vtd.unitFor(units[0..n_units], d.bus, d.dev, d.func) orelse return null;
    if (!hw[i].ecap.pass_through) return null; // the others could not be left as they are
    return i;
}

/// A device's domain: its unit, its id, and its page table.
pub const Domain = struct {
    unit: u8,
    did: u16,
    /// The top table, physical.
    table: u64,
    levels: u3,
};

pub const Error = error{ NoUnit, OutOfMemory, NoDomain, Busy, Range };

/// `d` made a domain of its own, with nothing mapped: every DMA it
/// makes faults until memory is mapped for it. Translation is turned on
/// if it was not, every other device passed through.
pub fn attach(d: pci.Device) Error!Domain {
    const i = unitOf(d) orelse return error.NoUnit;
    const held = lock.acquire();
    defer lock.release(held);
    const h = &hw[i];
    if (h.root == 0) try enable(i);
    const did = takeDid(h) orelse return error.NoDomain;
    errdefer giveDid(h, did);
    const table = pmm.allocZeroed() orelse return error.OutOfMemory;
    const ctx = contextOf(h, d.bus) orelse {
        pmm.free(table);
        return error.OutOfMemory;
    };
    const slot = ctx[@as(usize, vtd.devfn(d.dev, d.func)) * 2 ..][0..2];
    // Off first, invalidated, then the new entry (the high word first,
    // the present bit last).
    slot[0] = 0;
    flush(&slot[0]);
    invalidateAll(h);
    const e = vtd.contextTranslated(table, h.levels, did);
    slot[1] = e[1];
    slot[0] = e[0];
    flush(&slot[0]);
    invalidateAll(h);
    return .{ .unit = @intCast(i), .did = did, .table = table, .levels = h.levels };
}

/// The page at `phys` mapped at the bus address `iova` of the domain,
/// for the device to read and, if `write`, to write. `Busy` if
/// something is mapped there already.
pub fn map(dom: *const Domain, iova: u64, phys: u64, write: bool) Error!void {
    if (iova >= vtd.slLimit(dom.levels) or iova % vtd.PAGE != 0) return error.Range;
    const held = lock.acquire();
    defer lock.release(held);
    var table = dom.table;
    var level: u3 = dom.levels - 1;
    while (level > 0) : (level -= 1) {
        const t = entries(table);
        const e = &t[vtd.slIndex(iova, level)];
        if (e.* & (vtd.SL_READ | vtd.SL_WRITE) == 0) {
            const next = pmm.allocZeroed() orelse return error.OutOfMemory;
            e.* = vtd.slTable(next);
            flush(e);
        }
        table = e.* & vtd.SL_ADDR;
    }
    const leaf = &entries(table)[vtd.slIndex(iova, 0)];
    if (leaf.* != 0) return error.Busy;
    leaf.* = vtd.slPage(phys, write);
    flush(leaf);
    // (A unit in caching mode may hold the entry as it was, not present.)
    if (hw[dom.unit].cap.caching_mode) invalidateAll(&hw[dom.unit]);
}

/// The device's domain taken down: its context entry cleared (from now
/// on every DMA it makes is stopped and recorded), the caches
/// invalidated, its page tables freed. The memory that was mapped is the
/// caller's to free, after this.
pub fn detach(dom: *const Domain, d: pci.Device) void {
    const held = lock.acquire();
    defer lock.release(held);
    const h = &hw[dom.unit];
    if (contextOf(h, d.bus)) |ctx| {
        const slot = ctx[@as(usize, vtd.devfn(d.dev, d.func)) * 2 ..][0..2];
        slot[0] = 0;
        slot[1] = 0;
        flush(&slot[0]);
    }
    invalidateAll(h);
    freeTable(dom.table, dom.levels - 1);
    giveDid(h, dom.did);
}

fn freeTable(table: u64, level: u3) void {
    if (level > 0) {
        for (entries(table)) |e| {
            if (e & (vtd.SL_READ | vtd.SL_WRITE) != 0) freeTable(e & vtd.SL_ADDR, level - 1);
        }
    }
    pmm.free(table);
}

fn entries(table: u64) *[512]u64 {
    return @ptrCast(@alignCast(pmm.physToVirt(table)));
}

/// How many domains of devices handed to processes there are now, on
/// every unit.
pub fn domainsInUse() usize {
    const held = lock.acquire();
    defer lock.release(held);
    var n: usize = 0;
    for (hw[0..n_units]) |h| {
        for (h.dids) |w| n += @popCount(w);
        n -= 2; // ids 0 and 1, never given out
    }
    return n;
}

fn takeDid(h: *Hw) ?u16 {
    var did: usize = 2;
    while (did < @min(h.cap.domains, h.dids.len * 64)) : (did += 1) {
        const bit = @as(u64, 1) << @intCast(did % 64);
        if (h.dids[did / 64] & bit == 0) {
            h.dids[did / 64] |= bit;
            return @intCast(did);
        }
    }
    return null;
}

fn giveDid(h: *Hw, did: u16) void {
    h.dids[did / 64] &= ~(@as(u64, 1) << @intCast(did % 64));
}

/// The context table of `bus` (256 pairs of words), made if there is
/// none, with every device and function of it passed through.
fn contextOf(h: *Hw, bus: u8) ?*[512]u64 {
    const root = entries(h.root);
    if (root[@as(usize, bus) * 2] & 1 == 0) {
        const ctx = pmm.allocZeroed() orelse return null;
        const t = entries(ctx);
        const pt = vtd.contextPassThrough(h.levels, 1);
        for (0..256) |k| {
            t[k * 2 + 1] = pt[1];
            t[k * 2] = pt[0];
        }
        flushRange(t);
        const e = vtd.rootEntry(ctx);
        root[@as(usize, bus) * 2 + 1] = e[1];
        root[@as(usize, bus) * 2] = e[0];
        flush(&root[@as(usize, bus) * 2]);
    }
    return entries(root[@as(usize, bus) * 2] & ~(vtd.PAGE - 1));
}

/// Translation turned on for unit `i`: a root table with a context
/// table for every bus the scan found a device of this unit on, every
/// device on it passed through; the faults routed to this CPU.
fn enable(i: usize) Error!void {
    const h = &hw[i];
    h.root = pmm.allocZeroed() orelse return error.OutOfMemory;
    errdefer h.root = 0; // (the pages made so far are left: a boot short of memory)
    for (pci.devices()) |d| {
        if (vtd.unitFor(units[0..n_units], d.bus, d.dev, d.func) == i) {
            _ = contextOf(h, d.bus) orelse return error.OutOfMemory;
        }
    }
    if (fault_vector == 0) fault_vector = idt.claimVector(onFault) orelse 0;
    if (fault_vector != 0) {
        write32(h.regs, vtd.REG_FEDATA, fault_vector);
        write32(h.regs, vtd.REG_FEADDR, 0xFEE0_0000 | (apic.id() << 12));
        write32(h.regs, vtd.REG_FEUADDR, 0);
        write32(h.regs, vtd.REG_FECTL, 0);
    }
    write64(h.regs, vtd.REG_RTADDR, h.root);
    command(h, vtd.GCMD_SRTP, 1 << 30);
    invalidateAll(h);
    command(h, vtd.GCMD_TE, vtd.GCMD_TE);
    log.info("translation on: devices handed to processes in domains of their own, the others passed through", .{});
}

/// Issue the global command `bit` and wait until the status says
/// `status` is set.
fn command(h: *Hw, bit: u32, status: u32) void {
    write32(h.regs, vtd.REG_GCMD, vtd.gcmdWith(read32(h.regs, vtd.REG_GSTS), bit));
    var spins: usize = 0;
    while (read32(h.regs, vtd.REG_GSTS) & status == 0) : (spins += 1) {
        if (spins > 10_000_000) {
            log.err("the unit did not take command 0x{x}", .{bit});
            return;
        }
        std.atomic.spinLoopHint();
    }
}

/// Every cached context entry and translation of the unit thrown away,
/// waited for.
fn invalidateAll(h: *Hw) void {
    write64(h.regs, vtd.REG_CCMD, vtd.CCMD_GLOBAL);
    waitClear(h.regs, vtd.REG_CCMD, vtd.CCMD_ICC);
    const iotlb = h.ecap.iotlb_offset + 8;
    write64(h.regs, iotlb, vtd.IOTLB_GLOBAL);
    waitClear(h.regs, iotlb, vtd.IOTLB_IVT);
}

fn waitClear(regs: usize, off: usize, bit: u64) void {
    var spins: usize = 0;
    while (read64(regs, off) & bit != 0) : (spins += 1) {
        if (spins > 10_000_000) {
            log.err("an invalidation did not end (register 0x{x})", .{off});
            return;
        }
        std.atomic.spinLoopHint();
    }
}

/// A unit's fault interrupt: each fault recorded is logged, told to
/// `on_fault`, and cleared.
fn onFault(_: *idt.Frame) void {
    for (hw[0..n_units]) |*h| {
        if (h.root == 0) continue;
        const fsts = read32(h.regs, vtd.REG_FSTS);
        if (fsts & (vtd.FSTS_PPF | vtd.FSTS_PFO) == 0) continue;
        const first: usize = (fsts >> 8) & 0xFF;
        for (0..h.cap.fault_count) |k| {
            const at = h.cap.fault_offset + 16 * ((first + k) % h.cap.fault_count);
            const f = vtd.faultOf(read64(h.regs, at), read64(h.regs, at + 8)) orelse continue;
            write32(h.regs, at + 12, 1 << 31); // F: written 1 to clear
            log.warn("DMA fault: {x:0>2}:{x:0>2}.{d} {s} 0x{x}: reason 0x{x}", .{
                f.source >> 8,                         (f.source >> 3) & 31, f.source & 7,
                if (f.write) "writing" else "reading", f.address,            f.reason,
            });
            if (on_fault) |cb| cb(f);
        }
        write32(h.regs, vtd.REG_FSTS, vtd.FSTS_PFO);
    }
}

// The unit's page-table walk may not snoop the CPU's caches: each entry
// written is then flushed from them.

fn flush(p: *const u64) void {
    asm volatile ("clflush (%[p])"
        :
        : [p] "r" (p),
        : .{ .memory = true });
}

fn flushRange(t: *const [512]u64) void {
    var k: usize = 0;
    while (k < t.len) : (k += 8) flush(&t[k]);
}

fn read32(regs: usize, off: usize) u32 {
    return @as(*volatile u32, @ptrFromInt(regs + off)).*;
}

fn write32(regs: usize, off: usize, v: u32) void {
    @as(*volatile u32, @ptrFromInt(regs + off)).* = v;
}

fn read64(regs: usize, off: usize) u64 {
    return @as(*volatile u64, @ptrFromInt(regs + off)).*;
}

fn write64(regs: usize, off: usize, v: u64) void {
    @as(*volatile u64, @ptrFromInt(regs + off)).* = v;
}
