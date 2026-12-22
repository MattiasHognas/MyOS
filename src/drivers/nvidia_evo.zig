//! The GB20x display's channels as the driver writes them: the methods
//! of the core channel (`GB202_DISP_CORE_CHANNEL_DMA`, class 0xca7d), of
//! a window channel (`GB202_DISP_WINDOW_CHANNEL_DMA`, 0xca7e) and of a
//! window's immediate channel (`GB202_DISP_WINDOW_IMM_CHANNEL_DMA`,
//! 0xca7b), the fields of the ones the driver sends, and the push buffer
//! they go through. Pure: no register access, no RM; tested on the host.
//!
//! Written from NVIDIA's class headers as nouveau carries them
//! (`include/nvhw/class/clca7d.h`, `clca7e.h`, `clc37e.h`, `clc37b.h`,
//! `clc97b.h`, `cl507c.h` and `clc37d.h` for the notifier), and from what
//! nouveau's `dispnv50` sends of them (`coreca7d.c`, `headca7d.c`,
//! `wndwca7e.c`, `wndwc37e.c`, `wimmc37b.c`, `corec37d.c`, `sorc37d.c`,
//! and `head.c` for a mode's raster).
//!
//! A push buffer is a ring of 32-bit words in VRAM the channel fetches:
//! each method a header word (opcode in 31:29, the count of data words
//! in 27:18, the method's byte offset in 15:2) and its data, the methods
//! after it at consecutive offsets; a jump (opcode 1) back to the start
//! when the end is near. The channel's `PUT` (its user area, offset 0)
//! says where the driver's words end, its `GET` (offset 4) how far the
//! channel has read; both byte offsets, below 4 KiB.

const std = @import("std");
const regs = @import("nvidia_regs.zig");

/// The classes.
pub const GB202_DISP: u32 = 0xca70;
pub const GB202_DISP_CAPS: u32 = 0xca73;
pub const GB202_DISP_WINDOW_IMM_CHANNEL_DMA: u32 = 0xca7b;
pub const GB202_DISP_CORE_CHANNEL_DMA: u32 = 0xca7d;
pub const GB202_DISP_WINDOW_CHANNEL_DMA: u32 = 0xca7e;

/// The channels' user areas in BAR 0 (nouveau's `r535_chan_user`): the
/// core's one, each window's and each immediate channel's by instance.
pub const USER_CORE: u32 = regs.DISP_USER_CORE;
pub const USER_WINDOW: u32 = regs.DISP_USER_WINDOW;
pub const USER_WIMM: u32 = regs.DISP_USER_WIMM;
pub const USER_STRIDE: u32 = regs.DISP_USER_STRIDE;
/// `PUT` and `GET` in a user area.
pub const PUT: u32 = 0x0;
pub const GET: u32 = 0x4;

/// The most windows the class has (`WINDOW_SET_*` and the window
/// channels' instances): 32. The driver sets up two to a head.
pub const MAX_WINDOWS = 32;
pub const MAX_HEADS = 8;

/// A push buffer's bytes: 4 KiB, all `PUT` and `GET` reach (11:2).
pub const PUSH_SIZE: u32 = regs.DISP_PUSH_SIZE;
pub const PUSH_WORDS: u32 = PUSH_SIZE / 4;

pub fn userCore() u32 {
    return USER_CORE;
}
pub fn userWindow(i: u32) u32 {
    return USER_WINDOW + i * USER_STRIDE;
}
pub fn userWimm(i: u32) u32 {
    return USER_WIMM + i * USER_STRIDE;
}

// The push buffer's words.

pub const OPCODE_METHOD: u32 = 0;
pub const OPCODE_JUMP: u32 = 1;
pub const OPCODE_NONINC_METHOD: u32 = 2;

/// A method's header: `n` data words for consecutive methods from
/// `mthd` on.
pub fn header(mthd: u32, n: u32) u32 {
    std.debug.assert(mthd & 3 == 0 and mthd <= 0xfffc and n < 1024);
    return OPCODE_METHOD << 29 | n << 18 | mthd;
}

