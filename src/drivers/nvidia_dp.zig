//! DisplayPort on the GB20x over GSP-RM: the controls and what goes into
//! them. GSP-RM trains the link (it talks to the sink over AUX itself
//! while it does) and sets up the SOR's stream; the driver reads the
//! sink's DPCD and EDID over AUX, picks the link's lanes and rate, and
//! works out the stream's watermark and blanking symbols. SST only: no
//! MST, no DSC, 8 bits a colour. A deferred AUX transaction is tried as
//! often as the DRM core tries one; a sink that adjusts the drive after
//! training is granted that, and what it asks for goes on to GSP-RM
//! (`NV0073_CTRL_CMD_DP_SET_LANE_DATA`); the link's status says whether
//! its lanes still hold.
//!
//! Written from nouveau's GSP-RM DisplayPort (`rm/r535/disp.c`:
//! `r535_dp_aux_xfer`, `r535_dp_train_target`, `r535_dp_release`,
//! `r535_dp_sst`, `r535_dp_get_caps`; `nouveau_dp.c`'s probe and link
//! choice; `dispnv50/disp.c`'s `nv50_sor_dp_watermark_sst`, NVIDIA's DP
//! library's formula), with the parameter structures as NVIDIA's
//! open-gpu-kernel-modules has them at 570.144 (`ctrl0073dp.h`,
//! `ctrl0073common.h`; sizes checked at compile time). Used by
//! `nvidia_disp.zig`.

const std = @import("std");
const evo = @import("nvidia_evo.zig");

pub const NV0073_CTRL_CMD_DP_AUXCH_CTRL: u32 = 0x0073_1341;
pub const NV0073_CTRL_CMD_DP_CTRL: u32 = 0x0073_1343;
pub const NV0073_CTRL_CMD_DP_SET_LANE_DATA: u32 = 0x0073_1346;
pub const NV0073_CTRL_CMD_DP_CONFIG_STREAM: u32 = 0x0073_1362;
pub const NV0073_CTRL_CMD_DP_GET_CAPS: u32 = 0x0073_1369;

/// `NV0073_CTRL_DP_AUXCH_CTRL_PARAMS`: one AUX transaction of up to 16
/// bytes, `size` one less than the bytes.
pub const AUX_MAX = 16;
pub const AuxCtrl = extern struct {
    sub_device_instance: u32 = 0,
    display_id: u32,
    addr_only: u8 = 0,
    cmd: u32,
    addr: u32,
    data: [AUX_MAX]u8 = @splat(0),
    size: u32 = 0,
    reply_type: u32 = 0,
    retry_time_ms: u32 = 0,
};

/// `cmd`: native AUX or I2C over AUX (bit 3), I2C's middle-of-transaction
/// (bit 2), read or write (1:0); as the DP spec's request field.
pub const AUX_TYPE_AUX: u32 = 1 << 3;
pub const AUX_I2C_MOT: u32 = 1 << 2;
pub const AUX_REQ_WRITE: u32 = 0;
pub const AUX_REQ_READ: u32 = 1;
pub const AUX_REPLY_ACK: u32 = 0;
pub const AUX_REPLY_DEFER: u32 = 2;
pub const AUX_REPLY_I2C_DEFER: u32 = 8;

/// How often a transaction the sink defers is tried, and how long apart
/// (the DRM core's `drm_dp_dpcd_access` and `drm_dp_i2c_do_msg`): 32
/// times for a native one; 7 for I2C, and once more for each of up to 7
/// answers that the I2C side wants time.
pub const AUX_NATIVE_TRIES: u32 = 32;
pub const AUX_I2C_TRIES: u32 = 7;
pub const AUX_I2C_DEFERS: u32 = 7;
pub const AUX_RETRY_US: u64 = 500;
/// How often GSP-RM is asked again when it says the sink wants time
/// (`r535_dp_aux_xfer`, `r535_dp_train_target`).
pub const RM_TRIES: u32 = 3;

/// `NV0073_CTRL_DP_CTRL_PARAMS`: the link trained to `data`'s lanes and
/// rate (or turned off, with no lanes).
pub const DpCtrl = extern struct {
    sub_device_instance: u32 = 0,
    display_id: u32,
    cmd: u32,
    data: u32,
    err: u32 = 0,
    retry_time_ms: u32 = 0,
    eight_lane_dpcd_base_addr: u32 = 0,
};

