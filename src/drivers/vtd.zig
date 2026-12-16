//! Intel's IOMMU, VT-d, behind `iommu.zig`. The units are found in the
//! ACPI table DMAR at boot and left as the firmware left them;
//! translation is turned on the first time a device is handed to a
//! process, with what `iommu.zig` says of it. A unit's faults are read
//! from its fault recording registers in its interrupt.
//!
//! The tables are the legacy mode's (a root table, a context table per
//! bus, page tables of four levels or three, `iommu_table.zig`, with 2
//! MiB leaves where the unit has them). Caches are invalidated through
//! the invalidation queue where the unit has one (every unit since the
//! first with interrupt remapping): the descriptors of one change and
//! an invalidation wait after them, the queue's tail written once, the
//! wait's status word in memory spun on; else through the registers,
//! each invalidation waited for there. The encodings are in
//! `vtd_core.zig`.

const std = @import("std");

const iommu = @import("iommu.zig");
const Domain = iommu.Domain;
const Error = iommu.Error;
const vtd = @import("vtd_core.zig");
const iova_ = @import("iova.zig");
const io_table = @import("iommu_table.zig");
const Pt = io_table.Table(vtd.SlFormat, iommu.KernelMem);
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
    /// The invalidation queue (physical; 0: invalidated through the
    /// registers), where the next descriptor goes, and the page whose
    /// first word an invalidation wait writes, with the number it wrote
    /// last. Every use of the queue ends with a wait, under the lock, so
    /// the queue is empty whenever the lock is free.
    queue: u64 = 0,
    queue_tail: u64 = 0,
    status: u64 = 0,
    seq: u32 = 0,
};

var units: [MAX_UNITS]vtd.Unit = undefined;
var hw: [MAX_UNITS]Hw = undefined;
var n_units: usize = 0;
var fault_vector: u8 = 0;

/// Held while tables and registers change. Taken inside a handed-out
/// device's lock (`kernel/pcidev.zig`).
var lock: SpinLock = .{ .rank = .condition_nested };

/// Find the units: the DMAR table read, each unit's registers mapped
/// and its capabilities read. Nothing is turned on. Call after the PCI
/// scan, once. Whether there is a unit to drive.
pub fn init() bool {
    const table = acpi.findTable("DMAR") orelse return false;
    const dmar = vtd.parseDmar(table, &units) orelse {
        log.warn("the DMAR table cannot be read", .{});
        return false;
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
        log.info("VT-d at 0x{x}: {d}-bit bus addresses, {d} domains{s}{s}{s}{s}", .{
            u.base,
            @as(u32, 12) + 9 * @as(u32, levels),
            cap.domains,
            if (ecap.pass_through) ", pass-through" else "",
            if (ecap.interrupt_remapping) ", interrupt remapping" else "",
            if (ecap.queued) ", queued invalidation" else "",
            if (cap.large_2m) ", 2 MiB pages" else "",
        });
    }
    return n_units != 0;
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

/// `d` made a domain of its own (`iommu.attach`).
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

/// Pages mapped in the domain (`iommu.mapPages`); `done` says how many
/// were mapped (those mapped before an error are unmapped again, and
/// let go of).
pub fn mapPages(dom: *const Domain, at: u64, pages: []const u64, write: bool, tell: bool, done: *usize) Error!void {
    done.* = 0;
    const end = at + pages.len * vtd.PAGE;
    if (at % vtd.PAGE != 0 or end > vtd.slLimit(dom.levels) or end < at) return error.Range;
    if (pages.len == 0) return;
    const held = lock.acquire();
    defer lock.release(held);
    const h = &hw[dom.unit];
    var dropped: io_table.Dropped = .{};
    const result = Pt.map(dom.table, dom.levels, at, pages, write, h.cap.large_2m, done, &dropped);
    // A table of pages a 2 MiB leaf took the place of is freed once the
    // unit was told to forget the range; in caching mode every mapping
    // is told, as the unit may hold the entries as they were, not
    // present.
    if (dropped.n != 0 or (tell and h.cap.caching_mode and done.* != 0)) {
        invalidateRange(h, dom.did, iova_.cover(at, end));
        for (dropped.tables[0..dropped.n]) |t| pmm.free(t);
    }
    result catch |e| {
        if (done.* != 0) unmapLocked(h, dom, &.{.{ .iova = at, .pages = done.* }});
        return e;
    };
}

/// The level of the leaf mapping `at` (`iommu.leafLevel`).
pub fn leafLevel(dom: *const Domain, at: u64) ?u3 {
    if (at >= vtd.slLimit(dom.levels)) return null;
    const held = lock.acquire();
    defer lock.release(held);
    return Pt.leafLevel(dom.table, dom.levels, at);
}

/// Whether the unit of `dom` may hold entries that were not present
/// (`iommu.cachesNotPresent`).
pub fn cachesNotPresent(dom: *const Domain) bool {
    return hw[dom.unit].cap.caching_mode;
}

/// The unit told to forget what it holds of `block` of the domain, waited
/// for (`iommu.tellMapped`).
pub fn tellMapped(dom: *const Domain, block: iova_.Block) void {
    if (block.base >= vtd.slLimit(dom.levels)) return;
    const held = lock.acquire();
    defer lock.release(held);
    invalidateRange(&hw[dom.unit], dom.did, block);
}

/// Pages unmapped (`iommu.unmapPages`).
pub fn unmapPages(dom: *const Domain, ranges: []const iova_.Range) void {
    const held = lock.acquire();
    defer lock.release(held);
    unmapLocked(&hw[dom.unit], dom, ranges);
}

fn unmapLocked(h: *Hw, dom: *const Domain, ranges: []const iova_.Range) void {
    const limit = vtd.slLimit(dom.levels);
    var any = false;
    for (ranges) |r| {
        if (r.iova % vtd.PAGE != 0 or r.end() > limit or r.pages == 0) continue;
        Pt.hide(dom.table, dom.levels, r.iova, r.end());
        any = true;
    }
    if (!any) return;
    invalidateRange(h, dom.did, iova_.coverAll(ranges));
    for (ranges) |r| {
        if (r.iova % vtd.PAGE != 0 or r.end() > limit or r.pages == 0) continue;
        Pt.clear(dom.table, dom.levels, r.iova, r.end());
    }
}

/// The device's domain taken down (`iommu.detach`): its context entry
/// cleared, so that every DMA it makes is stopped and recorded; then its
/// tables freed and every page still mapped let go of.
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
    Pt.free(dom.table, dom.levels - 1);
    giveDid(h, dom.did);
}

