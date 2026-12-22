//! The GB20's display (`src/drivers/nvidia_disp.zig`, and what the
//! kernel's display ring asks of it, `nvidia_present.zig`) against the
//! card's model with its display (`nvidia_disp_model.zig`): the objects
//! made in GSP-RM's order, the outputs and their EDIDs, a mode set's
//! methods as the display takes them, flips shown at the next vblank,
//! hot-plugs, refusals, failures part way, and the end leaving nothing
//! held in GSP-RM or in VRAM. Also the channels' words
//! (`nvidia_evo.zig`) on their own.

const std = @import("std");
const nv = @import("nvidia");
const rt = @import("nvidia_rm_test.zig");
const t = @import("nvidia_test.zig");
const dmod = @import("nvidia_disp_model.zig");
const edids = @import("edid_samples.zig");
const Model = @import("nvidia_model.zig").Model;
const rm = nv.rm;
const evo = nv.evo;
const dsp = nv.disp;
const io = nv.io;
const regs = nv.regs;
const present = nv.present;
/// The driver interface as the tests' modules hold it.
const Abi = struct {
    pub const driver = @import("hid").driver;
    pub const uapi = @import("pcidev_uapi");
};
const driver = Abi.driver;
const uapi = Abi.uapi;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const gpa = std.testing.allocator;

const Disp = dsp.Disp(Model);
const Present = present.Present(Model, Abi);

/// The 1080p mode of the samples' detailed timing (CEA-861's 1080p60).
const MODE_1080P: evo.Timings = .{
    .clock = 148_500,
    .hdisplay = 1920,
    .hsync_start = 2008,
    .hsync_end = 2052,
    .htotal = 2200,
    .vdisplay = 1080,
    .vsync_start = 1084,
    .vsync_end = 1089,
    .vtotal = 1125,
};

/// A card booted to GSP-RM, its display in the model with two HDMI
/// outputs (TMDS) and one DisplayPort output, the first HDMI one
/// plugged in.
const Fix = struct {
    b: *rt.Booted,
    dm: *dmod.DispModel,
    d: *Disp,
    /// What GSP-RM held before the display.
    base: usize,
    /// The surfaces the test made in VRAM.
    surfaces: std.ArrayList(nv.vram.Block) = .empty,

    fn init() !*Fix {
        return initWith(true);
    }

    fn initWith(copy_engine: bool) !*Fix {
        const f = try gpa.create(Fix);
        errdefer gpa.destroy(f);
        f.b = try rt.Booted.init();
        errdefer f.b.deinit();
        f.dm = try dmod.DispModel.init(gpa, f.b.m());
        f.dm.copy_engine = copy_engine;
        f.dm.addOutput(.{ .id = 0, .protocol = dsp.OR_PROTOCOL_SOR_SINGLE_TMDS_A, .connected = true, .edid = &edids.dvi_1080p });
        f.dm.addOutput(.{ .id = 1, .protocol = dsp.OR_PROTOCOL_SOR_DUAL_TMDS });
        f.dm.addOutput(.{ .id = 4, .protocol = dsp.OR_PROTOCOL_SOR_DP_A, .connector_type = 0x46 });
        f.base = f.b.m().rm.held();
        f.surfaces = .empty;
        f.d = try gpa.create(Disp);
        f.d.* = Disp.init(&f.b.rm, f.dm.vramIf(), f.dm.internalDevice());
        return f;
    }

    fn m(f: *Fix) *Model {
        return f.b.m();
    }

    /// The display ended (and the test's surfaces given back), and
    /// nothing of it held anywhere.
    fn end(f: *Fix) !void {
        f.d.deinit();
        f.freeSurfaces();
        try expectEqual(f.base, f.m().rm.held());
        try expectEqual(@as(usize, 0), f.dm.held());
        try expectEqual(@as(u32, 0), f.b.rm.held());
        try t.clean(f.m());
        try expectEqual(@as(u32, 0), f.b.rm.x.refused);
    }

    fn freeSurfaces(f: *Fix) void {
        for (f.surfaces.items) |b| f.dm.vramIf().free(b);
        f.surfaces.clearRetainingCapacity();
    }

    fn deinit(f: *Fix) void {
        f.d.deinit();
        f.freeSurfaces();
        f.surfaces.deinit(gpa);
        gpa.destroy(f.d);
        f.dm.deinit();
        f.b.deinit();
        gpa.destroy(f);
    }

    /// A linear surface of `w` by `h` in VRAM, each pixel `fill`.
    fn surface(f: *Fix, w: u32, h: u32, fill: u32) !struct { s: dsp.Surface, block: nv.vram.Block } {
        const pitch = evo.linearPitch(w);
        const block = try f.dm.vramIf().alloc(@as(u64, pitch) * h, 0x1_0000);
        const words: [*]u32 = @ptrCast(@alignCast(block.cpu.ptr));
        @memset(words[0 .. block.cpu.len / 4], fill);
        try f.surfaces.append(gpa, block);
        return .{ .s = .{ .addr = block.addr, .target = .vram, .width = w, .height = h, .pitch = pitch }, .block = block };
    }

    fn vblank(f: *Fix) void {
        f.m().delayUs(dmod.VBLANK_US);
    }
};

// Bring-up.

test "nvidia disp: brought up in GSP-RM's order, the outputs found, a window and its immediate channel for each head" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    try expectEqual(@as(u32, dmod.HEADS), f.d.num_heads);
    try expectEqual(@as(u32, 0xf), f.d.head_mask);
    try expectEqual(@as(u32, 3), f.d.n_outputs);
    try expectEqual(dsp.Protocol.tmds, f.d.output(0).protocol);
    try expectEqual(dsp.Protocol.tmds, f.d.output(1).protocol);
    try expectEqual(dsp.Protocol.dp, f.d.output(2).protocol);
    try expectEqual(@as(u32, 1 << 4), f.d.output(2).displayId());
    try expectEqual(@as(u32, 0x46), f.d.output(2).connector_type);
    for (0..dmod.HEADS) |h| {
        try expect(f.d.windows[h] != null);
        try expectEqual(@as(u32, @intCast(2 * h)), f.d.windows[h].?.inst);
        try expect(f.d.wimms[h] != null);
    }
    // The core's first update: each window given to its head, the bounds set.
    try expectEqual(@as(u32, 1), f.dm.core_updates);
    for (0..dmod.WINDOWS) |w| {
        const wi: u32 = @intCast(w);
        try expectEqual(wi >> 1, f.dm.coreValue(evo.Core.WINDOW_SET_CONTROL(wi)));
        try expectEqual(evo.Core.WINDOW_USAGE, f.dm.coreValue(evo.Core.WINDOW_SET_WINDOW_USAGE_BOUNDS(wi)));
        try expectEqual(@as(u32, 1) << @intCast(w), f.dm.coreValue(evo.Core.WINDOW_SET_PHYSICAL(wi)));
    }
    for (0..dmod.HEADS) |h| try expectEqual(evo.Core.HEAD_USAGE, f.dm.coreValue(evo.Core.HEAD_SET_HEAD_USAGE_BOUNDS(@intCast(h))));
    // Instance memory, notifiers and nine push buffers held in VRAM.
    try expect(f.dm.inst_mem != null);
    try expectEqual(@as(usize, 3 + 1 + 2 * dmod.HEADS), f.dm.held());
    try t.clean(f.m());
    try f.end();
}

test "nvidia disp: a failure at each step of the bring-up leaves nothing held" {
    const classes = [_]u32{ dsp.NV04_DISPLAY_COMMON, evo.GB202_DISP, evo.GB202_DISP_CORE_CHANNEL_DMA, evo.GB202_DISP_WINDOW_CHANNEL_DMA, evo.GB202_DISP_WINDOW_IMM_CHANNEL_DMA, rm.NV01_EVENT_KERNEL_CALLBACK_EX };
    for (classes) |c| {
        const f = try Fix.init();
        defer f.deinit();
        f.m().rm.fail_class = c;
        try expect(std.meta.isError(f.d.start()));
        try expectEqual(f.base, f.m().rm.held());
        try expectEqual(@as(usize, 0), f.dm.held());
        try t.clean(f.m());
    }
    const cmds = [_]u32{
        dsp.NV2080_CTRL_CMD_INTERNAL_DISPLAY_WRITE_INST_MEM,     dsp.NV2080_CTRL_CMD_INTERNAL_DISPLAY_GET_STATIC_INFO,
        dsp.NV0073_CTRL_CMD_SYSTEM_GET_SUPPORTED,                dsp.NV0073_CTRL_CMD_SPECIFIC_OR_GET_INFO,
        dsp.NV2080_CTRL_CMD_INTERNAL_DISPLAY_CHANNEL_PUSHBUFFER, dsp.NV0073_CTRL_CMD_SYSTEM_GET_NUM_HEADS,
        dsp.NV2080_CTRL_CMD_INTERNAL_INIT_BRIGHTC_STATE_LOAD,
    };
    for (cmds) |c| {
        const f = try Fix.init();
        defer f.deinit();
        f.m().rm.fail_cmd = c;
        try expect(std.meta.isError(f.d.start()));
        try expectEqual(f.base, f.m().rm.held());
        try expectEqual(@as(usize, 0), f.dm.held());
        try t.clean(f.m());
    }
    // VRAM running out at each of its twelve allocations.
    for (0..12) |n| {
        const f = try Fix.init();
        defer f.deinit();
        f.dm.vram_fail_after = @intCast(n);
        try expectError(error.NoVram, f.d.start());
        try expectEqual(f.base, f.m().rm.held());
        try expectEqual(@as(usize, 0), f.dm.held());
        try t.clean(f.m());
    }
}

// Outputs.

test "nvidia disp: an output's state and its EDID, as GSP-RM reads them" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    try f.d.detect(0);
    try expect(f.d.output(0).connected);
    try expectEqual(@as(u32, 128), f.d.output(0).edid_len);
    try expect(std.mem.eql(u8, &edids.dvi_1080p, f.d.output(0).edid[0..128]));
    try f.d.detect(1);
    try expect(!f.d.output(1).connected);
    try expectEqual(@as(u32, 0), f.d.output(1).edid_len);
    // Two blocks.
    _ = f.dm.plug(1, true, &edids.hdmi_4k_340mhz);
    try f.d.detect(1);
    try expectEqual(@as(u32, 256), f.d.output(1).edid_len);
    try expect(std.mem.eql(u8, &edids.hdmi_4k_340mhz, f.d.output(1).edid[0..256]));
    // More than the kernel takes: its first eight blocks; a part block dropped.
    var big: [1500]u8 = @splat(0x11);
    @memcpy(big[0..128], &edids.dvi_1080p);
    _ = f.dm.plug(1, true, &big);
    try f.d.detect(1);
    try expectEqual(@as(u32, dsp.EDID_KEPT), f.d.output(1).edid_len);
    _ = f.dm.plug(1, true, big[0..200]);
    try f.d.detect(1);
    try expectEqual(@as(u32, 128), f.d.output(1).edid_len);
    // Connected, but without an EDID GSP-RM can read.
    _ = f.dm.plug(1, true, &.{});
    try f.d.detect(1);
    try expect(f.d.output(1).connected);
    try expectEqual(@as(u32, 0), f.d.output(1).edid_len);
    try t.clean(f.m());
    try f.end();
}

test "nvidia disp: a hot-plug is told by GSP-RM's event and marks the output changed" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    try expectEqual(@as(u32, 0), f.d.takeChanged());
    try expectEqual(@as(u32, 1), f.dm.plug(1, true, &edids.hdmi_1080p_200mhz));
    _ = try f.d.poll();
    try expectEqual(@as(u32, 1 << 1), f.d.takeChanged());
    try expectEqual(@as(u32, 0), f.d.takeChanged());
    try f.d.detect(1);
    try expect(f.d.output(1).connected);
    _ = f.dm.plug(0, false, &.{});
    _ = f.dm.plug(2, true, &edids.dvi_1080p);
    _ = try f.d.poll();
    try expectEqual(@as(u32, 1 << 0 | 1 << 2), f.d.takeChanged());
    try expectEqual(@as(u32, 3), f.d.stats.hotplugs);
    try f.end();
    // After the end, nothing is told of.
    try expectEqual(@as(u32, 0), f.dm.plug(1, false, &.{}));
}

// Mode sets and flips.

test "nvidia disp: a mode set's methods, as the display takes them, and the picture it shows" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    try f.d.detect(0);
    const s = try f.surface(1920, 1080, 0xff20_4060);
    try f.d.modeSet(0, 0, MODE_1080P, s.s);
    try t.clean(f.m());
    // The head's raster as nouveau computes it for 1080p.
    try expectEqual(evo.xy16(2200, 1125), f.dm.coreValue(evo.Core.HEAD_SET_RASTER_SIZE(0)));
    try expectEqual(evo.xy15(43, 4), f.dm.coreValue(evo.Core.HEAD_SET_RASTER_SYNC_END(0)));
    try expectEqual(evo.xy15(191, 40), f.dm.coreValue(evo.Core.HEAD_SET_RASTER_BLANK_END(0)));
    try expectEqual(evo.xy15(2111, 1120), f.dm.coreValue(evo.Core.HEAD_SET_RASTER_BLANK_START(0)));
    try expectEqual(@as(u32, 148_500_000), f.dm.coreValue(evo.Core.HEAD_SET_PIXEL_CLOCK_FREQUENCY(0)));
    try expectEqual(@as(u32, 1), f.dm.coreValue(evo.Core.HEAD_SET_DISPLAY_ID(0)));
    // A SOR GSP-RM assigned, single-link TMDS, owned by head 0.
    const sor = f.d.output(0).sor.?;
    try expectEqual(@as(u32, 1), f.dm.sors[sor]);
    try expectEqual(evo.sorControl(1, evo.Core.PROTOCOL_SINGLE_TMDS_A), f.dm.coreValue(evo.Core.SOR_SET_CONTROL(sor)));
    // Shown from the next vblank on.
    try expect(!f.d.flipDone(0));
    try expect(f.dm.shown[0] == null);
    f.vblank();
    try expect(f.d.flipDone(0));
    try expectEqual(s.s.addr, f.dm.shown[0].?.addr);
    try expectEqual(@as(?u32, 0xff20_4060), f.dm.pixel(0, 0, 0));
    try expectEqual(@as(?u32, 0xff20_4060), f.dm.pixel(0, 1919, 1079));
    try t.clean(f.m());
    try f.end();
}