pub const CMD_SET_LANE_COUNT: u32 = 1 << 0;
pub const CMD_SET_LINK_BW: u32 = 1 << 1;
pub const CMD_SET_FORMAT_MODE_MST: u32 = 1 << 4;
pub const CMD_SET_ENHANCED_FRAMING: u32 = 1 << 7;
pub const CMD_POST_LT_ADJ_REQ_GRANTED: u32 = 1 << 10;
pub const CMD_TRAIN_PHY_REPEATER: u32 = 1 << 13;

/// `data`: lanes (4:0), the rate in 0.27 Gb/s units (15:8), the target
/// (22:19: 0 the sink, then the repeaters).
pub fn ctrlData(lanes: u32, bw: u32) u32 {
    return (lanes & 0x1f) | (bw & 0xff) << 8;
}

/// `NV0073_CTRL_DP_LANE_DATA_PARAMS`: each lane's pre-emphasis (1:0) and
/// drive current (3:2), as the sink asks for them after training.
pub const MAX_LANE_DATA = 8;
pub const LaneData = extern struct {
    sub_device_instance: u32 = 0,
    display_id: u32,
    num_lanes: u32,
    data: [MAX_LANE_DATA]u32 = @splat(0),
};

pub fn laneData(pre_emphasis: u32, drive: u32) u32 {
    return (pre_emphasis & 3) | (drive & 3) << 2;
}

/// `NV0073_CTRL_CMD_DP_CONFIG_STREAM_PARAMS`.
pub const ConfigStream = extern struct {
    sub_device_instance: u32 = 0,
    head: u32,
    sor_index: u32,
    dp_link: u32,
    enable_override: u8 = 1,
    mst: u8 = 0,
    single_head_multistream_mode: u32 = 0,
    hblank_sym: u32,
    vblank_sym: u32,
    color_format: u32 = 0,
    enable_two_head_one_or: u8 = 0,
    mst_params: extern struct {
        slot_start: u32 = 0,
        slot_end: u32 = 0,
        pbn: u32 = 0,
        timeslice: u32 = 0,
        send_act: u8 = 0,
        single_head_mst_pipeline: u32 = 0,
        enable_audio_over_right_panel: u8 = 0,
    } = .{},
    sst: extern struct {
        enhanced_framing: u8,
        tu_size: u32 = TU_SIZE,
        water_mark: u32,
        enable_audio_over_right_panel: u8 = 0,
    },
};

pub const TU_SIZE: u32 = 64;

/// `NV0073_CTRL_CMD_DSC_CAP_PARAMS`.
pub const DscCaps = extern struct {
    dsc_supported: u8 = 0,
    encoder_color_format_mask: u32 = 0,
    line_buffer_size_kb: u32 = 0,
    rate_buffer_size_kb: u32 = 0,
    bits_per_pixel_precision: u32 = 0,
    max_num_hzt_slices: u32 = 0,
    line_buffer_bit_depth: u32 = 0,
};

/// `NV0073_CTRL_CMD_DP_GET_CAPS_PARAMS`, of every SOR (`sor_index` ~0).
pub const GetCaps = extern struct {
    sub_device_instance: u32 = 0,
    sor_index: u32 = 0xffff_ffff,
    max_link_rate: u32 = 0,
    dp_versions_supported: u32 = 0,
    uhbr_supported_by_gpu: u32 = 0,
    min_pclk_for_compressed: u32 = 0,
    multistream_supported: u8 = 0,
    sc_enabled: u8 = 0,
    increased_watermark_limits: u8 = 0,
    pc2_disabled: u8 = 0,
    single_head_mst_supported: u8 = 0,
    fec_supported: u8 = 0,
    train_phy_repeater: u8 = 0,
    override_link_bw: u8 = 0,
    use_rg_flush_sequence: u8 = 0,
    support_dp_down_spread: u8 = 0,
    dsc: DscCaps = .{},
};

/// `max_link_rate` (2:0): 1 for 1.62, 2 for 2.7, 3 for 5.4, 4 for 8.1
/// Gb/s a lane.
pub const CAPS_RATE_1_62: u32 = 1;
pub const CAPS_RATE_2_70: u32 = 2;
pub const CAPS_RATE_5_40: u32 = 3;
pub const CAPS_RATE_8_10: u32 = 4;

