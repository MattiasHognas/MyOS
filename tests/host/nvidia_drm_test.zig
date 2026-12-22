//! The render node's nouveau uAPI (`src/drivers/nvidia_drm.zig`) as NVK
//! uses it, against the card's model and a stand-in for the kernel's
//! served node: requests answered in rounds as the kernel asks them (the
//! caller's memory read where an answer names it, GEM handles named by
//! the driver's ids, sync objects waited for and signalled, buffers
//! given with their handles and offsets written into the argument).
//! NVK's start (GETPARAM, NVIF's device and its information, VM_INIT,
//! channels and their classes and objects); buffers in VRAM and system
//! memory; VM_BIND sync and async; EXEC with fences signalled when the
//! engine is done, or with ENODEV when its channel was killed; every
//! refusal with nouveau's error; closing leaving nothing held; random
//! sequences.

const std = @import("std");
const nv = @import("nvidia");
const uapi = @import("pcidev_uapi");
const ct = @import("nvidia_chan_test.zig");
const cm = @import("nvidia_chan_model.zig");
const Model = @import("nvidia_model.zig").Model;
const drm = nv.drm;
const ch = nv.chan;
const memory = nv.memif;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const gpa = std.testing.allocator;

const Drm = drm.Drm(Model);

comptime {
    // The driver's copies of the node's layout and limits.
    std.debug.assert(@sizeOf(drm.Wait) == @sizeOf(uapi.NodeWait));
    std.debug.assert(@sizeOf(drm.Signal) == @sizeOf(uapi.NodeSignal));
    std.debug.assert(@sizeOf(drm.Give) == @sizeOf(uapi.NodeGive));
    std.debug.assert(@sizeOf(drm.Range) == @sizeOf(uapi.NodeRange));
    std.debug.assert(drm.NODE_RANGES == uapi.NODE_RANGES and drm.NODE_ROUNDS == uapi.NODE_ROUNDS);
    std.debug.assert(drm.NODE_HANDLES == uapi.NODE_HANDLES and drm.NODE_GIVES == uapi.NODE_GIVES);
    std.debug.assert(drm.NODE_SYNCS == uapi.NODE_SYNCS and drm.NODE_DATA == uapi.NODE_DATA);
    std.debug.assert(drm.NODE_NOWHERE == uapi.NODE_NOWHERE);
}

/// The kernel's side: GEM handles, sync objects, the node's buffers and
/// fences.
const Kernel = struct {
    const Buf = struct { id: u64, size: u64, bar: bool };
    const Fence = struct { id: u64, signalled: bool = false, err: i32 = 0 };
    const Syncobj = struct { fence: u64 = 0, points: [8]struct { point: u64, fence: u64 } = undefined, n: u32 = 0 };

    buffers: std.ArrayList(Buf) = .empty,
    handles: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    next_handle: u32 = 1,
    fences: std.AutoHashMapUnmanaged(u64, Fence) = .empty,
    syncobjs: std.AutoHashMapUnmanaged(u32, Syncobj) = .empty,
    next_syncobj: u32 = 100,
    m: *Model = undefined,
    rounds: u32 = 0,
    bad: u32 = 0,

    fn deinit(k: *Kernel) void {
        k.buffers.deinit(gpa);
        k.handles.deinit(gpa);
        k.fences.deinit(gpa);
        k.syncobjs.deinit(gpa);
    }

    fn node(k: *Kernel) drm.Node {
        return .{ .ctx = k, .vt = &vt };
    }

    const vt: drm.Node.VTable = .{ .bufferNew = bufferNew, .bufferBar = bufferBar, .bufferFree = bufferFree, .fenceSignal = fenceSignal };

    fn self(ctx: *anyopaque) *Kernel {
        return @ptrCast(@alignCast(ctx));
    }
    fn bufferNew(ctx: *anyopaque, id: u64, size: u64) drm.Node.Error!u64 {
        const k = self(ctx);
        if (!uapi.drmBufferValid(size, id, 1 << 34)) k.bad += 1;
        k.buffers.append(gpa, .{ .id = id, .size = size, .bar = false }) catch return error.Refused;
        const reg = k.m.dmaAlloc(@intCast(size)) orelse return error.Refused;
        @memset(reg.mem, 0);
        return reg.iova;
    }
    fn bufferBar(ctx: *anyopaque, id: u64, bar: u32, at: u64, size: u64) drm.Node.Error!void {
        const k = self(ctx);
        const b: uapi.DrmBarBuffer = .{ .id = id, .bar = bar, .at = at - 0x1_0000_0000, .size = size };
        if (bar != 1 or !uapi.drmBarValid(&b, ct.VRAM_SIZE)) k.bad += 1;
        k.buffers.append(gpa, .{ .id = id, .size = size, .bar = true }) catch return error.Refused;
    }
    fn bufferFree(ctx: *anyopaque, id: u64) void {
        const k = self(ctx);
        for (k.buffers.items, 0..) |b, i| if (b.id == id) {
            _ = k.buffers.swapRemove(i);
            return;
        };
        k.bad += 1;
    }
    fn fenceSignal(ctx: *anyopaque, id: u64, err: i32) void {
        const k = self(ctx);
        const f = k.fences.getPtr(id) orelse {
            k.bad += 1;
            return;
        };
        if (f.signalled or !uapi.drmFenceValid(&.{ .id = id, .err = err })) k.bad += 1;
        f.signalled = true;
        f.err = err;
    }

    fn newSyncobj(k: *Kernel) u32 {
        const h = k.next_syncobj;
        k.next_syncobj += 1;
        k.syncobjs.put(gpa, h, .{}) catch unreachable;
        return h;
    }

    /// The status of a wait, as the kernel gives it once it waited (the
    /// tests run the engine before, so a fence not yet signalled is one
    /// that never will be: EINVAL as for no fence).
    fn waitStatus(k: *Kernel, w: drm.Wait) i32 {
        const so = k.syncobjs.get(w.handle) orelse return -2;
        const id = if (w.point == 0) so.fence else blk: {
            for (so.points[0..so.n]) |p| if (p.point == w.point) break :blk p.fence;
            break :blk 0;
        };
        if (id == 0) return -22;
        const f = k.fences.get(id).?;
        if (!f.signalled) return -22;
        return f.err;
    }

    /// The fence a sync object holds (at a point).
    fn fenceOf(k: *Kernel, handle: u32, point: u64) ?Fence {
        const so = k.syncobjs.get(handle) orelse return null;
        const id = if (point == 0) so.fence else blk: {
            for (so.points[0..so.n]) |p| if (p.point == point) break :blk p.fence;
            break :blk 0;
        };
        return k.fences.get(id);
    }
};

