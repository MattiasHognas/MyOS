//! The parts of the AMD-Vi driver (`amdvi.zig`) that do not touch the
//! hardware: the ACPI table that says where the IOMMUs are (IVRS) and
//! which devices each covers under which requester id, the encodings of
//! the device table's entries and of the I/O page tables (AMD's "v1"
//! format), the commands written to the command buffer, and an entry of
//! the event log read back. Tested on the host
//! (`tests/host/amdvi_test.zig`).
//!
//! The facts used, from AMD's "I/O Virtualization Technology (IOMMU)
//! Specification" (48882, revision 3), as Linux's `amd_iommu` driver
//! reads it, checked by running them on QEMU's `amd-iommu` (11.1): a
//! device table of 32-byte entries, one per requester id (bus, device,
//! function), in 4 KiB pages the table base register counts; I/O page
//! tables of 512 entries of 8 bytes, present in bit 0, the next level in
//! bits 11:9 (0 a page), read in bit 61 and write in bit 62, the
//! permissions of every level and of the device table entry ANDed; a
//! command buffer and an event log of 16-byte entries, their heads and
//! tails byte offsets in registers.
//!
//! What the table and the registers say is the firmware's and the
//! hardware's: every length is checked before it is read, and a block
//! that does not fit is left out.

const std = @import("std");

pub const PAGE: u64 = 4096;

// Registers, by their offset from the IOMMU's base. The registers are
// 16 KiB.

pub const MMIO_SIZE: usize = 0x4000;
pub const REG_DEVTAB: usize = 0x0000;
pub const REG_CMD_BASE: usize = 0x0008;
pub const REG_EVT_BASE: usize = 0x0010;
pub const REG_CONTROL: usize = 0x0018;
pub const REG_EXT_FEATURES: usize = 0x0030;
pub const REG_CMD_HEAD: usize = 0x2000;
pub const REG_CMD_TAIL: usize = 0x2008;
pub const REG_EVT_HEAD: usize = 0x2010;
pub const REG_EVT_TAIL: usize = 0x2018;
pub const REG_STATUS: usize = 0x2020;

/// The control register's bits.
pub const CTL_IOMMU_EN: u64 = 1 << 0;
pub const CTL_EVENT_LOG_EN: u64 = 1 << 2;
pub const CTL_EVENT_INT_EN: u64 = 1 << 3;
pub const CTL_COHERENT: u64 = 1 << 10;
pub const CTL_CMD_BUF_EN: u64 = 1 << 12;

/// The status register's bits (the first three written 1 to clear).
pub const ST_EVENT_OVERFLOW: u64 = 1 << 0;
pub const ST_EVENT_INT: u64 = 1 << 1;
pub const ST_COMP_WAIT_INT: u64 = 1 << 2;

/// The command buffer and the event log: one page each, 256 entries of
/// 16 bytes (the least the hardware takes, a length of 2^8).
pub const RING_ENTRIES = 256;
pub const RING_BYTES: u64 = RING_ENTRIES * 16;

/// The value of the command buffer's or the event log's base register
/// for a ring of one page at `phys`.
pub fn ringBase(phys: u64) u64 {
    return (phys & ADDR) | (@as(u64, 8) << 56);
}

/// The device table: 32 bytes for each requester id, so a bus is two
/// pages. The pages needed for buses 0 to `last_bus`.
pub fn devtabPages(last_bus: u8) usize {
    return (@as(usize, last_bus) + 1) * 2;
}

/// The device table base register's value for `pages` pages at `phys`.
pub fn devtabBase(phys: u64, pages: usize) u64 {
    return (phys & ADDR) | @as(u64, @intCast(pages - 1));
}

/// A requester id: bus, device and function, as the device table is
/// indexed and events name a device.
pub fn deviceId(bus: u8, dev: u8, func: u8) u16 {
    return (@as(u16, bus) << 8) | (@as(u16, dev & 31) << 3) | (func & 7);
}

// The device table's entries (four words).

pub const DTE_V: u64 = 1 << 0;
pub const DTE_TV: u64 = 1 << 1;
pub const DTE_IR: u64 = 1 << 61;
pub const DTE_IW: u64 = 1 << 62;
pub const ADDR: u64 = 0x000F_FFFF_FFFF_F000;

/// An entry passing a device's requests through untranslated (paging
/// mode 0, reads and writes allowed), in domain `did`. Its interrupts
/// are not remapped (the third word's IV clear): they go through as
/// they are.
pub fn dtePassThrough(did: u16) [4]u64 {
    return .{ DTE_V | DTE_TV | DTE_IR | DTE_IW, did, 0, 0 };
}

