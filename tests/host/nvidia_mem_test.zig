//! The driver's memory (`src/drivers/nvidia_mem.zig`, `nvidia_mmu.zig`)
//! against the card's model: the VRAM heap from GSP-RM's static
//! information and below what the boot reserved, page tables read back
//! as the MMU reads them for each page size mapped and unmapped, BAR 1's
//! windows under GSP-RM's root, GPU address spaces given to GSP-RM as
//! externally owned, an invalidation that never ends, and random
//! sequences that end with nothing held.

const std = @import("std");
const nv = @import("nvidia");
const rt = @import("nvidia_rm_test.zig");
const Model = @import("nvidia_model.zig").Model;
const mmu = nv.mmu;
const mem = nv.mem;
const regs = nv.regs;
const gsp = nv.gsp;
const uapi = @import("pcidev_uapi");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const gpa = std.testing.allocator;
const MiB = mem.MiB;

const Mem = mem.Memory(Model);

/// A booted card, its object layer, and the memory over them.
const Rig = struct {
    b: *rt.Booted,
    m: *Mem,

    fn init(cfg: ?*const fn (*Model) void) !Rig {
        const b = try rt.Booted.initWith(cfg);
        errdefer b.deinit();
        const m = try gpa.create(Mem);
        errdefer gpa.destroy(m);
        const md = b.m();
        try m.init(&b.d.x, &b.rm, &b.d.info.?, b.d.memLayout(md.vram.bar1_size));
        return .{ .b = b, .m = m };
    }

    fn model(r: *const Rig) *Model {
        return r.b.m();
    }

    /// Everything freed: nothing held on the driver's side or GSP-RM's,
    /// GSP-RM's BAR 1 tables as it made them, no rule broken.
    fn finish(r: *Rig) !void {
        try r.m.deinit();
        try expectEqual(@as(u32, 0), r.m.tablesHeld());
        try expectEqual(@as(u32, 0), r.m.windowsHeld());
        try expectEqual(@as(u32, 0), r.b.rm.held());
        try expectEqual(@as(usize, 0), r.model().rm.page_dirs.items.len);
        try expect(r.model().vram.bar1Clean());
        try noViolations(r.model());
    }

    fn deinit(r: *Rig) void {
        gpa.destroy(r.m);
        r.b.deinit();
    }
};

fn noViolations(m: *Model) !void {
    for (m.violations.items) |v| std.debug.print("violation: {s}\n", .{v});
    try expectEqual(@as(usize, 0), m.violations.items.len);
    try expectEqual(@as(u32, 0), m.persistent_writes);
}

test "nvidia mem: free ranges taken first fit, aligned, and given back joined" {
    var e: mem.Extents(8) = .{};
    try expect(e.add(0x10000, 0x50000));
    try expectEqual(@as(?u64, 0x10000), e.alloc(0x1000, 0x1000));
    // Aligned past the hole the first left.
    try expectEqual(@as(?u64, 0x20000), e.alloc(0x10000, 0x10000));
    try expectEqual(@as(usize, 2), e.n);
    try expectEqual(@as(?u64, null), e.alloc(0x40000, 0x1000));
    try expect(e.release(0x20000, 0x10000));
    try expect(!e.release(0x20000, 0x10000));
    try expect(e.release(0x10000, 0x1000));
    try expectEqual(@as(usize, 1), e.n);
    try expectEqual(@as(u64, 0), e.taken);
    try expectEqual(@as(?u64, 0x10000), e.alloc(0x40000, 0x1000));
    try expectEqual(@as(?u64, null), e.alloc(0, 0x1000));
}

test "nvidia mem: page entries in the version 3 format, as nouveau's gh100 writes them" {
    // VRAM, read-write: valid, aperture 0, PCF 0x10, the address.
    try expectEqual(@as(u64, 0x1234_5000 | (0x10 << 3) | 1), mmu.pte(.{ .vram = 0x1234_5000 }, .{}));
    // System memory, read-only, kind 6: aperture 2 (coherent), PCF 0x15.
    try expectEqual(@as(u64, 0x88_0000_0000 | (6 << 8) | (0x15 << 3) | (2 << 1) | 1), mmu.pte(.{ .sysmem = 0x88_0000_0000 }, .{ .writable = false, .kind = 6 }));
    // A table: aperture 1 (VRAM), PCF 2, never "a page".
    try expectEqual(@as(u64, 0x40_0000 | (2 << 3) | (1 << 1)), mmu.pde(0x40_0000));
    try expect(mmu.isTable(mmu.bigPde(0x40_0100)));
    try expectEqual(@as(u64, 0x40_0100), mmu.bigTableOf(mmu.bigPde(0x40_0100)));
    try expectEqual(@as(u64, 1), mmu.index(1 << 56, mmu.LEVELS[0]));
    try expectEqual(@as(u64, 0x1f), mmu.index(0x1f_0000, mmu.LPT));
}

fn split(m: *Model) void {
    m.vram.split = true;
}

fn toEnd(m: *Model) void {
    // Usable up to 16 MiB short of the end: the floor cuts it.
    m.vram.usable_top = (@as(u64, m.fb_mb) << 20) - 16 * MiB;
}

