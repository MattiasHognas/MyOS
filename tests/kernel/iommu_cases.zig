//! Kernel test cases of the IOMMU's mappings made one request at a time
//! (`src/drivers/iommu.zig`: `mapPages`, `unmapPages`, `Window`), on
//! QEMU's `edu` device behind VT-d or AMD-Vi (the `userdriver` and
//! `userdriver_amd` scenarios): the kernel claims the device as a process
//! would (`pcidev.open`) and has it copy pages by DMA through mappings
//! of a window, then checks what reached memory, what was stopped, and
//! which pages are held. Then the time a mapping and its unmapping take,
//! of 1, 16 and 512 pages. Each returns 0, or the number of the first
//! failing check.

const std = @import("std");
const kernel_root = @import("root");
const pmm = kernel_root.kernel.pmm;
const pcidev = kernel_root.kernel.pcidev;
const timer = kernel_root.kernel.timer;
const clock = kernel_root.kernel.clock;
const pci = kernel_root.drivers.pci;
const iommu = kernel_root.drivers.iommu;
const vmm = kernel_root.arch.x86_64.vmm;

// The edu device's registers (QEMU's `hw/misc/edu.c`).
const R_IDENT = 0x00;
const R_DMA_SRC = 0x80;
const R_DMA_DST = 0x88;
const R_DMA_COUNT = 0x90;
const R_DMA_CMD = 0x98;
/// The device's own buffer, as its DMA engine addresses it.
const EDU_BUFFER = 0x40000;

/// The window's bus addresses: above the memory a claim's process is
/// given (`uapi.DMA_BASE`, 8 MiB at most), below the 256 MiB the edu
/// device's DMA reaches (its mask is 28 bits).
const WINDOW_BASE: u64 = 0x0800_0000;
const WINDOW_PAGES: u64 = 8192;

var regs: usize = 0;
/// Page lists, here and not on the stack: 4 KiB each.
var run_pages: [512]u64 = undefined;
var apart_pages: [512]u64 = undefined;

/// A register, written 4 bytes at a time: QEMU's edu device takes no
/// other width for its DMA registers (the addresses here are below 4 GiB).
fn reg(off: usize) *volatile u32 {
    return @ptrFromInt(regs + off);
}

/// A DMA of the device's of `count` bytes from `src` to `dst`, into
/// memory if `to_ram`, waited for (QEMU runs it 100 ms later). False if
/// it did not end.
fn dma(src: u64, dst: u64, count: u64, to_ram: bool) bool {
    reg(R_DMA_SRC).* = @intCast(src);
    reg(R_DMA_DST).* = @intCast(dst);
    reg(R_DMA_COUNT).* = @intCast(count);
    reg(R_DMA_CMD).* = 1 | (if (to_ram) @as(u32, 2) else 0);
    var waited: usize = 0;
    while (reg(R_DMA_CMD).* & 1 != 0) : (waited += 1) {
        if (waited > 5000) return false;
        timer.sleepMs(1);
    }
    return true;
}

/// Whether the IOMMU told of a fault of the device's past `before`,
/// waited for up to two seconds (it comes by an interrupt).
fn faulted(slot: *const pcidev.Slot, before: u64) bool {
    var waited: usize = 0;
    while (@atomicLoad(u64, &slot.faults, .acquire) <= before) : (waited += 1) {
        if (waited > 2000) return false;
        timer.sleepMs(1);
    }
    return true;
}

fn fill(phys: u64, seed: u8) void {
    const p = pmm.physToVirt(phys);
    for (0..4096) |i| p[i] = @truncate(i *% 13 +% seed);
}

fn holds(phys: u64, seed: u8) bool {
    const p = pmm.physToVirt(phys);
    for (0..4096) |i| if (p[i] != @as(u8, @truncate(i *% 13 +% seed))) return false;
    return true;
}

fn eduSlot() ?*pcidev.Slot {
    for (pcidev.all()) |*s| {
        if (s.dev.vendor == 0x1234 and s.dev.device == 0x11e8) return s;
    }
    return null;
}