/// An entry translating a device's requests through the page table at
/// `table` of `levels`, in domain `did`; its interrupts not remapped.
pub fn dteTranslated(table: u64, levels: u3, did: u16) [4]u64 {
    return .{ (table & ADDR) | (@as(u64, levels) << 9) | DTE_V | DTE_TV | DTE_IR | DTE_IW, did, 0, 0 };
}

/// The paging mode (levels) an entry translates with; 0 passes through.
pub fn dteMode(e: [4]u64) u3 {
    return @truncate(e[0] >> 9);
}

// The I/O page tables (v1).

pub const PTE_PR: u64 = 1 << 0;
pub const PTE_FC: u64 = 1 << 60; // the device's access made coherent
pub const PTE_IR: u64 = 1 << 61;
pub const PTE_IW: u64 = 1 << 62;

/// The levels of the tables the driver makes: three, 39-bit bus
/// addresses, which every AMD IOMMU walks (and far past the bus
/// addresses given out, `pcidev_uapi.DMA_BASE`).
pub const LEVELS: u3 = 3;

/// The entry of a table at `level` (0 the table of pages) pointing to
/// the next table, at `phys`: its next-level field says that table's
/// level counted from 1, which is `level`. Both permissions: the leaves
/// say what is allowed.
pub fn pde(phys: u64, level: u3) u64 {
    std.debug.assert(level > 0);
    return (phys & ADDR) | (@as(u64, level) << 9) | PTE_PR | PTE_IR | PTE_IW;
}

/// The entry for the 4 KiB page at `phys` (next level 0), readable by
/// the device, and writable if `write`.
pub fn pte(phys: u64, write: bool) u64 {
    return (phys & ADDR) | PTE_PR | PTE_FC | PTE_IR | (if (write) PTE_IW else 0);
}

/// The index at `level` (0 the table of pages) of bus address `iova`.
pub fn index(iova: u64, level: u3) usize {
    return @intCast((iova >> @intCast(12 + 9 * @as(u32, level))) & 511);
}

/// The highest bus address plus one a table of `levels` translates.
pub fn limit(levels: u3) u64 {
    return @as(u64, 1) << @intCast(12 + 9 * @as(u32, levels));
}

// Commands (two words; the opcode in the first's bits 63:60).

pub const CMD_COMPLETION_WAIT: u64 = 1;
pub const CMD_INVALIDATE_DEVTAB_ENTRY: u64 = 2;
pub const CMD_INVALIDATE_IOMMU_PAGES: u64 = 3;

/// COMPLETION_WAIT: when every command before it is done, `data` is
/// stored at `phys` (8-byte aligned).
pub fn completionWait(phys: u64, data: u64) [2]u64 {
    return .{ (phys & 0x000F_FFFF_FFFF_FFF8) | 1 | (CMD_COMPLETION_WAIT << 60), data };
}

/// INVALIDATE_DEVTAB_ENTRY: the entry of `id` read again.
pub fn invalidateDevtabEntry(id: u16) [2]u64 {
    return .{ @as(u64, id) | (CMD_INVALIDATE_DEVTAB_ENTRY << 60), 0 };
}

/// The address an INVALIDATE_IOMMU_PAGES with its size bit names for
/// every page.
pub const ALL_PAGES: u64 = 0x7FFF_FFFF_FFFF_F000;

/// INVALIDATE_IOMMU_PAGES: the translations of domain `did` thrown
/// away, of every bus address (`page` null) or of the page at `page`,
/// the cached table entries above them too.
pub fn invalidatePages(did: u16, page: ?u64) [2]u64 {
    const pde_bit: u64 = 1 << 1;
    const size_bit: u64 = 1 << 0;
    const second = if (page) |p| (p & ~(PAGE - 1)) | pde_bit else ALL_PAGES | size_bit | pde_bit;
    return .{ (@as(u64, did) << 32) | (CMD_INVALIDATE_IOMMU_PAGES << 60), second };
}

/// INVALIDATE_IOMMU_PAGES of the 2^order pages from `base` (aligned to
/// their size) of domain `did`, the cached table entries above them
/// too. Above one page the size bit is set and the address says the
/// size: every bit below the block's size set, the first clear bit
/// from bit 12 up is that of its size (as Linux's `build_inv_address`).
/// A block of 2^40 pages or more is every page.
pub fn invalidateRange(did: u16, base: u64, order: u6) [2]u64 {
    if (order == 0) return invalidatePages(did, base);
    if (order >= 40) return invalidatePages(did, null);
    const pde_bit: u64 = 1 << 1;
    const size_bit: u64 = 1 << 0;
    const low: u64 = (@as(u64, 1) << @intCast(12 + @as(u32, order) - 1)) - 1;
    const second = ((base | low) & ~(PAGE - 1)) | size_bit | pde_bit;
    return .{ (@as(u64, did) << 32) | (CMD_INVALIDATE_IOMMU_PAGES << 60), second };
}