test "nvidia disp: a flip is shown at the next vblank, its notifier then written" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    try f.d.detect(0);
    const a = try f.surface(1920, 1080, 0x0000_00aa);
    const b = try f.surface(1920, 1080, 0x0000_bb00);
    try f.d.modeSet(0, 0, MODE_1080P, a.s);
    f.vblank();
    try expectEqual(@as(u32, 1), try f.d.poll());
    const updates = f.dm.core_updates;
    try f.d.flip(0, b.s);
    // No core update for a flip; nothing shown before the vblank.
    try expectEqual(updates, f.dm.core_updates);
    try expectEqual(@as(u32, 0), try f.d.poll());
    try expectEqual(@as(?u32, 0xaa), f.dm.pixel(0, 5, 5));
    f.vblank();
    try expectEqual(@as(u32, 1), try f.d.poll());
    try expectEqual(@as(?u32, 0xbb00), f.dm.pixel(0, 5, 5));
    try expectEqual(@as(u64, 2), f.d.heads[0].flips);
    // A flip of part of a larger surface.
    const big = try f.surface(2560, 1440, 0x00cc_0000);
    var part = big.s;
    part.src_x = 100;
    part.src_y = 50;
    try f.d.flip(0, part);
    f.vblank();
    try expectEqual(@as(u32, 1), try f.d.poll());
    try expectEqual(@as(u32, 100), f.dm.shown[0].?.x);
    try t.clean(f.m());
    try f.end();
}

test "nvidia disp: a thousand flips through the push buffer's wraps" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    const a = try f.surface(1920, 1080, 1);
    const b = try f.surface(1920, 1080, 2);
    try f.d.modeSet(0, 0, MODE_1080P, a.s);
    f.vblank();
    for (0..1000) |i| {
        try f.d.flip(0, if (i % 2 == 0) b.s else a.s);
        f.vblank();
        try expectEqual(@as(u32, 1), try f.d.poll());
        try expectEqual(@as(?u32, if (i % 2 == 0) 2 else 1), f.dm.pixel(0, 0, 0));
    }
    try t.clean(f.m());
    // Each PUT after a flush of BAR 1's writes.
    try expect(f.dm.flushes >= f.dm.puts);
    try f.end();
}

test "nvidia disp: two heads at once, each with its own SOR" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    _ = f.dm.plug(1, true, &edids.hdmi_1080p_200mhz);
    const a = try f.surface(1920, 1080, 0x10);
    const b = try f.surface(1920, 1080, 0x20);
    try f.d.modeSet(0, 0, MODE_1080P, a.s);
    try f.d.modeSet(1, 1, MODE_1080P, b.s);
    f.vblank();
    try expect(f.d.output(0).sor.? != f.d.output(1).sor.?);
    try expectEqual(@as(?u32, 0x10), f.dm.pixel(0, 0, 0));
    try expectEqual(@as(?u32, 0x20), f.dm.pixel(1, 0, 0));
    // A dual-link capable SOR stays single below 165 MHz.
    try expectEqual(evo.Core.PROTOCOL_SINGLE_TMDS_A, (f.dm.coreValue(evo.Core.SOR_SET_CONTROL(f.d.output(1).sor.?)) >> 8) & 0xf);
    try f.d.disable(0);
    try expect(f.dm.shown[0] == null);
    try expectEqual(@as(u32, 0), f.dm.coreValue(evo.Core.HEAD_SET_DISPLAY_ID(0)));
    try expectEqual(@as(?u32, 0x20), f.dm.pixel(1, 0, 0));
    try t.clean(f.m());
    try f.end();
}

test "nvidia disp: what is not written or not possible is refused, the display untouched" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    const a = try f.surface(3840, 2160, 0);
    const updates = f.dm.core_updates;
    // DisplayPort with no sink plugged in: nothing to train a link to.
    try expectError(error.Unsupported, f.d.modeSet(0, 2, MODE_1080P, a.s));
    // TMDS above 340 MHz (4K at 60 Hz).
    var fast = MODE_1080P;
    fast.clock = 594_000;
    try expectError(error.Unsupported, f.d.modeSet(0, 0, fast, a.s));
    // A head, an output, a mode or a surface that is not one.
    try expectError(error.BadArgument, f.d.modeSet(7, 0, MODE_1080P, a.s));
    try expectError(error.BadArgument, f.d.modeSet(0, 9, MODE_1080P, a.s));
    var bad = MODE_1080P;
    bad.hsync_start = 1900;
    try expectError(error.BadArgument, f.d.modeSet(0, 0, bad, a.s));
    var small = a.s;
    small.width = 1280;
    try expectError(error.BadArgument, f.d.modeSet(0, 0, MODE_1080P, small));
    var odd = a.s;
    odd.pitch = 1920 * 4 + 4;
    try expectError(error.BadArgument, f.d.modeSet(0, 0, MODE_1080P, odd));
    // A flip on a head that is off.
    try expectError(error.BadArgument, f.d.flip(0, a.s));
    try expectEqual(updates, f.dm.core_updates);
    try t.clean(f.m());
    try f.end();
}

test "nvidia disp: the end with heads lit turns them off, waits for the windows, and frees everything" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    _ = f.dm.plug(1, true, &edids.hdmi_1080p_200mhz);
    const a = try f.surface(1920, 1080, 0x10);
    try f.d.modeSet(0, 0, MODE_1080P, a.s);
    try f.d.modeSet(1, 1, MODE_1080P, a.s);
    try f.d.flip(0, a.s);
    f.d.deinit();
    for (0..dmod.HEADS) |h| {
        try expect(f.dm.shown[h] == null);
        try expectEqual(@as(u32, 0), f.dm.coreValue(evo.Core.HEAD_SET_DISPLAY_ID(@intCast(h))));
    }
    for (0..dmod.SORS) |s| try expectEqual(@as(u32, 0), f.dm.coreValue(evo.Core.SOR_SET_CONTROL(@intCast(s))));
    try f.end();
    // A second end does nothing.
    f.d.deinit();
    try t.clean(f.m());
}

// DisplayPort.

/// CEA-861's 2160p60 (594 MHz): four lanes of HBR2 or faster.
const MODE_4K60: evo.Timings = .{
    .clock = 594_000,
    .hdisplay = 3840,
    .hsync_start = 4016,
    .hsync_end = 4104,
    .htotal = 4400,
    .vdisplay = 2160,
    .vsync_start = 2168,
    .vsync_end = 2178,
    .vtotal = 2250,
};

const DP = 2;

fn dpOut(f: *Fix) *dmod.OutputCfg {
    return &f.dm.outputs.items[DP];
}

test "nvidia disp: DisplayPort: DPCD and EDID over AUX, a mode set trains the link and sets the stream up, a head off puts it down" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    _ = f.dm.plug(DP, true, &edids.hdmi_4k_340mhz);
    try f.d.detect(DP);
    const o = f.d.output(DP);
    try expect(o.connected);
    try expectEqual(@as(u32, 256), o.edid_len);
    try expect(std.mem.eql(u8, &edids.hdmi_4k_340mhz, o.edid[0..256]));
    try expectEqual(@as(u32, 4), o.sink.lanes);
    try expectEqual(@as(u32, 810_000), o.sink.max_rate);
    try expect(o.sink.enhancedFraming());
    // Probing leaves the sink as it was.
    try expectEqual(nv.dp.SET_POWER_D3, dpOut(f).dp.power);
    try expectEqual(@as(u32, 0), dpOut(f).dp.segment);

    const a = try f.surface(3840, 2160, 0x0011_2233);
    try f.d.modeSet(0, DP, MODE_4K60, a.s);
    const st = &dpOut(f).dp;
    try expectEqual(nv.dp.SET_POWER_D0, st.power);
    // The most lanes at the highest rate, first.
    try expectEqual(@as(u32, 4), st.lanes);
    try expectEqual(@as(u32, 0x1e), st.bw);
    try expectEqual(@as(u32, 1), st.trainings);
    try expect(st.enhanced_framing);
    const sor = o.sor.?;
    const s = st.stream.?;
    try expectEqual(@as(u32, 0), s.head);
    try expectEqual(@as(u32, sor), s.sor);
    const want = nv.dp.sst(MODE_4K60, .{ .lanes = 4, .rate = 810_000 }, true, false).?;
    try expectEqual(want.watermark, s.watermark);
    try expectEqual(want.hblank_sym, s.hblank);
    try expectEqual(want.vblank_sym, s.vblank);
    try expectEqual(evo.Core.PROTOCOL_DP_A, (f.dm.coreValue(evo.Core.SOR_SET_CONTROL(sor)) >> 8) & 0xf);
    f.vblank();
    _ = try f.d.poll();
    try expectEqual(@as(?u32, 0x0011_2233), f.dm.pixel(0, 3839, 2159));
    try expectEqual(@as(u32, 1), f.dm.linksUp());

    try f.d.disable(0);
    try expectEqual(@as(u32, 0), f.dm.linksUp());
    try expectEqual(nv.dp.SET_POWER_D3, dpOut(f).dp.power);
    try expect(o.sor == null and o.link == null);
    try expectEqual(@as(u8, 0), f.d.assigned_sors);
    try t.clean(f.m());
    try f.end();
}

test "nvidia disp: DisplayPort: a link that fails at the higher rates trains lower; one that trains at none is refused, the SOR given back" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    dpOut(f).sink.train_max_bw = 0x14;
    _ = f.dm.plug(DP, true, &edids.dvi_1080p);
    try f.d.detect(DP);
    const a = try f.surface(1920, 1080, 0x40);
    try f.d.modeSet(1, DP, MODE_1080P, a.s);
    try expectEqual(@as(u32, 4), dpOut(f).dp.lanes);
    try expectEqual(@as(u32, 0x14), dpOut(f).dp.bw);
    try expectEqual(@as(u32, 2), dpOut(f).dp.trainings);
    try expectEqual(@as(u32, 1), dpOut(f).dp.stream.?.head);
    try f.d.disable(1);

    // No rate trains: refused before the display is touched.
    dpOut(f).sink.train_max_bw = 0;
    const updates = f.dm.core_updates;
    try expectError(error.LinkTraining, f.d.modeSet(1, DP, MODE_1080P, a.s));
    try expectEqual(updates, f.dm.core_updates);
    try expect(f.d.output(DP).sor == null);
    try expectEqual(@as(u8, 0), f.d.assigned_sors);
    try expectEqual(@as(u32, 0), f.dm.linksUp());

    // A sink whose link cannot carry the mode at all: two lanes of HBR.
    dpOut(f).sink = .{ .max_bw = 0x0a, .lanes = 2 };
    try f.d.detect(DP);
    try expectEqual(@as(u32, 180_000), f.d.output(DP).sink.maxKhz());
    const b = try f.surface(3840, 2160, 0);
    try expectError(error.Unsupported, f.d.modeSet(1, DP, MODE_4K60, b.s));
    // A lower mode fits on it: 1080p60 at two lanes of 2.7 Gb/s.
    try f.d.modeSet(1, DP, MODE_1080P, a.s);
    try expectEqual(@as(u32, 2), dpOut(f).dp.lanes);
    try expectEqual(@as(u32, 0x0a), dpOut(f).dp.bw);
    try t.clean(f.m());
    try f.end();
    try expectEqual(@as(u32, 0), f.dm.linksUp());
}

test "nvidia disp: DisplayPort: a sink that does not answer on AUX is not connected; one without an EDID is" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    _ = f.dm.plug(DP, true, &edids.dvi_1080p);
    dpOut(f).sink.aux_dead = true;
    try f.d.detect(DP);
    try expect(!f.d.output(DP).connected);
    dpOut(f).sink.aux_dead = false;
    dpOut(f).edid = &.{};
    try f.d.detect(DP);
    try expect(f.d.output(DP).connected);
    try expectEqual(@as(u32, 0), f.d.output(DP).edid_len);
    try t.clean(f.m());
    try f.end();

    // A GPU whose DisplayPort GSP-RM gives no rate for: the output unused.
    const g = try Fix.init();
    defer g.deinit();
    g.dm.gpu_max_rate = 0;
    try g.d.start();
    try expectEqual(@as(u32, 2), g.d.n_outputs);
    try g.end();
}