comptime {
    std.debug.assert(@sizeOf(AuxCtrl) == 48);
    std.debug.assert(@offsetOf(AuxCtrl, "data") == 20);
    std.debug.assert(@sizeOf(DpCtrl) == 28);
    std.debug.assert(@sizeOf(LaneData) == 44);
    std.debug.assert(@sizeOf(ConfigStream) == 84);
    std.debug.assert(@offsetOf(ConfigStream, "hblank_sym") == 24);
    std.debug.assert(@offsetOf(ConfigStream, "mst_params") == 40);
    std.debug.assert(@offsetOf(ConfigStream, "sst") == 68);
    std.debug.assert(@sizeOf(GetCaps) == 64);
    std.debug.assert(@offsetOf(GetCaps, "dsc") == 36);
}

/// The highest rate a lane of the GPU's runs at, in kHz of the link's
/// symbol clock (0 when GSP-RM says none).
pub fn capsRateKhz(max_link_rate: u32) u32 {
    return switch (max_link_rate & 7) {
        CAPS_RATE_1_62 => 162_000,
        CAPS_RATE_2_70 => 270_000,
        CAPS_RATE_5_40 => 540_000,
        CAPS_RATE_8_10 => 810_000,
        else => 0,
    };
}

// The sink's DPCD.

pub const DPCD_REV: u32 = 0x000;
pub const DPCD_MAX_LINK_RATE: u32 = 0x001;
pub const DPCD_MAX_LANE_COUNT: u32 = 0x002;
pub const DPCD_MAX_DOWNSPREAD: u32 = 0x003;
pub const DPCD_TRAINING_AUX_RD_INTERVAL: u32 = 0x00e;
pub const DPCD_LANE_COUNT_SET: u32 = 0x101;
pub const DPCD_LANE0_1_STATUS: u32 = 0x202;
pub const DPCD_SET_POWER: u32 = 0x600;
/// The receiver's capabilities again, as a sink of DisplayPort 1.3 and
/// later has them (`DP_DP13_DPCD_REV`): what it can do where the ones at
/// 0 say less for older sources.
pub const DPCD_EXT_REV: u32 = 0x2200;
/// The receiver's capabilities read at a probe (`DP_RECEIVER_CAP_SIZE`).
pub const DPCD_CAPS = 15;
/// The link's status (`DP_LINK_STATUS_SIZE`, from `LANE0_1_STATUS` on):
/// two bytes of the lanes' states, the alignment, the sink's status, two
/// bytes of what each lane asks its drive to be.
pub const LINK_STATUS = 6;
pub const LANE_COUNT_MASK: u8 = 0x1f;
/// `MAX_LANE_COUNT`: the sink adjusts the drive after training.
pub const POST_LT_ADJ_REQ_SUPPORTED: u8 = 0x20;
pub const ENHANCED_FRAME_CAP: u8 = 0x80;
/// `MAX_DOWNSPREAD`: the sink trains with pattern 4.
pub const TPS4_SUPPORTED: u8 = 0x80;
/// `TRAINING_AUX_RD_INTERVAL`: the capabilities at `DPCD_EXT_REV` are there.
pub const EXTENDED_RECEIVER_CAP_PRESENT: u8 = 0x80;
/// `LANE_COUNT_SET`: the source lets the sink adjust the drive.
pub const POST_LT_ADJ_REQ_GRANTED: u8 = 0x20;
/// A lane's state, four bits a lane: clock recovered, equalized, locked.
pub const LANE_CR_DONE: u8 = 0x1;
pub const LANE_CHANNEL_EQ_DONE: u8 = 0x2;
pub const LANE_SYMBOL_LOCKED: u8 = 0x4;
pub const CHANNEL_EQ_BITS: u8 = LANE_CR_DONE | LANE_CHANNEL_EQ_DONE | LANE_SYMBOL_LOCKED;
/// `LANE_ALIGN_STATUS_UPDATED`: the lanes aligned; the sink still
/// adjusting the drive.
pub const INTERLANE_ALIGN_DONE: u8 = 0x01;
pub const POST_LT_ADJ_REQ_IN_PROGRESS: u8 = 0x02;
pub const SET_POWER_MASK: u8 = 0x07;
pub const SET_POWER_D0: u8 = 1;
pub const SET_POWER_D3: u8 = 2;
/// Where an EDID is over I2C, and its segment pointer.
pub const DDC_EDID: u32 = 0x50;
pub const DDC_SEGMENT: u32 = 0x30;

