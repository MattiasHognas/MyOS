//! How far ahead of need the kernel heap is kept, and what to do when it
//! is not: the arithmetic only. `heap.zig` keeps the state and does the
//! work; this has no kernel dependencies and is tested on the host.
//!
//! An allocation that needs a new slab, or a large block that nothing free
//! fits, would otherwise search the free list and map pages on its caller's
//! stack, which at the bottom of a filesystem call is the deepest there is.
//! So two things are kept ready, filled from a shallow stack (the way back
//! to user mode, and a thread of the heap's own):
//!
//! - **whole slabs**, cut and aligned, out of the free list: a size class
//!   that has run out takes one with nothing to search;
//! - **free memory at the end of the heap**, which is where the first-fit
//!   search ends up when nothing lower fits: a large block up to that size
//!   is cut from it without growing.
//!
//! Each has a low mark, under which a refill is asked for, and a level the
//! refill fills to, so that one refill serves many allocations.

const std = @import("std");

/// Whole slabs kept ready at most: what a refill fills to.
pub const SPARE_SLABS = 4;
/// Fewer than this many, and a refill is asked for.
pub const SPARE_LOW = 2;
/// Free bytes at the end of the heap a refill fills to.
pub const TAIL_BYTES = 128 * 1024;
/// Fewer than this many, and a refill is asked for.
pub const TAIL_LOW = 64 * 1024;

/// Whether a refill is to be asked for, with `spare` slabs ready and
/// `tail` bytes free at the end of the heap.
pub fn short(spare: usize, tail: usize) bool {
    return spare < SPARE_LOW or tail < TAIL_LOW;
}

/// One step of a refill.
pub const Step = union(enum) {
    /// Cut one more slab for the stock.
    slab,
    /// Map this many more bytes at the end of the heap.
    grow: usize,
    /// Everything is at its level.
    done,
};

/// What a refill does next. The slabs first: cutting one may take from
/// the end of the heap.
pub fn next(spare: usize, tail: usize) Step {
    if (spare < SPARE_SLABS) return .slab;
    if (tail < TAIL_BYTES) return .{ .grow = TAIL_BYTES - tail };
    return .done;
}

/// The most memory held ahead of need, in bytes, with slabs of
/// `slab_size` and the heap growing by at least `grow_min` at a time (a
/// growth that starts just under the level ends at most that far over it).
pub fn heldMost(slab_size: usize, grow_min: usize) usize {
    return SPARE_SLABS * slab_size + @max(TAIL_BYTES, TAIL_LOW + grow_min);
}

/// What Linux keeps free for allocations that cannot wait on a machine
/// with `ram` bytes (`min_free_kbytes`: the square root of sixteen times
/// the memory in KiB, between 128 KiB and 256 MiB), in bytes. The measure
/// `heldMost` is held against.
pub fn linuxMinFree(ram: u64) u64 {
    const kib = std.math.sqrt(16 * (ram / 1024));
    return @as(u64, std.math.clamp(kib, 128, 262144)) * 1024;
}
