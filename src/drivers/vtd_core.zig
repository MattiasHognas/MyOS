//! The parts of the VT-d driver (`iommu.zig`) that do not touch the
//! hardware: the ACPI table that says where the remapping units are
//! (DMAR) and which devices each covers, what the capability registers
//! say, the encodings of the root, context and page-table entries, the
//! commands written to the global command register, and a fault record
//! read back. Tested on the host (`tests/host/vtd_test.zig`).
//!
//! The facts used, from Intel's "Virtualization Technology for Directed
//! I/O" specification (revision 4), checked by running them on QEMU's
//! `intel-iommu` (11.1): legacy-mode tables (a root table of
//! 256 entries, one per bus, each pointing to a context table of 256
//! entries, one per device and function, 16 bytes each); second-level
//! page tables of 512 entries of 8 bytes, read in bit 0 and write in bit
//! 1; a context entry's translation type in bits 3:2 (00 through the
//! page table, 10 pass-through), its address width in the high word's
//! bits 2:0 and its domain in bits 23:8.
//!
//! What the table and the registers say is the firmware's and the
//! hardware's: every length is checked before it is read, and a unit or
//! a scope that does not fit is left out.

const std = @import("std");

pub const PAGE: u64 = 4096;

// Registers, by their offset from the unit's base.

pub const REG_VER: usize = 0x00;
pub const REG_CAP: usize = 0x08;
pub const REG_ECAP: usize = 0x10;
pub const REG_GCMD: usize = 0x18;
pub const REG_GSTS: usize = 0x1C;
pub const REG_RTADDR: usize = 0x20;
pub const REG_CCMD: usize = 0x28;
pub const REG_FSTS: usize = 0x34;
pub const REG_FECTL: usize = 0x38;
pub const REG_FEDATA: usize = 0x3C;
pub const REG_FEADDR: usize = 0x40;
pub const REG_FEUADDR: usize = 0x44;

/// Global command and status bits (the same bit in both registers).
pub const GCMD_TE: u32 = 1 << 31; // translation enable
pub const GCMD_SRTP: u32 = 1 << 30; // set root table pointer
pub const GCMD_IRE: u32 = 1 << 25; // interrupt remapping enable
pub const GCMD_QIE: u32 = 1 << 26; // queued invalidation enable

/// The fault status register: a fault is recorded (primary pending
/// fault), and records were lost (overflow).
pub const FSTS_PPF: u32 = 1 << 1;
pub const FSTS_PFO: u32 = 1 << 0;
/// The fault event control register's interrupt mask.
pub const FECTL_IM: u32 = 1 << 31;

/// The value to write to the global command register to issue `bit`:
/// what the status register says is on now, without the bits that are
/// commands done once (set root table, flush the write buffer, set the
/// interrupt table pointer and the advanced fault log), with `bit`.
/// Writing the status back unmasked would issue those again.
pub fn gcmdWith(gsts: u32, bit: u32) u32 {
    const persistent: u32 = (1 << 31) | (1 << 28) | (1 << 26) | (1 << 25) | (1 << 23);
    return (gsts & persistent) | bit;
}

/// The context-cache command register: invalidate the whole cache
/// (ICC, CIRG = global).
pub const CCMD_GLOBAL: u64 = (1 << 63) | (1 << 61);
/// Its busy bit: set while the invalidation runs.
pub const CCMD_ICC: u64 = 1 << 63;
/// The IOTLB invalidate register (at the extended capability's IRO
/// offset + 8): invalidate every domain's (IVT, IIRG = global), with
/// reads and writes drained first.
pub const IOTLB_GLOBAL: u64 = (1 << 63) | (1 << 60) | (1 << 49) | (1 << 48);
pub const IOTLB_IVT: u64 = 1 << 63;

/// The IOTLB invalidate register's value for domain `did`'s translations:
/// all of them (`block` null), or those of the pages of `block`, whose
/// address and mask go in the register before it (`ivaOf`).
pub fn iotlbRegister(did: u16, block: ?Block) u64 {
    const granularity: u64 = if (block == null) 2 else 3;
    return IOTLB_IVT | (granularity << 60) | (1 << 49) | (1 << 48) | (@as(u64, did) << 32);
}

/// The invalidate address register's value for `block`.
pub fn ivaOf(block: Block) u64 {
    return (block.base & ~(PAGE - 1)) | block.order;
}

/// A naturally aligned block of 2^order pages (`iova.zig`'s).
pub const Block = struct { base: u64, order: u6 };