const Rig = struct {
    c: *ct.Rig,
    k: Kernel = .{},
    d: *Drm,
    data: []u8,
    slot: u32 = 0,

    fn init() !*Rig {
        const r = try gpa.create(Rig);
        r.* = .{ .c = try ct.Rig.init(), .d = try gpa.create(Drm), .data = try gpa.alloc(u8, drm.NODE_DATA) };
        try r.c.fifo.start();
        r.k.m = r.c.m();
        r.d.setup(&r.c.fifo, r.c.stub.mem(), r.k.node(), .{
            .vendor = 0x10de,
            .device = 0x2c05,
            .chipset = 0x1b3,
            .fb_size = ct.VRAM_SIZE,
            .gart_size = 1 << 32,
            .bar1_size = 256 << 20,
        });
        return r;
    }

    fn deinit(r: *Rig) void {
        gpa.free(r.data);
        gpa.destroy(r.d);
        r.k.deinit();
        r.c.deinit();
        gpa.destroy(r);
    }

    /// An ioctl as the kernel serves it: its rounds until done (or held),
    /// the argument given back. The result.
    fn call(r: *Rig, file: u64, nr: u32, arg: []u8) i64 {
        return r.callDir(file, nr, arg, drm.IOC_RW);
    }

    fn callDir(r: *Rig, file: u64, nr: u32, arg: []u8, dir: u32) i64 {
        const cmd = drm.ioctlNumber(nr, @intCast(arg.len), dir);
        // Not a slot a held request is in.
        while (r.d.slots[r.slot].held != .no) r.slot = (r.slot + 1) % drm.SLOTS;
        var req: drm.Request = .{ .slot = r.slot, .file = file, .cmd = cmd, .round = 0, .data = r.data };
        r.slot = (r.slot + 1) % drm.SLOTS;
        var a: drm.Answer = .{};
        @memset(r.data, 0);
        @memcpy(r.data[0..arg.len], arg);
        rounds: while (true) {
            r.d.ioctl(&req, &a);
            r.k.rounds += 1;
            switch (a.kind) {
                .hold => {
                    var n: u32 = 0;
                    while (true) : (n += 1) {
                        r.d.service();
                        r.d.flushSignals();
                        if (r.d.takeDone()) |x| {
                            if (x.slot != req.slot) r.k.bad += 1;
                            // Its answer is the request's: what it gives and
                            // signals is taken as any other's.
                            a = x.answer;
                            break :rounds;
                        }
                        if (!r.c.model.hold) r.c.model.run();
                        r.c.m().now += 100_000;
                        if (n > 1000) return -999;
                    }
                },
                .done => break,
                .retry => {},
            }
            // The next round: the argument, then the ranges named.
            var at: [drm.NODE_RANGES]u64 = undefined;
            _ = drm.layout(arg.len, a.ranges[0..a.n_ranges], &at) orelse {
                r.k.bad += 1;
                return -999;
            };
            @memcpy(r.data[0..arg.len], arg);
            for (a.ranges[0..a.n_ranges], 0..) |rg, i| {
                const src: [*]const u8 = @ptrFromInt(rg.address);
                @memcpy(r.data[@intCast(at[i])..][0..@intCast(rg.len)], src[0..@intCast(rg.len)]);
            }
            for (a.handles[0..a.n_handles], 0..) |h, i| req.ids[i] = r.k.handles.get(h) orelse 0;
            for (a.waits[0..a.n_waits], 0..) |w, i| {
                req.waits[i] = w;
                req.waits[i].status = r.k.waitStatus(w);
            }
            req.round += 1;
            if (req.round > drm.NODE_ROUNDS) {
                r.k.bad += 1;
                return -999;
            }
        }
        if (a.result >= 0) {
            // Gives: a handle on each buffer, and its offset.
            for (a.gives[0..a.n_gives]) |g| {
                if (!uapi.drmGiveAt(g.handle_at, 4, @intCast(arg.len), dir) or !uapi.drmGiveAt(g.offset_at, 8, @intCast(arg.len), dir)) r.k.bad += 1;
                var h: u32 = 0;
                var it = r.k.handles.iterator();
                while (it.next()) |e| if (e.value_ptr.* == g.id) {
                    h = e.key_ptr.*;
                };
                if (h == 0) {
                    h = r.k.next_handle;
                    r.k.next_handle += 1;
                    r.k.handles.put(gpa, h, g.id) catch unreachable;
                }
                if (g.handle_at != drm.NODE_NOWHERE) std.mem.writeInt(u32, r.data[g.handle_at..][0..4], h, .little);
                if (g.offset_at != drm.NODE_NOWHERE) std.mem.writeInt(u64, r.data[g.offset_at..][0..8], uapi.DRM_BUFFER_OFFSET + g.id * 0x100_0000, .little);
            }
            for (a.signals[0..a.n_signals]) |s| {
                if (!uapi.nodeSignalValid(&.{ .handle = s.handle, .flags = s.flags, .point = s.point, .fence = s.fence })) r.k.bad += 1;
                r.k.fences.put(gpa, s.fence, .{ .id = s.fence }) catch unreachable;
                const so = r.k.syncobjs.getPtr(s.handle) orelse {
                    r.k.bad += 1;
                    continue;
                };
                if (s.point == 0) so.fence = s.fence else {
                    so.points[so.n] = .{ .point = s.point, .fence = s.fence };
                    so.n += 1;
                }
            }
            if (dir & drm.IOC_R != 0) @memcpy(arg, r.data[0..arg.len]);
        }
        // The answer is out: fences may be signalled now.
        r.d.flushSignals();
        return a.result;
    }

    /// A request's rounds in slot `slot` up to its answer, which may be
    /// to hold it (then `service` and `takeDone` have its answer later).
    fn begin(r: *Rig, slot: u32, file: u64, nr: u32, arg: []const u8, dir: u32) drm.Answer {
        const cmd = drm.ioctlNumber(nr, @intCast(arg.len), dir);
        var req: drm.Request = .{ .slot = slot, .file = file, .cmd = cmd, .round = 0, .data = r.data };
        var a: drm.Answer = .{};
        @memset(r.data, 0);
        @memcpy(r.data[0..arg.len], arg);
        while (true) {
            r.d.ioctl(&req, &a);
            r.k.rounds += 1;
            if (a.kind != .retry) return a;
            var at: [drm.NODE_RANGES]u64 = undefined;
            _ = drm.layout(arg.len, a.ranges[0..a.n_ranges], &at).?;
            @memcpy(r.data[0..arg.len], arg);
            for (a.ranges[0..a.n_ranges], 0..) |rg, i| {
                const src: [*]const u8 = @ptrFromInt(rg.address);
                @memcpy(r.data[@intCast(at[i])..][0..@intCast(rg.len)], src[0..@intCast(rg.len)]);
            }
            for (a.handles[0..a.n_handles], 0..) |h, i| req.ids[i] = r.k.handles.get(h) orelse 0;
            for (a.waits[0..a.n_waits], 0..) |w, i| {
                req.waits[i] = w;
                req.waits[i].status = r.k.waitStatus(w);
            }
            req.round += 1;
        }
    }

    /// The fences an answer names put in their sync objects, as the
    /// kernel does when the answer is out.
    fn taken(r: *Rig, a: *const drm.Answer) void {
        for (a.signals[0..a.n_signals]) |s| {
            r.k.fences.put(gpa, s.fence, .{ .id = s.fence }) catch unreachable;
            const so = r.k.syncobjs.getPtr(s.handle) orelse {
                r.k.bad += 1;
                continue;
            };
            if (s.point == 0) so.fence = s.fence else {
                so.points[so.n] = .{ .point = s.point, .fence = s.fence };
                so.n += 1;
            }
        }
        r.d.flushSignals();
    }

    /// An EXEC begun in `slot`.
    fn execBegin(r: *Rig, slot: u32, file: u64, chid: u32, pushes: []const drm.ExecPush, sigs: []const drm.Sync) drm.Answer {
        const e: drm.Exec = .{
            .channel = chid,
            .push_count = @intCast(pushes.len),
            .wait_count = 0,
            .sig_count = @intCast(sigs.len),
            .wait_ptr = 0,
            .sig_ptr = @intFromPtr(sigs.ptr),
            .push_ptr = @intFromPtr(pushes.ptr),
        };
        return r.begin(slot, file, drm.NOUVEAU_EXEC, std.mem.asBytes(&e), drm.IOC_RW);
    }

    fn callT(r: *Rig, file: u64, nr: u32, arg: anytype) i64 {
        return r.call(file, nr, std.mem.asBytes(arg));
    }

    /// The engine run and the driver serviced.
    fn settle(r: *Rig) void {
        r.c.model.run();
        r.d.service();
        r.d.flushSignals();
    }

    /// The kernel lets go of every handle (the buffers' release ring).
    fn dropHandles(r: *Rig) void {
        var it = r.k.handles.iterator();
        while (it.next()) |e| r.d.release(e.value_ptr.*);
        r.k.handles.clearRetainingCapacity();
    }

    fn empty(r: *Rig) !void {
        try expectEqual(@as(u32, 0), r.d.filesOpen());
        try expectEqual(@as(u32, 0), r.d.buffers());
        try expectEqual(@as(usize, 0), r.k.buffers.items.len);
        try expectEqual(@as(u32, 0), r.d.jobsPending());
        try expectEqual(@as(u32, 0), r.k.bad);
        var it = r.k.fences.valueIterator();
        while (it.next()) |f| try expect(f.signalled);
        r.c.fifo.stop();
        try r.c.empty();
    }
};

/// NVK's start on a file: VM_INIT with its kernel range, the NVIF
/// device, a channel of `engine`; the channel's id.
fn nvkStart(r: *Rig, file: u64, engine: u32) !u32 {
    var vi: drm.VmInit = .{ .kernel_managed_addr = 0, .kernel_managed_size = 1 << 32 };
    if (r.d.fileOf(file) == null) {
        try expectEqual(@as(i32, 0), r.d.open(file));
        try expectEqual(@as(i64, 0), r.callT(file, drm.NOUVEAU_VM_INIT, &vi));
    }
    var ca: drm.ChannelAlloc = .{ .fb_ctxdma_handle = 0xffff_ffff, .tt_ctxdma_handle = engine };
    try expectEqual(@as(i64, 0), r.callT(file, drm.NOUVEAU_CHANNEL_ALLOC, &ca));
    try expectEqual(drm.GEM_DOMAIN_VRAM | drm.GEM_DOMAIN_GART, ca.pushbuf_domains);
    return @intCast(ca.channel);
}

fn gemNew(r: *Rig, file: u64, size: u64, domain: u32) !drm.GemNew {
    var g: drm.GemNew = .{ .info = .{ .size = size, .domain = domain } };
    try expectEqual(@as(i64, 0), r.callT(file, drm.NOUVEAU_GEM_NEW, &g));
    return g;
}

fn bind(r: *Rig, file: u64, ops: []const drm.BindOp, flags: u32, waits: []const drm.Sync, sigs: []const drm.Sync) i64 {
    var b: drm.VmBind = .{
        .op_count = @intCast(ops.len),
        .flags = flags,
        .wait_count = @intCast(waits.len),
        .sig_count = @intCast(sigs.len),
        .wait_ptr = @intFromPtr(waits.ptr),
        .sig_ptr = @intFromPtr(sigs.ptr),
        .op_ptr = @intFromPtr(ops.ptr),
    };
    return r.callT(file, drm.NOUVEAU_VM_BIND, &b);
}

fn exec(r: *Rig, file: u64, chid: u32, pushes: []const drm.ExecPush, waits: []const drm.Sync, sigs: []const drm.Sync) i64 {
    var e: drm.Exec = .{
        .channel = chid,
        .push_count = @intCast(pushes.len),
        .wait_count = @intCast(waits.len),
        .sig_count = @intCast(sigs.len),
        .wait_ptr = @intFromPtr(waits.ptr),
        .sig_ptr = @intFromPtr(sigs.ptr),
        .push_ptr = @intFromPtr(pushes.ptr),
    };
    return r.callT(file, drm.NOUVEAU_EXEC, &e);
}

test "nvidia drm: GETPARAM gives what NVK asks for; an unknown parameter is EINVAL" {
    const r = try Rig.init();
    defer r.deinit();
    try expectEqual(@as(i32, 0), r.d.open(1));
    const want = [_][2]u64{
        .{ drm.GETPARAM_PCI_VENDOR, 0x10de },
        .{ drm.GETPARAM_PCI_DEVICE, 0x2c05 },
        .{ drm.GETPARAM_BUS_TYPE, 2 },
        .{ drm.GETPARAM_FB_SIZE, ct.VRAM_SIZE },
        .{ drm.GETPARAM_CHIPSET_ID, 0x1b3 },
        .{ drm.GETPARAM_GRAPH_UNITS, (9 << 8) | 3 },
        .{ drm.GETPARAM_EXEC_PUSH_MAX, 510 },
        .{ drm.GETPARAM_HAS_VMA_TILEMODE, 1 },
        .{ drm.GETPARAM_VRAM_BAR_SIZE, 256 << 20 },
    };
    for (want) |w| {
        var p: drm.GetParam = .{ .param = w[0], .value = 0 };
        try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_GETPARAM, &p));
        try expectEqual(w[1], p.value);
    }
    r.c.m().regs.put(nv.regs.PTIMER_TIME_0, 0x1234) catch unreachable;
    r.c.m().regs.put(nv.regs.PTIMER_TIME_1, 0x5) catch unreachable;
    var t: drm.GetParam = .{ .param = drm.GETPARAM_PTIMER_TIME, .value = 0 };
    try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_GETPARAM, &t));
    try expectEqual(@as(u64, 0x5_0000_1234), t.value);
    var bad: drm.GetParam = .{ .param = 99, .value = 0 };
    try expectEqual(@as(i64, -drm.EINVAL), r.callT(1, drm.NOUVEAU_GETPARAM, &bad));
    // Not a file opened, not nouveau's, not a number it has.
    try expectEqual(@as(i64, -drm.ENODEV), r.callT(2, drm.NOUVEAU_GETPARAM, &bad));
    try expectEqual(@as(i64, -drm.EINVAL), r.callT(1, 0x30, &bad));
    var z: drm.ZcullInfo = .{};
    try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_GET_ZCULL_INFO, &z));
    try expectEqual(@as(u32, 32), z.v[0]);
    try expectEqual(@as(u32, 0x800), z.v[10]);
    r.d.close(1);
    try r.empty();
}

