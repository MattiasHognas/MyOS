//! AMD's IOMMU, AMD-Vi, behind `iommu.zig`. The IOMMUs are found in the
//! ACPI table IVRS at boot and left as the firmware left them;
//! translation is turned on the first time a device is handed to a
//! process, with what `iommu.zig` says of it:
//!
//! - a device table with an entry for every requester id up to the
//!   highest bus the PCI scan or the table names, each passing its
//!   device through untranslated (paging mode 0) in domain 0, but those
//!   handed to processes: theirs point to their domain's I/O page table
//!   (three levels of AMD's v1 format, `iommu_table.zig`, with 2 MiB
//!   leaves where the pages are one aligned run), and once taken back
//!   to an empty table in domain 1, so that their DMA is stopped and logged;
//! - a command buffer, through which every change of an entry or a
//!   table is invalidated (INVALIDATE_DEVTAB_ENTRY,
//!   INVALIDATE_IOMMU_PAGES, of a range of pages with its size bit) and
//!   waited for (COMPLETION_WAIT, which stores a number the driver spins
//!   on): the commands of one change and the wait after them are told to
//!   the IOMMU with one write of the tail;
//! - an event log, read in the interrupt the IOMMU raises through its
//!   own PCI function's MSI: each stopped request is told
//!   (`iommu.report`), as VT-d's faults are.
//!
//! Interrupts are not remapped (every entry's IV is clear), as with
//! VT-d. A device whose requests reach the IOMMU under another's id (one
//! behind a PCIe-to-PCI bridge) is not handed out: it would share its
//! entry. The encodings are in `amdvi_core.zig`.

const std = @import("std");

