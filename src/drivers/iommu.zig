//! The IOMMU, which holds a device's DMA to the memory it was given:
//! Intel's VT-d (`vtd.zig`) or AMD's AMD-Vi (`amdvi.zig`), whichever the
//! firmware's ACPI tables describe (DMAR or IVRS), behind one interface,
//! so that what hands devices to processes (`kernel/pcidev.zig`) is not
//! told which it has. The units are found at boot and left as the
//! firmware left them; translation is turned on the first time a device
//! is handed to a process, and from then on:
//!
//! - a device handed to a process is a domain of its own, whose page
//!   table maps only the memory the process was given for DMA, at the
//!   bus addresses the kernel chose (`attach`, `map`); anything else it
//!   reads or writes is stopped, and the unit records a fault, which the
//!   kernel logs and counts for the device (`report`);
//! - every other device the PCI scan found is passed through
//!   untranslated (Linux's `iommu=pt`): the drivers in the kernel see
//!   physical addresses as before;
//! - interrupts are not remapped: a device's MSI goes through as it is.
//!
//! **Mappings made and taken down one request at a time** (the pages of
//! the page cache handed to a disk for one read or write, no copy):
//! `mapPages` maps any pages at bus addresses the caller chose, readable
//! by the device and writable only if asked, as 2 MiB leaves where the
//! pages are one aligned run; `unmapPages` takes down a batch of them
//! with one range invalidation (VT-d's page-selective one with its
//! address mask, AMD-Vi's INVALIDATE_IOMMU_PAGES with its size bit),
//! waited for (VT-d's invalidation wait descriptor, AMD-Vi's
//! COMPLETION_WAIT), so that when it returns the device can no longer
//! reach them. A `Window` gives out the bus addresses (`iova.zig`).
//! Every page mapped is held (`pmm.share`) from its mapping to the end
//! of the invalidation that unmaps it (`pmm.release`), or to its
//! domain's end: one its owner lets go of meanwhile (`pmm.release`) is
//! freed only then, so a page the device can reach is never another's.

const std = @import("std");

const vtd = @import("vtd.zig");
const amdvi = @import("amdvi.zig");
const pci = @import("pci.zig");
const pmm = @import("../kernel/pmm.zig");
const heap = @import("../kernel/heap.zig");
const SpinLock = @import("../kernel/sync/spinlock.zig").SpinLock;
pub const iova = @import("iova.zig");
pub const Range = iova.Range;

const log = std.log.scoped(.iommu);

/// A device's domain: its unit, its id, and its page table.
pub const Domain = struct {
    unit: u8,
    did: u16,
    /// The top table, physical.
    table: u64,
    levels: u3,
};

pub const Error = error{ NoUnit, OutOfMemory, NoDomain, Busy, Range, NoSpace };

/// A DMA the IOMMU stopped: the device by its source id (bus, device,
/// function, `sourceId`), the page of the bus address, the unit's
/// reason (VT-d's fault reason; AMD-Vi's event code and flags), and
/// whether it was a write.
pub const Fault = struct {
    source: u16,
    address: u64,
    reason: u16,
    write: bool,
};

/// Called with each fault a unit records, from its interrupt (set by
/// `kernel/pcidev.zig`).
pub var on_fault: ?*const fn (f: Fault) void = null;

/// Which IOMMU the machine has, if any.
pub const Vendor = enum { none, vtd, amdvi };
var kind: Vendor = .none;

pub fn vendor() Vendor {
    return kind;
}

/// Find the units: VT-d's if the firmware describes any, else AMD-Vi's.
/// Nothing is turned on. Call after the PCI scan, once.
pub fn init() void {
    if (vtd.init()) {
        kind = .vtd;
    } else if (amdvi.init()) {
        kind = .amdvi;
    }
}

/// Whether a unit covers `d`, so that its DMA can be confined.
pub fn covers(d: pci.Device) bool {
    return switch (kind) {
        .none => false,
        .vtd => vtd.covers(d),
        .amdvi => amdvi.covers(d),
    };
}

/// `d` made a domain of its own, with nothing mapped: every DMA it
/// makes faults until memory is mapped for it. Translation is turned on
/// if it was not, every other device passed through.
pub fn attach(d: pci.Device) Error!Domain {
    return switch (kind) {
        .none => error.NoUnit,
        .vtd => vtd.attach(d),
        .amdvi => amdvi.attach(d),
    };
}

/// The page at `phys` mapped at the bus address `at` of the domain,
/// for the device to read and, if `write`, to write. `Busy` if
/// something is mapped there already.
pub fn map(dom: *const Domain, at: u64, phys: u64, write: bool) Error!void {
    return mapPages(dom, at, &.{phys}, write);
}