/// A jump to byte offset `to` of the push buffer.
pub fn jump(to: u32) u32 {
    return OPCODE_JUMP << 29 | (to & 0xfffc);
}

pub fn opcode(word: u32) u32 {
    return word >> 29;
}
pub fn count(word: u32) u32 {
    return (word >> 18) & 0x3ff;
}
pub fn offset(word: u32) u32 {
    return word & 0xfffc;
}

// The notifier a channel writes (`NV_DISP_NOTIFIER`, 16 bytes): its
// first word's status in 31:30.

pub const NOTIFIER_SIZE: u32 = 16;
pub const NOTIFIER_NOT_BEGUN: u32 = 0;
pub const NOTIFIER_BEGUN: u32 = 1;
pub const NOTIFIER_FINISHED: u32 = 2;

pub fn notifierStatus(word0: u32) u32 {
    return word0 >> 30;
}

/// A surface's address split as the `SET_SURFACE_ADDRESS_HI_*` and
/// `_LO_*` methods take it: the low word's address bits 31:4, the
/// target in 3:2, the kind in 1 (the ISO surface's), enable in 0.
pub const Target = enum(u32) {
    /// The card's own memory.
    vram = 1,
    /// System memory, read through PCI coherently.
    pci_coherent = 3,
};

pub fn addrHi(addr: u64) u32 {
    return @truncate(addr >> 32);
}

/// The low word, `addr` 16-byte aligned, pitch-linear, enabled.
pub fn addrLo(addr: u64, target: Target) u32 {
    std.debug.assert(addr & 0xf == 0);
    return (@as(u32, @truncate(addr)) & 0xffff_fff0) | @backingInt(target) << 2 | 1;
}

/// The low word that turns a surface off.
pub const ADDR_DISABLE: u32 = 0;

// The look-up tables: a header of 0x20 bytes (four entries' room), then
// 1024 entries of red, green and blue in 16 bits each (8 bytes an
// entry) and the last entry once more, which interpolation reads.

pub const LUT_ENTRIES = 1024;
pub const LUT_HEADER = 0x20;
pub const LUT_BYTES = LUT_HEADER + (LUT_ENTRIES + 1) * 8;
/// A table's room in VRAM.
pub const LUT_ROOM = 0x3000;
/// A table's size as its control method is told: the header as four
/// entries, the entries, the one after.
pub const LUT_SIZE: u32 = 4 + LUT_ENTRIES + 1;
pub const LUT_MODE_DIRECT10: u32 = 2;

/// An unsigned 0.16 fixed-point value as the half-precision float a
/// window's table holds (nouveau's `fixedU0_16_FP16`).
pub fn fp16(fixed: u16) u16 {
    if (fixed == 0) return 0;
    var f = fixed;
    var exp: i32 = 14;
    while (f & 0x8000 == 0) : (exp -= 1) f <<= 1;
    const man: i32 = @intCast(((@as(u32, f) << 1) & 0xffc0) >> 6);
    return @truncate(@as(u32, @bitCast(exp * 1024 | man)));
}

pub const LutKind = enum { fp16, fixed };

/// The table that changes nothing (`nv50_lut_load` without a table of
/// the program's): entry i is i / 1024, as a float for a window's
/// (`wndwc57e_ilut_load`), as 16 bits for a head's (`headc57d_olut_load`).
pub fn identityLut(bytes: []u8, kind: LutKind) void {
    std.debug.assert(bytes.len >= LUT_BYTES);
    @memset(bytes[0..LUT_BYTES], 0);
    var i: usize = 0;
    while (i <= LUT_ENTRIES) : (i += 1) {
        const n: u16 = @intCast(@as(u32, @min(i, LUT_ENTRIES - 1)) << 6);
        const v = if (kind == .fp16) fp16(n) else n;
        const e = bytes[LUT_HEADER + i * 8 ..][0..8];
        std.mem.writeInt(u16, e[0..2], v, .little);
        std.mem.writeInt(u16, e[2..4], v, .little);
        std.mem.writeInt(u16, e[4..6], v, .little);
    }
}

