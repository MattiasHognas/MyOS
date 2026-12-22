//! The GB20x's display for the driver's host tests, joined to the card's
//! model (`nvidia_model.zig`, its `disp`): GSP-RM's display objects and
//! controls (in the RM model), the card's VRAM as the display uses it and
//! a stand-in for the driver's VRAM manager over it, and the display
//! itself: on each channel's `PUT` the words since its `GET` read from
//! the push buffer in VRAM and taken apart, every method kept, and each
//! update checked as the hardware would take it or hang on it:
//!
//! - a core update: each head that has an output has a raster whose
//!   fields are in order, a pixel clock, a viewport inside it, and a SOR
//!   GSP-RM assigned to that output, set to a protocol the output speaks
//!   and owned by the head; the windows it is interlocked with have each
//!   sent an update that waits for it; its notifier written `FINISHED`.
//! - a window update: its head has an output (now, or by the core update
//!   it waits for); taken at the head's next vblank (every
//!   `VBLANK_US`), when its surface is checked (inside VRAM or inside
//!   memory the card reaches by DMA, its pitch and size) and becomes what
//!   the head shows, and its notifier is written `BEGUN`.
//! - DisplayPort: GSP-RM's capabilities, the sink's DPCD and its EDID
//!   over AUX's I2C, training (the sink awake, lanes and a rate both
//!   the sink and the GPU run, enhanced framing only where the sink has
//!   it), the SST stream on the SOR GSP-RM assigned (watermark in range,
//!   the link's framing), and a core update driving a DisplayPort SOR
//!   only on a trained link with its stream that carries the mode.
//! - every `PUT` after a flush of BAR 1's writes, inside the push buffer,
//!   of a channel GSP-RM made, whose push buffer it was told of.
//!
//! What it shows can be read back pixel by pixel (`pixel`). Outputs and
//! their EDIDs are set by the tests, and plugged or unplugged with
//! GSP-RM's hot-plug event (`plug`).

const std = @import("std");
const nv = @import("nvidia");
const rm = nv.rm;
const evo = nv.evo;
const regs = nv.regs;
const dsp = nv.disp;
const dsp_dp = nv.dp;
const vram_mod = nv.vram;
const Model = @import("nvidia_model.zig").Model;
const rmm = @import("nvidia_rm_model.zig");

pub const VRAM_SIZE: u64 = 64 << 20;
pub const VBLANK_US: u64 = 16_667;
pub const HEADS = 4;
pub const WINDOWS = 8;
pub const SORS = 4;

pub const OutputCfg = struct {
    id: u5,
    /// `OR_PROTOCOL_SOR_*`.
    protocol: u32,
    connector_type: u32 = 0x61,
    connected: bool = false,
    edid: []const u8 = &.{},
    /// A DisplayPort sink: what its DPCD says.
    sink: DpSink = .{},
    /// What GSP-RM's training and the sink are at.
    dp: DpState = .{},
};

pub const DpSink = struct {
    /// `MAX_LINK_RATE` in 0.27 Gb/s units, `MAX_LANE_COUNT`.
    max_bw: u8 = 0x1e,
    lanes: u8 = 4,
    enhanced_framing: bool = true,
    /// The extended receiver capabilities (DPCD 0x2200), where the sink
    /// has them: their revision and `MAX_LINK_RATE`.
    ext: ?struct { rev: u8 = 0x14, max_bw: u8 = 0x1e } = null,
    /// The sink adjusts the drive after training
    /// (`POST_LT_ADJ_REQ_SUPPORTED`, no pattern 4): how many times it
    /// asks for another after each training it is let to.
    post_lt: bool = false,
    post_lt_asks: u32 = 2,
    /// Trainings after which the lanes do not hold once it has adjusted.
    post_lt_drops: u32 = 0,
    /// Trainings at a rate above this fail (null: none do).
    train_max_bw: ?u32 = null,
    /// The sink does not answer on AUX.
    aux_dead: bool = false,
    /// The next so many transactions the sink defers; the next so many
    /// I2C ones its I2C side defers.
    defers: u32 = 0,
    i2c_defers: u32 = 0,
    /// The next so many AUX controls, and trainings, GSP-RM answers
    /// "busy, try again in `busy_ms`".
    aux_busy: u32 = 0,
    train_busy: u32 = 0,
    busy_ms: u32 = 20,
    /// The next so many writes of `SET_POWER` the sink does not take.
    power_nacks: u32 = 0,
};

pub const DpStream = struct { head: u32, sor: u32, watermark: u32, hblank: u32, vblank: u32 };

pub const DpState = struct {
    /// DPCD `SET_POWER`: asleep (D3) until woken.
    power: u8 = dsp_dp.SET_POWER_D3,
    lanes: u32 = 0,
    bw: u32 = 0,
    enhanced_framing: bool = false,
    stream: ?DpStream = null,
    trainings: u32 = 0,
    i2c_offset: u32 = 0,
    segment: u32 = 0,
    aux: u32 = 0,
    /// The lanes no longer hold (the sink was switched off and on, or
    /// its cable pulled): until the link is trained again.
    eq_lost: bool = false,
    /// `LANE_COUNT_SET`'s grant, set by a training that lets the sink
    /// adjust; what the sink has still to ask for, what its lanes ask
    /// for now, and whether the SOR was set to that.
    granted: bool = false,
    asks_left: u32 = 0,
    ask: u8 = 0,
    ask_driven: bool = true,
    /// No status was read since the training: what the lanes ask for
    /// then is what the training left, a new ask comes after.
    fresh: bool = false,
    drives: u32 = 0,
};

pub const Shown = struct {
    addr: u64,
    target: u32,
    width: u32,
    height: u32,
    pitch: u32,
    format: u32,
    x: u32,
    y: u32,
};

const Methods = std.AutoHashMapUnmanaged(u32, u32);

const Chan = struct {
    class: u32,
    inst: u32,
    get: u32 = 0,
    armed: Methods = .empty,
};

const PushBuf = struct { class: u32, inst: u32, addr: u64 };

const Snapshot = struct {
    methods: Methods,
    wimm: ?Methods,
};

const HeldBlock = struct { addr: u64, size: u64 };