test "nvidia dp: the links tried for a mode, and the stream's watermark and symbols" {
    const sink = nv.dp.Sink.of(.{ 0x12, 0x14, 0x84, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, 810_000);
    try expectEqual(@as(u32, 540_000), sink.max_rate);
    try expectEqual(@as(u32, 4), sink.lanes);
    try expect(sink.enhancedFraming());
    try expectEqual(@as(u32, 720_000), sink.maxKhz());
    var out: [nv.dp.RATES.len * 3]nv.dp.Link = undefined;
    // 1080p60: 445.5 MB/s, carried by four lanes at every rate up to the
    // sink's, by two at 2.7 Gb/s and up, by one at 5.4.
    const n = nv.dp.linkChoices(&sink, 148_500, &out);
    const want = [_]nv.dp.Link{
        .{ .lanes = 4, .rate = 540_000 }, .{ .lanes = 4, .rate = 270_000 }, .{ .lanes = 4, .rate = 162_000 },
        .{ .lanes = 2, .rate = 540_000 }, .{ .lanes = 2, .rate = 270_000 }, .{ .lanes = 1, .rate = 540_000 },
    };
    try expectEqual(want.len, n);
    for (want, out[0..n]) |w, g| try expect(std.meta.eql(w, g));
    try expectEqual(@as(usize, 0), nv.dp.linkChoices(&sink, 800_000, &out));
    // The training command: lanes, rate, repeaters, enhanced framing.
    try expectEqual(nv.dp.CMD_SET_LANE_COUNT | nv.dp.CMD_SET_LINK_BW | nv.dp.CMD_TRAIN_PHY_REPEATER | nv.dp.CMD_SET_ENHANCED_FRAMING, nv.dp.trainCmd(&sink));
    try expectEqual(@as(u32, 0x1404), nv.dp.ctrlData(4, 0x14));

    // 1080p60 on four lanes at 5.4 Gb/s, as the formula gives it.
    const s = nv.dp.sst(MODE_1080P, .{ .lanes = 4, .rate = 540_000 }, true, false).?;
    try expect(s.watermark >= 20 and s.watermark <= nv.dp.WATERMARK_MAX);
    try expectEqual(@as(u32, 20), s.watermark);
    try expectEqual(@as(u32, 960), s.hblank_sym);
    try expectEqual(@as(u32, 6823), s.vblank_sym);
    // Raised watermarks where GSP-RM says so.
    try expectEqual(@as(u32, 22), nv.dp.sst(MODE_1080P, .{ .lanes = 4, .rate = 540_000 }, true, true).?.watermark);
    // A link too slow for the mode, and one only just fast enough.
    try expect(nv.dp.sst(MODE_4K60, .{ .lanes = 2, .rate = 540_000 }, true, false) == null);
    try expect(nv.dp.sst(MODE_4K60, .{ .lanes = 4, .rate = 540_000 }, true, false) != null);
    try expectEqual(@as(u32, 270_000), nv.dp.capsRateKhz(nv.dp.CAPS_RATE_2_70));
    try expectEqual(@as(u32, 0), nv.dp.capsRateKhz(0));
}

test "nvidia disp: every register written is on the write list; the list takes no other value" {
    const f = try Fix.init();
    defer f.deinit();
    const before = f.m().writes.items.len;
    try f.d.start();
    const a = try f.surface(1920, 1080, 0);
    try f.d.modeSet(0, 0, MODE_1080P, a.s);
    f.vblank();
    try f.d.flip(0, a.s);
    for (f.m().writes.items[before..]) |w| {
        const known = w.off == regs.UFLUSH_FB_FLUSH or regs.dispPut(w.off) or w.off == regs.GSP_QUEUE_HEAD;
        try expect(known);
    }
    try expectEqual(@as(u32, 0), f.b.rm.x.refused);
    try f.end();
    // The list: each PUT a 4-byte aligned offset inside 4 KiB, the flush
    // only started, nothing between the channels' user areas.
    const b: io.Burst = .{};
    try expect(io.allowed(&b, regs.DISP_USER_CORE, 0xffc));
    try expect(!io.allowed(&b, regs.DISP_USER_CORE, 0x1000));
    try expect(!io.allowed(&b, regs.DISP_USER_CORE, 2));
    try expect(!io.allowed(&b, regs.DISP_USER_CORE + 4, 0));
    try expect(io.allowed(&b, regs.DISP_USER_WINDOW + 31 * regs.DISP_USER_STRIDE, 8));
    try expect(!io.allowed(&b, regs.DISP_USER_WINDOW + 0x800, 8));
    try expect(!io.allowed(&b, regs.DISP_USER_WIMM + 32 * regs.DISP_USER_STRIDE, 8));
    try expect(io.allowed(&b, regs.DISP_USER_WIMM + 7 * regs.DISP_USER_STRIDE, 0));
    try expect(!io.allowed(&b, regs.DISP_USER_WIMM + 7 * regs.DISP_USER_STRIDE + 0x10, 0));
    try expect(io.allowed(&b, regs.UFLUSH_FB_FLUSH, 1));
    try expect(!io.allowed(&b, regs.UFLUSH_FB_FLUSH, 0));
    try expect(!io.allowed(&b, regs.UFLUSH_FB_FLUSH, 3));
    // None of them in a range that outlives a reset.
    for (regs.PERSISTENT) |r| {
        try expect(!(regs.DISP_USER_CORE >= r.start and regs.DISP_USER_CORE < r.end));
        try expect(!(regs.UFLUSH_FB_FLUSH >= r.start and regs.UFLUSH_FB_FLUSH < r.end));
        try expect(regs.DISP_USER_WINDOW + 32 * regs.DISP_USER_STRIDE <= r.start or regs.DISP_USER_WINDOW >= r.end);
        try expect(regs.DISP_USER_WIMM + 32 * regs.DISP_USER_STRIDE <= r.start or regs.DISP_USER_WIMM >= r.end);
    }
}

// The kernel's display ring.

const Ends = struct {
    list: std.ArrayList([2]u32) = .empty,

    fn complete(ctx: *anyopaque, tag: u32, status: u32) void {
        const e: *Ends = @ptrCast(@alignCast(ctx));
        e.list.append(gpa, .{ tag, status }) catch unreachable;
    }

    fn sink(e: *Ends) present.Sink {
        return .{ .ctx = e, .complete = complete };
    }

    fn statusOf(e: *const Ends, tag: u32) ?u32 {
        for (e.list.items) |x| if (x[0] == tag) return x[1];
        return null;
    }
};

/// A resource of the kernel's: `w` by `h` pixels in DMA memory, each
/// `fill`.
fn kernelPages(m: *Model, w: u32, h: u32, fill: u32) !nv.io.Region {
    const size = std.mem.alignForward(usize, @as(usize, w) * h * 4, 4096);
    const r = m.dmaAlloc(size) orelse return error.NoMemory;
    const words: [*]u32 = @ptrCast(@alignCast(r.mem.ptr));
    @memset(words[0 .. size / 4], fill);
    return r;
}

fn ring(f: *Fix, copy: bool) !void {
    var ends: Ends = .{};
    defer ends.list.deinit(gpa);
    try f.d.start();
    var p = Present.init(f.d, ends.sink());
    try expectEqual(@as(u32, 3), p.description().outputs);
    try expectEqual(uapi.GPU_F_EDID, p.description().features);
    // The bus addresses the card reaches: at least the 38 bits the kernel
    // asks of a display, the 47 nouveau sets.
    try expect(p.description().dma_bits >= 38 and p.description().dma_bits <= 64);
    try expectEqual(@as(u32, 47), p.description().dma_bits);
    var outs: driver.GpuOutputs = .{};
    try p.outputs(&outs);
    try expectEqual(@as(u32, 3), outs.n);
    try expectEqual(@as(u32, 1), outs.outputs[0].enabled);
    try expectEqual(@as(u32, 1920), outs.outputs[0].width);
    try expectEqual(@as(u32, 1080), outs.outputs[0].height);
    try expectEqual(@as(u32, 128), outs.outputs[0].edid_len);
    try expectEqual(@as(u32, 0), outs.outputs[1].enabled);

    const pages = try kernelPages(f.m(), 1920, 1080, 0x00ab_cdef);
    var tag: u32 = 1;
    const R = driver.GpuRequest;
    try expect(p.submit(&R{ .tag = tag, .op = uapi.GPU_CREATE_2D, .resource = 7, .w = 1920, .h = 1080, .iova = pages.iova, .bytes = pages.mem.len }));
    try expectEqual(@as(?u32, uapi.GPU_OK), ends.statusOf(tag));
    tag += 1;
    try expect(p.submit(&R{ .tag = tag, .op = uapi.GPU_SCANOUT, .head = 0, .resource = 7, .w = 1920, .h = 1080 }));
    // The scanout's end waits for its picture's vblank.
    try expectEqual(@as(?u32, null), ends.statusOf(tag));
    tag += 1;
    try expect(p.submit(&R{ .tag = tag, .op = uapi.GPU_TRANSFER_2D, .resource = 7, .w = 1920, .h = 1080 }));
    // In order: the transfer behind the scanout.
    try expectEqual(@as(?u32, null), ends.statusOf(tag));
    tag += 1;
    try expect(p.submit(&R{ .tag = tag, .op = uapi.GPU_FLUSH, .resource = 7, .w = 1920, .h = 1080 }));
    // The flush's flip is sent once the scanout's picture is shown: those
    // before it have ended, it waits for its own vblank.
    try expectEqual(@as(?u32, uapi.GPU_OK), ends.statusOf(tag - 1));
    try expectEqual(@as(?u32, null), ends.statusOf(tag));
    try expect(p.waiting());
    // Where the picture is read from: VRAM with a copy engine, the
    // kernel's pages without.
    try expectEqual(copy, f.d.vram.canCopy());
    const want: evo.Target = if (copy) .vram else .pci_coherent;
    try expectEqual(@as(u32, @backingInt(want)), f.dm.shown[0].?.target);
    f.vblank();
    _ = try p.poll();
    try expect(!p.waiting());
    for (1..tag + 1) |k| try expectEqual(@as(?u32, uapi.GPU_OK), ends.statusOf(@intCast(k)));
    try expectEqual(@as(?u32, 0x00ab_cdef), f.dm.pixel(0, 0, 0));
    try expectEqual(@as(?u32, 0x00ab_cdef), f.dm.pixel(0, 1919, 1079));
    // A part of it changed and flushed.
    const words: [*]u32 = @ptrCast(@alignCast(pages.mem.ptr));
    words[10 * 1920 + 20] = 0x0012_3456;
    tag += 1;
    try expect(p.submit(&R{ .tag = tag, .op = uapi.GPU_TRANSFER_2D, .resource = 7, .x = 20, .y = 10, .w = 1, .h = 1 }));
    tag += 1;
    try expect(p.submit(&R{ .tag = tag, .op = uapi.GPU_FLUSH, .resource = 7, .x = 20, .y = 10, .w = 1, .h = 1 }));
    try expectEqual(@as(?u32, null), ends.statusOf(tag));
    f.vblank();
    _ = try p.poll();
    try expectEqual(@as(?u32, uapi.GPU_OK), ends.statusOf(tag));
    try expectEqual(@as(?u32, 0x0012_3456), f.dm.pixel(0, 20, 10));

    // What is refused.
    tag += 1;
    try expect(p.submit(&R{ .tag = tag, .op = uapi.GPU_SCANOUT, .head = 0, .resource = 7, .w = 1000, .h = 700 }));
    try expectEqual(@as(?u32, uapi.GPU_REFUSED), ends.statusOf(tag)); // no such mode
    tag += 1;
    try expect(p.submit(&R{ .tag = tag, .op = uapi.GPU_SCANOUT, .head = 5, .resource = 7, .w = 1920, .h = 1080 }));
    try expectEqual(@as(?u32, uapi.GPU_REFUSED), ends.statusOf(tag));
    tag += 1;
    try expect(p.submit(&R{ .tag = tag, .op = uapi.GPU_CREATE_2D, .resource = 7, .w = 64, .h = 64, .iova = pages.iova, .bytes = 4096 * 4 }));
    try expectEqual(@as(?u32, uapi.GPU_REFUSED), ends.statusOf(tag)); // the id is held
    tag += 1;
    try expect(p.submit(&R{ .tag = tag, .op = uapi.GPU_CREATE_2D, .resource = 8, .w = 1920, .h = 1080, .iova = pages.iova, .bytes = 4096 }));
    try expectEqual(@as(?u32, uapi.GPU_REFUSED), ends.statusOf(tag)); // too few pages
    tag += 1;
    try expect(p.submit(&R{ .tag = tag, .op = uapi.GPU_TRANSFER_2D, .resource = 7, .x = 1900, .w = 100, .h = 1 }));
    try expectEqual(@as(?u32, uapi.GPU_REFUSED), ends.statusOf(tag));
    tag += 1;
    try expect(p.submit(&R{ .tag = tag, .op = uapi.GPU_SUBMIT }));
    try expectEqual(@as(?u32, uapi.GPU_UNKNOWN), ends.statusOf(tag));
    tag += 1;
    try expect(p.submit(&R{ .tag = tag, .op = uapi.GPU_DESTROY, .resource = 99 }));
    try expectEqual(@as(?u32, uapi.GPU_REFUSED), ends.statusOf(tag));

    // The resource destroyed while shown: its head turned off first.
    tag += 1;
    try expect(p.submit(&R{ .tag = tag, .op = uapi.GPU_DESTROY, .resource = 7 }));
    try expectEqual(@as(?u32, uapi.GPU_OK), ends.statusOf(tag));
    try expect(f.dm.shown[0] == null);
    try expectEqual(@as(usize, 3 + 1 + 2 * dmod.HEADS), f.dm.held());
    try t.clean(f.m());
    p.deinit();
    try f.end();
}

test "nvidia present: the display ring's requests served, pictures copied into VRAM" {
    const f = try Fix.initWith(true);
    defer f.deinit();
    try ring(f, true);
    try expect(f.dm.copies >= 2);
}

test "nvidia present: without a copy engine the kernel's pages are scanned out where they are" {
    const f = try Fix.initWith(false);
    defer f.deinit();
    try ring(f, false);
    try expectEqual(@as(u32, 0), f.dm.copies);
}

test "nvidia present: a scanout to another resource, a flush queue full, and the end ending what waits" {
    const f = try Fix.init();
    defer f.deinit();
    var ends: Ends = .{};
    defer ends.list.deinit(gpa);
    try f.d.start();
    var p = Present.init(f.d, ends.sink());
    var outs: driver.GpuOutputs = .{};
    try p.outputs(&outs);
    const a = try kernelPages(f.m(), 1920, 1080, 1);
    const b = try kernelPages(f.m(), 1920, 1080, 2);
    const R = driver.GpuRequest;
    try expect(p.submit(&R{ .tag = 1, .op = uapi.GPU_CREATE_2D, .resource = 1, .w = 1920, .h = 1080, .iova = a.iova, .bytes = a.mem.len }));
    try expect(p.submit(&R{ .tag = 2, .op = uapi.GPU_CREATE_2D, .resource = 2, .w = 1920, .h = 1080, .iova = b.iova, .bytes = b.mem.len }));
    try expect(p.submit(&R{ .tag = 3, .op = uapi.GPU_SCANOUT, .head = 0, .resource = 1, .w = 1920, .h = 1080 }));
    f.vblank();
    _ = try p.poll();
    const sets = f.d.stats.mode_sets;
    // The same mode: a flip, not a mode set.
    try expect(p.submit(&R{ .tag = 4, .op = uapi.GPU_SCANOUT, .head = 0, .resource = 2, .w = 1920, .h = 1080 }));
    try expectEqual(sets, f.d.stats.mode_sets);
    f.vblank();
    _ = try p.poll();
    try expectEqual(@as(?u32, uapi.GPU_OK), ends.statusOf(4));
    // Requests behind a flush that is not shown: held, up to the ring's slots.
    try expect(p.submit(&R{ .tag = 5, .op = uapi.GPU_FLUSH, .resource = 2, .w = 1920, .h = 1080 }));
    var n: u32 = 1;
    while (p.submit(&R{ .tag = 100 + n, .op = uapi.GPU_TRANSFER_2D, .resource = 1, .w = 1, .h = 1 })) n += 1;
    try expectEqual(@as(u32, present.MAX_PENDING), n);
    try expectEqual(@as(?u32, null), ends.statusOf(5));
    // The end: what waits ends, the flush as without a device.
    p.deinit();
    try expectEqual(@as(?u32, uapi.GPU_NO_DEVICE), ends.statusOf(5));
    try expectEqual(@as(?u32, uapi.GPU_OK), ends.statusOf(101));
    try expectEqual(@as(usize, 5 + present.MAX_PENDING - 1), ends.list.items.len - 0);
    try f.end();
}

test "nvidia present: a mode for a scanout from the EDID, the first of its size the head can take" {
    // The DVI sample: its one detailed timing.
    const t1 = present.modeFor(&edids.dvi_1080p, 1920, 1080, dsp.TMDS_MAX_KHZ).?;
    try expectEqual(MODE_1080P.clock, t1.clock);
    try expectEqual(MODE_1080P.htotal, t1.htotal);
    try expectEqual(MODE_1080P.vsync_end, t1.vsync_end);
    try expect(!t1.nhsync and !t1.nvsync);
    try expectEqual(@as(?evo.Timings, null), present.modeFor(&edids.dvi_1080p, 1280, 720, dsp.TMDS_MAX_KHZ));
    // The 4K sample at 30 Hz is 297 MHz: inside TMDS's 340; its 640x480 too.
    const t4 = present.modeFor(&edids.hdmi_4k_340mhz, 3840, 2160, dsp.TMDS_MAX_KHZ).?;
    try expectEqual(@as(u32, 297_000), t4.clock);
    try expect(present.modeFor(&edids.hdmi_4k_340mhz, 640, 480, dsp.TMDS_MAX_KHZ) != null);
    try expectEqual(@as(?evo.Timings, null), present.modeFor(&edids.hdmi_4k_340mhz, 3840, 2160, 200_000));
    // Its preferred size.
    const ps = present.preferredSize(&edids.hdmi_4k_340mhz).?;
    try expectEqual(@as(u32, 3840), ps.w);
    // No mode of what is not an EDID.
    var broken = edids.dvi_1080p;
    broken[127] +%= 1;
    try expectEqual(@as(?evo.Timings, null), present.modeFor(&broken, 1920, 1080, dsp.TMDS_MAX_KHZ));
    try expect(present.preferredSize(&broken) == null);
    try expect(present.preferredSize(edids.dvi_1080p[0..100]) == null);
}

// The channels' words.

test "nvidia evo: a mode's raster counted from the sync, as nouveau counts it" {
    const r = evo.raster(MODE_1080P);
    try expectEqual(@as(u32, 2200), r.width);
    try expectEqual(@as(u32, 43), r.hsync_end);
    try expectEqual(@as(u32, 191), r.hblank_end);
    try expectEqual(@as(u32, 2111), r.hblank_start);
    try expectEqual(@as(u32, 4), r.vsync_end);
    try expectEqual(@as(u32, 40), r.vblank_end);
    try expectEqual(@as(u32, 1120), r.vblank_start);
    try expectEqual(@as(u64, 148_500_000), r.hz);
    var t0 = MODE_1080P;
    t0.clock = 0;
    try expect(!evo.validTimings(t0));
    t0 = MODE_1080P;
    t0.htotal = 0x8000;
    try expect(!evo.validTimings(t0));
    t0 = MODE_1080P;
    t0.vsync_end = t0.vsync_start;
    try expect(!evo.validTimings(t0));
}

test "nvidia evo: the push buffer's methods read back, across a wrap, and streams that are not one" {
    var words: [evo.PUSH_WORDS]u32 = @splat(0);
    var p = evo.Push.init(&words);
    p.method(0x200, &.{1});
    p.method(0x2064, &.{ 10, 11, 12, 13 });
    var out: [16]evo.Method = undefined;
    const n = evo.decode(&words, 0, p.putBytes(), &out).?;
    try expectEqual(@as(usize, 5), n);
    try expectEqual(evo.Method{ .mthd = 0x200, .value = 1 }, out[0]);
    try expectEqual(evo.Method{ .mthd = 0x2070, .value = 13 }, out[4]);
    // Near the end: a wrap only once the channel has left the start.
    p.cur = evo.PUSH_WORDS - 3;
    p.put = p.putBytes();
    try expectEqual(.wait, p.fits(4, 0));
    try expectEqual(.wrap, p.fits(4, p.putBytes()));
    const from = p.putBytes();
    p.wrap();
    try expectEqual(.now, p.fits(4, from));
    p.method(0x204, &.{7});
    const m = evo.decode(&words, from, p.putBytes(), &out).?;
    try expectEqual(@as(usize, 1), m);
    try expectEqual(evo.Method{ .mthd = 0x204, .value = 7 }, out[0]);
    // Room: never up to the channel's GET.
    p.cur = 0;
    try expectEqual(.wait, p.fits(4, 16));
    try expectEqual(.now, p.fits(4, 40));
    // An unknown opcode, a method running past PUT, two jumps.
    var bad: [evo.PUSH_WORDS]u32 = @splat(0);
    bad[0] = 7 << 29;
    try expectEqual(@as(?usize, null), evo.decode(&bad, 0, 8, &out));
    bad[0] = evo.header(0x200, 3);
    try expectEqual(@as(?usize, null), evo.decode(&bad, 0, 8, &out));
    bad[0] = evo.jump(4);
    bad[1] = evo.jump(0);
    try expectEqual(@as(?usize, null), evo.decode(&bad, 0, 12, &out));
    // Random words never read past the buffer.
    var rng = std.Random.DefaultPrng.init(0xd15);
    for (0..2000) |_| {
        for (&bad) |*w| w.* = rng.random().int(u32);
        const a = rng.random().uintLessThan(u32, evo.PUSH_WORDS) * 4;
        const b = rng.random().uintLessThan(u32, evo.PUSH_WORDS) * 4;
        _ = evo.decode(&bad, a, b, &out);
    }
}

test "nvidia evo: addresses, pitches and fields as the methods take them" {
    try expectEqual(@as(u32, 0x12), evo.addrHi(0x12_3456_7800));
    try expectEqual(@as(u32, 0x3456_7800 | 1 << 2 | 1), evo.addrLo(0x12_3456_7800, .vram));
    try expectEqual(@as(u32, 0x3456_7800 | 3 << 2 | 1), evo.addrLo(0x12_3456_7800, .pci_coherent));
    try expectEqual(@as(u32, 7680), evo.linearPitch(1920));
    try expectEqual(@as(u32, 5632), evo.linearPitch(1366));
    try expectEqual(@as(u32, 120), evo.planarPitch(7680));
    try expectEqual(@as(u32, 1 | 2 << 8), evo.sorControl(1, 2));
    try expectEqual(@as(u32, 0x0438_0780), evo.xy16(1920, 1080));
    try expectEqual(@as(u32, 1 << 2 | 4 << 4 | 0x3f << 26), evo.outputResource(true, false));
    try expectEqual(evo.header(0x2064, 4), 4 << 18 | 0x2064);
}

test "nvidia evo: the identity tables, a window's in half floats and a head's in 16 bits" {
    // nouveau's `fixedU0_16_FP16`: 0.5 is 2^-1, 0xffff just under 1.
    try expectEqual(@as(u16, 0), evo.fp16(0));
    try expectEqual(@as(u16, 0x3800), evo.fp16(0x8000));
    try expectEqual(@as(u16, 0x3400), evo.fp16(0x4000));
    try expectEqual(@as(u16, 0x3bff), evo.fp16(0xffff));
    try expectEqual(@as(u16, 0x1400), evo.fp16(64));
    var tab: [evo.LUT_ROOM]u8 = undefined;
    @memset(&tab, 0xaa);
    evo.identityLut(&tab, .fixed);
    for (tab[0..0x20]) |b| try expectEqual(@as(u8, 0), b);
    try expectEqual(@as(u16, 0), std.mem.readInt(u16, tab[0x20..0x22], .little));
    try expectEqual(@as(u16, 0x8000), std.mem.readInt(u16, tab[0x20 + 512 * 8 ..][0..2], .little));
    try expectEqual(@as(u16, 1023 << 6), std.mem.readInt(u16, tab[0x20 + 1023 * 8 + 4 ..][0..2], .little));
    try expectEqual(@as(u16, 1023 << 6), std.mem.readInt(u16, tab[0x20 + 1024 * 8 ..][0..2], .little));
    try expectEqual(@as(u8, 0xaa), tab[evo.LUT_BYTES]);
    evo.identityLut(&tab, .fp16);
    try expectEqual(@as(u16, 0x3800), std.mem.readInt(u16, tab[0x20 + 512 * 8 + 2 ..][0..2], .little));
    try expectEqual(@as(u32, 0x2158 + 0x800), evo.Core.HEAD_SET_SURFACE_ADDRESS_HI_OLUT(1));
    try expectEqual(@as(u32, (4 + 1024 + 1) << 8 | 2 << 2), evo.Window.ILUT_CONTROL);
}

test "nvidia disp: the internal controls go to GSP-RM's own subdevice, a window and a head get the identity tables" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    try f.d.detect(0);
    const s = try f.surface(1920, 1080, 0xff20_4060);
    try f.d.modeSet(0, 0, MODE_1080P, s.s);
    f.vblank();
    try t.clean(f.m());
    try expect(f.dm.brightc_loaded);
    const lut = f.d.lut.?.addr;
    try expectEqual(evo.addrLo(lut + evo.LUT_ROOM, .vram), f.dm.coreValue(evo.Core.HEAD_SET_SURFACE_ADDRESS_LO_OLUT(0)));
    try expectEqual(evo.Core.OLUT_CONTROL, f.dm.coreValue(evo.Core.HEAD_SET_OLUT_CONTROL(0)));
    // Off again: the head's table let go of.
    try f.d.disable(0);
    try expectEqual(@as(u32, 0), f.dm.coreValue(evo.Core.HEAD_SET_SURFACE_ADDRESS_LO_OLUT(0)));
    try t.clean(f.m());
    try f.end();

    // The same controls on a subdevice of the driver's own are not taken.
    const g = try Fix.init();
    defer g.deinit();
    const c = try g.b.rm.newClient();
    const dev = try g.b.rm.newDevice(c);
    g.d.internal = dev;
    try expectError(error.RmRefused, g.d.start());
    try g.b.rm.free(c, c);
    try g.end();
}

