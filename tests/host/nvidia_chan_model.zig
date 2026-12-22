//! The channels' half of the card's model: what GSP-RM does with the
//! fifo's and the graphics engine's controls and classes, and an engine
//! that runs a channel's GPFIFO when its doorbell is rung.
//!
//! GSP-RM's side, added to the RM model (`nvidia_rm_model.zig`): its
//! internal client, device and subdevice; the device table (a graphics
//! engine, the copy engines, the graphics engine's two of them, one
//! alone on its runlist, a video decoder), the interrupt table, the
//! method buffer's size, the context buffers, GPCs and TPCs, zcull;
//! a channel's allocation checked as GSP-RM checks it (its id from the
//! flags, free; its address space; its engine; its instance block, RAMFC
//! and USERD in VRAM; its method buffer in system memory at the size
//! GSP-RM gave; its GPFIFO mapped), the bind and the schedule; the
//! golden context's promotion before the 3D class, every graphics
//! channel's promotion with its buffers mapped; the engine objects only
//! on a channel of their engine.
//!
//! The engine: a doorbell's token names a channel; its USERD's `GP_PUT`
//! is read and the GPFIFO entries up to it run, each push buffer read
//! through the address space (the memory part's stand-in resolves it)
//! and its host methods decoded: a semaphore release writes its payload,
//! a non-stall interrupt sets its engine's leaf in the interrupt tree;
//! other methods are skipped. An address not mapped is an MMU fault,
//! posted as GSP-RM posts it (`EVENT_RC_TRIGGERED`), and the channel is
//! dead to the engine. A knob holds the work until the test runs it.

const std = @import("std");
const nv = @import("nvidia");
const rm = nv.rm;
const regs = nv.regs;
const ch = nv.chan;
const rmm = @import("nvidia_rm_model.zig");
const Model = @import("nvidia_model.zig").Model;
const memif = nv.memif;

/// A mapping of an address space, as a view of the memory finds it.
pub const Mapping = struct { client: u32, va: u64, size: u64, target: memif.Target, flags: memif.MapFlags };

/// How the model reaches memory: VRAM at an offset, and the address
/// spaces as the card's MMU walks them (the memory part's stand-in in
/// the unit tests, the driver's own page tables in the whole driver's).
pub const View = struct {
    ctx: *anyopaque,
    vramAt: *const fn (ctx: *anyopaque, offset: u64, len: usize) ?[]u8,
    mappingAt: *const fn (ctx: *anyopaque, client: u32, va: u64) ?Mapping,
    resolve: *const fn (ctx: *anyopaque, client: u32, va: u64, len: usize) ?[]u8,

    fn vram(v: View, offset: u64, len: usize) ?[]u8 {
        return v.vramAt(v.ctx, offset, len);
    }
    fn mapping(v: View, client: u32, va: u64) ?Mapping {
        return v.mappingAt(v.ctx, client, va);
    }
    fn at(v: View, client: u32, va: u64, len: usize) ?[]u8 {
        return v.resolve(v.ctx, client, va, len);
    }
};

pub const INTERNAL_CLIENT: u32 = 0xc1e0_0002;
pub const INTERNAL_DEVICE: u32 = 0xde1e_0003;
pub const INTERNAL_SUBDEVICE: u32 = 0x5d1e_0004;

/// The model's engines: GR0 and its copy engine on runlist 0, a second
/// copy engine of the graphics engine's alone on runlist 1 (left out by
/// the driver), two copy engines of their own and a video decoder.
pub const Eng = struct { rm_type: u32, runlist: u32, nonstall: u32 };
pub const ENGINES = [_]Eng{
    .{ .rm_type = ch.RM_ENGINE_TYPE_GR0, .runlist = 0, .nonstall = 0xa0 },
    .{ .rm_type = ch.RM_ENGINE_TYPE_COPY0, .runlist = 0, .nonstall = 0xa1 },
    .{ .rm_type = ch.RM_ENGINE_TYPE_COPY0 + 1, .runlist = 1, .nonstall = 0xa2 },
    .{ .rm_type = ch.RM_ENGINE_TYPE_COPY0 + 2, .runlist = 2, .nonstall = 0xa3 },
    .{ .rm_type = ch.RM_ENGINE_TYPE_COPY0 + 3, .runlist = 3, .nonstall = 0xc4 },
    .{ .rm_type = 0x1d, .runlist = 4, .nonstall = 0xc5 }, // NVDEC0
};
pub const GRCE_MASK: u32 = 0b11;
pub const MTHDBUF_SIZE: u32 = 0x3000;
pub const GPC_MASK: u32 = 0b1011;
pub const TPC_MASK: u32 = 0b111;
pub const MC_ENGINE_IDX_GSP: u16 = 0x30;
pub const EXCEPT_MMU_FAULT: u32 = 31;
pub const EXCEPT_GR: u32 = 13;