// The core channel's methods (class 0xca7d).

pub const Core = struct {
    pub const UPDATE: u32 = 0x0200;
    pub const SET_NOTIFIER_CONTROL: u32 = 0x020c;
    pub const SET_INTERLOCK_FLAGS: u32 = 0x0218;
    pub const SET_WINDOW_INTERLOCK_FLAGS: u32 = 0x021c;
    pub const SET_SURFACE_ADDRESS_HI_NOTIFIER: u32 = 0x0260;
    pub const SET_SURFACE_ADDRESS_LO_NOTIFIER: u32 = 0x0264;

    pub fn SOR_SET_CONTROL(sor: u32) u32 {
        return 0x0300 + sor * 0x20;
    }
    pub fn WINDOW_SET_CONTROL(w: u32) u32 {
        return 0x1000 + w * 0x80;
    }
    pub fn WINDOW_SET_WINDOW_FORMAT_USAGE_BOUNDS(w: u32) u32 {
        return 0x1004 + w * 0x80;
    }
    pub fn WINDOW_SET_WINDOW_ROTATED_FORMAT_USAGE_BOUNDS(w: u32) u32 {
        return 0x1008 + w * 0x80;
    }
    pub fn WINDOW_SET_WINDOW_USAGE_BOUNDS(w: u32) u32 {
        return 0x1010 + w * 0x80;
    }
    pub fn WINDOW_SET_PHYSICAL(w: u32) u32 {
        return 0x1014 + w * 0x80;
    }
    pub fn HEAD_SET_SURFACE_ADDRESS_HI_OLUT(h: u32) u32 {
        return 0x2158 + h * 0x800;
    }
    pub fn HEAD_SET_SURFACE_ADDRESS_LO_OLUT(h: u32) u32 {
        return 0x215c + h * 0x800;
    }
    pub fn HEAD_SET_OLUT_CONTROL(h: u32) u32 {
        return 0x2280 + h * 0x800;
    }
    pub fn HEAD_SET_OLUT_FP_NORM_SCALE(h: u32) u32 {
        return 0x2284 + h * 0x800;
    }
    /// `HEAD_SET_OLUT_CONTROL` as nouveau's `headc57d_olut` sets it:
    /// interpolated (0), not mirrored, direct with 10 bits of index
    /// (3:2), its size (18:8); and the scale that goes with it.
    pub const OLUT_CONTROL: u32 = 1 | LUT_MODE_DIRECT10 << 2 | LUT_SIZE << 8;
    pub const OLUT_FP_NORM_SCALE: u32 = 0xffff_ffff;
    pub fn HEAD_SET_PROCAMP(h: u32) u32 {
        return 0x2000 + h * 0x800;
    }
    pub fn HEAD_SET_CONTROL_OUTPUT_RESOURCE(h: u32) u32 {
        return 0x2004 + h * 0x800;
    }
    pub fn HEAD_SET_CONTROL(h: u32) u32 {
        return 0x2008 + h * 0x800;
    }
    pub fn HEAD_SET_PIXEL_CLOCK_FREQUENCY(h: u32) u32 {
        return 0x200c + h * 0x800;
    }
    pub fn HEAD_SET_DITHER_CONTROL(h: u32) u32 {
        return 0x2018 + h * 0x800;
    }
    pub fn HEAD_SET_DISPLAY_ID(h: u32) u32 {
        return 0x2020 + h * 0x800;
    }
    pub fn HEAD_SET_PIXEL_CLOCK_FREQUENCY_MAX(h: u32) u32 {
        return 0x2028 + h * 0x800;
    }
    pub fn HEAD_SET_HEAD_USAGE_BOUNDS(h: u32) u32 {
        return 0x2030 + h * 0x800;
    }
    pub fn HEAD_SET_VIEWPORT_SIZE_IN(h: u32) u32 {
        return 0x204c + h * 0x800;
    }
    pub fn HEAD_SET_VIEWPORT_SIZE_OUT(h: u32) u32 {
        return 0x2058 + h * 0x800;
    }
    pub fn HEAD_SET_TILE_MASK(h: u32) u32 {
        return 0x2060 + h * 0x800;
    }
    pub fn HEAD_SET_RASTER_SIZE(h: u32) u32 {
        return 0x2064 + h * 0x800;
    }
    pub fn HEAD_SET_RASTER_SYNC_END(h: u32) u32 {
        return 0x2068 + h * 0x800;
    }
    pub fn HEAD_SET_RASTER_BLANK_END(h: u32) u32 {
        return 0x206c + h * 0x800;
    }
    pub fn HEAD_SET_RASTER_BLANK_START(h: u32) u32 {
        return 0x2070 + h * 0x800;
    }
    pub fn HEAD_SET_PIXEL_CLOCK_FREQUENCY_HI(h: u32) u32 {
        return 0x20c0 + h * 0x800;
    }
    pub fn HEAD_SET_PIXEL_CLOCK_FREQUENCY_HI_MAX(h: u32) u32 {
        return 0x20c4 + h * 0x800;
    }
    pub fn TILE_SET_TILE_SIZE(t: u32) u32 {
        return 0x6000 + t * 0x200;
    }

    /// `UPDATE`: release the elevated-latency state, nothing special.
    pub const UPDATE_RELEASE_ELV: u32 = 1;
    /// `SET_NOTIFIER_CONTROL`: write the notifier on the next update.
    pub const NOTIFY_ENABLE: u32 = 1 << 12;
    /// `WINDOW_SET_CONTROL`: the window's owner head (3:0); 0xf none.
    pub const OWNER_NONE: u32 = 0xf;
    /// `WINDOW_SET_WINDOW_FORMAT_USAGE_BOUNDS`: packed RGB of 1, 2, 4
    /// and 8 bytes a pixel.
    pub const FORMATS_RGB_PACKED: u32 = 0xf;
    /// `WINDOW_SET_WINDOW_USAGE_BOUNDS`: up to 0x7fff pixels a line, the
    /// input LUT allowed, two scaler taps, no upscaling.
    pub const WINDOW_USAGE: u32 = 0x7fff | 1 << 16 | 1 << 20;
    /// `HEAD_SET_HEAD_USAGE_BOUNDS`: a 256x256 cursor, the output LUT
    /// allowed, two output scaler taps, upscaling allowed.
    pub const HEAD_USAGE: u32 = 4 | 1 << 4 | 1 << 12 | 1 << 8;
    /// `HEAD_SET_CONTROL_OUTPUT_RESOURCE`'s pixel depth (7:4): 24 bits
    /// a pixel, 4:4:4; and the window of extended packets none (31:26).
    pub const PIXEL_DEPTH_BPP_24_444: u32 = 4;
    pub const EXT_PACKET_WIN_NONE: u32 = 0x3f << 26;
    /// `SOR_SET_CONTROL`'s protocol (11:8).
    pub const PROTOCOL_SINGLE_TMDS_A: u32 = 1;
    pub const PROTOCOL_SINGLE_TMDS_B: u32 = 2;
    pub const PROTOCOL_DUAL_TMDS: u32 = 5;
    pub const PROTOCOL_DP_A: u32 = 8;
    pub const PROTOCOL_DP_B: u32 = 9;
};

