//! A stand-in for the GB20x driver's memory part (`nvidia_memif.zig`'s
//! interface) in the host tests: VRAM a byte array given out first fit,
//! every piece with a CPU view; DMA memory from the card's model; an
//! address space a client, device, subdevice and `FERMI_VASPACE_A` made
//! through the RM layer as the memory part makes them, its mappings a
//! list. What the model's engine reads and writes at an address of an
//! address space is found here (`resolve`). Everything given out is
//! counted, so a test sees that nothing is left behind.

const std = @import("std");
const nv = @import("nvidia");
const memory = nv.memif;
const rm = nv.rm;
const Model = @import("nvidia_model.zig").Model;

pub const Bus = Model;

const cm = @import("nvidia_chan_model.zig");
pub const Mapping = cm.Mapping;
const Piece = struct { offset: u64, size: u64 };

pub const Stub = struct {
    gpa: std.mem.Allocator,
    m: *Model,
    rm: *rm.Rm(Bus),
    vram: []u8,
    pieces: std.ArrayList(Piece) = .empty,
    sys: std.ArrayList(memory.Sys) = .empty,
    spaces: std.ArrayList(memory.VaSpace) = .empty,
    maps: std.ArrayList(Mapping) = .empty,
    /// Where BAR 1's window starts in the card's memory view (a test's
    /// number, not the card's).
    bar1_base: u64 = 0x1_0000_0000,

    // Knobs.
    /// VRAM allocations left before one fails (null: no limit).
    vram_budget: ?u32 = null,
    /// Maps left before one fails.
    map_budget: ?u32 = null,
    /// A map at this address fails.
    map_fail_va: ?u64 = null,
    /// Unmaps that fail from now on: the range stays mapped and the stub
    /// quarantines itself, as the memory part does.
    unmap_fails: bool = false,

    /// `quarantine` was said: what is given back is kept (counted in
    /// `kept`), never given out again.
    lost: bool = false,
    kept: usize = 0,

    pub fn init(gpa: std.mem.Allocator, m: *Model, r: *rm.Rm(Bus), vram_size: usize) !Stub {
        const v = try gpa.alloc(u8, vram_size);
        @memset(v, 0);
        return .{ .gpa = gpa, .m = m, .rm = r, .vram = v };
    }

    pub fn deinit(s: *Stub) void {
        s.gpa.free(s.vram);
        s.pieces.deinit(s.gpa);
        s.sys.deinit(s.gpa);
        s.spaces.deinit(s.gpa);
        s.maps.deinit(s.gpa);
    }

    pub fn mem(s: *Stub) memory.Mem {
        return .{ .ctx = s, .vt = &vtable };
    }

    /// What the channels' model reads memory through.
    pub fn view(s: *Stub) cm.View {
        return .{ .ctx = s, .vramAt = viewVram, .mappingAt = viewMapping, .resolve = viewResolve };
    }

    fn viewVram(ctx: *anyopaque, offset: u64, len: usize) ?[]u8 {
        return self(ctx).vramAt(offset, len);
    }
    fn viewMapping(ctx: *anyopaque, client: u32, va: u64) ?Mapping {
        return self(ctx).mappingAt(client, va);
    }
    fn viewResolve(ctx: *anyopaque, client: u32, va: u64, len: usize) ?[]u8 {
        return self(ctx).resolve(client, va, len);
    }

    /// What is held: VRAM pieces, DMA pieces, address spaces, mappings.
    pub fn held(s: *const Stub) usize {
        return s.pieces.items.len + s.sys.items.len + s.spaces.items.len + s.maps.items.len;
    }

    /// `len` bytes at `va` of the address space of `client`, as the card
    /// reaches them: null if not mapped as one piece.
    pub fn resolve(s: *Stub, client: u32, va: u64, len: usize) ?[]u8 {
        for (s.maps.items) |mp| {
            if (mp.client != client or va < mp.va or va + len > mp.va + mp.size) continue;
            const off = va - mp.va;
            return switch (mp.target) {
                .vram => |o| if (o + off + len <= s.vram.len) s.vram[@intCast(o + off)..][0..len] else null,
                .sys => |iova| s.m.dmaAt(iova + off, len),
            };
        }
        return null;
    }

    /// `len` bytes of VRAM at `offset`.
    pub fn vramAt(s: *Stub, offset: u64, len: usize) ?[]u8 {
        if (offset + len > s.vram.len) return null;
        return s.vram[@intCast(offset)..][0..len];
    }

    /// The mapping at `va` of `client`'s address space.
    pub fn mappingAt(s: *Stub, client: u32, va: u64) ?Mapping {
        for (s.maps.items) |mp| if (mp.client == client and va >= mp.va and va < mp.va + mp.size) return mp;
        return null;
    }

    const vtable: memory.Mem.VTable = .{
        .allocVram = allocVram,
        .freeVram = freeVram,
        .allocSys = allocSys,
        .freeSys = freeSys,
        .newVaSpace = newVaSpace,
        .freeVaSpace = freeVaSpace,
        .map = map,
        .unmap = unmap,
        .sparse = sparse,
        .quarantine = quarantine,
        .quarantined = quarantined,
    };

    fn self(ctx: *anyopaque) *Stub {
        return @ptrCast(@alignCast(ctx));
    }

    fn allocVram(ctx: *anyopaque, size: u64, alignment: u64, cpu_view: bool) memory.Error!memory.Vram {
        const s = self(ctx);
        if (s.vram_budget) |*b| {
            if (b.* == 0) return error.OutOfMemory;
            b.* -= 1;
        }
        if (size == 0) return error.BadRange;
        const a = @max(alignment, memory.PAGE);
        const sz = std.mem.alignForward(u64, size, memory.PAGE);
        var at: u64 = a; // offset 0 never given out
        while (at + sz <= s.vram.len) {
            var clash: ?Piece = null;
            for (s.pieces.items) |p| if (at < p.offset + p.size and p.offset < at + sz) {
                clash = p;
                break;
            };
            if (clash) |p| {
                at = std.mem.alignForward(u64, p.offset + p.size, a);
                continue;
            }
            s.pieces.append(s.gpa, .{ .offset = at, .size = sz }) catch return error.OutOfMemory;
            const bytes = s.vram[@intCast(at)..][0..@intCast(sz)];
            @memset(bytes, 0);
            return .{ .offset = at, .size = sz, .cpu = if (cpu_view) bytes else null, .bar1 = if (cpu_view) s.bar1_base + at else null };
        }
        return error.OutOfMemory;
    }

    fn freeVram(ctx: *anyopaque, v: memory.Vram) void {
        const s = self(ctx);
        if (s.lost) {
            s.kept += 1;
            return;
        }
        for (s.pieces.items, 0..) |p, i| if (p.offset == v.offset) {
            _ = s.pieces.swapRemove(i);
            return;
        };
        s.m.violate("VRAM freed that was not given out");
    }

    fn allocSys(ctx: *anyopaque, size: u64) memory.Error!memory.Sys {
        const s = self(ctx);
        const r = s.m.dmaAlloc(@intCast(std.mem.alignForward(u64, size, memory.PAGE))) orelse return error.OutOfMemory;
        @memset(r.mem, 0);
        const out: memory.Sys = .{ .iova = r.iova, .mem = r.mem };
        s.sys.append(s.gpa, out) catch return error.OutOfMemory;
        return out;
    }

    fn freeSys(ctx: *anyopaque, x: memory.Sys) void {
        const s = self(ctx);
        if (s.lost) {
            s.kept += 1;
            return;
        }
        for (s.sys.items, 0..) |p, i| if (p.iova == x.iova) {
            _ = s.sys.swapRemove(i);
            return;
        };
        s.m.violate("DMA memory freed that was not given out");
    }

    fn newVaSpace(ctx: *anyopaque) memory.Error!memory.VaSpace {
        const s = self(ctx);
        const client = s.rm.newClient() catch return error.Refused;
        const dev = s.rm.newDevice(client) catch {
            s.rm.free(client, client) catch {};
            return error.Refused;
        };
        var p: [48]u8 = @splat(0);
        s.rm.alloc(client, dev.device, rm.HANDLE_VASPACE, rm.FERMI_VASPACE_A, &p) catch {
            s.rm.free(client, client) catch {};
            return error.Refused;
        };
        const v: memory.VaSpace = .{ .client = client, .device = dev.device, .subdevice = dev.subdevice, .handle = rm.HANDLE_VASPACE };
        s.spaces.append(s.gpa, v) catch return error.OutOfMemory;
        return v;
    }

    fn freeVaSpace(ctx: *anyopaque, v: memory.VaSpace) void {
        const s = self(ctx);
        var i: usize = 0;
        while (i < s.maps.items.len) {
            if (s.maps.items[i].client == v.client) _ = s.maps.swapRemove(i) else i += 1;
        }
        s.rm.free(v.client, v.client) catch {};
        for (s.spaces.items, 0..) |x, j| if (x.client == v.client) {
            _ = s.spaces.swapRemove(j);
            return;
        };
        s.m.violate("an address space freed that was not made");
    }

    fn map(ctx: *anyopaque, v: memory.VaSpace, va: u64, target: memory.Target, size: u64, flags: memory.MapFlags) memory.Error!void {
        const s = self(ctx);
        if (s.map_fail_va) |x| if (x == va) return error.OutOfMemory;
        if (s.map_budget) |*b| {
            if (b.* == 0) return error.OutOfMemory;
            b.* -= 1;
        }
        if (va % memory.PAGE != 0 or size % memory.PAGE != 0 or size == 0 or va + size > memory.VA_END) return error.BadRange;
        for (s.maps.items) |mp| if (mp.client == v.client and va < mp.va + mp.size and mp.va < va + size) return error.BadRange;
        switch (target) {
            .vram => |o| if (o + size > s.vram.len) return error.BadRange,
            .sys => |iova| if (s.m.dmaAt(iova, @intCast(size)) == null) return error.BadRange,
        }
        s.maps.append(s.gpa, .{ .client = v.client, .va = va, .size = size, .target = target, .flags = flags }) catch return error.OutOfMemory;
    }

    /// Every mapping overlapping the range cut back to what lies outside
    /// it.
    fn unmap(ctx: *anyopaque, v: memory.VaSpace, va: u64, size: u64) void {
        const s = self(ctx);
        if (s.unmap_fails) {
            s.lost = true;
            return;
        }
        var i: usize = 0;
        while (i < s.maps.items.len) {
            const mp = s.maps.items[i];
            if (mp.client != v.client or !(va < mp.va + mp.size and mp.va < va + size)) {
                i += 1;
                continue;
            }
            _ = s.maps.swapRemove(i);
            if (mp.va < va) {
                var left = mp;
                left.size = va - mp.va;
                s.maps.append(s.gpa, left) catch {};
            }
            if (mp.va + mp.size > va + size) {
                var right = mp;
                const cut = va + size - mp.va;
                right.va = va + size;
                right.size = mp.size - cut;
                right.target = switch (mp.target) {
                    .vram => |o| .{ .vram = o + cut },
                    .sys => |o| .{ .sys = o + cut },
                };
                s.maps.append(s.gpa, right) catch {};
            }
        }
    }

    fn quarantine(ctx: *anyopaque) void {
        self(ctx).lost = true;
    }

    fn quarantined(ctx: *anyopaque) bool {
        return self(ctx).lost;
    }

    fn sparse(ctx: *anyopaque, v: memory.VaSpace, va: u64, size: u64, on: bool) memory.Error!void {
        _ = ctx;
        _ = v;
        _ = on;
        if (va % memory.PAGE != 0 or size % memory.PAGE != 0 or va + size > memory.VA_END) return error.BadRange;
    }
};
