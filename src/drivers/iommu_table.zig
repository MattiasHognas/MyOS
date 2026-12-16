//! The I/O page tables of a domain, as both IOMMUs walk them: tables of
//! 512 entries of 8 bytes, a level for each 9 bits of the bus address
//! above the page's 12, a leaf a 4 KiB page in the last table or a 2 MiB
//! page one table above it. What an entry looks like is the IOMMU's
//! (`F`: VT-d's second-level format in `vtd_core.zig`, AMD-Vi's v1 in
//! `amdvi_core.zig`); where the tables are and how a page is let go of
//! is the kernel's (`M`), so that this is tested on the host
//! (`tests/host/iommu_table_test.zig`) with tables in its own memory.
//!
//! Levels are counted from 0, the table of 4 KiB pages. A leaf is taken
//! out in two passes, each under the IOMMU's lock: first made not
//! present with its address kept (`hide`), then, after the IOMMU was
//! told to forget it and said it has, its page let go of and the entry
//! cleared (`clear`). No memory is needed between the two.
//!
//! `F` has: `present(e)`, `leaf(e, level)` (of a present or hidden
//! entry above level 0), `addr(e)`, `table(phys, level)` (the entry of
//! a table at `level` pointing to the next), `page(phys, write, level)`
//! (a leaf at level 0 or 1), `hidden(e)`, and `flush_entries` (whether
//! each entry written is flushed from the CPU's caches). `M` has:
//! `entries(phys)`, `allocTable()`, `freeTable(phys)`, `flush(entry)`,
//! `release(phys, pages)`.

const std = @import("std");

pub const PAGE: u64 = 4096;
/// A 2 MiB leaf: 512 pages.
pub const LARGE_PAGES = 512;
pub const LARGE: u64 = PAGE * LARGE_PAGES;

pub const MapError = error{ OutOfMemory, Busy };

/// The index at `level` of bus address `iova`.
pub fn index(iova: u64, level: u3) usize {
    return @intCast((iova >> @intCast(12 + 9 * @as(u32, level))) & 511);
}

/// The bytes an entry at `level` covers.
pub fn span(level: u3) u64 {
    return PAGE << @intCast(9 * @as(u32, level));
}

/// Whether the pages of `pages` are one run of physical memory starting
/// on a 2 MiB boundary.
pub fn isLargeRun(pages: []const u64) bool {
    if (pages.len < LARGE_PAGES or pages[0] % LARGE != 0) return false;
    for (pages[0..LARGE_PAGES], 0..) |p, i| {
        if (p != pages[0] + i * PAGE) return false;
    }
    return true;
}

/// Tables of pages a mapping put a 2 MiB leaf in the place of: freed by
/// the caller once the IOMMU was told to forget the range, as the unit
/// may hold the entry that pointed to them until then.
pub const Dropped = struct {
    tables: [4]u64 = undefined,
    n: usize = 0,
};

fn isEmpty(es: *const [512]u64) bool {
    for (es) |e| if (e != 0) return false;
    return true;
}