/// `HEAD_SET_CONTROL_OUTPUT_RESOURCE` for a mode's sync polarities, 24
/// bits a pixel (`headca7d_or`).
pub fn outputResource(nhsync: bool, nvsync: bool) u32 {
    return @as(u32, @intFromBool(nhsync)) << 2 | @as(u32, @intFromBool(nvsync)) << 3 |
        Core.PIXEL_DEPTH_BPP_24_444 << 4 | Core.EXT_PACKET_WIN_NONE;
}

/// `SOR_SET_CONTROL`: the heads that own the SOR (7:0), its protocol.
pub fn sorControl(head_mask: u32, protocol: u32) u32 {
    return (head_mask & 0xff) | (protocol & 0xf) << 8;
}

/// Two 15-bit fields, x (or width) low, y (or height) at 16.
pub fn xy15(x: u32, y: u32) u32 {
    return (x & 0x7fff) | (y & 0x7fff) << 16;
}

/// Two 16-bit fields.
pub fn xy16(x: u32, y: u32) u32 {
    return (x & 0xffff) | (y & 0xffff) << 16;
}

// The window channel's methods (class 0xca7e, and 0xc37e's that it
// keeps).

pub const Window = struct {
    pub const UPDATE: u32 = 0x0200;
    pub const SET_NOTIFIER_CONTROL: u32 = 0x0220;
    pub const SET_SIZE: u32 = 0x0224;
    pub const SET_STORAGE: u32 = 0x0228;
    pub const SET_PARAMS: u32 = 0x022c;
    pub const SET_PLANAR_STORAGE: u32 = 0x0230;
    pub const SET_POINT_IN: u32 = 0x0290;
    pub const SET_SIZE_IN: u32 = 0x0298;
    pub const SET_SIZE_OUT: u32 = 0x02a4;
    pub const SET_COMPOSITION_CONTROL: u32 = 0x02ec;
    pub const SET_COMPOSITION_CONSTANT_ALPHA: u32 = 0x02f0;
    pub const SET_COMPOSITION_FACTOR_SELECT: u32 = 0x02f4;
    pub const SET_PRESENT_CONTROL: u32 = 0x0308;
    pub const SET_INTERLOCK_FLAGS: u32 = 0x0370;
    pub const SET_WINDOW_INTERLOCK_FLAGS: u32 = 0x0374;
    pub const SET_SURFACE_ADDRESS_HI_NOTIFIER: u32 = 0x0650;
    pub const SET_SURFACE_ADDRESS_LO_NOTIFIER: u32 = 0x0654;
    pub const SET_ILUT_CONTROL: u32 = 0x0440;
    pub const SET_SURFACE_ADDRESS_HI_ILUT: u32 = 0x0688;
    pub const SET_SURFACE_ADDRESS_LO_ILUT: u32 = 0x068c;
    /// `SET_ILUT_CONTROL` as nouveau's `wndwc57e_ilut` sets it: not
    /// interpolated, direct with 10 bits of index (3:2), its size (18:8).
    pub const ILUT_CONTROL: u32 = LUT_MODE_DIRECT10 << 2 | LUT_SIZE << 8;
    pub const SET_SURFACE_ADDRESS_HI_ISO: u32 = 0x0658;
    pub const SET_SURFACE_ADDRESS_LO_ISO: u32 = 0x0670;

    /// `SET_PARAMS`' formats (7:0).
    pub const FORMAT_A8R8G8B8: u32 = 0xcf;
    pub const FORMAT_X8R8G8B8: u32 = 0xe6;
    pub const FORMAT_A8B8G8R8: u32 = 0xd5;
    pub const FORMAT_X8B8G8R8: u32 = 0xf9;
    /// `SET_PRESENT_CONTROL`: begin at the next vblank (6:4 = 0), one
    /// frame at least (3:0).
    pub const PRESENT_NON_TEARING: u32 = 1;
    /// `UPDATE`: release the elevated-latency state; with the immediate
    /// channel's update (12).
    pub const UPDATE_RELEASE_ELV: u32 = 1;
    pub const UPDATE_INTERLOCK_WITH_WIN_IMM: u32 = 1 << 12;
    /// `SET_NOTIFIER_CONTROL`: write, no awaken.
    pub const NOTIFIER_WRITE: u32 = 0;
    /// `SET_INTERLOCK_FLAGS`: with the core channel (bit 0).
    pub const INTERLOCK_WITH_CORE: u32 = 1;
    /// `SET_COMPOSITION_CONTROL`: no colour key, depth (11:4).
    pub fn compositionDepth(depth: u32) u32 {
        return (depth & 0xff) << 4;
    }
    /// `SET_COMPOSITION_FACTOR_SELECT` of an opaque plane, as nouveau
    /// sets it for DRM's `PIXEL_NONE` blending: the source by K1 (2),
    /// the destination by 1 - K1 (`NEG_K1`, 4), the match and no-match
    /// selects alike (3:0, 7:4 source; 11:8, 15:12 destination), with
    /// K1 0xff (`SET_COMPOSITION_CONSTANT_ALPHA`).
    pub const FACTOR_OPAQUE: u32 = 2 | 2 << 4 | 4 << 8 | 4 << 12;
    pub const CONSTANT_ALPHA_OPAQUE: u32 = 0xff;
};

