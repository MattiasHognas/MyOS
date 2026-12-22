//! The card's own memory as the display needs it: blocks of VRAM taken
//! and given back, each seen by the CPU through BAR 1 for as long as it
//! is held. The display's push buffers, its instance memory, its
//! notifiers and its scanout surfaces are such blocks
//! (`nvidia_disp.zig`). Who keeps VRAM (its allocator, BAR 1's page
//! tables, the address spaces) is not here: this is only what the
//! display asks of it, so that the display is written and tested apart
//! from it; the driver provides it over its memory part and its copy
//! engine channel (`nvidia_copy.zig`, `displayVram`). Imports nothing.
//!
//! A block's `addr` is its offset in the card's framebuffer, as the
//! display's `PHYSICAL_NVM` targets and GSP-RM's `ADDR_FBMEM` take it;
//! `cpu` is the same bytes through BAR 1 (write-combined: the CPU's
//! writes reach VRAM after the card's flush, `nvidia_disp.zig`'s
//! `flushWrites`).
//!
//! `copyIn` is optional: a rectangle of system memory the card reaches
//! (at a bus address) copied into a block by the card itself, a copy
//! engine's work. Where there is none (null), the display scans out of system
//! memory instead (`nvidia_present.zig`).

pub const Error = error{
    /// No VRAM of that size and alignment free.
    NoVram,
    /// The copy could not be done.
    CopyFailed,
};

/// A block of VRAM, held until it is given back with `free`.
pub const Block = struct {
    /// Its offset in the card's framebuffer.
    addr: u64,
    /// Its size in bytes, at least what was asked for.
    size: u64,
    /// The CPU's view of it through BAR 1.
    cpu: []u8,
};

pub const Vram = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// `size` bytes of VRAM at a multiple of `alignment` (a power of
        /// two, at least 4096), mapped through BAR 1.
        alloc: *const fn (ctx: *anyopaque, size: u64, alignment: u64) Error!Block,
        /// A block given back: its mapping and its VRAM.
        free: *const fn (ctx: *anyopaque, block: Block) void,
        /// A rectangle of `rows` rows of `row_bytes` each copied by the
        /// card from system memory at bus address `src` (rows
        /// `src_pitch` apart) into `dst` from `dst_off` on (rows
        /// `dst_pitch` apart), done when it returns. Null: no copies.
        copyIn: ?*const fn (ctx: *anyopaque, dst: Block, dst_off: u64, dst_pitch: u32, src: u64, src_pitch: u32, row_bytes: u32, rows: u32) Error!void = null,
    };

    pub fn alloc(v: Vram, size: u64, alignment: u64) Error!Block {
        return v.vtable.alloc(v.ctx, size, alignment);
    }

    pub fn free(v: Vram, block: Block) void {
        v.vtable.free(v.ctx, block);
    }

    pub fn canCopy(v: Vram) bool {
        return v.vtable.copyIn != null;
    }

    pub fn copyIn(v: Vram, dst: Block, dst_off: u64, dst_pitch: u32, src: u64, src_pitch: u32, row_bytes: u32, rows: u32) Error!void {
        const f = v.vtable.copyIn orelse return error.CopyFailed;
        return f(v.ctx, dst, dst_off, dst_pitch, src, src_pitch, row_bytes, rows);
    }
};
