//! The card's memory as the driver manages it once GSP-RM runs, as
//! nouveau (`rm/r535/vmm.c`, `bar.c`, `fb/r535.c`) and nova-core (`mm/`)
//! manage it over GSP-RM:
//!
//! - **VRAM**: the heap is what GSP-RM's static information calls usable
//!   (not reserved, not protected, compressible and isochronous, as both
//!   filter its regions), cut below the floor of what the boot reserved
//!   (`nvidia_gsp.wprFloor`). The driver hands it out (`allocVram`) in
//!   pages, first fit, aligned as asked; GSP-RM's own memory is never in it.
//! - **Page tables**, the host's to keep: they live in VRAM, in chunks of
//!   2 MiB taken from the heap as they are needed, and are written
//!   through BAR 0's window (`PRAMIN`), whose writes the I/O layer lets
//!   through only inside the heap and the BAR 1 tables GSP-RM made.
//! - **BAR 1**, how the CPU and programs reach VRAM: its address space's
//!   root is GSP-RM's (the static information's `bar1PdeBase`); the
//!   driver adds its own tables under it and maps VRAM at offsets of the
//!   BAR (`mapBar1`), which the kernel hands to programs as buffers of the
//!   BAR (`DRM_BUFFER_BAR`, `barBuffer`).
//! - **GPU address spaces** (`FERMI_VASPACE_A`), one per program's
//!   context: each under a client and device of its own, as nouveau makes
//!   them, allocated "externally owned" and given its root with
//!   `NV0080_CTRL_CMD_DMA_SET_PAGE_DIRECTORY`, so the page tables are the
//!   driver's own, as nouveau's r535 and later (`r535_mmu_promote_vmm`)
//!   and nova-core keep them. That is what lets the driver bind a
//!   program's buffers (`VM_BIND`) without a call to GSP-RM per mapping,
//!   and what NVK's interface needs. GSP-RM keeps the address spaces
//!   whose tables are its own (BAR 2, its internal ones).
//! - **The end**: `deinit` unmaps every BAR 1 window, frees every address
//!   space (its page directory unset, its objects freed, its tables
//!   freed), clears what the driver added under GSP-RM's BAR 1 root, and
//!   forgets the heap and the window's ranges.
//! - **What the card may still reach is never handed out again**: when a
//!   TLB invalidation does not end, or GSP-RM does not take an unmap or
//!   a free, the card may still hold a translation to memory the driver
//!   would otherwise reuse. From then on (`lost`, `quarantine`) VRAM,
//!   DMA memory, BAR 1 offsets and page tables given back are kept out
//!   of use until the driver process ends; a card whose invalidations
//!   do not end takes no new mapping either.
//!   A page table an unmap emptied is not reused before the next
//!   invalidation that succeeded.
//!
//! Storage is fixed, sized here: no allocator in the driver process.

const std = @import("std");
const io = @import("nvidia_io.zig");
const gsp = @import("nvidia_gsp.zig");
const regs = @import("nvidia_regs.zig");
const rm = @import("nvidia_rm.zig");
const mmu = @import("nvidia_mmu.zig");
const mif = @import("nvidia_memif.zig");

pub const KiB: u64 = 1 << 10;
pub const MiB: u64 = 1 << 20;

/// Where the driver's VRAM may lie, and BAR 1's size.
pub const Layout = struct {
    fb_size: u64,
    /// Nothing at or above this is handed out (`nvidia_gsp.wprFloor`).
    floor: u64,
    bar1_size: u64,
};

pub const Range = struct { lo: u64, hi: u64 };

/// Free ranges of an address space, first fit: VRAM and BAR 1's offsets.
pub fn Extents(comptime N: usize) type {
    return struct {
        const Self = @This();

        free: [N]Range = undefined,
        n: usize = 0,
        /// Bytes added, and handed out.
        total: u64 = 0,
        taken: u64 = 0,
        /// Bytes given back that no room was left to keep (never in a
        /// driver whose frees fit the list).
        lost: u64 = 0,

        /// Free space from `lo` to `hi`, at the start.
        pub fn add(e: *Self, lo: u64, hi: u64) bool {
            if (hi <= lo) return true;
            if (!e.insert(lo, hi)) return false;
            e.total += hi - lo;
            return true;
        }

        /// `size` bytes aligned to `alignment` (a power of two), or null.
        pub fn alloc(e: *Self, size: u64, alignment: u64) ?u64 {
            if (size == 0) return null;
            for (e.free[0..e.n], 0..) |r, i| {
                const at = std.mem.alignForward(u64, r.lo, alignment);
                if (at < r.lo or at >= r.hi or r.hi - at < size) continue;
                const before: Range = .{ .lo = r.lo, .hi = at };
                const after: Range = .{ .lo = at + size, .hi = r.hi };
                if (before.hi > before.lo and after.hi > after.lo) {
                    if (e.n == N) continue;
                    std.mem.copyBackwards(Range, e.free[i + 1 .. e.n + 1], e.free[i..e.n]);
                    e.n += 1;
                    e.free[i] = before;
                    e.free[i + 1] = after;
                } else if (before.hi > before.lo) {
                    e.free[i] = before;
                } else if (after.hi > after.lo) {
                    e.free[i] = after;
                } else {
                    std.mem.copyForwards(Range, e.free[i .. e.n - 1], e.free[i + 1 .. e.n]);
                    e.n -= 1;
                }
                e.taken += size;
                return at;
            }
            return null;
        }

        /// `size` bytes at `lo` given back: false for a range that is
        /// partly free already (a double free), which changes nothing.
        pub fn release(e: *Self, lo: u64, size: u64) bool {
            const hi = lo + size;
            for (e.free[0..e.n]) |r| if (lo < r.hi and r.lo < hi) return false;
            e.taken -= size;
            if (!e.insert(lo, hi)) e.lost += size;
            return true;
        }

        fn insert(e: *Self, lo: u64, hi: u64) bool {
            var i: usize = 0;
            while (i < e.n and e.free[i].lo < lo) i += 1;
            const join_prev = i > 0 and e.free[i - 1].hi == lo;
            const join_next = i < e.n and e.free[i].lo == hi;
            if (join_prev and join_next) {
                e.free[i - 1].hi = e.free[i].hi;
                std.mem.copyForwards(Range, e.free[i .. e.n - 1], e.free[i + 1 .. e.n]);
                e.n -= 1;
            } else if (join_prev) {
                e.free[i - 1].hi = hi;
            } else if (join_next) {
                e.free[i].lo = lo;
            } else {
                if (e.n == N) return false;
                std.mem.copyBackwards(Range, e.free[i + 1 .. e.n + 1], e.free[i..e.n]);
                e.free[i] = .{ .lo = lo, .hi = hi };
                e.n += 1;
            }
            return true;
        }
    };
}