test "nvidia mem: the heap is GSP-RM's usable regions below what the boot reserved" {
    var r = try Rig.init(split);
    defer r.deinit();
    const md = r.model();
    const fb = @as(u64, md.fb_mb) << 20;
    // Region 0 (1 GiB) and region 2 (from 1088 MiB to 512 MiB short of
    // the end): the reserved hole and GSP-RM's region left out.
    try expectEqual(1024 * MiB + (fb - 512 * MiB - 1088 * MiB), r.m.heap.total);
    // Everything handed out lies in them.
    var blocks: std.ArrayList(mem.Block) = .empty;
    defer blocks.deinit(gpa);
    while (r.m.allocVram(64 * MiB, 2 * MiB)) |b| {
        try expect(b.addr % (2 * MiB) == 0);
        try expect(b.addr + b.size <= 1024 * MiB or b.addr >= 1088 * MiB);
        try expect(b.addr + b.size <= fb - 512 * MiB);
        try blocks.append(gpa, b);
    } else |e| try expectEqual(error.NoMemory, e);
    try expectError(error.BadArgument, r.m.allocVram(0, 4096));
    try expectError(error.BadArgument, r.m.allocVram(4096, 3));
    for (blocks.items) |b| try r.m.freeVram(b);
    try expectError(error.BadArgument, r.m.freeVram(blocks.items[0]));
    try expectEqual(@as(u64, 0), r.m.vram_taken);
    // Small blocks are whole pages.
    const small = try r.m.allocVram(100, 1);
    try expectEqual(@as(u64, 4096), small.size);
    try r.m.freeVram(small);
    try r.finish();
}

test "nvidia mem: a usable region reaching into the boot's reservation is cut at its floor" {
    var r = try Rig.init(toEnd);
    defer r.deinit();
    const s = r.b.d.sizes.?;
    const floor = gsp.wprFloor(s, r.b.d.image.?.image.len);
    try expect(floor > 0 and floor < s.fb_size - 16 * MiB);
    try expect(floor <= s.fb_size - s.heap_size - s.frts_offset_from_end);
    // The usable region ends at the floor; the pages of BAR 1's and
    // BAR 2's directories, inside it here, are left out (64 KiB each).
    try expectEqual(floor - 2 * 64 * 1024, r.m.heap.total);
    for (r.m.heap.free[0..r.m.heap.n]) |x| {
        try expect(x.hi <= floor);
        try expect(!(x.lo <= r.model().vram.bar1_pdb and r.model().vram.bar1_pdb < x.hi));
        try expect(!(x.lo <= r.model().vram.bar2_pdb and r.model().vram.bar2_pdb < x.hi));
    }
    try r.finish();
}

fn walkIn(r: *Rig, root: u64, va: u64) !?@import("nvidia_vram_model.zig").VramModel.Walked {
    return r.model().vram.walk(root, va);
}

test "nvidia mem: each page size mapped and unmapped, its entries as the MMU reads them" {
    var r = try Rig.init(null);
    defer r.deinit();
    const v = try r.m.newVaspace();
    // GSP-RM was given the root, two entries, in VRAM.
    const pd = r.model().rm.page_dirs.items[0];
    try expectEqual(v.space.root, pd.pdb);
    try expectEqual(mmu.ROOT_ENTRIES, pd.entries);
    const root = v.space.root;
    const vram = try r.m.allocVram(1024 * MiB, 512 * MiB);
    const cases = [_]struct { page: mmu.Page, va: u64, size: u64 }{
        .{ .page = .k4, .va = 0x1_0000_3000, .size = 5 * 4096 },
        .{ .page = .k64, .va = 0x2_0001_0000, .size = 3 * 64 * 1024 },
        .{ .page = .m2, .va = 0x3_0020_0000, .size = 2 * 2 * MiB },
        .{ .page = .m512, .va = 0x40_0000_0000, .size = 512 * MiB },
    };
    for (cases) |c| {
        try r.m.map(v, c.va, c.size, c.page, .{ .vram = vram.addr }, .{});
        var off: u64 = 0;
        while (off < c.size) : (off += c.page.bytes()) {
            const w = (try walkIn(&r, root, c.va + off)).?;
            try expectEqual(c.page, w.page);
            try expectEqual(mmu.pte(.{ .vram = vram.addr + off }, .{}), w.entry);
            const f = (try v.space.lookup(c.va + off)).?;
            try expectEqual(vram.addr + off, f.target.vram);
        }
        // Around it, nothing.
        try expect(try walkIn(&r, root, c.va + c.size) == null);
        if (c.va >= c.page.bytes()) try expect(try walkIn(&r, root, c.va - c.page.bytes()) == null);
        // Each map ends in an invalidation of this directory.
        const fl = r.model().vram.flushes.getLast();
        try expectEqual(root, fl.pdb);
        try expectEqual(regs.TLB_FLUSH_TRIGGER | regs.TLB_FLUSH_ALL_VA, fl.ctrl);
    }
    const tables = r.m.tablesHeld();
    for (cases) |c| {
        try r.m.unmap(v, c.va, c.size, c.page);
        var off: u64 = 0;
        while (off < c.size) : (off += c.page.bytes()) try expect(try walkIn(&r, root, c.va + off) == null);
    }
    // The tables emptied are gone: the root is left.
    try expect(tables > 1);
    try expectEqual(@as(u32, 1), r.m.tablesHeld());
    try expectEqual(@as(u64, 0), v.space.mapped);
    try expectError(error.NotMapped, r.m.unmap(v, 0x1_0000_3000, 4096, .k4));
    try r.m.freeVram(vram);
    try r.m.freeVaspace(v);
    try r.finish();
}