test "nvidia drm: NVK's start: the NVIF device and its information, a channel's classes and objects" {
    const r = try Rig.init();
    defer r.deinit();
    const chid = try nvkStart(r, 1, drm.FIFO_ENGINE_GR);
    // NVIF: the device.
    var newdev: extern struct { h: drm.NvifIoctl, n: drm.NvifNew, dev: [16]u8 } = .{
        .h = .{ .version = 0, .type = drm.NVIF_NEW, .pad = @splat(0), .owner = 0, .route = 0, .token = 0, .object = 0 },
        .n = .{ .version = 0, .pad = @splat(0), .route = 0, .token = 0, .object = 0xd0, .handle = 0, .oclass = drm.NV_DEVICE },
        .dev = @splat(0),
    };
    try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_NVIF, &newdev));
    try expectEqual(@as(i64, -drm.EEXIST), r.callT(1, drm.NOUVEAU_NVIF, &newdev));
    var info: extern struct { h: drm.NvifIoctl, m: drm.NvifMthd, i: drm.DeviceInfo } = .{
        .h = .{ .version = 0, .type = drm.NVIF_MTHD, .pad = @splat(0), .owner = 0, .route = 0, .token = 0, .object = 0xd0 },
        .m = .{ .version = 0, .method = drm.NV_DEVICE_V0_INFO, .pad = @splat(0) },
        .i = .{},
    };
    try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_NVIF, &info));
    try expectEqual(drm.FAMILY_BLACKWELL, info.i.family);
    try expectEqual(@as(u16, 0x1b3), info.i.chipset);
    try expectEqual(drm.PLATFORM_PCIE, info.i.platform);
    // The channel's classes.
    var sc: extern struct { h: drm.NvifIoctl, s: drm.NvifSclass, o: [8]drm.NvifOclass } = .{
        .h = .{ .version = 0, .type = drm.NVIF_SCLASS, .pad = @splat(0), .owner = 0, .route = 0xff, .token = chid, .object = 0 },
        .s = .{ .version = 0, .count = 8, .pad = @splat(0) },
        .o = std.mem.zeroes([8]drm.NvifOclass),
    };
    try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_NVIF, &sc));
    try expectEqual(@as(u8, ch.GR_CLASSES.len), sc.s.count);
    try expectEqual(@as(i32, ch.BLACKWELL_B), sc.o[3].oclass);
    // Objects of each class, NVK's handles its own tokens.
    for (ch.GR_CLASSES, 0..) |class, i| {
        var no: extern struct { h: drm.NvifIoctl, n: drm.NvifNew } = .{
            .h = .{ .version = 0, .type = drm.NVIF_NEW, .pad = @splat(0), .owner = 0, .route = 0xff, .token = chid, .object = 0 },
            .n = .{ .version = 0, .pad = @splat(0), .route = 0, .token = 0, .object = 0x100 + i, .handle = 0, .oclass = @intCast(class) },
        };
        try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_NVIF, &no));
    }
    // A class the channel does not offer; a channel not the file's.
    var bad: extern struct { h: drm.NvifIoctl, n: drm.NvifNew } = .{
        .h = .{ .version = 0, .type = drm.NVIF_NEW, .pad = @splat(0), .owner = 0, .route = 0xff, .token = chid, .object = 0 },
        .n = .{ .version = 0, .pad = @splat(0), .route = 0, .token = 0, .object = 0x200, .handle = 0, .oclass = 0xc7c0 },
    };
    try expectEqual(@as(i64, -drm.ENODEV), r.callT(1, drm.NOUVEAU_NVIF, &bad));
    bad.h.token = 60;
    try expectEqual(@as(i64, -drm.EINVAL), r.callT(1, drm.NOUVEAU_NVIF, &bad));
    // DEL of one, and of one unknown (nouveau's 0).
    var del: drm.NvifIoctl = .{ .version = 0, .type = drm.NVIF_DEL, .pad = @splat(0), .owner = 0, .route = 0, .token = 0, .object = 0x103 };
    try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_NVIF, &del));
    del.object = 0x999;
    try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_NVIF, &del));
    // A wrong version or route.
    del.version = 1;
    try expectEqual(@as(i64, -drm.EINVAL), r.callT(1, drm.NOUVEAU_NVIF, &del));
    del.version = 0;
    del.route = 3;
    try expectEqual(@as(i64, -drm.EINVAL), r.callT(1, drm.NOUVEAU_NVIF, &del));
    // A video channel is refused (NVK then has no video); a copy one not.
    var vid: drm.ChannelAlloc = .{ .fb_ctxdma_handle = 0xffff_ffff, .tt_ctxdma_handle = drm.FIFO_ENGINE_NVDEC };
    try expectEqual(@as(i64, -drm.EINVAL), r.callT(1, drm.NOUVEAU_CHANNEL_ALLOC, &vid));
    _ = try nvkStart(r, 1, drm.FIFO_ENGINE_CE);
    // GEM_PUSHBUF, NVK's "killed?" probe, as nouveau answers it under
    // VM_INIT.
    var pb: drm.GemPushbuf = .{ .channel = chid };
    try expectEqual(@as(i64, -drm.ENOSYS), r.callT(1, drm.NOUVEAU_GEM_PUSHBUF, &pb));
    r.d.close(1);
    try r.empty();
}

test "nvidia drm: buffers in VRAM through BAR 1 and in system memory; GEM_INFO; released when let go of" {
    const r = try Rig.init();
    defer r.deinit();
    try expectEqual(@as(i32, 0), r.d.open(1));
    const v = try gemNew(r, 1, 0x3000, drm.GEM_DOMAIN_VRAM | drm.GEM_DOMAIN_GART);
    try expectEqual(drm.GEM_DOMAIN_VRAM, v.info.domain);
    try expect(v.info.handle != 0 and v.info.map_handle != 0);
    try expect(r.k.buffers.items[0].bar);
    const g = try gemNew(r, 1, 100, drm.GEM_DOMAIN_GART);
    try expectEqual(drm.GEM_DOMAIN_GART, g.info.domain);
    try expectEqual(@as(u64, 0x1000), g.info.size);
    var vram_used: drm.GetParam = .{ .param = drm.GETPARAM_VRAM_USED, .value = 0 };
    try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_GETPARAM, &vram_used));
    try expectEqual(@as(u64, 0x3000), vram_used.value);
    // VRAM out: falls back to GART if allowed, else ENOMEM.
    r.c.stub.vram_budget = 0;
    const f = try gemNew(r, 1, 0x1000, drm.GEM_DOMAIN_VRAM | drm.GEM_DOMAIN_GART);
    try expectEqual(drm.GEM_DOMAIN_GART, f.info.domain);
    var no: drm.GemNew = .{ .info = .{ .size = 0x1000, .domain = drm.GEM_DOMAIN_VRAM } };
    try expectEqual(@as(i64, -drm.ENOMEM), r.callT(1, drm.NOUVEAU_GEM_NEW, &no));
    r.c.stub.vram_budget = null;
    // Size 0, no domain, a bad alignment.
    for ([_]drm.GemNew{
        .{ .info = .{ .size = 0, .domain = drm.GEM_DOMAIN_GART } },
        .{ .info = .{ .size = 0x1000, .domain = drm.GEM_DOMAIN_CPU } },
        .{ .info = .{ .size = 0x1000, .domain = drm.GEM_DOMAIN_GART }, .alignment = 3 },
    }) |x| {
        var y = x;
        try expectEqual(@as(i64, -drm.EINVAL), r.callT(1, drm.NOUVEAU_GEM_NEW, &y));
    }
    var gi: drm.GemInfo = .{ .handle = v.info.handle };
    try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_GEM_INFO, &gi));
    try expectEqual(@as(u64, 0x3000), gi.size);
    try expectEqual(v.info.map_handle, gi.map_handle);
    gi = .{ .handle = 777 };
    try expectEqual(@as(i64, -drm.ENOENT), r.callT(1, drm.NOUVEAU_GEM_INFO, &gi));
    var cp: drm.GemCpuPrep = .{ .handle = g.info.handle, .flags = drm.CPU_PREP_NOWAIT };
    try expectEqual(@as(i64, 0), r.callDir(1, drm.NOUVEAU_GEM_CPU_PREP, std.mem.asBytes(&cp), drm.IOC_W));
    r.dropHandles();
    r.d.close(1);
    try r.empty();
}

test "nvidia drm: VM_INIT and VM_BIND checked as nouveau checks them" {
    const r = try Rig.init();
    defer r.deinit();
    try expectEqual(@as(i32, 0), r.d.open(1));
    const g = try gemNew(r, 1, 0x4000, drm.GEM_DOMAIN_GART);
    const h = g.info.handle;
    const map = drm.BIND_OP_MAP;
    // Before VM_INIT.
    try expectEqual(@as(i64, -drm.ENOSYS), bind(r, 1, &.{.{ .op = map, .flags = 0, .handle = h, .pad = 0, .addr = 1 << 33, .bo_offset = 0, .range = 0x1000 }}, 0, &.{}, &.{}));
    var ca: drm.ChannelAlloc = .{ .fb_ctxdma_handle = 0xffff_ffff, .tt_ctxdma_handle = drm.FIFO_ENGINE_GR };
    try expectEqual(@as(i64, -drm.ENOSYS), r.callT(1, drm.NOUVEAU_CHANNEL_ALLOC, &ca));
    var vi: drm.VmInit = .{ .kernel_managed_addr = 0, .kernel_managed_size = (1 << 47) + 0x1000 };
    try expectEqual(@as(i64, -drm.EINVAL), r.callT(1, drm.NOUVEAU_VM_INIT, &vi));
    vi = .{ .kernel_managed_addr = 0xffff_ffff_ffff_f000, .kernel_managed_size = 0x2000 };
    try expectEqual(@as(i64, -drm.EINVAL), r.callT(1, drm.NOUVEAU_VM_INIT, &vi));
    vi = .{ .kernel_managed_addr = 0, .kernel_managed_size = 1 << 32 };
    try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_VM_INIT, &vi));
    try expectEqual(@as(i64, -drm.EEXIST), r.callT(1, drm.NOUVEAU_VM_INIT, &vi));
    const A: u64 = 1 << 33;
    const cases = [_]struct { op: drm.BindOp, err: i64 }{
        .{ .op = .{ .op = map, .flags = 0, .handle = h, .pad = 0, .addr = A + 1, .bo_offset = 0, .range = 0x1000 }, .err = -drm.EINVAL },
        .{ .op = .{ .op = map, .flags = 0, .handle = h, .pad = 0, .addr = A, .bo_offset = 0, .range = 0 }, .err = -drm.EINVAL },
        .{ .op = .{ .op = map, .flags = 0, .handle = h, .pad = 0, .addr = A, .bo_offset = 0x4000, .range = 0x1000 }, .err = -drm.EINVAL },
        .{ .op = .{ .op = map, .flags = 0, .handle = h, .pad = 0, .addr = A, .bo_offset = 0x1000, .range = 0x4000 }, .err = -drm.EINVAL },
        .{ .op = .{ .op = map, .flags = 0, .handle = h, .pad = 0, .addr = 0x1000, .bo_offset = 0, .range = 0x1000 }, .err = -drm.EINVAL },
        .{ .op = .{ .op = map, .flags = 0, .handle = h, .pad = 0, .addr = (1 << 47) - 0x1000, .bo_offset = 0, .range = 0x2000 }, .err = -drm.EINVAL },
        .{ .op = .{ .op = map, .flags = 0, .handle = 999, .pad = 0, .addr = A, .bo_offset = 0, .range = 0x1000 }, .err = -drm.ENOENT },
        .{ .op = .{ .op = 7, .flags = 0, .handle = h, .pad = 0, .addr = A, .bo_offset = 0, .range = 0x1000 }, .err = -drm.EINVAL },
    };
    for (cases) |c| try expectEqual(c.err, bind(r, 1, &.{c.op}, 0, &.{}, &.{}));
    // A sync bind with syncs; an unknown flag.
    const so = r.k.newSyncobj();
    const ok: drm.BindOp = .{ .op = map, .flags = 0, .handle = h, .pad = 0, .addr = A, .bo_offset = 0, .range = 0x4000 };
    try expectEqual(@as(i64, -drm.EINVAL), bind(r, 1, &.{ok}, 0, &.{}, &.{.{ .flags = 0, .handle = so, .timeline_value = 0 }}));
    try expectEqual(@as(i64, -drm.EINVAL), bind(r, 1, &.{ok}, 4, &.{}, &.{}));
    try expectEqual(@as(usize, 0), r.d.mappings(1).len);
    // Mapped; mapped over in the middle: split as drm_gpuvm splits it.
    try expectEqual(@as(i64, 0), bind(r, 1, &.{ok}, 0, &.{}, &.{}));
    try expectEqual(@as(i64, 0), bind(r, 1, &.{.{ .op = map, .flags = 0, .handle = h, .pad = 0, .addr = A + 0x1000, .bo_offset = 0, .range = 0x1000 }}, 0, &.{}, &.{}));
    try expectEqual(@as(usize, 3), r.d.mappings(1).len);
    try expectEqual(@as(usize, 3), r.c.stub.maps.items.len);
    // Unmap across the middle: the ends stay.
    try expectEqual(@as(i64, 0), bind(r, 1, &.{.{ .op = drm.BIND_OP_UNMAP, .flags = 0, .handle = 0, .pad = 0, .addr = A + 0x1000, .bo_offset = 0, .range = 0x2000 }}, 0, &.{}, &.{}));
    try expectEqual(@as(usize, 2), r.d.mappings(1).len);
    for (r.d.mappings(1)) |m| {
        if (m.va == A) try expectEqual(@as(u64, 0x1000), m.range) else {
            try expectEqual(A + 0x3000, m.va);
            try expectEqual(@as(u64, 0x3000), m.bo_offset);
        }
    }
    // Sparse regions: overlapping a mapping (ENOSPC), another region
    // (EEXIST); a map half in one (ENOSPC); inside one, then the region
    // freed with its mapping.
    const R: u64 = 1 << 36;
    const sparse = drm.BIND_SPARSE;
    try expectEqual(@as(i64, -drm.ENOSPC), bind(r, 1, &.{.{ .op = map, .flags = sparse, .handle = 0, .pad = 0, .addr = A, .bo_offset = 0, .range = 0x10000 }}, 0, &.{}, &.{}));
    try expectEqual(@as(i64, 0), bind(r, 1, &.{.{ .op = map, .flags = sparse, .handle = 0, .pad = 0, .addr = R, .bo_offset = 0, .range = 0x10000 }}, 0, &.{}, &.{}));
    try expectEqual(@as(i64, -drm.EEXIST), bind(r, 1, &.{.{ .op = map, .flags = sparse, .handle = 0, .pad = 0, .addr = R + 0x8000, .bo_offset = 0, .range = 0x10000 }}, 0, &.{}, &.{}));
    try expectEqual(@as(i64, -drm.ENOSPC), bind(r, 1, &.{.{ .op = map, .flags = 0, .handle = h, .pad = 0, .addr = R - 0x1000, .bo_offset = 0, .range = 0x2000 }}, 0, &.{}, &.{}));
    try expectEqual(@as(i64, 0), bind(r, 1, &.{.{ .op = map, .flags = 0xfe, .handle = h, .pad = 0, .addr = R + 0x1000, .bo_offset = 0, .range = 0x2000 }}, 0, &.{}, &.{}));
    try expectEqual(@as(u8, 0xfe), r.c.stub.mappingAt(r.d.fileOf(1).?.vas.client, R + 0x1000).?.flags.kind);
    try expectEqual(@as(i64, -drm.ENOENT), bind(r, 1, &.{.{ .op = drm.BIND_OP_UNMAP, .flags = sparse, .handle = 0, .pad = 0, .addr = R, .bo_offset = 0, .range = 0x8000 }}, 0, &.{}, &.{}));
    try expectEqual(@as(i64, 0), bind(r, 1, &.{.{ .op = drm.BIND_OP_UNMAP, .flags = sparse, .handle = 0, .pad = 0, .addr = R, .bo_offset = 0, .range = 0x10000 }}, 0, &.{}, &.{}));
    try expectEqual(@as(usize, 2), r.d.mappings(1).len);
    // The buffer let go of while mapped: freed with its last mapping.
    r.dropHandles();
    try expectEqual(@as(u32, 1), r.d.buffers());
    try expectEqual(@as(i64, 0), bind(r, 1, &.{.{ .op = drm.BIND_OP_UNMAP, .flags = 0, .handle = 0, .pad = 0, .addr = A, .bo_offset = 0, .range = 0x10000 }}, 0, &.{}, &.{}));
    try expectEqual(@as(u32, 0), r.d.buffers());
    r.d.close(1);
    try r.empty();
}