/// A channel as the model's GSP-RM and engine know it.
pub const Chan = struct {
    client: u32,
    handle: u32,
    vas: u32,
    nv2080: u32,
    runlist: u32,
    gpfifo_va: u64,
    entries: u32,
    userd: u64,
    get: u32 = 0,
    bound: bool = false,
    scheduled: bool = false,
    promoted: bool = false,
    golden: bool = false,
    priv: bool = false,
    dead: bool = false,
    /// Entries run, semaphores released.
    ran: u32 = 0,
    released: u32 = 0,
    /// The class set on each subchannel (`SET_OBJECT`), and the copy
    /// engine's parameters from `OFFSET_IN_UPPER` to `LINE_COUNT`.
    subc_class: [8]u32 = @splat(0),
    ce: [8]u32 = @splat(0),
};

pub const ChanModel = struct {
    gpa: std.mem.Allocator,
    m: *Model,
    view: View,
    chans: std.AutoHashMapUnmanaged(u32, Chan) = .empty,
    /// Channels rung while `hold`.
    rung: std.ArrayList(u32) = .empty,
    leaf_en: [regs.VF_INTR_LEAVES]u32 = @splat(0),
    top_en: u32 = 0,
    golden_done: bool = false,
    /// Entries of the device table one call gives.
    page: u32 = 3,

    // Knobs.
    /// Doorbells taken but the work run only by `run`.
    hold: bool = false,

    // What happened.
    doorbells: u32 = 0,
    rcs: u32 = 0,
    promotes: u32 = 0,
    copies: u32 = 0,

    pub fn create(gpa: std.mem.Allocator, m: *Model, view: View) !*ChanModel {
        const c = try gpa.create(ChanModel);
        c.* = .{ .gpa = gpa, .m = m, .view = view };
        c.install();
        return c;
    }

    pub fn destroy(c: *ChanModel) void {
        c.chans.deinit(c.gpa);
        c.rung.deinit(c.gpa);
        c.gpa.destroy(c);
    }

    /// GSP-RM's internal objects named in its static information (before
    /// the driver boots, so that it reads them), the classes and
    /// controls, the engine on the bus.
    pub fn install(c: *ChanModel) void {
        const m = c.m;
        const r = &m.rm;
        m.internal = .{ INTERNAL_CLIENT, INTERNAL_DEVICE, INTERNAL_SUBDEVICE };
        r.internal.append(r.gpa, .{ .client = INTERNAL_CLIENT, .parent = 0, .handle = INTERNAL_CLIENT, .class = 0 }) catch unreachable;
        r.internal.append(r.gpa, .{ .client = INTERNAL_CLIENT, .parent = INTERNAL_CLIENT, .handle = INTERNAL_DEVICE, .class = rm.NV01_DEVICE_0 }) catch unreachable;
        r.internal.append(r.gpa, .{ .client = INTERNAL_CLIENT, .parent = INTERNAL_DEVICE, .handle = INTERNAL_SUBDEVICE, .class = rm.NV20_SUBDEVICE_0 }) catch unreachable;
        r.families.append(r.gpa, .{ ch.BLACKWELL_CHANNEL_GPFIFO_B, ch.KEPLER_CHANNEL_GPFIFO_A }) catch unreachable;
        r.addClass(.{ .class = ch.BLACKWELL_CHANNEL_GPFIFO_B, .parents = &.{rm.NV01_DEVICE_0}, .size = @sizeOf(ch.ChannelAllocParams), .check = checkChannel, .ctx = c });
        r.addClass(.{ .class = ch.BLACKWELL_DMA_COPY_B, .parents = &.{ch.BLACKWELL_CHANNEL_GPFIFO_B}, .size = @sizeOf(ch.CeAllocParams), .check = checkCe, .ctx = c });
        for ([_]u32{ ch.BLACKWELL_INLINE_TO_MEMORY_A, ch.FERMI_TWOD_A, ch.BLACKWELL_B, ch.BLACKWELL_COMPUTE_B }) |class| {
            r.addClass(.{ .class = class, .parents = &.{ch.BLACKWELL_CHANNEL_GPFIFO_B}, .size = 0, .check = checkGrObject, .ctx = c });
        }
        const ctls = .{
            .{ ch.NV2080_CTRL_CMD_FIFO_GET_DEVICE_INFO_TABLE, ch.DeviceInfoParams, deviceInfo },
            .{ ch.NV2080_CTRL_CMD_CE_GET_FAULT_METHOD_BUFFER_SIZE, ch.FaultMethodBufferParams, faultMethodBuffer },
            .{ ch.NV2080_CTRL_CMD_INTERNAL_STATIC_KGR_GET_CONTEXT_BUFFERS_INFO, ch.CtxBuffersParams, ctxBuffers },
            .{ ch.NV2080_CTRL_CMD_INTERNAL_INTR_GET_KERNEL_TABLE, ch.IntrTableParams, intrTable },
            .{ ch.NV2080_CTRL_CMD_GPU_GET_FERMI_GPC_INFO, ch.GpcInfoParams, gpcInfo },
            .{ ch.NV2080_CTRL_CMD_GPU_GET_FERMI_TPC_INFO, ch.TpcInfoParams, tpcInfo },
            .{ ch.NV2080_CTRL_CMD_GR_GET_ZCULL_INFO, ch.ZcullParams, zcullInfo },
            .{ ch.NV2080_CTRL_CMD_GPU_PROMOTE_CTX, ch.PromoteParams, promote },
            .{ ch.NVA06F_CTRL_CMD_BIND, ch.BindParams, bind },
            .{ ch.NVA06F_CTRL_CMD_GPFIFO_SCHEDULE, ch.ScheduleParams, schedule },
        };
        inline for (ctls) |e| r.addControl(e[0], .{ .ctx = c, .f = e[2], .size = @sizeOf(e[1]) });
        m.on_write = .{ .ctx = c, .f = onWrite };
        m.regs.put(ch.CE_GRCE_MASK, GRCE_MASK) catch unreachable;
    }

    fn self(ctx: ?*anyopaque) *ChanModel {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn internalOnly(o: *const rmm.Obj) bool {
        return o.client == INTERNAL_CLIENT and o.handle == INTERNAL_SUBDEVICE;
    }

    fn engine(nv2080: u32) ?Eng {
        for (ENGINES) |e| {
            const t: u32 = if (e.rm_type == ch.RM_ENGINE_TYPE_GR0) ch.NV2080_ENGINE_TYPE_GR0 else if (e.rm_type >= ch.RM_ENGINE_TYPE_COPY0 and e.rm_type <= ch.RM_ENGINE_TYPE_COPY19) ch.nv2080Copy(e.rm_type - ch.RM_ENGINE_TYPE_COPY0) else 0xffff;
            if (t == nv2080) return e;
        }
        return null;
    }

    /// The live channel `chid`: GSP-RM still has its object.
    pub fn live(c: *ChanModel, chid: u32) ?*Chan {
        const st = c.chans.getPtr(chid) orelse return null;
        if (c.m.rm.find(st.client, st.handle) == null) return null;
        return st;
    }

    /// The channel GSP-RM has under `client` as `handle`.
    fn byHandle(c: *ChanModel, client: u32, handle: u32) ?*Chan {
        var it = c.chans.iterator();
        while (it.next()) |e| if (e.value_ptr.client == client and e.value_ptr.handle == handle) {
            if (c.m.rm.find(client, handle) == null) return null;
            return e.value_ptr;
        };
        return null;
    }

    // Classes.

    fn checkChannel(ctx: ?*anyopaque, m: *Model, client: u32, parent: *rmm.Obj, handle: u32, params: []u8) u32 {
        const c = self(ctx);
        const p = std.mem.bytesToValue(ch.ChannelAllocParams, params[0..@sizeOf(ch.ChannelAllocParams)]);
        const vas = m.rm.find(client, p.h_va_space) orelse return rm.NV_ERR_INVALID_OBJECT_HANDLE;
        if (vas.class != rm.FERMI_VASPACE_A or vas.parent != parent.handle) return rm.NV_ERR_INVALID_OBJECT;
        const e = engine(p.engine_type) orelse return rm.NV_ERR_INVALID_ARGUMENT;
        const chid = ch.flagsChid(p.flags);
        if (chid == 0 or chid >= 2048) return rm.NV_ERR_INVALID_ARGUMENT;
        if (p.flags & ch.NVOS04_FLAGS_USERD_INDEX_PAGE_FIXED == 0) return rm.NV_ERR_INVALID_ARGUMENT;
        if (c.live(chid) != null) return rm.NV_ERR_IN_USE;
        if (p.instance_mem.size != 0x1000 or p.instance_mem.address_space != ch.ADDR_FBMEM or p.instance_mem.base % 0x1000 != 0) return rm.NV_ERR_INVALID_ARGUMENT;
        if (p.ramfc_mem.base != p.instance_mem.base or p.ramfc_mem.size != 0x200) return rm.NV_ERR_INVALID_ARGUMENT;
        // A page's address, as nouveau gives one.
        if (p.userd_mem.size != ch.USERD_SIZE or p.userd_mem.address_space != ch.ADDR_FBMEM or p.userd_mem.base % 0x1000 != 0) return rm.NV_ERR_INVALID_ARGUMENT;
        if (p.mthdbuf_mem.size != MTHDBUF_SIZE or p.mthdbuf_mem.address_space != ch.ADDR_SYSMEM) return rm.NV_ERR_INVALID_ARGUMENT;
        if (m.dmaAt(p.mthdbuf_mem.base, MTHDBUF_SIZE) == null) m.violate("a channel's method buffer where the card has no memory");
        if (c.view.vram(p.instance_mem.base, 0x1000) == null or c.view.vram(p.userd_mem.base, 0x200) == null) m.violate("a channel's instance block or USERD outside VRAM");
        if (c.view.vram(p.instance_mem.base, 0x1000)) |inst| {
            if (!std.mem.allEqual(u8, inst, 0)) m.violate("a channel's instance block that is not clear");
        }
        const admin = p.internal_flags & 3 == ch.INTERNALFLAGS_PRIVILEGE_ADMIN;
        if (admin != (p.flags & ch.NVOS04_FLAGS_PRIVILEGED_CHANNEL != 0)) return rm.NV_ERR_INVALID_ARGUMENT;
        if (p.gp_fifo_entries == 0 or p.internal_flags & 3 > 1) return rm.NV_ERR_INVALID_ARGUMENT;
        if (p.internal_flags & 0xc != ch.INTERNALFLAGS_ERROR_NOTIFIER_NONE) return rm.NV_ERR_INVALID_ARGUMENT;
        // The golden channel's GPFIFO is never run; any other is mapped.
        const golden = !c.golden_done;
        if (!golden) {
            const st = c.view.mapping(client, p.gp_fifo_offset) orelse return rm.NV_ERR_INVALID_OFFSET;
            if (p.gp_fifo_offset + 8 * @as(u64, p.gp_fifo_entries) > st.va + st.size) return rm.NV_ERR_INVALID_LIMIT;
        }
        c.chans.put(c.gpa, chid, .{
            .client = client,
            .handle = handle,
            .vas = p.h_va_space,
            .nv2080 = p.engine_type,
            .runlist = e.runlist,
            .gpfifo_va = p.gp_fifo_offset,
            .entries = p.gp_fifo_entries,
            .userd = p.userd_mem.base,
            .golden = golden,
            .priv = admin,
        }) catch unreachable;
        return rm.NV_OK;
    }

    fn checkCe(ctx: ?*anyopaque, m: *Model, client: u32, parent: *rmm.Obj, handle: u32, params: []u8) u32 {
        _ = m;
        _ = handle;
        const c = self(ctx);
        const st = c.byHandle(client, parent.handle) orelse return rm.NV_ERR_INVALID_OBJECT_PARENT;
        const p = std.mem.bytesToValue(ch.CeAllocParams, params[0..8]);
        if (p.version != 1) return rm.NV_ERR_INVALID_ARGUMENT;
        const e = engine(p.engine_type) orelse return rm.NV_ERR_INVALID_ARGUMENT;
        if (e.rm_type < ch.RM_ENGINE_TYPE_COPY0) return rm.NV_ERR_INVALID_ARGUMENT;
        // On the channel's runlist: its own copy engine, or the graphics
        // engine's beside it.
        if (e.runlist != st.runlist) return rm.NV_ERR_INVALID_ARGUMENT;
        return rm.NV_OK;
    }

    fn checkGrObject(ctx: ?*anyopaque, m: *Model, client: u32, parent: *rmm.Obj, handle: u32, params: []u8) u32 {
        _ = params;
        const c = self(ctx);
        const st = c.byHandle(client, parent.handle) orelse return rm.NV_ERR_INVALID_OBJECT_PARENT;
        if (st.nv2080 != ch.NV2080_ENGINE_TYPE_GR0) return rm.NV_ERR_INVALID_CLASS;
        if (!st.promoted) return rm.NV_ERR_INVALID_STATE;
        if (st.golden) {
            if (handle != ch.HANDLE_GOLDEN_3D) m.violate("the golden channel's object not the 3D class's");
            c.golden_done = true;
        }
        return rm.NV_OK;
    }

    // Controls.

    fn deviceInfo(ctx: ?*anyopaque, m: *Model, o: *rmm.Obj, params: []u8) u32 {
        _ = m;
        const c = self(ctx);
        if (!internalOnly(o)) return rm.NV_ERR_INVALID_OBJECT;
        var p = std.mem.bytesToValue(ch.DeviceInfoParams, params[0..@sizeOf(ch.DeviceInfoParams)]);
        const base = p.base_index;
        if (base > ENGINES.len) return rm.NV_ERR_INVALID_ARGUMENT;
        const n: u32 = @min(c.page, @as(u32, ENGINES.len) - base);
        p.num_entries = n;
        p.more = @intFromBool(base + n < ENGINES.len);
        for (0..n) |i| {
            const e = ENGINES[base + i];
            var d = std.mem.zeroes(ch.DeviceEntry);
            d.engine_data[ch.INFO_RM_ENGINE_TYPE] = e.rm_type;
            d.engine_data[ch.INFO_RUNLIST] = e.runlist;
            d.num_pbdmas = 1;
            p.entries[i] = d;
        }
        @memcpy(params[0..@sizeOf(ch.DeviceInfoParams)], std.mem.asBytes(&p));
        return rm.NV_OK;
    }

    fn faultMethodBuffer(ctx: ?*anyopaque, m: *Model, o: *rmm.Obj, params: []u8) u32 {
        _ = ctx;
        _ = m;
        if (!internalOnly(o)) return rm.NV_ERR_INVALID_OBJECT;
        std.mem.writeInt(u32, params[0..4], MTHDBUF_SIZE, .little);
        return rm.NV_OK;
    }

    pub const CTX_SIZES = [_][2]u32{
        .{ ch.CTX_ID_GRAPHICS, 0x8000 },
        .{ ch.CTX_ID_PATCH, 0x2000 },
        .{ ch.CTX_ID_BUNDLE_CB, 0x4000 },
        .{ ch.CTX_ID_PAGEPOOL, 0x4000 },
        .{ ch.CTX_ID_ATTRIBUTE_CB, 0x3000 },
        .{ ch.CTX_ID_RTV_CB_GLOBAL, 0x1000 },
        .{ ch.CTX_ID_FECS_EVENT, 0x1000 },
        .{ ch.CTX_ID_PRIV_ACCESS_MAP, 0x1000 },
        .{ ch.CTX_ID_ZCULL, 0x800 },
    };

    fn ctxBuffers(ctx: ?*anyopaque, m: *Model, o: *rmm.Obj, params: []u8) u32 {
        _ = ctx;
        _ = m;
        if (!internalOnly(o)) return rm.NV_ERR_INVALID_OBJECT;
        var p: ch.CtxBuffersParams = .{};
        for (CTX_SIZES) |s| p.engines[0][s[0]] = .{ .size = s[1], .alignment = 0x1000 };
        @memcpy(params[0..@sizeOf(ch.CtxBuffersParams)], std.mem.asBytes(&p));
        return rm.NV_OK;
    }

    fn intrTable(ctx: ?*anyopaque, m: *Model, o: *rmm.Obj, params: []u8) u32 {
        _ = ctx;
        _ = m;
        if (!internalOnly(o)) return rm.NV_ERR_INVALID_OBJECT;
        var p: ch.IntrTableParams = .{};
        var n: u32 = 0;
        p.table[n] = .{ .engine_idx = MC_ENGINE_IDX_GSP, .pmc_intr_mask = 0, .vector_stall = 0x80, .vector_nonstall = 0xffff_ffff };
        n += 1;
        for (ENGINES) |e| {
            const idx: u32 = if (e.rm_type == ch.RM_ENGINE_TYPE_GR0) ch.MC_ENGINE_IDX_GR0 else if (e.rm_type <= ch.RM_ENGINE_TYPE_COPY19) ch.MC_ENGINE_IDX_CE0 + e.rm_type - ch.RM_ENGINE_TYPE_COPY0 else 0x60;
            p.table[n] = .{ .engine_idx = @intCast(idx), .pmc_intr_mask = 0, .vector_stall = 0x90 + n, .vector_nonstall = e.nonstall };
            n += 1;
        }
        p.table_len = n;
        @memcpy(params[0..@sizeOf(ch.IntrTableParams)], std.mem.asBytes(&p));
        return rm.NV_OK;
    }

    fn gpcInfo(ctx: ?*anyopaque, m: *Model, o: *rmm.Obj, params: []u8) u32 {
        _ = ctx;
        _ = m;
        _ = o;
        std.mem.writeInt(u32, params[0..4], GPC_MASK, .little);
        return rm.NV_OK;
    }

    fn tpcInfo(ctx: ?*anyopaque, m: *Model, o: *rmm.Obj, params: []u8) u32 {
        _ = ctx;
        _ = m;
        _ = o;
        const gpc = std.mem.readInt(u32, params[0..4], .little);
        if (gpc >= 32 or GPC_MASK & (@as(u32, 1) << @intCast(gpc)) == 0) return rm.NV_ERR_INVALID_ARGUMENT;
        std.mem.writeInt(u32, params[4..8], TPC_MASK, .little);
        return rm.NV_OK;
    }

    fn zcullInfo(ctx: ?*anyopaque, m: *Model, o: *rmm.Obj, params: []u8) u32 {
        _ = ctx;
        _ = m;
        _ = o;
        var z: ch.ZcullParams = .{ .width_align_pixels = 32, .height_align_pixels = 32, .pixel_squares_by_aliquots = 0x400, .aliquot_total = 0x800, .region_byte_multiplier = 0x20, .region_header_size = 0x10, .subregion_header_size = 0x8, .subregion_count = 0x10, .subregion_width_align_pixels = 64, .subregion_height_align_pixels = 16 };
        @memcpy(params[0..40], std.mem.asBytes(&z));
        return rm.NV_OK;
    }

    fn promote(ctx: ?*anyopaque, m: *Model, o: *rmm.Obj, params: []u8) u32 {
        const c = self(ctx);
        const p = std.mem.bytesToValue(ch.PromoteParams, params[0..@sizeOf(ch.PromoteParams)]);
        if (p.h_chan_client != o.client) return rm.NV_ERR_INVALID_ARGUMENT;
        if (p.engine_type != ch.NV2080_ENGINE_TYPE_GR0) return rm.NV_ERR_INVALID_ARGUMENT;
        const st = c.byHandle(p.h_chan_client, p.h_object) orelse return rm.NV_ERR_INVALID_OBJECT_HANDLE;
        if (st.nv2080 != ch.NV2080_ENGINE_TYPE_GR0) return rm.NV_ERR_INVALID_STATE;
        if (p.entry_count == 0 or p.entry_count > ch.PROMOTE_MAX) return rm.NV_ERR_INVALID_ARGUMENT;
        var seen: u32 = 0;
        for (p.entries[0..p.entry_count]) |e| {
            if (e.buffer_id > 15) return rm.NV_ERR_INVALID_ARGUMENT;
            seen |= @as(u32, 1) << @intCast(e.buffer_id);
            if (e.initialize != 0 and (e.gpu_phys_addr == 0 or e.size == 0 or c.view.vram(e.gpu_phys_addr, @intCast(e.size)) == null)) return rm.NV_ERR_INVALID_ARGUMENT;
            if (e.initialize != 0 and !std.mem.allEqual(u8, c.view.vram(e.gpu_phys_addr, @intCast(e.size)).?, 0)) m.violate("a context buffer given that is not clear");
            if (e.nonmapped == 0) {
                const mp = c.view.mapping(o.client, e.gpu_virt_addr) orelse {
                    m.violate("a context buffer promoted at an address not mapped");
                    return rm.NV_ERR_INVALID_ARGUMENT;
                };
                if (!mp.flags.priv) m.violate("a context buffer mapped without privilege");
            }
        }
        const own = (@as(u32, 1) << ch.PROMOTE_MAIN) | (@as(u32, 1) << ch.PROMOTE_PATCH);
        if (seen & own != own) return rm.NV_ERR_INVALID_ARGUMENT;
        if (st.golden and seen & (@as(u32, 1) << ch.PROMOTE_UNRESTRICTED_PRIV_ACCESS_MAP) == 0) m.violate("the golden context without every buffer");
        if (!st.golden and !c.golden_done) m.violate("a channel's context promoted before the golden context");
        // nouveau's order: a channel is bound and scheduled when made.
        if (!st.golden and !st.scheduled) m.violate("a channel's context promoted before the channel was scheduled");
        st.promoted = true;
        c.promotes += 1;
        return rm.NV_OK;
    }

    fn bind(ctx: ?*anyopaque, m: *Model, o: *rmm.Obj, params: []u8) u32 {
        _ = m;
        const c = self(ctx);
        const st = c.byHandle(o.client, o.handle) orelse return rm.NV_ERR_INVALID_OBJECT_HANDLE;
        if (std.mem.readInt(u32, params[0..4], .little) != st.nv2080) return rm.NV_ERR_INVALID_ARGUMENT;
        if (st.bound) return rm.NV_ERR_INVALID_STATE;
        st.bound = true;
        return rm.NV_OK;
    }

    fn schedule(ctx: ?*anyopaque, m: *Model, o: *rmm.Obj, params: []u8) u32 {
        _ = m;
        const c = self(ctx);
        const st = c.byHandle(o.client, o.handle) orelse return rm.NV_ERR_INVALID_OBJECT_HANDLE;
        if (!st.bound) return rm.NV_ERR_INVALID_STATE;
        st.scheduled = params[0] != 0;
        return rm.NV_OK;
    }

    // The engine.

    fn onWrite(ctx: *anyopaque, m: *Model, off: u32, value: u32) bool {
        const c: *ChanModel = @ptrCast(@alignCast(ctx));
        if (off == regs.VF_DOORBELL) {
            c.doorbells += 1;
            if (value & (1 << 30) == 0) m.violate("a doorbell without bit 30");
            const chid = value & 0xffff;
            const st = c.live(chid) orelse {
                // A channel GSP-RM freed (after an error, say) may still be
                // rung once by a driver that has not seen it yet: but never
                // one that was never made.
                if (c.chans.get(chid) == null) m.violate("a doorbell for a channel never made");
                return true;
            };
            if ((value >> 16) & 0x3fff != st.runlist) m.violate("a doorbell naming the wrong runlist");
            if (!st.scheduled) m.violate("a doorbell for a channel not scheduled");
            if (c.hold) {
                c.rung.append(c.gpa, chid) catch unreachable;
            } else c.runChannel(chid);
            return true;
        }
        if (off >= regs.VF_INTR_LEAF and off < regs.VF_INTR_LEAF + 4 * regs.VF_INTR_LEAVES) {
            const v = m.regs.get(off) orelse 0;
            m.regs.put(off, v & ~value) catch unreachable;
            return true;
        }
        if (off >= regs.VF_INTR_LEAF_EN_SET and off < regs.VF_INTR_LEAF_EN_SET + 4 * regs.VF_INTR_LEAVES) {
            c.leaf_en[(off - regs.VF_INTR_LEAF_EN_SET) / 4] |= value;
            return true;
        }
        if (off >= regs.VF_INTR_LEAF_EN_CLEAR and off < regs.VF_INTR_LEAF_EN_CLEAR + 4 * regs.VF_INTR_LEAVES) {
            c.leaf_en[(off - regs.VF_INTR_LEAF_EN_CLEAR) / 4] &= ~value;
            return true;
        }
        if (off == regs.VF_INTR_TOP_EN_SET) {
            c.top_en |= value;
            return true;
        }
        if (off == regs.VF_INTR_TOP_EN_CLEAR) {
            c.top_en &= ~value;
            return true;
        }
        return false;
    }

    /// The work held, run.
    pub fn run(c: *ChanModel) void {
        const rung = c.rung.toOwnedSlice(c.gpa) catch unreachable;
        defer c.gpa.free(rung);
        for (rung) |chid| c.runChannel(chid);
    }

    /// GSP-RM's robust-channel error on `chid`, as it posts it.
    pub fn rc(c: *ChanModel, chid: u32, except: u32) void {
        c.rcs += 1;
        var msg = std.mem.zeroes(ch.RcTriggered);
        if (c.chans.getPtr(chid)) |st| {
            st.dead = true;
            msg.nv2080_engine_type = st.nv2080;
        }
        msg.chid = chid;
        msg.except_type = except;
        msg.except_level = 1;
        c.m.post(rm.EVENT_RC_TRIGGERED, 0, 0, std.mem.asBytes(&msg));
    }

    fn runChannel(c: *ChanModel, chid: u32) void {
        const st = c.live(chid) orelse return;
        if (st.dead) return;
        const ud = c.view.vram(st.userd, ch.USERD_SIZE) orelse return;
        const put = std.mem.readInt(u32, ud[ch.USERD_GP_PUT..][0..4], .little);
        if (put >= st.entries) {
            c.m.violate("GP_PUT past the GPFIFO");
            return;
        }
        while (st.get != put) {
            const e = c.view.at(st.client, st.gpfifo_va + 8 * @as(u64, st.get), 8) orelse return c.rc(chid, EXCEPT_MMU_FAULT);
            const word = std.mem.readInt(u64, e[0..8], .little);
            const lo: u32 = @truncate(word);
            const hi: u32 = @truncate(word >> 32);
            const va = @as(u64, hi & 0xff) << 32 | lo;
            const len = ((hi >> 10) & 0x1f_ffff) * 4;
            if (len > 0) {
                const push = c.view.at(st.client, va, len) orelse return c.rc(chid, EXCEPT_MMU_FAULT);
                if (!c.methods(chid, st, push)) return;
            }
            st.ran += 1;
            st.get = (st.get + 1) % st.entries;
            std.mem.writeInt(u32, ud[ch.USERD_GP_GET..][0..4], st.get, .little);
        }
    }

    /// A push buffer's methods: false when the channel died of them.
    fn methods(c: *ChanModel, chid: u32, st: *Chan, push: []const u8) bool {
        var sem_addr: u64 = 0;
        var payload: u32 = 0;
        var i: usize = 0;
        const words = push.len / 4;
        while (i < words) {
            const h = std.mem.readInt(u32, push[i * 4 ..][0..4], .little);
            i += 1;
            const op = h >> 29;
            const count = (h >> 16) & 0x1fff;
            const subc = (h >> 13) & 7;
            var mthd = (h & 0xfff) << 2;
            if (op == ch.SEC_OP_IMMD) {
                if (subc == 0) {
                    c.host(chid, st, mthd, count, &sem_addr, &payload) catch return false;
                } else c.engineMethod(chid, st, subc, mthd, count) catch return false;
                continue;
            }
            if (op != ch.SEC_OP_INC and op != ch.SEC_OP_NON_INC and op != ch.SEC_OP_ONE_INC) continue;
            var k: u32 = 0;
            while (k < count and i < words) : (k += 1) {
                const data = std.mem.readInt(u32, push[i * 4 ..][0..4], .little);
                i += 1;
                if (subc == 0) {
                    c.host(chid, st, mthd, data, &sem_addr, &payload) catch return false;
                } else c.engineMethod(chid, st, subc, mthd, data) catch return false;
                if (op == ch.SEC_OP_INC or (op == ch.SEC_OP_ONE_INC and k == 0)) mthd += 4;
            }
        }
        return true;
    }

    /// A method on an engine's subchannel: `SET_OBJECT` names its class;
    /// the copy class's parameters and `LAUNCH_DMA` run a pitch-linear
    /// copy between two ranges of the address space, row by row; other
    /// classes' methods are skipped.
    fn engineMethod(c: *ChanModel, chid: u32, st: *Chan, subc: u32, mthd: u32, data: u32) error{Dead}!void {
        if (mthd == 0) {
            st.subc_class[subc] = data & 0xffff;
            return;
        }
        if (st.subc_class[subc] != ch.BLACKWELL_DMA_COPY_B) return;
        if (mthd >= 0x400 and mthd <= 0x41c) {
            st.ce[(mthd - 0x400) / 4] = data;
            return;
        }
        if (mthd != 0x300) return;
        // Pitch on both sides, both virtual, several lines: what the driver's
        // copies are; anything else is not modelled.
        if (data & ((1 << 7) | (1 << 8) | (1 << 9)) != (1 << 7) | (1 << 8) | (1 << 9) or data & ((1 << 12) | (1 << 13)) != 0) {
            c.m.violate("a copy the model does not take");
            return;
        }
        const src = @as(u64, st.ce[0] & 0x1_ffff) << 32 | st.ce[1];
        const dst = @as(u64, st.ce[2] & 0x1_ffff) << 32 | st.ce[3];
        const len: usize = st.ce[6];
        var row: u64 = 0;
        while (row < st.ce[7]) : (row += 1) {
            const s = c.view.at(st.client, src + row * st.ce[4], len) orelse {
                c.rc(chid, EXCEPT_MMU_FAULT);
                return error.Dead;
            };
            const d = c.view.at(st.client, dst + row * st.ce[5], len) orelse {
                c.rc(chid, EXCEPT_MMU_FAULT);
                return error.Dead;
            };
            @memcpy(d, s);
        }
        c.copies += 1;
    }

    fn host(c: *ChanModel, chid: u32, st: *Chan, mthd: u32, data: u32, sem_addr: *u64, payload: *u32) error{Dead}!void {
        switch (mthd) {
            ch.NVC36F_SEM_ADDR_LO => sem_addr.* = (sem_addr.* & ~@as(u64, 0xffff_ffff)) | data,
            ch.NVC36F_SEM_ADDR_LO + 4 => sem_addr.* = (sem_addr.* & 0xffff_ffff) | @as(u64, data & 0xff) << 32,
            ch.NVC36F_SEM_ADDR_LO + 8 => payload.* = data,
            ch.NVC36F_SEM_EXECUTE => if (data & 7 == ch.SEM_EXECUTE_RELEASE) {
                const at = c.view.at(st.client, sem_addr.*, 4) orelse {
                    c.rc(chid, EXCEPT_MMU_FAULT);
                    return error.Dead;
                };
                std.mem.writeInt(u32, at[0..4], payload.*, .little);
                st.released += 1;
            },
            ch.NVC36F_NON_STALL_INTERRUPT => {
                const e = engine(st.nv2080) orelse return;
                const leaf = regs.VF_INTR_LEAF + 4 * (e.nonstall / 32);
                const v = c.m.regs.get(leaf) orelse 0;
                c.m.regs.put(leaf, v | (@as(u32, 1) << @intCast(e.nonstall % 32))) catch unreachable;
            },
            else => {},
        }
    }
};