test "nvidia mem: small and big pages under one directory entry, and what each refuses" {
    var r = try Rig.init(null);
    defer r.deinit();
    const v = try r.m.newVaspace();
    const root = v.space.root;
    const vram = try r.m.allocVram(4 * MiB, 2 * MiB);
    const base: u64 = 0x10_0000_0000;
    // A big page at slot 1, a small one in slot 3.
    try r.m.map(v, base + 0x1_0000, 0x1_0000, .k64, .{ .vram = vram.addr }, .{});
    try r.m.map(v, base + 0x3_2000, 4096, .k4, .{ .sysmem = 0x77_0000_0000 }, .{ .writable = false });
    const w = (try walkIn(&r, root, base + 0x3_2000)).?;
    try expectEqual(mmu.Page.k4, w.page);
    try expectEqual(mmu.Aperture.sys_coherent, mmu.apertureOf(w.entry));
    try expectEqual((try walkIn(&r, root, base + 0x1_8000)).?.page, .k64);
    // Slot 3 of the big table sends the MMU to the small one, slot 5 not.
    try expect(try walkIn(&r, root, base + 0x3_3000) == null);
    try expect(try walkIn(&r, root, base + 0x5_0000) == null);
    // Overlaps refused, nothing changed.
    try expectError(error.Busy, r.m.map(v, base + 0x1_1000, 4096, .k4, .{ .vram = vram.addr }, .{}));
    try expectError(error.Busy, r.m.map(v, base + 0x3_0000, 0x1_0000, .k64, .{ .vram = vram.addr }, .{}));
    try expectError(error.Busy, r.m.map(v, base, 2 * MiB, .m2, .{ .vram = vram.addr }, .{}));
    try expectError(error.Busy, r.m.map(v, base + 0x3_2000, 4096, .k4, .{ .vram = vram.addr }, .{}));
    // A failure part-way leaves none of the map: two big pages, the
    // second onto slot 3.
    try expectError(error.Busy, r.m.map(v, base + 0x2_0000, 0x2_0000, .k64, .{ .vram = vram.addr }, .{}));
    try expect(try walkIn(&r, root, base + 0x2_0000) == null);
    // Arguments.
    try expectError(error.BadArgument, r.m.map(v, base + 0x1000, 0x1_0000, .k64, .{ .vram = vram.addr }, .{}));
    try expectError(error.BadArgument, r.m.map(v, base, 4096, .k4, .{ .vram = vram.addr + 1 }, .{}));
    try expectError(error.OutOfRange, r.m.map(v, mem.VA_LIMIT - 4096, 8192, .k4, .{ .vram = vram.addr }, .{}));
    // GSP-RM's memory, never.
    const gsp_mem = r.model().vram.gsp_lo;
    try expectError(error.BadArgument, r.m.map(v, base + 4 * MiB, 2 * MiB, .m2, .{ .vram = gsp_mem }, .{}));
    try expectError(error.BadArgument, r.m.mapBar1(.{ .addr = gsp_mem, .size = 4096 }, true));
    // The small page gone: slot 3 says "no small page" again.
    try r.m.unmap(v, base + 0x3_2000, 4096, .k4);
    try expect(try walkIn(&r, root, base + 0x3_0000) == null);
    try r.m.map(v, base + 0x3_0000, 0x1_0000, .k64, .{ .vram = vram.addr }, .{});
    try r.m.unmap(v, base + 0x3_0000, 0x1_0000, .k64);
    try r.m.unmap(v, base + 0x1_0000, 0x1_0000, .k64);
    try expectEqual(@as(u32, 1), r.m.tablesHeld());
    try r.m.freeVram(vram);
    try r.finish();
}

test "nvidia mem: BAR 1 windows under GSP-RM's root, handed to the kernel as buffers of the BAR" {
    var r = try Rig.init(null);
    defer r.deinit();
    const md = r.model();
    const a = try r.m.allocVram(1 * MiB, 64 * 1024);
    const b = try r.m.allocVram(12 * 1024, 4096);
    const wa = try r.m.mapBar1(a, true);
    const wb = try r.m.mapBar1(b, false);
    try expectEqual(mmu.Page.k64, wa.page);
    try expectEqual(mmu.Page.k4, wb.page);
    try expect(wa.offset + wa.size <= wb.offset or wb.offset + wb.size <= wa.offset);
    // The MMU reads them from GSP-RM's root.
    const w = (try md.vram.walk(md.vram.bar1_pdb, wa.offset + 0x2_0000)).?;
    try expectEqual(mmu.pte(.{ .vram = a.addr + 0x2_0000 }, .{}), w.entry);
    const w2 = (try md.vram.walk(md.vram.bar1_pdb, wb.offset + 8192)).?;
    try expectEqual(mmu.pte(.{ .vram = b.addr + 8192 }, .{ .writable = false }), w2.entry);
    // Through GSP-RM's own directory, not a new one beside it.
    try expectEqual(mmu.pde(md.vram.bar1_pde3), md.vram.get64(md.vram.bar1_pdb));
    // The hub's TLB, every directory.
    const fl = md.vram.flushes.getLast();
    try expectEqual(md.vram.bar1_pdb, fl.pdb);
    try expectEqual(regs.TLB_FLUSH_TRIGGER | regs.TLB_FLUSH_ALL_VA | regs.TLB_FLUSH_HUB_ONLY | regs.TLB_FLUSH_ALL_PDB, fl.ctrl);
    // As the kernel takes them.
    const buf = mem.barBuffer(uapi.DrmBarBuffer, wa, 7);
    try expect(uapi.drmBarValid(&buf, md.vram.bar1_size));
    try expectEqual(@as(u32, 1), buf.bar);
    // VRAM a window maps is not freed under it.
    try expectError(error.Busy, r.m.freeVram(a));
    try r.m.unmapBar1(wa);
    try expect(try md.vram.walk(md.vram.bar1_pdb, wa.offset) == null);
    try expectError(error.NotMapped, r.m.unmapBar1(wa));
    try r.m.freeVram(a);
    // BAR 1 full.
    const big = try r.m.allocVram(md.vram.bar1_size, 64 * 1024);
    try expectError(error.NoMemory, r.m.mapBar1(big, true));
    try r.m.freeVram(big);
    // The driver's end takes the rest down.
    try r.finish();
}