// Queued invalidation: a ring of 16-byte descriptors in one page (256 of
// them), its head and tail byte offsets in registers.

pub const REG_IQH: usize = 0x80;
pub const REG_IQT: usize = 0x88;
pub const REG_IQA: usize = 0x90;
pub const GSTS_QIES: u32 = 1 << 26;
/// The fault status register's invalidation queue error.
pub const FSTS_IQE: u32 = 1 << 4;
pub const QUEUE_ENTRIES = 256;
pub const QUEUE_BYTES: u64 = QUEUE_ENTRIES * 16;

/// The queue address register's value for a queue of one page at
/// `phys` (queue size 0: 256 descriptors of 128 bits).
pub fn iqaOf(phys: u64) u64 {
    return phys & ~(PAGE - 1);
}

/// A context-cache invalidation of every entry (type 1, global).
pub fn qiContextGlobal() [2]u64 {
    return .{ 0x1 | (1 << 4), 0 };
}

/// An IOTLB invalidation (type 2) of every domain's translations,
/// draining what `drain` says (`Cap.drain`).
pub fn qiIotlbGlobal(drain: u64) [2]u64 {
    return .{ 0x2 | (1 << 4) | drain, 0 };
}

/// An IOTLB invalidation of domain `did`'s translations: all of them
/// (`block` null, domain-selective), or those of the pages of `block`
/// (page-selective, its order the address mask), the cached table
/// entries above them too (the invalidation hint clear).
pub fn qiIotlb(did: u16, block: ?Block, drain: u64) [2]u64 {
    if (block) |b| return .{ 0x2 | (3 << 4) | drain | (@as(u64, did) << 16), (b.base & ~(PAGE - 1)) | b.order };
    return .{ 0x2 | (2 << 4) | drain | (@as(u64, did) << 16), 0 };
}

/// An invalidation wait (type 5): when every descriptor before it is
/// done, `data` is written at `phys` (4-byte aligned; status write).
pub fn qiWait(phys: u64, data: u32) [2]u64 {
    return .{ 0x5 | (1 << 5) | (@as(u64, data) << 32), phys & ~@as(u64, 3) };
}

/// What the capability register says.
pub const Cap = struct {
    /// Domains the unit tells apart (its domain ids are below this).
    domains: u32,
    /// The page-table depths it walks: bit 1 three levels (39-bit
    /// addresses), bit 2 four (48-bit), bit 3 five.
    sagaw: u5,
    /// Where the fault recording registers are (bytes from the base),
    /// and how many.
    fault_offset: usize,
    fault_count: u32,
    /// Caching mode: entries that are not present may be cached too, so
    /// a change from not present to present is invalidated as any other.
    caching_mode: bool,
    /// Page-selective IOTLB invalidation, and the largest address mask
    /// it takes (2^mask pages at once).
    psi: bool = false,
    max_mask: u6 = 0,
    /// 2 MiB leaves in the second-level tables.
    large_2m: bool = false,
    /// An IOTLB invalidation can drain the reads and the writes in flight.
    drain_read: bool = false,
    drain_write: bool = false,

    pub fn of(cap: u64) Cap {
        const nd: u6 = @intCast(cap & 7);
        return .{
            .domains = @as(u32, 1) << @intCast(4 + 2 * @as(u32, nd)),
            .sagaw = @truncate(cap >> 8),
            .fault_offset = @intCast(((cap >> 24) & 0x3FF) * 16),
            .fault_count = @intCast(((cap >> 40) & 0xFF) + 1),
            .caching_mode = cap & (1 << 7) != 0,
            .psi = cap & (1 << 39) != 0,
            .max_mask = @truncate(cap >> 48),
            .large_2m = cap & (1 << 34) != 0,
            .drain_read = cap & (1 << 55) != 0,
            .drain_write = cap & (1 << 54) != 0,
        };
    }

    /// The drain bits of an IOTLB invalidation descriptor (bits 7:6) for
    /// what the unit can drain.
    pub fn drain(c: Cap) u64 {
        return (if (c.drain_read) @as(u64, 1 << 7) else 0) | (if (c.drain_write) @as(u64, 1 << 6) else 0);
    }
};