test "nvidia present: the test picture: eight bars over a grey ramp, a white line around the edge" {
    const w = 64;
    const h = 40;
    var px: [w * h]u32 = undefined;
    present.testPattern(&px, w, h);
    // The edge, all around.
    for (0..w) |x| {
        try expectEqual(@as(u32, 0x00ff_ffff), px[x]);
        try expectEqual(@as(u32, 0x00ff_ffff), px[(h - 1) * w + x]);
    }
    for (0..h) |y| {
        try expectEqual(@as(u32, 0x00ff_ffff), px[y * w]);
        try expectEqual(@as(u32, 0x00ff_ffff), px[y * w + w - 1]);
    }
    // The bars, left to right, in the upper three quarters.
    const bars = [8]u32{ 0x00ff_ffff, 0x00ff_ff00, 0x0000_ffff, 0x0000_ff00, 0x00ff_00ff, 0x00ff_0000, 0x0000_00ff, 0 };
    for (bars, 0..) |c, i| try expectEqual(c, px[5 * w + i * 8 + 4]);
    try expectEqual(bars[7], px[29 * w + 60]);
    // The ramp below them: grey, rising from black to white.
    const y = 35;
    var last: u32 = 0;
    for (1..w - 1) |x| {
        const p = px[y * w + x];
        try expectEqual(p & 0xff, (p >> 8) & 0xff);
        try expectEqual(p & 0xff, (p >> 16) & 0xff);
        try expect(p & 0xff >= last);
        last = p & 0xff;
    }
    try expect(px[y * w + 1] & 0xff < 8 and px[y * w + w - 2] & 0xff > 247);
}

// Notifiers, and what is freed when.

test "nvidia disp: a window's two notifiers taken in turn; a flip is sent once the one before it is shown" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    const a = try f.surface(1920, 1080, 0xa);
    const b = try f.surface(1920, 1080, 0xb);
    const c = try f.surface(1920, 1080, 0xc);
    try f.d.modeSet(0, 0, MODE_1080P, a.s);
    const first = f.d.heads[0].flip_slot;
    f.vblank();
    try expectEqual(@as(u32, 1), try f.d.poll());
    try f.d.flip(0, b.s);
    // The other notifier of the head's two, the first left alone.
    const second = f.d.heads[0].flip_slot;
    try expect(second != first);
    try expect(first >= 1 and first <= 2 and second >= 1 and second <= 2);
    // A second flip before the vblank: sent only once the first is shown,
    // so the first's picture was on the screen and its notifier written.
    const latched = f.dm.latched;
    try f.d.flip(0, c.s);
    try expectEqual(latched + 1, f.dm.latched);
    try expectEqual(@as(?u32, 0xb), f.dm.pixel(0, 0, 0));
    try expectEqual(first, f.d.heads[0].flip_slot);
    // The second is not shown yet, whatever the first's notifier says.
    try expect(!f.d.flipDone(0));
    try expectEqual(@as(u32, 0), try f.d.poll());
    f.vblank();
    try expectEqual(@as(u32, 1), try f.d.poll());
    try expectEqual(@as(?u32, 0xc), f.dm.pixel(0, 0, 0));
    // The display wrote each update's notifier at another address.
    try expect(f.dm.ntfy_last != f.dm.ntfy_prev and f.dm.ntfy_prev != 0);
    // Another head's notifiers are its own.
    _ = f.dm.plug(1, true, &edids.hdmi_1080p_200mhz);
    try f.d.modeSet(1, 1, MODE_1080P, a.s);
    try expect(f.d.heads[1].flip_slot >= 3 and f.d.heads[1].flip_slot <= 4);
    try t.clean(f.m());
    try f.end();
}

test "nvidia disp: a surface's part shown must lie inside it, for a mode set and for a flip" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    const big = try f.surface(2560, 1440, 0x77);
    var s = big.s;
    s.src_x = 641;
    try expectError(error.BadArgument, f.d.modeSet(0, 0, MODE_1080P, s));
    s = big.s;
    s.src_y = 361;
    try expectError(error.BadArgument, f.d.modeSet(0, 0, MODE_1080P, s));
    s = big.s;
    s.src_x = 0xffff_ff00;
    try expectError(error.BadArgument, f.d.modeSet(0, 0, MODE_1080P, s));
    try expect(f.d.output(0).sor == null);
    // The last place it fits.
    s = big.s;
    s.src_x = 640;
    s.src_y = 360;
    try f.d.modeSet(0, 0, MODE_1080P, s);
    f.vblank();
    _ = try f.d.poll();
    s.src_x = 641;
    try expectError(error.BadArgument, f.d.flip(0, s));
    s.src_x = 0;
    s.src_y = 0xffff_fff0;
    try expectError(error.BadArgument, f.d.flip(0, s));
    try t.clean(f.m());
    try f.end();
}

test "nvidia disp: a mode set whose update is never answered ends with NotifierTimeout, the head off, the link down and the SOR given back" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    _ = f.dm.plug(DP, true, &edids.dvi_1080p);
    try f.d.detect(DP);
    const a = try f.surface(1920, 1080, 0x31);
    inline for (.{ 0, DP }) |oi| {
        f.dm.no_notifiers = true;
        const before = f.m().nowUs();
        try expectError(error.NotifierTimeout, f.d.modeSet(1, oi, MODE_1080P, a.s));
        // The mode set's wait and the wait of the update that undoes it.
        try expect(f.m().nowUs() - before >= 2 * dsp.NOTIFIER_TIMEOUT_US);
        const o = f.d.output(oi);
        try expect(o.sor == null and o.head == null and o.link == null);
        try expectEqual(@as(u8, 0), f.d.assigned_sors);
        try expect(!f.d.heads[1].active and f.d.heads[1].output == null);
        // The card was told: no display on the head, no SOR owned, no link.
        try expectEqual(@as(u32, 0), f.dm.coreValue(evo.Core.HEAD_SET_DISPLAY_ID(1)));
        for (0..dmod.SORS) |s| try expectEqual(@as(u32, 0), f.dm.coreValue(evo.Core.SOR_SET_CONTROL(@intCast(s))));
        try expectEqual(@as(u32, 0), f.dm.linksUp());
        f.vblank();
        try expect(f.dm.shown[1] == null);
        // And the head can be set again, on this output or another.
        f.dm.no_notifiers = false;
        try f.d.modeSet(1, oi, MODE_1080P, a.s);
        f.vblank();
        _ = try f.d.poll();
        try expectEqual(@as(?u32, 0x31), f.dm.pixel(1, 0, 0));
        try f.d.disable(1);
    }
    try t.clean(f.m());
    try f.end();
}