fn emptyRoot(m: *Model) void {
    m.vram.bar1_root = .empty;
}

fn noRoot(m: *Model) void {
    m.vram.bar1_root = .none;
}

test "nvidia mem: BAR 1 over an empty root, and without one" {
    {
        var r = try Rig.init(emptyRoot);
        defer r.deinit();
        const a = try r.m.allocVram(2 * MiB, 2 * MiB);
        const w = try r.m.mapBar1(a, true);
        try expect((try r.model().vram.walk(r.model().vram.bar1_pdb, w.offset)) != null);
        try r.finish();
    }
    {
        var r = try Rig.init(noRoot);
        defer r.deinit();
        const a = try r.m.allocVram(4096, 4096);
        try expectError(error.NoRoom, r.m.mapBar1(a, true));
        try r.finish();
    }
}

fn stuck(m: *Model) void {
    m.vram.flush_stuck = true;
}

test "nvidia mem: an invalidation that never ends fails the map in its time, and nothing is left" {
    var r = try Rig.init(stuck);
    defer r.deinit();
    const v = try r.m.newVaspace();
    const a = try r.m.allocVram(64 * 1024, 64 * 1024);
    const t0 = r.model().now;
    try expectError(error.Timeout, r.m.map(v, 0x1000_0000, 64 * 1024, .k64, .{ .vram = a.addr }, .{}));
    const took = r.model().now - t0;
    try expect(took >= mem.FLUSH_TIMEOUT_US and took < 2 * mem.FLUSH_TIMEOUT_US);
    try expect(try walkIn(&r, v.space.root, 0x1000_0000) == null);
    // The card not asked again.
    const n = r.model().vram.flushes.items.len;
    try expectError(error.Timeout, r.m.mapBar1(a, true));
    try expectEqual(n, r.model().vram.flushes.items.len);
    try r.m.freeVram(a);
    try expectError(error.Timeout, r.m.deinit());
    try expectEqual(@as(u32, 0), r.m.tablesHeld());
    try expectEqual(@as(u32, 0), r.b.rm.held());
    try noViolations(r.model());
}

test "nvidia mem: an address space GSP-RM does not answer for" {
    var r = try Rig.init(null);
    defer r.deinit();
    r.model().rm.mute = nv.rm.FN_GSP_RM_CONTROL;
    try expectError(error.Timeout, r.m.newVaspace());
    r.model().rm.mute = null;
    try expectEqual(@as(u32, 0), r.m.tablesHeld());
    const v = try r.m.newVaspace();
    try r.m.freeVaspace(v);
    try r.finish();
}

const Held = struct {
    block: ?mem.Block = null,
    window: ?mem.Window = null,
};

const Mapping = struct { va: u64, size: u64, page: mmu.Page, target: mmu.Target };

test "nvidia mem: random allocations, windows, address spaces and maps end with nothing held" {
    // One seed frees everything by hand, the other leaves it to the end.
    try randomRun(0x6b20, true);
    try randomRun(0x6b21, false);
}