/// What the extended capability register says.
pub const Ecap = struct {
    /// It walks page tables coherently with the CPU's caches; else each
    /// entry written is flushed from them.
    coherent: bool,
    /// It can pass a device's requests through untranslated.
    pass_through: bool,
    /// It can remap interrupts.
    interrupt_remapping: bool,
    /// Where the IOTLB registers are (bytes from the base).
    iotlb_offset: usize,
    /// Invalidation through a queue in memory (queued invalidation).
    queued: bool = false,

    pub fn of(ecap: u64) Ecap {
        return .{
            .queued = ecap & (1 << 1) != 0,
            .coherent = ecap & 1 != 0,
            .pass_through = ecap & (1 << 6) != 0,
            .interrupt_remapping = ecap & (1 << 3) != 0,
            .iotlb_offset = @intCast(((ecap >> 8) & 0x3FF) * 16),
        };
    }
};

/// The page-table depth to use of those `sagaw` offers: four levels
/// (48-bit bus addresses) if it has them, else three; null if neither.
pub fn levelsFor(sagaw: u5) ?u3 {
    if (sagaw & (1 << 2) != 0) return 4;
    if (sagaw & (1 << 1) != 0) return 3;
    return null;
}

/// The context entry's address-width field for a table of `levels`.
pub fn addressWidth(levels: u3) u64 {
    return levels - 2; // 3 levels: 1 (39 bits), 4: 2 (48 bits)
}

/// A root entry: present, pointing to the context table at `ctx`.
pub fn rootEntry(ctx: u64) [2]u64 {
    return .{ (ctx & ~(PAGE - 1)) | 1, 0 };
}

/// A context entry translating a device's requests through the page
/// table at `table` of `levels`, in domain `did`.
pub fn contextTranslated(table: u64, levels: u3, did: u16) [2]u64 {
    return .{ (table & ~(PAGE - 1)) | 1, addressWidth(levels) | (@as(u64, did) << 8) };
}

/// A context entry passing a device's requests through untranslated, in
/// domain `did`; `levels` is the widest the unit has, which the
/// specification wants in the address-width field even so.
pub fn contextPassThrough(levels: u3, did: u16) [2]u64 {
    return .{ (2 << 2) | 1, addressWidth(levels) | (@as(u64, did) << 8) };
}

/// A context table's slot for device `dev`, function `func`.
pub fn devfn(dev: u8, func: u8) u8 {
    return (dev << 3) | (func & 7);
}

/// A device's source id, as faults name it: bus, device, function.
pub fn sourceId(bus: u8, dev: u8, func: u8) u16 {
    return (@as(u16, bus) << 8) | devfn(dev, func);
}

/// Second-level page-table entries: read and write allowed (a table
/// entry has both, its leaves say what is allowed).
pub const SL_READ: u64 = 1 << 0;
pub const SL_WRITE: u64 = 1 << 1;
pub const SL_ADDR: u64 = 0x000F_FFFF_FFFF_F000;

/// The entry for the next table, at `phys`.
pub fn slTable(phys: u64) u64 {
    return (phys & SL_ADDR) | SL_READ | SL_WRITE;
}

/// The entry for the 4 KiB page at `phys`, readable by the device, and
/// writable if `write`.
pub fn slPage(phys: u64, write: bool) u64 {
    return (phys & SL_ADDR) | SL_READ | (if (write) SL_WRITE else 0);
}

/// A leaf above the table of pages (a 2 MiB page): page size.
pub const SL_PS: u64 = 1 << 7;

/// The second-level format, for `iommu_table.zig`. An entry is present
/// when it allows reading or writing; one made not present keeps its
/// address and its page-size bit.
pub const SlFormat = struct {
    pub const flush_entries = true;

    pub fn present(e: u64) bool {
        return e & (SL_READ | SL_WRITE) != 0;
    }

    pub fn leaf(e: u64, level: u3) bool {
        return level == 0 or e & SL_PS != 0;
    }

    pub fn addr(e: u64) u64 {
        return e & SL_ADDR;
    }

    pub fn table(phys: u64, level: u3) u64 {
        _ = level;
        return slTable(phys);
    }

    pub fn page(phys: u64, write: bool, level: u3) u64 {
        return slPage(phys, write) | (if (level > 0) SL_PS else 0);
    }

    pub fn hidden(e: u64) u64 {
        return e & ~(SL_READ | SL_WRITE);
    }
};

/// The index at `level` (0 the table of pages) of bus address `iova`.
pub fn slIndex(iova: u64, level: u3) usize {
    return @intCast((iova >> @intCast(12 + 9 * @as(u32, level))) & 511);
}

/// The highest bus address plus one a table of `levels` translates.
pub fn slLimit(levels: u3) u64 {
    return @as(u64, 1) << @intCast(12 + 9 * @as(u32, levels));
}