/// A block of VRAM handed out.
pub const Block = struct { addr: u64, size: u64 };

/// VRAM mapped at an offset of BAR 1.
pub const Window = struct {
    offset: u64,
    size: u64,
    vram: u64,
    page: mmu.Page,
};

/// A window as the kernel's served node takes it (`DRM_BUFFER_BAR`, its
/// `pcidev_uapi.DrmBarBuffer` given as `T`, which this module does not
/// import): buffer `id` of the driver's, BAR 1 at the window's offset.
pub fn barBuffer(comptime T: type, w: Window, id: u64) T {
    return .{ .id = id, .bar = BAR1, .at = w.offset, .size = w.size };
}

pub const BAR1: u32 = 1;

// The RM side of an address space (from `nvos.h`, `ctrl0080dma.h` at
// 570.144).

/// `NV_VASPACE_ALLOCATION_PARAMETERS`.
pub const VaspaceParams = extern struct {
    index: u32 = VASPACE_INDEX_GPU_NEW,
    flags: u32 = 0,
    va_size: u64 align(8) = 0,
    va_start_internal: u64 = 0,
    va_limit_internal: u64 = 0,
    big_page_size: u32 = 0,
    va_base: u64 align(8) = 0,
};
pub const VASPACE_INDEX_GPU_NEW: u32 = 0;
/// The page tables are the client's (`IS_EXTERNALLY_OWNED`).
pub const VASPACE_FLAGS_IS_EXTERNALLY_OWNED: u32 = 1 << 3;

pub const NV0080_CTRL_CMD_DMA_SET_PAGE_DIRECTORY: u32 = 0x0080_1813;
pub const NV0080_CTRL_CMD_DMA_UNSET_PAGE_DIRECTORY: u32 = 0x0080_1814;

/// `NV0080_CTRL_DMA_SET_PAGE_DIRECTORY_PARAMS`.
pub const SetPageDirectoryParams = extern struct {
    phys_address: u64,
    num_entries: u32,
    /// Aperture in bits 1:0: 0, VRAM.
    flags: u32 = 0,
    h_vaspace: rm.Handle,
    ch_id: u32 = 0,
    sub_device_id: u32 = 0,
    pasid: u32 = 0,
};

/// `NV0080_CTRL_DMA_UNSET_PAGE_DIRECTORY_PARAMS`.
pub const UnsetPageDirectoryParams = extern struct {
    h_vaspace: rm.Handle,
    sub_device_id: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(VaspaceParams) == 48);
    std.debug.assert(@offsetOf(VaspaceParams, "big_page_size") == 32);
    std.debug.assert(@offsetOf(VaspaceParams, "va_base") == 40);
    std.debug.assert(@sizeOf(SetPageDirectoryParams) == 32);
    std.debug.assert(@offsetOf(SetPageDirectoryParams, "h_vaspace") == 16);
    std.debug.assert(@sizeOf(UnsetPageDirectoryParams) == 8);
}

// Limits.

/// The heap's free ranges kept at once.
pub const HEAP_EXTENTS = 1024;
/// Page tables come in chunks of 2 MiB of VRAM, 512 tables each, at most
/// this many chunks (64 MiB of tables: at most 32 GiB of 4 KiB pages
/// mapped in all address spaces together, far more in larger pages).
pub const TABLE_CHUNK: u64 = 2 * MiB;
pub const TABLES_PER_CHUNK = TABLE_CHUNK / mmu.TABLE_SIZE;
pub const MAX_CHUNKS = 32;
pub const MAX_TABLES = MAX_CHUNKS * TABLES_PER_CHUNK;
/// The most tables one GPU address space holds: half of them, so that
/// one program's mappings leave the others some.
pub const MAX_SPACE_TABLES = MAX_TABLES / 2;
/// A table that is no address space's (a root, BAR 1's).
const NO_OWNER: u8 = 0xff;
/// BAR 1 windows at once: as many as the served node's buffers
/// (`pcidev_uapi.DRM_BUFFERS`).
pub const MAX_WINDOWS = 1024;
/// DMA memory given back and kept at once.
pub const MAX_SYS_FREE = 256;
/// GPU address spaces at once.
pub const MAX_VASPACES = 64;
/// The addresses a GPU address space maps: 47 bits, as nouveau gives NVK.
pub const VA_LIMIT: u64 = 1 << 47;
/// The TLB invalidated within this, as nouveau waits.
pub const FLUSH_TIMEOUT_US: u64 = 2_000_000;