test "nvidia disp: a channel that never reads on ends a flip with PushTimeout" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    const a = try f.surface(1920, 1080, 1);
    try f.d.modeSet(0, 0, MODE_1080P, a.s);
    f.vblank();
    _ = try f.d.poll();
    // The window's GET stays where it is: at the push buffer's end there
    // is no room, and no wrap to the start the channel has not left.
    f.dm.get_stuck = true;
    var n: u32 = 0;
    const failed: anyerror = while (n < 400) : (n += 1) {
        const before = f.m().nowUs();
        f.d.flip(0, a.s) catch |e| {
            if (e == error.PushTimeout) try expect(f.m().nowUs() - before >= dsp.PUSH_TIMEOUT_US);
            break e;
        };
        f.vblank();
    } else error.Unexpected;
    try expectEqual(@as(anyerror, error.PushTimeout), failed);
    try expect(n > 5);
    f.dm.get_stuck = false;
    try f.end();
}

test "nvidia present: each flush ends when its own flip is shown; a resource a head still reads is freed after the flip that replaces it" {
    const f = try Fix.init();
    defer f.deinit();
    var ends: Ends = .{};
    defer ends.list.deinit(gpa);
    try f.d.start();
    var p = Present.init(f.d, ends.sink());
    var outs: driver.GpuOutputs = .{};
    try p.outputs(&outs);
    const a = try kernelPages(f.m(), 1920, 1080, 1);
    const b = try kernelPages(f.m(), 1920, 1080, 2);
    const R = driver.GpuRequest;
    try expect(p.submit(&R{ .tag = 1, .op = uapi.GPU_CREATE_2D, .resource = 1, .w = 1920, .h = 1080, .iova = a.iova, .bytes = a.mem.len }));
    try expect(p.submit(&R{ .tag = 2, .op = uapi.GPU_CREATE_2D, .resource = 2, .w = 1920, .h = 1080, .iova = b.iova, .bytes = b.mem.len }));
    try expect(p.submit(&R{ .tag = 3, .op = uapi.GPU_TRANSFER_2D, .resource = 1, .w = 1920, .h = 1080 }));
    try expect(p.submit(&R{ .tag = 4, .op = uapi.GPU_TRANSFER_2D, .resource = 2, .w = 1920, .h = 1080 }));
    try expect(p.submit(&R{ .tag = 5, .op = uapi.GPU_SCANOUT, .head = 0, .resource = 1, .w = 1920, .h = 1080 }));
    f.vblank();
    _ = try p.poll();
    try expectEqual(@as(?u32, uapi.GPU_OK), ends.statusOf(5));

    // Two flushes before a vblank: the first ends when its flip is shown
    // (the second is sent only then), the second not before its own.
    try expect(p.submit(&R{ .tag = 6, .op = uapi.GPU_FLUSH, .resource = 1, .w = 1920, .h = 1080 }));
    try expectEqual(@as(?u32, null), ends.statusOf(6));
    try expect(p.submit(&R{ .tag = 7, .op = uapi.GPU_FLUSH, .resource = 1, .w = 1920, .h = 1080 }));
    try expectEqual(@as(?u32, uapi.GPU_OK), ends.statusOf(6));
    try expectEqual(@as(?u32, null), ends.statusOf(7));
    _ = try p.poll();
    try expectEqual(@as(?u32, null), ends.statusOf(7));
    f.vblank();
    _ = try p.poll();
    try expectEqual(@as(?u32, uapi.GPU_OK), ends.statusOf(7));

    // The head flipped to resource 2, and resource 1 destroyed before the
    // vblank: the head reads 1 until then, so its surface stays held and
    // the request does not end.
    const held = f.dm.held();
    try expect(p.submit(&R{ .tag = 8, .op = uapi.GPU_SCANOUT, .head = 0, .resource = 2, .w = 1920, .h = 1080 }));
    try expect(p.submit(&R{ .tag = 9, .op = uapi.GPU_DESTROY, .resource = 1 }));
    try expectEqual(@as(?u32, null), ends.statusOf(9));
    try expectEqual(held, f.dm.held());
    try expectEqual(@as(?u32, 1), f.dm.pixel(0, 0, 0));
    try t.clean(f.m());
    // Its id is gone at once.
    try expect(p.submit(&R{ .tag = 10, .op = uapi.GPU_DESTROY, .resource = 1 }));
    f.vblank();
    _ = try p.poll();
    try expectEqual(@as(?u32, uapi.GPU_OK), ends.statusOf(8));
    try expectEqual(@as(?u32, uapi.GPU_OK), ends.statusOf(9));
    try expectEqual(@as(?u32, uapi.GPU_REFUSED), ends.statusOf(10));
    try expectEqual(held - 1, f.dm.held());
    try expectEqual(@as(?u32, 2), f.dm.pixel(0, 0, 0));
    try t.clean(f.m());

    // Destroyed long after the flip that replaced it: at once.
    try expect(p.submit(&R{ .tag = 11, .op = uapi.GPU_CREATE_2D, .resource = 3, .w = 1920, .h = 1080, .iova = a.iova, .bytes = a.mem.len }));
    try expect(p.submit(&R{ .tag = 12, .op = uapi.GPU_SCANOUT, .head = 0, .resource = 3, .w = 1920, .h = 1080 }));
    f.vblank();
    _ = try p.poll();
    try expect(p.submit(&R{ .tag = 13, .op = uapi.GPU_DESTROY, .resource = 2 }));
    try expectEqual(@as(?u32, uapi.GPU_OK), ends.statusOf(13));
    try expectEqual(held - 1, f.dm.held());
    try t.clean(f.m());
    p.deinit();
    try f.end();
}

test "nvidia present: a resource whose head cannot be turned off is kept from the allocator until the end" {
    const f = try Fix.init();
    defer f.deinit();
    var ends: Ends = .{};
    defer ends.list.deinit(gpa);
    try f.d.start();
    var p = Present.init(f.d, ends.sink());
    var outs: driver.GpuOutputs = .{};
    try p.outputs(&outs);
    const a = try kernelPages(f.m(), 1920, 1080, 1);
    const R = driver.GpuRequest;
    try expect(p.submit(&R{ .tag = 1, .op = uapi.GPU_CREATE_2D, .resource = 1, .w = 1920, .h = 1080, .iova = a.iova, .bytes = a.mem.len }));
    try expect(p.submit(&R{ .tag = 2, .op = uapi.GPU_SCANOUT, .head = 0, .resource = 1, .w = 1920, .h = 1080 }));
    f.vblank();
    _ = try p.poll();
    const held = f.dm.held();
    // The display stops answering: the head's turning off is not confirmed.
    f.dm.no_notifiers = true;
    try expect(p.submit(&R{ .tag = 3, .op = uapi.GPU_DESTROY, .resource = 1 }));
    try expectEqual(@as(?u32, uapi.GPU_NO_DEVICE), ends.statusOf(3));
    try expectEqual(held, f.dm.held());
    try expectEqual(@as(u32, 1), p.lost);
    // A new resource does not get its VRAM.
    try expect(p.submit(&R{ .tag = 4, .op = uapi.GPU_CREATE_2D, .resource = 2, .w = 1920, .h = 1080, .iova = a.iova, .bytes = a.mem.len }));
    try expectEqual(@as(?u32, uapi.GPU_OK), ends.statusOf(4));
    try expectEqual(held + 1, f.dm.held());
    f.dm.no_notifiers = false;
    p.deinit();
    try f.end();
}

// DisplayPort: the sink's capabilities, deferred transactions, the drive
// adjusted after training, a link that drops under a head.

test "nvidia disp: DisplayPort: the extended receiver capabilities are read where the sink has them" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    // A DisplayPort 1.4 sink: 5.4 Gb/s at DPCD 0x001, 8.1 at 0x2201.
    dpOut(f).sink.max_bw = 0x14;
    dpOut(f).sink.ext = .{ .rev = 0x14, .max_bw = 0x1e };
    _ = f.dm.plug(DP, true, &edids.dvi_1080p);
    try f.d.detect(DP);
    try expectEqual(@as(u32, 810_000), f.d.output(DP).sink.max_rate);
    try expectEqual(@as(u8, 0x14), f.d.output(DP).sink.dpcd[0]);
    // Extended capabilities of a revision below the base ones: not used.
    dpOut(f).sink.ext = .{ .rev = 0x11, .max_bw = 0x1e };
    try f.d.detect(DP);
    try expectEqual(@as(u32, 540_000), f.d.output(DP).sink.max_rate);
    // None: the base ones, with one read fewer.
    const aux0 = dpOut(f).dp.aux;
    try f.d.detect(DP);
    const with = dpOut(f).dp.aux - aux0;
    dpOut(f).sink.ext = null;
    const aux1 = dpOut(f).dp.aux;
    try f.d.detect(DP);
    try expectEqual(@as(u32, 540_000), f.d.output(DP).sink.max_rate);
    try expectEqual(with - 1, dpOut(f).dp.aux - aux1);
    try t.clean(f.m());
    try f.end();
}

test "nvidia disp: DisplayPort: a deferred AUX transaction is tried as often as the DRM core tries, GSP-RM's busy three times" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    _ = f.dm.plug(DP, true, &edids.dvi_1080p);
    // A native transaction: 32 tries, half a millisecond apart.
    dpOut(f).sink.defers = 31;
    var before = f.m().nowUs();
    try f.d.detect(DP);
    try expect(f.d.output(DP).connected);
    try expectEqual(@as(u32, 128), f.d.output(DP).edid_len);
    try expectEqual(@as(u32, 31), f.d.stats.aux_defers);
    try expect(f.m().nowUs() - before >= 31 * 500);
    dpOut(f).sink.defers = 32;
    try f.d.detect(DP);
    try expect(!f.d.output(DP).connected);
    try expectEqual(@as(u32, 0), dpOut(f).sink.defers);
    // I2C over AUX: 7 tries, and up to 7 more answers of the I2C side
    // wanting time.
    dpOut(f).sink.i2c_defers = 13;
    try f.d.detect(DP);
    try expect(f.d.output(DP).connected);
    try expectEqual(@as(u32, 128), f.d.output(DP).edid_len);
    dpOut(f).sink.i2c_defers = 14;
    try f.d.detect(DP);
    try expect(f.d.output(DP).connected);
    try expectEqual(@as(u32, 0), f.d.output(DP).edid_len);
    dpOut(f).sink.i2c_defers = 0;

    // GSP-RM busy with the time to wait: asked three times, waited between.
    dpOut(f).sink.aux_busy = 2;
    before = f.m().nowUs();
    try f.d.detect(DP);
    try expect(f.d.output(DP).connected);
    try expect(f.m().nowUs() - before >= 2 * 20_000);
    dpOut(f).sink.aux_busy = 3;
    try f.d.detect(DP);
    try expect(!f.d.output(DP).connected);
    // Busy without a time: not asked again.
    dpOut(f).sink.aux_busy = 1;
    dpOut(f).sink.busy_ms = 0;
    try f.d.detect(DP);
    try expect(!f.d.output(DP).connected);
    dpOut(f).sink.aux_busy = 0;
    dpOut(f).sink.busy_ms = 20;
    // A training GSP-RM is busy for: three times too.
    try f.d.detect(DP);
    try expect(f.d.output(DP).connected);
    const a = try f.surface(1920, 1080, 0x40);
    dpOut(f).sink.train_busy = 2;
    var trainings = dpOut(f).dp.trainings;
    try f.d.modeSet(0, DP, MODE_1080P, a.s);
    try expectEqual(trainings + 1, dpOut(f).dp.trainings);
    const bw = dpOut(f).dp.bw;
    try f.d.disable(0);
    // Busy a third time: that link given up on, the next one trained.
    dpOut(f).sink.train_busy = 3;
    trainings = dpOut(f).dp.trainings;
    try f.d.modeSet(0, DP, MODE_1080P, a.s);
    try expect(dpOut(f).dp.bw != bw or dpOut(f).dp.lanes != 4 or dpOut(f).dp.trainings > trainings);
    try expectEqual(@as(u32, 0), dpOut(f).sink.train_busy);
    try t.clean(f.m());
    try f.end();
}

test "nvidia disp: DisplayPort: a sink that does not wake is not trained" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    _ = f.dm.plug(DP, true, &edids.dvi_1080p);
    try f.d.detect(DP);
    const a = try f.surface(1920, 1080, 0x40);
    // Its SET_POWER not taken twice, then taken.
    dpOut(f).sink.power_nacks = 2;
    try f.d.modeSet(0, DP, MODE_1080P, a.s);
    try expectEqual(@as(u8, 1), dpOut(f).dp.power);
    try f.d.disable(0);
    // Not taken at all: no training, the SOR given back.
    dpOut(f).sink.power_nacks = 3;
    const trainings = dpOut(f).dp.trainings;
    try expectError(error.AuxFailed, f.d.modeSet(0, DP, MODE_1080P, a.s));
    try expectEqual(trainings, dpOut(f).dp.trainings);
    try expect(f.d.output(DP).sor == null and f.d.output(DP).head == null);
    try expectEqual(@as(u8, 0), f.d.assigned_sors);
    try t.clean(f.m());
    try f.end();
}

test "nvidia disp: DisplayPort: a sink that adjusts the drive after training is let to, and what it asks for is sent on" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    dpOut(f).sink.post_lt = true;
    _ = f.dm.plug(DP, true, &edids.dvi_1080p);
    try f.d.detect(DP);
    try expect(f.d.output(DP).sink.postLtAdjust());
    const a = try f.surface(1920, 1080, 0x40);
    try f.d.modeSet(0, DP, MODE_1080P, a.s);
    // Its two asks driven, the grant taken back before the head was lit.
    try expectEqual(@as(u32, 2), dpOut(f).dp.drives);
    try expect(!dpOut(f).dp.granted);
    try expectEqual(@as(u32, 1), dpOut(f).dp.trainings);
    try t.clean(f.m());
    try f.d.disable(0);
    // The lanes not holding after it: trained again.
    dpOut(f).sink.post_lt_drops = 1;
    const before = dpOut(f).dp.trainings;
    try f.d.modeSet(0, DP, MODE_1080P, a.s);
    try expectEqual(before + 2, dpOut(f).dp.trainings);
    try expect(!dpOut(f).dp.granted);
    try f.d.disable(0);
    // Never holding: four trainings a link, then the next; none: refused.
    dpOut(f).sink.post_lt_drops = 10_000;
    const b2 = dpOut(f).dp.trainings;
    try expectError(error.LinkTraining, f.d.modeSet(0, DP, MODE_1080P, a.s));
    try expect(dpOut(f).dp.trainings - b2 >= 4);
    try expectEqual(@as(u32, 0), (dpOut(f).dp.trainings - b2) % 4);
    try expect(f.d.output(DP).sor == null);
    try t.clean(f.m());
    try f.end();

    // The command's bit: only for a sink that says so and has no pattern 4.
    var caps: [nv.dp.DPCD_CAPS]u8 = @splat(0);
    caps[0] = 0x12;
    caps[1] = 0x14;
    caps[2] = 0x84;
    try expectEqual(@as(u32, 0), nv.dp.trainCmd(&.of(caps, 810_000)) & (1 << 10));
    caps[2] = 0xa4;
    try expectEqual(@as(u32, 1 << 10), nv.dp.trainCmd(&.of(caps, 810_000)) & (1 << 10));
    caps[3] = 0x80;
    try expectEqual(@as(u32, 0), nv.dp.trainCmd(&.of(caps, 810_000)) & (1 << 10));
}

