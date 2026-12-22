//! The GB20x' whole driver once GSP-RM runs (`src/drivers/nvidia_card.zig`)
//! against the card's model with every part joined: its VRAM one memory
//!     while (it.next()) |f| try expect(f.signalled and f.err == 0);|f| try expect(f.signalled and f.err == 0);ile that BAR 1's aperture maps where the driver's BAR 1 tables say
//! (`nvidia_vram_model.zig`, flat), the channels' engines reading the
//! address spaces through the driver's own page tables
//! (`nvidia_chan_model.zig`), and the display reading its push buffers,
//! notifiers and surfaces from that VRAM (`nvidia_disp_model.zig`). A
//! stand-in for the kernel serves the render node's rings
//! (`nvidia_node.zig`) as the kernel's served node does, round by round.
//!
//! The boot, the memory, a channel's work submitted through the node and
//! its result read back through BAR 1, a mode set and a flip with the
//! picture copied into VRAM by the copy engine, shown on an HDMI and a
//! DisplayPort output (its link trained), and the end leaving
//! nothing held: not in GSP-RM, not in VRAM or BAR 1, not in the
//! kernel's node.

const std = @import("std");
const nv = @import("nvidia");
const rt = @import("nvidia_rm_test.zig");
const t = @import("nvidia_test.zig");
const cm = @import("nvidia_chan_model.zig");
const dmod = @import("nvidia_disp_model.zig");
const edids = @import("edid_samples.zig");
const Model = @import("nvidia_model.zig").Model;
const mmu = nv.mmu;
const drm = nv.drm;
const dsp = nv.disp;
const rm = nv.rm;
const Abi = struct {
    pub const driver = @import("hid").driver;
    pub const uapi = @import("pcidev_uapi");
};
const driver = Abi.driver;
const uapi = Abi.uapi;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const gpa = std.testing.allocator;

const Card = nv.card.Card(Model, Abi);

/// BAR 1 in the test: small, so that its aperture is looked at quickly.
const BAR1_SIZE: u64 = 32 << 20;

