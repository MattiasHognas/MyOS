//! The GB20x's display over GSP-RM: its objects made, its outputs found,
//! their EDIDs read, a head set to a mode with a linear surface, page
//! flips and when each was shown, hot-plugs, and all of it let go of at
//! the driver's end. Written against a bus (`nvidia_io.zig`), GSP-RM's
//! object layer (`nvidia_rm.zig`) and the card's VRAM as the display
//! needs it (`nvidia_vram.zig`); tested against the card's model
//! (`tests/host/nvidia_disp_model.zig`).
//!
//! Written from nouveau's GSP-RM display (`rm/r535/disp.c`,
//! `rm/r570/disp.c`, with their parameter structures as NVIDIA's
//! open-gpu-kernel-modules has them at 570.144: `ctrl0073*.h`,
//! `ctrl2080internal.h`, `cl0073.h`, `clca70.h`, `nv50vaio` channel
//! parameters; sizes and offsets checked at compile time), and from
//! nouveau's `dispnv50` for what goes into the channels
//! (`nvidia_evo.zig`).
//!
//! The objects, under a client of the display's own (nouveau's
//! `r535_disp_oneinit` and `r535_disp_init`):
//!
//! 1. 64 KiB of VRAM for the display's instance memory, told to GSP-RM
//!    (`INTERNAL_DISPLAY_WRITE_INST_MEM`). Nothing is put in it: the
//!    GB20x's window and core channels name their surfaces and notifiers
//!    by address, not by context DMA objects, so no hash table is made.
//! 2. `NV04_DISPLAY_COMMON`, whose controls say what the display has:
//!    the heads (`SYSTEM_GET_NUM_HEADS`, `SPECIFIC_GET_ALL_HEAD_MASK`),
//!    the windows (`INTERNAL_DISPLAY_GET_STATIC_INFO`), the outputs
//!    (`SYSTEM_GET_SUPPORTED`, each one's `SPECIFIC_OR_GET_INFO` and
//!    `SPECIFIC_GET_CONNECTOR_DATA`), DisplayPort left to the driver
//!    (`DP_SET_MANUAL_DISPLAYPORT`).
//! 3. An event for hot-plugs (`NV2080_NOTIFIERS_HOTPLUG`) and one for a
//!    DisplayPort sink's interrupt (`NV2080_NOTIFIERS_DP_IRQ`).
//! 4. `GB202_DISP`, under which the channels are: the core channel, and
//!    for each head its first window's channel and that window's
//!    immediate channel. Each channel's push buffer is 4 KiB of VRAM,
//!    told to GSP-RM before the channel is made
//!    (`INTERNAL_DISPLAY_CHANNEL_PUSHBUFFER`).
//!
//! An output's state is asked when the driver wants it: connected or not
//! (`SYSTEM_GET_CONNECT_STATE`) and its EDID: from GSP-RM for TMDS
//! (`SPECIFIC_GET_EDID_V2`), over AUX for DisplayPort, after the sink's
//! DPCD (`DP_AUXCH_CTRL`, as nouveau reads both through the DRM core:
//! the extended receiver capabilities where the sink has them, a
//! deferred transaction tried again as often as the DRM core tries).
//! A mode set takes a SOR for the output (`DFP_ASSIGN_SOR`); on
//! DisplayPort the sink is woken (DPCD `SET_POWER`), GSP-RM trains the
//! link at the most lanes and the highest rate that carry the mode
//! (`DP_CTRL`; a sink that adjusts the drive after training is let to,
//! and what it asks for sent on with `DP_SET_LANE_DATA`) and sets the
//! SOR's stream up for SST (`DP_CONFIG_STREAM`, its watermark and
//! blanking symbols worked out by `nvidia_dp.zig`).
//! Then it sends the head's raster, the SOR's protocol and the window's
//! surface in one update of the core channel interlocked with the
//! window's, and waits for the core's notifier. A mode set that fails
//! after its SOR is taken turns the head off again, puts the link down
//! and gives the SOR back. A flip is the window's surface changed in an
//! update of its own; it is shown at the head's next vblank, when the
//! display writes the window's notifier (`BEGUN`), which `poll` reads.
//! A window has two notifiers, taken in turn, and a flip is sent only
//! once the one before it is shown (nouveau's `nv50_wndw_ntfy_enable`
//! and `nv50_wndw_wait_armed`), so a notifier says of its flip alone.
//!
//! A DisplayPort link under a head is looked at when the sink raises
//! its interrupt and when it is plugged in again (a monitor switched
//! off and on): where its lanes no longer hold it is trained again, the
//! head and its picture left as they are (`nouveau_dp_link_check`).
//!
//! What a mode set drives: an output whose SOR speaks TMDS (the card's
//! HDMI port, as DVI: no infoframes), up to 340 MHz; and DisplayPort,
//! SST at 8 bits a colour, as fast as its link carries. A head turned
//! off on DisplayPort puts the sink to sleep and the link down after.
//!
//! Registers written: each channel's `PUT`, and the flush of the CPU's
//! writes through BAR 1 before it (nouveau's `nv50_dmac_kick`), both on
//! `nvidia_io.zig`'s list. GSP-RM does the rest.

const std = @import("std");
const io = @import("nvidia_io.zig");
const regs = @import("nvidia_regs.zig");
const rm = @import("nvidia_rm.zig");
const evo = @import("nvidia_evo.zig");
const vram_mod = @import("nvidia_vram.zig");
const dp = @import("nvidia_dp.zig");

const Handle = rm.Handle;
pub const Vram = vram_mod.Vram;
pub const Block = vram_mod.Block;

// Classes and handles.

pub const NV04_DISPLAY_COMMON: u32 = 0x0073;
/// nouveau's handles (`rm/handles.h`) for the common object; the display
/// and its channels are named by their class (and instance).
pub const HANDLE_DISP_COMMON: Handle = 0x0073_0000;
pub const HANDLE_DISP: Handle = evo.GB202_DISP << 16;

pub fn channelHandle(class: u32, inst: u32) Handle {
    return class << 16 | inst;
}

// Controls.

pub const NV2080_CTRL_CMD_INTERNAL_DISPLAY_GET_STATIC_INFO: u32 = 0x2080_0a01;
pub const NV2080_CTRL_CMD_INTERNAL_DISPLAY_WRITE_INST_MEM: u32 = 0x2080_0a49;
pub const NV2080_CTRL_CMD_INTERNAL_DISPLAY_CHANNEL_PUSHBUFFER: u32 = 0x2080_0a58;
pub const NV2080_CTRL_CMD_INTERNAL_INIT_BRIGHTC_STATE_LOAD: u32 = 0x2080_0ac6;

/// `NV2080_CTRL_INTERNAL_INIT_BRIGHTC_STATE_LOAD_PARAMS`: the firmware's
/// backlight table (ACPI's), which nouveau tells GSP-RM of on every PC,
/// as "not supported" (0x56) where the firmware has none.
pub const BrightcState = extern struct {
    status: u32 = 0x56,
    back_light_data_size: u16 = 0,
    back_light_data: [0x1000]u8 = @splat(0),
};
pub const NV0073_CTRL_CMD_SYSTEM_GET_NUM_HEADS: u32 = 0x0073_0102;
pub const NV0073_CTRL_CMD_SYSTEM_GET_SUPPORTED: u32 = 0x0073_0107;
pub const NV0073_CTRL_CMD_SYSTEM_GET_CONNECT_STATE: u32 = 0x0073_0108;
pub const NV0073_CTRL_CMD_SPECIFIC_GET_EDID_V2: u32 = 0x0073_0245;
pub const NV0073_CTRL_CMD_SPECIFIC_GET_CONNECTOR_DATA: u32 = 0x0073_0250;
pub const NV0073_CTRL_CMD_SPECIFIC_GET_ALL_HEAD_MASK: u32 = 0x0073_0287;
pub const NV0073_CTRL_CMD_SPECIFIC_OR_GET_INFO: u32 = 0x0073_028b;
pub const NV0073_CTRL_CMD_DFP_ASSIGN_SOR: u32 = 0x0073_1152;
pub const NV0073_CTRL_CMD_DP_SET_MANUAL_DISPLAYPORT: u32 = 0x0073_1365;

/// The hot-plug event's number, and what it carries.
pub const NV2080_NOTIFIERS_HOTPLUG: u32 = 1;
pub const HotplugNotification = extern struct {
    plug_display_mask: u32,
    unplug_display_mask: u32,
};
/// The event of a DisplayPort sink's interrupt (a short pulse on its
/// hot-plug line), and what it carries: the display.
pub const NV2080_NOTIFIERS_DP_IRQ: u32 = 7;
pub const DpIrqNotification = extern struct {
    display_id: u32,
};

/// `ADDR_FBMEM`, `NV_MEMORY_WRITECOMBINED`, `PHYS_NVM`, `PB_SIZE_4KB`.
pub const ADDR_FBMEM: u32 = 2;
pub const NV_MEMORY_WRITECOMBINED: u32 = 2;
pub const PB_TARGET_PHYS_NVM: u32 = 1;
pub const PB_SIZE_4KB: u32 = 0;

pub const OR_TYPE_NONE: u32 = 0;
pub const OR_TYPE_SOR: u32 = 2;
pub const OR_PROTOCOL_SOR_SINGLE_TMDS_A: u32 = 1;
pub const OR_PROTOCOL_SOR_SINGLE_TMDS_B: u32 = 2;
pub const OR_PROTOCOL_SOR_DUAL_TMDS: u32 = 5;
pub const OR_PROTOCOL_SOR_DP_A: u32 = 8;
pub const OR_PROTOCOL_SOR_DP_B: u32 = 9;

pub const MAX_SORS = 4;
pub const MAX_EDID_BYTES = 2048;