test "nvidia disp: DisplayPort: a monitor switched off and on, or whose link drops, shows its picture again without a mode set" {
    const f = try Fix.init();
    defer f.deinit();
    try f.d.start();
    _ = f.dm.plug(DP, true, &edids.dvi_1080p);
    _ = try f.d.poll();
    _ = f.d.takeChanged();
    try f.d.detect(DP);
    const a = try f.surface(1920, 1080, 0x0055_66);
    try f.d.modeSet(0, DP, MODE_1080P, a.s);
    f.vblank();
    _ = try f.d.poll();
    try expect(f.dm.sinkLit(DP));
    const sets = f.d.stats.mode_sets;
    const updates = f.dm.core_updates;

    // Switched off and on: unplugged and plugged, its link gone.
    _ = f.dm.powerCycle(DP);
    try expect(!f.dm.sinkLit(DP));
    var trainings = dpOut(f).dp.trainings;
    _ = try f.d.poll();
    try expect(f.dm.sinkLit(DP));
    try expectEqual(trainings + 1, dpOut(f).dp.trainings);
    try expectEqual(@as(u32, 1), f.d.stats.retrains);
    // The output is told of as changed, as for any plug.
    try expectEqual(@as(u32, 1 << DP), f.d.takeChanged());
    try expectEqual(@as(?u32, 0x0055_66), f.dm.pixel(0, 10, 10));

    // The sink's interrupt with the link down.
    _ = f.dm.dropLink(DP);
    try expect(!f.dm.sinkLit(DP));
    _ = try f.d.poll();
    try expect(f.dm.sinkLit(DP));
    try expectEqual(@as(u32, 1), f.d.stats.dp_irqs);
    try expectEqual(@as(u32, 2), f.d.stats.retrains);
    try expectEqual(@as(u32, 0), f.d.takeChanged());
    // An interrupt with the link holding: nothing trained.
    trainings = dpOut(f).dp.trainings;
    _ = f.dm.irq(DP);
    _ = try f.d.poll();
    try expectEqual(trainings, dpOut(f).dp.trainings);
    try expectEqual(@as(u32, 2), f.d.stats.retrains);

    // The link no longer trains as it was (a worse cable): a lower rate
    // that carries the mode, its stream set up again.
    dpOut(f).sink.train_max_bw = 0x0a;
    _ = f.dm.dropLink(DP);
    _ = try f.d.poll();
    try expect(f.dm.sinkLit(DP));
    try expectEqual(@as(u32, 0x0a), dpOut(f).dp.bw);
    try expectEqual(@as(u32, 270_000), f.d.output(DP).link.?.rate);
    try expectEqual(@as(u32, 0), dpOut(f).dp.stream.?.head);
    try expectEqual(@as(u32, 0), f.d.takeChanged());

    // Nothing trains: the output marked changed, the head left as it is;
    // at the next interrupt, with a link that trains again, it is back.
    dpOut(f).sink.train_max_bw = 0;
    _ = f.dm.dropLink(DP);
    _ = try f.d.poll();
    try expect(!f.dm.sinkLit(DP));
    try expectEqual(@as(u32, 1 << DP), f.d.takeChanged());
    try expect(f.d.heads[0].active and f.d.output(DP).sor != null);
    dpOut(f).sink.train_max_bw = null;
    _ = f.dm.irq(DP);
    _ = try f.d.poll();
    try expect(f.dm.sinkLit(DP));
    try expectEqual(@as(u32, 0), f.d.takeChanged());

    // The sink gone from AUX at an interrupt: changed, nothing else.
    dpOut(f).sink.aux_dead = true;
    _ = f.dm.irq(DP);
    _ = try f.d.poll();
    try expectEqual(@as(u32, 1 << DP), f.d.takeChanged());
    dpOut(f).sink.aux_dead = false;

    // None of it was a mode set, and the picture is the same.
    try expectEqual(sets, f.d.stats.mode_sets);
    try expectEqual(updates, f.dm.core_updates);
    try expectEqual(@as(?u32, 0x0055_66), f.dm.pixel(0, 10, 10));
    try t.clean(f.m());
    try f.end();
}

// The numbers and layouts on the wire, written out here from the
// references and not taken from the driver: GSP-RM's controls and their
// parameters as nouveau's `rm/r535/nvrm/disp.h` and `rm/r570/nvrm/disp.h`
// have them, the channels' methods as `include/nvhw/class/clca7d.h`,
// `clca7e.h`, `clc37e.h` and `clc37b.h`, the DPCD and AUX numbers as the
// DisplayPort standard's (Linux's `drm_dp.h`).

fn le32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}

fn le64(b: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, b[off..][0..8], .little);
}

test "nvidia disp: GSP-RM's display controls and events by number, as r570's headers have them" {
    try expectEqual(@as(u32, 0x2080_0a01), dsp.NV2080_CTRL_CMD_INTERNAL_DISPLAY_GET_STATIC_INFO);
    try expectEqual(@as(u32, 0x2080_0a49), dsp.NV2080_CTRL_CMD_INTERNAL_DISPLAY_WRITE_INST_MEM);
    try expectEqual(@as(u32, 0x2080_0a58), dsp.NV2080_CTRL_CMD_INTERNAL_DISPLAY_CHANNEL_PUSHBUFFER);
    try expectEqual(@as(u32, 0x2080_0ac6), dsp.NV2080_CTRL_CMD_INTERNAL_INIT_BRIGHTC_STATE_LOAD);
    try expectEqual(@as(u32, 0x73_0102), dsp.NV0073_CTRL_CMD_SYSTEM_GET_NUM_HEADS);
    // r570's numbers where r535's differ (0x730120, 0x730122).
    try expectEqual(@as(u32, 0x73_0107), dsp.NV0073_CTRL_CMD_SYSTEM_GET_SUPPORTED);
    try expectEqual(@as(u32, 0x73_0108), dsp.NV0073_CTRL_CMD_SYSTEM_GET_CONNECT_STATE);
    try expectEqual(@as(u32, 0x73_0245), dsp.NV0073_CTRL_CMD_SPECIFIC_GET_EDID_V2);
    try expectEqual(@as(u32, 0x73_0250), dsp.NV0073_CTRL_CMD_SPECIFIC_GET_CONNECTOR_DATA);
    try expectEqual(@as(u32, 0x73_0287), dsp.NV0073_CTRL_CMD_SPECIFIC_GET_ALL_HEAD_MASK);
    try expectEqual(@as(u32, 0x73_028b), dsp.NV0073_CTRL_CMD_SPECIFIC_OR_GET_INFO);
    try expectEqual(@as(u32, 0x73_1152), dsp.NV0073_CTRL_CMD_DFP_ASSIGN_SOR);
    try expectEqual(@as(u32, 0x73_1365), dsp.NV0073_CTRL_CMD_DP_SET_MANUAL_DISPLAYPORT);
    try expectEqual(@as(u32, 0x73_1341), nv.dp.NV0073_CTRL_CMD_DP_AUXCH_CTRL);
    try expectEqual(@as(u32, 0x73_1343), nv.dp.NV0073_CTRL_CMD_DP_CTRL);
    try expectEqual(@as(u32, 0x73_1346), nv.dp.NV0073_CTRL_CMD_DP_SET_LANE_DATA);
    try expectEqual(@as(u32, 0x73_1362), nv.dp.NV0073_CTRL_CMD_DP_CONFIG_STREAM);
    try expectEqual(@as(u32, 0x73_1369), nv.dp.NV0073_CTRL_CMD_DP_GET_CAPS);
    try expectEqual(@as(u32, 1), dsp.NV2080_NOTIFIERS_HOTPLUG);
    try expectEqual(@as(u32, 7), dsp.NV2080_NOTIFIERS_DP_IRQ);
    try expectEqual(@as(u32, 0x0073), dsp.NV04_DISPLAY_COMMON);
    try expectEqual(@as(u32, 0xca70), evo.GB202_DISP);
    try expectEqual(@as(u32, 0xca7b), evo.GB202_DISP_WINDOW_IMM_CHANNEL_DMA);
    try expectEqual(@as(u32, 0xca7d), evo.GB202_DISP_CORE_CHANNEL_DMA);
    try expectEqual(@as(u32, 0xca7e), evo.GB202_DISP_WINDOW_CHANNEL_DMA);
    // `ADDR_FBMEM`, `PHYS_NVM` of `PBTARGETAPERTURE`, the SOR's types.
    try expectEqual(@as(u32, 2), dsp.ADDR_FBMEM);
    try expectEqual(@as(u32, 1), dsp.PB_TARGET_PHYS_NVM);
    try expectEqual(@as(u32, 2), dsp.OR_TYPE_SOR);
    try expectEqual(@as(u32, 1), dsp.OR_PROTOCOL_SOR_SINGLE_TMDS_A);
    try expectEqual(@as(u32, 2), dsp.OR_PROTOCOL_SOR_SINGLE_TMDS_B);
    try expectEqual(@as(u32, 5), dsp.OR_PROTOCOL_SOR_DUAL_TMDS);
    try expectEqual(@as(u32, 8), dsp.OR_PROTOCOL_SOR_DP_A);
    try expectEqual(@as(u32, 9), dsp.OR_PROTOCOL_SOR_DP_B);
}