/// The kernel's side of the served node: its rings in shared memory,
/// its buffers, GEM handles and fences.
const Kernel = struct {
    shared: []align(4096) u8,
    m: *Model = undefined,
    buffers: std.AutoHashMapUnmanaged(u64, struct { iova: u64, bar: bool }) = .empty,
    handles: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    next_handle: u32 = 1,
    fences: std.AutoHashMapUnmanaged(u64, struct { signalled: bool = false, err: i32 = 0 }) = .empty,
    kicks: u32 = 0,
    bad: u32 = 0,
    next_tag: u32 = 0,

    fn init() !Kernel {
        const s = try gpa.alignedAlloc(u8, .fromByteUnits(4096), uapi.NODE_SIZE);
        @memset(s, 0);
        return .{ .shared = s };
    }

    fn deinit(k: *Kernel) void {
        gpa.free(k.shared);
        k.buffers.deinit(gpa);
        k.handles.deinit(gpa);
        k.fences.deinit(gpa);
    }

    fn header(k: *Kernel) *uapi.NodeHeader {
        return @ptrCast(@alignCast(k.shared.ptr));
    }

    fn os(k: *Kernel) nv.node.Os {
        return .{ .ctx = k, .ioctl = ioctl };
    }

    fn ioctl(ctx: ?*anyopaque, cmd: u32, arg: ?*anyopaque) i64 {
        const k: *Kernel = @ptrCast(@alignCast(ctx.?));
        switch (cmd) {
            uapi.NODE_KICK => {
                // The answers taken in: the fences they name made, as the
                // kernel makes them when it takes an answer in.
                k.kicks += 1;
                const h = k.header();
                var at = h.cq_tail;
                while (at != h.cq_head) : (at +%= 1) {
                    const q = k.slot(h.cq[at % uapi.NODE_SLOTS] & 0xffff);
                    if (q.answer != uapi.NODE_DONE or q.result < 0) continue;
                    for (q.signals[0..q.n_signals]) |s| {
                        const e = k.fences.getOrPut(gpa, s.fence) catch return -12;
                        if (!e.found_existing) e.value_ptr.* = .{};
                    }
                }
            },
            uapi.DRM_BUFFER_NEW => {
                const b: *uapi.DrmBuffer = @ptrCast(@alignCast(arg.?));
                if (!uapi.drmBufferValid(b.size, b.id, 1 << 32) or k.buffers.contains(b.id)) return -22;
                const r = k.m.dmaAlloc(@intCast(b.size)) orelse return -12;
                @memset(r.mem, 0);
                b.iova = r.iova;
                b.offset = uapi.DRM_BUFFER_OFFSET + r.iova;
                k.buffers.put(gpa, b.id, .{ .iova = r.iova, .bar = false }) catch return -12;
            },
            uapi.DRM_BUFFER_BAR => {
                const b: *uapi.DrmBarBuffer = @ptrCast(@alignCast(arg.?));
                if (!uapi.drmBarValid(b, BAR1_SIZE) or b.bar != 1 or k.buffers.contains(b.id)) {
                    k.bad += 1;
                    return -22;
                }
                k.buffers.put(gpa, b.id, .{ .iova = b.at, .bar = true }) catch return -12;
            },
            uapi.DRM_BUFFER_FREE => {
                const id: *const u64 = @ptrCast(@alignCast(arg.?));
                if (!k.buffers.remove(id.*)) {
                    k.bad += 1;
                    return -2;
                }
            },
            uapi.DRM_FENCE_SIGNAL => {
                const f: *const uapi.DrmFence = @ptrCast(@alignCast(arg.?));
                const e = k.fences.getPtr(f.id) orelse {
                    k.bad += 1;
                    return -2;
                };
                if (e.signalled) k.bad += 1;
                e.* = .{ .signalled = true, .err = f.err };
            },
            else => {
                k.bad += 1;
                return -25;
            },
        }
        return 0;
    }

    fn slot(k: *Kernel, i: u32) *uapi.NodeRequest {
        return @ptrCast(@alignCast(k.shared.ptr + uapi.nodeSlot(i)));
    }

    fn data(k: *Kernel, i: u32) []u8 {
        return k.shared[@intCast(uapi.nodeData(i))..][0..@intCast(uapi.NODE_DATA)];
    }

    /// A request put in slot `i` and the driver let serve it until it
    /// answers (the model's time run on while it holds it).
    fn round(k: *Kernel, c: *Card, i: u32) !void {
        const h = k.header();
        const tag = i | (k.next_tag << 16);
        k.next_tag +%= 1;
        k.slot(i).tag = tag;
        h.sq[h.sq_head % uapi.NODE_SLOTS] = tag;
        h.sq_head +%= 1;
        var n: u32 = 0;
        while (h.cq_tail == h.cq_head) : (n += 1) {
            if (n > 1000) return error.NeverAnswered;
            _ = try c.look();
            if (h.cq_tail == h.cq_head) k.m.delayUs(1000);
        }
        if (h.cq[h.cq_tail % uapi.NODE_SLOTS] != tag) k.bad += 1;
        h.cq_tail +%= 1;
    }

    fn open(k: *Kernel, c: *Card, file: u64) !i64 {
        const q = k.slot(0);
        q.* = .{ .tag = 0, .op = uapi.NODE_OPEN, .file = file, .cmd = 0, .flags = 0, .arg = 0, .in_len = 0, .round = 0, .pid = 1, .uid = 0 };
        try k.round(c, 0);
        return q.result;
    }

    /// An `ioctl` served as the kernel serves it: rounds until done.
    fn call(k: *Kernel, c: *Card, file: u64, nr: u32, arg: []u8) !i64 {
        const cmd = drm.ioctlNumber(nr, @intCast(arg.len), drm.IOC_RW);
        const q = k.slot(1);
        q.* = .{ .tag = 0, .op = uapi.NODE_IOCTL, .file = file, .cmd = cmd, .flags = 0, .arg = 0, .in_len = @intCast(arg.len), .round = 0, .pid = 1, .uid = 0 };
        const d = k.data(1);
        @memcpy(d[0..arg.len], arg);
        while (true) {
            try k.round(c, 1);
            if (q.answer == uapi.NODE_DONE) break;
            var at: [uapi.NODE_RANGES]u64 = undefined;
            _ = uapi.nodeLayout(arg.len, q.ranges[0..q.n_ranges], &at) orelse return error.BadRanges;
            @memcpy(d[0..arg.len], arg);
            for (q.ranges[0..q.n_ranges], 0..) |rg, i| {
                const src: [*]const u8 = @ptrFromInt(rg.address);
                @memcpy(d[@intCast(at[i])..][0..@intCast(rg.len)], src[0..@intCast(rg.len)]);
            }
            for (q.handles[0..q.n_handles], 0..) |hd, i| q.ids[i] = k.handles.get(hd) orelse 0;
            for (q.waits[0..q.n_waits]) |*w| w.status = 0;
            q.round += 1;
            if (q.round > uapi.NODE_ROUNDS) return error.TooManyRounds;
        }
        if (q.result >= 0) {
            for (q.gives[0..q.n_gives]) |g| {
                const hd = k.next_handle;
                k.next_handle += 1;
                try k.handles.put(gpa, hd, g.id);
                if (g.handle_at != uapi.NODE_NOWHERE) std.mem.writeInt(u32, d[g.handle_at..][0..4], hd, .little);
                if (g.offset_at != uapi.NODE_NOWHERE) std.mem.writeInt(u64, d[g.offset_at..][0..8], uapi.DRM_BUFFER_OFFSET + g.id, .little);
            }
            @memcpy(arg, d[0..arg.len]);
        }
        return q.result;
    }

    fn callT(k: *Kernel, c: *Card, file: u64, nr: u32, arg: anytype) !i64 {
        return k.call(c, file, nr, std.mem.asBytes(arg));
    }

    /// A release put in the ring (a file's last close, or a buffer's last
    /// handle), then served.
    fn release(k: *Kernel, c: *Card, entry: u64) !void {
        const h = k.header();
        h.rel[h.rel_head % uapi.NODE_RELEASES] = entry;
        h.rel_head +%= 1;
        _ = try c.look();
        if (h.rel_tail != h.rel_head) k.bad += 1;
    }
};