pub fn Table(comptime F: type, comptime M: type) type {
    return struct {
        fn set(e: *u64, v: u64) void {
            @atomicStore(u64, e, v, .release);
            if (F.flush_entries) M.flush(e);
        }

        fn flushSpan(es: *[512]u64, from: usize, to: usize) void {
            if (!F.flush_entries or from >= to) return;
            var i = from - from % 8;
            while (i < to) : (i += 8) M.flush(&es[i]);
        }

        /// The table at level `target` on the way to `iova`, the tables
        /// above it made where missing. `Busy` if a 2 MiB leaf is in the
        /// way.
        fn tableAt(root: u64, levels: u3, iova: u64, target: u3) MapError!u64 {
            var t = root;
            var level: u3 = levels - 1;
            while (level > target) : (level -= 1) {
                const e = &M.entries(t)[index(iova, level)];
                if (e.* == 0) {
                    const next = M.allocTable() orelse return error.OutOfMemory;
                    set(e, F.table(next, level));
                } else if (!F.present(e.*) or F.leaf(e.*, level)) return error.Busy;
                t = F.addr(e.*);
            }
            return t;
        }

        /// The pages of `pages` mapped one after the other from bus
        /// address `iova` (aligned to a page), for the device to read and,
        /// if `write`, to write; where `large` and the bus address and a
        /// run of 512 pages are aligned to 2 MiB, as one 2 MiB leaf: in
        /// place of a table of pages there if it is empty, which goes in
        /// `dropped` (as many as it holds), for the caller to free once
        /// the IOMMU was told to forget the range. `done` says how many
        /// were mapped, all of them unless an error says why not: `Busy`
        /// if something is mapped at one of them already.
        pub fn map(root: u64, levels: u3, iova: u64, pages: []const u64, write: bool, large: bool, done: *usize, dropped: *Dropped) MapError!void {
            var k: usize = 0;
            defer done.* = k;
            while (k < pages.len) {
                const at = iova + k * PAGE;
                if (large and at % LARGE == 0 and isLargeRun(pages[k..])) {
                    const t = try tableAt(root, levels, at, 1);
                    const e = &M.entries(t)[index(at, 1)];
                    const empty_table = e.* != 0 and F.present(e.*) and !F.leaf(e.*, 1) and
                        dropped.n < dropped.tables.len and isEmpty(M.entries(F.addr(e.*)));
                    if (empty_table) {
                        dropped.tables[dropped.n] = F.addr(e.*);
                        dropped.n += 1;
                    }
                    if (e.* == 0 or empty_table) {
                        set(e, F.page(pages[k], write, 1));
                        k += LARGE_PAGES;
                        continue;
                    }
                    // A table in use there: the pages one by one.
                }
                const es = M.entries(try tableAt(root, levels, at, 0));
                const first = index(at, 0);
                var i = first;
                defer flushSpan(es, first, i);
                while (i < 512 and k < pages.len) : ({
                    i += 1;
                    k += 1;
                }) {
                    if (es[i] != 0) return error.Busy;
                    @atomicStore(u64, &es[i], F.page(pages[k], write, 0), .release);
                }
            }
        }

        const Pass = enum { hide, clear };

        /// The first pass of an unmapping: every leaf from `iova` to
        /// `end` made not present, its address kept. A 2 MiB leaf is
        /// taken whole wherever the range meets it.
        pub fn hide(root: u64, levels: u3, iova: u64, end: u64) void {
            visit(root, levels, iova, end, .hide);
        }

        /// The second, once the IOMMU forgot them: each page let go of
        /// (`M.release`), its entry cleared.
        pub fn clear(root: u64, levels: u3, iova: u64, end: u64) void {
            visit(root, levels, iova, end, .clear);
        }

        fn leafDone(e: *u64, level: u3, pass: Pass) void {
            const v = e.*;
            if (v == 0) return;
            switch (pass) {
                .hide => if (F.present(v)) @atomicStore(u64, e, F.hidden(v), .release),
                .clear => {
                    M.release(F.addr(v), if (level == 0) 1 else LARGE_PAGES);
                    @atomicStore(u64, e, 0, .release);
                },
            }
            if (level > 0 and F.flush_entries) M.flush(e);
        }

        fn visit(root: u64, levels: u3, iova: u64, end: u64, pass: Pass) void {
            var at = iova;
            while (at < end) {
                var t = root;
                var level: u3 = levels - 1;
                const next: ?u64 = while (level > 0) : (level -= 1) {
                    const e = &M.entries(t)[index(at, level)];
                    const step = span(level);
                    if (e.* == 0) break (at / step + 1) * step;
                    if (!F.present(e.*) or F.leaf(e.*, level)) {
                        leafDone(e, level, pass);
                        break (at / step + 1) * step;
                    }
                    t = F.addr(e.*);
                } else null;
                if (next) |n| {
                    at = n;
                    continue;
                }
                const es = M.entries(t);
                const first = index(at, 0);
                var i = first;
                while (i < 512 and at < end) : ({
                    i += 1;
                    at += PAGE;
                }) leafDone(&es[i], 0, pass);
                flushSpan(es, first, i);
            }
        }

        /// The level of the leaf that maps `iova` (0 a 4 KiB page, 1 a
        /// 2 MiB one), null if nothing present does.
        pub fn leafLevel(root: u64, levels: u3, iova: u64) ?u3 {
            var t = root;
            var level: u3 = levels - 1;
            while (true) : (level -= 1) {
                const e = M.entries(t)[index(iova, level)];
                if (!F.present(e)) return null;
                if (level == 0 or F.leaf(e, level)) return level;
                t = F.addr(e);
            }
        }

        /// Every table below and including `table` (at `level`) freed,
        /// each page still mapped let go of. Once the device can no
        /// longer walk them.
        pub fn free(table: u64, level: u3) void {
            const es = M.entries(table);
            for (es) |e| {
                if (e == 0) continue;
                if (level == 0) {
                    M.release(F.addr(e), 1);
                } else if (!F.present(e) or F.leaf(e, level)) {
                    M.release(F.addr(e), LARGE_PAGES);
                } else free(F.addr(e), level - 1);
            }
            M.freeTable(table);
        }
    };
}