test "nvidia disp: the display controls' parameters byte for byte, each field where the headers put it" {
    // NV2080_CTRL_INTERNAL_DISPLAY_WRITE_INST_MEM_PARAMS: u64, u64, u32, u32.
    {
        const p: dsp.WriteInstMem = .{ .addr = 0x1122_3344_5566_7788, .size = 0x99aa_bbcc_ddee_ff00, .addr_space = 0x0102_0304, .cpu_cache_attr = 0x0506_0708 };
        const b = std.mem.asBytes(&p);
        try expectEqual(@as(usize, 24), b.len);
        try expectEqual(@as(u64, 0x1122_3344_5566_7788), le64(b, 0));
        try expectEqual(@as(u64, 0x99aa_bbcc_ddee_ff00), le64(b, 8));
        try expectEqual(@as(u32, 0x0102_0304), le32(b, 16));
        try expectEqual(@as(u32, 0x0506_0708), le32(b, 20));
    }
    // NV2080_CTRL_INTERNAL_DISPLAY_CHANNEL_PUSHBUFFER_PARAMS (570): u32,
    // (pad), u64, u64, u32 x3, bool, (pad), u32 x3.
    {
        const p: dsp.ChannelPushbuffer = .{ .addr_space = 0xa1, .physical_addr = 0x1122_3344_5566_7788, .limit = 0xfff, .cache_snoop = 0xa2, .hclass = 0xca7e, .channel_instance = 6, .valid = 1, .pb_target_aperture = 0xa3, .channel_pb_size = 0xa4, .sub_device_id = 0xa5 };
        const b = std.mem.asBytes(&p);
        try expectEqual(@as(usize, 56), b.len);
        try expectEqual(@as(u32, 0xa1), le32(b, 0));
        try expectEqual(@as(u64, 0x1122_3344_5566_7788), le64(b, 8));
        try expectEqual(@as(u64, 0xfff), le64(b, 16));
        try expectEqual(@as(u32, 0xa2), le32(b, 24));
        try expectEqual(@as(u32, 0xca7e), le32(b, 28));
        try expectEqual(@as(u32, 6), le32(b, 32));
        try expectEqual(@as(u8, 1), b[36]);
        try expectEqual(@as(u32, 0xa3), le32(b, 40));
        try expectEqual(@as(u32, 0xa4), le32(b, 44));
        try expectEqual(@as(u32, 0xa5), le32(b, 48));
    }
    // NV50VAIO_CHANNELDMA_ALLOCATION_PARAMETERS (570): u32, handle,
    // handle, u32, pointer (u64), u32 x3.
    {
        const p: dsp.ChannelDmaParams = .{ .channel_instance = 0xb1, .h_object_buffer = 0xb2, .h_object_notify = 0xb3, .offset = 0xb4, .p_control = 0x1122_3344_5566_7788, .flags = 0xb5, .channel_pb_size = 0xb6, .sub_device_id = 0xb7 };
        const b = std.mem.asBytes(&p);
        try expectEqual(@as(usize, 40), b.len);
        try expectEqual(@as(u32, 0xb1), le32(b, 0));
        try expectEqual(@as(u32, 0xb2), le32(b, 4));
        try expectEqual(@as(u32, 0xb3), le32(b, 8));
        try expectEqual(@as(u32, 0xb4), le32(b, 12));
        try expectEqual(@as(u64, 0x1122_3344_5566_7788), le64(b, 16));
        try expectEqual(@as(u32, 0xb5), le32(b, 24));
        try expectEqual(@as(u32, 0xb6), le32(b, 28));
        try expectEqual(@as(u32, 0xb7), le32(b, 32));
    }
    // NV2080_CTRL_INTERNAL_DISPLAY_GET_STATIC_INFO_PARAMS: u32, u32, bool,
    // (pad), u32 x4, bool, bool, (pad), u32.
    {
        const p: dsp.StaticInfo = .{ .fe_hw_sys_cap = 1, .window_present_mask = 0xff, .fb_remapper_enabled = 1, .num_heads = 4, .i2c_port = 5, .internal_disp_active_mask = 6, .embedded_display_port_mask = 7, .external_mux_supported = 1, .internal_mux_supported = 1, .num_disp_channels = 17 };
        const b = std.mem.asBytes(&p);
        try expectEqual(@as(usize, 36), b.len);
        try expectEqual(@as(u32, 0xff), le32(b, 4));
        try expectEqual(@as(u8, 1), b[8]);
        try expectEqual(@as(u32, 4), le32(b, 12));
        try expectEqual(@as(u32, 7), le32(b, 24));
        try expectEqual(@as(u8, 1), b[28]);
        try expectEqual(@as(u8, 1), b[29]);
        try expectEqual(@as(u32, 17), le32(b, 32));
    }
    // NV0073_CTRL_SYSTEM_GET_CONNECT_STATE_PARAMS: sub, flags, mask, retry.
    {
        const p: dsp.ConnectState = .{ .flags = 0xc1, .display_mask = 0xc2, .retry_time_ms = 0xc3 };
        const b = std.mem.asBytes(&p);
        try expectEqual(@as(usize, 16), b.len);
        try expectEqual(@as(u32, 0xc1), le32(b, 4));
        try expectEqual(@as(u32, 0xc2), le32(b, 8));
        try expectEqual(@as(u32, 0xc3), le32(b, 12));
    }
    // NV0073_CTRL_SYSTEM_GET_SUPPORTED_PARAMS, ..._GET_NUM_HEADS_PARAMS,
    // NV0073_CTRL_SPECIFIC_GET_ALL_HEAD_MASK_PARAMS.
    {
        const s: dsp.Supported = .{ .display_mask = 0xd1, .display_mask_ddc = 0xd2 };
        try expectEqual(@as(u32, 0xd1), le32(std.mem.asBytes(&s), 4));
        try expectEqual(@as(u32, 0xd2), le32(std.mem.asBytes(&s), 8));
        const n: dsp.NumHeads = .{ .flags = 0xd3, .num_heads = 0xd4 };
        try expectEqual(@as(u32, 0xd3), le32(std.mem.asBytes(&n), 4));
        try expectEqual(@as(u32, 0xd4), le32(std.mem.asBytes(&n), 8));
        const hm: dsp.AllHeadMask = .{ .head_mask = 0xd5 };
        try expectEqual(@as(u32, 0xd5), le32(std.mem.asBytes(&hm), 4));
    }
    // NV0073_CTRL_SPECIFIC_OR_GET_INFO_PARAMS: ten u32, u64, two bools.
    {
        const p: dsp.OrInfo = .{ .display_id = 0xe1, .index = 0xe2, .type = 0xe3, .protocol = 0xe4, .location = 0xe5, .dcb_index = 0xe6, .vbios_address = 0x1122_3344_5566_7788, .is_lit_by_vbios = 1, .is_disp_dynamic = 1 };
        const b = std.mem.asBytes(&p);
        try expectEqual(@as(usize, 56), b.len);
        try expectEqual(@as(u32, 0xe1), le32(b, 4));
        try expectEqual(@as(u32, 0xe2), le32(b, 8));
        try expectEqual(@as(u32, 0xe3), le32(b, 12));
        try expectEqual(@as(u32, 0xe4), le32(b, 16));
        try expectEqual(@as(u32, 0xe5), le32(b, 28));
        try expectEqual(@as(u32, 0xe6), le32(b, 36));
        try expectEqual(@as(u64, 0x1122_3344_5566_7788), le64(b, 40));
        try expectEqual(@as(u8, 1), b[48]);
        try expectEqual(@as(u8, 1), b[49]);
    }
    // NV0073_CTRL_SPECIFIC_GET_CONNECTOR_DATA_PARAMS: five u32, four
    // connectors of three u32, platform.
    {
        var p: dsp.ConnectorData = .{ .display_id = 0xf1, .count = 2, .platform = 0xf4 };
        p.data[0] = .{ .index = 0xf2, .type = 0x61, .location = 0xf3 };
        p.data[3].location = 0xf5;
        const b = std.mem.asBytes(&p);
        try expectEqual(@as(usize, 72), b.len);
        try expectEqual(@as(u32, 0xf1), le32(b, 4));
        try expectEqual(@as(u32, 2), le32(b, 16));
        try expectEqual(@as(u32, 0xf2), le32(b, 20));
        try expectEqual(@as(u32, 0x61), le32(b, 24));
        try expectEqual(@as(u32, 0xf3), le32(b, 28));
        try expectEqual(@as(u32, 0xf5), le32(b, 64));
        try expectEqual(@as(u32, 0xf4), le32(b, 68));
    }
    // NV0073_CTRL_DFP_ASSIGN_SOR_PARAMS: sub, id, u8, (pad), slave, link
    // config, bool, (pad), four u32, four of two u32, u8, (pad), flags.
    {
        var p: dsp.AssignSor = .{ .display_id = 0x10, .sor_exclude_mask = 0x0a, .slave_display_id = 0x71, .force_sublink_config = 0x72, .is_2head_1or = 1, .reserved_sor_mask = 0x0c, .flags = 0x73 };
        p.sor_assign_list[0] = 0x78;
        p.sor_assign_list[3] = 0x74;
        p.sor_assign_list_with_tag[0] = .{ .display_mask = 0x75, .sor_type = 0x76 };
        p.sor_assign_list_with_tag[3].sor_type = 0x77;
        const b = std.mem.asBytes(&p);
        try expectEqual(@as(usize, 80), b.len);
        try expectEqual(@as(u32, 0x10), le32(b, 4));
        try expectEqual(@as(u8, 0x0a), b[8]);
        try expectEqual(@as(u32, 0x71), le32(b, 12));
        try expectEqual(@as(u32, 0x72), le32(b, 16));
        try expectEqual(@as(u8, 1), b[20]);
        try expectEqual(@as(u32, 0x78), le32(b, 24));
        try expectEqual(@as(u32, 0x74), le32(b, 36));
        try expectEqual(@as(u32, 0x75), le32(b, 40));
        try expectEqual(@as(u32, 0x76), le32(b, 44));
        try expectEqual(@as(u32, 0x77), le32(b, 68));
        try expectEqual(@as(u8, 0x0c), b[72]);
        try expectEqual(@as(u32, 0x73), le32(b, 76));
    }
    // NV0073_CTRL_SPECIFIC_GET_EDID_V2_PARAMS: sub, id, size, flags, 2048 bytes.
    {
        var p: dsp.EdidV2 = .{ .display_id = 0x20, .buffer_size = 0x800, .flags = 0x81 };
        p.edid[0] = 0x82;
        p.edid[2047] = 0x83;
        const b = std.mem.asBytes(&p);
        try expectEqual(@as(usize, 2064), b.len);
        try expectEqual(@as(u32, 0x20), le32(b, 4));
        try expectEqual(@as(u32, 0x800), le32(b, 8));
        try expectEqual(@as(u32, 0x81), le32(b, 12));
        try expectEqual(@as(u8, 0x82), b[16]);
        try expectEqual(@as(u8, 0x83), b[2063]);
    }
    // Nv2080HotplugNotification and Nv2080DpIrqNotification.
    {
        const h: dsp.HotplugNotification = .{ .plug_display_mask = 0x91, .unplug_display_mask = 0x92 };
        try expect(std.mem.eql(u8, &.{ 0x91, 0, 0, 0, 0x92, 0, 0, 0 }, std.mem.asBytes(&h)));
        const i: dsp.DpIrqNotification = .{ .display_id = 0x0000_0100 };
        try expect(std.mem.eql(u8, &.{ 0, 1, 0, 0 }, std.mem.asBytes(&i)));
    }
}

test "nvidia dp: the DisplayPort controls' parameters byte for byte, and the fields of their commands" {
    // NV0073_CTRL_DP_AUXCH_CTRL_PARAMS: sub, id, bool, (pad), cmd, addr,
    // 16 bytes, size, reply type, retry time.
    {
        var p: nv.dp.AuxCtrl = .{ .display_id = 0x10, .addr_only = 1, .cmd = 0x09, .addr = 0x600, .size = 0x0f, .reply_type = 0x08, .retry_time_ms = 0x64 };
        p.data[0] = 0xd0;
        p.data[15] = 0xdf;
        const b = std.mem.asBytes(&p);
        try expectEqual(@as(usize, 48), b.len);
        try expectEqual(@as(u32, 0x10), le32(b, 4));
        try expectEqual(@as(u8, 1), b[8]);
        try expectEqual(@as(u32, 0x09), le32(b, 12));
        try expectEqual(@as(u32, 0x600), le32(b, 16));
        try expectEqual(@as(u8, 0xd0), b[20]);
        try expectEqual(@as(u8, 0xdf), b[35]);
        try expectEqual(@as(u32, 0x0f), le32(b, 36));
        try expectEqual(@as(u32, 0x08), le32(b, 40));
        try expectEqual(@as(u32, 0x64), le32(b, 44));
        try expectEqual(@as(usize, 16), nv.dp.AUX_MAX);
    }
    // Its command: the type 3:3 (AUX 1, I2C 0), I2C's "middle of
    // transaction" 2:2, the request 1:0 (write 0, read 1).
    try expectEqual(@as(u32, 0x8), nv.dp.AUX_TYPE_AUX);
    try expectEqual(@as(u32, 0x4), nv.dp.AUX_I2C_MOT);
    try expectEqual(@as(u32, 0), nv.dp.AUX_REQ_WRITE);
    try expectEqual(@as(u32, 1), nv.dp.AUX_REQ_READ);
    // The sink's replies: native ACK 0, defer 2; I2C defer 8.
    try expectEqual(@as(u32, 0), nv.dp.AUX_REPLY_ACK);
    try expectEqual(@as(u32, 2), nv.dp.AUX_REPLY_DEFER);
    try expectEqual(@as(u32, 8), nv.dp.AUX_REPLY_I2C_DEFER);
    // NV0073_CTRL_DP_CTRL_PARAMS: seven u32.
    {
        const p: nv.dp.DpCtrl = .{ .display_id = 0x10, .cmd = 0xa1, .data = 0xa2, .err = 0xa3, .retry_time_ms = 0xa4, .eight_lane_dpcd_base_addr = 0xa5 };
        const b = std.mem.asBytes(&p);
        try expectEqual(@as(usize, 28), b.len);
        try expectEqual(@as(u32, 0x10), le32(b, 4));
        try expectEqual(@as(u32, 0xa1), le32(b, 8));
        try expectEqual(@as(u32, 0xa2), le32(b, 12));
        try expectEqual(@as(u32, 0xa3), le32(b, 16));
        try expectEqual(@as(u32, 0xa4), le32(b, 20));
        try expectEqual(@as(u32, 0xa5), le32(b, 24));
    }
    // NV0073_CTRL_DP_CMD_*: lanes 0:0, rate 1:1, MST 4:4, enhanced
    // framing 7:7, the grant to adjust 10:10, the repeaters 13:13.
    try expectEqual(@as(u32, 1 << 0), nv.dp.CMD_SET_LANE_COUNT);
    try expectEqual(@as(u32, 1 << 1), nv.dp.CMD_SET_LINK_BW);
    try expectEqual(@as(u32, 1 << 4), nv.dp.CMD_SET_FORMAT_MODE_MST);
    try expectEqual(@as(u32, 1 << 7), nv.dp.CMD_SET_ENHANCED_FRAMING);
    try expectEqual(@as(u32, 1 << 10), nv.dp.CMD_POST_LT_ADJ_REQ_GRANTED);
    try expectEqual(@as(u32, 1 << 13), nv.dp.CMD_TRAIN_PHY_REPEATER);
    // NV0073_CTRL_DP_DATA_*: lanes 4:0, the rate 15:8 (8.1 Gb/s is 0x1e).
    try expectEqual(@as(u32, 0x1e04), nv.dp.ctrlData(4, 0x1e));
    try expectEqual(@as(u32, 0x0600), nv.dp.ctrlData(0, 0x06));
    // NV0073_CTRL_DP_LANE_DATA_PARAMS: sub, id, lanes, eight u32;
    // pre-emphasis 1:0, drive current 3:2.
    {
        var p: nv.dp.LaneData = .{ .display_id = 0x10, .num_lanes = 4 };
        p.data[0] = nv.dp.laneData(3, 1);
        p.data[7] = 0xb1;
        const b = std.mem.asBytes(&p);
        try expectEqual(@as(usize, 44), b.len);
        try expectEqual(@as(u32, 0x10), le32(b, 4));
        try expectEqual(@as(u32, 4), le32(b, 8));
        try expectEqual(@as(u32, 0x7), le32(b, 12));
        try expectEqual(@as(u32, 0xb1), le32(b, 40));
    }
    // NV0073_CTRL_CMD_DP_CONFIG_STREAM_PARAMS (570): four u32, two bools,
    // (pad), four u32, bool, (pad), MST {four u32, bool, u32, bool},
    // SST {bool, u32, u32, bool}.
    {
        const p: nv.dp.ConfigStream = .{ .head = 0xc1, .sor_index = 0xc2, .dp_link = 0xc3, .enable_override = 1, .mst = 1, .single_head_multistream_mode = 0xc4, .hblank_sym = 0xc5, .vblank_sym = 0xc6, .color_format = 0xc7, .enable_two_head_one_or = 1, .mst_params = .{ .slot_start = 0xc8, .pbn = 0xc9, .send_act = 1, .single_head_mst_pipeline = 0xca, .enable_audio_over_right_panel = 1 }, .sst = .{ .enhanced_framing = 1, .tu_size = 0x40, .water_mark = 0xcb, .enable_audio_over_right_panel = 1 } };
        const b = std.mem.asBytes(&p);
        try expectEqual(@as(usize, 84), b.len);
        try expectEqual(@as(u32, 0xc1), le32(b, 4));
        try expectEqual(@as(u32, 0xc2), le32(b, 8));
        try expectEqual(@as(u32, 0xc3), le32(b, 12));
        try expectEqual(@as(u8, 1), b[16]);
        try expectEqual(@as(u8, 1), b[17]);
        try expectEqual(@as(u32, 0xc4), le32(b, 20));
        try expectEqual(@as(u32, 0xc5), le32(b, 24));
        try expectEqual(@as(u32, 0xc6), le32(b, 28));
        try expectEqual(@as(u32, 0xc7), le32(b, 32));
        try expectEqual(@as(u8, 1), b[36]);
        try expectEqual(@as(u32, 0xc8), le32(b, 40));
        try expectEqual(@as(u32, 0xc9), le32(b, 48));
        try expectEqual(@as(u8, 1), b[56]);
        try expectEqual(@as(u32, 0xca), le32(b, 60));
        try expectEqual(@as(u8, 1), b[64]);
        try expectEqual(@as(u8, 1), b[68]);
        try expectEqual(@as(u32, 0x40), le32(b, 72));
        try expectEqual(@as(u32, 0xcb), le32(b, 76));
        try expectEqual(@as(u8, 1), b[80]);
    }
    // NV0073_CTRL_CMD_DP_GET_CAPS_PARAMS (570): six u32, ten bools,
    // (pad), the DSC capabilities {bool, (pad), six u32}.
    {
        const p: nv.dp.GetCaps = .{ .sor_index = 0xd1, .max_link_rate = 4, .dp_versions_supported = 0xd2, .uhbr_supported_by_gpu = 0xd3, .min_pclk_for_compressed = 0xd4, .multistream_supported = 1, .increased_watermark_limits = 1, .support_dp_down_spread = 1, .dsc = .{ .dsc_supported = 1, .encoder_color_format_mask = 0xd5, .line_buffer_bit_depth = 0xd6 } };
        const b = std.mem.asBytes(&p);
        try expectEqual(@as(usize, 64), b.len);
        try expectEqual(@as(u32, 0xd1), le32(b, 4));
        try expectEqual(@as(u32, 4), le32(b, 8));
        try expectEqual(@as(u32, 0xd4), le32(b, 20));
        try expectEqual(@as(u8, 1), b[24]);
        try expectEqual(@as(u8, 1), b[26]);
        try expectEqual(@as(u8, 1), b[33]);
        try expectEqual(@as(u8, 1), b[36]);
        try expectEqual(@as(u32, 0xd5), le32(b, 40));
        try expectEqual(@as(u32, 0xd6), le32(b, 60));
        // `MAX_LINK_RATE` 2:0: 1.62, 2.7, 5.4 and 8.1 Gb/s are 1 to 4.
        try expectEqual(@as(u32, 162_000), nv.dp.capsRateKhz(1));
        try expectEqual(@as(u32, 270_000), nv.dp.capsRateKhz(2));
        try expectEqual(@as(u32, 540_000), nv.dp.capsRateKhz(3));
        try expectEqual(@as(u32, 810_000), nv.dp.capsRateKhz(4));
    }
}