/// The v1 format, for `iommu_table.zig`: a leaf is an entry whose next
/// level is 0, a 2 MiB page one table above the pages; one made not
/// present keeps everything but its present bit.
pub const V1Format = struct {
    pub const flush_entries = false;

    pub fn present(e: u64) bool {
        return e & PTE_PR != 0;
    }

    pub fn leaf(e: u64, level: u3) bool {
        return level == 0 or (e >> 9) & 7 == 0;
    }

    pub fn addr(e: u64) u64 {
        return e & ADDR;
    }

    pub fn table(phys: u64, level: u3) u64 {
        return pde(phys, level);
    }

    pub fn page(phys: u64, write: bool, level: u3) u64 {
        _ = level;
        return pte(phys, write);
    }

    pub fn hidden(e: u64) u64 {
        return e & ~PTE_PR;
    }
};

// The event log.

pub const EV_ILLEGAL_DEV_TABLE_ENTRY: u4 = 1;
pub const EV_IO_PAGE_FAULT: u4 = 2;
pub const EV_DEV_TAB_HARDWARE_ERROR: u4 = 3;
pub const EV_PAGE_TAB_HARDWARE_ERROR: u4 = 4;
pub const EV_ILLEGAL_COMMAND_ERROR: u4 = 5;
pub const EV_COMMAND_HARDWARE_ERROR: u4 = 6;

/// An entry of the event log: its code, the device it names, its
/// domain, its flags, and the address.
pub const Event = struct {
    code: u4,
    device: u16,
    domain: u16,
    flags: u12,
    address: u64,

    /// Its code and flags as one number (bits 63:48 of the first word),
    /// as a fault's reason is told.
    pub fn info(e: Event) u16 {
        return (@as(u16, e.code) << 12) | e.flags;
    }

    /// Whether it names a device whose request was stopped: a page
    /// fault, or an entry of the device's or a table it could not use.
    pub fn isFault(e: Event) bool {
        return e.code >= EV_ILLEGAL_DEV_TABLE_ENTRY and e.code <= EV_PAGE_TAB_HARDWARE_ERROR;
    }

    /// Whether the stopped request was a write: the flag RW (bit 5).
    pub fn isWrite(e: Event) bool {
        return e.flags & (1 << 5) != 0;
    }
};

/// The event in an entry of the log (its two words), or null if it is
/// all zero: not written yet (the driver zeroes each entry it reads).
pub fn eventOf(lo: u64, hi: u64) ?Event {
    if (lo == 0 and hi == 0) return null;
    return .{
        .code = @truncate(lo >> 60),
        .device = @truncate(lo),
        .domain = @truncate(lo >> 32),
        .flags = @truncate(lo >> 48),
        .address = hi,
    };
}

// The IVRS table.

/// The table's header and the fields after it: 36 bytes of the ACPI
/// header, the I/O virtualization information, 8 reserved.
const IVRS_HEADER = 48;

/// Devices an IOMMU covers: requester ids `first` to `last`, whose
/// requests reach it under `alias` if that is set (a bridge's id, for
/// the devices behind a PCIe-to-PCI bridge).
pub const Range = struct {
    first: u16,
    last: u16,
    alias: ?u16 = null,
};

pub const MAX_RANGES = 64;

/// An IOMMU (an IVHD block): its registers, its own PCI function, the
/// offset of its capability there, its flags, its PCI segment, and the
/// devices it covers.
pub const Unit = struct {
    base: u64,
    /// Its own requester id: its PCI function, through whose MSI its
    /// interrupts come; never a device it covers.
    device: u16,
    cap_offset: u16,
    /// Bit 5: its table walks are coherent with the CPU's caches.
    flags: u8,
    segment: u16,
    ranges: [MAX_RANGES]Range = undefined,
    n_ranges: usize = 0,
    /// More ranges than were kept: what it covers is not all known, so
    /// no device of it can be handed out.
    overflow: bool = false,
    /// The highest requester id any entry names (the I/O APIC's and the
    /// HPET's too): the device table reaches at least its bus.
    last_id: u16 = 0,

    fn add(u: *Unit, r: Range) void {
        if (u.n_ranges == MAX_RANGES) {
            u.overflow = true;
            return;
        }
        u.ranges[u.n_ranges] = r;
        u.n_ranges += 1;
        if (r.first != 0 or r.last != 0xFFFF) u.last_id = @max(u.last_id, r.last);
    }

    /// The id the requests of device `id` reach it under, or null if it
    /// does not cover it. Where entries overlap the last one says, as
    /// Linux reads them.
    pub fn requester(u: *const Unit, id: u16) ?u16 {
        var found: ?u16 = null;
        for (u.ranges[0..u.n_ranges]) |r| {
            if (id >= r.first and id <= r.last) found = r.alias orelse id;
        }
        return found;
    }
};