const iommu = @import("iommu.zig");
const Domain = iommu.Domain;
const Error = iommu.Error;
const amd = @import("amdvi_core.zig");
const iova_ = @import("iova.zig");
const io_table = @import("iommu_table.zig");
const Pt = io_table.Table(amd.V1Format, iommu.KernelMem);
const pci = @import("pci.zig");
const msi = @import("msi.zig");
const acpi = @import("../firmware/acpi.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const idt = @import("../arch/x86_64/idt.zig");
const apic = @import("../arch/x86_64/apic.zig");
const pmm = @import("../kernel/pmm.zig");
const SpinLock = @import("../kernel/sync/spinlock.zig").SpinLock;

const log = std.log.scoped(.iommu);

const MAX_UNITS = 4;

/// The domain of the devices passed through, and of those taken back.
const DID_PASS: u16 = 0;
const DID_BLOCKED: u16 = 1;

/// An IOMMU as the kernel drives it.
const Hw = struct {
    regs: usize,
    /// Entries of tables not present may be cached (the capability's
    /// NpCache): a page mapped is invalidated too.
    np_cache: bool,
    /// The device table (physical) and its pages, once translation is on.
    devtab: u64 = 0,
    devtab_pages: usize = 0,
    /// The command buffer, where the next command goes, and how many
    /// were put there since the IOMMU was last told (`wait`).
    cmd: u64 = 0,
    cmd_tail: u64 = 0,
    cmd_pending: usize = 0,
    /// The event log and where the next event is read.
    events: u64 = 0,
    event_head: u64 = 0,
    /// A page whose first word COMPLETION_WAIT stores into, and the
    /// number stored last.
    wait_page: u64 = 0,
    wait_seq: u64 = 0,
    /// The empty table the entries of devices taken back point to.
    empty: u64 = 0,
    /// The domain ids given out: 0 and 1 are kept, a device handed to a
    /// process takes the lowest free above them.
    dids: [4]u64 = .{ 0b11, 0, 0, 0 },
};

var units: [MAX_UNITS]amd.Unit = undefined;
var hw: [MAX_UNITS]Hw = undefined;
var n_units: usize = 0;
var event_vector: u8 = 0;

/// Held while tables and registers change. Taken inside a handed-out
/// device's lock (`kernel/pcidev.zig`).
var lock: SpinLock = .{ .rank = .condition_nested };

/// Find the IOMMUs: the IVRS table read, each one's registers mapped.
/// Nothing is turned on. Call after the PCI scan, once. Whether there is
/// one to drive.
pub fn init() bool {
    const table = acpi.findTable("IVRS") orelse return false;
    const ivrs = amd.parseIvrs(table, &units) orelse {
        log.warn("the IVRS table cannot be read", .{});
        return false;
    };
    for (units[0..ivrs.count], 0..) |*u, k| {
        const i = n_units;
        if (u.segment != 0) {
            log.warn("AMD-Vi at 0x{x}: PCI segment {d}, left alone", .{ u.base, u.segment });
            continue;
        }
        const regs = vmm.mapMmio(u.base, amd.MMIO_SIZE);
        if (read64(regs, amd.REG_CONTROL) & amd.CTL_IOMMU_EN != 0) {
            log.warn("AMD-Vi at 0x{x}: translation already on; left alone", .{u.base});
            continue;
        }
        const own = functionOf(u.device);
        // NpCache, in the capability header of its PCI function.
        const cap_header = if (own) |f| pci.read32(f, @truncate(u.cap_offset)) else 0;
        hw[i] = .{ .regs = regs, .np_cache = cap_header & (1 << 26) != 0 };
        log.info("AMD-Vi at 0x{x}: {x:0>2}:{x:0>2}.{d}, {d} device range(s){s}, {d}-bit bus addresses", .{
            u.base,                                                     u.device >> 8,                           (u.device >> 3) & 31, u.device & 7, u.n_ranges,
            if (u.overflow) " (not all read: none handed out)" else "", @as(u32, 12) + 9 * @as(u32, amd.LEVELS),
        });
        // Those left alone dropped: the units kept are the first ones.
        if (i != k) units[i] = u.*;
        n_units += 1;
    }
    return n_units != 0;
}

/// The PCI function of requester id `id`, if the scan found it.
fn functionOf(id: u16) ?pci.Device {
    for (pci.devices()) |d| {
        if (amd.deviceId(d.bus, d.dev, d.func) == id) return d;
    }
    return null;
}

/// Whether an IOMMU covers `d` under its own id, so that its DMA can be
/// confined.
pub fn covers(d: pci.Device) bool {
    return unitOf(d) != null;
}

fn unitOf(d: pci.Device) ?usize {
    const id = amd.deviceId(d.bus, d.dev, d.func);
    const u = amd.unitFor(units[0..n_units], id) orelse return null;
    if (u.requester != id or units[u.unit].overflow) return null;
    return u.unit;
}

/// `d` made a domain of its own (`iommu.attach`).
pub fn attach(d: pci.Device) Error!Domain {
    const i = unitOf(d) orelse return error.NoUnit;
    const held = lock.acquire();
    defer lock.release(held);
    const h = &hw[i];
    if (h.devtab == 0) try enable(i);
    const did = takeDid(h) orelse return error.NoDomain;
    errdefer giveDid(h, did);
    const table = pmm.allocZeroed() orelse return error.OutOfMemory;
    const id = amd.deviceId(d.bus, d.dev, d.func);
    // The domain first, then the word with the table and the mode: a
    // walk between the two sees the device still passed through.
    setEntry(h, id, amd.dteTranslated(table, amd.LEVELS, did), false);
    command(h, amd.invalidateDevtabEntry(id));
    command(h, amd.invalidatePages(did, null));
    wait(h);
    return .{ .unit = @intCast(i), .did = did, .table = table, .levels = amd.LEVELS };
}

/// Pages mapped in the domain (`iommu.mapPages`); `done` says how many
/// were mapped (those mapped before an error are unmapped again, and
/// let go of).
pub fn mapPages(dom: *const Domain, at: u64, pages: []const u64, write: bool, tell: bool, done: *usize) Error!void {
    done.* = 0;
    const end = at + pages.len * amd.PAGE;
    if (at % amd.PAGE != 0 or end > amd.limit(dom.levels) or end < at) return error.Range;
    if (pages.len == 0) return;
    const held = lock.acquire();
    defer lock.release(held);
    const h = &hw[dom.unit];
    var dropped: io_table.Dropped = .{};
    const result = Pt.map(dom.table, dom.levels, at, pages, write, true, done, &dropped);
    // A table of pages a 2 MiB leaf took the place of is freed once the
    // IOMMU was told to forget the range; one that caches entries not
    // present is told of every mapping.
    if (dropped.n != 0 or (tell and h.np_cache and done.* != 0)) {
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
    if (at >= amd.limit(dom.levels)) return null;
    const held = lock.acquire();
    defer lock.release(held);
    return Pt.leafLevel(dom.table, dom.levels, at);
}

/// Whether the unit of `dom` may hold entries that were not present
/// (`iommu.cachesNotPresent`).
pub fn cachesNotPresent(dom: *const Domain) bool {
    return hw[dom.unit].np_cache;
}

/// The unit told to forget what it holds of `block` of the domain, waited
/// for (`iommu.tellMapped`).
pub fn tellMapped(dom: *const Domain, block: iova_.Block) void {
    if (block.base >= amd.limit(dom.levels)) return;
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
    const lim = amd.limit(dom.levels);
    var any = false;
    for (ranges) |r| {
        if (r.iova % amd.PAGE != 0 or r.end() > lim or r.pages == 0) continue;
        Pt.hide(dom.table, dom.levels, r.iova, r.end());
        any = true;
    }
    if (!any) return;
    invalidateRange(h, dom.did, iova_.coverAll(ranges));
    for (ranges) |r| {
        if (r.iova % amd.PAGE != 0 or r.end() > lim or r.pages == 0) continue;
        Pt.clear(dom.table, dom.levels, r.iova, r.end());
    }
}

/// Domain `did`'s translations of the pages of `block` thrown away (the
/// cached table entries above them too), with one command, waited for.
fn invalidateRange(h: *Hw, did: u16, block: iova_.Block) void {
    command(h, amd.invalidateRange(did, block.base, block.order));
    wait(h);
}

/// The device's domain taken down (`iommu.detach`): its entry pointed
/// to the empty table, in the domain of those taken back, so that every
/// DMA it makes is stopped and logged.
pub fn detach(dom: *const Domain, d: pci.Device) void {
    const held = lock.acquire();
    defer lock.release(held);
    const h = &hw[dom.unit];
    const id = amd.deviceId(d.bus, d.dev, d.func);
    // The table first: between the two words the device's requests
    // walk the empty table, tagged with its own domain still.
    setEntry(h, id, amd.dteTranslated(h.empty, amd.LEVELS, DID_BLOCKED), true);
    command(h, amd.invalidateDevtabEntry(id));
    command(h, amd.invalidatePages(dom.did, null));
    wait(h);
    Pt.free(dom.table, dom.levels - 1);
    giveDid(h, dom.did);
}

/// Device table entry `id` set to `e`: its first word (valid, the
/// table, the mode) last, or first if `table_first`.
fn setEntry(h: *Hw, id: u16, e: [4]u64, table_first: bool) void {
    const slot = entries(h.devtab)[@as(usize, id) * 4 ..][0..4];
    if (table_first) @atomicStore(u64, &slot[0], e[0], .release);
    slot[3] = e[3];
    slot[2] = e[2];
    @atomicStore(u64, &slot[1], e[1], .release);
    if (!table_first) @atomicStore(u64, &slot[0], e[0], .release);
}

fn entries(table: u64) [*]u64 {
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
    while (did < h.dids.len * 64) : (did += 1) {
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

/// The highest bus the device table must reach for IOMMU `i`: the
/// scan's devices it covers, and every id its table names.
fn lastBus(i: usize) u8 {
    var last: u8 = @truncate(units[i].last_id >> 8);
    for (pci.devices()) |d| {
        if (amd.unitFor(units[0..n_units], amd.deviceId(d.bus, d.dev, d.func))) |u| {
            if (u.unit == i) last = @max(last, d.bus);
        }
    }
    return last;
}

/// Translation turned on for IOMMU `i`: its device table, every entry
/// passing its device through; its command buffer and event log; its
/// events' interrupt routed to this CPU.
fn enable(i: usize) Error!void {
    const h = &hw[i];
    const u = &units[i];
    // The device table is one run of pages: taken from a 2 MiB run, the
    // pages past it given back.
    const pages = amd.devtabPages(lastBus(i));
    const devtab = pmm.allocHugeZeroed() orelse return error.OutOfMemory;
    for (pages..512) |k| pmm.free(devtab + k * amd.PAGE);
    const cmd = pmm.allocZeroed();
    const events = pmm.allocZeroed();
    const wait_page = pmm.allocZeroed();
    const empty = pmm.allocZeroed();
    if (cmd == null or events == null or wait_page == null or empty == null) {
        for ([_]?u64{ cmd, events, wait_page, empty }) |p| if (p) |q| pmm.free(q);
        for (0..pages) |k| pmm.free(devtab + k * amd.PAGE);
        return error.OutOfMemory;
    }
    const t = entries(devtab);
    const pass = amd.dtePassThrough(DID_PASS);
    for (0..pages * 4096 / 32) |k| @memcpy(t[k * 4 ..][0..4], &pass);
    h.* = .{
        .regs = h.regs,
        .np_cache = h.np_cache,
        .devtab = devtab,
        .devtab_pages = pages,
        .cmd = cmd.?,
        .events = events.?,
        .wait_page = wait_page.?,
        .empty = empty.?,
    };
    write64(h.regs, amd.REG_DEVTAB, amd.devtabBase(devtab, pages));
    write64(h.regs, amd.REG_CMD_BASE, amd.ringBase(h.cmd));
    write64(h.regs, amd.REG_CMD_HEAD, 0);
    write64(h.regs, amd.REG_CMD_TAIL, 0);
    write64(h.regs, amd.REG_EVT_BASE, amd.ringBase(h.events));
    write64(h.regs, amd.REG_EVT_HEAD, 0);
    write64(h.regs, amd.REG_EVT_TAIL, 0);
    write64(h.regs, amd.REG_STATUS, amd.ST_EVENT_OVERFLOW | amd.ST_EVENT_INT | amd.ST_COMP_WAIT_INT);
    // Its events' interrupt: through the MSI of its own function.
    if (functionOf(u.device)) |f| {
        if (msi.find(f)) |cap| {
            if (event_vector == 0) event_vector = idt.claimVector(onEvent) orelse 0;
            if (event_vector != 0) msi.route(f, cap, event_vector, apic.id());
        }
    }
    if (event_vector == 0) log.warn("AMD-Vi at 0x{x}: no interrupt for its events; DMA faults are not told", .{u.base});
    var ctl = read64(h.regs, amd.REG_CONTROL);
    ctl |= amd.CTL_CMD_BUF_EN | amd.CTL_EVENT_LOG_EN | amd.CTL_EVENT_INT_EN;
    if (u.flags & (1 << 5) != 0) ctl |= amd.CTL_COHERENT;
    write64(h.regs, amd.REG_CONTROL, ctl);
    write64(h.regs, amd.REG_CONTROL, ctl | amd.CTL_IOMMU_EN);
    // Nothing the IOMMU may have cached from before is used: every
    // device it covers read again, domain 0's translations thrown away.
    for (pci.devices()) |d| {
        const id = amd.deviceId(d.bus, d.dev, d.func);
        if (amd.unitFor(units[0..n_units], id)) |c| {
            if (c.unit == i) command(h, amd.invalidateDevtabEntry(c.requester));
        }
    }
    command(h, amd.invalidatePages(DID_PASS, null));
    command(h, amd.invalidatePages(DID_BLOCKED, null));
    wait(h);
    log.info("translation on: devices handed to processes in domains of their own, the others passed through", .{});
}

/// A command put in the buffer; the IOMMU is told of it by the `wait`
/// that ends every use of the buffer (under the lock, so the buffer is
/// empty whenever the lock is free: its head is never read). One more
/// than the buffer holds with that wait is waited for first.
fn command(h: *Hw, c: [2]u64) void {
    if (h.cmd_pending + 2 >= amd.RING_ENTRIES) wait(h);
    put(h, c);
}

fn put(h: *Hw, c: [2]u64) void {
    const slot = entries(h.cmd)[h.cmd_tail / 8 ..][0..2];
    slot[0] = c[0];
    slot[1] = c[1];
    h.cmd_tail = (h.cmd_tail + 16) % amd.RING_BYTES;
    h.cmd_pending += 1;
}

/// Every command before this done: a COMPLETION_WAIT after them, the
/// tail written once for all, and the number it stores waited for.
fn wait(h: *Hw) void {
    h.wait_seq += 1;
    const word: *volatile u64 = @ptrCast(@alignCast(pmm.physToVirt(h.wait_page)));
    put(h, amd.completionWait(h.wait_page, h.wait_seq));
    h.cmd_pending = 0;
    write64(h.regs, amd.REG_CMD_TAIL, h.cmd_tail);
    var spins: usize = 0;
    while (word.* != h.wait_seq) : (spins += 1) {
        if (spins > 10_000_000) {
            log.err("a completion wait did not end", .{});
            return;
        }
        std.atomic.spinLoopHint();
    }
}

/// The events' interrupt: each event logged is read, those of a
/// device's stopped request told (`iommu.report`), the others logged;
/// the log restarted if it overflowed.
fn onEvent(_: *idt.Frame) void {
    for (hw[0..n_units]) |*h| {
        if (h.devtab == 0) continue;
        const status = read64(h.regs, amd.REG_STATUS);
        if (status & (amd.ST_EVENT_INT | amd.ST_EVENT_OVERFLOW) == 0) continue;
        write64(h.regs, amd.REG_STATUS, amd.ST_EVENT_INT);
        const log_words = entries(h.events);
        const tail = read64(h.regs, amd.REG_EVT_TAIL) & 0x7FFF0;
        // A DMA stopped is told as a fault for each access of it: those
        // like the one before are counted, and logged once.
        var last: ?iommu.Fault = null;
        var repeats: usize = 0;
        while (h.event_head != tail) {
            const slot = log_words[h.event_head / 8 ..][0..2];
            const e = amd.eventOf(@atomicLoad(u64, &slot[0], .acquire), slot[1]) orelse break;
            slot[0] = 0;
            slot[1] = 0;
            h.event_head = (h.event_head + 16) % amd.RING_BYTES;
            if (e.isFault()) {
                const f: iommu.Fault = .{ .source = e.device, .address = e.address & ~(amd.PAGE - 1), .reason = e.info(), .write = e.isWrite() };
                const same = if (last) |l| std.meta.eql(l, f) else false;
                if (same) repeats += 1 else {
                    if (repeats != 0) log.warn("and {d} more like it", .{repeats});
                    repeats = 0;
                }
                iommu.report(f, same);
                last = f;
            } else {
                log.warn("event 0x{x}: device {x:0>4}, address 0x{x}", .{ e.info(), e.device, e.address });
            }
        }
        if (repeats != 0) log.warn("and {d} more like it", .{repeats});
        write64(h.regs, amd.REG_EVT_HEAD, h.event_head);
        if (status & amd.ST_EVENT_OVERFLOW != 0) {
            // Events were lost: the log off, the overflow cleared, on
            // again (from where it stands).
            log.warn("the event log overflowed: events were lost", .{});
            const ctl = read64(h.regs, amd.REG_CONTROL);
            write64(h.regs, amd.REG_CONTROL, ctl & ~amd.CTL_EVENT_LOG_EN);
            write64(h.regs, amd.REG_STATUS, amd.ST_EVENT_OVERFLOW);
            write64(h.regs, amd.REG_CONTROL, ctl | amd.CTL_EVENT_LOG_EN);
        }
    }
}

fn read64(regs: usize, off: usize) u64 {
    return @as(*volatile u64, @ptrFromInt(regs + off)).*;
}

fn write64(regs: usize, off: usize, v: u64) void {
    @as(*volatile u64, @ptrFromInt(regs + off)).* = v;
}