/// `NV2080_CTRL_INTERNAL_DISPLAY_WRITE_INST_MEM_PARAMS`.
pub const WriteInstMem = extern struct {
    addr: u64,
    size: u64,
    addr_space: u32 = ADDR_FBMEM,
    cpu_cache_attr: u32 = NV_MEMORY_WRITECOMBINED,
};

/// `NV2080_CTRL_INTERNAL_DISPLAY_GET_STATIC_INFO_PARAMS`.
pub const StaticInfo = extern struct {
    fe_hw_sys_cap: u32 = 0,
    window_present_mask: u32 = 0,
    fb_remapper_enabled: u8 = 0,
    num_heads: u32 = 0,
    i2c_port: u32 = 0,
    internal_disp_active_mask: u32 = 0,
    embedded_display_port_mask: u32 = 0,
    external_mux_supported: u8 = 0,
    internal_mux_supported: u8 = 0,
    num_disp_channels: u32 = 0,
};

/// `NV2080_CTRL_INTERNAL_DISPLAY_CHANNEL_PUSHBUFFER_PARAMS` at 570.144.
pub const ChannelPushbuffer = extern struct {
    addr_space: u32 = ADDR_FBMEM,
    physical_addr: u64 align(8),
    limit: u64,
    cache_snoop: u32 = 0,
    hclass: u32,
    channel_instance: u32,
    valid: u8 = 1,
    pb_target_aperture: u32 = PB_TARGET_PHYS_NVM,
    channel_pb_size: u32 = PB_SIZE_4KB,
    sub_device_id: u32 = 1,
};

/// `NV50VAIO_CHANNELDMA_ALLOCATION_PARAMETERS` at 570.144.
pub const ChannelDmaParams = extern struct {
    channel_instance: u32,
    h_object_buffer: Handle = 0,
    h_object_notify: Handle = 0,
    offset: u32 = 0,
    p_control: u64 align(8) = 0,
    flags: u32 = 0,
    channel_pb_size: u32 = PB_SIZE_4KB,
    sub_device_id: u32 = 1,
};

/// `NV0073_CTRL_SYSTEM_GET_NUM_HEADS_PARAMS`.
pub const NumHeads = extern struct { sub_device_instance: u32 = 0, flags: u32 = 0, num_heads: u32 = 0 };
/// `NV0073_CTRL_SPECIFIC_GET_ALL_HEAD_MASK_PARAMS`.
pub const AllHeadMask = extern struct { sub_device_instance: u32 = 0, head_mask: u32 = 0 };
/// `NV0073_CTRL_SYSTEM_GET_SUPPORTED_PARAMS`.
pub const Supported = extern struct { sub_device_instance: u32 = 0, display_mask: u32 = 0, display_mask_ddc: u32 = 0 };
/// `NV0073_CTRL_SYSTEM_GET_CONNECT_STATE_PARAMS`.
pub const ConnectState = extern struct { sub_device_instance: u32 = 0, flags: u32 = 0, display_mask: u32, retry_time_ms: u32 = 0 };
/// `NV0073_CTRL_CMD_DP_SET_MANUAL_DISPLAYPORT_PARAMS`.
pub const ManualDp = extern struct { sub_device_instance: u32 = 0 };

/// `NV0073_CTRL_SPECIFIC_OR_GET_INFO_PARAMS`.
pub const OrInfo = extern struct {
    sub_device_instance: u32 = 0,
    display_id: u32,
    index: u32 = 0,
    type: u32 = 0,
    protocol: u32 = 0,
    dither_type: u32 = 0,
    dither_algo: u32 = 0,
    location: u32 = 0,
    root_port_id: u32 = 0,
    dcb_index: u32 = 0,
    vbios_address: u64 align(8) = 0,
    is_lit_by_vbios: u8 = 0,
    is_disp_dynamic: u8 = 0,
};

/// `NV0073_CTRL_SPECIFIC_GET_CONNECTOR_DATA_PARAMS`.
pub const ConnectorData = extern struct {
    sub_device_instance: u32 = 0,
    display_id: u32,
    flags: u32 = 0,
    ddc_partners: u32 = 0,
    count: u32 = 0,
    data: [4]extern struct { index: u32 = 0, type: u32 = 0, location: u32 = 0 } = @splat(.{}),
    platform: u32 = 0,
};

/// `NV0073_CTRL_SPECIFIC_GET_EDID_V2_PARAMS`.
pub const EdidV2 = extern struct {
    sub_device_instance: u32 = 0,
    display_id: u32,
    buffer_size: u32 = MAX_EDID_BYTES,
    flags: u32 = 0,
    edid: [MAX_EDID_BYTES]u8 = @splat(0),
};

/// `NV0073_CTRL_DFP_ASSIGN_SOR_PARAMS`.
pub const AssignSor = extern struct {
    sub_device_instance: u32 = 0,
    display_id: u32,
    sor_exclude_mask: u8 = 0,
    slave_display_id: u32 = 0,
    force_sublink_config: u32 = 0,
    is_2head_1or: u8 = 0,
    sor_assign_list: [MAX_SORS]u32 = @splat(0),
    sor_assign_list_with_tag: [MAX_SORS]extern struct { display_mask: u32 = 0, sor_type: u32 = 0 } = @splat(.{}),
    reserved_sor_mask: u8 = 0,
    flags: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(WriteInstMem) == 24);
    std.debug.assert(@sizeOf(BrightcState) == 4104);
    std.debug.assert(@sizeOf(StaticInfo) == 36);
    std.debug.assert(@offsetOf(StaticInfo, "num_disp_channels") == 32);
    std.debug.assert(@sizeOf(ChannelPushbuffer) == 56);
    std.debug.assert(@offsetOf(ChannelPushbuffer, "pb_target_aperture") == 40);
    std.debug.assert(@offsetOf(ChannelPushbuffer, "sub_device_id") == 48);
    std.debug.assert(@sizeOf(ChannelDmaParams) == 40);
    std.debug.assert(@offsetOf(ChannelDmaParams, "p_control") == 16);
    std.debug.assert(@sizeOf(NumHeads) == 12);
    std.debug.assert(@sizeOf(AllHeadMask) == 8);
    std.debug.assert(@sizeOf(Supported) == 12);
    std.debug.assert(@sizeOf(ConnectState) == 16);
    std.debug.assert(@sizeOf(OrInfo) == 56);
    std.debug.assert(@offsetOf(OrInfo, "vbios_address") == 40);
    std.debug.assert(@sizeOf(ConnectorData) == 72);
    std.debug.assert(@sizeOf(EdidV2) == 16 + MAX_EDID_BYTES);
    std.debug.assert(@sizeOf(AssignSor) == 80);
    std.debug.assert(@offsetOf(AssignSor, "sor_assign_list_with_tag") == 40);
    std.debug.assert(@offsetOf(AssignSor, "flags") == 76);
    std.debug.assert(@sizeOf(HotplugNotification) == 8);
    std.debug.assert(@sizeOf(DpIrqNotification) == 4);
}

// Limits.

/// The outputs the driver keeps: as many as a display of the kernel's
/// has (`pcidev_uapi.GPU_MAX_OUTPUTS`).
pub const MAX_OUTPUTS = 16;
/// The EDID bytes kept of an output: what the kernel takes
/// (`driver.GpuOutput.edid`), eight blocks.
pub const EDID_KEPT = 1024;
/// The highest pixel clock a TMDS output is set to here, in kHz: HDMI
/// 1.4's without scrambling (which needs SCDC, not written).
pub const TMDS_MAX_KHZ: u32 = 340_000;
/// Above this a TMDS link could be dual (DVI's single-link limit).
pub const TMDS_SINGLE_KHZ: u32 = 165_000;
/// Time limits, as nouveau's (2 s for a notifier and for room in a push
/// buffer).
pub const NOTIFIER_TIMEOUT_US: u64 = 2_000_000;
pub const PUSH_TIMEOUT_US: u64 = 2_000_000;
pub const FLUSH_TIMEOUT_US: u64 = 2_000_000;
const POLL_US: u64 = 10;
/// The notifiers' block: the core's at slot 0, then two for each head's
/// window, which its updates take in turn (nouveau's `wndw->ntfy ^= 0x10`).
const NTFY_BLOCK: u64 = 4096;
comptime {
    std.debug.assert((1 + 2 * evo.MAX_HEADS) * evo.NOTIFIER_SIZE <= NTFY_BLOCK);
}

fn windowNotifier(h: u32, which: u1) u32 {
    return 1 + 2 * h + which;
}
const INST_SIZE: u64 = 0x1_0000;

pub const Error = rm.Error || vram_mod.Error || evo.Push.Error || error{
    /// The display has nothing this driver can use (no heads, no core).
    NoDisplay,
    /// A head, output or mode the display does not have.
    BadArgument,
    /// What is asked is not written yet (a mode above what TMDS takes
    /// here, or above what a DisplayPort link carries).
    Unsupported,
    /// No DisplayPort link the sink trained to carries the mode.
    LinkTraining,
    /// An AUX transaction the sink did not acknowledge.
    AuxFailed,
    /// No SOR free for the output.
    NoSor,
    /// A notifier not written in time.
    NotifierTimeout,
};

pub const Protocol = enum { none, tmds, dp };