/// The display ring's ends.
const Ends = struct {
    list: std.ArrayList([2]u32) = .empty,

    fn complete(ctx: *anyopaque, tag: u32, status: u32) void {
        const e: *Ends = @ptrCast(@alignCast(ctx));
        e.list.append(gpa, .{ tag, status }) catch unreachable;
    }

    fn statusOf(e: *const Ends, tag: u32) ?u32 {
        for (e.list.items) |x| if (x[0] == tag) return x[1];
        return null;
    }
};

/// The whole: the booted card with every model, the driver's card, the
/// kernel's stand-in.
const Whole = struct {
    b: *rt.Booted = undefined,
    chm: *cm.ChanModel = undefined,
    dm: *dmod.DispModel = undefined,
    card: *Card = undefined,
    rpc: []u8 = undefined,
    k: Kernel = undefined,
    ends: Ends = .{},

    fn m(w: *Whole) *Model {
        return w.b.m();
    }

    // How the channels' engines reach memory: VRAM in the flat
    // framebuffer, an address space through the tables the driver gave
    // GSP-RM for it.

    fn view(w: *Whole) cm.View {
        return .{ .ctx = w, .vramAt = vramAt, .mappingAt = mappingAt, .resolve = resolve };
    }

    fn self(ctx: *anyopaque) *Whole {
        return @ptrCast(@alignCast(ctx));
    }

    fn vramAt(ctx: *anyopaque, offset: u64, len: usize) ?[]u8 {
        const f = self(ctx).m().vram.flat orelse return null;
        if (offset > f.len or len > f.len - offset) return null;
        return f[@intCast(offset)..][0..len];
    }

    fn rootOf(w: *Whole, client: u32) ?u64 {
        for (w.m().rm.page_dirs.items) |pd| if (pd.client == client) return pd.pdb;
        return null;
    }

    const Page = struct { target: nv.memif.Target, flags: nv.memif.MapFlags, size: u64 };

    fn pageAt(w: *Whole, root: u64, va: u64) ?Page {
        const wk = (w.m().vram.walk(root, va) catch return null) orelse return null;
        const e = wk.entry;
        const pb = wk.page.bytes();
        const addr = (e & mmu.ADDR_MASK) + va % pb;
        const pcf = (e >> 3) & 0x1f;
        return .{
            .target = if ((e >> 1) & 3 == 0) .{ .vram = addr } else .{ .sys = addr },
            .flags = .{ .kind = @truncate(e >> 8 & 0xf), .priv = pcf & mmu.PCF_PRIV != 0, .read_only = pcf & mmu.PCF_RO != 0 },
            .size = pb - va % pb,
        };
    }

    fn mappingAt(ctx: *anyopaque, client: u32, va: u64) ?cm.Mapping {
        const w = self(ctx);
        const root = w.rootOf(client) orelse return null;
        const first = w.pageAt(root, va) orelse return null;
        // As far as it goes on in one piece, alike.
        var size = first.size;
        while (size < 64 << 20) {
            const next = w.pageAt(root, va + size) orelse break;
            const want = switch (first.target) {
                .vram => |a| next.target == .vram and next.target.vram == a + size,
                .sys => |a| next.target == .sys and next.target.sys == a + size,
            };
            if (!want or !std.meta.eql(next.flags, first.flags)) break;
            size += next.size;
        }
        return .{ .client = client, .va = va, .size = size, .target = first.target, .flags = first.flags };
    }

    fn resolve(ctx: *anyopaque, client: u32, va: u64, len: usize) ?[]u8 {
        const w = self(ctx);
        const mp = mappingAt(ctx, client, va) orelse return null;
        if (len > mp.size) return null;
        return switch (mp.target) {
            .vram => |a| vramAt(ctx, a, len),
            .sys => |a| w.m().dmaAt(a, len),
        };
    }

    /// Whether VRAM at `addr` is held by the driver: in its heap and in
    /// no free range of it.
    fn heldVram(ctx: *anyopaque, addr: u64, len: u64) bool {
        const w = self(ctx);
        const mem = &w.card.memory;
        if (!mem.inHeap(addr, len)) return false;
        for (mem.heap.free[0..mem.heap.n]) |r| if (addr < r.hi and r.lo < addr + len) return false;
        return true;
    }
};

