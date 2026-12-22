//! What the channels (`nvidia_chan.zig`) and the render node
//! (`nvidia_drm.zig`) need of the GB20x's memory management: the card's
//! memory (VRAM) given out and taken back, with a view of it through
//! BAR 1 where asked; memory of the machine's the card reaches by DMA;
//! the GPU's address spaces (`FERMI_VASPACE_A`, each under a client of
//! its own with its device and subdevice, as nouveau's `r535_mmu_vaspace_new`
//! makes them); and ranges of an address space mapped to either memory,
//! unmapped, or made sparse.
//!
//! Only the interface: the memory part of the driver provides it
//! (`nvidia_mem.zig`, `Memory.memif`), with its allocator, BAR 1 and the
//! page tables behind it; making a range sparse is refused there for
//! now. The channels' own host tests stand in a simple implementation
//! (`tests/host/nvidia_mem_stub.zig`).
//!
//! An address space's addresses are 47 bits wide, as nouveau's VM_BIND
//! address spaces are (`NOUVEAU_VA_SPACE_BITS`); its pages 4 KiB, or
//! larger where a mapping's address, size and memory allow it (the
//! implementation's choice). A mapping's kind is the page table entry's
//! (its `PTE_KIND`, 0 for plain memory), as NVK gives it in VM_BIND.

const rm = @import("nvidia_rm.zig");

pub const PAGE: u64 = 4096;
/// The top of an address space (nouveau's `NOUVEAU_VA_SPACE_END`).
pub const VA_END: u64 = 1 << 47;

pub const Error = error{
    /// No memory of that kind left (VRAM, BAR 1, DMA memory, the page
    /// tables' own).
    OutOfMemory,
    /// A range not page aligned, outside the address space, or (for an
    /// unmap) not mapped as a whole the way it is asked.
    BadRange,
    /// GSP-RM refused what the memory part asked of it.
    Refused,
};

/// A range of VRAM: its offset in the card's memory and its size; the
/// CPU's view of it through BAR 1 (`cpu`) when asked for one, and where
/// in BAR 1 that view is (`bar1`).
pub const Vram = struct {
    offset: u64,
    size: u64,
    cpu: ?[]u8 = null,
    bar1: ?u64 = null,
};

/// Memory of the machine's the card reaches by DMA: its bus address and
/// where the driver sees it.
pub const Sys = struct {
    iova: u64,
    mem: []u8,
};

/// A GPU address space and the client it is under: the handles a channel
/// and a context promotion name (`hVASpace`, the subdevice of
/// `NV2080_CTRL_CMD_GPU_PROMOTE_CTX`).
pub const VaSpace = struct {
    client: rm.Handle,
    device: rm.Handle,
    subdevice: rm.Handle,
    handle: rm.Handle,
};

/// What a mapping points at: VRAM at an offset, or system memory at a
/// bus address.
pub const Target = union(enum) {
    vram: u64,
    sys: u64,
};

pub const MapFlags = struct {
    /// The page table entry's kind (0: plain memory).
    kind: u8 = 0,
    /// Reached by privileged accesses only (a context buffer's).
    priv: bool = false,
    read_only: bool = false,
};

/// The memory part's calls, through its own context.
pub const Mem = struct {
    ctx: *anyopaque,
    vt: *const VTable,

    pub const VTable = struct {
        allocVram: *const fn (ctx: *anyopaque, size: u64, alignment: u64, cpu_view: bool) Error!Vram,
        freeVram: *const fn (ctx: *anyopaque, v: Vram) void,
        allocSys: *const fn (ctx: *anyopaque, size: u64) Error!Sys,
        freeSys: *const fn (ctx: *anyopaque, s: Sys) void,
        newVaSpace: *const fn (ctx: *anyopaque) Error!VaSpace,
        freeVaSpace: *const fn (ctx: *anyopaque, vas: VaSpace) void,
        map: *const fn (ctx: *anyopaque, vas: VaSpace, va: u64, target: Target, size: u64, flags: MapFlags) Error!void,
        unmap: *const fn (ctx: *anyopaque, vas: VaSpace, va: u64, size: u64) void,
        sparse: *const fn (ctx: *anyopaque, vas: VaSpace, va: u64, size: u64, on: bool) Error!void,
        quarantine: *const fn (ctx: *anyopaque) void,
        quarantined: *const fn (ctx: *anyopaque) bool,
    };

    /// `size` bytes of VRAM aligned to `alignment` (a power of two), with
    /// a CPU view through BAR 1 if `cpu_view`.
    pub fn allocVram(m: Mem, size: u64, alignment: u64, cpu_view: bool) Error!Vram {
        return m.vt.allocVram(m.ctx, size, alignment, cpu_view);
    }
    pub fn freeVram(m: Mem, v: Vram) void {
        m.vt.freeVram(m.ctx, v);
    }
    /// `size` bytes (whole pages) of DMA memory, zeroed.
    pub fn allocSys(m: Mem, size: u64) Error!Sys {
        return m.vt.allocSys(m.ctx, size);
    }
    pub fn freeSys(m: Mem, s: Sys) void {
        m.vt.freeSys(m.ctx, s);
    }
    /// A new address space, its page directory set, under a client of
    /// its own.
    pub fn newVaSpace(m: Mem) Error!VaSpace {
        return m.vt.newVaSpace(m.ctx);
    }
    /// The address space, everything still mapped in it and its client
    /// gone.
    pub fn freeVaSpace(m: Mem, vas: VaSpace) void {
        m.vt.freeVaSpace(m.ctx, vas);
    }
    /// `size` bytes at `va` mapped to `target`, the TLB invalidated
    /// before it returns.
    pub fn map(m: Mem, vas: VaSpace, va: u64, target: Target, size: u64, flags: MapFlags) Error!void {
        return m.vt.map(m.ctx, vas, va, target, size, flags);
    }
    /// `size` bytes at `va` unmapped (left sparse where a sparse range
    /// holds them), the TLB invalidated once for the whole call. What is
    /// not mapped in the range is stepped over, a table at a time. Where
    /// the invalidation fails the memory part is quarantined.
    pub fn unmap(m: Mem, vas: VaSpace, va: u64, size: u64) void {
        m.vt.unmap(m.ctx, vas, va, size);
    }
    /// `size` bytes at `va` made sparse (reads give zeros, writes are
    /// dropped) or (`on` false) no longer.
    pub fn sparse(m: Mem, vas: VaSpace, va: u64, size: u64, on: bool) Error!void {
        return m.vt.sparse(m.ctx, vas, va, size, on);
    }
    /// The card may still reach memory that is given back from now on (a
    /// channel GSP-RM did not free, a mapping that could not be taken
    /// out, a TLB that was not invalidated): nothing given back after
    /// this is handed out again, for as long as the driver runs.
    pub fn quarantine(m: Mem) void {
        m.vt.quarantine(m.ctx);
    }
    /// Whether that was said, by a caller or by the memory part itself.
    pub fn quarantined(m: Mem) bool {
        return m.vt.quarantined(m.ctx);
    }
};
