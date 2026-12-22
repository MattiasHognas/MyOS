//! The GPU's page tables in the format Hopper and Blackwell's MMU reads
//! (version 3), and an address space built from them: GPU virtual
//! addresses mapped to VRAM or to system memory in pages of 4 KiB,
//! 64 KiB, 2 MiB or 512 MiB, and unmapped again, the tables made as they
//! are needed and freed once empty. Written from the format in NVIDIA's
//! `hopper/gh100/dev_mmu.h` (570.144) and from how nouveau's
//! `vmmgh100.c` and nova-core's `mm/pagetable/ver3.rs` fill it.
//!
//! The tree: a root of two entries (bit 56), three directories of 512
//! (bits 55:47, 46:38, 37:29), then a directory of 256 dual entries of 16
//! bytes (bits 28:21), each naming a table of 512 small pages' entries
//! (bits 20:12) in its high half and a table of 32 big pages' (bits
//! 20:16) in its low half. A 2 MiB page's entry is a dual entry's low
//! half, a 512 MiB page's an entry of the directory above (bit 0 set:
//! "this is a page"). Where both tables of a dual entry are there, a big
//! page's entry that is not valid says whether the MMU looks at the small
//! table (0) or not (`LPTE_NO_VALID_4K`), as nouveau keeps it.
//!
//! The address space knows nothing of where its tables live: `Space` runs
//! over a `Mem` that reads and writes 64-bit entries at VRAM addresses,
//! gives and takes back zeroed table pages, keeps each of its tables'
//! count of entries in use, makes a table it did not make reachable
//! (`foreign`: BAR 1's directories are GSP-RM's) and invalidates the
//! TLB. `nvidia_mem.zig` gives it one over BAR 0's window.

const std = @import("std");

// The format.

pub const Level = struct { shift: u6, bits: u6, size: u8 };

/// The levels, root first; the last is the small pages' table.
pub const LEVELS = [_]Level{
    .{ .shift = 56, .bits = 1, .size = 8 },
    .{ .shift = 47, .bits = 9, .size = 8 },
    .{ .shift = 38, .bits = 9, .size = 8 },
    .{ .shift = 29, .bits = 9, .size = 8 },
    .{ .shift = 21, .bits = 8, .size = 16 },
    .{ .shift = 12, .bits = 9, .size = 8 },
};
/// The big pages' table, beside the small one under a dual entry.
pub const LPT: Level = .{ .shift = 16, .bits = 5, .size = 8 };
/// The level of dual entries.
pub const PD0 = 4;
/// The root's entries, as `NV0080_CTRL_CMD_DMA_SET_PAGE_DIRECTORY` is told.
pub const ROOT_ENTRIES: u32 = 1 << LEVELS[0].bits;
pub const TABLE_SIZE: u64 = 4096;

pub const Page = enum(u6) {
    k4 = 12,
    k64 = 16,
    m2 = 21,
    m512 = 29,

    pub fn bytes(p: Page) u64 {
        return @as(u64, 1) << @backingInt(p);
    }

    /// The level whose entries are this page's.
    pub fn level(p: Page) usize {
        return switch (p) {
            .k4, .k64 => 5,
            .m2 => 4,
            .m512 => 3,
        };
    }
};

pub const Aperture = enum(u2) { vram = 0, peer = 1, sys_coherent = 2, sys_noncoherent = 3 };

/// What a page maps: VRAM at an address, or system memory at a bus
/// address (DMA memory the IOMMU lets the card reach).
pub const Target = union(enum) {
    vram: u64,
    sysmem: u64,

    pub fn addr(t: Target) u64 {
        return switch (t) {
            inline else => |a| a,
        };
    }

    pub fn plus(t: Target, off: u64) Target {
        return switch (t) {
            .vram => |a| .{ .vram = a + off },
            .sysmem => |a| .{ .sysmem = a + off },
        };
    }
};

pub const Access = struct {
    writable: bool = true,
    /// Reached only by the card's privileged accesses (a context
    /// buffer's, which a program's own work cannot touch).
    priv: bool = false,
    /// The surface's kind (0: pitch; block-linear and compressed kinds
    /// are the caller's to name).
    kind: u4 = 0,
};