fn randomRun(seed: u64, by_hand: bool) !void {
    var r = try Rig.init(null);
    defer r.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    var mapped: u32 = 0;
    var windows: u32 = 0;
    const rand = prng.random();
    var blocks: [16]Held = @splat(.{});
    var spaces: [3]?*Mem.Vaspace = @splat(null);
    var maps: [3]std.ArrayList(Mapping) = @splat(.empty);
    defer for (&maps) |*l| l.deinit(gpa);
    const sizes = [_]mmu.Page{ .k4, .k64, .m2 };
    var step: u32 = 0;
    while (step < 1500) : (step += 1) {
        switch (rand.uintLessThan(u8, 6)) {
            0 => {
                const h = &blocks[rand.uintLessThan(usize, blocks.len)];
                if (h.block) |b| {
                    if (h.window) |w| {
                        try r.m.unmapBar1(w);
                        h.window = null;
                    }
                    try r.m.freeVram(b);
                    h.block = null;
                } else {
                    const len = (rand.uintLessThan(u64, 64) + 1) * 64 * 1024;
                    h.block = try r.m.allocVram(len, 64 * 1024);
                }
            },
            1 => {
                const h = &blocks[rand.uintLessThan(usize, blocks.len)];
                if (h.block) |b| {
                    if (h.window) |w| {
                        try r.m.unmapBar1(w);
                        h.window = null;
                    } else {
                        h.window = try r.m.mapBar1(b, rand.boolean());
                        windows += 1;
                    }
                }
            },
            2 => {
                const i = rand.uintLessThan(usize, spaces.len);
                if (spaces[i]) |v| {
                    try r.m.freeVaspace(v);
                    spaces[i] = null;
                    maps[i].clearRetainingCapacity();
                } else spaces[i] = try r.m.newVaspace();
            },
            else => {
                const i = rand.uintLessThan(usize, spaces.len);
                const v = spaces[i] orelse continue;
                if (maps[i].items.len > 0 and rand.boolean()) {
                    const k = rand.uintLessThan(usize, maps[i].items.len);
                    const mp = maps[i].swapRemove(k);
                    try r.m.unmap(v, mp.va, mp.size, mp.page);
                    try expect(try walkIn(&r, v.space.root, mp.va) == null);
                } else {
                    const page = sizes[rand.uintLessThan(usize, sizes.len)];
                    const n = rand.uintLessThan(u64, 4) + 1;
                    // Inside 64 MiB at a few places, so tables are shared.
                    const region = rand.uintLessThan(u64, 3) * (1 << 40);
                    const va = region + rand.uintLessThan(u64, (64 * MiB) / page.bytes() - n) * page.bytes();
                    const target: mmu.Target = if (rand.boolean()) .{ .vram = 512 * MiB } else .{ .sysmem = 0x50_0000_0000 };
                    if (r.m.map(v, va, n * page.bytes(), page, target, .{})) |_| {
                        try maps[i].append(gpa, .{ .va = va, .size = n * page.bytes(), .page = page, .target = target });
                        mapped += 1;
                    } else |e| try expectEqual(error.Busy, e);
                }
            },
        }
        if (step % 100 == 0) {
            // Every mapping reads back as made.
            for (spaces, 0..) |sv, i| if (sv) |v| for (maps[i].items) |mp| {
                const w = (try walkIn(&r, v.space.root, mp.va + mp.size - mp.page.bytes())).?;
                try expectEqual(mp.page, w.page);
                try expectEqual(mmu.pte(mp.target.plus(mp.size - mp.page.bytes()), .{}), w.entry);
            };
            try noViolations(r.model());
        }
    }
    try expect(mapped > 100 and windows > 20);
    if (by_hand) {
        for (&spaces, 0..) |*sv, i| if (sv.*) |v| {
            for (maps[i].items) |mp| try r.m.unmap(v, mp.va, mp.size, mp.page);
            try expectEqual(@as(u64, 0), v.space.mapped);
            try r.m.freeVaspace(v);
            sv.* = null;
        };
        for (&blocks) |*h| if (h.block) |b| {
            if (h.window) |w| try r.m.unmapBar1(w);
            try r.m.freeVram(b);
            h.* = .{};
        };
        try expectEqual(@as(u64, 0), r.m.vram_taken);
    }
    try r.finish();
}

test "nvidia mem: as many windows as the kernel's node holds buffers" {
    try expectEqual(uapi.DRM_BUFFERS, mem.MAX_WINDOWS);
}

test "nvidia mem: the window and the TLB invalidation on the write list" {
    const io = nv.io;
    var v: io.Vram = .{};
    v.ranges[0] = .{ .lo = 0x100_0000, .hi = 0x120_0000 };
    v.n = 1;
    // The window only where it overlaps VRAM given, in its 23 bits.
    try expectEqual(@as(?bool, true), io.allowedVram(&v, regs.PRAMIN_WINDOW, 0x100));
    try expectEqual(@as(?bool, true), io.allowedVram(&v, regs.PRAMIN_WINDOW, 0xf1));
    try expectEqual(@as(?bool, false), io.allowedVram(&v, regs.PRAMIN_WINDOW, 0x120));
    try expectEqual(@as(?bool, false), io.allowedVram(&v, regs.PRAMIN_WINDOW, 1 << 23));
    // Its words only inside it, and none before the window is set.
    try expectEqual(@as(?bool, false), io.allowedVram(&v, regs.PRAMIN, 0));
    v.window = 0x0f0_0000;
    try expectEqual(@as(?bool, false), io.allowedVram(&v, regs.PRAMIN + 0xffffc, 0));
    v.window = 0x110_0000;
    try expectEqual(@as(?bool, true), io.allowedVram(&v, regs.PRAMIN + 0xffffc, 0));
    v.window = 0x118_0000;
    try expectEqual(@as(?bool, false), io.allowedVram(&v, regs.PRAMIN + 0x80000, 0));
    // The invalidation: its trigger, its scope and acknowledgement bits.
    try expectEqual(@as(?bool, true), io.allowedVram(&v, regs.TLB_FLUSH_CTRL, regs.TLB_FLUSH_TRIGGER | 7 | regs.TLB_FLUSH_ACK_MASK));
    try expectEqual(@as(?bool, false), io.allowedVram(&v, regs.TLB_FLUSH_CTRL, 1));
    try expectEqual(@as(?bool, false), io.allowedVram(&v, regs.TLB_FLUSH_CTRL, regs.TLB_FLUSH_TRIGGER | 1 << 10));
    try expectEqual(@as(?bool, false), io.allowedVram(&v, regs.TLB_FLUSH_PDB_HI, 0x100));
    // Anything else is the boot's list's.
    try expectEqual(@as(?bool, null), io.allowedVram(&v, regs.GSP_OS, 0));
}