/// `SET_PLANAR_STORAGE`'s pitch: in units of 64 bytes (12:0).
pub fn planarPitch(pitch: u32) u32 {
    return (pitch >> 6) & 0x1fff;
}

/// The pitch of a linear surface of `width` pixels of 4 bytes: what the
/// window takes (a multiple of 256 bytes, as nouveau's linear buffers).
pub fn linearPitch(width: u32) u32 {
    return std.mem.alignForward(u32, width * 4, 256);
}

/// The largest pitch `SET_PLANAR_STORAGE` holds.
pub const MAX_PITCH: u32 = 0x1fff << 6;

// The window's immediate channel (class 0xc37b's methods).

pub const Wimm = struct {
    pub const UPDATE: u32 = 0x0200;
    pub const SET_POINT_OUT: u32 = 0x0208;
    /// `UPDATE` with the window (bit 1): the window's update takes it.
    pub const UPDATE_INTERLOCK_WITH_WINDOW: u32 = 1 | 1 << 1;
};

// A mode as the head takes it.

/// A mode's timings as DRM has them (`drm_display_mode`'s), progressive.
pub const Timings = struct {
    /// Pixel clock in kHz.
    clock: u32,
    hdisplay: u32,
    hsync_start: u32,
    hsync_end: u32,
    htotal: u32,
    vdisplay: u32,
    vsync_start: u32,
    vsync_end: u32,
    vtotal: u32,
    nhsync: bool = false,
    nvsync: bool = false,
};