/// The rates nouveau tries, highest first (kHz of the symbol clock).
pub const RATES = [_]u32{ 810_000, 540_000, 270_000, 162_000 };
pub const MAX_LANES: u32 = 4;

/// The capabilities to go by, of the ones at 0 (`base`) and the ones at
/// `DPCD_EXT_REV` (`ext`), as the DRM core's
/// `drm_dp_read_extended_dpcd_caps`: the extended ones unless their
/// revision is below the base ones'.
pub fn extendedCaps(base: [DPCD_CAPS]u8, ext: [DPCD_CAPS]u8) [DPCD_CAPS]u8 {
    return if (base[DPCD_REV] > ext[DPCD_REV]) base else ext;
}

/// Whether `lanes` lanes of a link whose status is `status` carry
/// symbols (the DRM core's `drm_dp_channel_eq_ok`): aligned, and each
/// lane's clock recovered, equalized and locked.
pub fn channelEqOk(status: [LINK_STATUS]u8, lanes: u32) bool {
    if (status[2] & INTERLANE_ALIGN_DONE == 0) return false;
    var l: u32 = 0;
    while (l < lanes and l < MAX_LANES) : (l += 1) {
        const s = status[l >> 1] >> @intCast((l & 1) * 4);
        if (s & CHANNEL_EQ_BITS != CHANNEL_EQ_BITS) return false;
    }
    return true;
}

/// What lane `lane` asks its drive to be, of a link's status: the
/// voltage swing (1:0 of its four bits) and the pre-emphasis (3:2).
pub fn adjustRequest(status: [LINK_STATUS]u8, lane: u32) struct { drive: u32, pre_emphasis: u32 } {
    const s = status[4 + (lane >> 1)] >> @intCast((lane & 1) * 4);
    return .{ .drive = s & 3, .pre_emphasis = (s >> 2) & 3 };
}

/// What a sink and the GPU can do together: lanes and the highest rate.
pub const Sink = struct {
    dpcd: [DPCD_CAPS]u8 = @splat(0),
    lanes: u32 = 0,
    max_rate: u32 = 0,

    /// From the DPCD read at a probe and the GPU's highest rate.
    pub fn of(dpcd: [DPCD_CAPS]u8, gpu_rate: u32) Sink {
        const sink_rate = @as(u32, dpcd[DPCD_MAX_LINK_RATE]) * 27_000;
        return .{
            .dpcd = dpcd,
            .lanes = @min(dpcd[DPCD_MAX_LANE_COUNT] & LANE_COUNT_MASK, MAX_LANES),
            .max_rate = @min(sink_rate, gpu_rate),
        };
    }

    pub fn enhancedFraming(s: *const Sink) bool {
        return s.dpcd[DPCD_MAX_LANE_COUNT] & ENHANCED_FRAME_CAP != 0;
    }

    /// Whether the sink adjusts the drive after training and is let to
    /// (`nouveau_dp_train_link`): it says so and has no pattern 4.
    pub fn postLtAdjust(s: *const Sink) bool {
        return s.dpcd[DPCD_MAX_LANE_COUNT] & POST_LT_ADJ_REQ_SUPPORTED != 0 and
            s.dpcd[DPCD_MAX_DOWNSPREAD] & TPS4_SUPPORTED == 0;
    }

    /// Whether the capabilities at `DPCD_EXT_REV` are to be read.
    pub fn hasExtendedCaps(dpcd: [DPCD_CAPS]u8) bool {
        return dpcd[DPCD_TRAINING_AUX_RD_INTERVAL] & EXTENDED_RECEIVER_CAP_PRESENT != 0;
    }

    /// The highest pixel clock (kHz) the link carries at 24 bits a pixel.
    pub fn maxKhz(s: *const Sink) u32 {
        return @intCast(@as(u64, s.lanes) * s.max_rate / 3);
    }
};

pub const Link = struct { lanes: u32, rate: u32 };

/// The links to try for a mode of `khz`, in nouveau's order: the most
/// lanes first, halved; at each the highest rate first; only those that
/// carry the mode. Written into `out`; how many.
pub fn linkChoices(s: *const Sink, khz: u32, out: *[RATES.len * 3]Link) usize {
    const need = @as(u64, khz) * 3;
    var n: usize = 0;
    var lanes = s.lanes;
    while (lanes != 0) : (lanes >>= 1) {
        if (lanes != 1 and lanes != 2 and lanes != 4) continue;
        for (RATES) |rate| {
            if (rate > s.max_rate) continue;
            if (@as(u64, rate) * lanes >= need) {
                out[n] = .{ .lanes = lanes, .rate = rate };
                n += 1;
            }
        }
    }
    return n;
}