/// The pages of `pages` (physical, of the page allocator) mapped one
/// after the other from the bus address `at` (aligned to a page) of the
/// domain, for the device to read and, if `write`, to write; each held
/// until it is unmapped. A run of 512 pages on a 2 MiB boundary, at a
/// bus address on one, is one 2 MiB leaf where the unit has them.
/// `Busy` if something is mapped at one of them already, `Range` past
/// what the domain translates; on an error nothing is mapped.
pub fn mapPages(dom: *const Domain, at: u64, pages: []const u64, write: bool) Error!void {
    return mapPagesTelling(dom, at, pages, write, true);
}

/// `mapPages`, without telling a unit that may hold entries that were
/// not present (`cachesNotPresent`) of the new ones: for a batch of
/// mappings, which the caller tells it of together (`tellMapped`)
/// before the device is given their bus addresses.
pub fn mapPagesUntold(dom: *const Domain, at: u64, pages: []const u64, write: bool) Error!void {
    return mapPagesTelling(dom, at, pages, write, false);
}

/// Whether the unit of `dom` may hold entries as they were while not
/// present (VT-d's caching mode, AMD-Vi's NpCache: what an emulated
/// IOMMU says), so that a new mapping must be invalidated as an old one
/// is before the device may use it.
pub fn cachesNotPresent(dom: *const Domain) bool {
    return switch (kind) {
        .none => false,
        .vtd => vtd.cachesNotPresent(dom),
        .amdvi => amdvi.cachesNotPresent(dom),
    };
}

/// The bus addresses `first` to `end` (not included) of the domain,
/// mapped by `mapPagesUntold`, told to a unit that may hold them as not
/// present: one range invalidation, waited for. Nothing for one that
/// does not.
pub fn tellMapped(dom: *const Domain, first: u64, end: u64) void {
    if (end <= first or !cachesNotPresent(dom)) return;
    const block = iova.cover(first, end);
    switch (kind) {
        .none => {},
        .vtd => vtd.tellMapped(dom, block),
        .amdvi => amdvi.tellMapped(dom, block),
    }
}

/// The bus addresses `first` to `end` of the domain invalidated, waited
/// for, whatever the unit holds: what an unmapping costs, for a caller
/// that weighs it against a copy (`kernel/pcblock.zig`).
pub fn invalidate(dom: *const Domain, first: u64, end: u64) void {
    if (end <= first) return;
    const block = iova.cover(first, end);
    switch (kind) {
        .none => {},
        .vtd => vtd.tellMapped(dom, block),
        .amdvi => amdvi.tellMapped(dom, block),
    }
}

fn mapPagesTelling(dom: *const Domain, at: u64, pages: []const u64, write: bool, tell: bool) Error!void {
    if (kind == .none) return error.NoUnit;
    for (pages, 0..) |p, i| {
        if (!pmm.share(p)) {
            for (pages[0..i]) |q| pmm.release(q);
            return error.OutOfMemory;
        }
    }
    var done: usize = 0;
    const result = switch (kind) {
        .none => unreachable,
        .vtd => vtd.mapPages(dom, at, pages, write, tell, &done),
        .amdvi => amdvi.mapPages(dom, at, pages, write, tell, &done),
    };
    // Those mapped were let go of when they were unmapped again.
    result catch |e| {
        for (pages[done..]) |q| pmm.release(q);
        return e;
    };
}

/// The pages mapped in `ranges` unmapped: one range invalidation for
/// all of them, waited for; then each page is let go of. When this
/// returns the device can no longer reach any of them. A 2 MiB leaf a
/// range meets is unmapped whole; what is not mapped is passed over.
pub fn unmapPages(dom: *const Domain, ranges: []const Range) void {
    switch (kind) {
        .none => {},
        .vtd => vtd.unmapPages(dom, ranges),
        .amdvi => amdvi.unmapPages(dom, ranges),
    }
}

/// The level of the leaf that maps the bus address `at` of the domain
/// (0 a 4 KiB page, 1 a 2 MiB one), null if nothing does.
pub fn leafLevel(dom: *const Domain, at: u64) ?u3 {
    return switch (kind) {
        .none => null,
        .vtd => vtd.leafLevel(dom, at),
        .amdvi => amdvi.leafLevel(dom, at),
    };
}

/// The memory of the I/O page tables, for `iommu_table.zig`: the page
/// allocator's, through the direct map.
pub const KernelMem = struct {
    pub fn entries(phys: u64) *[512]u64 {
        return @ptrCast(@alignCast(pmm.physToVirt(phys)));
    }

    pub fn allocTable() ?u64 {
        return pmm.allocZeroed();
    }

    pub fn freeTable(phys: u64) void {
        pmm.free(phys);
    }

    /// The cache line of `p` written back (for a unit whose walks do
    /// not snoop the CPU's caches).
    pub fn flush(p: *const u64) void {
        asm volatile ("clflush (%[p])"
            :
            : [p] "r" (p),
            : .{ .memory = true });
    }

    /// The hold `mapPages` took on each page let go of.
    pub fn release(phys: u64, pages: usize) void {
        for (0..pages) |k| pmm.release(phys + k * iova.PAGE);
    }
};