/// The raster the head is set to: counted from one past the sync's
/// start, as the hardware counts (nouveau's
/// `nv50_head_atomic_check_mode`).
pub const Raster = struct {
    width: u32,
    height: u32,
    hsync_end: u32,
    vsync_end: u32,
    hblank_end: u32,
    vblank_end: u32,
    hblank_start: u32,
    vblank_start: u32,
    /// The pixel clock in Hz.
    hz: u64,
};

/// Whether `t` is a mode the head can be set to: in order, within the
/// fields' widths, a pixel clock.
pub fn validTimings(t: Timings) bool {
    if (t.clock == 0 or t.hdisplay == 0 or t.vdisplay == 0) return false;
    if (!(t.hdisplay <= t.hsync_start and t.hsync_start < t.hsync_end and t.hsync_end <= t.htotal)) return false;
    if (!(t.vdisplay <= t.vsync_start and t.vsync_start < t.vsync_end and t.vsync_end <= t.vtotal)) return false;
    if (t.htotal > 0x7fff or t.vtotal > 0x7fff) return false;
    // At least one pixel of blanking before the sync ends, as the head's
    // counting from the sync needs.
    return t.htotal > t.hdisplay and t.vtotal > t.vdisplay;
}

pub fn raster(t: Timings) Raster {
    std.debug.assert(validTimings(t));
    const hsync_end = t.hsync_end - t.hsync_start - 1;
    const vsync_end = t.vsync_end - t.vsync_start - 1;
    const hblank_end = t.htotal - t.hsync_start - 1;
    const vblank_end = t.vtotal - t.vsync_start - 1;
    return .{
        .width = t.htotal,
        .height = t.vtotal,
        .hsync_end = hsync_end,
        .vsync_end = vsync_end,
        .hblank_end = hblank_end,
        .vblank_end = vblank_end,
        .hblank_start = hblank_end + t.hdisplay,
        .vblank_start = vblank_end + t.vdisplay,
        .hz = @as(u64, t.clock) * 1000,
    };
}