fn entries(table: u64) *[512]u64 {
    return @ptrCast(@alignCast(pmm.physToVirt(table)));
}

/// How many domains of devices handed to processes there are now.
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
    if (h.ecap.queued) startQueue(h);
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

/// The invalidation queue turned on (left as it is, through the
/// registers, if its pages cannot be had): from then on every
/// invalidation goes through it, the registers' are not used.
fn startQueue(h: *Hw) void {
    const queue = pmm.allocZeroed() orelse return;
    const status = pmm.allocZeroed() orelse {
        pmm.free(queue);
        return;
    };
    // One the firmware left on is turned off first: its tail is reset.
    if (read32(h.regs, vtd.REG_GSTS) & vtd.GSTS_QIES != 0) {
        write32(h.regs, vtd.REG_GCMD, vtd.gcmdWith(read32(h.regs, vtd.REG_GSTS), 0) & ~vtd.GCMD_QIE);
        var spins: usize = 0;
        while (read32(h.regs, vtd.REG_GSTS) & vtd.GSTS_QIES != 0 and spins < 10_000_000) : (spins += 1) std.atomic.spinLoopHint();
    }
    write64(h.regs, vtd.REG_IQT, 0);
    write64(h.regs, vtd.REG_IQA, vtd.iqaOf(queue));
    command(h, vtd.GCMD_QIE, vtd.GSTS_QIES);
    if (read32(h.regs, vtd.REG_GSTS) & vtd.GSTS_QIES == 0) {
        pmm.free(queue);
        pmm.free(status);
        return;
    }
    h.queue = queue;
    h.queue_tail = 0;
    h.status = status;
}

/// Descriptors put in the queue, an invalidation wait after them, the
/// tail written once, and the wait's word spun on: when this returns
/// the unit has done them all. Under the lock.
fn submit(h: *Hw, descs: []const [2]u64) void {
    std.debug.assert(descs.len + 1 < vtd.QUEUE_ENTRIES);
    const ring = entries(h.queue);
    h.seq +%= 1;
    const word: *volatile u32 = @ptrCast(@alignCast(pmm.physToVirt(h.status)));
    for (descs) |d| put(h, ring, d);
    put(h, ring, vtd.qiWait(h.status, h.seq));
    write64(h.regs, vtd.REG_IQT, h.queue_tail);
    var spins: usize = 0;
    while (word.* != h.seq) : (spins += 1) {
        if (spins > 10_000_000 or read32(h.regs, vtd.REG_FSTS) & vtd.FSTS_IQE != 0) {
            log.err("an invalidation did not end (queue head 0x{x}, fault status 0x{x})", .{ read64(h.regs, vtd.REG_IQH), read32(h.regs, vtd.REG_FSTS) });
            return;
        }
        std.atomic.spinLoopHint();
    }
}

fn put(h: *Hw, ring: *[512]u64, d: [2]u64) void {
    const at: usize = @intCast(h.queue_tail / 8);
    ring[at] = d[0];
    ring[at + 1] = d[1];
    h.queue_tail = (h.queue_tail + 16) % vtd.QUEUE_BYTES;
}

/// Every cached context entry and translation of the unit thrown away,
/// waited for.
fn invalidateAll(h: *Hw) void {
    if (h.queue != 0) return submit(h, &.{ vtd.qiContextGlobal(), vtd.qiIotlbGlobal(h.cap.drain()) });
    write64(h.regs, vtd.REG_CCMD, vtd.CCMD_GLOBAL);
    waitClear(h.regs, vtd.REG_CCMD, vtd.CCMD_ICC);
    const iotlb = h.ecap.iotlb_offset + 8;
    write64(h.regs, iotlb, vtd.IOTLB_GLOBAL);
    waitClear(h.regs, iotlb, vtd.IOTLB_IVT);
}

/// Domain `did`'s translations of the pages of `block` thrown away (the
/// cached table entries above them too), waited for: page-selective with
/// the block's order as the address mask, or all of the domain's where
/// the unit has no such invalidation or the block is larger than its
/// mask goes.
fn invalidateRange(h: *Hw, did: u16, block: iova_.Block) void {
    const b: ?vtd.Block = if (h.cap.psi and block.order <= h.cap.max_mask) .{ .base = block.base, .order = block.order } else null;
    if (h.queue != 0) return submit(h, &.{vtd.qiIotlb(did, b, h.cap.drain())});
    const iotlb = h.ecap.iotlb_offset + 8;
    if (b) |one| write64(h.regs, h.ecap.iotlb_offset, vtd.ivaOf(one));
    write64(h.regs, iotlb, vtd.iotlbRegister(did, b));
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

/// A unit's fault interrupt: each fault recorded is told
/// (`iommu.report`) and cleared.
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
            iommu.report(.{ .source = f.source, .address = f.address, .reason = f.reason, .write = f.write }, false);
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