test "nvidia drm: an async VM_BIND waits for its syncs and signals its own; many buffers in one" {
    const r = try Rig.init();
    defer r.deinit();
    _ = try nvkStart(r, 1, drm.FIFO_ENGINE_GR);
    var ops: [40]drm.BindOp = undefined;
    for (&ops, 0..) |*op, i| {
        const g = try gemNew(r, 1, 0x1000, drm.GEM_DOMAIN_GART);
        op.* = .{ .op = drm.BIND_OP_MAP, .flags = 0, .handle = g.info.handle, .pad = 0, .addr = (1 << 33) + 0x1000 * i, .bo_offset = 0, .range = 0x1000 };
    }
    const out = r.k.newSyncobj();
    const tl = r.k.newSyncobj();
    try expectEqual(@as(i64, 0), bind(r, 1, &ops, drm.BIND_RUN_ASYNC, &.{}, &.{ .{ .flags = 0, .handle = out, .timeline_value = 0 }, .{ .flags = 1, .handle = tl, .timeline_value = 7 } }));
    try expectEqual(@as(usize, 40), r.d.mappings(1).len);
    try expect(r.k.fenceOf(out, 0).?.signalled);
    try expect(r.k.fenceOf(tl, 7).?.signalled);
    // A bind that waits for those fences, and for one that does not exist.
    try expectEqual(@as(i64, 0), bind(r, 1, &.{.{ .op = drm.BIND_OP_UNMAP, .flags = 0, .handle = 0, .pad = 0, .addr = 1 << 33, .bo_offset = 0, .range = 0x1000 }}, drm.BIND_RUN_ASYNC, &.{ .{ .flags = 0, .handle = out, .timeline_value = 0 }, .{ .flags = 1, .handle = tl, .timeline_value = 7 } }, &.{}));
    try expectEqual(@as(usize, 39), r.d.mappings(1).len);
    try expectEqual(@as(i64, -2), bind(r, 1, &.{ops[1]}, drm.BIND_RUN_ASYNC, &.{.{ .flags = 0, .handle = 5555, .timeline_value = 0 }}, &.{}));
    // Bad sync flags; too many to signal.
    try expectEqual(@as(i64, -drm.EINVAL), bind(r, 1, &.{ops[1]}, drm.BIND_RUN_ASYNC, &.{.{ .flags = 2, .handle = out, .timeline_value = 0 }}, &.{}));
    var nine: [9]drm.Sync = @splat(.{ .flags = 0, .handle = out, .timeline_value = 0 });
    try expectEqual(@as(i64, -drm.E2BIG), bind(r, 1, &.{ops[1]}, drm.BIND_RUN_ASYNC, &.{}, &nine));
    r.dropHandles();
    r.d.close(1);
    try r.empty();
}

test "nvidia drm: more handles than the rounds carry is E2BIG, nothing changed" {
    const r = try Rig.init();
    defer r.deinit();
    _ = try nvkStart(r, 1, drm.FIFO_ENGINE_CE);
    var ops: [drm.MAX_REQ_HANDLES + 1]drm.BindOp = undefined;
    for (&ops, 0..) |*op, i| {
        const g = try gemNew(r, 1, 0x1000, drm.GEM_DOMAIN_GART);
        op.* = .{ .op = drm.BIND_OP_MAP, .flags = 0, .handle = g.info.handle, .pad = 0, .addr = (1 << 33) + 0x1000 * i, .bo_offset = 0, .range = 0x1000 };
    }
    try expectEqual(@as(i64, -drm.E2BIG), bind(r, 1, &ops, 0, &.{}, &.{}));
    try expectEqual(@as(usize, 0), r.d.mappings(1).len);
    try expectEqual(@as(i64, 0), bind(r, 1, ops[0..drm.MAX_REQ_HANDLES], 0, &.{}, &.{}));
    try expectEqual(@as(usize, drm.MAX_REQ_HANDLES), r.d.mappings(1).len);
    r.dropHandles();
    r.d.close(1);
    try r.empty();
}

/// A file with a channel and a push buffer of its own mapped: the
/// buffer's memory where the model's engine reads it.
const Pushing = struct {
    chid: u32,
    mem: []u8,
    va: u64,

    fn init(r: *Rig, file: u64, engine: u32) !Pushing {
        const chid = try nvkStart(r, file, engine);
        // A GART buffer mapped through VM_BIND like any; its memory
        // where the model's engine reads it.
        const g = try gemNew(r, file, 0x2000, drm.GEM_DOMAIN_GART);
        const b = r.d.bo(r.k.handles.get(g.info.handle).?).?;
        const va: u64 = (1 << 34) + 0x10_0000 * @as(u64, @intCast(file));
        try expectEqual(@as(i64, 0), bind(r, file, &.{.{ .op = drm.BIND_OP_MAP, .flags = 0, .handle = g.info.handle, .pad = 0, .addr = va, .bo_offset = 0, .range = 0x2000 }}, 0, &.{}, &.{}));
        return .{ .chid = chid, .mem = r.c.m().dmaAt(b.sys_iova, 0x2000).?, .va = va };
    }

    fn release(p: *Pushing, off: usize, value: u32) drm.ExecPush {
        const at = p.va + 0x1800;
        const w = [_]u32{ ch.methodHeader(0, ch.NVC36F_SEM_ADDR_LO, 3), @truncate(at), @truncate(at >> 32), value, ch.methodHeader(0, ch.NVC36F_SEM_EXECUTE, 1), ch.SEM_EXECUTE_RELEASE };
        for (w, 0..) |v, i| std.mem.writeInt(u32, p.mem[off + 4 * i ..][0..4], v, .little);
        return .{ .va = p.va + off, .va_len = w.len * 4, .flags = 0 };
    }

    fn sem(p: *Pushing) u32 {
        return std.mem.readInt(u32, p.mem[0x1800..][0..4], .little);
    }

    fn deinit(p: *Pushing, r: *Rig) void {
        _ = p;
        _ = r;
    }
};