/// An output GSP-RM reported: one bit of the display's id space.
pub const Output = struct {
    /// Its bit (`displayId` is `1 << id`).
    id: u5,
    protocol: Protocol,
    /// The protocol GSP-RM says (`OR_PROTOCOL_SOR_*`).
    or_protocol: u32,
    /// The connector's type and index (`GET_CONNECTOR_DATA`).
    connector_type: u32 = 0,
    connector_index: u32 = 0,
    connected: bool = false,
    edid: [EDID_KEPT]u8 = @splat(0),
    edid_len: u32 = 0,
    /// The SOR assigned to it, while one is.
    sor: ?u2 = null,
    /// The head driving it.
    head: ?u3 = null,
    /// DisplayPort: the GPU's highest rate (`DP_GET_CAPS`) and whether
    /// its watermarks run higher, the sink as last probed, and the link
    /// while it is trained.
    gpu_rate: u32 = 0,
    increased_wm: bool = false,
    sink: dp.Sink = .{},
    link: ?dp.Link = null,
    /// The link did not train when it was last looked at under its head.
    link_down: bool = false,

    pub fn displayId(o: *const Output) u32 {
        return @as(u32, 1) << o.id;
    }
};

/// A surface a window shows: linear, 4 bytes a pixel.
pub const Surface = struct {
    addr: u64,
    target: evo.Target,
    width: u32,
    height: u32,
    pitch: u32,
    format: u32 = evo.Window.FORMAT_A8R8G8B8,
    /// The part of it shown, at the head's origin.
    src_x: u32 = 0,
    src_y: u32 = 0,

    pub fn valid(s: Surface) bool {
        return s.width != 0 and s.height != 0 and s.width <= 0x7fff and s.height <= 0x7fff and
            s.pitch >= s.width * 4 and s.pitch % 64 == 0 and s.pitch <= evo.MAX_PITCH and s.addr % 256 == 0;
    }

    /// Whether the part shown, of mode `t`'s size from (`src_x`,
    /// `src_y`) on, is inside the surface.
    pub fn covers(s: Surface, t: evo.Timings) bool {
        return @as(u64, s.src_x) + t.hdisplay <= s.width and @as(u64, s.src_y) + t.vdisplay <= s.height;
    }
};

/// A channel: its class and instance, its push buffer, its user area.
pub const Chan = struct {
    class: u32,
    inst: u32,
    block: Block,
    push: evo.Push,
    user: u32,

    pub fn handle(c: *const Chan) Handle {
        return channelHandle(c.class, c.inst);
    }
};

pub const Head = struct {
    /// Set to a mode, its output and window on.
    active: bool = false,
    output: ?u8 = null,
    timings: evo.Timings = undefined,
    surface: ?Surface = null,
    /// A flip (or mode set) sent and not yet shown, and the notifier
    /// that says when it is. At most one: the next is sent after it.
    flip_pending: bool = false,
    flip_slot: u32 = 0,
    /// Which of the window's two notifiers its last update took.
    ntfy: u1 = 0,
    /// Flips shown.
    flips: u64 = 0,
};

pub const Stats = struct {
    mode_sets: u32 = 0,
    flips: u32 = 0,
    hotplugs: u32 = 0,
    kicks: u32 = 0,
    /// Sinks' interrupts, links trained again after one or after a plug,
    /// and AUX transactions tried again because the sink deferred.
    dp_irqs: u32 = 0,
    retrains: u32 = 0,
    aux_defers: u32 = 0,
};

