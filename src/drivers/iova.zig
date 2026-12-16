//! Bus addresses for mappings made one request at a time (`iommu.zig`'s
//! `Window`), and the arithmetic of the ranges an IOMMU is told to
//! forget. Touches no hardware; tested on the host
//! (`tests/host/iova_test.zig`).
//!
//! The allocator gives out blocks of a power of two of pages, each
//! aligned to its own size, from the bottom of its window up (those of
//! 2 MiB or more from the top down, so that they can be one leaf): a
//! block is then exactly one range invalidation (VT-d's address mask, AMD-Vi's
//! size bit), and the blocks of a batch of completions lie close
//! together, so that one range covers them all. The cost is bus
//! addresses (at most twice those used), of which a domain has 2^39
//! bytes or more.

const std = @import("std");

pub const PAGE: u64 = 4096;
/// A 2 MiB block, in pages.
pub const LARGE_PAGES = 512;

/// Pages mapped at a bus address: what one request had.
pub const Range = struct {
    iova: u64,
    pages: u64,

    pub fn end(r: Range) u64 {
        return r.iova + r.pages * PAGE;
    }
};

/// A naturally aligned block of 2^order pages at `base`.
pub const Block = struct {
    base: u64,
    order: u6,

    pub fn bytes(b: Block) u64 {
        return PAGE << b.order;
    }
};

/// The order of the smallest power of two of pages that holds `pages`
/// (at least one).
pub fn orderFor(pages: u64) u6 {
    if (pages <= 1) return 0;
    return @intCast(64 - @clz(pages - 1));
}

/// The smallest naturally aligned block of pages holding the bytes from
/// `first` to `end` (not included; `end` past `first`): what one range
/// invalidation names for them.
pub fn cover(first: u64, end: u64) Block {
    std.debug.assert(end > first);
    const f = first / PAGE;
    const l = (end - 1) / PAGE;
    const order: u6 = if (f == l) 0 else @intCast(64 - @clz(f ^ l));
    const base = if (order >= 52) 0 else (f >> order) << order;
    return .{ .base = base * PAGE, .order = order };
}

/// The block holding every range of `ranges` (at least one).
pub fn coverAll(ranges: []const Range) Block {
    var lo: u64 = std.math.maxInt(u64);
    var hi: u64 = 0;
    for (ranges) |r| {
        if (r.pages == 0) continue;
        lo = @min(lo, r.iova);
        hi = @max(hi, r.end());
    }
    if (hi == 0) return .{ .base = 0, .order = 0 };
    return cover(lo, hi);
}

/// Blocks of bus addresses in a window `base` to `base + 64 *
/// words.len` pages, one bit a page in `words` (the caller's memory).
/// Not locked: its owner is.
pub const Allocator = struct {
    base: u64,
    words: []u64,
    /// Pages given out.
    used: u64 = 0,

    pub fn init(base: u64, words: []u64) Allocator {
        std.debug.assert(base % PAGE == 0);
        @memset(words, 0);
        return .{ .base = base, .words = words };
    }

    pub fn pages(a: *const Allocator) u64 {
        return @as(u64, a.words.len) * 64;
    }

    /// A block for `n` pages (rounded up to a power of two, aligned to
    /// it): its bus address, or null if the window has none free.
    pub fn alloc(a: *Allocator, n: u64) ?u64 {
        if (n == 0) return null;
        const order = orderFor(n);
        const size = @as(u64, 1) << order;
        if (size > a.pages()) return null;
        if (size >= 64) {
            const span: usize = @intCast(size / 64);
            const slots = a.words.len / span;
            // Blocks of 2 MiB and more from the top down: the 2 MiB below
            // them then hold no table of small pages, which a 2 MiB leaf
            // could not take the place of.
            const down = size >= LARGE_PAGES;
            for (0..slots) |k| {
                const w = (if (down) slots - 1 - k else k) * span;
                const ws = a.words[w..][0..span];
                const free_here = for (ws) |x| {
                    if (x != 0) break false;
                } else true;
                if (!free_here) continue;
                @memset(ws, ~@as(u64, 0));
                a.used += size;
                return a.base + @as(u64, w) * 64 * PAGE;
            }
            return null;
        }
        const mask: u64 = (@as(u64, 1) << @intCast(size)) - 1;
        for (a.words, 0..) |*x, w| {
            if (x.* == ~@as(u64, 0)) continue;
            var bit: u7 = 0;
            while (bit < 64) : (bit += @intCast(size)) {
                const m = mask << @intCast(bit);
                if (x.* & m == 0) {
                    x.* |= m;
                    a.used += size;
                    return a.base + (@as(u64, w) * 64 + bit) * PAGE;
                }
            }
        }
        return null;
    }

    /// The block `alloc(n)` gave at `iova` given back. False, and
    /// nothing changed, if it is not one given out.
    pub fn free(a: *Allocator, iova: u64, n: u64) bool {
        if (n == 0 or iova < a.base or (iova - a.base) % PAGE != 0) return false;
        const size = @as(u64, 1) << orderFor(n);
        const first = (iova - a.base) / PAGE;
        if (first % size != 0 or first + size > a.pages()) return false;
        if (size >= 64) {
            const w: usize = @intCast(first / 64);
            const span: usize = @intCast(size / 64);
            for (a.words[w..][0..span]) |x| if (x != ~@as(u64, 0)) return false;
            @memset(a.words[w..][0..span], 0);
        } else {
            const m = ((@as(u64, 1) << @intCast(size)) - 1) << @intCast(first % 64);
            const x = &a.words[@intCast(first / 64)];
            if (x.* & m != m) return false;
            x.* &= ~m;
        }
        a.used -= size;
        return true;
    }
};