test "nvidia drm: EXEC runs the pushes, signals its syncs when the engine is done, waits for its in-syncs" {
    const r = try Rig.init();
    defer r.deinit();
    var p = try Pushing.init(r, 1, drm.FIFO_ENGINE_GR);
    defer p.deinit(r);
    const out = r.k.newSyncobj();
    r.c.model.hold = true;
    try expectEqual(@as(i64, 0), exec(r, 1, p.chid, &.{ p.release(0, 11), p.release(64, 22) }, &.{}, &.{.{ .flags = 0, .handle = out, .timeline_value = 0 }}));
    try expect(!r.k.fenceOf(out, 0).?.signalled);
    try expectEqual(@as(u32, 1), r.d.jobsPending());
    // GEM_CPU_PREP: busy, NOWAIT is EBUSY; held without it until done.
    const gh = blk: {
        var it = r.k.handles.iterator();
        break :blk it.next().?.key_ptr.*;
    };
    var cp: drm.GemCpuPrep = .{ .handle = gh, .flags = drm.CPU_PREP_NOWAIT };
    try expectEqual(@as(i64, -drm.EBUSY), r.callDir(1, drm.NOUVEAU_GEM_CPU_PREP, std.mem.asBytes(&cp), drm.IOC_W));
    r.c.model.hold = false;
    r.c.model.run();
    try expectEqual(@as(u32, 22), p.sem());
    cp.flags = 0;
    try expectEqual(@as(i64, 0), r.callDir(1, drm.NOUVEAU_GEM_CPU_PREP, std.mem.asBytes(&cp), drm.IOC_W));
    try expect(r.k.fenceOf(out, 0).?.signalled);
    try expectEqual(@as(i32, 0), r.k.fenceOf(out, 0).?.err);
    // An EXEC that waits for that fence, signals a timeline point.
    const tl = r.k.newSyncobj();
    try expectEqual(@as(i64, 0), exec(r, 1, p.chid, &.{p.release(128, 33)}, &.{.{ .flags = 0, .handle = out, .timeline_value = 0 }}, &.{.{ .flags = 1, .handle = tl, .timeline_value = 3 }}));
    r.settle();
    try expectEqual(@as(u32, 33), p.sem());
    try expect(r.k.fenceOf(tl, 3).?.signalled);
    // No pushes: a fence alone.
    const e = r.k.newSyncobj();
    try expectEqual(@as(i64, 0), exec(r, 1, p.chid, &.{}, &.{}, &.{.{ .flags = 0, .handle = e, .timeline_value = 0 }}));
    r.settle();
    try expect(r.k.fenceOf(e, 0).?.signalled);
    // Refusals: an unknown channel, an in-sync that is none, too many
    // pushes, a bad push flag, a push the host cannot take.
    try expectEqual(@as(i64, -drm.ENOENT), exec(r, 1, 50, &.{}, &.{}, &.{}));
    try expectEqual(@as(i64, -2), exec(r, 1, p.chid, &.{}, &.{.{ .flags = 0, .handle = 4444, .timeline_value = 0 }}, &.{}));
    var many: [511]drm.ExecPush = @splat(.{ .va = p.va, .va_len = 4, .flags = 0 });
    try expectEqual(@as(i64, -drm.EINVAL), exec(r, 1, p.chid, &many, &.{}, &.{}));
    try expectEqual(@as(i64, -drm.EINVAL), exec(r, 1, p.chid, &.{.{ .va = p.va, .va_len = 4, .flags = 2 }}, &.{}, &.{}));
    try expectEqual(@as(i64, -drm.EINVAL), exec(r, 1, p.chid, &.{.{ .va = p.va + 2, .va_len = 4, .flags = 0 }}, &.{}, &.{}));
    try expectEqual(@as(i64, -drm.EINVAL), exec(r, 1, p.chid, &.{.{ .va = 1 << 40, .va_len = 4, .flags = 0 }}, &.{}, &.{}));
    // Another file cannot reach this file's channel.
    try expectEqual(@as(i32, 0), r.d.open(2));
    var vi: drm.VmInit = .{ .kernel_managed_addr = 0, .kernel_managed_size = 1 << 32 };
    try expectEqual(@as(i64, 0), r.callT(2, drm.NOUVEAU_VM_INIT, &vi));
    try expectEqual(@as(i64, -drm.ENOENT), exec(r, 2, p.chid, &.{}, &.{}, &.{}));
    r.dropHandles();
    r.d.close(1);
    r.d.close(2);
    try r.empty();
}

test "nvidia drm: a fault kills the channel: its fences end in ENODEV, EXEC then ENODEV, the other file runs on" {
    const r = try Rig.init();
    defer r.deinit();
    var p = try Pushing.init(r, 1, drm.FIFO_ENGINE_GR);
    defer p.deinit(r);
    var q = try Pushing.init(r, 2, drm.FIFO_ENGINE_CE);
    defer q.deinit(r);
    const a = r.k.newSyncobj();
    const b = r.k.newSyncobj();
    r.c.model.hold = true;
    try expectEqual(@as(i64, 0), exec(r, 1, p.chid, &.{p.release(0, 1)}, &.{}, &.{.{ .flags = 0, .handle = a, .timeline_value = 0 }}));
    // A push at an address nothing maps.
    try expectEqual(@as(i64, 0), exec(r, 1, p.chid, &.{.{ .va = 1 << 39, .va_len = 64, .flags = 0 }}, &.{}, &.{.{ .flags = 0, .handle = b, .timeline_value = 0 }}));
    r.settle();
    try expect(r.k.fenceOf(a, 0).?.signalled);
    try expectEqual(@as(i32, 0), r.k.fenceOf(a, 0).?.err);
    try expectEqual(@as(i32, -drm.ENODEV), r.k.fenceOf(b, 0).?.err);
    try expectEqual(@as(i64, -drm.ENODEV), exec(r, 1, p.chid, &.{}, &.{}, &.{}));
    // Waiting for the failed fence fails with its error.
    try expectEqual(@as(i64, -drm.ENODEV), exec(r, 2, q.chid, &.{}, &.{.{ .flags = 0, .handle = b, .timeline_value = 0 }}, &.{}));
    const c = r.k.newSyncobj();
    r.c.model.hold = false;
    try expectEqual(@as(i64, 0), exec(r, 2, q.chid, &.{q.release(0, 9)}, &.{}, &.{.{ .flags = 0, .handle = c, .timeline_value = 0 }}));
    r.settle();
    try expectEqual(@as(u32, 9), q.sem());
    try expectEqual(@as(i32, 0), r.k.fenceOf(c, 0).?.err);
    // The killed channel freed; a new one works.
    var cf = extern struct { channel: i32 }{ .channel = @intCast(p.chid) };
    try expectEqual(@as(i64, 0), r.callDir(1, drm.NOUVEAU_CHANNEL_FREE, std.mem.asBytes(&cf), drm.IOC_W));
    try expectEqual(@as(i64, -drm.ENOENT), r.callDir(1, drm.NOUVEAU_CHANNEL_FREE, std.mem.asBytes(&cf), drm.IOC_W));
    const again = try nvkStart(r, 1, drm.FIFO_ENGINE_GR);
    try expectEqual(@as(i64, 0), exec(r, 1, again, &.{p.release(64, 5)}, &.{}, &.{}));
    r.settle();
    try expectEqual(@as(u32, 5), p.sem());
    r.dropHandles();
    r.d.close(1);
    r.d.close(2);
    try r.empty();
}

test "nvidia drm: closing a file with work pending signals its fences with ENODEV and frees everything" {
    const r = try Rig.init();
    defer r.deinit();
    var p = try Pushing.init(r, 1, drm.FIFO_ENGINE_GR);
    defer p.deinit(r);
    _ = try nvkStart(r, 1, drm.FIFO_ENGINE_CE);
    const a = r.k.newSyncobj();
    r.c.model.hold = true;
    try expectEqual(@as(i64, 0), exec(r, 1, p.chid, &.{p.release(0, 1)}, &.{}, &.{.{ .flags = 0, .handle = a, .timeline_value = 0 }}));
    r.d.close(1);
    r.d.flushSignals();
    try expectEqual(@as(i32, -drm.ENODEV), r.k.fenceOf(a, 0).?.err);
    // The buffers stay the kernel's until it lets go of them.
    try expect(r.d.buffers() > 0);
    r.dropHandles();
    r.c.model.hold = false;
    r.c.model.run();
    try r.empty();
}

test "nvidia drm: 400 random requests over files, buffers, binds, execs and faults end with nothing held" {
    const r = try Rig.init();
    defer r.deinit();
    var rng = std.Random.DefaultPrng.init(0xd7a5);
    const rand = rng.random();
    const Files = 3;
    var open: [Files]bool = @splat(false);
    var pushing: [Files]?Pushing = @splat(null);
    var handles: std.ArrayList(u32) = .empty;
    defer handles.deinit(gpa);
    for (0..400) |n| {
        const fi = rand.uintLessThan(usize, Files);
        const file: u64 = fi + 1;
        switch (rand.uintLessThan(u32, 12)) {
            0 => if (!open[fi]) {
                pushing[fi] = Pushing.init(r, file, if (rand.boolean()) drm.FIFO_ENGINE_GR else drm.FIFO_ENGINE_CE) catch |e| return e;
                open[fi] = true;
            },
            1 => if (open[fi]) {
                r.d.close(file);
                r.d.flushSignals();
                pushing[fi].?.deinit(r);
                pushing[fi] = null;
                open[fi] = false;
            },
            2, 3 => if (open[fi]) {
                var g: drm.GemNew = .{ .info = .{ .size = 0x1000 * (1 + rand.uintLessThan(u64, 4)), .domain = if (rand.boolean()) drm.GEM_DOMAIN_VRAM else drm.GEM_DOMAIN_GART } };
                if (r.callT(file, drm.NOUVEAU_GEM_NEW, &g) == 0) try handles.append(gpa, g.info.handle);
            },
            4, 5 => if (open[fi] and handles.items.len > 0) {
                const h = handles.items[rand.uintLessThan(usize, handles.items.len)];
                const op: drm.BindOp = .{
                    .op = if (rand.uintLessThan(u32, 3) == 0) drm.BIND_OP_UNMAP else drm.BIND_OP_MAP,
                    .flags = 0,
                    .handle = h,
                    .pad = 0,
                    .addr = (1 << 35) + 0x1000 * rand.uintLessThan(u64, 32),
                    .bo_offset = 0,
                    .range = 0x1000 * (1 + rand.uintLessThan(u64, 2)),
                };
                const res = bind(r, file, &.{op}, if (rand.boolean()) drm.BIND_RUN_ASYNC else 0, &.{}, &.{});
                try expect(res == 0 or res == -drm.EINVAL or res == -drm.ENOENT);
            },
            6, 7, 8 => if (pushing[fi]) |*p| {
                const so = r.k.newSyncobj();
                const res = exec(r, file, p.chid, &.{p.release(64 * rand.uintLessThan(usize, 16), @intCast(n))}, &.{}, &.{.{ .flags = 0, .handle = so, .timeline_value = 0 }});
                try expect(res == 0 or res == -drm.ENODEV);
            },
            9 => if (pushing[fi]) |*p| {
                _ = exec(r, file, p.chid, &.{.{ .va = 1 << 39, .va_len = 8, .flags = 0 }}, &.{}, &.{});
            },
            10 => r.c.model.hold = rand.boolean(),
            else => if (handles.items.len > 0 and rand.uintLessThan(u32, 3) == 0) {
                const i = rand.uintLessThan(usize, handles.items.len);
                const h = handles.swapRemove(i);
                if (r.k.handles.fetchRemove(h)) |e| r.d.release(e.value);
            },
        }
        if (!r.c.model.hold) r.settle();
        try expectEqual(@as(u32, 0), r.k.bad);
    }
    r.c.model.hold = false;
    for (0..Files) |fi| if (open[fi]) {
        r.d.close(fi + 1);
        pushing[fi].?.deinit(r);
    };
    r.settle();
    r.dropHandles();
    try r.empty();
}