/// Mappings of a window on the edu device: a page the device may only
/// read, read by it; one it may write, written; a write into the first
/// stopped; each unmapped page out of its reach at once (the unit's
/// cached translation of it thrown away: QEMU's caches it); a 2 MiB run
/// mapped and reached at its last page, then out of reach; a page held
/// while mapped though its owner let go of it, freed when it is
/// unmapped. Then the timings. Null where there is no edu device.
pub fn zeroCopy() ?u32 {
    const slot = eduSlot() orelse return null;
    const c = pcidev.open(slot.minor()) catch return 1;
    defer pcidev.close(c);
    if (c.bars[0].size < 4096) return 2;
    if (regs == 0) regs = vmm.mapMmio(c.bars[0].phys, 4096);
    if (reg(R_IDENT).* != 0x010000ED) return 3;
    pci.enableBusMaster(slot.dev);
    // A DMA the last driver started and did not see end (it was killed)
    // runs first, and the device takes no new one meanwhile: waited
    // for, and the fault it makes in a domain that no longer has its
    // memory let in.
    var waited: usize = 0;
    while (reg(R_DMA_CMD).* & 1 != 0) : (waited += 1) {
        if (waited > 5000) return 5;
        timer.sleepMs(1);
    }
    timer.sleepMs(50);
    var w: iommu.Window = undefined;
    w.init(&c.domain, WINDOW_BASE, WINDOW_PAGES) catch return 4;
    defer w.deinit();
    return run(slot, &w);
}

fn run(slot: *const pcidev.Slot, w: *iommu.Window) u32 {
    const a = pmm.allocZeroed() orelse return 10;
    defer pmm.free(a);
    const b = pmm.allocZeroed() orelse return 11;
    defer pmm.free(b);
    fill(a, 1);
    // Held while mapped: one owner more.
    if (pmm.isShared(a)) return 12;
    const ia = w.map(&.{a}, false) catch return 13;
    if (!pmm.isShared(a)) return 14;
    const ib = w.map(&.{b}, true) catch return 15;
    if (ia == ib or ia < WINDOW_BASE or ib >= WINDOW_BASE + WINDOW_PAGES * 4096) return 16;
    const faults = slot.faults;
    // Read from the page it may only read, written into the other.
    if (!dma(ia, EDU_BUFFER, 4096, false)) return 17;
    if (!dma(EDU_BUFFER, ib, 4096, true)) return 18;
    if (!holds(b, 1)) return 19;
    if (slot.faults != faults) return 20;
    // A write into the page it may only read: stopped. (Told as a fault
    // where the unit walks the table for it; QEMU's VT-d, which has the
    // page's translation cached from the read, stops it without telling.)
    fill(b, 2);
    if (!dma(ib, EDU_BUFFER, 4096, false)) return 21;
    if (!dma(EDU_BUFFER, ia, 4096, true)) return 22;
    if (!holds(a, 1)) return 24;
    // Unmapped: the next DMA to it is stopped, though the unit had
    // its translation cached from the last.
    w.unmap(&.{.{ .iova = ib, .pages = 1 }});
    if (pmm.isShared(b)) return 25;
    fill(b, 3);
    const f2 = slot.faults;
    if (!dma(EDU_BUFFER, ib, 4096, true)) return 26;
    if (!faulted(slot, f2)) return 27;
    if (!holds(b, 3)) return 28;
    w.unmap(&.{.{ .iova = ia, .pages = 1 }});
    if (pmm.isShared(a)) return 29;

    // A page whose owner lets go of it while it is mapped is freed only
    // when it is unmapped.
    const held = pmm.allocZeroed() orelse return 30;
    const ih = w.map(&.{held}, true) catch return 31;
    pmm.release(held);
    if (!pmm.isAllocated(held)) return 32;
    w.unmap(&.{.{ .iova = ih, .pages = 1 }});
    if (pmm.isAllocated(held)) return 33;

    // A 2 MiB run: one leaf, its last page reached; unmapped, out of
    // reach.
    const run_phys = pmm.allocHugeZeroed() orelse return 34;
    defer pmm.freeHuge(run_phys);
    const pages = &run_pages;
    for (pages, 0..) |*p, k| p.* = run_phys + k * 4096;
    const ir = w.map(pages, true) catch return 35;
    if (ir % (2 << 20) != 0) return 36;
    // One 2 MiB leaf (both of QEMU's units have them).
    if (iommu.leafLevel(w.dom, ir + 300 * 4096) != 1) return 46;
    const last = run_phys + 511 * 4096;
    // Into the device's buffer first, from `b` mapped for it to read.
    fill(b, 4);
    const f3 = slot.faults;
    const ib2 = w.map(&.{b}, false) catch return 37;
    if (!dma(ib2, EDU_BUFFER, 4096, false)) return 38;
    w.unmap(&.{.{ .iova = ib2, .pages = 1 }});
    if (!dma(EDU_BUFFER, ir + 511 * 4096, 4096, true)) return 39;
    if (!holds(last, 4)) return 40;
    if (slot.faults != f3) return 41;
    w.unmap(&.{.{ .iova = ir, .pages = 512 }});
    @memset(pmm.physToVirt(last)[0..4096], 0);
    if (!dma(EDU_BUFFER, ir + 511 * 4096, 4096, true)) return 42;
    if (!faulted(slot, f3)) return 43;
    if (pmm.physToVirt(last)[0] != 0 or pmm.physToVirt(last)[4095] != 0) return 44;
    if (w.ids.used != 0) return 45;
    return timings(w, pages);
}