test "nvidia dp: the DPCD's addresses and bits, and a link's status read as the DRM core reads it" {
    try expectEqual(@as(u32, 0x000), nv.dp.DPCD_REV);
    try expectEqual(@as(u32, 0x001), nv.dp.DPCD_MAX_LINK_RATE);
    try expectEqual(@as(u32, 0x002), nv.dp.DPCD_MAX_LANE_COUNT);
    try expectEqual(@as(u32, 0x003), nv.dp.DPCD_MAX_DOWNSPREAD);
    try expectEqual(@as(u32, 0x00e), nv.dp.DPCD_TRAINING_AUX_RD_INTERVAL);
    try expectEqual(@as(u32, 0x101), nv.dp.DPCD_LANE_COUNT_SET);
    try expectEqual(@as(u32, 0x202), nv.dp.DPCD_LANE0_1_STATUS);
    try expectEqual(@as(u32, 0x600), nv.dp.DPCD_SET_POWER);
    try expectEqual(@as(u32, 0x2200), nv.dp.DPCD_EXT_REV);
    try expectEqual(@as(usize, 15), nv.dp.DPCD_CAPS);
    try expectEqual(@as(usize, 6), nv.dp.LINK_STATUS);
    try expectEqual(@as(u8, 0x1f), nv.dp.LANE_COUNT_MASK);
    try expectEqual(@as(u8, 0x20), nv.dp.POST_LT_ADJ_REQ_SUPPORTED);
    try expectEqual(@as(u8, 0x80), nv.dp.ENHANCED_FRAME_CAP);
    try expectEqual(@as(u8, 0x80), nv.dp.TPS4_SUPPORTED);
    try expectEqual(@as(u8, 0x80), nv.dp.EXTENDED_RECEIVER_CAP_PRESENT);
    try expectEqual(@as(u8, 0x20), nv.dp.POST_LT_ADJ_REQ_GRANTED);
    try expectEqual(@as(u8, 0x02), nv.dp.POST_LT_ADJ_REQ_IN_PROGRESS);
    try expectEqual(@as(u8, 0x01), nv.dp.INTERLANE_ALIGN_DONE);
    try expectEqual(@as(u8, 1), nv.dp.SET_POWER_D0);
    try expectEqual(@as(u8, 2), nv.dp.SET_POWER_D3);
    try expectEqual(@as(u32, 0x50), nv.dp.DDC_EDID);
    try expectEqual(@as(u32, 0x30), nv.dp.DDC_SEGMENT);
    // How often the DRM core tries: 32 native, 7 I2C, 500 us apart.
    try expectEqual(@as(u32, 32), nv.dp.AUX_NATIVE_TRIES);
    try expectEqual(@as(u32, 7), nv.dp.AUX_I2C_TRIES);
    try expectEqual(@as(u64, 500), nv.dp.AUX_RETRY_US);

    // Four lanes up: 0x77 0x77, aligned.
    try expect(nv.dp.channelEqOk(.{ 0x77, 0x77, 0x01, 0, 0, 0 }, 4));
    // Lane 3 without its symbol lock; lane 1 without equalization.
    try expect(!nv.dp.channelEqOk(.{ 0x77, 0x37, 0x01, 0, 0, 0 }, 4));
    try expect(!nv.dp.channelEqOk(.{ 0x57, 0x77, 0x01, 0, 0, 0 }, 4));
    // Not aligned.
    try expect(!nv.dp.channelEqOk(.{ 0x77, 0x77, 0x80, 0, 0, 0 }, 4));
    // Only the link's lanes count.
    try expect(nv.dp.channelEqOk(.{ 0x77, 0x00, 0x01, 0, 0, 0 }, 2));
    try expect(nv.dp.channelEqOk(.{ 0x07, 0x00, 0x01, 0, 0, 0 }, 1));
    try expect(!nv.dp.channelEqOk(.{ 0x07, 0x00, 0x01, 0, 0, 0 }, 2));
    // What a lane asks for: swing 1:0 and pre-emphasis 3:2 of its four
    // bits, lanes 0 and 1 in 0x206, 2 and 3 in 0x207.
    const st = [6]u8{ 0x77, 0x77, 0x03, 0, 0x9e, 0x41 };
    try expectEqual(@as(u32, 2), nv.dp.adjustRequest(st, 0).drive);
    try expectEqual(@as(u32, 3), nv.dp.adjustRequest(st, 0).pre_emphasis);
    try expectEqual(@as(u32, 1), nv.dp.adjustRequest(st, 1).drive);
    try expectEqual(@as(u32, 2), nv.dp.adjustRequest(st, 1).pre_emphasis);
    try expectEqual(@as(u32, 1), nv.dp.adjustRequest(st, 2).drive);
    try expectEqual(@as(u32, 0), nv.dp.adjustRequest(st, 2).pre_emphasis);
    try expectEqual(@as(u32, 0), nv.dp.adjustRequest(st, 3).drive);
    try expectEqual(@as(u32, 1), nv.dp.adjustRequest(st, 3).pre_emphasis);
    // The extended capabilities: used unless their revision is lower.
    var base: [15]u8 = @splat(0);
    var ext: [15]u8 = @splat(0);
    base[0] = 0x12;
    base[1] = 0x14;
    ext[0] = 0x14;
    ext[1] = 0x1e;
    try expectEqual(@as(u8, 0x1e), nv.dp.extendedCaps(base, ext)[1]);
    ext[0] = 0x11;
    try expectEqual(@as(u8, 0x14), nv.dp.extendedCaps(base, ext)[1]);
    try expect(!nv.dp.Sink.hasExtendedCaps(base));
    base[0x0e] = 0x80;
    try expect(nv.dp.Sink.hasExtendedCaps(base));
}

test "nvidia evo: the channels' methods by number, as the class headers have them" {
    const C = evo.Core;
    // clca7d.h.
    try expectEqual(@as(u32, 0x0200), C.UPDATE);
    try expectEqual(@as(u32, 0x020c), C.SET_NOTIFIER_CONTROL);
    try expectEqual(@as(u32, 0x0218), C.SET_INTERLOCK_FLAGS);
    try expectEqual(@as(u32, 0x021c), C.SET_WINDOW_INTERLOCK_FLAGS);
    try expectEqual(@as(u32, 0x0260), C.SET_SURFACE_ADDRESS_HI_NOTIFIER);
    try expectEqual(@as(u32, 0x0264), C.SET_SURFACE_ADDRESS_LO_NOTIFIER);
    try expectEqual(@as(u32, 0x0300 + 3 * 0x20), C.SOR_SET_CONTROL(3));
    try expectEqual(@as(u32, 0x1000 + 5 * 0x80), C.WINDOW_SET_CONTROL(5));
    try expectEqual(@as(u32, 0x1004 + 5 * 0x80), C.WINDOW_SET_WINDOW_FORMAT_USAGE_BOUNDS(5));
    try expectEqual(@as(u32, 0x1010 + 5 * 0x80), C.WINDOW_SET_WINDOW_USAGE_BOUNDS(5));
    try expectEqual(@as(u32, 0x1014 + 5 * 0x80), C.WINDOW_SET_PHYSICAL(5));
    const h = 2;
    const base = 0x800 * h;
    try expectEqual(@as(u32, 0x2000 + base), C.HEAD_SET_PROCAMP(h));
    try expectEqual(@as(u32, 0x2004 + base), C.HEAD_SET_CONTROL_OUTPUT_RESOURCE(h));
    try expectEqual(@as(u32, 0x2008 + base), C.HEAD_SET_CONTROL(h));
    try expectEqual(@as(u32, 0x200c + base), C.HEAD_SET_PIXEL_CLOCK_FREQUENCY(h));
    try expectEqual(@as(u32, 0x2018 + base), C.HEAD_SET_DITHER_CONTROL(h));
    try expectEqual(@as(u32, 0x2020 + base), C.HEAD_SET_DISPLAY_ID(h));
    try expectEqual(@as(u32, 0x2028 + base), C.HEAD_SET_PIXEL_CLOCK_FREQUENCY_MAX(h));
    try expectEqual(@as(u32, 0x2030 + base), C.HEAD_SET_HEAD_USAGE_BOUNDS(h));
    try expectEqual(@as(u32, 0x204c + base), C.HEAD_SET_VIEWPORT_SIZE_IN(h));
    try expectEqual(@as(u32, 0x2058 + base), C.HEAD_SET_VIEWPORT_SIZE_OUT(h));
    try expectEqual(@as(u32, 0x2060 + base), C.HEAD_SET_TILE_MASK(h));
    try expectEqual(@as(u32, 0x2064 + base), C.HEAD_SET_RASTER_SIZE(h));
    try expectEqual(@as(u32, 0x2068 + base), C.HEAD_SET_RASTER_SYNC_END(h));
    try expectEqual(@as(u32, 0x206c + base), C.HEAD_SET_RASTER_BLANK_END(h));
    try expectEqual(@as(u32, 0x2070 + base), C.HEAD_SET_RASTER_BLANK_START(h));
    try expectEqual(@as(u32, 0x20c0 + base), C.HEAD_SET_PIXEL_CLOCK_FREQUENCY_HI(h));
    try expectEqual(@as(u32, 0x2158 + base), C.HEAD_SET_SURFACE_ADDRESS_HI_OLUT(h));
    try expectEqual(@as(u32, 0x215c + base), C.HEAD_SET_SURFACE_ADDRESS_LO_OLUT(h));
    try expectEqual(@as(u32, 0x2280 + base), C.HEAD_SET_OLUT_CONTROL(h));
    try expectEqual(@as(u32, 0x2284 + base), C.HEAD_SET_OLUT_FP_NORM_SCALE(h));
    try expectEqual(@as(u32, 0x6000 + 3 * 0x200), C.TILE_SET_TILE_SIZE(3));
    // clca7e.h, and clc37e.h for what the newer class keeps.
    const W = evo.Window;
    try expectEqual(@as(u32, 0x0200), W.UPDATE);
    try expectEqual(@as(u32, 0x0220), W.SET_NOTIFIER_CONTROL);
    try expectEqual(@as(u32, 0x0224), W.SET_SIZE);
    try expectEqual(@as(u32, 0x0228), W.SET_STORAGE);
    try expectEqual(@as(u32, 0x022c), W.SET_PARAMS);
    try expectEqual(@as(u32, 0x0230), W.SET_PLANAR_STORAGE);
    try expectEqual(@as(u32, 0x0290), W.SET_POINT_IN);
    try expectEqual(@as(u32, 0x0298), W.SET_SIZE_IN);
    try expectEqual(@as(u32, 0x02a4), W.SET_SIZE_OUT);
    try expectEqual(@as(u32, 0x02ec), W.SET_COMPOSITION_CONTROL);
    try expectEqual(@as(u32, 0x02f0), W.SET_COMPOSITION_CONSTANT_ALPHA);
    try expectEqual(@as(u32, 0x02f4), W.SET_COMPOSITION_FACTOR_SELECT);
    try expectEqual(@as(u32, 0x0308), W.SET_PRESENT_CONTROL);
    try expectEqual(@as(u32, 0x0370), W.SET_INTERLOCK_FLAGS);
    try expectEqual(@as(u32, 0x0374), W.SET_WINDOW_INTERLOCK_FLAGS);
    try expectEqual(@as(u32, 0x0440), W.SET_ILUT_CONTROL);
    try expectEqual(@as(u32, 0x0650), W.SET_SURFACE_ADDRESS_HI_NOTIFIER);
    try expectEqual(@as(u32, 0x0654), W.SET_SURFACE_ADDRESS_LO_NOTIFIER);
    try expectEqual(@as(u32, 0x0658), W.SET_SURFACE_ADDRESS_HI_ISO);
    try expectEqual(@as(u32, 0x0670), W.SET_SURFACE_ADDRESS_LO_ISO);
    try expectEqual(@as(u32, 0x0688), W.SET_SURFACE_ADDRESS_HI_ILUT);
    try expectEqual(@as(u32, 0x068c), W.SET_SURFACE_ADDRESS_LO_ILUT);
    // clc37b.h: the immediate channel; its update with the window's is 1:1.
    try expectEqual(@as(u32, 0x0200), evo.Wimm.UPDATE);
    try expectEqual(@as(u32, 0x0208), evo.Wimm.SET_POINT_OUT);
    try expectEqual(@as(u32, 1 << 1), evo.Wimm.UPDATE_INTERLOCK_WITH_WINDOW & (1 << 1));
    // The notifier (clc37d.h's `NV_DISP_NOTIFIER`): 16 bytes, its status
    // in the first word's top two bits (not begun 0, begun 1, finished 2).
    try expectEqual(@as(u32, 16), evo.NOTIFIER_SIZE);
    try expectEqual(@as(u32, 0), evo.notifierStatus(0x3fff_ffff));
    try expectEqual(@as(u32, 1), evo.notifierStatus(0x4000_0000));
    try expectEqual(@as(u32, 2), evo.notifierStatus(0x8000_0000));
    // A push buffer's method header: the count in 27:18, the method in
    // 15:2. The raster's four words of head 0 behind one header.
    try expectEqual(@as(u32, 0x0010_2064), evo.header(C.HEAD_SET_RASTER_SIZE(0), 4));
    try expectEqual(@as(u32, 0x0004_0200), evo.header(C.UPDATE, 1));
    // A jump to the buffer's start: opcode 1 in 31:29.
    try expectEqual(@as(u32, 0x2000_0000), evo.jump(0));
}