var whole: *Whole = undefined;

fn beforeBoot(m: *Model) void {
    m.vram.flat_mode = true;
    m.vram.bar1_size = BAR1_SIZE;
    whole.chm = cm.ChanModel.create(gpa, m, whole.view()) catch unreachable;
}

fn pushRelease(mem: []u8, at: u64, value: u32) void {
    const w = [_]u32{
        nv.chan.methodHeader(0, nv.chan.NVC36F_SEM_ADDR_LO, 3),
        @truncate(at),
        @truncate(at >> 32),
        value,
        nv.chan.methodHeader(0, nv.chan.NVC36F_SEM_EXECUTE, 1),
        nv.chan.SEM_EXECUTE_RELEASE,
    };
    for (w, 0..) |v, i| std.mem.writeInt(u32, mem[4 * i ..][0..4], v, .little);
}

test "nvidia card: the whole driver: memory, a channel's work through the node, a mode set and a flip, then nothing held" {
    const w = try gpa.create(Whole);
    defer gpa.destroy(w);
    w.* = .{};
    whole = w;
    w.b = try rt.Booted.initWith(beforeBoot);
    defer w.b.deinit();
    defer w.chm.destroy();
    const m = w.m();
    const aperture = m.vram.aperture.?;
    w.dm = try dmod.DispModel.initOver(gpa, m, m.vram.flat.?, false);
    defer w.dm.deinit();
    w.dm.held_fn = Whole.heldVram;
    w.dm.held_ctx = w;
    w.dm.addOutput(.{ .id = 0, .protocol = dsp.OR_PROTOCOL_SOR_SINGLE_TMDS_A, .connected = true, .edid = &edids.dvi_1080p });
    w.dm.addOutput(.{ .id = 4, .protocol = dsp.OR_PROTOCOL_SOR_DP_A, .connector_type = 0x46, .connected = true, .edid = &edids.dvi_1080p });
    w.card = try gpa.create(Card);
    defer gpa.destroy(w.card);
    w.rpc = try gpa.alloc(u8, rm.RPC_BUF);
    defer gpa.free(w.rpc);
    w.k = try Kernel.init();
    defer w.k.deinit();
    w.k.m = m;
    defer w.ends.list.deinit(gpa);
    const before = m.rm.held();
    const c = w.card;

    // The parts started in order, each on the one before.
    try c.startMemory(&w.b.d, w.rpc, aperture);
    try expect(try c.startChannels(&w.b.d));
    // The driver's own copy channel is the one privileged channel.
    try expect(w.chm.live(c.copier.ch.?.chid).?.priv);
    c.startNode(&w.b.d, w.k.os(), w.k.shared.ptr, 1 << 32);
    try c.startDisplay(.{ .ctx = &w.ends, .complete = Ends.complete });
    try expect(c.on.memory and c.on.channels and c.on.copies and c.on.node and c.on.display);

    // The render node as NVK starts on it: a file, its address space, a
    // channel of a copy engine.
    try expectEqual(@as(i64, 0), try w.k.open(c, 1));
    var gp: drm.GetParam = .{ .param = drm.GETPARAM_CHIPSET_ID, .value = 0 };
    try expectEqual(@as(i64, 0), try w.k.callT(c, 1, drm.NOUVEAU_GETPARAM, &gp));
    try expectEqual(@as(u64, nv.regs.chipId(w.b.d.report.boot42) & 0x1ff), gp.value);
    var vi: drm.VmInit = .{ .kernel_managed_addr = 0, .kernel_managed_size = 1 << 32 };
    try expectEqual(@as(i64, 0), try w.k.callT(c, 1, drm.NOUVEAU_VM_INIT, &vi));
    var ca: drm.ChannelAlloc = .{ .fb_ctxdma_handle = 0xffff_ffff, .tt_ctxdma_handle = drm.FIFO_ENGINE_CE };
    try expectEqual(@as(i64, 0), try w.k.callT(c, 1, drm.NOUVEAU_CHANNEL_ALLOC, &ca));
    // A push buffer in system memory, a buffer in VRAM the work writes.
    var pb: drm.GemNew = .{ .info = .{ .size = 64 << 10, .domain = drm.GEM_DOMAIN_GART } };
    try expectEqual(@as(i64, 0), try w.k.callT(c, 1, drm.NOUVEAU_GEM_NEW, &pb));
    var vb: drm.GemNew = .{ .info = .{ .size = 64 << 10, .domain = drm.GEM_DOMAIN_VRAM } };
    try expectEqual(@as(i64, 0), try w.k.callT(c, 1, drm.NOUVEAU_GEM_NEW, &vb));
    const push_va: u64 = 1 << 33;
    const sem_va: u64 = (1 << 33) + (1 << 20);
    const ops = [_]drm.BindOp{
        .{ .op = drm.BIND_OP_MAP, .flags = 0, .handle = pb.info.handle, .pad = 0, .addr = push_va, .bo_offset = 0, .range = 64 << 10 },
        .{ .op = drm.BIND_OP_MAP, .flags = 0, .handle = vb.info.handle, .pad = 0, .addr = sem_va, .bo_offset = 0, .range = 64 << 10 },
    };
    var bind: drm.VmBind = .{ .op_count = ops.len, .flags = 0, .wait_count = 0, .sig_count = 0, .wait_ptr = 0, .sig_ptr = 0, .op_ptr = @intFromPtr(&ops) };
    try expectEqual(@as(i64, 0), try w.k.callT(c, 1, drm.NOUVEAU_VM_BIND, &bind));
    // The push written where the kernel's buffer is, as a program maps it.
    const pbuf = w.k.buffers.get(w.k.handles.get(pb.info.handle).?).?;
    try expect(!pbuf.bar);
    pushRelease(m.dmaAt(pbuf.iova, 64).?, sem_va + 16, 0xc0ffee);
    const sigs = [_]drm.Sync{.{ .flags = drm.SYNC_SYNCOBJ, .handle = 77, .timeline_value = 0 }};
    const pushes = [_]drm.ExecPush{.{ .va = push_va, .va_len = 24, .flags = 0 }};
    var ex: drm.Exec = .{ .channel = @intCast(ca.channel), .push_count = 1, .wait_count = 0, .sig_count = 1, .wait_ptr = 0, .sig_ptr = @intFromPtr(&sigs), .push_ptr = @intFromPtr(&pushes) };
    try expectEqual(@as(i64, 0), try w.k.callT(c, 1, drm.NOUVEAU_EXEC, &ex));
    _ = try c.look();
    try expectEqual(@as(u32, 0), c.render.jobsPending());
    var it = w.k.fences.valueIterator();
    while (it.next()) |f| {
        try expect(f.signalled and f.err == 0);
    }
    try expectEqual(@as(u32, 1), w.k.fences.count());
    // What the engine wrote in VRAM, read through BAR 1 where the kernel
    // maps the buffer for a program.
    const vbuf = w.k.buffers.get(w.k.handles.get(vb.info.handle).?).?;
    try expect(vbuf.bar);
    try expectEqual(@as(u32, 0xc0ffee), std.mem.readInt(u32, aperture[@intCast(vbuf.iova + 16)..][0..4], .little));

    // The display: a picture of the kernel's, scanned out at the EDID's
    // mode, copied into VRAM by the copy engine; then flipped again.
    var outs: driver.GpuOutputs = .{};
    try c.presenter.outputs(&outs);
    try expectEqual(@as(u32, 1), outs.outputs[0].enabled);
    try expectEqual(@as(u32, 1), outs.outputs[1].enabled);
    try expectEqual(@as(u32, 1920), outs.outputs[1].width);
    const size: usize = 1920 * 1080 * 4;
    const pages = m.dmaAlloc(size).?;
    const px: [*]u32 = @ptrCast(@alignCast(pages.mem.ptr));
    @memset(px[0 .. size / 4], 0x0033_6699);
    const R = driver.GpuRequest;
    try expect(c.presenter.submit(&R{ .tag = 1, .op = uapi.GPU_CREATE_2D, .resource = 5, .w = 1920, .h = 1080, .iova = pages.iova, .bytes = size }));
    try expect(c.presenter.submit(&R{ .tag = 2, .op = uapi.GPU_SCANOUT, .head = 0, .resource = 5, .w = 1920, .h = 1080 }));
    // The same picture on the DisplayPort output, its link trained.
    try expect(c.presenter.submit(&R{ .tag = 8, .op = uapi.GPU_SCANOUT, .head = 1, .resource = 5, .w = 1920, .h = 1080 }));
    try expect(c.presenter.submit(&R{ .tag = 3, .op = uapi.GPU_TRANSFER_2D, .resource = 5, .w = 1920, .h = 1080 }));
    try expect(c.presenter.submit(&R{ .tag = 4, .op = uapi.GPU_FLUSH, .resource = 5, .w = 1920, .h = 1080 }));
    try expect(c.busy());
    m.delayUs(dmod.VBLANK_US);
    _ = try c.look();
    for (1..5) |tag| try expectEqual(@as(?u32, uapi.GPU_OK), w.ends.statusOf(@intCast(tag)));
    try expect(w.dm.core_updates >= 1);
    try expectEqual(@as(?u32, 0x0033_6699), w.dm.pixel(0, 0, 0));
    try expectEqual(@as(?u32, 0x0033_6699), w.dm.pixel(0, 1919, 1079));
    try expectEqual(@as(?u32, uapi.GPU_OK), w.ends.statusOf(8));
    try expectEqual(@as(?u32, 0x0033_6699), w.dm.pixel(1, 1919, 1079));
    try expectEqual(@as(u32, 1), w.dm.linksUp());
    const copies = w.chm.copies;
    try expect(copies >= 1);
    px[500 * 1920 + 700] = 0x00ff_0000;
    try expect(c.presenter.submit(&R{ .tag = 5, .op = uapi.GPU_TRANSFER_2D, .resource = 5, .x = 700, .y = 500, .w = 1, .h = 1 }));
    try expect(c.presenter.submit(&R{ .tag = 6, .op = uapi.GPU_FLUSH, .resource = 5, .x = 700, .y = 500, .w = 1, .h = 1 }));
    m.delayUs(dmod.VBLANK_US);
    _ = try c.look();
    try expectEqual(@as(?u32, uapi.GPU_OK), w.ends.statusOf(6));
    try expectEqual(@as(?u32, 0x00ff_0000), w.dm.pixel(0, 700, 500));
    try expectEqual(@as(?u32, 0x00ff_0000), w.dm.pixel(1, 700, 500));
    try expect(w.chm.copies > copies);
    try expect(!c.busy());
    try expect(c.presenter.submit(&R{ .tag = 7, .op = uapi.GPU_DESTROY, .resource = 5 }));
    try expectEqual(@as(?u32, uapi.GPU_OK), w.ends.statusOf(7));

    // The program's end: its file closed, its buffers let go of.
    try w.k.release(c, 1);
    var hit = w.k.handles.valueIterator();
    while (hit.next()) |id| try w.k.release(c, uapi.NODE_RELEASE_BUFFER | id.*);
    try expectEqual(@as(u32, 0), c.render.buffers());
    try expectEqual(@as(usize, 0), w.k.buffers.count());

    // The driver's end: nothing held anywhere.
    try c.stop();
    try expectEqual(@as(u32, 0), w.k.bad);
    try expectEqual(before, m.rm.held());
    try expectEqual(@as(usize, 0), m.rm.page_dirs.items.len);
    try expectEqual(@as(u32, 0), c.memory.tablesHeld());
    try expectEqual(@as(u32, 0), c.memory.windowsHeld());
    try expectEqual(@as(u32, 0), c.memory.sysHeld());
    try expect(m.vram.bar1Clean());
    try expectEqual(@as(usize, 0), w.dm.held());
    try expectEqual(@as(u32, 0), w.dm.linksUp());
    try t.clean(m);
    try expectEqual(@as(u32, 0), w.b.d.x.refused);
}