/// Fills the channel's ring with work of 100 pushes each while the
/// engine is held, each begun in `slot`: the answer of the first that
/// did not fit (held), and how many fit.
fn fillRing(r: *Rig, slot: u32, p: *Pushing, value: u32) !struct { a: drm.Answer, n: u32 } {
    const pushes: [100]drm.ExecPush = @splat(p.release(0, value));
    var n: u32 = 0;
    while (true) : (n += 1) {
        const a = r.execBegin(slot, 1, p.chid, &pushes, &.{});
        if (a.kind == .hold) return .{ .a = a, .n = n };
        try expectEqual(@as(i64, 0), a.result);
        try expect(n < 20);
    }
}

test "nvidia drm: EXEC on a full ring is held, not waited for; it runs in its turn once there is room" {
    const r = try Rig.init();
    defer r.deinit();
    var p = try Pushing.init(r, 1, drm.FIFO_ENGINE_GR);
    r.c.model.hold = true;
    const t0 = r.c.m().now;
    const full = try fillRing(r, 3, &p, 111);
    // 1023 entries, 101 for each: ten fit. Holding the eleventh took no
    // time of the driver's one thread (the clock here steps as it is read).
    try expectEqual(@as(u32, 10), full.n);
    try expectEqual(@as(u32, 10), r.d.jobsPending());
    try expect(r.c.m().now - t0 < 1000);
    // Work that would fit is held behind it: a channel's work runs in the
    // order it came.
    const so = r.k.newSyncobj();
    const small = r.execBegin(4, 1, p.chid, &.{p.release(64, 222)}, &.{.{ .flags = 0, .handle = so, .timeline_value = 0 }});
    try expect(small.kind == .hold);
    r.d.service();
    try expect(r.d.takeDone() == null);
    try expectEqual(@as(u32, 10), r.d.jobsPending());
    // Another file's channel is not held up.
    var q = try Pushing.init(r, 2, drm.FIFO_ENGINE_GR);
    try expectEqual(@as(i64, 0), exec(r, 2, q.chid, &.{q.release(0, 5)}, &.{}, &.{}));
    // The engine runs: room, and both go out, the first first.
    r.c.model.hold = false;
    r.c.model.run();
    r.d.service();
    var answered: u32 = 0;
    while (r.d.takeDone()) |x| : (answered += 1) {
        try expect(x.slot == 3 or x.slot == 4);
        try expectEqual(@as(i64, 0), x.answer.result);
        try expectEqual(@as(u32, if (x.slot == 4) 1 else 0), x.answer.n_signals);
        r.taken(&x.answer);
    }
    try expectEqual(@as(u32, 2), answered);
    try expectEqual(@as(u32, 2), r.d.jobsPending());
    r.settle();
    try expectEqual(@as(u32, 222), p.sem());
    try expect(r.k.fenceOf(so, 0).?.signalled);
    try expectEqual(@as(u32, 0), r.d.jobsPending());
    // A ring that stays full: EBUSY once the hold's time is up, and the
    // work never runs.
    r.c.model.hold = true;
    const again = try fillRing(r, 3, &p, 333);
    try expectEqual(@as(u32, 10), again.n);
    r.d.service();
    try expect(r.d.takeDone() == null);
    r.c.m().now += drm.HOLD_US;
    r.d.service();
    const late = r.d.takeDone().?;
    try expectEqual(@as(u32, 3), late.slot);
    try expectEqual(@as(i64, -drm.EBUSY), late.answer.result);
    try expectEqual(@as(u32, 0), late.answer.n_signals);
    // Held work whose channel is freed, or whose file is closed, is
    // answered ENODEV.
    const third = r.execBegin(5, 1, p.chid, &@as([100]drm.ExecPush, @splat(p.release(0, 444))), &.{});
    try expect(third.kind == .hold);
    var free: extern struct { channel: i32 } = .{ .channel = @intCast(p.chid) };
    try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_CHANNEL_FREE, &free));
    const gone = r.d.takeDone().?;
    try expectEqual(@as(u32, 5), gone.slot);
    try expectEqual(@as(i64, -drm.ENODEV), gone.answer.result);
    r.d.flushSignals();
    r.c.model.hold = false;
    r.settle();
    r.dropHandles();
    r.d.close(1);
    r.d.close(2);
    p.deinit(r);
    q.deinit(r);
    try r.empty();
}

test "nvidia drm: one file takes at most half the pending work and half the buffers" {
    const r = try Rig.init();
    defer r.deinit();
    var p = try Pushing.init(r, 1, drm.FIFO_ENGINE_GR);
    var q = try Pushing.init(r, 2, drm.FIFO_ENGINE_GR);
    r.c.model.hold = true;
    // Work with no pushes takes one entry of the ring: the file's share
    // of the pending work is full before its ring is.
    for (0..drm.MAX_FILE_JOBS) |_| try expectEqual(@as(i64, 0), exec(r, 1, p.chid, &.{}, &.{}, &.{}));
    try expectEqual(@as(u32, drm.MAX_FILE_JOBS), r.d.jobsPending());
    const so = r.k.newSyncobj();
    const over = r.execBegin(7, 1, p.chid, &.{}, &.{.{ .flags = 0, .handle = so, .timeline_value = 0 }});
    try expect(over.kind == .hold);
    // The other file's work goes out.
    try expectEqual(@as(i64, 0), exec(r, 2, q.chid, &.{q.release(0, 9)}, &.{}, &.{}));
    try expectEqual(@as(u32, drm.MAX_FILE_JOBS + 1), r.d.jobsPending());
    r.c.model.hold = false;
    r.settle();
    const x = r.d.takeDone().?;
    try expectEqual(@as(u32, 7), x.slot);
    try expectEqual(@as(i64, 0), x.answer.result);
    r.taken(&x.answer);
    r.settle();
    try expect(r.k.fenceOf(so, 0).?.signalled);
    try expectEqual(@as(u32, 9), q.sem());
    // Buffers: the file's 512 (it has one already, its push buffer), then
    // ENOMEM for it alone.
    var made: u32 = 1;
    while (made < drm.MAX_FILE_BUFFERS) : (made += 1) _ = try gemNew(r, 1, 0x1000, drm.GEM_DOMAIN_VRAM);
    var g: drm.GemNew = .{ .info = .{ .size = 0x1000, .domain = drm.GEM_DOMAIN_VRAM } };
    try expectEqual(@as(i64, -drm.ENOMEM), r.callT(1, drm.NOUVEAU_GEM_NEW, &g));
    g = .{ .info = .{ .size = 0x1000, .domain = drm.GEM_DOMAIN_GART } };
    try expectEqual(@as(i64, -drm.ENOMEM), r.callT(1, drm.NOUVEAU_GEM_NEW, &g));
    _ = try gemNew(r, 2, 0x1000, drm.GEM_DOMAIN_VRAM);
    try expectEqual(@as(u32, drm.MAX_FILE_BUFFERS + 2), r.d.buffers());
    // A file's channels are its own eight.
    var ca: drm.ChannelAlloc = .{ .fb_ctxdma_handle = 0xffff_ffff, .tt_ctxdma_handle = drm.FIFO_ENGINE_CE };
    for (1..drm.MAX_CHANNELS) |_| try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_CHANNEL_ALLOC, &ca));
    try expectEqual(@as(i64, -drm.ENOSPC), r.callT(1, drm.NOUVEAU_CHANNEL_ALLOC, &ca));
    try expectEqual(@as(i64, 0), r.callT(2, drm.NOUVEAU_CHANNEL_ALLOC, &ca));
    r.dropHandles();
    r.d.close(1);
    r.d.close(2);
    p.deinit(r);
    q.deinit(r);
    try r.empty();
}

test "nvidia drm: a file closed while its GEM_CPU_PREP is held: the request is answered" {
    const r = try Rig.init();
    defer r.deinit();
    var p = try Pushing.init(r, 1, drm.FIFO_ENGINE_GR);
    r.c.model.hold = true;
    try expectEqual(@as(i64, 0), exec(r, 1, p.chid, &.{p.release(0, 1)}, &.{}, &.{}));
    const gh = blk: {
        var it = r.k.handles.iterator();
        break :blk it.next().?.key_ptr.*;
    };
    const cp: drm.GemCpuPrep = .{ .handle = gh, .flags = 0 };
    const a = r.begin(9, 1, drm.NOUVEAU_GEM_CPU_PREP, std.mem.asBytes(&cp), drm.IOC_W);
    try expect(a.kind == .hold);
    r.d.service();
    try expect(r.d.takeDone() == null);
    r.d.close(1);
    const x = r.d.takeDone().?;
    try expectEqual(@as(u32, 9), x.slot);
    try expectEqual(@as(i64, -drm.ENODEV), x.answer.result);
    try expect(r.d.takeDone() == null);
    r.d.flushSignals();
    r.c.model.hold = false;
    r.settle();
    r.dropHandles();
    p.deinit(r);
    try r.empty();
}