/// The time a mapping and its unmapping take, by rdtsc, of 1, 16 and
/// 512 pages (pages apart from each other, and the 2 MiB run as one
/// leaf), printed for `docs/development.md`.
fn timings(w: *iommu.Window, leaf_pages: *const [512]u64) u32 {
    const hz = clock.tscHz();
    if (hz == 0) return 0;
    const apart = &apart_pages;
    var n_apart: usize = 0;
    defer for (apart[apart.len - n_apart ..]) |p| pmm.free(p);
    while (n_apart < apart.len) : (n_apart += 1) {
        // Kept in the opposite order they came in: never one run.
        apart[apart.len - 1 - n_apart] = pmm.alloc() orelse return 50;
    }
    const Case = struct { name: []const u8, pages: []const u64, leaf: u3 = 0 };
    const cases = [_]Case{
        .{ .name = "1 page", .pages = apart[0..1] },
        .{ .name = "16 pages", .pages = apart[0..16] },
        .{ .name = "512 pages", .pages = apart[0..512] },
        .{ .name = "512 pages as one 2 MiB leaf", .pages = leaf_pages, .leaf = 1 },
    };
    const rounds = 200;
    for (cases) |one| {
        var map_ticks: u64 = 0;
        var unmap_ticks: u64 = 0;
        for (0..rounds) |_| {
            const t0 = clock.rdtsc();
            const at = w.map(one.pages, true) catch return 51;
            const t1 = clock.rdtsc();
            // (Its leaves as they should be, outside the time taken.)
            if (iommu.leafLevel(w.dom, at) != one.leaf) return 54;
            const t1b = clock.rdtsc();
            w.unmap(&.{.{ .iova = at, .pages = one.pages.len }});
            const t2 = clock.rdtsc();
            map_ticks += t1 - t0;
            unmap_ticks += t2 - t1b;
        }
        const map_ns = map_ticks * 1_000_000_000 / (hz * rounds);
        const unmap_ns = unmap_ticks * 1_000_000_000 / (hz * rounds);
        kernel_root.print("  iommu ({s}): map+unmap of {s}: {d} ns (map {d} ns, unmap {d} ns)\n", .{
            @tagName(iommu.vendor()), one.name, map_ns + unmap_ns, map_ns, unmap_ns,
        });
    }
    // Sixteen mappings of a page each, unmapped as one batch.
    var ranges: [16]iommu.Range = undefined;
    var ticks: u64 = 0;
    for (0..rounds) |_| {
        const t0 = clock.rdtsc();
        for (&ranges, 0..) |*r, k| r.* = .{ .iova = w.map(apart[k..][0..1], true) catch return 52, .pages = 1 };
        w.unmap(&ranges);
        ticks += clock.rdtsc() - t0;
    }
    kernel_root.print("  iommu ({s}): 16 maps of a page, unmapped as one batch: {d} ns\n", .{
        @tagName(iommu.vendor()), ticks * 1_000_000_000 / (hz * rounds),
    });
    if (w.ids.used != 0) return 53;
    return 0;
}