pub const DispModel = struct {
    gpa: std.mem.Allocator,
    m: *Model,
    vram: []align(4096) u8,
    /// The VRAM is the test's (the whole driver's model), and so is what
    /// the driver holds of it (`held_fn`): no stand-in manager then.
    own_vram: bool = true,
    held_fn: ?*const fn (ctx: *anyopaque, addr: u64, len: u64) bool = null,
    held_ctx: ?*anyopaque = null,
    blocks: std.ArrayList(HeldBlock) = .empty,
    /// The stand-in copies (a copy engine's work) when set.
    copy_engine: bool = true,
    /// Allocations refused after this many more (null: never).
    vram_fail_after: ?u32 = null,
    copies: u32 = 0,

    outputs: std.ArrayList(OutputCfg) = .empty,
    /// What `DP_GET_CAPS` says of the GPU.
    gpu_max_rate: u32 = dsp_dp.CAPS_RATE_8_10,
    increased_wm: bool = false,
    sors: [SORS]u32 = @splat(0),
    inst_mem: ?u64 = null,
    pushbufs: std.ArrayList(PushBuf) = .empty,

    core: Chan = .{ .class = evo.GB202_DISP_CORE_CHANNEL_DMA, .inst = 0 },
    windows: [WINDOWS]Chan = undefined,
    wimms: [WINDOWS]Chan = undefined,
    core_active: Methods = .empty,
    /// A window's update waiting for a core update.
    wait_core: [WINDOWS]?Snapshot = @splat(null),
    /// A window's update taken at the next vblank.
    latch: [WINDOWS]?Snapshot = @splat(null),
    /// An immediate channel's update waiting for its window's.
    wimm_wait: [WINDOWS]?Methods = @splat(null),
    win_active: [WINDOWS]Methods = @splat(.empty),
    shown: [HEADS]?Shown = @splat(null),
    vblank_index: u64 = 0,

    flushed: bool = false,
    flushes: u32 = 0,
    core_updates: u32 = 0,
    window_updates: u32 = 0,
    latched: u32 = 0,
    puts: u32 = 0,
    brightc_loaded: bool = false,
    /// No notifier is written (a display that takes updates and never
    /// says so), and every channel's `GET` reads as 0 (one that never
    /// says how far it has read), for the driver's time limits.
    no_notifiers: bool = false,
    get_stuck: bool = false,
    /// Where the last two notifiers of window updates were written.
    ntfy_last: u64 = 0,
    ntfy_prev: u64 = 0,
    /// Each core update's methods, for the tests to look at: the last.
    last_core: Methods = .empty,

    pub fn init(gpa: std.mem.Allocator, m: *Model) !*DispModel {
        const v = try gpa.alignedAlloc(u8, .fromByteUnits(4096), VRAM_SIZE);
        @memset(v, 0x5a);
        return initOver(gpa, m, v, true);
    }

    /// Over VRAM of the test's (`own`: freed with the model), what the
    /// driver holds of it said by `held` once set.
    pub fn initOver(gpa: std.mem.Allocator, m: *Model, v: []align(4096) u8, own: bool) !*DispModel {
        const dm = try gpa.create(DispModel);
        dm.* = .{ .gpa = gpa, .m = m, .vram = v, .own_vram = own };
        for (0..WINDOWS) |i| {
            dm.windows[i] = .{ .class = evo.GB202_DISP_WINDOW_CHANNEL_DMA, .inst = @intCast(i) };
            dm.wimms[i] = .{ .class = evo.GB202_DISP_WINDOW_IMM_CHANNEL_DMA, .inst = @intCast(i) };
        }
        m.disp = dm;
        dm.vblank_index = m.now / VBLANK_US;
        const r = &m.rm;
        // GSP-RM's own objects, unless the channels' model made them.
        if (m.internal[0] == 0) {
            m.internal = .{ 0xc1e0_0002, 0xde1e_0003, 0x5d1e_0004 };
            r.internal.append(r.gpa, .{ .client = m.internal[0], .parent = 0, .handle = m.internal[0], .class = 0 }) catch unreachable;
            r.internal.append(r.gpa, .{ .client = m.internal[0], .parent = m.internal[0], .handle = m.internal[1], .class = rm.NV01_DEVICE_0 }) catch unreachable;
            r.internal.append(r.gpa, .{ .client = m.internal[0], .parent = m.internal[1], .handle = m.internal[2], .class = rm.NV20_SUBDEVICE_0 }) catch unreachable;
        }
        r.addClass(.{ .class = dsp.NV04_DISPLAY_COMMON, .parents = &.{rm.NV01_DEVICE_0}, .size = 0 });
        r.addClass(.{ .class = evo.GB202_DISP, .parents = &.{rm.NV01_DEVICE_0}, .size = 0 });
        inline for (.{ evo.GB202_DISP_CORE_CHANNEL_DMA, evo.GB202_DISP_WINDOW_CHANNEL_DMA, evo.GB202_DISP_WINDOW_IMM_CHANNEL_DMA }) |c| {
            r.addClass(.{ .class = c, .parents = &.{evo.GB202_DISP}, .size = @sizeOf(dsp.ChannelDmaParams) });
        }
        const C = struct {
            fn add(rr: *rmm.RmModel, d: *DispModel, cmd: u32, comptime T: type, comptime f: anytype) void {
                const W = struct {
                    fn call(ctx: ?*anyopaque, mm: *Model, obj: *rmm.Obj, params: []u8) u32 {
                        _ = mm;
                        const self: *DispModel = @ptrCast(@alignCast(ctx.?));
                        const p: *align(1) T = @ptrCast(params.ptr);
                        return f(self, obj, p);
                    }
                };
                rr.addControl(cmd, .{ .ctx = d, .f = W.call, .size = @sizeOf(T) });
            }
        };
        C.add(r, dm, dsp.NV2080_CTRL_CMD_INTERNAL_DISPLAY_WRITE_INST_MEM, dsp.WriteInstMem, writeInstMem);
        C.add(r, dm, dsp.NV2080_CTRL_CMD_INTERNAL_DISPLAY_GET_STATIC_INFO, dsp.StaticInfo, staticInfo);
        C.add(r, dm, dsp.NV2080_CTRL_CMD_INTERNAL_INIT_BRIGHTC_STATE_LOAD, dsp.BrightcState, brightc);
        C.add(r, dm, dsp.NV2080_CTRL_CMD_INTERNAL_DISPLAY_CHANNEL_PUSHBUFFER, dsp.ChannelPushbuffer, channelPushbuffer);
        C.add(r, dm, dsp.NV0073_CTRL_CMD_DP_SET_MANUAL_DISPLAYPORT, dsp.ManualDp, manualDp);
        C.add(r, dm, dsp.NV0073_CTRL_CMD_SYSTEM_GET_NUM_HEADS, dsp.NumHeads, numHeads);
        C.add(r, dm, dsp.NV0073_CTRL_CMD_SPECIFIC_GET_ALL_HEAD_MASK, dsp.AllHeadMask, allHeadMask);
        C.add(r, dm, dsp.NV0073_CTRL_CMD_SYSTEM_GET_SUPPORTED, dsp.Supported, supported);
        C.add(r, dm, dsp.NV0073_CTRL_CMD_SPECIFIC_OR_GET_INFO, dsp.OrInfo, orInfo);
        C.add(r, dm, dsp.NV0073_CTRL_CMD_SPECIFIC_GET_CONNECTOR_DATA, dsp.ConnectorData, connectorData);
        C.add(r, dm, dsp.NV0073_CTRL_CMD_SYSTEM_GET_CONNECT_STATE, dsp.ConnectState, connectState);
        C.add(r, dm, dsp.NV0073_CTRL_CMD_SPECIFIC_GET_EDID_V2, dsp.EdidV2, edidV2);
        C.add(r, dm, dsp.NV0073_CTRL_CMD_DFP_ASSIGN_SOR, dsp.AssignSor, assignSor);
        C.add(r, dm, dsp_dp.NV0073_CTRL_CMD_DP_GET_CAPS, dsp_dp.GetCaps, dpGetCaps);
        C.add(r, dm, dsp_dp.NV0073_CTRL_CMD_DP_AUXCH_CTRL, dsp_dp.AuxCtrl, dpAux);
        C.add(r, dm, dsp_dp.NV0073_CTRL_CMD_DP_CTRL, dsp_dp.DpCtrl, dpCtrl);
        C.add(r, dm, 0x0073_1346, dsp_dp.LaneData, dpLaneData);
        C.add(r, dm, dsp_dp.NV0073_CTRL_CMD_DP_CONFIG_STREAM, dsp_dp.ConfigStream, dpConfigStream);
        return dm;
    }

    pub fn deinit(dm: *DispModel) void {
        dm.m.disp = null;
        dm.blocks.deinit(dm.gpa);
        dm.outputs.deinit(dm.gpa);
        dm.pushbufs.deinit(dm.gpa);
        dm.core.armed.deinit(dm.gpa);
        dm.core_active.deinit(dm.gpa);
        dm.last_core.deinit(dm.gpa);
        for (0..WINDOWS) |i| {
            dm.windows[i].armed.deinit(dm.gpa);
            dm.wimms[i].armed.deinit(dm.gpa);
            dm.win_active[i].deinit(dm.gpa);
            if (dm.wait_core[i]) |*s| freeSnap(dm.gpa, s);
            if (dm.latch[i]) |*s| freeSnap(dm.gpa, s);
            if (dm.wimm_wait[i]) |*w| w.deinit(dm.gpa);
        }
        if (dm.own_vram) dm.gpa.free(dm.vram);
        dm.gpa.destroy(dm);
    }

    fn freeSnap(gpa: std.mem.Allocator, s: *Snapshot) void {
        s.methods.deinit(gpa);
        if (s.wimm) |*w| w.deinit(gpa);
    }

    pub fn addOutput(dm: *DispModel, o: OutputCfg) void {
        dm.outputs.append(dm.gpa, o) catch unreachable;
    }

    fn outputById(dm: *DispModel, display_id: u32) ?*OutputCfg {
        for (dm.outputs.items) |*o| if (@as(u32, 1) << o.id == display_id) return o;
        return null;
    }

    /// Output `i` plugged in (with `edid`) or out, told by GSP-RM's
    /// hot-plug event. How many event objects were told.
    pub fn plug(dm: *DispModel, i: usize, connected: bool, edid: []const u8) u32 {
        const o = &dm.outputs.items[i];
        o.connected = connected;
        // A sink pulled loses its link, whatever GSP-RM still drives.
        if (!connected and o.dp.lanes != 0) o.dp.eq_lost = true;
        o.edid = edid;
        const bit = @as(u32, 1) << o.id;
        const n: dsp.HotplugNotification = .{
            .plug_display_mask = if (connected) bit else 0,
            .unplug_display_mask = if (connected) 0 else bit,
        };
        return dm.m.rm.fire(dm.m, dsp.NV2080_NOTIFIERS_HOTPLUG, std.mem.asBytes(&n));
    }

    // The stand-in VRAM manager.

    pub fn vramIf(dm: *DispModel) vram_mod.Vram {
        return .{ .ctx = dm, .vtable = if (dm.copy_engine) &vt_copy else &vt_plain };
    }

    const vt_copy: vram_mod.Vram.VTable = .{ .alloc = vAlloc, .free = vFree, .copyIn = vCopy };
    const vt_plain: vram_mod.Vram.VTable = .{ .alloc = vAlloc, .free = vFree };

    fn vAlloc(ctx: *anyopaque, size: u64, alignment: u64) vram_mod.Error!vram_mod.Block {
        const dm: *DispModel = @ptrCast(@alignCast(ctx));
        if (alignment < 4096 or !std.math.isPowerOfTwo(alignment) or size == 0) {
            dm.m.violate("a VRAM allocation of a size or alignment the manager does not take");
            return error.NoVram;
        }
        if (dm.vram_fail_after) |*n| {
            if (n.* == 0) return error.NoVram;
            n.* -= 1;
        }
        // The lowest place it fits; the first 1 MiB is GSP-RM's.
        var at: u64 = 1 << 20;
        while (true) {
            at = std.mem.alignForward(u64, at, alignment);
            if (at + size > dm.vram.len) return error.NoVram;
            const clash = for (dm.blocks.items) |b| {
                if (at < b.addr + b.size and b.addr < at + size) break b;
            } else null;
            if (clash) |b| at = b.addr + b.size else break;
        }
        dm.blocks.append(dm.gpa, .{ .addr = at, .size = size }) catch return error.NoVram;
        return .{ .addr = at, .size = size, .cpu = dm.vram[@intCast(at)..][0..@intCast(size)] };
    }

    fn vFree(ctx: *anyopaque, block: vram_mod.Block) void {
        const dm: *DispModel = @ptrCast(@alignCast(ctx));
        for (dm.blocks.items, 0..) |b, i| {
            if (b.addr == block.addr and b.size == block.size) {
                _ = dm.blocks.swapRemove(i);
                // What the display still reads of it.
                for (dm.shown) |s| if (s) |sh| if (sh.target == @backingInt(evo.Target.vram) and sh.addr >= b.addr and sh.addr < b.addr + b.size) {
                    dm.m.violate("VRAM freed while a head shows it");
                };
                return;
            }
        }
        dm.m.violate("a VRAM block freed that is not held");
    }

    fn vCopy(ctx: *anyopaque, dst: vram_mod.Block, dst_off: u64, dst_pitch: u32, src: u64, src_pitch: u32, row_bytes: u32, rows: u32) vram_mod.Error!void {
        const dm: *DispModel = @ptrCast(@alignCast(ctx));
        if (rows == 0) return;
        const last = dst_off + @as(u64, rows - 1) * dst_pitch + row_bytes;
        if (last > dst.size) {
            dm.m.violate("a copy past its VRAM block");
            return error.CopyFailed;
        }
        for (0..rows) |r| {
            const s = dm.m.dmaAt(src + r * src_pitch, row_bytes) orelse {
                dm.m.violate("a copy from memory the card does not reach");
                return error.CopyFailed;
            };
            const at: usize = @intCast(dst.addr + dst_off + r * dst_pitch);
            @memcpy(dm.vram[at..][0..row_bytes], s);
        }
        dm.copies += 1;
    }

    pub fn held(dm: *const DispModel) usize {
        return dm.blocks.items.len;
    }

    // GSP-RM's controls.

    /// GSP-RM's own subdevice: the internal controls are taken from no
    /// other (nouveau sends them to `gsp->internal.device.subdevice`).
    fn internalOnly(dm: *const DispModel, o: *const rmm.Obj) bool {
        return o.client == dm.m.internal[0] and o.handle == dm.m.internal[2];
    }

    pub fn internalDevice(dm: *const DispModel) rm.Device {
        return .{ .client = dm.m.internal[0], .device = dm.m.internal[1], .subdevice = dm.m.internal[2] };
    }

    /// An identity table at `lo`/`hi` as nouveau loads one: in the
    /// driver's VRAM, its header clear, its entries rising to the last,
    /// which is there twice; `half` the middle entry's value.
    fn checkLut(dm: *DispModel, hi: u32, lo: u32, half: u16, comptime what: []const u8) void {
        if (lo & 1 == 0) return dm.m.violate(what ++ " without its look-up table");
        if ((lo >> 2) & 3 != @backingInt(evo.Target.vram)) return dm.m.violate(what ++ "'s look-up table outside VRAM");
        const addr = @as(u64, hi) << 32 | (lo & 0xffff_fff0);
        if (addr + evo.LUT_BYTES > dm.vram.len or !dm.inHeldBlock(addr, evo.LUT_BYTES)) return dm.m.violate(what ++ "'s look-up table outside the driver's VRAM");
        const t = dm.vram[addr..][0..evo.LUT_BYTES];
        for (t[0..0x20]) |b| if (b != 0) return dm.m.violate(what ++ "'s look-up table with a header that is not clear");
        const E = struct {
            fn at(tt: []const u8, i: usize) [3]u16 {
                const e = tt[0x20 + i * 8 ..];
                return .{ std.mem.readInt(u16, e[0..2], .little), std.mem.readInt(u16, e[2..4], .little), std.mem.readInt(u16, e[4..6], .little) };
            }
        };
        const mid = E.at(t, 512);
        if (mid[0] != half or mid[1] != half or mid[2] != half) return dm.m.violate(what ++ "'s look-up table is not the identity");
        var prev: u16 = 0;
        for (0..1024) |i| {
            const e = E.at(t, i);
            if (e[0] < prev or (i != 0 and e[0] == prev)) return dm.m.violate(what ++ "'s look-up table does not rise");
            prev = e[0];
        }
        if (E.at(t, 0)[0] != 0 or !std.mem.eql(u16, &E.at(t, 1024), &E.at(t, 1023))) dm.m.violate(what ++ "'s look-up table's ends are wrong");
    }

    fn writeInstMem(dm: *DispModel, o: *rmm.Obj, p: *align(1) dsp.WriteInstMem) u32 {
        if (!dm.internalOnly(o)) return rm.NV_ERR_INVALID_OBJECT;
        if (p.addr_space != dsp.ADDR_FBMEM or p.size != 0x1_0000 or p.addr % 0x1_0000 != 0 or p.addr + p.size > dm.vram.len) return rm.NV_ERR_INVALID_ARGUMENT;
        dm.inst_mem = p.addr;
        return rm.NV_OK;
    }

    fn staticInfo(dm: *DispModel, o: *rmm.Obj, p: *align(1) dsp.StaticInfo) u32 {
        if (!dm.internalOnly(o)) return rm.NV_ERR_INVALID_OBJECT;
        p.* = .{ .window_present_mask = (1 << WINDOWS) - 1, .num_heads = HEADS, .num_disp_channels = 1 + 2 * WINDOWS };
        return rm.NV_OK;
    }

    /// The backlight table nouveau loads before the heads are counted:
    /// none, said as "not supported".
    fn brightc(dm: *DispModel, o: *rmm.Obj, p: *align(1) dsp.BrightcState) u32 {
        if (!dm.internalOnly(o)) return rm.NV_ERR_INVALID_OBJECT;
        if (p.status != 0x56 or p.back_light_data_size != 0) return rm.NV_ERR_INVALID_ARGUMENT;
        dm.brightc_loaded = true;
        return rm.NV_OK;
    }

    fn channelPushbuffer(dm: *DispModel, o: *rmm.Obj, p: *align(1) dsp.ChannelPushbuffer) u32 {
        if (!dm.internalOnly(o)) return rm.NV_ERR_INVALID_OBJECT;
        if (dm.inst_mem == null) return rm.NV_ERR_INVALID_STATE;
        if (p.addr_space != dsp.ADDR_FBMEM or p.pb_target_aperture != dsp.PB_TARGET_PHYS_NVM or p.valid != 1) return rm.NV_ERR_INVALID_ARGUMENT;
        if (p.limit != evo.PUSH_SIZE - 1 or p.physical_addr % 4096 != 0 or p.physical_addr + evo.PUSH_SIZE > dm.vram.len) return rm.NV_ERR_INVALID_LIMIT;
        switch (p.hclass) {
            evo.GB202_DISP_CORE_CHANNEL_DMA => if (p.channel_instance != 0) return rm.NV_ERR_INVALID_ARGUMENT,
            evo.GB202_DISP_WINDOW_CHANNEL_DMA, evo.GB202_DISP_WINDOW_IMM_CHANNEL_DMA => if (p.channel_instance >= WINDOWS) return rm.NV_ERR_INVALID_ARGUMENT,
            else => return rm.NV_ERR_INVALID_CLASS,
        }
        for (dm.pushbufs.items) |*b| if (b.class == p.hclass and b.inst == p.channel_instance) {
            b.addr = p.physical_addr;
            return rm.NV_OK;
        };
        dm.pushbufs.append(dm.gpa, .{ .class = p.hclass, .inst = p.channel_instance, .addr = p.physical_addr }) catch unreachable;
        return rm.NV_OK;
    }

    fn manualDp(_: *DispModel, _: *rmm.Obj, _: *align(1) dsp.ManualDp) u32 {
        return rm.NV_OK;
    }

    fn numHeads(_: *DispModel, _: *rmm.Obj, p: *align(1) dsp.NumHeads) u32 {
        p.num_heads = HEADS;
        return rm.NV_OK;
    }

    fn allHeadMask(_: *DispModel, _: *rmm.Obj, p: *align(1) dsp.AllHeadMask) u32 {
        p.head_mask = (1 << HEADS) - 1;
        return rm.NV_OK;
    }

    fn supported(dm: *DispModel, _: *rmm.Obj, p: *align(1) dsp.Supported) u32 {
        var mask: u32 = 0;
        for (dm.outputs.items) |o| mask |= @as(u32, 1) << o.id;
        p.display_mask = mask;
        p.display_mask_ddc = mask;
        return rm.NV_OK;
    }

    fn orInfo(dm: *DispModel, _: *rmm.Obj, p: *align(1) dsp.OrInfo) u32 {
        const o = dm.outputById(p.display_id) orelse return rm.NV_ERR_INVALID_ARGUMENT;
        p.type = dsp.OR_TYPE_SOR;
        p.protocol = o.protocol;
        p.index = 0;
        return rm.NV_OK;
    }

    fn connectorData(dm: *DispModel, _: *rmm.Obj, p: *align(1) dsp.ConnectorData) u32 {
        const o = dm.outputById(p.display_id) orelse return rm.NV_ERR_INVALID_ARGUMENT;
        p.count = 1;
        p.data[0] = .{ .index = o.id, .type = o.connector_type };
        return rm.NV_OK;
    }

    fn connectState(dm: *DispModel, _: *rmm.Obj, p: *align(1) dsp.ConnectState) u32 {
        var out: u32 = 0;
        var bits = p.display_mask;
        while (bits != 0) {
            const bit = bits & (~bits +% 1);
            bits &= ~bit;
            const o = dm.outputById(bit) orelse return rm.NV_ERR_INVALID_ARGUMENT;
            if (o.connected) out |= bit;
        }
        p.display_mask = out;
        return rm.NV_OK;
    }

    fn edidV2(dm: *DispModel, _: *rmm.Obj, p: *align(1) dsp.EdidV2) u32 {
        const o = dm.outputById(p.display_id) orelse return rm.NV_ERR_INVALID_ARGUMENT;
        if (!o.connected or o.edid.len == 0) return rm.NV_ERR_INVALID_STATE;
        if (p.buffer_size < o.edid.len) return rm.NV_ERR_BUFFER_TOO_SMALL;
        @memcpy(p.edid[0..o.edid.len], o.edid);
        p.buffer_size = @intCast(o.edid.len);
        return rm.NV_OK;
    }

    fn assignSor(dm: *DispModel, _: *rmm.Obj, p: *align(1) dsp.AssignSor) u32 {
        _ = dm.outputById(p.display_id) orelse return rm.NV_ERR_INVALID_ARGUMENT;
        const have = for (dm.sors, 0..) |s, i| {
            if (s == p.display_id) break i;
        } else null;
        if (have == null) {
            const free = for (dm.sors, 0..) |s, i| {
                if (s == 0 and p.sor_exclude_mask & (@as(u8, 1) << @intCast(i)) == 0) break i;
            } else return rm.NV_ERR_INSUFFICIENT_RESOURCES;
            dm.sors[free] = p.display_id;
        }
        for (dm.sors, 0..) |s, i| {
            p.sor_assign_list[i] = s;
            p.sor_assign_list_with_tag[i] = .{ .display_mask = s, .sor_type = 0 };
        }
        return rm.NV_OK;
    }

    // DisplayPort: GSP-RM's controls, the sink's DPCD and DDC behind AUX.

    fn dpGetCaps(dm: *DispModel, _: *rmm.Obj, p: *align(1) dsp_dp.GetCaps) u32 {
        if (p.sor_index != 0xffff_ffff) return rm.NV_ERR_INVALID_ARGUMENT;
        p.max_link_rate = dm.gpu_max_rate;
        p.increased_watermark_limits = @intFromBool(dm.increased_wm);
        p.multistream_supported = 1;
        return rm.NV_OK;
    }

    fn dpOutput(dm: *DispModel, display_id: u32) ?*OutputCfg {
        const o = dm.outputById(display_id) orelse return null;
        return switch (o.protocol) {
            dsp.OR_PROTOCOL_SOR_DP_A, dsp.OR_PROTOCOL_SOR_DP_B => o,
            else => null,
        };
    }

    /// Whether the link's lanes carry symbols now.
    fn lanesHold(o: *const OutputCfg) bool {
        return o.dp.lanes != 0 and !o.dp.eq_lost;
    }

    fn dpcdByte(o: *OutputCfg, addr: u32) u8 {
        // DPCD addresses as the DisplayPort standard numbers them.
        return switch (addr) {
            0x000 => 0x12,
            0x001 => o.sink.max_bw,
            0x002 => o.sink.lanes | @as(u8, if (o.sink.enhanced_framing) 0x80 else 0) | @as(u8, if (o.sink.post_lt) 0x20 else 0),
            0x00e => if (o.sink.ext != null) 0x80 else 0,
            0x100 => @truncate(o.dp.bw),
            0x101 => @as(u8, @truncate(o.dp.lanes)) | @as(u8, if (o.dp.enhanced_framing) 0x80 else 0) | @as(u8, if (o.dp.granted) 0x20 else 0),
            0x202 => blk: {
                // A read of the link's status: the sink asks for its next
                // drive once the SOR was set to the last.
                if (o.dp.fresh) {
                    o.dp.fresh = false;
                } else if (o.dp.granted and o.dp.asks_left != 0 and o.dp.ask_driven and lanesHold(o)) {
                    o.dp.ask = (o.dp.ask + 5) & 0xf;
                    o.dp.ask_driven = false;
                }
                break :blk laneStatus(o, 0);
            },
            0x203 => laneStatus(o, 2),
            0x204 => @as(u8, if (lanesHold(o)) 0x01 else 0) | @as(u8, if (o.dp.granted and o.dp.asks_left != 0) 0x02 else 0),
            0x206, 0x207 => o.dp.ask | @as(u8, o.dp.ask) << 4,
            0x600 => o.dp.power,
            0x2200 => if (o.sink.ext) |e| e.rev else 0,
            0x2201 => if (o.sink.ext) |e| e.max_bw else 0,
            0x2202 => if (o.sink.ext != null) dpcdByte(o, 0x002) else 0,
            0x220e => if (o.sink.ext != null) 0x80 else 0,
            else => 0,
        };
    }

    /// The states of lanes `first` and `first + 1`: recovered, equalized
    /// and locked where the link has the lane and it holds.
    fn laneStatus(o: *const OutputCfg, first: u32) u8 {
        if (!lanesHold(o)) return 0;
        var b: u8 = 0;
        if (o.dp.lanes > first) b |= 0x7;
        if (o.dp.lanes > first + 1) b |= 0x70;
        return b;
    }

    const REPLY_NACK: u32 = 1;
    const REPLY_DEFER: u32 = 2;
    const REPLY_TIMEOUT: u32 = 3;
    const REPLY_I2C_NACK: u32 = 4;
    const REPLY_I2C_DEFER: u32 = 8;

    fn dpAux(dm: *DispModel, _: *rmm.Obj, p: *align(1) dsp_dp.AuxCtrl) u32 {
        const o = dm.dpOutput(p.display_id) orelse return rm.NV_ERR_INVALID_ARGUMENT;
        if (p.size >= dsp_dp.AUX_MAX) return rm.NV_ERR_INVALID_ARGUMENT;
        o.dp.aux += 1;
        if (o.sink.aux_busy != 0) {
            o.sink.aux_busy -= 1;
            p.retry_time_ms = o.sink.busy_ms;
            return rm.NV_ERR_BUSY_RETRY;
        }
        if (!o.connected or o.sink.aux_dead) {
            p.reply_type = REPLY_TIMEOUT;
            p.size = 0;
            return rm.NV_OK;
        }
        const native = p.cmd & 8 != 0;
        if (o.sink.defers != 0) {
            o.sink.defers -= 1;
            p.reply_type = REPLY_DEFER;
            p.size = 0;
            return rm.NV_OK;
        }
        if (!native and o.sink.i2c_defers != 0) {
            o.sink.i2c_defers -= 1;
            p.reply_type = REPLY_I2C_DEFER;
            p.size = 0;
            return rm.NV_OK;
        }
        const n: u32 = if (p.addr_only != 0) 0 else p.size + 1;
        const read = p.cmd & 3 == 1;
        p.reply_type = 0;
        if (native) {
            if (n == 0) dm.m.violate("an address-only native AUX transaction");
            for (0..n) |i| {
                const a = p.addr + @as(u32, @intCast(i));
                if (read) {
                    p.data[i] = dpcdByte(o, a);
                } else if (a == 0x600) {
                    if (o.sink.power_nacks != 0) {
                        o.sink.power_nacks -= 1;
                        p.reply_type = REPLY_NACK;
                        p.size = 0;
                        return rm.NV_OK;
                    }
                    o.dp.power = p.data[i];
                } else if (a == 0x101 and p.data[i] == dpcdByte(o, 0x101) & ~@as(u8, 0x20)) {
                    // The grant to adjust taken back, the rest as GSP-RM set it.
                    if (!o.dp.granted) dm.m.violate("the sink's grant to adjust cleared when it was not set");
                    o.dp.granted = false;
                } else {
                    dm.m.violate("a DPCD write the driver leaves to GSP-RM's training");
                    p.reply_type = REPLY_NACK;
                    p.size = 0;
                    return rm.NV_OK;
                }
            }
            p.size = n;
            return rm.NV_OK;
        }
        // I2C over AUX: the EDID's segment pointer and EEPROM.
        if (n == 0) {
            // nouveau's `aux.no_zero_sized` from this display class on.
            dm.m.violate("an I2C transaction over AUX of an address alone");
            return rm.NV_ERR_INVALID_ARGUMENT;
        }
        switch (p.addr) {
            dsp_dp.DDC_SEGMENT => {
                if (read) dm.m.violate("a read of the EDID's segment pointer");
                o.dp.segment = p.data[0];
            },
            dsp_dp.DDC_EDID => {
                if (o.edid.len == 0) {
                    p.reply_type = REPLY_I2C_NACK;
                    p.size = 0;
                    return rm.NV_OK;
                }
                if (read) {
                    for (0..n) |i| {
                        const at = o.dp.segment * 256 + o.dp.i2c_offset;
                        p.data[i] = if (at < o.edid.len) o.edid[at] else 0xff;
                        o.dp.i2c_offset = (o.dp.i2c_offset + 1) % 256;
                    }
                } else o.dp.i2c_offset = p.data[0];
            },
            else => {
                p.reply_type = REPLY_I2C_NACK;
                p.size = 0;
                return rm.NV_OK;
            },
        }
        if (p.cmd & dsp_dp.AUX_I2C_MOT == 0) o.dp.segment = 0;
        p.size = n;
        return rm.NV_OK;
    }

    fn rateOk(bw: u32) bool {
        return bw == 0x06 or bw == 0x0a or bw == 0x14 or bw == 0x1e;
    }

    fn dpCtrl(dm: *DispModel, _: *rmm.Obj, p: *align(1) dsp_dp.DpCtrl) u32 {
        const o = dm.dpOutput(p.display_id) orelse return rm.NV_ERR_INVALID_ARGUMENT;
        const lanes = p.data & 0x1f;
        const bw = (p.data >> 8) & 0xff;
        // `NV0073_CTRL_DP_CMD_*`: lanes 0:0, rate 1:1, MST 4:4, enhanced
        // framing 7:7, the grant to adjust after training 10:10.
        const want: u32 = 1 << 0 | 1 << 1;
        if (p.cmd & want != want) dm.m.violate("a DisplayPort training without its lanes and rate");
        if (p.cmd & (1 << 4) != 0) dm.m.violate("a DisplayPort link trained for MST");
        if ((p.data >> 19) & 0xf != 0) dm.m.violate("a DisplayPort training aimed at a repeater");
        p.err = 0;
        if (lanes == 0) {
            // The link down.
            if (o.dp.stream) |s| if (dm.headShows(s.head)) dm.m.violate("a DisplayPort link put down while its head shows");
            o.dp = .{ .power = o.dp.power, .trainings = o.dp.trainings, .aux = o.dp.aux, .drives = o.dp.drives };
            return rm.NV_OK;
        }
        if (o.sink.train_busy != 0) {
            o.sink.train_busy -= 1;
            p.retry_time_ms = o.sink.busy_ms;
            return rm.NV_ERR_BUSY_RETRY;
        }
        o.dp.trainings += 1;
        if (!o.connected) {
            p.err = 1 << 4;
            return rm.NV_OK;
        }
        if (o.dp.power != dsp_dp.SET_POWER_D0) dm.m.violate("a DisplayPort link trained with its sink asleep");
        if (lanes != 1 and lanes != 2 and lanes != 4) dm.m.violate("a DisplayPort link of a lane count there is none of");
        if (lanes > o.sink.lanes) dm.m.violate("a DisplayPort link of more lanes than the sink has");
        const sink_bw = if (o.sink.ext) |e| @max(e.max_bw, o.sink.max_bw) else o.sink.max_bw;
        if (!rateOk(bw) or bw > sink_bw) dm.m.violate("a DisplayPort link at a rate the sink does not run");
        if (bw * 27_000 > dsp_dp.capsRateKhz(dm.gpu_max_rate)) dm.m.violate("a DisplayPort link at a rate the GPU does not run");
        const ef = p.cmd & (1 << 7) != 0;
        if (ef and !o.sink.enhanced_framing) dm.m.violate("enhanced framing on a sink without it");
        const grant = p.cmd & (1 << 10) != 0;
        if (grant != o.sink.post_lt) dm.m.violate("the grant to adjust after training not as the sink's capabilities say");
        if (o.sink.train_max_bw) |max| if (bw > max) {
            // Clock recovery failed.
            p.err = 1 << 4;
            o.dp.lanes = 0;
            o.dp.bw = 0;
            return rm.NV_OK;
        };
        // The stream stays set up across a training to the link it had.
        if (o.dp.lanes != lanes or o.dp.bw != bw) o.dp.stream = null;
        o.dp.lanes = lanes;
        o.dp.bw = bw;
        o.dp.enhanced_framing = ef;
        o.dp.eq_lost = false;
        o.dp.granted = grant;
        o.dp.asks_left = if (grant) o.sink.post_lt_asks else 0;
        o.dp.ask_driven = true;
        o.dp.fresh = true;
        return rm.NV_OK;
    }

    /// `DP_SET_LANE_DATA`: the SOR's drive set to what the sink's lanes
    /// ask for.
    fn dpLaneData(dm: *DispModel, _: *rmm.Obj, p: *align(1) dsp_dp.LaneData) u32 {
        const o = dm.dpOutput(p.display_id) orelse return rm.NV_ERR_INVALID_ARGUMENT;
        if (p.num_lanes != o.dp.lanes or o.dp.lanes == 0) dm.m.violate("lane data for other lanes than the link's");
        if (!o.dp.granted or o.dp.asks_left == 0 or o.dp.ask_driven) dm.m.violate("lane data the sink did not ask for");
        // The sink's four bits a lane: voltage swing 1:0, pre-emphasis
        // 3:2. GSP-RM's: pre-emphasis 1:0, drive current 3:2.
        const want: u32 = (o.dp.ask >> 2) & 3 | @as(u32, o.dp.ask & 3) << 2;
        for (0..@min(p.num_lanes, 8)) |i| {
            if (p.data[i] != want) dm.m.violate("lane data that is not what the sink asked for");
        }
        o.dp.ask_driven = true;
        o.dp.drives += 1;
        o.dp.asks_left -|= 1;
        if (o.dp.asks_left == 0 and o.sink.post_lt_drops != 0) {
            o.sink.post_lt_drops -= 1;
            o.dp.eq_lost = true;
        }
        return rm.NV_OK;
    }

    fn dpConfigStream(dm: *DispModel, _: *rmm.Obj, p: *align(1) dsp_dp.ConfigStream) u32 {
        if (p.sor_index >= SORS or p.head >= HEADS) return rm.NV_ERR_INVALID_ARGUMENT;
        const o = dm.dpOutput(dm.sors[p.sor_index]) orelse return rm.NV_ERR_INVALID_ARGUMENT;
        if (p.mst != 0) dm.m.violate("a DisplayPort stream set up for MST");
        if (p.enable_override != 1) dm.m.violate("a DisplayPort stream not set by the driver");
        if (o.dp.lanes == 0) dm.m.violate("a DisplayPort stream on a link not trained");
        if (p.dp_link != @intFromBool(o.protocol == dsp.OR_PROTOCOL_SOR_DP_B)) dm.m.violate("a DisplayPort stream on the SOR's other link");
        if (p.sst.tu_size != dsp_dp.TU_SIZE) dm.m.violate("a DisplayPort stream of another transfer unit");
        if (p.sst.water_mark < dsp_dp.watermarkMin(dm.increased_wm) or p.sst.water_mark > dsp_dp.WATERMARK_MAX) dm.m.violate("a DisplayPort watermark out of its range");
        if ((p.sst.enhanced_framing != 0) != o.dp.enhanced_framing) dm.m.violate("a DisplayPort stream's framing not the link's");
        o.dp.stream = .{ .head = p.head, .sor = p.sor_index, .watermark = p.sst.water_mark, .hblank = p.hblank_sym, .vblank = p.vblank_sym };
        return rm.NV_OK;
    }

    fn headShows(dm: *const DispModel, h: u32) bool {
        return val(&dm.core_active, evo.Core.HEAD_SET_DISPLAY_ID(h)) != 0;
    }

    /// DisplayPort links trained now.
    pub fn linksUp(dm: *const DispModel) u32 {
        var n: u32 = 0;
        for (dm.outputs.items) |o| n += @intFromBool(o.dp.lanes != 0);
        return n;
    }

    /// Whether output `i`'s DisplayPort sink shows a picture: plugged in
    /// and awake, its link's lanes holding, its stream set up, its head
    /// driving it.
    pub fn sinkLit(dm: *const DispModel, i: usize) bool {
        const o = &dm.outputs.items[i];
        const s = o.dp.stream orelse return false;
        return o.connected and o.dp.power == dsp_dp.SET_POWER_D0 and lanesHold(o) and
            val(&dm.core_active, evo.Core.HEAD_SET_DISPLAY_ID(s.head)) == @as(u32, 1) << o.id;
    }

    /// Output `i`'s DisplayPort sink switched off and on again: its link
    /// lost, the sink awake as one freshly powered is, and GSP-RM's
    /// hot-plug event for it out and in. How many event objects were told.
    pub fn powerCycle(dm: *DispModel, i: usize) u32 {
        const o = &dm.outputs.items[i];
        const edid = o.edid;
        var n = dm.plug(i, false, edid);
        o.dp.power = dsp_dp.SET_POWER_D0;
        n += dm.plug(i, true, edid);
        return n;
    }

    /// Output `i`'s link lost with the sink staying plugged in, told by
    /// the sink's interrupt (`NV2080_NOTIFIERS_DP_IRQ`, event 7, which
    /// carries the display's id).
    pub fn dropLink(dm: *DispModel, i: usize) u32 {
        const o = &dm.outputs.items[i];
        o.dp.eq_lost = true;
        return dm.irq(i);
    }

    pub fn irq(dm: *DispModel, i: usize) u32 {
        const id: u32 = @as(u32, 1) << dm.outputs.items[i].id;
        return dm.m.rm.fire(dm.m, 7, std.mem.asBytes(&id));
    }

    /// A DisplayPort head's link and stream as the core update finds them.
    fn checkDp(dm: *DispModel, h: u32, sor: usize, o: *const OutputCfg) void {
        if (o.dp.lanes == 0) return dm.m.violate("a DisplayPort head whose link is not trained");
        const s = o.dp.stream orelse return dm.m.violate("a DisplayPort head without its stream set up");
        if (s.head != h or s.sor != sor) dm.m.violate("a DisplayPort stream set up for another head or SOR");
        if (o.dp.granted) dm.m.violate("a DisplayPort head lit with the sink still granted to adjust");
        const hz: u64 = val(&dm.core_active, evo.Core.HEAD_SET_PIXEL_CLOCK_FREQUENCY(h));
        if (hz * 24 > @as(u64, o.dp.lanes) * o.dp.bw * 27_000_000 * 8) dm.m.violate("a DisplayPort mode faster than its link");
    }

    // The bus.

    pub fn owns(off: u32) bool {
        return off == regs.UFLUSH_FB_FLUSH or regs.dispPut(off) or (off >= 4 and regs.dispPut(off - 4));
    }

    pub fn read32(dm: *DispModel, off: u32) u32 {
        if (off == regs.UFLUSH_FB_FLUSH) return 0;
        const c = dm.chanAt(off - 4) orelse return 0;
        return if (dm.get_stuck) 0 else c.get;
    }

    pub fn write32(dm: *DispModel, off: u32, value: u32) void {
        if (off == regs.UFLUSH_FB_FLUSH) {
            if (value != regs.UFLUSH_FB_FLUSH_START) dm.m.violate("a BAR 1 flush started with another value");
            dm.flushed = true;
            dm.flushes += 1;
            return;
        }
        if (!regs.dispPut(off)) return dm.m.violate("a write to a display channel's GET");
        const c = dm.chanAt(off).?;
        dm.put(c, value);
    }

    fn chanAt(dm: *DispModel, off: u32) ?*Chan {
        if (off == regs.DISP_USER_CORE) return &dm.core;
        if (off >= regs.DISP_USER_WINDOW and off < regs.DISP_USER_WINDOW + regs.DISP_CHANNELS * regs.DISP_USER_STRIDE) {
            const i = (off - regs.DISP_USER_WINDOW) / regs.DISP_USER_STRIDE;
            return if (i < WINDOWS) &dm.windows[i] else null;
        }
        if (off >= regs.DISP_USER_WIMM and off < regs.DISP_USER_WIMM + regs.DISP_CHANNELS * regs.DISP_USER_STRIDE) {
            const i = (off - regs.DISP_USER_WIMM) / regs.DISP_USER_STRIDE;
            return if (i < WINDOWS) &dm.wimms[i] else null;
        }
        return null;
    }

    fn channelMade(dm: *DispModel, c: *const Chan) bool {
        for (dm.m.rm.objects.items) |o| {
            if (o.class == c.class and o.handle == dsp.channelHandle(c.class, c.inst) and std.mem.readInt(u32, o.params[0..4], .little) == c.inst) return true;
        }
        return false;
    }

    fn put(dm: *DispModel, c: *Chan, value: u32) void {
        dm.puts += 1;
        if (value % 4 != 0 or value >= evo.PUSH_SIZE) return dm.m.violate("a PUT outside the push buffer");
        if (!dm.channelMade(c)) return dm.m.violate("a PUT of a channel GSP-RM has not made");
        const pb = for (dm.pushbufs.items) |b| {
            if (b.class == c.class and b.inst == c.inst) break b;
        } else return dm.m.violate("a PUT of a channel whose push buffer GSP-RM was not told of");
        if (!dm.flushed) dm.m.violate("a PUT without BAR 1's writes flushed first");
        dm.flushed = false;
        const words: []const u32 = @as([*]const u32, @ptrCast(@alignCast(dm.vram[@intCast(pb.addr)..].ptr)))[0..evo.PUSH_WORDS];
        var buf: [2048]evo.Method = undefined;
        const n = evo.decode(words, c.get, value, &buf) orelse {
            dm.m.violate("a push stream that is not one");
            c.get = value;
            return;
        };
        c.get = value;
        for (buf[0..n]) |me| dm.method(c, me);
    }

    fn method(dm: *DispModel, c: *Chan, me: evo.Method) void {
        if (me.mthd == evo.Core.UPDATE) {
            if (c.class == evo.GB202_DISP_CORE_CHANNEL_DMA) return dm.coreUpdate(me.value);
            if (c.class == evo.GB202_DISP_WINDOW_CHANNEL_DMA) return dm.windowUpdate(c.inst, me.value);
            return dm.wimmUpdate(c.inst, me.value);
        }
        c.armed.put(dm.gpa, me.mthd, me.value) catch unreachable;
    }

    fn val(map: *const Methods, mthd: u32) u32 {
        return map.get(mthd) orelse 0;
    }

    fn coreUpdate(dm: *DispModel, value: u32) void {
        _ = value;
        dm.core_updates += 1;
        const a = &dm.core.armed;
        // The state after it.
        var it = a.iterator();
        while (it.next()) |e| dm.core_active.put(dm.gpa, e.key_ptr.*, e.value_ptr.*) catch unreachable;
        dm.last_core.deinit(dm.gpa);
        dm.last_core = a.clone(dm.gpa) catch unreachable;
        const s = &dm.core_active;
        for (0..HEADS) |hi| {
            const h: u32 = @intCast(hi);
            const id = val(s, evo.Core.HEAD_SET_DISPLAY_ID(h));
            if (id == 0) continue;
            dm.checkHead(h, id);
        }
        // The windows it is interlocked with.
        const wl = val(a, evo.Core.SET_WINDOW_INTERLOCK_FLAGS);
        for (0..WINDOWS) |w| {
            if (wl & (@as(u32, 1) << @intCast(w)) == 0) continue;
            const snap = dm.wait_core[w] orelse {
                dm.m.violate("a core update interlocked with a window that sent no update for it");
                continue;
            };
            dm.wait_core[w] = null;
            dm.setLatch(w, snap);
        }
        // The notifier.
        if (val(a, evo.Core.SET_NOTIFIER_CONTROL) & evo.Core.NOTIFY_ENABLE != 0) {
            dm.writeNotifier(val(a, evo.Core.SET_SURFACE_ADDRESS_HI_NOTIFIER), val(a, evo.Core.SET_SURFACE_ADDRESS_LO_NOTIFIER), evo.NOTIFIER_FINISHED);
        }
        // What is sent once per update.
        _ = a.remove(evo.Core.SET_WINDOW_INTERLOCK_FLAGS);
        _ = a.remove(evo.Core.SET_INTERLOCK_FLAGS);
    }

    fn checkHead(dm: *DispModel, h: u32, id: u32) void {
        const s = &dm.core_active;
        const o = dm.outputById(id) orelse return dm.m.violate("a head driving a display GSP-RM does not have");
        const size = val(s, evo.Core.HEAD_SET_RASTER_SIZE(h));
        const w = size & 0xffff;
        const hh = size >> 16;
        const se = val(s, evo.Core.HEAD_SET_RASTER_SYNC_END(h));
        const be = val(s, evo.Core.HEAD_SET_RASTER_BLANK_END(h));
        const bs = val(s, evo.Core.HEAD_SET_RASTER_BLANK_START(h));
        if (w == 0 or hh == 0) return dm.m.violate("a head with an output and no raster");
        if (!((se & 0x7fff) < (be & 0x7fff) and (be & 0x7fff) < (bs & 0x7fff) and (bs & 0x7fff) < w)) dm.m.violate("a raster's horizontal fields out of order");
        if (!((se >> 16) < (be >> 16) and (be >> 16) < (bs >> 16) and (bs >> 16) < hh)) dm.m.violate("a raster's vertical fields out of order");
        const pclk = val(s, evo.Core.HEAD_SET_PIXEL_CLOCK_FREQUENCY(h));
        if (pclk == 0 or pclk != val(s, evo.Core.HEAD_SET_PIXEL_CLOCK_FREQUENCY_MAX(h))) dm.m.violate("a head without its pixel clock");
        const vin = val(s, evo.Core.HEAD_SET_VIEWPORT_SIZE_IN(h));
        const active_w = (bs & 0x7fff) - (be & 0x7fff);
        const active_h = (bs >> 16) - (be >> 16);
        if ((vin & 0x7fff) != active_w or (vin >> 16) != active_h) dm.m.violate("a viewport not the raster's active size");
        if (val(s, evo.Core.HEAD_SET_VIEWPORT_SIZE_OUT(h)) != vin) dm.m.violate("a scaled viewport");
        if (val(s, evo.Core.HEAD_SET_HEAD_USAGE_BOUNDS(h)) == 0) dm.m.violate("a head without its usage bounds");
        dm.checkLut(val(s, evo.Core.HEAD_SET_SURFACE_ADDRESS_HI_OLUT(h)), val(s, evo.Core.HEAD_SET_SURFACE_ADDRESS_LO_OLUT(h)), 0x8000, "a head");
        // Interpolated, direct with 10 bits, 4 + 1024 + 1 entries.
        if (val(s, evo.Core.HEAD_SET_OLUT_CONTROL(h)) != (1 | 2 << 2 | 1029 << 8) or val(s, evo.Core.HEAD_SET_OLUT_FP_NORM_SCALE(h)) != 0xffff_ffff) dm.m.violate("a head's output table set up otherwise than nouveau's");
        // Its SOR.
        var owner: ?usize = null;
        for (0..SORS) |i| {
            const ctl = val(s, evo.Core.SOR_SET_CONTROL(@intCast(i)));
            if (ctl & (@as(u32, 1) << @intCast(h)) != 0) owner = i;
        }
        const sor = owner orelse return dm.m.violate("a head whose output has no SOR");
        if (dm.sors[sor] != id) dm.m.violate("a SOR set up that GSP-RM did not assign to the output");
        const proto = (val(s, evo.Core.SOR_SET_CONTROL(@intCast(sor))) >> 8) & 0xf;
        const ok = switch (o.protocol) {
            dsp.OR_PROTOCOL_SOR_SINGLE_TMDS_A => proto == evo.Core.PROTOCOL_SINGLE_TMDS_A,
            dsp.OR_PROTOCOL_SOR_SINGLE_TMDS_B => proto == evo.Core.PROTOCOL_SINGLE_TMDS_B,
            dsp.OR_PROTOCOL_SOR_DUAL_TMDS => proto == evo.Core.PROTOCOL_DUAL_TMDS or proto == evo.Core.PROTOCOL_SINGLE_TMDS_A,
            dsp.OR_PROTOCOL_SOR_DP_A => proto == evo.Core.PROTOCOL_DP_A,
            dsp.OR_PROTOCOL_SOR_DP_B => proto == evo.Core.PROTOCOL_DP_B,
            else => false,
        };
        if (!ok) dm.m.violate("a SOR set to a protocol its output does not speak");
        if (proto == evo.Core.PROTOCOL_DP_A or proto == evo.Core.PROTOCOL_DP_B) dm.checkDp(h, sor, o);
        // A window owned by it.
        var owned = false;
        for (0..WINDOWS) |wi| {
            if (val(s, evo.Core.WINDOW_SET_CONTROL(@intCast(wi))) & 0xf == h and s.contains(evo.Core.WINDOW_SET_CONTROL(@intCast(wi)))) owned = true;
        }
        if (!owned) dm.m.violate("a head with no window");
    }

    fn windowUpdate(dm: *DispModel, w: u32, value: u32) void {
        dm.window_updates += 1;
        const c = &dm.windows[w];
        var snap: Snapshot = .{ .methods = c.armed.clone(dm.gpa) catch unreachable, .wimm = null };
        if (value & evo.Window.UPDATE_INTERLOCK_WITH_WIN_IMM != 0) {
            snap.wimm = dm.wimm_wait[w] orelse blk: {
                dm.m.violate("a window update interlocked with an immediate channel that sent none");
                break :blk null;
            };
            dm.wimm_wait[w] = null;
        }
        const il = val(&c.armed, evo.Window.SET_INTERLOCK_FLAGS);
        _ = c.armed.remove(evo.Window.SET_INTERLOCK_FLAGS);
        if (il & evo.Window.INTERLOCK_WITH_CORE != 0) {
            if (dm.wait_core[w]) |*old| freeSnap(dm.gpa, old);
            dm.wait_core[w] = snap;
            return;
        }
        // Its head must have an output now.
        const owner = val(&dm.core_active, evo.Core.WINDOW_SET_CONTROL(w)) & 0xf;
        if (owner >= HEADS or val(&dm.core_active, evo.Core.HEAD_SET_DISPLAY_ID(owner)) == 0) dm.m.violate("a window flipped on a head that is off");
        dm.setLatch(w, snap);
    }

    fn wimmUpdate(dm: *DispModel, w: u32, value: u32) void {
        const c = &dm.wimms[w];
        if (value & 2 == 0) {
            // Taken at once.
            return;
        }
        if (dm.wimm_wait[w]) |*old| old.deinit(dm.gpa);
        dm.wimm_wait[w] = c.armed.clone(dm.gpa) catch unreachable;
    }

    fn setLatch(dm: *DispModel, w: usize, snap: Snapshot) void {
        if (dm.latch[w]) |*old| freeSnap(dm.gpa, old);
        dm.latch[w] = snap;
    }

    fn writeNotifier(dm: *DispModel, hi: u32, lo: u32, status: u32) void {
        if (dm.no_notifiers) return;
        if (lo & 1 == 0) return dm.m.violate("a notifier asked for without its address");
        if ((lo >> 2) & 3 != @backingInt(evo.Target.vram)) return dm.m.violate("a notifier outside VRAM");
        const addr = @as(u64, hi) << 32 | (lo & 0xffff_fff0);
        if (addr + 16 > dm.vram.len or !dm.inHeldBlock(addr, 16)) return dm.m.violate("a notifier outside the driver's VRAM");
        std.mem.writeInt(u32, dm.vram[@intCast(addr)..][0..4], status << 30, .little);
    }

    fn inHeldBlock(dm: *const DispModel, addr: u64, len: u64) bool {
        if (dm.held_fn) |f| return f(dm.held_ctx.?, addr, len);
        for (dm.blocks.items) |b| if (addr >= b.addr and addr + len <= b.addr + b.size) return true;
        return false;
    }

    /// The vblanks since the last look: each window's update waiting for
    /// one taken.
    pub fn tick(dm: *DispModel) void {
        const idx = dm.m.now / VBLANK_US;
        if (idx == dm.vblank_index) return;
        dm.vblank_index = idx;
        for (0..WINDOWS) |w| {
            if (dm.latch[w]) |snap| {
                dm.latch[w] = null;
                dm.take(@intCast(w), snap);
            }
        }
    }

    fn take(dm: *DispModel, w: u32, snap_in: Snapshot) void {
        var snap = snap_in;
        defer freeSnap(dm.gpa, &snap);
        dm.latched += 1;
        const s = &snap.methods;
        const owner = val(&dm.core_active, evo.Core.WINDOW_SET_CONTROL(w)) & 0xf;
        if (owner >= HEADS) return dm.m.violate("a window taken that no head owns");
        const lo = val(s, evo.Window.SET_SURFACE_ADDRESS_LO_ISO);
        if (lo & 1 == 0) {
            dm.shown[owner] = null;
        } else {
            const h = owner;
            if (val(&dm.core_active, evo.Core.HEAD_SET_DISPLAY_ID(h)) == 0) dm.m.violate("a surface shown on a head that is off");
            const target = (lo >> 2) & 3;
            const addr = @as(u64, val(s, evo.Window.SET_SURFACE_ADDRESS_HI_ISO)) << 32 | (lo & 0xffff_fff0);
            const size = val(s, evo.Window.SET_SIZE);
            const width = size & 0xffff;
            const height = size >> 16;
            const pitch = (val(s, evo.Window.SET_PLANAR_STORAGE) & 0x1fff) << 6;
            const format = val(s, evo.Window.SET_PARAMS) & 0xff;
            if (pitch < width * 4) dm.m.violate("a surface's pitch shorter than its lines");
            switch (format) {
                evo.Window.FORMAT_A8R8G8B8, evo.Window.FORMAT_X8R8G8B8, evo.Window.FORMAT_A8B8G8R8, evo.Window.FORMAT_X8B8G8R8 => {},
                else => dm.m.violate("a surface of a format the window was not set up for"),
            }
            const bytes = @as(u64, pitch) * (height -| 1) + width * 4;
            switch (target) {
                @backingInt(evo.Target.vram) => if (!dm.inHeldBlock(addr, bytes)) dm.m.violate("a surface outside the driver's VRAM"),
                @backingInt(evo.Target.pci_coherent) => if (dm.m.dmaAt(addr, @intCast(bytes)) == null) dm.m.violate("a surface in memory the card does not reach"),
                else => dm.m.violate("a surface of another target"),
            }
            const in = val(s, evo.Window.SET_POINT_IN);
            const size_in = val(s, evo.Window.SET_SIZE_IN);
            const x = in & 0xffff;
            const y = in >> 16;
            if (x + (size_in & 0xffff) > width or y + (size_in >> 16) > height) dm.m.violate("a window reading past its surface");
            const vin = val(&dm.core_active, evo.Core.HEAD_SET_VIEWPORT_SIZE_IN(h));
            if ((size_in & 0xffff) != (vin & 0x7fff) or (size_in >> 16) != (vin >> 16)) dm.m.violate("a window not the head's size");
            if (val(s, evo.Window.SET_SIZE_OUT) != size_in) dm.m.violate("a scaled window");
            if (val(s, evo.Window.SET_COMPOSITION_FACTOR_SELECT) != evo.Window.FACTOR_OPAQUE) dm.m.violate("a window blended");
            // A half as a half-precision float: 0x3800.
            dm.checkLut(val(s, evo.Window.SET_SURFACE_ADDRESS_HI_ILUT), val(s, evo.Window.SET_SURFACE_ADDRESS_LO_ILUT), 0x3800, "a window");
            if (val(s, evo.Window.SET_ILUT_CONTROL) != (2 << 2 | 1029 << 8)) dm.m.violate("a window's input table set up otherwise than nouveau's");
            dm.shown[h] = .{ .addr = addr, .target = target, .width = width, .height = height, .pitch = pitch, .format = format, .x = x, .y = y };
        }
        // Its state from now on, and its notifier.
        var it = s.iterator();
        while (it.next()) |e| dm.win_active[w].put(dm.gpa, e.key_ptr.*, e.value_ptr.*) catch unreachable;
        if (s.contains(evo.Window.SET_SURFACE_ADDRESS_LO_NOTIFIER) and val(s, evo.Window.SET_SURFACE_ADDRESS_LO_NOTIFIER) & 1 != 0) {
            dm.writeNotifier(val(s, evo.Window.SET_SURFACE_ADDRESS_HI_NOTIFIER), val(s, evo.Window.SET_SURFACE_ADDRESS_LO_NOTIFIER), evo.NOTIFIER_BEGUN);
            dm.ntfy_prev = dm.ntfy_last;
            dm.ntfy_last = @as(u64, val(s, evo.Window.SET_SURFACE_ADDRESS_HI_NOTIFIER)) << 32 | (val(s, evo.Window.SET_SURFACE_ADDRESS_LO_NOTIFIER) & 0xffff_fff0);
        }
    }

    /// The pixel head `h` shows at (`x`, `y`) of its picture.
    pub fn pixel(dm: *DispModel, h: usize, x: u32, y: u32) ?u32 {
        const s = dm.shown[h] orelse return null;
        const at = s.addr + @as(u64, s.y + y) * s.pitch + @as(u64, s.x + x) * 4;
        const b: []const u8 = if (s.target == @backingInt(evo.Target.vram))
            dm.vram[@intCast(at)..][0..4]
        else
            dm.m.dmaAt(at, 4) orelse return null;
        return std.mem.readInt(u32, b[0..4], .little);
    }

    /// The core's state now of method `mthd`.
    pub fn coreValue(dm: *const DispModel, mthd: u32) u32 {
        return val(&dm.core_active, mthd);
    }
};