test "nvidia drm: a VM_BIND that fails part way leaves the address space as it found it" {
    const r = try Rig.init();
    defer r.deinit();
    try expectEqual(@as(i32, 0), r.d.open(1));
    var vi: drm.VmInit = .{ .kernel_managed_addr = 0, .kernel_managed_size = 1 << 32 };
    try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_VM_INIT, &vi));
    const g1 = try gemNew(r, 1, 0x4000, drm.GEM_DOMAIN_GART);
    const g2 = try gemNew(r, 1, 0x4000, drm.GEM_DOMAIN_VRAM);
    const b1 = r.d.bo(r.k.handles.get(g1.info.handle).?).?;
    const b2 = r.d.bo(r.k.handles.get(g2.info.handle).?).?;
    const client = r.d.fileOf(1).?.vas.client;
    const A: u64 = 1 << 33;
    const B: u64 = 1 << 34;
    const C: u64 = 1 << 35;
    const R: u64 = 1 << 36;
    const map = drm.BIND_OP_MAP;
    const unmap = drm.BIND_OP_UNMAP;
    try expectEqual(@as(i64, 0), bind(r, 1, &.{.{ .op = map, .flags = 3, .handle = g1.info.handle, .pad = 0, .addr = A, .bo_offset = 0, .range = 0x4000 }}, 0, &.{}, &.{}));
    try expectEqual(@as(u32, 1), b1.maps);
    // The middle of it unmapped, the other buffer mapped twice, a sparse
    // region made, then a map the page tables have no memory for.
    r.c.stub.map_fail_va = C;
    const ops = [_]drm.BindOp{
        .{ .op = unmap, .flags = 0, .handle = 0, .pad = 0, .addr = A + 0x1000, .bo_offset = 0, .range = 0x2000 },
        .{ .op = map, .flags = 0, .handle = g2.info.handle, .pad = 0, .addr = B, .bo_offset = 0, .range = 0x4000 },
        .{ .op = map, .flags = 0, .handle = g2.info.handle, .pad = 0, .addr = A + 0x1000, .bo_offset = 0x1000, .range = 0x1000 },
        .{ .op = map, .flags = drm.BIND_SPARSE, .handle = 0, .pad = 0, .addr = R, .bo_offset = 0, .range = 0x10000 },
        .{ .op = map, .flags = 0, .handle = g2.info.handle, .pad = 0, .addr = C, .bo_offset = 0, .range = 0x1000 },
    };
    try expectEqual(@as(i64, -drm.ENOMEM), bind(r, 1, &ops, 0, &.{}, &.{}));
    // As before: one mapping in the list, the whole of it mapped to the
    // first buffer with its kind, nothing of the second, no region.
    try expectEqual(@as(usize, 1), r.d.mappings(1).len);
    try expectEqual(A, r.d.mappings(1)[0].va);
    try expectEqual(@as(u64, 0x4000), r.d.mappings(1)[0].range);
    try expectEqual(@as(u32, 1), b1.maps);
    try expectEqual(@as(u32, 0), b2.maps);
    var off: u64 = 0;
    while (off < 0x4000) : (off += 0x1000) {
        const mp = r.c.stub.mappingAt(client, A + off).?;
        try expectEqual(b1.sys_iova + off, mp.target.sys + (A + off - mp.va));
        try expectEqual(@as(u8, 3), mp.flags.kind);
    }
    try expect(r.c.stub.mappingAt(client, B) == null);
    try expect(r.c.stub.mappingAt(client, C) == null);
    try expectEqual(@as(i64, 0), bind(r, 1, &.{.{ .op = map, .flags = drm.BIND_SPARSE, .handle = 0, .pad = 0, .addr = R, .bo_offset = 0, .range = 0x10000 }}, 0, &.{}, &.{}));
    // A region the failed request freed is back, with what was mapped in
    // it.
    try expectEqual(@as(i64, 0), bind(r, 1, &.{.{ .op = map, .flags = 0, .handle = g2.info.handle, .pad = 0, .addr = R + 0x2000, .bo_offset = 0, .range = 0x2000 }}, 0, &.{}, &.{}));
    const ops2 = [_]drm.BindOp{
        .{ .op = unmap, .flags = drm.BIND_SPARSE, .handle = 0, .pad = 0, .addr = R, .bo_offset = 0, .range = 0x10000 },
        .{ .op = map, .flags = 0, .handle = g2.info.handle, .pad = 0, .addr = C, .bo_offset = 0, .range = 0x1000 },
    };
    try expectEqual(@as(i64, -drm.ENOMEM), bind(r, 1, &ops2, 0, &.{}, &.{}));
    try expectEqual(@as(i64, -drm.EEXIST), bind(r, 1, &.{.{ .op = map, .flags = drm.BIND_SPARSE, .handle = 0, .pad = 0, .addr = R, .bo_offset = 0, .range = 0x10000 }}, 0, &.{}, &.{}));
    try expect(r.c.stub.mappingAt(client, R + 0x3000) != null);
    try expectEqual(@as(u32, 1), b2.maps);
    try expectEqual(@as(usize, 2), r.d.mappings(1).len);
    // A buffer the kernel let go of, whose one mapping the failed
    // request took out: not freed under it, mapped again.
    r.d.release(b1.id);
    _ = r.k.handles.remove(g1.info.handle);
    const ops3 = [_]drm.BindOp{
        .{ .op = unmap, .flags = 0, .handle = 0, .pad = 0, .addr = A, .bo_offset = 0, .range = 0x4000 },
        .{ .op = map, .flags = 0, .handle = g2.info.handle, .pad = 0, .addr = C, .bo_offset = 0, .range = 0x1000 },
    };
    try expectEqual(@as(i64, -drm.ENOMEM), bind(r, 1, &ops3, 0, &.{}, &.{}));
    try expectEqual(@as(u32, 2), r.d.buffers());
    try expect(r.c.stub.mappingAt(client, A + 0x3000) != null);
    // The same without the failure: done, and the buffer freed with its
    // last mapping.
    r.c.stub.map_fail_va = null;
    try expectEqual(@as(i64, 0), bind(r, 1, &ops3, 0, &.{}, &.{}));
    try expectEqual(@as(u32, 1), r.d.buffers());
    try expect(r.c.stub.mappingAt(client, A) == null);
    r.dropHandles();
    r.d.close(1);
    try r.empty();
}