/// A fault the unit recorded: which device, at which bus address, why,
/// and whether it was a write.
pub const Fault = struct {
    source: u16,
    address: u64,
    reason: u8,
    write: bool,
};

/// The fault in a fault recording register (its low and high word), or
/// null if it holds none (its F bit clear).
pub fn faultOf(lo: u64, hi: u64) ?Fault {
    if (hi & (1 << 63) == 0) return null;
    return .{
        .source = @truncate(hi),
        .address = lo & ~(PAGE - 1),
        .reason = @truncate(hi >> 32),
        // T: 0 a write, 1 a read (a page request beside).
        .write = hi & (1 << 62) == 0,
    };
}

// The DMAR table.

/// A device a unit's scope names: an endpoint (or the bridge of a
/// hierarchy) by its first bus, device and function. Paths through
/// bridges are named by their first hop only.
pub const Scope = struct {
    /// 1 an endpoint, 2 a bridge and what is below it, 3 an I/O APIC, 4
    /// an HPET, 5 an ACPI namespace device.
    kind: u8,
    bus: u8,
    dev: u8,
    func: u8,
};

pub const MAX_SCOPES = 8;

/// A remapping unit (DRHD): its registers, its PCI segment, whether it
/// covers every device of the segment no other unit names, and the
/// devices it names.
pub const Unit = struct {
    base: u64,
    segment: u16,
    include_all: bool,
    scopes: [MAX_SCOPES]Scope = undefined,
    n_scopes: usize = 0,

    /// Whether it names `bus:dev.func` (an endpoint, or a bridge whose
    /// first hop it is; what is below a bridge is not followed).
    pub fn names(u: *const Unit, bus: u8, dev: u8, func: u8) bool {
        for (u.scopes[0..u.n_scopes]) |s| {
            if ((s.kind == 1 or s.kind == 2) and s.bus == bus and s.dev == dev and s.func == func) return true;
        }
        return false;
    }
};

/// The table's header and the fields after it: 36 bytes of the ACPI
/// header, the host address width, the flags, 10 reserved.
const DMAR_HEADER = 48;

/// What the DMAR table says: the host's address width (bits) and the
/// units, as many as `out` holds; its flags (bit 0: interrupt remapping
/// is to be used).
pub const Dmar = struct {
    width: u8,
    flags: u8,
    count: usize,
};

/// Read the DMAR table `table` (the whole table, its header first) into
/// `out`. Null if it is not one (too short, or its length past what was
/// given).
pub fn parseDmar(table: []const u8, out: []Unit) ?Dmar {
    if (table.len < DMAR_HEADER or !std.mem.eql(u8, table[0..4], "DMAR")) return null;
    const length = std.mem.readInt(u32, table[4..8], .little);
    if (length < DMAR_HEADER or length > table.len) return null;
    var result: Dmar = .{ .width = table[36] +% 1, .flags = table[37], .count = 0 };
    var at: usize = DMAR_HEADER;
    while (at + 4 <= length) {
        const kind = std.mem.readInt(u16, table[at..][0..2], .little);
        const len = std.mem.readInt(u16, table[at + 2 ..][0..2], .little);
        if (len < 4 or at + len > length) break;
        if (kind == 0 and len >= 16 and result.count < out.len) {
            var u: Unit = .{
                .base = std.mem.readInt(u64, table[at + 8 ..][0..8], .little),
                .segment = std.mem.readInt(u16, table[at + 6 ..][0..2], .little),
                .include_all = table[at + 4] & 1 != 0,
            };
            var s = at + 16;
            while (s + 6 <= at + len) {
                const slen = table[s + 1];
                if (slen < 6 or s + slen > at + len) break;
                // Its path: pairs of device and function from the start
                // bus; the first hop is kept.
                if (slen >= 8 and u.n_scopes < MAX_SCOPES) {
                    u.scopes[u.n_scopes] = .{ .kind = table[s], .bus = table[s + 5], .dev = table[s + 6], .func = table[s + 7] };
                    u.n_scopes += 1;
                }
                s += slen;
            }
            out[result.count] = u;
            result.count += 1;
        }
        at += len;
    }
    return result;
}

/// The unit that covers `bus:dev.func` of segment 0: one that names it,
/// else the one that covers all the rest. Null if none does.
pub fn unitFor(units: []const Unit, bus: u8, dev: u8, func: u8) ?usize {
    for (units, 0..) |*u, i| {
        if (u.segment == 0 and u.names(bus, dev, func)) return i;
    }
    for (units, 0..) |*u, i| {
        if (u.segment == 0 and u.include_all) return i;
    }
    return null;
}