/// The booted card with its models and the driver's card, nothing of it
/// started; `deinit` after.
const Rigged = struct {
    w: *Whole,

    fn init() !Rigged {
        const w = try gpa.create(Whole);
        errdefer gpa.destroy(w);
        w.* = .{};
        whole = w;
        w.b = try rt.Booted.initWith(beforeBoot);
        const m = w.m();
        w.dm = try dmod.DispModel.initOver(gpa, m, m.vram.flat.?, false);
        w.dm.held_fn = Whole.heldVram;
        w.dm.held_ctx = w;
        w.dm.addOutput(.{ .id = 0, .protocol = dsp.OR_PROTOCOL_SOR_SINGLE_TMDS_A, .connected = true, .edid = &edids.dvi_1080p });
        w.card = try gpa.create(Card);
        w.rpc = try gpa.alloc(u8, rm.RPC_BUF);
        w.k = try Kernel.init();
        w.k.m = m;
        return .{ .w = w };
    }

    fn deinit(r: Rigged) void {
        const w = r.w;
        w.ends.list.deinit(gpa);
        w.k.deinit();
        gpa.free(w.rpc);
        gpa.destroy(w.card);
        w.dm.deinit();
        w.chm.destroy();
        w.b.deinit();
        gpa.destroy(w);
    }

    /// Nothing of the driver's left on the card or in GSP-RM.
    fn nothingHeld(r: Rigged, before: usize) !void {
        const w = r.w;
        const m = w.m();
        const c = w.card;
        try expect(!c.on.memory and !c.on.channels and !c.on.copies and !c.on.node and !c.on.display);
        try expectEqual(before, m.rm.held());
        try expectEqual(@as(usize, 0), m.rm.page_dirs.items.len);
        try expectEqual(@as(u32, 0), c.memory.tablesHeld());
        try expectEqual(@as(u32, 0), c.memory.windowsHeld());
        try expectEqual(@as(u32, 0), c.memory.sysHeld());
        try expect(m.vram.bar1Clean());
        try expectEqual(@as(usize, 0), w.dm.held());
        try t.clean(m);
        try expectEqual(@as(u32, 0), w.b.d.x.refused);
    }
};