test "nvidia mem: the channels' interface over it: VRAM cleared through its BAR 1 view, DMA memory kept, maps split as unmapped" {
    var r = try Rig.init(null);
    defer r.deinit();
    const bar1 = try gpa.alloc(u8, @intCast(r.model().vram.bar1_size));
    defer gpa.free(bar1);
    @memset(bar1, 0xa5);
    r.m.bar1_cpu = bar1;
    const i = r.m.memif();
    // A block with a view: cleared, its window where the view says.
    const v = try i.allocVram(128 << 10, 64 << 10, true);
    try expect(v.cpu != null and v.bar1 != null);
    try expectEqual(@as(u64, 128 << 10), v.size);
    try expect(std.mem.allEqual(u8, v.cpu.?, 0));
    try expectEqual(@intFromPtr(bar1.ptr) + v.bar1.?, @intFromPtr(v.cpu.?.ptr));
    try expectEqual(@as(u32, 1), r.m.windowsHeld());
    // A block without one: cleared all the same (through a window that
    // is gone again), as instance blocks and context buffers must be.
    const plain = try i.allocVram(4096, 4096, false);
    try expect(plain.cpu == null);
    try expectEqual(@as(u32, 1), r.m.windowsHeld());
    {
        const w = try r.m.mapBar1(.{ .addr = plain.offset, .size = plain.size }, false);
        try expect(std.mem.allEqual(u8, bar1[@intCast(w.offset)..][0..4096], 0));
        try r.m.unmapBar1(w);
    }
    // Without BAR 1's view it is cleared through BAR 0's window.
    r.m.bar1_cpu = null;
    const slow = try i.allocVram(4096, 4096, false);
    r.m.bar1_cpu = bar1;
    try expectEqual(@as(u64, 0), try r.m.read64(slow.offset + 4088));
    i.freeVram(slow);
    // DMA memory: whole powers of two, the same given again once back.
    const s = try i.allocSys(5000);
    try expectEqual(@as(usize, 8192), s.mem.len);
    s.mem[0] = 1;
    i.freeSys(s);
    const s2 = try i.allocSys(8192);
    try expectEqual(s.iova, s2.iova);
    try expectEqual(@as(u8, 0), s2.mem[0]);
    try expectEqual(@as(u32, 1), r.m.sysHeld());
    // An address space: 64 KiB pages where they fit, privileged and
    // read-only as asked, kinds past the entry's refused.
    const vas = try i.newVaSpace();
    const va: u64 = 1 << 33;
    try i.map(vas, va, .{ .vram = v.offset }, 128 << 10, .{ .priv = true, .read_only = true });
    const sp = &r.m.vaspaces[0].space;
    const f = (try sp.lookup(va)).?;
    try expectEqual(mmu.Page.k64, f.page);
    try expect(f.priv and !f.writable);
    try expectError(error.BadRange, i.map(vas, va + (1 << 20), .{ .vram = v.offset }, 4096, .{ .kind = 16 }));
    try i.map(vas, va + (1 << 20), .{ .sys = s2.iova }, 8192, .{});
    try expectEqual(mmu.Page.k4, (try sp.lookup(va + (1 << 20))).?.page);
    // System memory stays in 4 KiB pages where 64 KiB ones would fit.
    const big = try i.allocSys(64 << 10);
    if (big.iova % (64 << 10) == 0) {
        try i.map(vas, va + (4 << 20), .{ .sys = big.iova }, 64 << 10, .{});
        try expectEqual(mmu.Page.k4, (try sp.lookup(va + (4 << 20))).?.page);
        i.unmap(vas, va + (4 << 20), 64 << 10);
    }
    i.freeSys(big);
    // An unmap of 4 KiB in the middle of a 64 KiB page: the rest stays,
    // in small pages, privileged still.
    i.unmap(vas, va + 0x3000, 0x1000);
    try expect(try sp.lookup(va + 0x3000) == null);
    const left = (try sp.lookup(va + 0x2000)).?;
    try expectEqual(mmu.Page.k4, left.page);
    try expectEqual(v.offset + 0x2000, left.target.vram);
    try expect(left.priv);
    try expectEqual(mmu.Page.k64, (try sp.lookup(va + 0x10000)).?.page);
    // The whole range, holes and all.
    i.unmap(vas, va, 2 << 20);
    try expect(try sp.lookup(va + 0x10000) == null);
    try expect(try sp.lookup(va + (1 << 20)) == null);
    try expectEqual(@as(u64, 0), sp.mapped);
    // Sparse ranges are refused, for now.
    try expectError(error.Refused, i.sparse(vas, va, 1 << 20, true));
    i.freeVaSpace(vas);
    i.freeSys(s2);
    i.freeVram(v);
    i.freeVram(plain);
    try expectEqual(@as(u32, 0), r.m.windowsHeld());
    try expectEqual(@as(u64, 0), r.m.vram_taken);
    try expectEqual(@as(u32, 0), r.m.sysHeld());
    try r.finish();
}

// The version 3 page tables as NVIDIA's `gh100/dev_mmu.h` and nova-core's
// `mm/pagetable/ver3.rs` lay them out, in numbers written here and not
// taken from the driver: an address is split 56 | 55:47 | 46:38 | 37:29 |
// 28:21 | 20:12 (| 20:16 for a big page); a directory entry is 8 bytes
// with "is a page" in bit 0, its aperture in 2:1 (1: VRAM), its
// classification in 5:3 and its table's address in 51:12; a dual entry is
// 16 bytes, the big pages' table in its low half (address in 51:8), the
// small pages' in its high half (address in 51:12 of that half); a page's
// entry has "valid" in bit 0, its aperture in 2:1 (0: VRAM, 2: coherent
// system memory), its classification in 7:3, its kind in 11:8 and its
// address in 51:12.
const Ref = struct {
    const PDE_ADDR: u64 = 0x000f_ffff_ffff_f000;
    const PDE_BIG_ADDR: u64 = 0x000f_ffff_ffff_ff00;

    /// The table a directory entry names: VRAM, cached, no ATS
    /// (`VALID_CACHED_ATS_NOT_ALLOWED`, 2).
    fn table(e: u64) !u64 {
        try expectEqual(@as(u64, 0), e & 1);
        try expectEqual(@as(u64, 1), (e >> 1) & 3);
        try expectEqual(@as(u64, 2), (e >> 3) & 7);
        try expectEqual(@as(u64, 0), e & ~(PDE_ADDR | 0x3f));
        return e & PDE_ADDR;
    }

    /// The dual entry for `va` under `root`: its low and high halves.
    fn dual(r: *Rig, root: u64, va: u64) ![2]u64 {
        const vm = &r.model().vram;
        var t = root;
        t = try table(vm.get64(t + ((va >> 56) & 1) * 8));
        t = try table(vm.get64(t + ((va >> 47) & 0x1ff) * 8));
        t = try table(vm.get64(t + ((va >> 38) & 0x1ff) * 8));
        t = try table(vm.get64(t + ((va >> 29) & 0x1ff) * 8));
        const at = t + ((va >> 21) & 0xff) * 16;
        return .{ vm.get64(at), vm.get64(at + 8) };
    }
};