pub const Ivrs = struct {
    /// The I/O virtualization information: bits 14:8 the physical
    /// address size, 21:15 the virtual one.
    info: u32,
    count: usize,
    /// The type of the IVHD blocks used (0x10, 0x11 or 0x40).
    kind: u8,
};

/// The length of the device entry of `kind` at `entry`, or 0 if it is
/// one whose length is not known (the walk stops there).
fn entryLength(kind: u8, entry: []const u8) usize {
    if (kind < 0x80) return @as(usize, 4) << @intCast(kind >> 6);
    if (kind == 0xF0 and entry.len >= 22) return 22 + @as(usize, entry[21]); // ACPI HID
    return 0;
}

/// Read the IVRS table `table` (the whole table, its header first) into
/// `out`: of the IVHD blocks, those of the highest type the table has
/// (a firmware describes each IOMMU once for each type, the later types
/// with more fields). Null if it is not one (too short, or its length
/// past what was given).
pub fn parseIvrs(table: []const u8, out: []Unit) ?Ivrs {
    if (table.len < IVRS_HEADER or !std.mem.eql(u8, table[0..4], "IVRS")) return null;
    const length = std.mem.readInt(u32, table[4..8], .little);
    if (length < IVRS_HEADER or length > table.len) return null;
    var result: Ivrs = .{ .info = std.mem.readInt(u32, table[36..40], .little), .count = 0, .kind = 0 };
    // Which type.
    var at: usize = IVRS_HEADER;
    while (at + 4 <= length) {
        const kind = table[at];
        const len = std.mem.readInt(u16, table[at + 2 ..][0..2], .little);
        if (len < 4 or at + len > length) break;
        if ((kind == 0x10 or kind == 0x11 or kind == 0x40) and kind > result.kind) result.kind = kind;
        at += len;
    }
    if (result.kind == 0) return result;
    const header: usize = if (result.kind == 0x10) 24 else 40;
    at = IVRS_HEADER;
    while (at + 4 <= length) {
        const kind = table[at];
        const len = std.mem.readInt(u16, table[at + 2 ..][0..2], .little);
        if (len < 4 or at + len > length) break;
        defer at += len;
        if (kind != result.kind or len < header or result.count == out.len) continue;
        // Made in place: a unit is too large to copy on a kernel stack.
        const u = &out[result.count];
        u.* = .{
            .flags = table[at + 1],
            .device = std.mem.readInt(u16, table[at + 4 ..][0..2], .little),
            .cap_offset = std.mem.readInt(u16, table[at + 6 ..][0..2], .little),
            .base = std.mem.readInt(u64, table[at + 8 ..][0..8], .little),
            .segment = std.mem.readInt(u16, table[at + 16 ..][0..2], .little),
        };
        parseEntries(u, table[at + header .. at + len]);
        result.count += 1;
    }
    return result;
}

/// The device entries of a block into `u`'s ranges.
fn parseEntries(u: *Unit, entries: []const u8) void {
    // A range open: its first id, and its alias.
    var start: ?Range = null;
    var at: usize = 0;
    while (at + 4 <= entries.len) {
        const kind = entries[at];
        const len = entryLength(kind, entries[at..]);
        if (len == 0 or at + len > entries.len) {
            // An entry this does not know the length of: the rest
            // cannot be read, so what it covers is not all known.
            u.overflow = true;
            return;
        }
        const id = std.mem.readInt(u16, entries[at + 1 ..][0..2], .little);
        switch (kind) {
            1 => u.add(.{ .first = 0, .last = 0xFFFF }), // every device
            2, 0x46 => u.add(.{ .first = id, .last = id }), // one
            3, 0x47 => start = .{ .first = id, .last = id }, // a range's start
            0x42 => u.add(.{ .first = id, .last = id, .alias = std.mem.readInt(u16, entries[at + 5 ..][0..2], .little) }),
            0x43 => start = .{ .first = id, .last = id, .alias = std.mem.readInt(u16, entries[at + 5 ..][0..2], .little) },
            4 => if (start) |s| { // its end
                if (id >= s.first) u.add(.{ .first = s.first, .last = id, .alias = s.alias });
                start = null;
            },
            0x48 => u.last_id = @max(u.last_id, std.mem.readInt(u16, entries[at + 5 ..][0..2], .little)), // an I/O APIC or HPET
            else => {},
        }
        at += len;
    }
}

/// The IOMMU that covers device `id` of segment 0 and the id its
/// requests reach it under, or null if none does. An IOMMU's own
/// function is covered by none.
pub fn unitFor(units: []const Unit, id: u16) ?struct { unit: usize, requester: u16 } {
    for (units, 0..) |*u, i| {
        if (u.segment != 0 or u.device == id) continue;
        if (u.requester(id)) |r| return .{ .unit = i, .requester = r };
    }
    return null;
}