pub fn Disp(comptime Bus: type) type {
    return struct {
        const Self = @This();
        pub const RmT = rm.Rm(Bus);
        pub const IoT = io.Io(Bus);

        r: *RmT,
        vram: Vram,
        dev: ?rm.Device = null,
        common: bool = false,
        disp: bool = false,
        hotplug_event: ?Handle = null,
        irq_event: ?Handle = null,
        inst: ?Block = null,
        ntfy: ?Block = null,
        core: ?Chan = null,
        windows: [evo.MAX_HEADS]?Chan = @splat(null),
        wimms: [evo.MAX_HEADS]?Chan = @splat(null),

        internal: rm.Device,
        /// The identity look-up tables every window and head is given
        /// (`nv50_lut_load` without a table): the windows' first, the
        /// heads' `evo.LUT_ROOM` after it.
        lut: ?Block = null,
        num_heads: u32 = 0,
        head_mask: u32 = 0,
        window_mask: u32 = 0,
        outputs: [MAX_OUTPUTS]Output = undefined,
        n_outputs: u32 = 0,
        heads: [evo.MAX_HEADS]Head = @splat(.{}),
        assigned_sors: u8 = 0,
        /// Outputs whose state changed since the last look (`takeChanged`).
        changed: u32 = 0,
        /// Outputs whose DisplayPort link is to be looked at (`poll`).
        dp_check: u32 = 0,
        stats: Stats = .{},
        /// One `SPECIFIC_GET_EDID_V2`'s parameters (2 KiB: not the stack's).
        edid_scratch: EdidV2 = undefined,
        /// `INIT_BRIGHTC_STATE_LOAD`'s (4 KiB, likewise).
        brightc: BrightcState = undefined,

        /// `internal`: GSP-RM's own client, device and subdevice (its
        /// static information's), which the display's internal controls
        /// go to, as nouveau's do.
        pub fn init(r: *RmT, vram: Vram, internal: rm.Device) Self {
            return .{ .r = r, .vram = vram, .internal = internal };
        }

        fn x(d: *Self) *IoT {
            return d.r.x;
        }

        // Bring-up.

        /// The display's objects made and what it has found out; on a
        /// failure what was made is let go of (`deinit`).
        pub fn start(d: *Self) Error!void {
            d.bringUp() catch |e| {
                d.deinit();
                return e;
            };
        }

        fn bringUp(d: *Self) Error!void {
            const c = try d.r.newClient();
            d.dev = d.r.newDevice(c) catch |e| {
                d.r.free(c, c) catch {};
                return e;
            };
            const dev = d.dev.?;

            // Instance memory.
            d.inst = try d.vram.alloc(INST_SIZE, INST_SIZE);
            var wim: WriteInstMem = .{ .addr = d.inst.?.addr, .size = INST_SIZE };
            try d.r.controlT(d.internal.client, d.internal.subdevice, NV2080_CTRL_CMD_INTERNAL_DISPLAY_WRITE_INST_MEM, &wim);
            d.x().stage("display.instance_memory");

            // The common object and what it says.
            var none: [0]u8 = .{};
            try d.r.alloc(dev.client, dev.device, HANDLE_DISP_COMMON, NV04_DISPLAY_COMMON, &none);
            d.common = true;
            var si: StaticInfo = .{};
            try d.r.controlT(d.internal.client, d.internal.subdevice, NV2080_CTRL_CMD_INTERNAL_DISPLAY_GET_STATIC_INFO, &si);
            d.window_mask = si.window_present_mask;
            // No backlight table: a card in a slot has no panel.
            d.brightc = .{};
            try d.r.controlT(d.internal.client, d.internal.subdevice, NV2080_CTRL_CMD_INTERNAL_INIT_BRIGHTC_STATE_LOAD, &d.brightc);
            var mdp: ManualDp = .{};
            try d.r.controlT(dev.client, HANDLE_DISP_COMMON, NV0073_CTRL_CMD_DP_SET_MANUAL_DISPLAYPORT, &mdp);
            var nh: NumHeads = .{};
            try d.r.controlT(dev.client, HANDLE_DISP_COMMON, NV0073_CTRL_CMD_SYSTEM_GET_NUM_HEADS, &nh);
            var hm: AllHeadMask = .{};
            try d.r.controlT(dev.client, HANDLE_DISP_COMMON, NV0073_CTRL_CMD_SPECIFIC_GET_ALL_HEAD_MASK, &hm);
            d.num_heads = @min(nh.num_heads, evo.MAX_HEADS);
            d.head_mask = hm.head_mask & ((@as(u32, 1) << @intCast(d.num_heads)) - 1);
            if (d.head_mask == 0) return error.NoDisplay;
            d.x().stage("display.common");
            try d.findOutputs();
            d.x().stage("display.outputs");

            // Hot-plugs.
            const ev = try d.r.newHandle(dev.client, rm.HANDLE_EVENT);
            try d.r.newEvent(dev, ev, NV2080_NOTIFIERS_HOTPLUG, d, onHotplug);
            d.hotplug_event = ev;
            // And the DisplayPort sinks' interrupts (`r535_disp_oneinit`
            // makes both).
            const irq = try d.r.newHandle(dev.client, rm.HANDLE_EVENT);
            try d.r.newEvent(dev, irq, NV2080_NOTIFIERS_DP_IRQ, d, onDpIrq);
            d.irq_event = irq;
            d.x().stage("display.hotplug_event");

            // The display and its channels.
            try d.r.alloc(dev.client, dev.device, HANDLE_DISP, evo.GB202_DISP, &none);
            d.disp = true;
            d.ntfy = try d.vram.alloc(NTFY_BLOCK, 4096);
            @memset(d.ntfy.?.cpu, 0);
            d.lut = try d.vram.alloc(2 * evo.LUT_ROOM, 4096);
            evo.identityLut(d.lut.?.cpu[0..evo.LUT_BYTES], .fp16);
            evo.identityLut(d.lut.?.cpu[evo.LUT_ROOM..][0..evo.LUT_BYTES], .fixed);
            d.core = try d.newChannel(evo.GB202_DISP_CORE_CHANNEL_DMA, 0, evo.userCore());
            for (0..d.num_heads) |h| {
                if (d.head_mask & (@as(u32, 1) << @intCast(h)) == 0) continue;
                const w: u32 = @intCast(2 * h);
                if (d.window_mask & (@as(u32, 1) << @intCast(w)) == 0) continue;
                d.windows[h] = try d.newChannel(evo.GB202_DISP_WINDOW_CHANNEL_DMA, w, evo.userWindow(w));
                d.wimms[h] = try d.newChannel(evo.GB202_DISP_WINDOW_IMM_CHANNEL_DMA, w, evo.userWimm(w));
            }
            d.x().stage("display.channels");
            try d.coreInit();
            d.x().stage("display.core_update");
        }

        /// Each output GSP-RM supports, what it is.
        fn findOutputs(d: *Self) Error!void {
            const dev = d.dev.?;
            var sup: Supported = .{};
            try d.r.controlT(dev.client, HANDLE_DISP_COMMON, NV0073_CTRL_CMD_SYSTEM_GET_SUPPORTED, &sup);
            d.n_outputs = 0;
            var id: u6 = 0;
            while (id < 32) : (id += 1) {
                const bit = @as(u32, 1) << @intCast(id);
                if (sup.display_mask & bit == 0) continue;
                if (d.n_outputs == MAX_OUTPUTS) break;
                var oi: OrInfo = .{ .display_id = bit };
                try d.r.controlT(dev.client, HANDLE_DISP_COMMON, NV0073_CTRL_CMD_SPECIFIC_OR_GET_INFO, &oi);
                if (oi.type != OR_TYPE_SOR) continue;
                const proto: Protocol = switch (oi.protocol) {
                    OR_PROTOCOL_SOR_SINGLE_TMDS_A, OR_PROTOCOL_SOR_SINGLE_TMDS_B, OR_PROTOCOL_SOR_DUAL_TMDS => .tmds,
                    OR_PROTOCOL_SOR_DP_A, OR_PROTOCOL_SOR_DP_B => .dp,
                    else => continue,
                };
                var cd: ConnectorData = .{ .display_id = bit };
                try d.r.controlT(dev.client, HANDLE_DISP_COMMON, NV0073_CTRL_CMD_SPECIFIC_GET_CONNECTOR_DATA, &cd);
                d.outputs[d.n_outputs] = .{
                    .id = @intCast(id),
                    .protocol = proto,
                    .or_protocol = oi.protocol,
                    .connector_type = cd.data[0].type,
                    .connector_index = cd.data[0].index,
                };
                if (proto == .dp) {
                    // What the GPU's DisplayPort does (`r535_outp_new`); an
                    // output GSP-RM gives no rate for is not used.
                    var caps: dp.GetCaps = .{};
                    try d.r.controlT(dev.client, HANDLE_DISP_COMMON, dp.NV0073_CTRL_CMD_DP_GET_CAPS, &caps);
                    const o = &d.outputs[d.n_outputs];
                    o.gpu_rate = dp.capsRateKhz(caps.max_link_rate);
                    o.increased_wm = caps.increased_watermark_limits != 0;
                    if (o.gpu_rate == 0) continue;
                }
                d.n_outputs += 1;
            }
        }

        /// A channel of `class`: its push buffer in VRAM told to GSP-RM,
        /// then the channel made.
        fn newChannel(d: *Self, class: u32, inst: u32, user: u32) Error!Chan {
            const dev = d.dev.?;
            const block = try d.vram.alloc(evo.PUSH_SIZE, 4096);
            errdefer d.vram.free(block);
            @memset(block.cpu[0..evo.PUSH_SIZE], 0);
            var pb: ChannelPushbuffer = .{
                .physical_addr = block.addr,
                .limit = evo.PUSH_SIZE - 1,
                .hclass = class,
                .channel_instance = inst,
            };
            try d.r.controlT(d.internal.client, d.internal.subdevice, NV2080_CTRL_CMD_INTERNAL_DISPLAY_CHANNEL_PUSHBUFFER, &pb);
            var cp: ChannelDmaParams = .{ .channel_instance = inst };
            try d.r.allocT(dev.client, HANDLE_DISP, channelHandle(class, inst), class, &cp);
            const words: [*]u32 = @ptrCast(@alignCast(block.cpu.ptr));
            return .{ .class = class, .inst = inst, .block = block, .push = .init(words[0..evo.PUSH_WORDS]), .user = user };
        }

        /// The core channel's first update: the windows' and heads' usage
        /// bounds, each window given to its head (`coreca7d_init`,
        /// `corec37d_wndw_owner`), waited for.
        fn coreInit(d: *Self) Error!void {
            const c = &d.core.?;
            var w: u32 = 0;
            while (w < 2 * d.num_heads and w < evo.MAX_WINDOWS) : (w += 1) {
                if (d.window_mask & (@as(u32, 1) << @intCast(w)) == 0) continue;
                try d.emit(c, evo.Core.WINDOW_SET_CONTROL(w), &.{w >> 1});
                try d.emit(c, evo.Core.WINDOW_SET_WINDOW_FORMAT_USAGE_BOUNDS(w), &.{ evo.Core.FORMATS_RGB_PACKED, 0 });
                try d.emit(c, evo.Core.WINDOW_SET_WINDOW_USAGE_BOUNDS(w), &.{ evo.Core.WINDOW_USAGE, @as(u32, 1) << @intCast(w) });
            }
            for (0..d.num_heads) |hi| {
                const h: u32 = @intCast(hi);
                if (d.head_mask & (@as(u32, 1) << @intCast(h)) == 0) continue;
                try d.emit(c, evo.Core.HEAD_SET_HEAD_USAGE_BOUNDS(h), &.{evo.Core.HEAD_USAGE});
                try d.emit(c, evo.Core.HEAD_SET_TILE_MASK(h), &.{@as(u32, 1) << @intCast(h)});
                try d.emit(c, evo.Core.TILE_SET_TILE_SIZE(h), &.{0});
            }
            try d.coreUpdate(0);
        }

        // The push buffers.

        /// A method into channel `c`'s push buffer, waiting (bounded) for
        /// the room.
        fn emit(d: *Self, c: *Chan, mthd: u32, data: []const u32) Error!void {
            const n: u32 = @intCast(1 + data.len);
            const end = d.x().nowUs() + PUSH_TIMEOUT_US;
            while (true) {
                const get = d.x().r32(c.user + evo.GET);
                switch (c.push.fits(n, get)) {
                    .now => break,
                    .wrap => {
                        c.push.wrap();
                        try d.kick(c);
                        continue;
                    },
                    .wait => {
                        // The words so far told of, so that the channel reads on.
                        if (c.push.put != c.push.putBytes()) try d.kick(c);
                        if (d.x().nowUs() >= end) return error.PushTimeout;
                        d.x().delayUs(POLL_US);
                    },
                }
            }
            c.push.method(mthd, data);
        }

        /// The CPU's writes through BAR 1 pushed to VRAM, then the
        /// channel told where the words end.
        fn kick(d: *Self, c: *Chan) Error!void {
            try d.flushWrites();
            const put = c.push.putBytes();
            d.x().w32(c.user + evo.PUT, put);
            if (d.x().refused != 0) return error.WriteGuard;
            c.push.put = put;
            d.stats.kicks += 1;
        }

        /// The flush of BAR 1's writes (nouveau's `nv50_dmac_kick`: the
        /// channels' fetches are not coherent with BAR 1).
        pub fn flushWrites(d: *Self) Error!void {
            d.x().w32(regs.UFLUSH_FB_FLUSH, regs.UFLUSH_FB_FLUSH_START);
            if (d.x().refused != 0) return error.WriteGuard;
            _ = try d.x().poll32(regs.UFLUSH_FB_FLUSH, regs.UFLUSH_FB_FLUSH_PENDING, 0, POLL_US, FLUSH_TIMEOUT_US);
        }

        fn notifier(d: *Self, slot: u32) *volatile u32 {
            const b = d.ntfy.?;
            return @ptrCast(@alignCast(b.cpu.ptr + slot * evo.NOTIFIER_SIZE));
        }

        fn notifierAddr(d: *Self, slot: u32) u64 {
            return d.ntfy.?.addr + slot * evo.NOTIFIER_SIZE;
        }

        /// The core channel's update, interlocked with the windows in
        /// `windows`, its notifier asked for and waited for
        /// (`coreca7d_update`, `corec37d_ntfy_wait_done`).
        fn coreUpdate(d: *Self, windows: u32) Error!void {
            const c = &d.core.?;
            const n = d.notifier(0);
            n.* = evo.NOTIFIER_NOT_BEGUN << 30;
            const addr = d.notifierAddr(0);
            try d.emit(c, evo.Core.SET_SURFACE_ADDRESS_HI_NOTIFIER, &.{ evo.addrHi(addr), evo.addrLo(addr, .vram) });
            try d.emit(c, evo.Core.SET_NOTIFIER_CONTROL, &.{evo.Core.NOTIFY_ENABLE});
            try d.emit(c, evo.Core.SET_INTERLOCK_FLAGS, &.{ 0, windows });
            try d.emit(c, evo.Core.UPDATE, &.{evo.Core.UPDATE_RELEASE_ELV});
            try d.emit(c, evo.Core.SET_NOTIFIER_CONTROL, &.{0});
            try d.kick(c);
            try d.waitNotifier(0, evo.NOTIFIER_FINISHED);
        }

        fn waitNotifier(d: *Self, slot: u32, want: u32) Error!void {
            const end = d.x().nowUs() + NOTIFIER_TIMEOUT_US;
            while (evo.notifierStatus(d.notifier(slot).*) != want) {
                if (d.x().nowUs() >= end) return error.NotifierTimeout;
                d.x().delayUs(POLL_US);
            }
        }

        /// The notifier head `h`'s window writes at its next update: the
        /// other of its two than the update before used, cleared
        /// (`nv50_wndw_ntfy_enable`: the one an update still in flight
        /// writes is not touched by the next). Its slot.
        fn nextWindowNotifier(d: *Self, h: u32) u32 {
            const head = &d.heads[h];
            head.ntfy ^= 1;
            const slot = windowNotifier(h, head.ntfy);
            d.notifier(slot).* = evo.NOTIFIER_NOT_BEGUN << 30;
            return slot;
        }

        // Outputs.

        pub fn output(d: *Self, i: usize) *Output {
            std.debug.assert(i < d.n_outputs);
            return &d.outputs[i];
        }

        /// Output `i`'s state asked of GSP-RM: connected or not, and its
        /// EDID when it is (as many whole blocks as `EDID_KEPT` holds).
        pub fn detect(d: *Self, i: usize) Error!void {
            const dev = d.dev.?;
            const o = d.output(i);
            var cs: ConnectState = .{ .display_mask = o.displayId() };
            try d.r.controlT(dev.client, HANDLE_DISP_COMMON, NV0073_CTRL_CMD_SYSTEM_GET_CONNECT_STATE, &cs);
            o.connected = cs.display_mask & o.displayId() != 0;
            o.edid_len = 0;
            if (!o.connected) return;
            if (o.protocol == .dp) return d.probeDp(o);
            const e = &d.edid_scratch;
            e.* = .{ .display_id = o.displayId() };
            d.r.controlT(dev.client, HANDLE_DISP_COMMON, NV0073_CTRL_CMD_SPECIFIC_GET_EDID_V2, e) catch |err| switch (err) {
                // A display without an EDID GSP-RM can read.
                error.RmRefused => return,
                else => return err,
            };
            const n = edidKept(@min(e.buffer_size, MAX_EDID_BYTES));
            @memcpy(o.edid[0..n], e.edid[0..n]);
            o.edid_len = n;
        }

        // DisplayPort.

        /// A DisplayPort sink's DPCD read and its EDID over AUX
        /// (`nouveau_dp_probe_dpcd` with the DRM core's
        /// `drm_dp_read_dpcd_caps`: the capabilities at 0, and the
        /// extended ones where the sink says it has them; then the DRM
        /// core's EDID read over AUX's I2C). A sink that does not answer
        /// is not connected.
        fn probeDp(d: *Self, o: *Output) Error!void {
            var caps: [dp.DPCD_CAPS]u8 = undefined;
            d.dpcdRead(o, dp.DPCD_REV, &caps) catch |e| return d.sinkGone(o, e);
            if (dp.Sink.hasExtendedCaps(caps)) {
                var ext: [dp.DPCD_CAPS]u8 = undefined;
                d.dpcdRead(o, dp.DPCD_EXT_REV, &ext) catch |e| return d.sinkGone(o, e);
                caps = dp.extendedCaps(caps, ext);
            }
            o.sink = .of(caps, o.gpu_rate);
            if (o.sink.lanes == 0 or o.sink.max_rate == 0) return d.sinkGone(o, error.AuxFailed);
            d.edidOverAux(o) catch |e| switch (e) {
                // A sink without an EDID it can give.
                error.AuxFailed, error.RmRefused, error.RmBusy => o.edid_len = 0,
                else => return e,
            };
        }

        fn sinkGone(d: *Self, o: *Output, e: Error) Error!void {
            _ = d;
            switch (e) {
                error.AuxFailed, error.RmRefused, error.RmBusy => {
                    o.connected = false;
                    o.edid_len = 0;
                },
                else => return e,
            }
        }

        /// One AUX transaction of up to 16 bytes: `cmd` as the DP spec's
        /// request, `data` sent or filled. Tried again when GSP-RM says
        /// the sink wants time (`r535_dp_aux_xfer`: three times at most,
        /// after the time it says), and when the sink defers, as often
        /// and as far apart as the DRM core does (`dp.AUX_NATIVE_TRIES`,
        /// `dp.AUX_I2C_TRIES`). How many bytes went.
        fn aux(d: *Self, o: *const Output, cmd: u32, addr: u32, data: []u8) Error!usize {
            std.debug.assert(data.len <= dp.AUX_MAX);
            const dev = d.dev.?;
            const native = cmd & dp.AUX_TYPE_AUX != 0;
            var tries_left: u32 = if (native) dp.AUX_NATIVE_TRIES else dp.AUX_I2C_TRIES;
            var i2c_defers: u32 = 0;
            var busy: u32 = 0;
            while (true) {
                var p: dp.AuxCtrl = .{ .display_id = o.displayId(), .cmd = cmd, .addr = addr };
                if (data.len == 0) {
                    p.addr_only = 1;
                    p.cmd = cmd & ~(dp.AUX_I2C_MOT | 3);
                } else {
                    p.size = @intCast(data.len - 1);
                    @memcpy(p.data[0..data.len], data);
                }
                d.r.controlOutT(dev.client, HANDLE_DISP_COMMON, dp.NV0073_CTRL_CMD_DP_AUXCH_CTRL, &p) catch |e| switch (e) {
                    error.RmBusy => {
                        busy += 1;
                        if (busy < dp.RM_TRIES and p.retry_time_ms != 0) {
                            d.x().delayUs(@as(u64, @min(p.retry_time_ms, 100)) * 1000);
                            continue;
                        }
                        return e;
                    },
                    else => return e,
                };
                if (p.reply_type == dp.AUX_REPLY_DEFER or p.reply_type == dp.AUX_REPLY_I2C_DEFER) {
                    // The I2C side wanting time does not count against the
                    // tries, up to as many again.
                    if (!native and p.reply_type == dp.AUX_REPLY_I2C_DEFER and i2c_defers < dp.AUX_I2C_DEFERS) {
                        i2c_defers += 1;
                    } else {
                        tries_left -= 1;
                        if (tries_left == 0) return error.AuxFailed;
                    }
                    d.stats.aux_defers += 1;
                    d.x().delayUs(dp.AUX_RETRY_US);
                    continue;
                }
                if (p.reply_type != dp.AUX_REPLY_ACK) return error.AuxFailed;
                const n = @min(@as(usize, p.size), data.len);
                if (cmd & 3 == dp.AUX_REQ_READ) @memcpy(data[0..n], p.data[0..n]);
                return n;
            }
        }

        fn dpcdRead(d: *Self, o: *const Output, addr: u32, buf: []u8) Error!void {
            var at: usize = 0;
            while (at < buf.len) {
                const n = @min(buf.len - at, dp.AUX_MAX);
                const got = try d.aux(o, dp.AUX_TYPE_AUX | dp.AUX_REQ_READ, addr + @as(u32, @intCast(at)), buf[at..][0..n]);
                if (got == 0) return error.AuxFailed;
                at += got;
            }
        }

        fn dpcdWrite(d: *Self, o: *const Output, addr: u32, byte: u8) Error!void {
            var b = [1]u8{byte};
            if (try d.aux(o, dp.AUX_TYPE_AUX | dp.AUX_REQ_WRITE, addr, &b) != 1) return error.AuxFailed;
        }

        /// The EDID's blocks over I2C on AUX: each block's segment and
        /// offset written, its 128 bytes read 16 at a time; as many
        /// blocks as the base block says and `EDID_KEPT` holds, each one
        /// kept only if its bytes sum to zero. No transaction is of an
        /// address alone, which GSP-RM does not take on these cards
        /// (nouveau's `aux.no_zero_sized` from `GB202_DISP` on): a
        /// block's I2C transaction is ended by its last read going
        /// without "middle of transaction".
        fn edidOverAux(d: *Self, o: *Output) Error!void {
            o.edid_len = 0;
            var blocks: u32 = 1;
            var b: u32 = 0;
            while (b < blocks) : (b += 1) {
                const mot = dp.AUX_I2C_MOT;
                var seg = [1]u8{@intCast(b / 2)};
                if (seg[0] != 0) _ = try d.aux(o, mot | dp.AUX_REQ_WRITE, dp.DDC_SEGMENT, &seg);
                var off = [1]u8{@intCast((b % 2) * 128)};
                if (try d.aux(o, mot | dp.AUX_REQ_WRITE, dp.DDC_EDID, &off) != 1) return error.AuxFailed;
                const block = o.edid[b * 128 ..][0..128];
                var at: u32 = 0;
                while (at < 128) {
                    const n = @min(dp.AUX_MAX, 128 - at);
                    const last: u32 = if (at + n == 128) 0 else mot;
                    const got = try d.aux(o, last | dp.AUX_REQ_READ, dp.DDC_EDID, block[at..][0..n]);
                    if (got == 0) return error.AuxFailed;
                    // A read cut short leaves the transaction open: its
                    // end is the read of the block's last byte.
                    if (last == 0 and got != n) _ = try d.aux(o, dp.AUX_REQ_READ, dp.DDC_EDID, block[at + @as(u32, @intCast(got)) ..][0 .. n - got]);
                    at += if (last == 0) n else @intCast(got);
                }
                var sum: u8 = 0;
                for (block) |byte| sum +%= byte;
                if (sum != 0) {
                    if (b == 0) return error.AuxFailed;
                    break;
                }
                if (b == 0) blocks = @min(1 + @as(u32, o.edid[126]), EDID_KEPT / 128);
                o.edid_len = (b + 1) * 128;
            }
        }

        /// The sink awake for training (`nouveau_dp_train`): `SET_POWER`
        /// read, and written to D0 where it says otherwise. A sink whose
        /// `SET_POWER` cannot be read is taken as awake (one older than
        /// DPCD 1.1 has none); one that does not take the write, tried
        /// three times a millisecond apart, is not trained.
        fn wake(d: *Self, o: *const Output) Error!void {
            var pwr: [1]u8 = undefined;
            d.dpcdRead(o, dp.DPCD_SET_POWER, &pwr) catch |e| switch (e) {
                error.AuxFailed, error.RmRefused, error.RmBusy => return,
                else => return e,
            };
            if (pwr[0] & dp.SET_POWER_MASK == dp.SET_POWER_D0) return;
            var tries: u32 = 0;
            while (true) : (tries += 1) {
                if (d.dpcdWrite(o, dp.DPCD_SET_POWER, (pwr[0] & ~dp.SET_POWER_MASK) | dp.SET_POWER_D0)) |_| {
                    // The sink's time to wake (the DRM core's
                    // `drm_dp_link_power_up`).
                    d.x().delayUs(1000);
                    return;
                } else |e| switch (e) {
                    error.AuxFailed, error.RmRefused, error.RmBusy => if (tries == 2) return error.AuxFailed,
                    else => return e,
                }
                d.x().delayUs(1000);
            }
        }

        /// The link of output `o` trained for mode `t` on head `h`
        /// through SOR `sor`, its stream set up: the sink woken, then
        /// each link that carries the mode tried in nouveau's order
        /// (`nouveau_dp_train`, `r535_dp_train_target`, `r535_dp_sst`).
        /// A link that was up is left up when none trains and `keep` is
        /// set (a head shows through it).
        fn dpLinkUp(d: *Self, o: *Output, h: u32, sor: u2, t: evo.Timings, keep: bool) Error!void {
            try d.wake(o);
            var choices: [dp.RATES.len * 3]dp.Link = undefined;
            const n = dp.linkChoices(&o.sink, t.clock, &choices);
            const ef = o.sink.enhancedFraming();
            for (choices[0..n]) |l| {
                const s = dp.sst(t, l, ef, o.increased_wm) orelse continue;
                if (!try d.trainLink(o, l)) continue;
                o.link = l;
                const dev = d.dev.?;
                var cs: dp.ConfigStream = .{
                    .head = h,
                    .sor_index = sor,
                    .dp_link = @intFromBool(o.or_protocol == OR_PROTOCOL_SOR_DP_B),
                    .hblank_sym = s.hblank_sym,
                    .vblank_sym = s.vblank_sym,
                    .sst = .{ .enhanced_framing = @intFromBool(ef), .water_mark = s.watermark },
                };
                d.r.controlT(dev.client, HANDLE_DISP_COMMON, dp.NV0073_CTRL_CMD_DP_CONFIG_STREAM, &cs) catch |e| {
                    if (!keep) d.linkDown(o);
                    return e;
                };
                return;
            }
            if (!keep) d.linkDown(o);
            return error.LinkTraining;
        }

        /// Link `l` trained to output `o`'s sink, and where the sink
        /// adjusts the drive after training, let to
        /// (`nouveau_dp_train_link`): trained again, three times at most,
        /// when the lanes do not hold after it. Whether the link is up.
        fn trainLink(d: *Self, o: *const Output, l: dp.Link) Error!bool {
            const post_lt = o.sink.postLtAdjust();
            var retries: u32 = 0;
            while (true) : (retries += 1) {
                if (!try d.train(o, l.lanes, l.rate / 27_000)) return false;
                if (!post_lt) return true;
                const r = d.postLtAdjust(o, l.lanes) catch |e| switch (e) {
                    error.AuxFailed, error.RmRefused, error.RmBusy => return false,
                    else => return e,
                };
                switch (r) {
                    .ok => return true,
                    .failed => return false,
                    .again => if (retries >= 3) return false,
                }
            }
        }

        const PostLt = enum { ok, again, failed };

        /// The sink's adjustments after training served: while it says
        /// it adjusts, each change of what its lanes ask for sent to the
        /// SOR (`DP_SET_LANE_DATA`), six at most, until it has asked
        /// nothing new for 200 ms; then the sink told it is over
        /// (`LANE_COUNT_SET`'s grant cleared).
        fn postLtAdjust(d: *Self, o: *const Output, lanes: u32) Error!PostLt {
            const dev = d.dev.?;
            var stat: [dp.LINK_STATUS]u8 = undefined;
            try d.dpcdRead(o, dp.DPCD_LANE0_1_STATUS, &stat);
            var result: PostLt = .ok;
            var time: u32 = 0;
            var adjusts: u32 = 0;
            while (true) {
                if (!dp.channelEqOk(stat, lanes)) {
                    result = .again;
                    break;
                }
                if (stat[2] & dp.POST_LT_ADJ_REQ_IN_PROGRESS == 0) break;
                d.x().delayUs(5000);
                time += 5;
                const prev = [2]u8{ stat[4], stat[5] };
                d.dpcdRead(o, dp.DPCD_LANE0_1_STATUS, &stat) catch |e| switch (e) {
                    error.AuxFailed, error.RmRefused, error.RmBusy => {
                        result = .failed;
                        break;
                    },
                    else => return e,
                };
                if (prev[0] == stat[4] and prev[1] == stat[5]) {
                    if (time > 200) break;
                } else {
                    if (adjusts == 6) break;
                    adjusts += 1;
                    var ld: dp.LaneData = .{ .display_id = o.displayId(), .num_lanes = lanes };
                    for (0..lanes) |i| {
                        const a = dp.adjustRequest(stat, @intCast(i));
                        ld.data[i] = dp.laneData(a.pre_emphasis, a.drive);
                    }
                    d.r.controlT(dev.client, HANDLE_DISP_COMMON, dp.NV0073_CTRL_CMD_DP_SET_LANE_DATA, &ld) catch |e| switch (e) {
                        error.RmRefused, error.RmBusy => {
                            result = .failed;
                            break;
                        },
                        else => return e,
                    };
                    time = 0;
                }
            }
            var set: [1]u8 = undefined;
            if (d.dpcdRead(o, dp.DPCD_LANE_COUNT_SET, &set)) |_| {
                d.dpcdWrite(o, dp.DPCD_LANE_COUNT_SET, set[0] & ~dp.POST_LT_ADJ_REQ_GRANTED) catch {};
            } else |_| {}
            return result;
        }

        /// The link trained to `lanes` at `bw` (0.27 Gb/s units), none
        /// for down; tried again when GSP-RM asks (an eDP panel not
        /// ready). Whether GSP-RM says it trained.
        fn train(d: *Self, o: *const Output, lanes: u32, bw: u32) Error!bool {
            const dev = d.dev.?;
            var tries: u32 = 0;
            while (true) : (tries += 1) {
                var p: dp.DpCtrl = .{ .display_id = o.displayId(), .cmd = dp.trainCmd(&o.sink), .data = dp.ctrlData(lanes, bw) };
                d.r.controlOutT(dev.client, HANDLE_DISP_COMMON, dp.NV0073_CTRL_CMD_DP_CTRL, &p) catch |e| switch (e) {
                    error.RmBusy => {
                        if (tries + 1 < dp.RM_TRIES and p.retry_time_ms != 0) {
                            d.x().delayUs(@as(u64, @min(p.retry_time_ms, 500)) * 1000);
                            continue;
                        }
                        return false;
                    },
                    error.RmRefused => return false,
                    else => return e,
                };
                return p.err == 0;
            }
        }

        /// The link down (`r535_dp_release`: trained to no lanes at the
        /// rate it had); what fails is passed over.
        fn linkDown(d: *Self, o: *Output) void {
            const bw = if (o.link) |l| l.rate / 27_000 else 162_000 / 27_000;
            _ = d.train(o, 0, bw) catch {};
            o.link = null;
            o.link_down = false;
        }

        /// The link of an output a head drives looked at, after the
        /// sink's interrupt or a plug (`nouveau_dp_link_check`): its
        /// status read, and where its lanes no longer hold, the sink
        /// woken and the link trained again as it was; if that does not
        /// train, any link that carries the head's mode, with its stream
        /// set up for it. The head, its SOR and its picture are not
        /// touched. A sink that does not answer, or a link that trains
        /// at nothing, marks the output changed and is looked at again
        /// at the next interrupt or plug.
        fn checkLink(d: *Self, i: usize) Error!void {
            const o = d.output(i);
            const l = o.link orelse return;
            const h = o.head orelse return;
            if (!d.heads[h].active) return;
            const bit = @as(u32, 1) << @intCast(i);
            var stat: [dp.LINK_STATUS]u8 = undefined;
            d.dpcdRead(o, dp.DPCD_LANE0_1_STATUS, &stat) catch |e| switch (e) {
                error.AuxFailed, error.RmRefused, error.RmBusy => {
                    d.changed |= bit;
                    return;
                },
                else => return e,
            };
            // A link left down by the last look may read as holding (GSP-RM
            // trained something on the way) with its stream not set up for
            // it: brought up whole.
            if (!o.link_down and dp.channelEqOk(stat, l.lanes)) return;
            d.stats.retrains += 1;
            const up = blk: {
                d.wake(o) catch |e| switch (e) {
                    error.AuxFailed => break :blk false,
                    else => return e,
                };
                if (!o.link_down and try d.trainLink(o, l)) break :blk true;
                d.dpLinkUp(o, h, o.sor.?, d.heads[h].timings, true) catch |e| switch (e) {
                    error.LinkTraining, error.AuxFailed, error.RmRefused, error.RmBusy => break :blk false,
                    else => return e,
                };
                break :blk true;
            };
            o.link_down = !up;
            if (!up) d.changed |= bit;
        }

        /// What changed since the last look: outputs by their index.
        pub fn takeChanged(d: *Self) u32 {
            const c = d.changed;
            d.changed = 0;
            return c;
        }

        fn onHotplug(ctx: *anyopaque, ev: *const rm.PostEvent, data: []const u8) void {
            _ = ev;
            const d: *Self = @ptrCast(@alignCast(ctx));
            if (data.len < @sizeOf(HotplugNotification)) return;
            const n = std.mem.bytesToValue(HotplugNotification, data[0..@sizeOf(HotplugNotification)]);
            const mask = n.plug_display_mask | n.unplug_display_mask;
            for (d.outputs[0..d.n_outputs], 0..) |o, i| {
                const bit = @as(u32, 1) << @intCast(i);
                if (mask & o.displayId() != 0) d.changed |= bit;
                // A sink plugged in again under a head that shows on it
                // (a monitor switched off and on): its link looked at.
                if (n.plug_display_mask & o.displayId() != 0 and o.protocol == .dp and o.link != null) d.dp_check |= bit;
            }
            d.stats.hotplugs += 1;
        }

        /// The sink's interrupt (a short pulse on its hot-plug line: its
        /// link dropped, among other things): the output's link looked at
        /// at the next `poll` (`r535_disp_irq`, `nouveau_dp_irq`).
        fn onDpIrq(ctx: *anyopaque, ev: *const rm.PostEvent, data: []const u8) void {
            _ = ev;
            const d: *Self = @ptrCast(@alignCast(ctx));
            if (data.len < @sizeOf(DpIrqNotification)) return;
            const n = std.mem.bytesToValue(DpIrqNotification, data[0..@sizeOf(DpIrqNotification)]);
            for (d.outputs[0..d.n_outputs], 0..) |o, i| {
                if (n.display_id & o.displayId() != 0 and o.protocol == .dp) d.dp_check |= @as(u32, 1) << @intCast(i);
            }
            d.stats.dp_irqs += 1;
        }

        // Mode sets and flips.

        /// Head `h` set to `t` on output `oi`, showing `s`; waited for.
        /// A failure once the output has its SOR leaves the head off,
        /// its link down and the SOR given back (`darken`), whatever the
        /// head showed before.
        pub fn modeSet(d: *Self, h: u32, oi: usize, t: evo.Timings, s: Surface) Error!void {
            if (!d.headUsable(h) or oi >= d.n_outputs or !evo.validTimings(t) or !s.valid()) return error.BadArgument;
            if (!s.covers(t)) return error.BadArgument;
            const o = d.output(oi);
            if (o.head) |oh| if (oh != h) return error.BadArgument;
            if (d.heads[h].output) |cur| if (cur != oi) return error.BadArgument;
            const proto = try sorProtocol(o, t);
            try d.takeSor(o);
            d.x().stage("modeset.sor");
            var sent = d.heads[h].active;
            d.lightUp(h, oi, o, t, s, proto, &sent) catch |e| {
                d.darken(h, o, sent);
                return e;
            };
        }

        /// The mode set after the SOR is taken; `sent` set once methods
        /// of it went into a channel.
        fn lightUp(d: *Self, h: u32, oi: usize, o: *Output, t: evo.Timings, s: Surface, proto: u32, sent: *bool) Error!void {
            if (o.protocol == .dp) {
                try d.dpLinkUp(o, h, o.sor.?, t, false);
                d.x().stage("modeset.dp_link");
            }
            o.head = @intCast(h);
            d.heads[h].output = @intCast(oi);
            // The flip before it shown first, as before any other update
            // of the window's.
            d.settle(h);

            const c = &d.core.?;
            const r = evo.raster(t);
            sent.* = true;
            try d.emit(c, evo.Core.HEAD_SET_PROCAMP(h), &.{0});
            try d.emit(c, evo.Core.HEAD_SET_CONTROL_OUTPUT_RESOURCE(h), &.{evo.outputResource(t.nhsync, t.nvsync)});
            try d.emit(c, evo.Core.HEAD_SET_DITHER_CONTROL(h), &.{0});
            try d.emit(c, evo.Core.HEAD_SET_DISPLAY_ID(h), &.{o.displayId()});
            try d.emit(c, evo.Core.HEAD_SET_RASTER_SIZE(h), &.{
                evo.xy16(r.width, r.height),
                evo.xy15(r.hsync_end, r.vsync_end),
                evo.xy15(r.hblank_end, r.vblank_end),
                evo.xy15(r.hblank_start, r.vblank_start),
            });
            try d.emit(c, evo.Core.HEAD_SET_CONTROL(h), &.{0});
            const lo: u32 = @truncate(r.hz & 0x7fff_ffff);
            const hi: u32 = @truncate(r.hz >> 31);
            try d.emit(c, evo.Core.HEAD_SET_PIXEL_CLOCK_FREQUENCY(h), &.{lo});
            try d.emit(c, evo.Core.HEAD_SET_PIXEL_CLOCK_FREQUENCY_MAX(h), &.{lo});
            try d.emit(c, evo.Core.HEAD_SET_PIXEL_CLOCK_FREQUENCY_HI(h), &.{ hi, hi });
            try d.emit(c, evo.Core.HEAD_SET_VIEWPORT_SIZE_IN(h), &.{evo.xy15(t.hdisplay, t.vdisplay)});
            try d.emit(c, evo.Core.HEAD_SET_VIEWPORT_SIZE_OUT(h), &.{evo.xy15(t.hdisplay, t.vdisplay)});
            // The identity output table (`headca7d_olut_set`).
            const olut = d.lut.?.addr + evo.LUT_ROOM;
            try d.emit(c, evo.Core.HEAD_SET_SURFACE_ADDRESS_HI_OLUT(h), &.{ evo.addrHi(olut), evo.addrLo(olut, .vram) });
            try d.emit(c, evo.Core.HEAD_SET_OLUT_CONTROL(h), &.{ evo.Core.OLUT_CONTROL, evo.Core.OLUT_FP_NORM_SCALE });
            try d.emit(c, evo.Core.SOR_SET_CONTROL(o.sor.?), &.{evo.sorControl(@as(u32, 1) << @intCast(h), proto)});

            // The window's position from its immediate channel, taken by
            // the window's update; the window's surface, taken by this
            // update of the core's (`nv50_wndw_flush_set`, then the
            // window's and the core's updates).
            const wi = &d.wimms[h].?;
            try d.emit(wi, evo.Wimm.SET_POINT_OUT, &.{0});
            try d.emit(wi, evo.Wimm.UPDATE, &.{evo.Wimm.UPDATE_INTERLOCK_WITH_WINDOW});
            try d.kick(wi);
            const slot = try d.windowImage(h, s, t, true);

            d.x().stage("modeset.methods");
            try d.coreUpdate(@as(u32, 1) << @intCast(2 * h));
            d.x().stage("modeset.core_update");
            const head = &d.heads[h];
            head.active = true;
            head.timings = t;
            head.surface = s;
            head.flip_pending = true;
            head.flip_slot = slot;
            d.stats.mode_sets += 1;
        }

        /// What a mode set that failed left is taken down: the head's
        /// methods undone in an update where any were sent (`sent`), as
        /// far as the channels still take one; then the link down, the
        /// SOR given back, and the head off here whether or not the card
        /// followed.
        fn darken(d: *Self, h: u32, o: *Output, sent: bool) void {
            if (sent) d.headOff(h, o) catch {};
            if (o.protocol == .dp) {
                d.dpcdWrite(o, dp.DPCD_SET_POWER, dp.SET_POWER_D3) catch {};
                d.linkDown(o);
            }
            d.releaseSor(o);
            o.head = null;
            d.heads[h] = .{};
        }

        /// The window of head `h` shows `s` from its next vblank on: sent,
        /// not waited for (`flipDone`, `poll`). The flip before it is
        /// shown first: waited for where it is not yet (nouveau's commits
        /// wait likewise, `nv50_wndw_wait_armed`), so each flip's
        /// notifier says of that flip alone when it was shown.
        pub fn flip(d: *Self, h: u32, s: Surface) Error!void {
            if (!d.headUsable(h) or !s.valid()) return error.BadArgument;
            const head = &d.heads[h];
            if (!head.active) return error.BadArgument;
            if (!s.covers(head.timings)) return error.BadArgument;
            try d.waitFlip(h);
            const slot = try d.windowImage(h, s, head.timings, false);
            head.surface = s;
            head.flip_pending = true;
            head.flip_slot = slot;
            d.stats.flips += 1;
        }

        /// Head `h`'s flip in flight shown: waited for, as long as a
        /// notifier is.
        fn waitFlip(d: *Self, h: u32) Error!void {
            const end = d.x().nowUs() + NOTIFIER_TIMEOUT_US;
            while (!d.flipDone(h)) {
                if (d.x().nowUs() >= end) return error.NotifierTimeout;
                d.x().delayUs(POLL_US);
            }
        }

        /// The same, given up on after its time: for an update that
        /// replaces or ends what the flip showed.
        fn settle(d: *Self, h: u32) void {
            d.waitFlip(h) catch {
                d.heads[h].flip_pending = false;
            };
        }

        /// The window's image methods and its update (`wndwca7e_image_set`,
        /// `wndwc37e_blend_set`, `wndwca7e_ntfy_set`, `wndwc37e_update`),
        /// its notifier set to be written when the image is shown: which.
        fn windowImage(d: *Self, h: u32, s: Surface, t: evo.Timings, with_core: bool) Error!u32 {
            const w = &d.windows[h].?;
            const slot = d.nextWindowNotifier(h);
            const naddr = d.notifierAddr(slot);
            try d.emit(w, evo.Window.SET_SURFACE_ADDRESS_HI_NOTIFIER, &.{ evo.addrHi(naddr), evo.addrLo(naddr, .vram) });
            try d.emit(w, evo.Window.SET_NOTIFIER_CONTROL, &.{evo.Window.NOTIFIER_WRITE});
            try d.emit(w, evo.Window.SET_SURFACE_ADDRESS_HI_ISO, &.{evo.addrHi(s.addr)});
            try d.emit(w, evo.Window.SET_SURFACE_ADDRESS_LO_ISO, &.{evo.addrLo(s.addr, s.target)});
            try d.emit(w, evo.Window.SET_PRESENT_CONTROL, &.{evo.Window.PRESENT_NON_TEARING});
            try d.emit(w, evo.Window.SET_SIZE, &.{ evo.xy16(s.width, s.height), 0, s.format, evo.planarPitch(s.pitch) });
            try d.emit(w, evo.Window.SET_POINT_IN, &.{evo.xy16(s.src_x, s.src_y)});
            try d.emit(w, evo.Window.SET_SIZE_IN, &.{evo.xy16(t.hdisplay, t.vdisplay)});
            try d.emit(w, evo.Window.SET_SIZE_OUT, &.{evo.xy16(t.hdisplay, t.vdisplay)});
            try d.emit(w, evo.Window.SET_COMPOSITION_CONTROL, &.{ evo.Window.compositionDepth(255), evo.Window.CONSTANT_ALPHA_OPAQUE, evo.Window.FACTOR_OPAQUE });
            // The identity input table (`wndwca7e_ilut_set`).
            const ilut = d.lut.?.addr;
            try d.emit(w, evo.Window.SET_SURFACE_ADDRESS_HI_ILUT, &.{ evo.addrHi(ilut), evo.addrLo(ilut, .vram) });
            try d.emit(w, evo.Window.SET_ILUT_CONTROL, &.{evo.Window.ILUT_CONTROL});
            try d.emit(w, evo.Window.SET_INTERLOCK_FLAGS, &.{ if (with_core) evo.Window.INTERLOCK_WITH_CORE else 0, 0 });
            // A mode set's update takes the immediate channel's with it.
            try d.emit(w, evo.Window.UPDATE, &.{evo.Window.UPDATE_RELEASE_ELV | if (with_core) evo.Window.UPDATE_INTERLOCK_WITH_WIN_IMM else 0});
            try d.kick(w);
            return slot;
        }

        /// Whether head `h`'s last flip (or mode set) is shown: its
        /// notifier written, at the vblank it latched at.
        pub fn flipDone(d: *Self, h: u32) bool {
            const head = &d.heads[h];
            if (!head.flip_pending) return true;
            if (evo.notifierStatus(d.notifier(head.flip_slot).*) < evo.NOTIFIER_BEGUN) return false;
            head.flip_pending = false;
            if (head.flips == 0) d.x().stage("modeset.shown");
            head.flips += 1;
            return true;
        }

        /// GSP-RM's messages taken (hot-plugs and the sinks' interrupts
        /// among them), the DisplayPort links they point at looked at,
        /// and the heads whose flips were shown since the last look: by
        /// bit.
        pub fn poll(d: *Self) Error!u32 {
            _ = try d.r.poll();
            while (d.dp_check != 0) {
                const i: usize = @ctz(d.dp_check);
                d.dp_check &= d.dp_check - 1;
                try d.checkLink(i);
            }
            var shown: u32 = 0;
            for (0..d.num_heads) |h| {
                if (d.heads[h].flip_pending and d.flipDone(@intCast(h))) shown |= @as(u32, 1) << @intCast(h);
            }
            return shown;
        }

        /// Head `h` off: its window's surface off, its SOR let go of, on
        /// DisplayPort the sink asleep and the link down too
        /// (`wndwca7e_image_clr`, `nv50_sor_atomic_disable`). When it
        /// fails the head stays as it was here, to be turned off again.
        pub fn disable(d: *Self, h: u32) Error!void {
            if (!d.headUsable(h)) return error.BadArgument;
            const head = &d.heads[h];
            if (!head.active) return;
            const o = d.output(head.output.?);
            // A DisplayPort sink put to sleep first (`nouveau_dp_power_down`).
            if (o.protocol == .dp) d.dpcdWrite(o, dp.DPCD_SET_POWER, dp.SET_POWER_D3) catch {};
            try d.headOff(h, o);
            if (o.protocol == .dp) d.linkDown(o);
            d.releaseSor(o);
            o.head = null;
            head.* = .{};
        }

        /// The methods that turn head `h` off, on output `o`'s SOR, in
        /// one update of the core's with the window's: the window's
        /// surface and table let go of, the SOR's owner, the head's table
        /// and its display cleared. The window's notifier is written when
        /// the window has let go of its surface: waited for, so that the
        /// surface's memory may be given back after.
        fn headOff(d: *Self, h: u32, o: *const Output) Error!void {
            const w = &d.windows[h].?;
            const c = &d.core.?;
            d.settle(h);
            const slot = d.nextWindowNotifier(h);
            const naddr = d.notifierAddr(slot);
            try d.emit(w, evo.Window.SET_SURFACE_ADDRESS_HI_NOTIFIER, &.{ evo.addrHi(naddr), evo.addrLo(naddr, .vram) });
            try d.emit(w, evo.Window.SET_NOTIFIER_CONTROL, &.{evo.Window.NOTIFIER_WRITE});
            try d.emit(w, evo.Window.SET_PRESENT_CONTROL, &.{evo.Window.PRESENT_NON_TEARING});
            try d.emit(w, evo.Window.SET_SURFACE_ADDRESS_LO_ISO, &.{evo.ADDR_DISABLE});
            try d.emit(w, evo.Window.SET_SURFACE_ADDRESS_LO_ILUT, &.{evo.ADDR_DISABLE});
            try d.emit(w, evo.Window.SET_INTERLOCK_FLAGS, &.{ evo.Window.INTERLOCK_WITH_CORE, 0 });
            try d.emit(w, evo.Window.UPDATE, &.{evo.Window.UPDATE_RELEASE_ELV});
            try d.kick(w);
            if (o.sor) |sor| try d.emit(c, evo.Core.SOR_SET_CONTROL(sor), &.{0});
            try d.emit(c, evo.Core.HEAD_SET_SURFACE_ADDRESS_LO_OLUT(h), &.{evo.ADDR_DISABLE});
            try d.emit(c, evo.Core.HEAD_SET_DISPLAY_ID(h), &.{0});
            try d.coreUpdate(@as(u32, 1) << @intCast(2 * h));
            try d.waitNotifier(slot, evo.NOTIFIER_BEGUN);
        }

        /// The output's SOR given back (`r535_outp_release`: nothing to
        /// tell GSP-RM).
        fn releaseSor(d: *Self, o: *Output) void {
            if (o.sor) |sor| d.assigned_sors &= ~(@as(u8, 1) << sor);
            o.sor = null;
        }

        fn headUsable(d: *const Self, h: u32) bool {
            return h < d.num_heads and d.head_mask & (@as(u32, 1) << @intCast(h)) != 0 and d.windows[h] != null and d.wimms[h] != null;
        }

        /// A SOR for output `o`, unless it has one (`r535_outp_acquire`).
        fn takeSor(d: *Self, o: *Output) Error!void {
            if (o.sor != null) return;
            const dev = d.dev.?;
            var a: AssignSor = .{ .display_id = o.displayId(), .sor_exclude_mask = d.assigned_sors };
            try d.r.controlT(dev.client, HANDLE_DISP_COMMON, NV0073_CTRL_CMD_DFP_ASSIGN_SOR, &a);
            for (a.sor_assign_list_with_tag, 0..) |t, i| {
                if (t.display_mask & o.displayId() != 0) {
                    if (d.assigned_sors & (@as(u8, 1) << @intCast(i)) != 0) return error.NoSor;
                    d.assigned_sors |= @as(u8, 1) << @intCast(i);
                    o.sor = @intCast(i);
                    return;
                }
            }
            return error.NoSor;
        }

        // The end.

        /// Every head off and every object let go of, on GSP-RM's side
        /// and in VRAM; what fails is passed over, so that nothing stays
        /// held either way.
        pub fn deinit(d: *Self) void {
            if (d.core != null) {
                for (0..d.num_heads) |h| {
                    if (d.heads[h].active) d.disable(@intCast(h)) catch {};
                }
            }
            if (d.dev) |dev| {
                // The client takes everything under it with it.
                d.r.free(dev.client, dev.client) catch {};
            }
            for (&d.windows, &d.wimms) |*w, *wi| {
                if (w.*) |c| d.vram.free(c.block);
                if (wi.*) |c| d.vram.free(c.block);
                w.* = null;
                wi.* = null;
            }
            if (d.core) |c| d.vram.free(c.block);
            d.core = null;
            if (d.ntfy) |b| d.vram.free(b);
            d.ntfy = null;
            if (d.lut) |b| d.vram.free(b);
            d.lut = null;
            if (d.inst) |b| d.vram.free(b);
            d.inst = null;
            d.dev = null;
            d.common = false;
            d.disp = false;
            d.hotplug_event = null;
            d.irq_event = null;
            d.dp_check = 0;
            d.heads = @splat(.{});
            d.assigned_sors = 0;
        }
    };
}