test "nvidia card: stopped after any part of its start, nothing is held" {
    // As far as the memory; the channels; the node; the display; and the
    // display with no channels (it scans out of system memory).
    const Upto = enum { memory, channels, node, display, display_alone };
    for ([_]Upto{ .memory, .channels, .node, .display, .display_alone }) |upto| {
        const r = try Rigged.init();
        defer r.deinit();
        const w = r.w;
        const m = w.m();
        const c = w.card;
        const before = m.rm.held();
        try c.startMemory(&w.b.d, w.rpc, m.vram.aperture.?);
        if (upto != .memory and upto != .display_alone) {
            try expect(try c.startChannels(&w.b.d));
            if (upto != .channels) c.startNode(&w.b.d, w.k.os(), w.k.shared.ptr, 1 << 32);
        }
        if (upto == .display or upto == .display_alone) try c.startDisplay(.{ .ctx = &w.ends, .complete = Ends.complete });
        try expect(!try c.look());
        try c.stop();
        try r.nothingHeld(before);
        // And the card unloads.
        try w.b.d.unload();
        try expect(m.unloaded);
    }
}

test "nvidia card: a part that fails to start is left out, and the stop after it leaves nothing" {
    {
        // GSP-RM refuses the channels' first allocation: no channels, no
        // node; the display still comes up, and all of it goes.
        const r = try Rigged.init();
        defer r.deinit();
        const w = r.w;
        const m = w.m();
        const c = w.card;
        const before = m.rm.held();
        try c.startMemory(&w.b.d, w.rpc, m.vram.aperture.?);
        m.rm.max_objects = m.rm.objects.items.len;
        try expect(std.meta.isError(c.startChannels(&w.b.d)));
        try expect(!c.on.channels and !c.on.copies);
        m.rm.max_objects = 4096;
        try c.startDisplay(.{ .ctx = &w.ends, .complete = Ends.complete });
        try expect(c.on.display);
        try c.stop();
        try r.nothingHeld(before);
    }
    {
        // The display fails to start (GSP-RM has no room for its
        // objects): the channels and the node are served, and go.
        const r = try Rigged.init();
        defer r.deinit();
        const w = r.w;
        const m = w.m();
        const c = w.card;
        const before = m.rm.held();
        try c.startMemory(&w.b.d, w.rpc, m.vram.aperture.?);
        try expect(try c.startChannels(&w.b.d));
        c.startNode(&w.b.d, w.k.os(), w.k.shared.ptr, 1 << 32);
        m.rm.max_objects = m.rm.objects.items.len;
        try expect(std.meta.isError(c.startDisplay(.{ .ctx = &w.ends, .complete = Ends.complete })));
        try expect(!c.on.display);
        m.rm.max_objects = 4096;
        try expect(!try c.look());
        try c.stop();
        try r.nothingHeld(before);
    }
}