/// `DP_CTRL`'s command for training a link to sink `s`
/// (`r535_dp_train_target` for the sink itself).
pub fn trainCmd(s: *const Sink) u32 {
    var cmd = CMD_SET_LANE_COUNT | CMD_SET_LINK_BW | CMD_TRAIN_PHY_REPEATER;
    if (s.enhancedFraming()) cmd |= CMD_SET_ENHANCED_FRAMING;
    if (s.postLtAdjust()) cmd |= CMD_POST_LT_ADJ_REQ_GRANTED;
    return cmd;
}

/// The stream's settings for SST.
pub const Sst = struct { watermark: u32, hblank_sym: u32, vblank_sym: u32 };

const WATERMARK_ADJUST: u64 = 2;
const WATERMARK_LIMIT: u64 = 20;
const INCREASED_WATERMARK_ADJUST: u64 = 8;
const INCREASED_WATERMARK_LIMIT: u64 = 22;
pub const WATERMARK_MAX: u32 = 39;

/// The watermark and the symbols in the blanking for mode `t` on link
/// `l` (NVIDIA's DP library's SST formula, as nouveau's
/// `nv50_sor_dp_watermark_sst`, at 24 bits a pixel without DSC); null
/// when the link cannot carry it.
pub fn sst(t: evo.Timings, l: Link, enhanced_framing: bool, increased_wm: bool) ?Sst {
    const depth: u64 = 24;
    const p: u64 = 100_000;
    const lanes: u64 = l.lanes;
    const link_hz: u64 = @as(u64, l.rate) * 1000;
    const pclk: u64 = @as(u64, t.clock) * 1000;
    const surface: u64 = t.hdisplay;
    const raster: u64 = t.htotal;
    if (lanes == 0 or link_hz == 0 or pclk == 0 or raster <= surface) return null;
    const adjust = if (increased_wm) INCREASED_WATERMARK_ADJUST else WATERMARK_ADJUST;
    const minimum = if (increased_wm) INCREASED_WATERMARK_LIMIT else WATERMARK_LIMIT;

    if (pclk * depth >= 8 * link_hz * lanes) return null;
    const ratio = pclk * depth * p / (8 * link_hz * lanes);
    if (p < ratio) return null;
    const wm_frac = ratio * TU_SIZE * (p - ratio) / p;
    var wm = adjust + (2 * (depth * p / (8 * lanes)) + wm_frac) / p;
    const symbols_per_line = surface * depth / (8 * lanes);
    if (wm > WATERMARK_MAX or wm > symbols_per_line) return null;
    if (wm < minimum) wm = minimum;

    // Bits for BS/BE and padding, enhanced framing's, VBID/MVID/MAUD
    // four times, and the pixels steered to the lanes.
    var blanking: u64 = 3 * 8 * lanes + (if (enhanced_framing) 3 * 8 * lanes else 0);
    blanking += 3 * 8 * 4;
    const remain = surface % lanes;
    if (remain != 0) blanking += (lanes - remain) * depth;
    const blank_clocks = blanking * p / (8 * lanes);
    const min_hblank = blank_clocks * pclk / link_hz / p + 12;
    if (min_hblank > raster - surface) return null;
    if (surface <= 60) return null;

    const lane_extra: i64 = switch (l.lanes) {
        1 => 9,
        2 => 6,
        else => 3,
    };
    const hb: i64 = @as(i64, @intCast((raster - surface - min_hblank) * link_hz / pclk)) - 1 - 3 - lane_extra;
    const v_extra: i64 = switch (l.lanes) {
        1 => 39,
        2 => 21,
        else => 12,
    };
    const vb: i64 = if (surface < 40) 0 else @as(i64, @intCast((surface - 40) * link_hz / pclk)) - 1 - v_extra;
    return .{
        .watermark = @intCast(wm),
        .hblank_sym = @intCast(@max(hb, 0)),
        .vblank_sym = @intCast(@max(vb, 0)),
    };
}

/// The lowest watermark GSP-RM takes (for the model's check).
pub fn watermarkMin(increased_wm: bool) u32 {
    return @intCast(if (increased_wm) INCREASED_WATERMARK_LIMIT else WATERMARK_LIMIT);
}