// The push buffer.

/// A channel's push buffer as the driver fills it: `words` is its 4 KiB
/// seen by the CPU, `cur` the next word to write, `put` where the
/// channel was last told the driver's words end. A method that does not
/// fit before the end goes after a jump to the start, once the channel
/// has read past the start (`room`).
pub const Push = struct {
    words: []u32,
    cur: u32 = 0,
    put: u32 = 0,

    pub const Error = error{
        /// The channel did not read far enough in time.
        PushTimeout,
    };

    pub fn init(words: []u32) Push {
        std.debug.assert(words.len == PUSH_WORDS);
        return .{ .words = words };
    }

    /// The words free from `cur` on, the channel having read to byte
    /// `get`: up to five short of it, as nouveau (and NVIDIA) leave.
    pub fn free(p: *const Push, get: u32) u32 {
        const g = get / 4;
        if (g > p.cur) return g - p.cur -| 5;
        return PUSH_WORDS - 1 - p.cur;
    }

    /// Where the next `n` words go: true when they fit now, the channel
    /// having read to `get`; else what to do: `wrap` when a jump to the
    /// start must come first (and the channel has left the start),
    /// false to wait for the channel.
    pub fn fits(p: *const Push, n: u32, get: u32) enum { now, wrap, wait } {
        if (p.cur + n >= PUSH_WORDS - 1) {
            // The jump, once the channel is past the start (a `PUT` equal
            // to its `GET` would be taken for nothing to do).
            if (get == 0) return .wait;
            if (get / 4 > p.cur) return .wait;
            return .wrap;
        }
        return if (p.free(get) >= n) .now else .wait;
    }

    /// The jump to the start written; the words go on from there.
    pub fn wrap(p: *Push) void {
        p.words[p.cur] = jump(0);
        p.cur = 0;
    }

    /// A method's header and its data, written at `cur` (`fits` first).
    pub fn method(p: *Push, mthd: u32, data: []const u32) void {
        p.words[p.cur] = header(mthd, @intCast(data.len));
        @memcpy(p.words[p.cur + 1 ..][0..data.len], data);
        p.cur += @intCast(1 + data.len);
    }

    /// The byte offset `PUT` is to be set to.
    pub fn putBytes(p: *const Push) u32 {
        return p.cur * 4;
    }
};

/// One method and its value, as a stream's reader (the host model)
/// takes them apart.
pub const Method = struct { mthd: u32, value: u32 };

/// The methods in a push buffer's words from byte `from` to byte `to`,
/// following jumps, into `out`; how many, or null for a stream that is
/// not one (an unknown opcode, a method past `to`, a loop).
pub fn decode(words: []const u32, from: u32, to: u32, out: []Method) ?usize {
    var at = from / 4;
    const end = to / 4;
    var n: usize = 0;
    var jumps: u32 = 0;
    while (at != end) {
        if (at >= words.len) return null;
        const w = words[at];
        switch (opcode(w)) {
            OPCODE_METHOD, OPCODE_NONINC_METHOD => {
                const c = count(w);
                if (c == 0) {
                    at += 1;
                    continue;
                }
                if (at + c >= words.len) return null;
                if (at < end and at + c >= end) return null;
                for (0..c) |k| {
                    if (n == out.len) return null;
                    const step: u32 = if (opcode(w) == OPCODE_METHOD) @intCast(k * 4) else 0;
                    out[n] = .{ .mthd = offset(w) + step, .value = words[at + 1 + k] };
                    n += 1;
                }
                at += 1 + c;
            },
            OPCODE_JUMP => {
                jumps += 1;
                if (jumps > 1) return null;
                at = offset(w) / 4;
            },
            else => return null,
        }
    }
    return n;
}