test "nvidia drm: hostile numbers in every request are refused with an error, none overflows" {
    const r = try Rig.init();
    defer r.deinit();
    const max64 = std.math.maxInt(u64);
    const max32 = std.math.maxInt(u32);
    const page_top = max64 & ~@as(u64, 0xfff);
    const E = struct {
        const inval: i64 = -drm.EINVAL;
        const noent: i64 = -drm.ENOENT;
        const big: i64 = -drm.E2BIG;
        const nomem: i64 = -drm.ENOMEM;
    };
    try expectEqual(@as(i32, 0), r.d.open(1));
    // VM_INIT: a range that wraps, one past 47 bits, one past the 40 bits
    // a ring's address has, one not of pages.
    for ([_][2]u64{
        .{ max64, 1 },              .{ page_top, 0x2000 },           .{ 0x1000, max64 },
        .{ 0, (1 << 47) + 0x1000 }, .{ (1 << 40) - 0x1000, 0x2000 }, .{ 1 << 40, 0x1000 },
        .{ 0, (1 << 40) + 0x1000 }, .{ 0x800, 0x1000 },              .{ 0, 0x1800 },
    }) |c| {
        var vi: drm.VmInit = .{ .kernel_managed_addr = c[0], .kernel_managed_size = c[1] };
        try expectEqual(E.inval, r.callT(1, drm.NOUVEAU_VM_INIT, &vi));
    }
    // NVK's own range, which ends at 2^40 exactly.
    var vi: drm.VmInit = .{ .kernel_managed_addr = 1 << 39, .kernel_managed_size = 1 << 39 };
    try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_VM_INIT, &vi));
    var ca: drm.ChannelAlloc = .{ .fb_ctxdma_handle = 0xffff_ffff, .tt_ctxdma_handle = 0xdead };
    try expectEqual(E.inval, r.callT(1, drm.NOUVEAU_CHANNEL_ALLOC, &ca));
    ca.tt_ctxdma_handle = drm.FIFO_ENGINE_GR;
    try expectEqual(@as(i64, 0), r.callT(1, drm.NOUVEAU_CHANNEL_ALLOC, &ca));
    const chid: u32 = @intCast(ca.channel);
    // The ring and the semaphore are in the range, below 2^40.
    const live = r.d.fileOf(1).?.channels[0].?;
    try expect(live.ring_va >= (1 << 39) and live.ring_va + ch.RING_SIZE <= (1 << 40));
    // GETPARAM, GEM_NEW, GEM_INFO, GEM_CPU_PREP, GEM_PUSHBUF, CHANNEL_FREE.
    var gp: drm.GetParam = .{ .param = max64, .value = max64 };
    try expectEqual(E.inval, r.callT(1, drm.NOUVEAU_GETPARAM, &gp));
    for ([_]struct { size: u64, domain: u32, alignment: u32, err: i64 }{
        .{ .size = 0, .domain = drm.GEM_DOMAIN_GART, .alignment = 0, .err = E.inval },
        .{ .size = max64, .domain = drm.GEM_DOMAIN_GART, .alignment = 0, .err = E.inval },
        .{ .size = (1 << 47) + 1, .domain = drm.GEM_DOMAIN_VRAM, .alignment = 0, .err = E.inval },
        .{ .size = 0x1000, .domain = 0, .alignment = 0, .err = E.inval },
        .{ .size = 0x1000, .domain = max32 & ~@as(u32, 6), .alignment = 0, .err = E.inval },
        .{ .size = 0x1000, .domain = drm.GEM_DOMAIN_GART, .alignment = 3, .err = E.inval },
        .{ .size = 0x1000, .domain = drm.GEM_DOMAIN_GART, .alignment = max32, .err = E.inval },
        // More than the card has, or reaches: no memory, and the kernel
        // is not asked.
        .{ .size = 1 << 47, .domain = drm.GEM_DOMAIN_GART, .alignment = 0, .err = E.nomem },
        .{ .size = 1 << 47, .domain = drm.GEM_DOMAIN_VRAM | drm.GEM_DOMAIN_GART, .alignment = 1 << 31, .err = E.nomem },
        .{ .size = (1 << 47) - 1, .domain = drm.GEM_DOMAIN_VRAM, .alignment = 0, .err = E.nomem },
        .{ .size = 0x1000, .domain = drm.GEM_DOMAIN_VRAM, .alignment = 1 << 31, .err = E.nomem },
    }) |c| {
        var g: drm.GemNew = .{ .info = .{ .size = c.size, .domain = c.domain }, .alignment = c.alignment };
        try expectEqual(c.err, r.callT(1, drm.NOUVEAU_GEM_NEW, &g));
    }
    try expectEqual(@as(u32, 0), r.d.buffers());
    var gi: drm.GemInfo = .{ .handle = max32 };
    try expectEqual(E.noent, r.callT(1, drm.NOUVEAU_GEM_INFO, &gi));
    var cp: drm.GemCpuPrep = .{ .handle = max32, .flags = max32 };
    try expectEqual(E.noent, r.callDir(1, drm.NOUVEAU_GEM_CPU_PREP, std.mem.asBytes(&cp), drm.IOC_W));
    var pb: drm.GemPushbuf = .{ .channel = max32, .nr_buffers = max32, .buffers = max64, .nr_relocs = max32, .nr_push = max32, .relocs = max64, .push = max64 };
    try expectEqual(@as(i64, -drm.ENOSYS), r.callT(1, drm.NOUVEAU_GEM_PUSHBUF, &pb));
    for ([_]i32{ -1, std.math.minInt(i32), std.math.maxInt(i32), 1, 63, 64 }) |c| {
        var cf: extern struct { channel: i32 } = .{ .channel = c };
        try expectEqual(E.noent, r.callT(1, drm.NOUVEAU_CHANNEL_FREE, &cf));
    }
    // NVIF: a header cut short, versions, routes and types it has not,
    // more classes asked for than the request holds, tokens no channel
    // has, a class number below zero, a method's body of another size.
    var short: [8]u8 = @splat(0xff);
    try expectEqual(E.inval, r.call(1, drm.NOUVEAU_NVIF, &short));
    const H = drm.NvifIoctl;
    var hdr: H = .{ .version = 1, .type = drm.NVIF_NEW, .pad = @splat(0), .owner = 0, .route = 0, .token = 0, .object = 0 };
    try expectEqual(E.inval, r.callT(1, drm.NOUVEAU_NVIF, &hdr));
    hdr = .{ .version = 0, .type = drm.NVIF_NEW, .pad = @splat(0), .owner = 0, .route = 7, .token = 0, .object = 0 };
    try expectEqual(E.inval, r.callT(1, drm.NOUVEAU_NVIF, &hdr));
    hdr = .{ .version = 0, .type = 0xff, .pad = @splat(0), .owner = 0, .route = 0, .token = max64, .object = max64 };
    try expectEqual(E.inval, r.callT(1, drm.NOUVEAU_NVIF, &hdr));
    var sc: extern struct { h: H, s: drm.NvifSclass, o: [2]drm.NvifOclass } = .{
        .h = .{ .version = 0, .type = drm.NVIF_SCLASS, .pad = @splat(0), .owner = 0, .route = 0xff, .token = chid, .object = 0 },
        .s = .{ .version = 0, .count = 255, .pad = @splat(0) },
        .o = std.mem.zeroes([2]drm.NvifOclass),
    };
    try expectEqual(E.inval, r.callT(1, drm.NOUVEAU_NVIF, &sc));
    sc.s.count = 2;
    sc.h.token = max64;
    try expectEqual(E.inval, r.callT(1, drm.NOUVEAU_NVIF, &sc));
    sc.h.token = (@as(u64, 1) << 32) | chid;
    try expectEqual(E.inval, r.callT(1, drm.NOUVEAU_NVIF, &sc));
    var no: extern struct { h: H, n: drm.NvifNew } = .{
        .h = .{ .version = 0, .type = drm.NVIF_NEW, .pad = @splat(0), .owner = 0, .route = 0xff, .token = chid, .object = 0 },
        .n = .{ .version = 0, .pad = @splat(0), .route = 0, .token = 0, .object = max64, .handle = max32, .oclass = std.math.minInt(i32) },
    };
    try expectEqual(E.inval, r.callT(1, drm.NOUVEAU_NVIF, &no));
    no.n.oclass = std.math.maxInt(i32);
    try expectEqual(@as(i64, -drm.ENODEV), r.callT(1, drm.NOUVEAU_NVIF, &no));
    no.h.token = max64;
    try expectEqual(E.inval, r.callT(1, drm.NOUVEAU_NVIF, &no));
    var mt: extern struct { h: H, m: drm.NvifMthd, body: [8]u8 } = .{
        .h = .{ .version = 0, .type = drm.NVIF_MTHD, .pad = @splat(0), .owner = 0, .route = 0, .token = 0, .object = max64 },
        .m = .{ .version = 0, .method = 0xff, .pad = @splat(0) },
        .body = @splat(0xff),
    };
    try expectEqual(E.inval, r.callT(1, drm.NOUVEAU_NVIF, &mt));
    // VM_BIND: counts no request holds, flags it has not, and ops whose
    // address, range and offset wrap or leave the address space.
    const g = try gemNew(r, 1, 0x4000, drm.GEM_DOMAIN_GART);
    const h = g.info.handle;
    var one: [1]drm.BindOp = undefined;
    var vb: drm.VmBind = .{ .op_count = max32, .flags = 0, .wait_count = 0, .sig_count = 0, .wait_ptr = 0, .sig_ptr = 0, .op_ptr = @intFromPtr(&one) };
    try expectEqual(E.big, r.callT(1, drm.NOUVEAU_VM_BIND, &vb));
    vb = .{ .op_count = 1, .flags = drm.BIND_RUN_ASYNC, .wait_count = max32, .sig_count = 0, .wait_ptr = max64, .sig_ptr = 0, .op_ptr = @intFromPtr(&one) };
    try expectEqual(E.big, r.callT(1, drm.NOUVEAU_VM_BIND, &vb));
    vb = .{ .op_count = 1, .flags = drm.BIND_RUN_ASYNC, .wait_count = 0, .sig_count = max32, .wait_ptr = 0, .sig_ptr = max64, .op_ptr = @intFromPtr(&one) };
    try expectEqual(E.big, r.callT(1, drm.NOUVEAU_VM_BIND, &vb));
    vb = .{ .op_count = 1, .flags = max32, .wait_count = 0, .sig_count = 0, .wait_ptr = 0, .sig_ptr = 0, .op_ptr = @intFromPtr(&one) };
    try expectEqual(E.inval, r.callT(1, drm.NOUVEAU_VM_BIND, &vb));
    const A: u64 = 1 << 41;
    for ([_]drm.BindOp{
        .{ .op = drm.BIND_OP_MAP, .flags = 0, .handle = h, .pad = 0, .addr = page_top, .bo_offset = 0, .range = 0x2000 },
        .{ .op = drm.BIND_OP_MAP, .flags = 0, .handle = h, .pad = 0, .addr = page_top, .bo_offset = 0, .range = 0x1000 },
        .{ .op = drm.BIND_OP_MAP, .flags = 0, .handle = h, .pad = 0, .addr = A, .bo_offset = 0, .range = page_top },
        .{ .op = drm.BIND_OP_MAP, .flags = 0, .handle = h, .pad = 0, .addr = A, .bo_offset = page_top, .range = 0x1000 },
        .{ .op = drm.BIND_OP_MAP, .flags = 0, .handle = h, .pad = 0, .addr = A, .bo_offset = 0x3000, .range = page_top },
        .{ .op = drm.BIND_OP_MAP, .flags = 0, .handle = h, .pad = 0, .addr = A, .bo_offset = page_top, .range = page_top },
        .{ .op = drm.BIND_OP_MAP, .flags = 0, .handle = h, .pad = 0, .addr = (1 << 47) - 0x1000, .bo_offset = 0, .range = 0x2000 },
        .{ .op = drm.BIND_OP_MAP, .flags = max32, .handle = h, .pad = 0, .addr = A, .bo_offset = 0, .range = 0x1000 },
        .{ .op = drm.BIND_OP_MAP, .flags = drm.BIND_SPARSE, .handle = 0, .pad = 0, .addr = page_top, .bo_offset = 0, .range = page_top },
        .{ .op = drm.BIND_OP_MAP, .flags = drm.BIND_SPARSE, .handle = 0, .pad = 0, .addr = 1 << 46, .bo_offset = 0, .range = 1 << 47 },
        .{ .op = drm.BIND_OP_UNMAP, .flags = 0, .handle = 0, .pad = 0, .addr = page_top, .bo_offset = 0, .range = page_top },
        .{ .op = drm.BIND_OP_UNMAP, .flags = 0, .handle = 0, .pad = 0, .addr = 0x1000, .bo_offset = 0, .range = max64 },
        .{ .op = drm.BIND_OP_UNMAP, .flags = drm.BIND_SPARSE, .handle = 0, .pad = 0, .addr = 1 << 47, .bo_offset = 0, .range = 0x1000 },
        .{ .op = max32, .flags = 0, .handle = h, .pad = 0, .addr = A, .bo_offset = 0, .range = 0x1000 },
        // In the kernel's range.
        .{ .op = drm.BIND_OP_UNMAP, .flags = 0, .handle = 0, .pad = 0, .addr = 0, .bo_offset = 0, .range = 1 << 47 },
    }) |op| {
        one[0] = op;
        try expectEqual(E.inval, bind(r, 1, &one, 0, &.{}, &.{}));
    }
    try expectEqual(@as(usize, 0), r.d.mappings(1).len);
    // An unmap of everything outside the kernel's range, with nothing
    // mapped: done at once.
    try expectEqual(@as(i64, 0), bind(r, 1, &.{.{ .op = drm.BIND_OP_UNMAP, .flags = 0, .handle = 0, .pad = 0, .addr = 1 << 40, .bo_offset = 0, .range = (1 << 47) - (1 << 40) }}, 0, &.{}, &.{}));
    // EXEC: counts no request holds, a channel it has not, and pushes
    // whose address and length wrap, are not words, or are past what a
    // GPFIFO entry says.
    var push: [1]drm.ExecPush = undefined;
    var ex: drm.Exec = .{ .channel = chid, .push_count = max32, .wait_count = 0, .sig_count = 0, .wait_ptr = 0, .sig_ptr = 0, .push_ptr = @intFromPtr(&push) };
    try expectEqual(E.inval, r.callT(1, drm.NOUVEAU_EXEC, &ex));
    ex = .{ .channel = chid, .push_count = 1, .wait_count = max32, .sig_count = 0, .wait_ptr = max64, .sig_ptr = 0, .push_ptr = @intFromPtr(&push) };
    try expectEqual(E.big, r.callT(1, drm.NOUVEAU_EXEC, &ex));
    ex = .{ .channel = chid, .push_count = 1, .wait_count = 0, .sig_count = max32, .wait_ptr = 0, .sig_ptr = max64, .push_ptr = @intFromPtr(&push) };
    try expectEqual(E.big, r.callT(1, drm.NOUVEAU_EXEC, &ex));
    ex = .{ .channel = max32, .push_count = 0, .wait_count = 0, .sig_count = 0, .wait_ptr = 0, .sig_ptr = 0, .push_ptr = 0 };
    try expectEqual(E.noent, r.callT(1, drm.NOUVEAU_EXEC, &ex));
    for ([_]drm.ExecPush{
        .{ .va = max64 - 3, .va_len = 8, .flags = 0 },
        .{ .va = max64 & ~@as(u64, 3), .va_len = max32 & ~@as(u32, 3), .flags = 0 },
        .{ .va = max64, .va_len = max32, .flags = max32 },
        .{ .va = 1 << 63, .va_len = 4, .flags = 0 },
        .{ .va = (1 << 40) - 4, .va_len = 8, .flags = 0 },
        .{ .va = 1 << 40, .va_len = 0, .flags = 0 },
        .{ .va = 0x1000, .va_len = 1 << 23, .flags = 0 },
        .{ .va = 0x1000, .va_len = 4, .flags = 2 },
        .{ .va = 0x1001, .va_len = 4, .flags = 0 },
        .{ .va = 0x1000, .va_len = 5, .flags = 1 },
    }) |p| {
        push[0] = p;
        try expectEqual(E.inval, exec(r, 1, chid, &push, &.{}, &.{}));
    }
    try expectEqual(@as(u32, 0), r.d.jobsPending());
    try expectEqual(@as(u32, 0), live.put);
    // A number nouveau has not; a request not DRM's.
    try expectEqual(E.inval, r.callT(1, 0x3f, &gp));
    {
        var req: drm.Request = .{ .slot = 0, .file = 1, .cmd = max32, .round = 0, .data = r.data };
        var a: drm.Answer = .{};
        r.d.ioctl(&req, &a);
        try expectEqual(@as(i64, -drm.ENOTTY), a.result);
        req.cmd = 0;
        r.d.ioctl(&req, &a);
        try expectEqual(@as(i64, -drm.ENOTTY), a.result);
        // A round past the last, a slot past the table.
        req = .{ .slot = max32, .file = 1, .cmd = drm.ioctlNumber(drm.NOUVEAU_GEM_INFO, @sizeOf(drm.GemInfo), drm.IOC_RW), .round = max32 - 1, .data = r.data };
        r.d.ioctl(&req, &a);
        try expect(a.kind == .done and a.result < 0);
    }
    // The file works as before.
    try expectEqual(@as(i64, 0), exec(r, 1, chid, &.{}, &.{}, &.{}));
    r.settle();
    r.dropHandles();
    r.d.close(1);
    try r.empty();
}

test "nvidia drm: the GPU's timer is read a bounded number of times" {
    const Flaky = struct {
        reads: u32 = 0,
        steady_after: u32,
        pub fn r32(x: *@This(), reg: u32) u32 {
            x.reads += 1;
            if (reg == nv.regs.PTIMER_TIME_0) return 0x1111;
            return if (x.reads > x.steady_after) 0x77 else x.reads;
        }
    };
    // High, low, high: the same twice, done.
    var calm: Flaky = .{ .steady_after = 0 };
    try expectEqual(@as(u64, 0x77_0000_1111), drm.timerRead(&calm));
    try expectEqual(@as(u32, 3), calm.reads);
    // A carry between the reads: once more.
    var carry: Flaky = .{ .steady_after = 2 };
    try expectEqual(@as(u64, 0x77_0000_1111), drm.timerRead(&carry));
    try expectEqual(@as(u32, 5), carry.reads);
    // A high word that never reads the same twice: given up on.
    var gone: Flaky = .{ .steady_after = 1 << 30 };
    _ = drm.timerRead(&gone);
    try expectEqual(@as(u32, 1 + 2 * drm.PTIMER_TRIES), gone.reads);
}