/// The bytes of an EDID of `n` bytes that are kept: whole blocks, as
/// many as `EDID_KEPT` holds.
pub fn edidKept(n: u32) u32 {
    return @min(n, EDID_KEPT) / 128 * 128;
}

/// The SOR's protocol for `t` on output `o` (`nv50_sor_atomic_enable`):
/// TMDS single link A or B, dual above 165 MHz where the SOR has two;
/// DisplayPort A or B up to what its sink's link carries; what is not
/// written here refused.
pub fn sorProtocol(o: *const Output, t: evo.Timings) Error!u32 {
    switch (o.protocol) {
        .tmds => {
            if (t.clock > TMDS_MAX_KHZ) return error.Unsupported;
            return switch (o.or_protocol) {
                OR_PROTOCOL_SOR_SINGLE_TMDS_B => evo.Core.PROTOCOL_SINGLE_TMDS_B,
                OR_PROTOCOL_SOR_DUAL_TMDS => if (t.clock >= TMDS_SINGLE_KHZ) evo.Core.PROTOCOL_DUAL_TMDS else evo.Core.PROTOCOL_SINGLE_TMDS_A,
                else => evo.Core.PROTOCOL_SINGLE_TMDS_A,
            };
        },
        .dp => {
            if (o.sink.lanes == 0 or t.clock > o.sink.maxKhz()) return error.Unsupported;
            return if (o.or_protocol == OR_PROTOCOL_SOR_DP_B) evo.Core.PROTOCOL_DP_B else evo.Core.PROTOCOL_DP_A;
        },
        .none => return error.Unsupported,
    }
}