test "nvidia mem: a walk with the reference's numbers finds what was mapped, bit for bit" {
    var r = try Rig.init(null);
    defer r.deinit();
    const v = try r.m.newVaspace();
    const root = v.space.root;
    const vm = &r.model().vram;
    // A 64 KiB page of VRAM, read-write: in the big pages' table.
    const a = try r.m.allocVram(64 << 10, 64 << 10);
    const big_va: u64 = 0x2345_6789_0000;
    try r.m.map(v, big_va, 64 << 10, .k64, .{ .vram = a.addr }, .{});
    {
        const d = try Ref.dual(&r, root, big_va);
        try expectEqual(@as(u64, 0), d[1]);
        try expectEqual(@as(u64, 0), d[0] & 1);
        try expectEqual(@as(u64, 1), (d[0] >> 1) & 3);
        try expectEqual(@as(u64, 2), (d[0] >> 3) & 7);
        const lpt = d[0] & Ref.PDE_BIG_ADDR;
        // Valid, VRAM (0), regular read-write, atomic, cached, access
        // counting off (0x10), kind 0, the address.
        try expectEqual(@as(u64, 1 | (0 << 1) | (0x10 << 3)) | a.addr, vm.get64(lpt + ((big_va >> 16) & 0x1f) * 8));
        // Every other big page under it: "no small page here" (3).
        try expectEqual(@as(u64, 3 << 3), vm.get64(lpt + (((big_va >> 16) & 0x1f) ^ 1) * 8));
    }
    // A 4 KiB page of system memory, read-only, privileged, kind 5: in
    // the small pages' table.
    const small_va: u64 = 0x0123_4567_8000;
    const bus: u64 = 0x1_2345_6000;
    try r.m.map(v, small_va, 4096, .k4, .{ .sysmem = bus }, .{ .writable = false, .priv = true, .kind = 5 });
    {
        const d = try Ref.dual(&r, root, small_va);
        try expectEqual(@as(u64, 0), d[0]);
        const spt = try Ref.table(d[1]);
        // Coherent system memory (2), privileged read-only, atomic,
        // uncached, access counting off (0x17), kind 5.
        try expectEqual(@as(u64, 1 | (2 << 1) | (0x17 << 3) | (5 << 8)) | bus, vm.get64(spt + ((small_va >> 12) & 0x1ff) * 8));
    }
    // A 2 MiB page of VRAM, privileged: the dual entry's low half is the
    // page (0x12).
    const huge = try r.m.allocVram(2 * MiB, 2 * MiB);
    const huge_va: u64 = 0x7000_0020_0000;
    try r.m.map(v, huge_va, 2 * MiB, .m2, .{ .vram = huge.addr }, .{ .priv = true });
    {
        const d = try Ref.dual(&r, root, huge_va);
        try expectEqual(@as(u64, 1 | (0x12 << 3)) | huge.addr, d[0]);
        try expectEqual(@as(u64, 0), d[1]);
    }
    // The driver's own walk agrees.
    try expectEqual(mmu.Page.k64, (try v.space.lookup(big_va)).?.page);
    try expectEqual(bus, (try v.space.lookup(small_va)).?.target.sysmem);
    try r.m.unmap(v, big_va, 64 << 10, .k64);
    try r.m.unmap(v, small_va, 4096, .k4);
    try r.m.unmap(v, huge_va, 2 * MiB, .m2);
    try r.m.freeVaspace(v);
    try r.m.freeVram(a);
    try r.m.freeVram(huge);
    try r.finish();
}

test "nvidia mem: an unmap invalidates the TLB once, and steps over what is not mapped" {
    var r = try Rig.init(null);
    defer r.deinit();
    const i = r.m.memif();
    const vas = try i.newVaSpace();
    const sp = &r.m.vaspaces[0].space;
    const a = try i.allocVram(128 << 10, 64 << 10, false);
    const s = try i.allocSys(8192);
    const va: u64 = 1 << 33;
    try i.map(vas, va, .{ .vram = a.offset }, 128 << 10, .{});
    try i.map(vas, va + (1 << 20), .{ .sys = s.iova }, 8192, .{});
    try i.map(vas, va + (1 << 30), .{ .sys = s.iova }, 4096, .{});
    // 34 pages in three places, a 64 KiB page cut in the middle: one
    // invalidation.
    const n = r.model().vram.flushes.items.len;
    i.unmap(vas, va + 0x1000, (1 << 31));
    try expectEqual(n + 1, r.model().vram.flushes.items.len);
    try expectEqual(mmu.Page.k4, (try sp.lookup(va)).?.page);
    try expect(try sp.lookup(va + 0x1000) == null);
    try expect(try sp.lookup(va + (1 << 30)) == null);
    try expectEqual(@as(u64, 4096), sp.mapped);
    // Nothing mapped in the range: no invalidation at all, and the whole
    // address space walked in a few steps (page by page it would be
    // 2^35 of them).
    i.unmap(vas, 1 << 40, (1 << 47) - (1 << 40));
    try expectEqual(n + 1, r.model().vram.flushes.items.len);
    // A range past the address space's end or not of pages: nothing.
    i.unmap(vas, 0xffff_ffff_ffff_f000, 0xffff_ffff_ffff_f000);
    i.unmap(vas, va + 1, 4096);
    i.unmap(vas, 0, std.math.maxInt(u64) & ~@as(u64, 4095));
    try expectEqual(@as(u64, 0), sp.mapped);
    try expect(!i.quarantined());
    i.freeVaSpace(vas);
    i.freeSys(s);
    i.freeVram(a);
    try r.finish();
}