pub const ADDR_MASK: u64 = 0x000f_ffff_ffff_f000;
pub const BIG_ADDR_MASK: u64 = 0x000f_ffff_ffff_ff00;
/// VRAM addresses a page entry holds: bits 39:12.
pub const VRAM_LIMIT: u64 = 1 << 40;

// Page classification fields (`NV_MMU_VER3_PTE_PCF_*`), as nouveau's
// `gh100_vmm_valid` picks them: atomics allowed, access counting off,
// VRAM cached, system memory not.
pub const PCF_RW_CACHED: u64 = 0x10;
pub const PCF_RW_UNCACHED: u64 = 0x11;
pub const PCF_RO_CACHED: u64 = 0x14;
pub const PCF_RO_UNCACHED: u64 = 0x15;
/// The field's read-only bit, and its privileged-only bit.
pub const PCF_RO: u64 = 0x04;
pub const PCF_PRIV: u64 = 0x02;
/// A directory entry's field for a table in VRAM: cached, no ATS
/// (`VALID_CACHED_ATS_NOT_ALLOWED`).
pub const PDE_PCF_VRAM: u64 = 2;
/// A big page's entry, not valid, telling the MMU not to look at the
/// small pages' table (`NV_MMU_VER3_PTE_PCF_NO_VALID_4KB_PAGE`).
pub const LPTE_NO_VALID_4K: u64 = 3 << 3;

/// A page's entry (and a 2 MiB or 512 MiB page's, whose "valid" bit is
/// the directory entry's "this is a page").
pub fn pte(target: Target, access: Access) u64 {
    const aper: Aperture, const pcf: u64 = switch (target) {
        .vram => .{ .vram, if (access.writable) PCF_RW_CACHED else PCF_RO_CACHED },
        .sysmem => .{ .sys_coherent, if (access.writable) PCF_RW_UNCACHED else PCF_RO_UNCACHED },
    };
    const priv: u64 = if (access.priv) PCF_PRIV else 0;
    return 1 | (@as(u64, @backingInt(aper)) << 1) | ((pcf | priv) << 3) | (@as(u64, access.kind) << 8) | (target.addr() & ADDR_MASK);
}

/// A directory entry naming a table in VRAM.
pub fn pde(table: u64) u64 {
    return (table & ADDR_MASK) | (1 << 1) | (PDE_PCF_VRAM << 3);
}

/// A dual entry's low half naming a big pages' table in VRAM (256-byte
/// aligned).
pub fn bigPde(table: u64) u64 {
    return (table & BIG_ADDR_MASK) | (1 << 1) | (PDE_PCF_VRAM << 3);
}

pub fn isPage(e: u64) bool {
    return e & 1 != 0;
}

/// A directory entry that names a table (its aperture set, not a page).
pub fn isTable(e: u64) bool {
    return e & 1 == 0 and (e >> 1) & 3 != 0;
}

pub fn tableOf(e: u64) u64 {
    return e & ADDR_MASK;
}

pub fn bigTableOf(e: u64) u64 {
    return e & BIG_ADDR_MASK;
}

pub fn apertureOf(e: u64) Aperture {
    return @fromBackingInt(@intCast((e >> 1) & 3));
}

pub fn index(va: u64, l: Level) u64 {
    return (va >> l.shift) & ((@as(u64, 1) << l.bits) - 1);
}

// The address space.

pub const SpaceError = error{
    /// Something is mapped there already (or a table not the driver's is
    /// in the way).
    Busy,
    /// Nothing is mapped there in that page size.
    NotMapped,
    /// An address, size or target not aligned to the page, or zero pages.
    BadArgument,
    /// Past the address space's end, or VRAM past what an entry holds.
    OutOfRange,
};

/// What a walk found at an address.
pub const Found = struct { target: Target, page: Page, writable: bool, priv: bool = false, kind: u4 };