test "nvidia card: a message of GSP-RM's whose length cannot be ends the serving, and the card still halts" {
    const r = try Rigged.init();
    defer r.deinit();
    const w = r.w;
    const m = w.m();
    const c = w.card;
    try c.startMemory(&w.b.d, w.rpc, m.vram.aperture.?);
    try expect(try c.startChannels(&w.b.d));
    c.startNode(&w.b.d, w.k.os(), w.k.shared.ptr, 1 << 32);
    try c.startDisplay(.{ .ctx = &w.ends, .complete = Ends.complete });
    try expect(!try c.look());
    // A print whose header says 8 bytes: shorter than the header itself.
    m.gsp_bad_length = 8;
    m.post(nv.gsp.EVENT_UCODE_LIBOS_PRINT, 0, 0, "print");
    // Found by the next call or the next look; from then on every look
    // says so at once, and the caller ends.
    _ = c.r.poll() catch {};
    try std.testing.expectError(error.QueueBroken, c.look());
    try std.testing.expectError(error.QueueBroken, c.look());
    // Letting go cannot be answered any more: it ends at once with the
    // error, not in a time limit for each object.
    const before = m.now;
    try expect(std.meta.isError(c.stop()));
    try expect(m.now - before < 1_000_000);
    try expect(!c.on.memory and !c.on.display);
    // GSP-RM is still told to stop, and its core halts: the next run
    // finds a card it can boot.
    try std.testing.expectError(error.QueueBroken, w.b.d.unload());
    try expect(m.unloaded);
    try expectEqual(nv.regs.RISCV_CPUCTL_HALTED, m.read32(nv.regs.GSP_RISCV_CPUCTL) & nv.regs.RISCV_CPUCTL_HALTED);
    try expectEqual(@as(u32, 0), w.b.d.x.refused);
}