test "nvidia mem: after an invalidation that never ends nothing given back is handed out again" {
    var r = try Rig.init(null);
    defer r.deinit();
    const i = r.m.memif();
    const vas = try i.newVaSpace();
    const a = try i.allocVram(64 << 10, 64 << 10, false);
    const s = try i.allocSys(4096);
    const va: u64 = 1 << 33;
    try i.map(vas, va, .{ .vram = a.offset }, 64 << 10, .{});
    try i.map(vas, va + (1 << 30), .{ .sys = s.iova }, 4096, .{});
    try expect(!i.quarantined());
    const taken = r.m.table_taken.count();
    // The card stops answering its invalidations: the entries are taken
    // out, but it may still hold them.
    r.model().vram.flush_stuck = true;
    i.unmap(vas, va, 64 << 10);
    try expect(i.quarantined());
    try expect(r.m.stuck);
    // The tables the unmap emptied are not ours to walk any more, and are
    // never made again.
    try expect(r.m.n_limbo > 0);
    try expectEqual(taken, r.m.table_taken.count());
    // The VRAM and the DMA memory given back stay out of use: the next
    // ask of the same size gets other memory.
    i.freeVram(a);
    try expectEqual(@as(u64, 64 << 10), r.m.quarantined_vram);
    const b = try i.allocVram(64 << 10, 64 << 10, false);
    try expect(b.offset != a.offset);
    i.freeSys(s);
    try expectEqual(@as(u32, 1), r.m.quarantined_sys);
    const s2 = try i.allocSys(4096);
    try expect(s2.iova != s.iova);
    // Nothing more is mapped on such a card.
    try expectError(error.Refused, i.map(vas, va, .{ .vram = b.offset }, 64 << 10, .{}));
    i.freeVaSpace(vas);
    try expect(r.m.table_taken.count() >= taken);
    try expectError(error.Timeout, r.m.deinit());
    try noViolations(r.model());
}

test "nvidia mem: an address space GSP-RM does not free keeps its tables, and quarantines what follows" {
    var r = try Rig.init(null);
    defer r.deinit();
    const v = try r.m.newVaspace();
    const a = try r.m.allocVram(64 << 10, 64 << 10);
    try r.m.map(v, 1 << 33, 64 << 10, .k64, .{ .vram = a.addr }, .{});
    const held = r.m.tablesHeld();
    try expect(held > 1);
    r.model().rm.mute = nv.rm.FN_FREE;
    try expectError(error.Timeout, r.m.freeVaspace(v));
    r.model().rm.mute = null;
    try expect(r.m.lost);
    // Its tables as they were (the card may still walk them), the VRAM it
    // mapped out of the heap for good.
    try expectEqual(held, r.m.tablesHeld());
    try expectEqual(held, r.m.quarantined_tables);
    try expect((try walkIn(&r, v.space.root, 1 << 33)) != null);
    try r.m.freeVram(a);
    try expectEqual(@as(u64, 64 << 10), r.m.quarantined_vram);
    const b = try r.m.allocVram(64 << 10, 64 << 10);
    try expect(b.addr != a.addr);
    try noViolations(r.model());
}

test "nvidia mem: one address space takes at most half the page tables" {
    var r = try Rig.init(null);
    defer r.deinit();
    const i = r.m.memif();
    const one = try i.newVaSpace();
    const two = try i.newVaSpace();
    const s = try i.allocSys(4096);
    try i.map(one, 1 << 33, .{ .sys = s.iova }, 4096, .{});
    const mine = r.m.vaspaces[0].tables;
    try expectEqual(@as(u32, 5), mine);
    // As if it held all but one of its share: a mapping that needs more
    // tables is refused whole, and leaves none behind.
    r.m.vaspaces[0].tables = mem.MAX_SPACE_TABLES - 1;
    const held = r.m.tablesHeld();
    try expectError(error.OutOfMemory, i.map(one, 1 << 40, .{ .sys = s.iova }, 4096, .{}));
    try expectEqual(held, r.m.tablesHeld());
    try expectEqual(@as(u32, mem.MAX_SPACE_TABLES - 1), r.m.vaspaces[0].tables);
    // Where its tables are there already it still maps; and the other
    // address space is not held back.
    try i.map(one, (1 << 33) + 0x1000, .{ .sys = s.iova }, 4096, .{});
    try i.map(two, 1 << 40, .{ .sys = s.iova }, 4096, .{});
    r.m.vaspaces[0].tables = mine;
    i.freeVaSpace(one);
    i.freeVaSpace(two);
    i.freeSys(s);
    try r.finish();
}