pub fn Space(comptime Mem: type) type {
    return struct {
        const Self = @This();
        pub const Error = Mem.Error || SpaceError;

        mem: *Mem,
        /// The root directory's VRAM address.
        root: u64,
        /// Addresses below this may be mapped.
        limit: u64,
        /// For the TLB invalidation: an address space only the hub reads
        /// (BAR 1).
        hub: bool = false,
        /// Tables GSP-RM made may be found under the root (BAR 1's);
        /// elsewhere a table not the driver's is refused.
        foreign_ok: bool = false,
        /// Bytes mapped.
        mapped: u64 = 0,

        /// `size` bytes at `va` mapped to `target` in pages of `page`: all
        /// of it, or (on a failure) none of it.
        pub fn map(s: *Self, va: u64, size: u64, page: Page, target: Target, access: Access) Error!void {
            try s.mapQuiet(va, size, page, target, access);
            s.mem.flush(s.root, s.hub) catch |e| return s.undo(va, size, page, e);
        }

        /// `map` without the TLB's invalidation after it, for a caller
        /// that changes more and invalidates once (`sync`).
        pub fn mapQuiet(s: *Self, va: u64, size: u64, page: Page, target: Target, access: Access) Error!void {
            try s.check(va, size, page);
            const pb = page.bytes();
            if (target.addr() % pb != 0) return error.BadArgument;
            if (target == .vram and (target.addr() >= VRAM_LIMIT or size > VRAM_LIMIT - target.addr())) return error.OutOfRange;
            var off: u64 = 0;
            while (off < size) : (off += pb) {
                s.mapOne(va + off, page, pte(target.plus(off), access)) catch |e| {
                    s.prune(va + off);
                    return s.undo(va, off, page, e);
                };
                s.mapped += pb;
            }
        }

        /// The first `done` bytes of a map that failed with `e` unmapped
        /// again. The TLB is invalidated after, unless that was what
        /// failed: a card whose invalidation does not end is not asked
        /// again.
        fn undo(s: *Self, va: u64, done: u64, page: Page, e: Error) Error {
            var back: u64 = 0;
            while (back < done) : (back += page.bytes()) s.unmapOne(va + back, page) catch {};
            s.mapped -= done;
            if (e != error.Timeout) s.mem.flush(s.root, s.hub) catch {};
            return e;
        }

        /// `size` bytes at `va`, mapped in pages of `page`, unmapped; the
        /// TLB invalidated before it returns, so the memory may be reused.
        /// Every page is tried; NotMapped if any was not mapped.
        pub fn unmap(s: *Self, va: u64, size: u64, page: Page) Error!void {
            var first: ?Error = null;
            s.unmapQuiet(va, size, page) catch |e| switch (e) {
                error.BadArgument, error.OutOfRange => return e,
                else => first = e,
            };
            s.mem.flush(s.root, s.hub) catch |e| {
                if (first == null) first = e;
            };
            if (first) |e| return e;
        }

        /// `unmap` without the TLB's invalidation: the memory may be
        /// reused only after a `sync` that succeeded.
        pub fn unmapQuiet(s: *Self, va: u64, size: u64, page: Page) Error!void {
            try s.check(va, size, page);
            var first: ?Error = null;
            var off: u64 = 0;
            while (off < size) : (off += page.bytes()) {
                if (s.unmapOne(va + off, page)) |_| {
                    s.mapped -= page.bytes();
                } else |e| {
                    if (first == null) first = e;
                }
            }
            if (first) |e| return e;
        }

        /// The TLB invalidated for this address space, after `mapQuiet`
        /// and `unmapQuiet`.
        pub fn sync(s: *Self) Error!void {
            return s.mem.flush(s.root, s.hub);
        }

        /// What `va` maps to, if anything.
        pub fn lookup(s: *Self, va: u64) Error!?Found {
            return (try s.probe(va)).found;
        }

        /// What a walk to `va` ends at: the page found, or nothing, and
        /// how many bytes around `va` (aligned to that many) the answer
        /// holds for: the page's size, or what the entry the walk ended
        /// at spans, so that a caller steps over a hole at once.
        pub const Probe = struct { found: ?Found, span: u64 };

        pub fn probe(s: *Self, va: u64) Error!Probe {
            var table = s.root;
            for (LEVELS[0..PD0], 0..) |l, lvl| {
                const e = try s.mem.read64(table + index(va, l) * l.size);
                const span = @as(u64, 1) << l.shift;
                if (e == 0) return .{ .found = null, .span = span };
                if (isPage(e)) return if (lvl == 3) .{ .found = found(e, .m512), .span = span } else error.Busy;
                if (!isTable(e)) return .{ .found = null, .span = span };
                table = tableOf(e);
                try s.reach(table);
            }
            const at = table + index(va, LEVELS[PD0]) * 16;
            const lo = try s.mem.read64(at);
            const hi = try s.mem.read64(at + 8);
            if (isPage(lo)) return .{ .found = found(lo, .m2), .span = Page.m2.bytes() };
            var span = Page.m2.bytes();
            if (isTable(lo)) {
                const big = bigTableOf(lo);
                try s.reach(big);
                const e = try s.mem.read64(big + index(va, LPT) * 8);
                if (isPage(e)) return .{ .found = found(e, .k64), .span = Page.k64.bytes() };
                span = Page.k64.bytes();
            }
            if (isTable(hi)) {
                const small = tableOf(hi);
                try s.reach(small);
                const e = try s.mem.read64(small + index(va, LEVELS[5]) * 8);
                if (isPage(e)) return .{ .found = found(e, .k4), .span = Page.k4.bytes() };
                span = Page.k4.bytes();
            }
            return .{ .found = null, .span = span };
        }

        /// Every table of ours under the root freed (and the entries that
        /// named them in tables not ours cleared): what an address space
        /// leaves when it goes. The root itself is the caller's.
        pub fn teardown(s: *Self) Error!void {
            try s.freeTree(s.root, 0);
            s.mapped = 0;
            try s.mem.flush(s.root, s.hub);
        }

        // Inside.

        fn found(e: u64, page: Page) Found {
            const a = tableOf(e);
            return .{
                .target = if (apertureOf(e) == .vram) .{ .vram = a } else .{ .sysmem = a },
                .page = page,
                .writable = (e >> 3) & PCF_RO == 0,
                .priv = (e >> 3) & PCF_PRIV != 0,
                .kind = @truncate(e >> 8),
            };
        }

        fn check(s: *const Self, va: u64, size: u64, page: Page) Error!void {
            const pb = page.bytes();
            if (size == 0 or va % pb != 0 or size % pb != 0) return error.BadArgument;
            if (va >= s.limit or size > s.limit - va) return error.OutOfRange;
        }

        fn used(s: *Self, table: u64) ?*u16 {
            return s.mem.usedOf(table);
        }

        fn bump(s: *Self, table: u64) void {
            if (s.used(table)) |u| u.* += 1;
        }

        /// A table found under the root made reachable: GSP-RM's where that
        /// may be, else only the driver's own.
        fn reach(s: *Self, table: u64) Error!void {
            if (s.foreign_ok) return s.mem.foreign(table);
            if (s.used(table) == null) return error.Busy;
        }

        /// The child table an entry at `at` (of a directory above the
        /// dual level) names, made when there is none.
        fn child(s: *Self, table: u64, at: u64) Error!u64 {
            const e = try s.mem.read64(at);
            if (e == 0) {
                const t = try s.mem.newTable();
                try s.mem.write64(at, pde(t), true);
                s.bump(table);
                return t;
            }
            if (!isTable(e)) return error.Busy;
            const t = tableOf(e);
            try s.reach(t);
            return t;
        }

        /// The value a big page's entry not valid takes in slot `slot`:
        /// 0 where the small table maps something of it, else "no small
        /// page here".
        fn lpteInvalid(s: *Self, small: ?u64, slot: u64) Error!u64 {
            const t = small orelse return LPTE_NO_VALID_4K;
            var i: u64 = 0;
            while (i < 16) : (i += 1) {
                if (isPage(try s.mem.read64(t + (slot * 16 + i) * 8))) return 0;
            }
            return LPTE_NO_VALID_4K;
        }

        fn mapOne(s: *Self, va: u64, page: Page, value: u64) Error!void {
            var table = s.root;
            const target = page.level();
            var lvl: usize = 0;
            while (lvl < @min(target, PD0)) : (lvl += 1) {
                const l = LEVELS[lvl];
                table = try s.child(table, table + index(va, l) * l.size);
            }
            if (page == .m512) {
                const at = table + index(va, LEVELS[3]) * 8;
                if (try s.mem.read64(at) != 0) return error.Busy;
                try s.mem.write64(at, value, true);
                s.bump(table);
                return;
            }
            // The dual entry.
            const at = table + index(va, LEVELS[PD0]) * 16;
            const lo = try s.mem.read64(at);
            const hi = try s.mem.read64(at + 8);
            if (isPage(lo)) return error.Busy;
            if (page == .m2) {
                if (lo != 0 or hi != 0) return error.Busy;
                try s.mem.write64(at, value, true);
                s.bump(table);
                return;
            }
            const small: ?u64 = if (isTable(hi)) tableOf(hi) else if (hi == 0) null else return error.Busy;
            const big: ?u64 = if (isTable(lo)) bigTableOf(lo) else if (lo == 0) null else return error.Busy;
            if (small) |t| try s.reach(t);
            if (big) |t| try s.reach(t);
            const slot = index(va, LPT);
            if (page == .k4) {
                if (big) |b| {
                    if (isPage(try s.mem.read64(b + slot * 8))) return error.Busy;
                }
                if (small) |t| {
                    if (isPage(try s.mem.read64(t + index(va, LEVELS[5]) * 8))) return error.Busy;
                }
                const spt = small orelse blk: {
                    const t = try s.mem.newTable();
                    try s.mem.write64(at + 8, pde(t), true);
                    if (lo == 0) s.bump(table);
                    break :blk t;
                };
                try s.mem.write64(spt + index(va, LEVELS[5]) * 8, value, true);
                s.bump(spt);
                // The big table now sends the MMU to the small one here.
                if (big) |b| try s.mem.write64(b + slot * 8, 0, false);
                return;
            }
            // A 64 KiB page.
            if (small) |t| {
                if (try s.lpteInvalid(t, slot) == 0) return error.Busy;
            }
            const lpt = big orelse blk: {
                const t = try s.mem.newTable();
                var i: u64 = 0;
                while (i < @as(u64, 1) << LPT.bits) : (i += 1) try s.mem.write64(t + i * 8, try s.lpteInvalid(small, i), false);
                try s.mem.write64(at, bigPde(t), true);
                if (hi == 0) s.bump(table);
                break :blk t;
            };
            const pat = lpt + slot * 8;
            if (isPage(try s.mem.read64(pat))) return error.Busy;
            try s.mem.write64(pat, value, true);
            s.bump(lpt);
        }

        const Step = struct { table: u64, at: u64 };

        fn unmapOne(s: *Self, va: u64, page: Page) Error!void {
            var path: [PD0]Step = undefined;
            var table = s.root;
            const target = page.level();
            var lvl: usize = 0;
            while (lvl < @min(target, PD0)) : (lvl += 1) {
                const l = LEVELS[lvl];
                const at = table + index(va, l) * l.size;
                const e = try s.mem.read64(at);
                if (!isTable(e)) return error.NotMapped;
                path[lvl] = .{ .table = table, .at = at };
                table = tableOf(e);
                try s.reach(table);
            }
            if (page == .m512) {
                const at = table + index(va, LEVELS[3]) * 8;
                if (!isPage(try s.mem.read64(at))) return error.NotMapped;
                try s.mem.write64(at, 0, false);
                return s.release(&path, 3, table);
            }
            const at = table + index(va, LEVELS[PD0]) * 16;
            const lo = try s.mem.read64(at);
            const hi = try s.mem.read64(at + 8);
            if (page == .m2) {
                if (!isPage(lo)) return error.NotMapped;
                try s.mem.write64(at, 0, false);
                return s.release(&path, PD0, table);
            }
            const small: ?u64 = if (isTable(hi)) tableOf(hi) else null;
            const big: ?u64 = if (isTable(lo)) bigTableOf(lo) else null;
            const slot = index(va, LPT);
            if (page == .k4) {
                const spt = small orelse return error.NotMapped;
                try s.reach(spt);
                const pat = spt + index(va, LEVELS[5]) * 8;
                if (!isPage(try s.mem.read64(pat))) return error.NotMapped;
                try s.mem.write64(pat, 0, false);
                if (big) |b| try s.mem.write64(b + slot * 8, try s.lpteInvalid(spt, slot), false);
                if (s.dec(spt)) {
                    // The small table empty: gone, and the big one (if
                    // any) no longer sends the MMU to it.
                    try s.mem.write64(at + 8, 0, false);
                    s.mem.freeTable(spt);
                    if (big) |b| {
                        var i: u64 = 0;
                        while (i < @as(u64, 1) << LPT.bits) : (i += 1) {
                            if (!isPage(try s.mem.read64(b + i * 8))) try s.mem.write64(b + i * 8, LPTE_NO_VALID_4K, false);
                        }
                    } else return s.release(&path, PD0, table);
                }
                return;
            }
            const lpt = big orelse return error.NotMapped;
            try s.reach(lpt);
            const pat = lpt + slot * 8;
            if (!isPage(try s.mem.read64(pat))) return error.NotMapped;
            try s.mem.write64(pat, try s.lpteInvalid(small, slot), false);
            if (s.dec(lpt)) {
                try s.mem.write64(at, 0, false);
                s.mem.freeTable(lpt);
                if (small == null) return s.release(&path, PD0, table);
            }
        }

        /// One entry fewer in `table` (of ours): true when it is empty
        /// and may go.
        fn dec(s: *Self, table: u64) bool {
            const u = s.used(table) orelse return false;
            u.* -= 1;
            return u.* == 0 and table != s.root;
        }

        /// An entry of `table` (at level `lvl`) cleared: the table, and
        /// the directories above it, freed while they are empty.
        fn release(s: *Self, path: *const [PD0]Step, lvl: usize, table: u64) Error!void {
            var t = table;
            var l = lvl;
            while (l > 0 and s.dec(t)) {
                l -= 1;
                try s.mem.write64(path[l].at, 0, false);
                s.mem.freeTable(t);
                t = path[l].table;
            }
        }

        /// Tables of ours left empty on the way to `va` (by a map that
        /// failed after making them) freed again.
        fn prune(s: *Self, va: u64) void {
            var path: [PD0]Step = undefined;
            var table = s.root;
            var depth: usize = 0;
            while (depth < PD0) : (depth += 1) {
                const l = LEVELS[depth];
                const at = table + index(va, l) * l.size;
                const e = s.mem.read64(at) catch return;
                if (!isTable(e)) break;
                path[depth] = .{ .table = table, .at = at };
                table = tableOf(e);
            }
            if (depth == PD0) {
                const at = table + index(va, LEVELS[PD0]) * 16;
                const lo = s.mem.read64(at) catch return;
                const hi = s.mem.read64(at + 8) catch return;
                var left = lo != 0 or hi != 0;
                var cleared = false;
                if (isTable(hi)) if (s.used(tableOf(hi))) |u| if (u.* == 0) {
                    s.mem.write64(at + 8, 0, false) catch return;
                    s.mem.freeTable(tableOf(hi));
                    cleared = true;
                };
                if (isTable(lo)) if (s.used(bigTableOf(lo))) |u| if (u.* == 0) {
                    s.mem.write64(at, 0, false) catch return;
                    s.mem.freeTable(bigTableOf(lo));
                    cleared = true;
                };
                const lo2 = s.mem.read64(at) catch return;
                const hi2 = s.mem.read64(at + 8) catch return;
                left = lo2 != 0 or hi2 != 0;
                if (cleared and !left) {
                    // The dual entry was counted once in its directory.
                    s.release(&path, PD0, table) catch {};
                    return;
                }
            }
            const u = s.used(table) orelse return;
            if (u.* != 0 or table == s.root or depth == 0) return;
            s.mem.write64(path[depth - 1].at, 0, false) catch return;
            s.mem.freeTable(table);
            s.release(&path, depth - 1, path[depth - 1].table) catch {};
        }

        fn freeTree(s: *Self, table: u64, lvl: usize) Error!void {
            const l = LEVELS[lvl];
            const ours = s.used(table) != null;
            var i: u64 = 0;
            while (i < @as(u64, 1) << l.bits) : (i += 1) {
                const at = table + i * l.size;
                if (lvl == PD0) {
                    const lo = try s.mem.read64(at);
                    const hi = try s.mem.read64(at + 8);
                    if (isTable(lo) and s.used(bigTableOf(lo)) != null) {
                        s.mem.freeTable(bigTableOf(lo));
                        if (!ours) try s.mem.write64(at, 0, false);
                    }
                    if (isTable(hi) and s.used(tableOf(hi)) != null) {
                        s.mem.freeTable(tableOf(hi));
                        if (!ours) try s.mem.write64(at + 8, 0, false);
                    }
                    continue;
                }
                const e = try s.mem.read64(at);
                if (!isTable(e)) continue;
                const c = tableOf(e);
                if (s.used(c) != null) {
                    try s.freeTree(c, lvl + 1);
                    s.mem.freeTable(c);
                    if (!ours) try s.mem.write64(at, 0, false);
                } else if (s.foreign_ok) {
                    // A table not ours may hold entries naming ours.
                    try s.reach(c);
                    try s.freeTree(c, lvl + 1);
                }
            }
        }
    };
}