pub const MemError = rm.Error || error{
    /// No VRAM left for it (or no usable VRAM at all).
    NoMemory,
    /// A table of the driver's limits full (windows, address spaces,
    /// page-table chunks, the window's ranges).
    NoRoom,
    /// A table GSP-RM named outside the framebuffer.
    BadTable,
} || mmu.SpaceError;

pub fn Memory(comptime Bus: type) type {
    return struct {
        const Self = @This();
        pub const IoT = io.Io(Bus);
        pub const RmT = rm.Rm(Bus);
        pub const SpaceT = mmu.Space(Self);
        pub const Error = MemError;

        pub const Vaspace = struct {
            dev: rm.Device,
            handle: rm.Handle,
            space: SpaceT,
            used: bool = false,
            /// Tables it holds below its root (`MAX_SPACE_TABLES`).
            tables: u32 = 0,
        };

        x: *IoT,
        r: *RmT,
        layout: Layout,
        heap: Extents(HEAP_EXTENTS) = .{},
        /// The heap's ranges as found: VRAM outside them is never mapped.
        usable: [16]Range = undefined,
        n_usable: usize = 0,
        /// VRAM handed out to callers (the tables' chunks not counted).
        vram_taken: u64 = 0,
        chunks: [MAX_CHUNKS]u64 = @splat(0),
        n_chunks: usize = 0,
        table_used: [MAX_TABLES]u16 = @splat(0),
        table_taken: std.StaticBitSet(MAX_TABLES) = .empty,
        tables: u32 = 0,
        bar1: ?SpaceT = null,
        bar1_va: Extents(256) = .{},
        windows: [MAX_WINDOWS]?Window = @splat(null),
        /// An invalidation of the TLB did not end: the card is not asked
        /// again.
        stuck: bool = false,
        /// The card may still reach what is given back from now on: an
        /// invalidation that did not end, an entry that could not be
        /// taken out, an address space or channel GSP-RM did not free
        /// (`quarantine`). VRAM, DMA memory, page tables and BAR 1
        /// offsets given back after it are kept out of use for as long as
        /// the driver runs; what was free before is still handed out.
        lost: bool = false,
        /// What was kept out of use so (tests and the log).
        quarantined_vram: u64 = 0,
        quarantined_sys: u32 = 0,
        quarantined_tables: u32 = 0,
        /// Tables given back since the last invalidation that ended:
        /// free again once the next one ends, never if it does not.
        table_limbo: std.StaticBitSet(MAX_TABLES) = .empty,
        n_limbo: u32 = 0,
        /// Whose each table is (an index of `vaspaces`), and the address
        /// space the tables made now are counted to.
        table_owner: [MAX_TABLES]u8 = @splat(NO_OWNER),
        owner: u8 = NO_OWNER,
        vaspaces: [MAX_VASPACES]Vaspace = undefined,
        /// The CPU's view of BAR 1, which the caller maps after `init`: the
        /// blocks asked for with a CPU view are reached through it.
        bar1_cpu: ?[]u8 = null,
        /// DMA memory given back through `memif`, kept for the next ask.
        sys_free: [MAX_SYS_FREE]?mif.Sys = @splat(null),
        sys_held: u32 = 0,

        /// The heap from GSP-RM's static information, BAR 1 over GSP-RM's
        /// root. In place: the structure is large.
        pub fn init(m: *Self, x: *IoT, r: *RmT, info: *const gsp.StaticInfo, layout: Layout) Error!void {
            m.* = .{ .x = x, .r = r, .layout = layout };
            for (&m.vaspaces) |*v| v.used = false;
            const n = @min(info.num_fb_regions, info.fb_regions.len);
            for (info.fb_regions[0..n]) |reg| {
                if (reg.reserved != 0 or reg.protected != 0 or reg.support_compressed == 0 or reg.support_iso == 0) continue;
                if (reg.limit < reg.base) continue;
                const lo = std.mem.alignForward(u64, reg.base, 64 * KiB);
                const hi = @min(reg.limit +| 1, layout.floor, layout.fb_size) & ~(64 * KiB - 1);
                if (hi <= lo) continue;
                try m.addHeap(lo, hi, info);
            }
            if (m.heap.total == 0) return error.NoMemory;
            const pdb = info.bar1_pde_base;
            if (pdb != 0 and layout.bar1_size != 0) {
                if (pdb % mmu.TABLE_SIZE != 0 or pdb + mmu.TABLE_SIZE > layout.fb_size) return error.BadTable;
                if (!x.allowVram(pdb, pdb + mmu.TABLE_SIZE)) return error.NoRoom;
                m.bar1 = .{ .mem = m, .root = pdb, .limit = layout.bar1_size, .hub = true, .foreign_ok = true };
                _ = m.bar1_va.add(0, layout.bar1_size);
            }
        }

        /// A usable range into the heap, less the BAR page directories
        /// GSP-RM keeps (were they ever inside it).
        fn addHeap(m: *Self, lo: u64, hi: u64, info: *const gsp.StaticInfo) Error!void {
            var cuts = [2]u64{ info.bar1_pde_base, info.bar2_pde_base };
            std.mem.sort(u64, &cuts, {}, std.sort.asc(u64));
            var at = lo;
            for (cuts) |c| {
                if (c == 0 or c + 64 * KiB <= at or c >= hi) continue;
                const cut = c & ~(64 * KiB - 1);
                if (cut > at) try m.addRange(at, cut);
                at = @max(at, cut + 64 * KiB);
            }
            if (hi > at) try m.addRange(at, hi);
        }

        fn addRange(m: *Self, lo: u64, hi: u64) Error!void {
            if (!m.heap.add(lo, hi)) return error.NoRoom;
            if (m.n_usable == m.usable.len) return error.NoRoom;
            m.usable[m.n_usable] = .{ .lo = lo, .hi = hi };
            m.n_usable += 1;
            if (!m.x.allowVram(lo, hi)) return error.NoRoom;
        }

        // VRAM.

        /// Whether `size` bytes at `addr` lie in one of the heap's ranges.
        pub fn inHeap(m: *const Self, addr: u64, size: u64) bool {
            for (m.usable[0..m.n_usable]) |u| if (addr >= u.lo and size <= u.hi -| addr) return true;
            return false;
        }

        /// `size` bytes of VRAM (whole pages), aligned to `alignment`
        /// (at least a page).
        pub fn allocVram(m: *Self, size: u64, alignment: u64) Error!Block {
            if (size == 0 or !std.math.isPowerOfTwo(alignment)) return error.BadArgument;
            const len = std.mem.alignForward(u64, size, 4 * KiB);
            const at = m.heap.alloc(len, @max(alignment, 4 * KiB)) orelse return error.NoMemory;
            m.vram_taken += len;
            return .{ .addr = at, .size = len };
        }

        /// A block back; refused while a BAR 1 window maps any of it. Kept
        /// out of the heap once the card may still reach it (`lost`).
        pub fn freeVram(m: *Self, b: Block) Error!void {
            for (m.windows) |w| if (w) |win| {
                if (win.vram < b.addr + b.size and b.addr < win.vram + win.size) return error.Busy;
            };
            if (m.lost) {
                m.quarantined_vram += b.size;
                return;
            }
            if (!m.heap.release(b.addr, b.size)) return error.BadArgument;
            m.vram_taken -= b.size;
        }

        /// The card may still reach what is given back from now on.
        pub fn quarantine(m: *Self) void {
            m.lost = true;
        }

        /// `quarantine` unless `e` says nothing was changed.
        fn judge(m: *Self, e: Error) void {
            switch (e) {
                error.NoMemory, error.NoRoom, error.BadArgument, error.OutOfRange, error.Busy, error.NotMapped => {},
                else => m.lost = true,
            }
        }

        /// The tables made from here on are `v`'s (until the value this
        /// returns is put back in `owner`).
        fn owning(m: *Self, v: *const Vaspace) u8 {
            const was = m.owner;
            m.owner = @intCast((@intFromPtr(v) - @intFromPtr(&m.vaspaces)) / @sizeOf(Vaspace));
            return was;
        }

        // BAR 1.

        /// `b` (or `size` bytes of it from `off`) mapped into BAR 1: the
        /// offset the CPU reaches it at. In 64 KiB pages where it is
        /// aligned to them, else 4 KiB.
        pub fn mapBar1(m: *Self, b: Block, writable: bool) Error!Window {
            if (!m.inHeap(b.addr, b.size)) return error.BadArgument;
            const space = if (m.bar1) |*s| s else return error.NoRoom;
            const slot = for (m.windows, 0..) |w, i| {
                if (w == null) break i;
            } else return error.NoRoom;
            const page: mmu.Page = if (b.addr % (64 * KiB) == 0 and b.size % (64 * KiB) == 0) .k64 else .k4;
            const off = m.bar1_va.alloc(b.size, page.bytes()) orelse return error.NoMemory;
            space.map(off, b.size, page, .{ .vram = b.addr }, .{ .writable = writable }) catch |e| {
                _ = m.bar1_va.release(off, b.size);
                return e;
            };
            const w: Window = .{ .offset = off, .size = b.size, .vram = b.addr, .page = page };
            m.windows[slot] = w;
            return w;
        }

        /// A window unmapped (the TLB invalidated before this returns:
        /// the CPU no longer reaches that VRAM through it).
        pub fn unmapBar1(m: *Self, w: Window) Error!void {
            const space = if (m.bar1) |*s| s else return error.NoRoom;
            const slot = for (m.windows, 0..) |x, i| {
                if (x) |y| if (y.offset == w.offset and y.size == w.size) break i;
            } else return error.NotMapped;
            m.windows[slot] = null;
            space.unmap(w.offset, w.size, w.page) catch |e| {
                m.judge(e);
                // The CPU may still reach the VRAM there: the offsets are
                // not given to another window.
                if (!m.lost) _ = m.bar1_va.release(w.offset, w.size);
                return e;
            };
            _ = m.bar1_va.release(w.offset, w.size);
        }

        // GPU address spaces.

        /// An address space of the driver's own tables, under a client and
        /// device of its own (nouveau's `r535_mmu_vaspace_new`, externally
        /// owned).
        pub fn newVaspace(m: *Self) Error!*Vaspace {
            const v = for (&m.vaspaces) |*v| {
                if (!v.used) break v;
            } else return error.NoRoom;
            const client = try m.r.newClient();
            errdefer m.r.free(client, client) catch {};
            const dev = try m.r.newDevice(client);
            const handle = try m.r.newHandle(client, rm.HANDLE_VASPACE);
            var p: VaspaceParams = .{ .flags = VASPACE_FLAGS_IS_EXTERNALLY_OWNED };
            try m.r.allocT(client, dev.device, handle, rm.FERMI_VASPACE_A, &p);
            const root = try m.newTable();
            errdefer m.freeTable(root);
            var pd: SetPageDirectoryParams = .{ .phys_address = root, .num_entries = mmu.ROOT_ENTRIES, .h_vaspace = handle };
            try m.r.controlT(client, dev.device, NV0080_CTRL_CMD_DMA_SET_PAGE_DIRECTORY, &pd);
            v.* = .{ .dev = dev, .handle = handle, .space = .{ .mem = m, .root = root, .limit = VA_LIMIT }, .used = true };
            return v;
        }

        /// An address space gone: its page directory unset, its client
        /// (and so the address space and device) freed, then its tables.
        /// Everything is tried; the first failure returned. If GSP-RM
        /// does not free the client, the card may still walk the tables:
        /// they are kept as they are, and nothing given back from then
        /// on is handed out again.
        pub fn freeVaspace(m: *Self, v: *Vaspace) Error!void {
            std.debug.assert(v.used);
            var first: ?Error = null;
            var un: UnsetPageDirectoryParams = .{ .h_vaspace = v.handle };
            m.r.controlT(v.dev.client, v.dev.device, NV0080_CTRL_CMD_DMA_UNSET_PAGE_DIRECTORY, &un) catch |e| {
                first = e;
            };
            m.r.free(v.dev.client, v.dev.client) catch |e| {
                if (first == null) first = e;
                m.lost = true;
                m.quarantined_tables += v.tables + 1;
                v.used = false;
                return first.?;
            };
            v.space.teardown() catch |e| {
                if (first == null) first = e;
                m.judge(e);
            };
            m.freeTable(v.space.root);
            v.used = false;
            if (first) |e| return e;
        }

        /// `size` bytes at `va` of `v` mapped to `target`, in pages of
        /// `page`.
        /// VRAM outside the heap (GSP-RM's own) is refused.
        pub fn map(m: *Self, v: *Vaspace, va: u64, size: u64, page: mmu.Page, target: mmu.Target, access: mmu.Access) Error!void {
            if (target == .vram and !m.inHeap(target.vram, size)) return error.BadArgument;
            const was = m.owning(v);
            defer m.owner = was;
            v.space.map(va, size, page, target, access) catch |e| {
                m.judge(e);
                return e;
            };
        }

        pub fn unmap(m: *Self, v: *Vaspace, va: u64, size: u64, page: mmu.Page) Error!void {
            v.space.unmap(va, size, page) catch |e| {
                m.judge(e);
                return e;
            };
        }

        /// Everything freed and forgotten, for the driver's end: every
        /// window, every address space, the driver's tables under BAR 1's
        /// root. The first failure returned after the rest was tried.
        pub fn deinit(m: *Self) Error!void {
            var first: ?Error = null;
            for (&m.windows) |*w| if (w.*) |win| {
                m.unmapBar1(win) catch |e| {
                    if (first == null) first = e;
                };
                w.* = null;
            };
            for (&m.vaspaces) |*v| if (v.used) {
                m.freeVaspace(v) catch |e| {
                    if (first == null) first = e;
                };
            };
            if (m.bar1) |*s| s.teardown() catch |e| {
                if (first == null) first = e;
            };
            m.bar1 = null;
            m.heap = .{};
            m.n_usable = 0;
            m.vram_taken = 0;
            m.n_chunks = 0;
            m.x.forgetVram();
            if (first) |e| return e;
        }

        // What the channels and the render node take (`nvidia_memif.zig`).

        /// This memory as `nvidia_memif.zig`'s interface: VRAM with a CPU
        /// view through BAR 1 where asked (cleared before it is given:
        /// VRAM holds what an earlier owner or boot left there), DMA
        /// memory kept for reuse once given back, GPU address spaces and
        /// their maps.
        pub fn memif(m: *Self) mif.Mem {
            return .{ .ctx = m, .vt = &mif_vt };
        }

        /// DMA memory handed out through `memif` and not given back.
        pub fn sysHeld(m: *const Self) u32 {
            return m.sys_held;
        }

        const mif_vt: mif.Mem.VTable = .{
            .allocVram = ifAllocVram,
            .freeVram = ifFreeVram,
            .allocSys = ifAllocSys,
            .freeSys = ifFreeSys,
            .newVaSpace = ifNewVaSpace,
            .freeVaSpace = ifFreeVaSpace,
            .map = ifMap,
            .unmap = ifUnmap,
            .sparse = ifSparse,
            .quarantine = ifQuarantine,
            .quarantined = ifQuarantined,
        };

        fn ifQuarantine(ctx: *anyopaque) void {
            of(ctx).quarantine();
        }

        fn ifQuarantined(ctx: *anyopaque) bool {
            return of(ctx).lost;
        }

        fn of(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        fn ifErr(e: Error) mif.Error {
            return switch (e) {
                error.NoMemory, error.NoRoom => error.OutOfMemory,
                error.BadArgument, error.OutOfRange, error.Busy, error.NotMapped => error.BadRange,
                else => error.Refused,
            };
        }

        fn ifAllocVram(ctx: *anyopaque, size: u64, alignment: u64, cpu_view: bool) mif.Error!mif.Vram {
            const m = of(ctx);
            const b = m.allocVram(size, alignment) catch |e| return ifErr(e);
            if (!cpu_view) {
                // Clear, as nouveau makes instance blocks and context
                // buffers (`nvkm_memory_new` with `zero`).
                m.zeroVram(b) catch |e| {
                    m.freeVram(b) catch {};
                    return ifErr(e);
                };
                return .{ .offset = b.addr, .size = b.size };
            }
            const view = m.bar1_cpu orelse {
                m.freeVram(b) catch {};
                return error.OutOfMemory;
            };
            const w = m.mapBar1(b, true) catch |e| {
                m.freeVram(b) catch {};
                return ifErr(e);
            };
            if (w.offset > view.len or w.size > view.len - w.offset) {
                m.unmapBar1(w) catch {};
                m.freeVram(b) catch {};
                return error.OutOfMemory;
            }
            const cpu = view[@intCast(w.offset)..][0..@intCast(w.size)];
            @memset(cpu, 0);
            return .{ .offset = b.addr, .size = b.size, .cpu = cpu, .bar1 = w.offset };
        }

        /// A block cleared: through a window of BAR 1 for as long as it
        /// takes (read back at its end, so that the writes are in VRAM
        /// before the window goes), or word by word through BAR 0's
        /// window where BAR 1 has no room.
        fn zeroVram(m: *Self, b: Block) Error!void {
            if (m.bar1_cpu) |view| {
                if (m.mapBar1(b, true)) |w| {
                    if (w.offset <= view.len and w.size <= view.len - w.offset) {
                        const cpu = view[@intCast(w.offset)..][0..@intCast(w.size)];
                        @memset(cpu, 0);
                        const last: *volatile u32 = @ptrCast(@alignCast(&cpu[cpu.len - 4]));
                        std.mem.doNotOptimizeAway(last.*);
                        return m.unmapBar1(w);
                    }
                    try m.unmapBar1(w);
                } else |_| {}
            }
            var at = b.addr;
            while (at < b.addr + b.size) : (at += 8) try m.write64(at, 0, false);
        }

        fn ifFreeVram(ctx: *anyopaque, v: mif.Vram) void {
            const m = of(ctx);
            // Its BAR 1 window, found by where it is in VRAM (a block given
            // back may not say where its view was).
            for (m.windows) |w| if (w) |win| if (win.vram == v.offset) {
                m.unmapBar1(win) catch {};
                break;
            };
            m.freeVram(.{ .addr = v.offset, .size = v.size }) catch {};
        }

        /// Whole pages, rounded up to a power of two so that what is given
        /// back fits the next ask of its size: the driver process cannot
        /// free DMA memory, only keep it.
        fn ifAllocSys(ctx: *anyopaque, size: u64) mif.Error!mif.Sys {
            const m = of(ctx);
            const len = std.math.ceilPowerOfTwo(u64, @max(size, 4 * KiB)) catch return error.OutOfMemory;
            for (&m.sys_free) |*s| if (s.*) |x| if (x.mem.len == len) {
                s.* = null;
                @memset(x.mem, 0);
                m.sys_held += 1;
                return x;
            };
            const r = m.x.dmaAlloc(@intCast(len)) orelse return error.OutOfMemory;
            @memset(r.mem, 0);
            m.sys_held += 1;
            return .{ .iova = r.iova, .mem = r.mem };
        }

        fn ifFreeSys(ctx: *anyopaque, s: mif.Sys) void {
            const m = of(ctx);
            m.sys_held -|= 1;
            if (m.lost) {
                // Not kept for the next ask: the card may still reach it.
                m.quarantined_sys += 1;
                return;
            }
            for (&m.sys_free) |*f| if (f.* == null) {
                f.* = s;
                return;
            };
        }

        fn vaspaceOf(m: *Self, vas: mif.VaSpace) ?*Vaspace {
            for (&m.vaspaces) |*v| if (v.used and v.dev.client == vas.client and v.handle == vas.handle) return v;
            return null;
        }

        fn ifNewVaSpace(ctx: *anyopaque) mif.Error!mif.VaSpace {
            const m = of(ctx);
            const v = m.newVaspace() catch |e| return ifErr(e);
            return .{ .client = v.dev.client, .device = v.dev.device, .subdevice = v.dev.subdevice, .handle = v.handle };
        }

        fn ifFreeVaSpace(ctx: *anyopaque, vas: mif.VaSpace) void {
            const m = of(ctx);
            const v = m.vaspaceOf(vas) orelse return;
            m.freeVaspace(v) catch {};
        }

        /// VRAM in 64 KiB pages where the address, the size and the memory
        /// allow them, else 4 KiB; system memory always in 4 KiB pages, as
        /// nouveau maps it (`nouveau_uvmm`'s and `nouveau_bo`'s "host"
        /// page sizes stop at the CPU's page).
        fn ifMap(ctx: *anyopaque, vas: mif.VaSpace, va: u64, target: mif.Target, size: u64, flags: mif.MapFlags) mif.Error!void {
            const m = of(ctx);
            const v = m.vaspaceOf(vas) orelse return error.BadRange;
            if (flags.kind > std.math.maxInt(u4)) return error.BadRange;
            const t: mmu.Target = switch (target) {
                .vram => |a| .{ .vram = a },
                .sys => |a| .{ .sysmem = a },
            };
            const big = 64 * KiB;
            const page: mmu.Page = if (target == .vram and va % big == 0 and size % big == 0 and t.addr() % big == 0) .k64 else .k4;
            const access: mmu.Access = .{ .writable = !flags.read_only, .priv = flags.priv, .kind = @intCast(flags.kind) };
            m.map(v, va, size, page, t, access) catch |e| return ifErr(e);
        }

        /// Whatever is mapped in the range unmapped, whatever its pages: a
        /// 64 KiB page only partly inside it is unmapped and its part
        /// outside mapped again in 4 KiB pages. The walk steps over what
        /// is not mapped by the size of the entry it ended at, and the
        /// TLB is invalidated once, after the last entry. If an entry
        /// cannot be taken out or the invalidation does not end, the
        /// card may still reach the memory: what is given back from then
        /// on is not handed out again (`lost`).
        fn ifUnmap(ctx: *anyopaque, vas: mif.VaSpace, va: u64, size: u64) void {
            const m = of(ctx);
            const v = m.vaspaceOf(vas) orelse return;
            if (va % (4 * KiB) != 0 or size % (4 * KiB) != 0 or va >= VA_LIMIT) return;
            const end = @min(va +| size, VA_LIMIT);
            const was = m.owning(v);
            defer m.owner = was;
            var changed = false;
            var at = va;
            while (at < end) {
                const p = v.space.probe(at) catch {
                    // What is past here may stay mapped.
                    m.lost = true;
                    break;
                };
                const f = p.found orelse {
                    at = (at & ~(p.span - 1)) + p.span;
                    continue;
                };
                const pb = f.page.bytes();
                const base = at & ~(pb - 1);
                const access: mmu.Access = .{ .writable = f.writable, .priv = f.priv, .kind = f.kind };
                changed = true;
                v.space.unmapQuiet(base, pb, f.page) catch |e| m.judge(e);
                // What of the page lies outside the range, back in 4 KiB
                // pages (a part that cannot be is left unmapped).
                var off: u64 = 0;
                while (off < pb) : (off += 4 * KiB) {
                    if (base + off >= va and base + off < end) continue;
                    v.space.mapQuiet(base + off, 4 * KiB, .k4, f.target.plus(off), access) catch |e| m.judge(e);
                }
                at = @min(base + pb, end);
            }
            if (changed) v.space.sync() catch |e| m.judge(e);
        }

        /// Sparse ranges are not written into the tables yet: refused, so a
        /// program learns it at the bind rather than by a fault.
        fn ifSparse(ctx: *anyopaque, vas: mif.VaSpace, va: u64, size: u64, on: bool) mif.Error!void {
            _ = ctx;
            _ = vas;
            if (va % mif.PAGE != 0 or size % mif.PAGE != 0 or va +| size > mif.VA_END) return error.BadRange;
            if (on) return error.Refused;
        }

        /// Page tables held.
        pub fn tablesHeld(m: *const Self) u32 {
            return m.tables;
        }

        /// Windows mapped.
        pub fn windowsHeld(m: *const Self) u32 {
            var n: u32 = 0;
            for (m.windows) |w| n += @intFromBool(w != null);
            return n;
        }

        // What `mmu.Space` runs over: entries in VRAM through BAR 0's
        // window, tables from the chunks.

        fn window(m: *Self, addr: u64) Error!u32 {
            const base = addr & ~(64 * KiB - 1);
            if (m.x.vram.window != base) {
                m.x.w32(regs.PRAMIN_WINDOW, @intCast(base >> regs.PRAMIN_WINDOW_SHIFT));
                if (m.x.refused != 0) return error.WriteGuard;
            }
            return regs.PRAMIN + @as(u32, @intCast(addr - base));
        }

        pub fn read64(m: *Self, addr: u64) Error!u64 {
            if (addr + 8 > m.layout.fb_size) return error.BadTable;
            const at = try m.window(addr);
            const lo = m.x.r32(at);
            const hi = m.x.r32(at + 4);
            return @as(u64, hi) << 32 | lo;
        }

        /// An entry written: its high word first when it becomes valid
        /// (`valid_last`), its low word (the valid bit's) first when it
        /// stops being so.
        pub fn write64(m: *Self, addr: u64, v: u64, valid_last: bool) Error!void {
            if (addr + 8 > m.layout.fb_size) return error.BadTable;
            const at = try m.window(addr);
            if (valid_last) {
                m.x.w32(at + 4, @truncate(v >> 32));
                m.x.w32(at, @truncate(v));
            } else {
                m.x.w32(at, @truncate(v));
                m.x.w32(at + 4, @truncate(v >> 32));
            }
            if (m.x.refused != 0) return error.WriteGuard;
        }

        fn slotOf(m: *const Self, addr: u64) ?usize {
            for (m.chunks[0..m.n_chunks], 0..) |c, i| {
                if (addr >= c and addr < c + TABLE_CHUNK) return i * TABLES_PER_CHUNK + @as(usize, @intCast((addr - c) / mmu.TABLE_SIZE));
            }
            return null;
        }

        pub fn usedOf(m: *Self, addr: u64) ?*u16 {
            const s = m.slotOf(addr) orelse return null;
            if (!m.table_taken.isSet(s) or m.table_limbo.isSet(s)) return null;
            return &m.table_used[s];
        }

        /// A zeroed table page, a chunk taken from the heap when the ones
        /// held are full. Counted to the address space it is made for,
        /// which holds at most `MAX_SPACE_TABLES`.
        pub fn newTable(m: *Self) Error!u64 {
            if (m.owner != NO_OWNER and m.vaspaces[m.owner].tables >= MAX_SPACE_TABLES) return error.NoRoom;
            const s = blk: {
                var it = m.table_taken.iterator(.{ .kind = .unset });
                if (it.next()) |s| if (s < m.n_chunks * TABLES_PER_CHUNK) break :blk s;
                if (m.n_chunks == MAX_CHUNKS) return error.NoRoom;
                const c = m.heap.alloc(TABLE_CHUNK, TABLE_CHUNK) orelse return error.NoMemory;
                m.chunks[m.n_chunks] = c;
                m.n_chunks += 1;
                break :blk (m.n_chunks - 1) * TABLES_PER_CHUNK;
            };
            const c = m.chunks[s / TABLES_PER_CHUNK];
            const addr = c + (s % TABLES_PER_CHUNK) * mmu.TABLE_SIZE;
            var off: u64 = 0;
            while (off < mmu.TABLE_SIZE) : (off += 4) {
                const at = try m.window(addr + off);
                m.x.w32(at, 0);
            }
            if (m.x.refused != 0) return error.WriteGuard;
            m.table_taken.set(s);
            m.table_used[s] = 0;
            m.tables += 1;
            m.table_owner[s] = m.owner;
            if (m.owner != NO_OWNER) m.vaspaces[m.owner].tables += 1;
            return addr;
        }

        /// A table given back: no longer one of ours to walk, and made
        /// again only after the next invalidation of the TLB that ends
        /// (the card may have cached the entry that named it).
        pub fn freeTable(m: *Self, addr: u64) void {
            const s = m.slotOf(addr) orelse return;
            if (!m.table_taken.isSet(s) or m.table_limbo.isSet(s)) return;
            m.table_limbo.set(s);
            m.n_limbo += 1;
            m.table_used[s] = 0;
            m.tables -= 1;
            const o = m.table_owner[s];
            if (o != NO_OWNER) m.vaspaces[o].tables -|= 1;
            m.table_owner[s] = NO_OWNER;
        }

        /// The tables given back before an invalidation that ended are
        /// free; none once the card may still reach what is given back.
        fn settle(m: *Self) void {
            if (m.n_limbo == 0) return;
            if (m.lost) {
                m.quarantined_tables += m.n_limbo;
                m.n_limbo = 0;
                return;
            }
            var it = m.table_limbo.iterator(.{});
            while (it.next()) |s| m.table_taken.unset(s);
            m.table_limbo = .empty;
            m.n_limbo = 0;
        }

        /// A table GSP-RM made (under BAR 1's root) reachable through the
        /// window; ours already are.
        pub fn foreign(m: *Self, addr: u64) Error!void {
            if (m.slotOf(addr) != null) return;
            const page = addr & ~(mmu.TABLE_SIZE - 1);
            if (page + mmu.TABLE_SIZE > m.layout.fb_size) return error.BadTable;
            if (m.x.vram.inside(page, page + mmu.TABLE_SIZE)) return;
            if (!m.x.allowVram(page, page + mmu.TABLE_SIZE)) return error.NoRoom;
        }

        /// The TLB invalidated for the page directory at `pdb`, the
        /// window's writes ordered before it by a read (nouveau's
        /// `tu102_vmm_flush`; the hub only, and every directory, for
        /// BAR 1 as nouveau does).
        pub fn flush(m: *Self, pdb: u64, hub: bool) Error!void {
            if (m.stuck) return error.Timeout;
            if (m.x.vram.window != null) _ = m.x.r32(regs.PRAMIN);
            m.x.w32(regs.TLB_FLUSH_PDB_LO, @truncate(pdb >> 8));
            m.x.w32(regs.TLB_FLUSH_PDB_HI, @truncate((pdb >> 40) & 0xff));
            var ctrl = regs.TLB_FLUSH_TRIGGER | regs.TLB_FLUSH_ALL_VA;
            if (hub) ctrl |= regs.TLB_FLUSH_HUB_ONLY | regs.TLB_FLUSH_ALL_PDB;
            m.x.w32(regs.TLB_FLUSH_CTRL, ctrl);
            if (m.x.refused != 0) {
                m.lost = true;
                return error.WriteGuard;
            }
            _ = m.x.poll32(regs.TLB_FLUSH_CTRL, regs.TLB_FLUSH_TRIGGER, 0, 10, FLUSH_TIMEOUT_US) catch |e| {
                m.stuck = true;
                m.lost = true;
                return e;
            };
            m.settle();
        }
    };
}