/// Bus addresses of a domain given out for mappings made one request at
/// a time: a window of them, from `base` (on a 2 MiB boundary, so that
/// a block of 512 pages can be one leaf), with a page's bit each.
pub const Window = struct {
    dom: *const Domain,
    /// Held only while blocks are taken or given back, never with
    /// another IOMMU lock.
    lock: SpinLock = .{ .rank = .condition_nested },
    ids: iova.Allocator,

    /// A window of `pages` (a multiple of 64) bus addresses from `base`
    /// of `dom`, which outlives it.
    pub fn init(w: *Window, dom: *const Domain, base: u64, pages: u64) Error!void {
        if (pages == 0 or pages % 64 != 0 or base % (512 * iova.PAGE) != 0) return error.Range;
        const words = heap.allocator.alloc(u64, @intCast(pages / 64)) catch return error.OutOfMemory;
        w.* = .{ .dom = dom, .ids = iova.Allocator.init(base, words) };
    }

    /// Its memory freed; whatever it mapped unmapped first.
    pub fn deinit(w: *Window) void {
        heap.allocator.free(w.ids.words);
    }

    /// The pages mapped from a block of bus addresses of their own
    /// (`mapPages`): its address, which `unmap` takes back with their
    /// count. `NoSpace` if the window has no block that large free.
    pub fn map(w: *Window, pages: []const u64, write: bool) Error!u64 {
        return w.mapTelling(pages, write, true);
    }

    /// `map` for one of a batch (`mapPagesUntold`): the batch is told to
    /// the unit with `tellMapped` before the device gets its addresses.
    pub fn mapUntold(w: *Window, pages: []const u64, write: bool) Error!u64 {
        return w.mapTelling(pages, write, false);
    }

    /// The bus addresses `first` to `end` of a batch `mapUntold` mapped
    /// told to the unit (`iommu.tellMapped`): one waited invalidation,
    /// where the unit needs it.
    pub fn tellMapped(w: *Window, first: u64, end: u64) void {
        iommu_tellMapped(w.dom, first, end);
    }

    fn mapTelling(w: *Window, pages: []const u64, write: bool, tell: bool) Error!u64 {
        const at = blk: {
            const held = w.lock.acquire();
            defer w.lock.release(held);
            break :blk w.ids.alloc(pages.len) orelse return error.NoSpace;
        };
        mapPagesTelling(w.dom, at, pages, write, tell) catch |e| {
            w.give(&.{.{ .iova = at, .pages = pages.len }});
            return e;
        };
        return at;
    }

    /// What `map` mapped, a batch of it, unmapped (`unmapPages`: one
    /// waited invalidation), then its bus addresses free again.
    pub fn unmap(w: *Window, ranges: []const Range) void {
        unmapPages(w.dom, ranges);
        w.give(ranges);
    }

    fn give(w: *Window, ranges: []const Range) void {
        const held = w.lock.acquire();
        defer w.lock.release(held);
        for (ranges) |r| {
            if (!w.ids.free(r.iova, r.pages)) std.log.scoped(.iommu).err("bus addresses 0x{x} ({d} pages) given back that were not given out", .{ r.iova, r.pages });
        }
    }
};

/// The device's domain taken down: from now on every DMA it makes is
/// stopped and recorded, the caches invalidated, its page tables freed,
/// and every page still mapped in it let go of (`mapPages`).
pub fn detach(dom: *const Domain, d: pci.Device) void {
    switch (kind) {
        .none => {},
        .vtd => vtd.detach(dom, d),
        .amdvi => amdvi.detach(dom, d),
    }
}

/// How many domains of devices handed to processes there are now, on
/// every unit.
pub fn domainsInUse() usize {
    return switch (kind) {
        .none => 0,
        .vtd => vtd.domainsInUse(),
        .amdvi => amdvi.domainsInUse(),
    };
}

/// A device's source id, as faults name it: bus, device, function.
pub fn sourceId(bus: u8, dev: u8, func: u8) u16 {
    return (@as(u16, bus) << 8) | (@as(u16, dev & 31) << 3) | (func & 7);
}

/// A fault a unit recorded, from its interrupt: logged (unless
/// `quiet`: one like the fault before it, which the unit's driver
/// counts and logs once), and told to `on_fault`.
pub fn report(f: Fault, quiet: bool) void {
    if (!quiet) log.warn("DMA fault: {x:0>2}:{x:0>2}.{d} {s} 0x{x}: reason 0x{x}", .{
        f.source >> 8,                         (f.source >> 3) & 31, f.source & 7,
        if (f.write) "writing" else "reading", f.address,            f.reason,
    });
    if (on_fault) |cb| cb(f);
}

/// `tellMapped` by another name, for `Window`, whose own hides it.
const iommu_tellMapped = tellMapped;
