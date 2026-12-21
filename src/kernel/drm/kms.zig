//! The mode-setting core's rules, apart from the kernel: what the one
//! device MyOS has looks like through Linux's uAPI (its objects and
//! their numbers, its one mode, its properties), what each ioctl checks
//! before it changes anything, who may call it, the rules of DRM master,
//! the state a commit changes and what a commit is checked for, and the
//! queue of events a descriptor reads. Linux 6.1's `drivers/gpu/drm`
//! (`drm_ioctl.c`, `drm_auth.c`, `drm_crtc.c`, `drm_plane.c`,
//! `drm_framebuffer.c`, `drm_dumb_buffers.c`, `drm_property.c`,
//! `drm_mode_config.c`, `drm_modes.c`, `drm_atomic.c`,
//! `drm_atomic_uapi.c`, `drm_atomic_helper.c`) as it behaves for
//! `simpledrm` (`tiny/simpledrm.c`), the driver of a firmware
//! framebuffer: a driver with atomic commits (`DRIVER_ATOMIC`). The
//! kernel's side is `drm.zig`.
//!
//! ## The state, and a commit
//!
//! What the device shows is one `State`: the plane's (its framebuffer,
//! its CRTC, where on the framebuffer it reads and where on the screen
//! it draws), the CRTC's (enabled with a mode, active) and the
//! connector's (its CRTC). Nothing changes it but a `Commit`: a copy of
//! the state with properties set on it (`Commit.set`), checked whole
//! (`Commit.check`) and then put in the state's place whole, or thrown
//! away. An atomic commit (`DRM_IOCTL_MODE_ATOMIC`) is one; every legacy
//! call that changes what is shown (`SETCRTC`, `PAGE_FLIP`, `SETPLANE`,
//! a property set, `DIRTYFB`, a framebuffer removed) is one too, built
//! as Linux's helpers for atomic drivers build it, so both see one
//! truth and are refused by the same rules.
//!
//! The checks, in Linux's order (`Commit.check` names the function of
//! Linux each comes from): the plane's by the core
//! (`drm_atomic_plane_check`), the CRTC's by the core
//! (`drm_atomic_crtc_check`), then the driver's
//! (`drm_atomic_helper_check`: the outputs, the mode against the
//! screen's one size, the plane by `simpledrm`'s rule of no scaling and
//! the whole screen covered, the CRTC by its rule of never enabled
//! without the primary plane), and last whether the commit may set a
//! mode at all (`DRM_MODE_ATOMIC_ALLOW_MODESET`).
//!
//! No kernel dependencies: tested on the host (`tests/host/drm_test.zig`).

const std = @import("std");
pub const uapi = @import("uapi.zig");
/// The sync objects' rules, which share `uapi.zig` (here for the host
/// tests, which take the two as one module).
pub const syncobj_core = @import("syncobj_core.zig");
pub const edid = @import("edid.zig");
const E = @import("abi").E;

/// The screen: the firmware's framebuffer, in pixels; or, with
/// `any_size`, an output of virtio-gpu, which takes a mode of any size
/// between `ANY_MIN` and `ANY_MAX` (its width and height then what the
/// host says the output is).
pub const Screen = struct {
    width: u32,
    height: u32,
    any_size: bool = false,
};

/// The least and the most a mode or a framebuffer of virtio-gpu may be
/// (Linux's `XRES_MIN`, `XRES_MAX`; the same for heights).
pub const ANY_MIN = 32;
pub const ANY_MAX = 8192;

/// The most outputs a card has here (virtio-gpu's most scanouts).
pub const MAX_HEADS = 16;

/// The objects' numbers. Linux gives them from one space, the lowest
/// free, in the order they are made: the standard properties
/// (`drm_mode_create_standard_properties`, all thirty of them whether
/// this device attaches them or not), then what `simpledrm` makes (the
/// plane, with the blob of its formats, the CRTC, the encoder, the
/// connector); framebuffers and blobs after those. So here.
pub const ID = struct {
    pub const PROP_EDID = 1;
    pub const PROP_DPMS = 2;
    pub const PROP_PATH = 3;
    pub const PROP_TILE = 4;
    pub const PROP_LINK_STATUS = 5;
    pub const PROP_NON_DESKTOP = 6;
    pub const PROP_HDR_OUTPUT_METADATA = 7;
    pub const PROP_TYPE = 8;
    pub const PROP_SRC_X = 9;
    pub const PROP_SRC_Y = 10;
    pub const PROP_SRC_W = 11;
    pub const PROP_SRC_H = 12;
    pub const PROP_CRTC_X = 13;
    pub const PROP_CRTC_Y = 14;
    pub const PROP_CRTC_W = 15;
    pub const PROP_CRTC_H = 16;
    pub const PROP_FB_ID = 17;
    pub const PROP_IN_FENCE_FD = 18;
    pub const PROP_OUT_FENCE_PTR = 19;
    pub const PROP_CRTC_ID = 20;
    pub const PROP_FB_DAMAGE_CLIPS = 21;
    pub const PROP_ACTIVE = 22;
    pub const PROP_MODE_ID = 23;
    pub const PROP_VRR_ENABLED = 24;
    pub const PROP_DEGAMMA_LUT = 25;
    pub const PROP_DEGAMMA_LUT_SIZE = 26;
    pub const PROP_CTM = 27;
    pub const PROP_GAMMA_LUT = 28;
    pub const PROP_GAMMA_LUT_SIZE = 29;
    pub const PROP_IN_FORMATS = 30;
    pub const PLANE = 31;
    pub const BLOB_IN_FORMATS = 32;
    pub const CRTC = 33;
    pub const ENCODER = 34;
    pub const CONNECTOR = 35;
    /// The first a framebuffer or a blob may have.
    pub const FIRST_FREE = 36;
};

/// The objects of output `head` of a card of several (virtio-gpu's):
/// the first output's are the numbers above, the plane's formats blob
/// the one all planes share; each other output's plane, CRTC, encoder
/// and connector follow in that order, four numbers each, before
/// framebuffers and blobs (`firstFree`). Linux numbers virtio-gpu's in
/// the order its driver makes them, output by output, with a cursor
/// plane each: there are no cursor planes here, so the numbers differ
/// from Linux's past the first output.
pub fn planeId(head: usize) u32 {
    return if (head == 0) ID.PLANE else @intCast(ID.FIRST_FREE + (head - 1) * 4);
}
pub fn crtcId(head: usize) u32 {
    return if (head == 0) ID.CRTC else @intCast(ID.FIRST_FREE + (head - 1) * 4 + 1);
}
pub fn encoderId(head: usize) u32 {
    return if (head == 0) ID.ENCODER else @intCast(ID.FIRST_FREE + (head - 1) * 4 + 2);
}
pub fn connectorId(head: usize) u32 {
    return if (head == 0) ID.CONNECTOR else @intCast(ID.FIRST_FREE + (head - 1) * 4 + 3);
}

/// The first number a framebuffer or a blob may have on a card of
/// `heads` outputs.
pub fn firstFree(heads: usize) u32 {
    return @intCast(ID.FIRST_FREE + (heads - 1) * 4);
}

/// The type and the output of the fixed object numbered `id` on a card
/// of `heads` outputs (a property's and the formats blob's output is 0);
/// null for another number.
pub const Fixed = struct { type: u32, head: u8 };

pub fn fixedOf(id: u32, heads: usize) ?Fixed {
    if (fixedType(id)) |t| return .{ .type = t, .head = 0 };
    if (id < ID.FIRST_FREE or id >= firstFree(heads)) return null;
    const k = id - ID.FIRST_FREE;
    const types = [4]u32{ uapi.OBJECT.PLANE, uapi.OBJECT.CRTC, uapi.OBJECT.ENCODER, uapi.OBJECT.CONNECTOR };
    return .{ .type = types[k % 4], .head = @intCast(k / 4 + 1) };
}

/// What a driver says of itself (`DRM_IOCTL_VERSION`), and the name of
/// its device (`DRM_IOCTL_GET_UNIQUE`).
pub const Driver = struct {
    name: []const u8,
    date: []const u8,
    desc: []const u8,
    major: i32,
    minor: i32,
    patchlevel: i32 = 0,
};

pub const simpledrm: Driver = .{ .name = DRIVER_NAME, .date = DRIVER_DATE, .desc = DRIVER_DESC, .major = DRIVER_MAJOR, .minor = DRIVER_MINOR };

/// Linux's virtio-gpu (`virtgpu_drv.h`).
pub const virtio_gpu: Driver = .{ .name = "virtio_gpu", .date = "0", .desc = "virtio GPU", .major = 0, .minor = 1, .patchlevel = 0 };

/// What `simpledrm` calls itself (`DRM_IOCTL_VERSION`), and the name of
/// its device (`DRM_IOCTL_GET_UNIQUE`: the platform device's).
pub const DRIVER_NAME = "simpledrm";
pub const DRIVER_DATE = "20200625";
pub const DRIVER_DESC = "DRM driver for simple-framebuffer platform devices";
pub const DRIVER_MAJOR = 1;
pub const DRIVER_MINOR = 0;
pub const UNIQUE = PLATFORM_DEVICE;
/// The DRM interface version `DRM_IOCTL_SET_VERSION` answers with
/// (`DRM_IF_MAJOR`, `DRM_IF_MINOR`).
pub const IF_MAJOR = 1;
pub const IF_MINOR = 4;

/// The pixel formats the plane scans out, and the modifiers.
pub const plane_formats = [_]u32{uapi.FORMAT.XRGB8888};
pub const plane_modifiers = [_]u64{uapi.FORMAT_MOD_LINEAR};

/// The limits of a framebuffer (`drm_mode_config`'s): `simpledrm` makes
/// the least the screen and the most the screen or 4096
/// (`DRM_SHADOW_PLANE_MAX_WIDTH`), whichever is larger.
pub const SHADOW_MAX = 4096;

pub fn minWidth(s: Screen) u32 {
    return if (s.any_size) ANY_MIN else s.width;
}
pub fn maxWidth(s: Screen) u32 {
    return if (s.any_size) ANY_MAX else @max(s.width, SHADOW_MAX);
}
pub fn minHeight(s: Screen) u32 {
    return if (s.any_size) ANY_MIN else s.height;
}
pub fn maxHeight(s: Screen) u32 {
    return if (s.any_size) ANY_MAX else @max(s.height, SHADOW_MAX);
}

/// The screen's size in millimetres, taken at 96 dots per inch, as
/// `simpledrm` does (`DRM_MODE_RES_MM`).
pub fn millimetres(pixels: u32) u32 {
    return @intCast(@as(u64, pixels) * 254 / (96 * 10));
}

/// The refresh rate of `m` in Hz, as `drm_mode_vrefresh` computes it.
pub fn vrefresh(m: *const uapi.ModeInfo) u32 {
    const den = @as(u64, m.htotal) * m.vtotal;
    if (den == 0) return 0;
    var num = @as(u64, m.clock) * 1000;
    var d = den;
    if (m.flags & uapi.MODE_FLAG.INTERLACE != 0) num *= 2;
    if (m.flags & uapi.MODE_FLAG.DBLSCAN != 0) d *= 2;
    if (m.vscan > 1) d *= m.vscan;
    return @intCast((num + d / 2) / d);
}

/// The one mode of the screen, as `simpledrm` makes it
/// (`DRM_MODE_INIT(60, ...)`): every timing the size, a clock that makes
/// 60 Hz, the driver's and preferred.
pub fn mode(s: Screen) uapi.ModeInfo {
    const w: u16 = @intCast(@min(s.width, std.math.maxInt(u16)));
    const h: u16 = @intCast(@min(s.height, std.math.maxInt(u16)));
    var m: uapi.ModeInfo = .{
        .clock = @intCast(@as(u64, w) * h * 60 / 1000),
        .hdisplay = w,
        .hsync_start = w,
        .hsync_end = w,
        .htotal = w,
        .vdisplay = h,
        .vsync_start = h,
        .vsync_end = h,
        .vtotal = h,
        .type = uapi.MODE_TYPE.DRIVER | uapi.MODE_TYPE.PREFERRED,
    };
    m.vrefresh = vrefresh(&m);
    _ = std.fmt.bufPrint(&m.name, "{d}x{d}", .{ w, h }) catch {};
    return m;
}

// Properties.

pub const EnumValue = struct { value: u64, name: []const u8 };

pub const Prop = struct {
    id: u32,
    name: []const u8,
    flags: u32,
    /// Its values (`count_values`): a range's least and most, an enum's
    /// values, an object property's object type.
    values: []const u64 = &.{},
    enums: []const EnumValue = &.{},
};

const dpms_enums = [_]EnumValue{ .{ .value = 0, .name = "On" }, .{ .value = 1, .name = "Standby" }, .{ .value = 2, .name = "Suspend" }, .{ .value = 3, .name = "Off" } };
const link_enums = [_]EnumValue{ .{ .value = 0, .name = "Good" }, .{ .value = 1, .name = "Bad" } };
const type_enums = [_]EnumValue{ .{ .value = 0, .name = "Overlay" }, .{ .value = 1, .name = "Primary" }, .{ .value = 2, .name = "Cursor" } };

fn enumValues(comptime list: []const EnumValue) [list.len]u64 {
    var out: [list.len]u64 = undefined;
    for (list, 0..) |e, i| out[i] = e.value;
    return out;
}
const dpms_values = enumValues(&dpms_enums);
const link_values = enumValues(&link_enums);
const type_values = enumValues(&type_enums);

const INT_MAX: u64 = std.math.maxInt(i32);
const UINT_MAX: u64 = std.math.maxInt(u32);
const INT_MIN: u64 = @bitCast(@as(i64, std.math.minInt(i32)));
const MINUS_ONE: u64 = std.math.maxInt(u64);

const P = uapi.PROP;

/// Every property the device has, as `drm_mode_config_init` makes them
/// for any device (`drm_connector_create_standard_properties`,
/// `drm_mode_create_standard_properties`): all can be asked about
/// (`DRM_IOCTL_MODE_GETPROPERTY`), an object has those `propsOf` names.
pub const props = [_]Prop{
    .{ .id = ID.PROP_EDID, .name = "EDID", .flags = P.BLOB | P.IMMUTABLE },
    .{ .id = ID.PROP_DPMS, .name = "DPMS", .flags = P.ENUM, .values = &dpms_values, .enums = &dpms_enums },
    .{ .id = ID.PROP_PATH, .name = "PATH", .flags = P.BLOB | P.IMMUTABLE },
    .{ .id = ID.PROP_TILE, .name = "TILE", .flags = P.BLOB | P.IMMUTABLE },
    .{ .id = ID.PROP_LINK_STATUS, .name = "link-status", .flags = P.ENUM, .values = &link_values, .enums = &link_enums },
    .{ .id = ID.PROP_NON_DESKTOP, .name = "non-desktop", .flags = P.RANGE | P.IMMUTABLE, .values = &.{ 0, 1 } },
    .{ .id = ID.PROP_HDR_OUTPUT_METADATA, .name = "HDR_OUTPUT_METADATA", .flags = P.BLOB },
    .{ .id = ID.PROP_TYPE, .name = "type", .flags = P.ENUM | P.IMMUTABLE, .values = &type_values, .enums = &type_enums },
    .{ .id = ID.PROP_SRC_X, .name = "SRC_X", .flags = P.RANGE | P.ATOMIC, .values = &.{ 0, UINT_MAX } },
    .{ .id = ID.PROP_SRC_Y, .name = "SRC_Y", .flags = P.RANGE | P.ATOMIC, .values = &.{ 0, UINT_MAX } },
    .{ .id = ID.PROP_SRC_W, .name = "SRC_W", .flags = P.RANGE | P.ATOMIC, .values = &.{ 0, UINT_MAX } },
    .{ .id = ID.PROP_SRC_H, .name = "SRC_H", .flags = P.RANGE | P.ATOMIC, .values = &.{ 0, UINT_MAX } },
    .{ .id = ID.PROP_CRTC_X, .name = "CRTC_X", .flags = P.SIGNED_RANGE | P.ATOMIC, .values = &.{ INT_MIN, INT_MAX } },
    .{ .id = ID.PROP_CRTC_Y, .name = "CRTC_Y", .flags = P.SIGNED_RANGE | P.ATOMIC, .values = &.{ INT_MIN, INT_MAX } },
    .{ .id = ID.PROP_CRTC_W, .name = "CRTC_W", .flags = P.RANGE | P.ATOMIC, .values = &.{ 0, INT_MAX } },
    .{ .id = ID.PROP_CRTC_H, .name = "CRTC_H", .flags = P.RANGE | P.ATOMIC, .values = &.{ 0, INT_MAX } },
    .{ .id = ID.PROP_FB_ID, .name = "FB_ID", .flags = P.OBJECT | P.ATOMIC, .values = &.{uapi.OBJECT.FB} },
    .{ .id = ID.PROP_IN_FENCE_FD, .name = "IN_FENCE_FD", .flags = P.SIGNED_RANGE | P.ATOMIC, .values = &.{ MINUS_ONE, INT_MAX } },
    .{ .id = ID.PROP_OUT_FENCE_PTR, .name = "OUT_FENCE_PTR", .flags = P.RANGE | P.ATOMIC, .values = &.{ 0, std.math.maxInt(u64) } },
    .{ .id = ID.PROP_CRTC_ID, .name = "CRTC_ID", .flags = P.OBJECT | P.ATOMIC, .values = &.{uapi.OBJECT.CRTC} },
    .{ .id = ID.PROP_FB_DAMAGE_CLIPS, .name = "FB_DAMAGE_CLIPS", .flags = P.BLOB | P.ATOMIC },
    .{ .id = ID.PROP_ACTIVE, .name = "ACTIVE", .flags = P.RANGE | P.ATOMIC, .values = &.{ 0, 1 } },
    .{ .id = ID.PROP_MODE_ID, .name = "MODE_ID", .flags = P.BLOB | P.ATOMIC },
    .{ .id = ID.PROP_VRR_ENABLED, .name = "VRR_ENABLED", .flags = P.RANGE, .values = &.{ 0, 1 } },
    .{ .id = ID.PROP_DEGAMMA_LUT, .name = "DEGAMMA_LUT", .flags = P.BLOB },
    .{ .id = ID.PROP_DEGAMMA_LUT_SIZE, .name = "DEGAMMA_LUT_SIZE", .flags = P.RANGE | P.IMMUTABLE, .values = &.{ 0, UINT_MAX } },
    .{ .id = ID.PROP_CTM, .name = "CTM", .flags = P.BLOB },
    .{ .id = ID.PROP_GAMMA_LUT, .name = "GAMMA_LUT", .flags = P.BLOB },
    .{ .id = ID.PROP_GAMMA_LUT_SIZE, .name = "GAMMA_LUT_SIZE", .flags = P.RANGE | P.IMMUTABLE, .values = &.{ 0, UINT_MAX } },
    .{ .id = ID.PROP_IN_FORMATS, .name = "IN_FORMATS", .flags = P.BLOB | P.IMMUTABLE },
};

pub fn propById(id: u32) ?*const Prop {
    if (id == 0 or id > props.len) return null;
    return &props[id - 1];
}

/// The properties an object has, in the order Linux attaches them
/// (`drm_connector_init`, `drm_universal_plane_init` and `simpledrm`'s
/// `drm_plane_enable_fb_damage_clips`, `drm_crtc_init_with_planes`), and
/// null for an object that has none at all (an encoder, a framebuffer, a
/// blob: `OBJ_GETPROPERTIES` on one is `EINVAL`). One of Linux's is left
/// out: the CRTC's `OUT_FENCE_PTR`, which gives a sync file of when a
/// commit is shown. The plane's `IN_FENCE_FD` takes a sync file's
/// descriptor, or -1 for none.
pub fn propsOf(obj_type: u32) ?[]const u32 {
    return switch (obj_type) {
        uapi.OBJECT.CONNECTOR => &.{ ID.PROP_EDID, ID.PROP_DPMS, ID.PROP_LINK_STATUS, ID.PROP_NON_DESKTOP, ID.PROP_TILE, ID.PROP_CRTC_ID },
        uapi.OBJECT.PLANE => &.{ ID.PROP_TYPE, ID.PROP_FB_ID, ID.PROP_IN_FENCE_FD, ID.PROP_CRTC_ID, ID.PROP_CRTC_X, ID.PROP_CRTC_Y, ID.PROP_CRTC_W, ID.PROP_CRTC_H, ID.PROP_SRC_X, ID.PROP_SRC_Y, ID.PROP_SRC_W, ID.PROP_SRC_H, ID.PROP_IN_FORMATS, ID.PROP_FB_DAMAGE_CLIPS },
        uapi.OBJECT.CRTC => &.{ ID.PROP_ACTIVE, ID.PROP_MODE_ID, ID.PROP_VRR_ENABLED },
        else => null,
    };
}

/// Whether an object of type `obj_type` has the property `prop`
/// (`drm_mode_obj_find_prop_id`).
pub fn hasProp(obj_type: u32, prop: u32) bool {
    const list = propsOf(obj_type) orelse return false;
    return std.mem.indexOfScalar(u32, list, prop) != null;
}

/// Whether a file sees the property `prop` in an object's list
/// (`drm_mode_object_get_properties`): the atomic ones only once it has
/// asked for `DRM_CLIENT_CAP_ATOMIC`. Asked about by its number, or set,
/// it is there for every file.
pub fn listed(prop: u32, atomic: bool) bool {
    return atomic or propById(prop).?.flags & P.ATOMIC == 0;
}

/// The type of the object numbered `id` among the fixed ones; null for
/// another number (a framebuffer's, a blob's, or none).
pub fn fixedType(id: u32) ?u32 {
    return switch (id) {
        ID.PLANE => uapi.OBJECT.PLANE,
        ID.CRTC => uapi.OBJECT.CRTC,
        ID.ENCODER => uapi.OBJECT.ENCODER,
        ID.CONNECTOR => uapi.OBJECT.CONNECTOR,
        ID.BLOB_IN_FORMATS => uapi.OBJECT.BLOB,
        else => if (propById(id) != null) uapi.OBJECT.PROPERTY else null,
    };
}

/// Whether an object of type `have` is what a lookup for `want` (0: any)
/// finds.
pub fn typeMatches(want: u32, have: u32) bool {
    return want == uapi.OBJECT.ANY or want == have;
}

/// The plane's `IN_FORMATS` blob: its formats and, for each modifier,
/// which of them it takes (`create_in_format_blob`).
pub const in_formats_blob: [@sizeOf(uapi.FormatModifierBlob) + std.mem.alignForward(usize, 4 * plane_formats.len, 8) + @sizeOf(uapi.FormatModifier) * plane_modifiers.len]u8 = blk: {
    var out: [@sizeOf(uapi.FormatModifierBlob) + std.mem.alignForward(usize, 4 * plane_formats.len, 8) + @sizeOf(uapi.FormatModifier) * plane_modifiers.len]u8 = @splat(0);
    const formats_offset = @sizeOf(uapi.FormatModifierBlob);
    const modifiers_offset = std.mem.alignForward(usize, formats_offset + 4 * plane_formats.len, 8);
    const head: uapi.FormatModifierBlob = .{
        .version = 1,
        .count_formats = plane_formats.len,
        .formats_offset = formats_offset,
        .count_modifiers = plane_modifiers.len,
        .modifiers_offset = modifiers_offset,
    };
    @memcpy(out[0..@sizeOf(uapi.FormatModifierBlob)], std.mem.asBytes(&head));
    for (plane_formats, 0..) |f, i| std.mem.writeInt(u32, out[formats_offset + 4 * i ..][0..4], f, .little);
    for (plane_modifiers, 0..) |m, i| {
        const entry: uapi.FormatModifier = .{ .formats = (1 << plane_formats.len) - 1, .modifier = m };
        @memcpy(out[modifiers_offset + i * @sizeOf(uapi.FormatModifier) ..][0..@sizeOf(uapi.FormatModifier)], std.mem.asBytes(&entry));
    }
    break :blk out;
};

// Who may call what.

/// What an ioctl asks of its caller (Linux's `DRM_MASTER`, `DRM_AUTH`).
pub const Need = enum { anyone, authenticated, master };

/// What the ioctl numbered `nr` needs, or null for a number this device
/// does not answer (`EINVAL`, as an unknown number on Linux).
pub fn need(nr: u8) ?Need {
    const R = uapi.IOCTL;
    const V = uapi.VIRTGPU;
    const n = uapi.nrOf;
    return switch (nr) {
        n(R.VERSION), n(R.GET_UNIQUE), n(R.GET_MAGIC), n(R.GET_CAP), n(R.SET_CLIENT_CAP), n(R.SET_MASTER), n(R.DROP_MASTER), n(R.GEM_CLOSE), n(R.WAIT_VBLANK) => .anyone,
        n(R.MODE_GETRESOURCES), n(R.MODE_GETCRTC), n(R.MODE_GETGAMMA), n(R.MODE_GETENCODER), n(R.MODE_GETCONNECTOR), n(R.MODE_GETPROPERTY), n(R.MODE_GETPROPBLOB), n(R.MODE_GETFB), n(R.MODE_ADDFB), n(R.MODE_ADDFB2), n(R.MODE_RMFB), n(R.MODE_CREATE_DUMB), n(R.MODE_MAP_DUMB), n(R.MODE_DESTROY_DUMB), n(R.MODE_GETPLANERESOURCES), n(R.MODE_GETPLANE), n(R.MODE_OBJ_GETPROPERTIES), n(R.MODE_CREATEPROPBLOB), n(R.MODE_DESTROYPROPBLOB), n(R.MODE_GETFB2) => .anyone,
        n(R.PRIME_HANDLE_TO_FD), n(R.PRIME_FD_TO_HANDLE) => .authenticated,
        // The sync objects', for any file (`DRM_RENDER_ALLOW`, no `DRM_AUTH`);
        // `drm.zig` answers them only on a device that has them.
        n(R.SYNCOBJ_CREATE), n(R.SYNCOBJ_DESTROY), n(R.SYNCOBJ_HANDLE_TO_FD), n(R.SYNCOBJ_FD_TO_HANDLE), n(R.SYNCOBJ_WAIT), n(R.SYNCOBJ_RESET), n(R.SYNCOBJ_SIGNAL), n(R.SYNCOBJ_TIMELINE_WAIT), n(R.SYNCOBJ_QUERY), n(R.SYNCOBJ_TRANSFER), n(R.SYNCOBJ_TIMELINE_SIGNAL), n(R.SYNCOBJ_EVENTFD) => .anyone,
        n(R.SET_VERSION), n(R.AUTH_MAGIC), n(R.MODE_SETCRTC), n(R.MODE_CURSOR), n(R.MODE_SETGAMMA), n(R.MODE_SETPROPERTY), n(R.MODE_PAGE_FLIP), n(R.MODE_DIRTYFB), n(R.MODE_SETPLANE), n(R.MODE_OBJ_SETPROPERTY), n(R.MODE_CURSOR2), n(R.MODE_ATOMIC) => .master,
        // virtio-gpu's own, for any file, as Linux's (`DRM_RENDER_ALLOW`, no
        // `DRM_AUTH`); `drm.zig` answers them only on a virtio-gpu.
        n(V.MAP), n(V.EXECBUFFER), n(V.GETPARAM), n(V.RESOURCE_CREATE), n(V.RESOURCE_INFO), n(V.TRANSFER_FROM_HOST), n(V.TRANSFER_TO_HOST), n(V.WAIT), n(V.GET_CAPS), n(V.RESOURCE_CREATE_BLOB), n(V.CONTEXT_INIT) => .anyone,
        else => null,
    };
}

/// Whether a render node's file may make the ioctl numbered `nr`
/// (Linux's `DRM_RENDER_ALLOW`): the version, the capabilities, closing
/// a handle, PRIME, the sync objects' calls and virtio-gpu's own;
/// nothing of mode setting, master or authentication.
pub fn renderAllowed(nr: u8) bool {
    const R = uapi.IOCTL;
    const n = uapi.nrOf;
    return switch (nr) {
        n(R.VERSION), n(R.GET_CAP), n(R.GEM_CLOSE), n(R.PRIME_HANDLE_TO_FD), n(R.PRIME_FD_TO_HANDLE) => true,
        0xBF...0xC5, 0xCA...0xCD, 0xCF => true,
        else => nr >= uapi.COMMAND_BASE and nr < uapi.COMMAND_END and need(nr) != null,
    };
}

/// `drm_ioctl_permit`: `EACCES` for one that needs what the caller is
/// not.
pub fn permit(what: Need, is_master: bool, authenticated: bool) ?E {
    return switch (what) {
        .anyone => null,
        .authenticated => if (authenticated) null else .ACCES,
        .master => if (is_master) null else .ACCES,
    };
}

/// How much `drm_ioctl` copies in and out for a request `request` that
/// the device's own ioctl `own` answers, and how large the structure it
/// works on is: what the caller's direction bits and size say, as far as
/// the device's say so too, and never less than the device's own size
/// (zeroes past what was copied in). So a program built against older
/// or newer headers is served.
pub const Sizes = struct { in: u32, out: u32, kernel: u32 };

pub fn sizes(request: u32, own: u32) Sizes {
    const user = uapi.sizeOf(request);
    const in: u32 = if (uapi.copiesIn(request) and uapi.copiesIn(own)) user else 0;
    const out: u32 = if (uapi.copiesOut(request) and uapi.copiesOut(own)) user else 0;
    return .{ .in = in, .out = out, .kernel = @max(@max(in, out), uapi.sizeOf(own)) };
}

/// The device's own request for the number `nr`.
pub fn ownRequest(nr: u8) ?u32 {
    inline for (comptime std.meta.declarations(uapi.IOCTL)) |name| {
        const r = @field(uapi.IOCTL, name);
        if (uapi.nrOf(r) == nr) return r;
    }
    inline for (comptime std.meta.declarations(uapi.VIRTGPU)) |name| {
        const r = @field(uapi.VIRTGPU, name);
        if (uapi.nrOf(r) == nr) return r;
    }
    return null;
}

/// How many bytes of a text `drm_copy_field` copies into a buffer of
/// `room` (`DRM_IOCTL_VERSION`'s names): as many as fit; the length
/// given back is always the whole text's.
pub fn fieldCopy(text_len: usize, room: u64) usize {
    return @intCast(@min(text_len, room));
}

// DRM master.

/// One open file of the device, as the master rules see it.
pub const Opener = struct {
    /// A number of its own (the kernel's open file's).
    id: u64,
    /// The process that opened it (`file_priv->pid`).
    pid: u64,
    /// Whether it has been master: then its own process may take master
    /// again without `CAP_SYS_ADMIN` (`drm_master_check_perm`).
    was_master: bool = false,
    /// Whether it may call what needs authentication: it was opened with
    /// `CAP_SYS_ADMIN`, has been master, or a master authenticated it.
    authenticated: bool = false,
    /// The master it belongs to (Linux's `file_priv->master`, a
    /// `drm_master`): one made for it when it became master the first
    /// time, or that of the file that was master when it was opened.
    /// What `GET_UNIQUE` answers is that master's (`unique`).
    group: u64 = 0,
    /// Whether its master has the device's name (`drm_set_busid`, by a
    /// `SET_VERSION` of 1.1 or later): until then `GET_UNIQUE` gives an
    /// empty one, which is how libdrm's `drmOpenByName` (`modetest -M`)
    /// knows the device for one it may open. Kept the same in every file
    /// of one master (`drm.zig`).
    unique: bool = false,
};

/// Who is master of the device: one open file at a time.
pub const Master = struct {
    holder: ?u64 = null,
    /// The holder's master (`Opener.group`), and how many have been made.
    group: u64 = 0,
    made: u64 = 0,

    pub fn isMaster(m: *const Master, f: *const Opener) bool {
        return m.holder == f.id;
    }

    /// `f` master: with a master of its own if it never was one
    /// (`drm_new_set_master`), else with the one it had.
    fn become(m: *Master, f: *Opener) void {
        if (!f.was_master) {
            m.made += 1;
            f.group = m.made;
            f.unique = false;
        }
        m.holder = f.id;
        m.group = f.group;
        f.was_master = true;
        f.authenticated = true;
    }

    /// A file just opened: master if nobody is (`drm_master_open`), and
    /// authenticated with `CAP_SYS_ADMIN`; else of the master there is
    /// (whose `unique` the caller gives it).
    pub fn opened(m: *Master, f: *Opener, cap_sys_admin: bool) void {
        f.authenticated = cap_sys_admin;
        if (m.holder == null) m.become(f) else f.group = m.group;
    }

    /// `drm_master_check_perm`: the process that opened a file that has
    /// been master, or a caller with `CAP_SYS_ADMIN`.
    fn mayChange(f: *const Opener, caller_pid: u64, cap_sys_admin: bool) bool {
        return (f.was_master and f.pid == caller_pid) or cap_sys_admin;
    }

    /// `DRM_IOCTL_SET_MASTER` (`drm_setmaster_ioctl`): `EACCES` for a
    /// caller that may not, nothing for one that is master already,
    /// `EBUSY` while another file is.
    pub fn set(m: *Master, f: *Opener, caller_pid: u64, cap_sys_admin: bool) ?E {
        if (!mayChange(f, caller_pid, cap_sys_admin)) return .ACCES;
        if (m.isMaster(f)) return null;
        if (m.holder != null) return .BUSY;
        m.become(f);
        return null;
    }

    /// `DRM_IOCTL_DROP_MASTER` (`drm_dropmaster_ioctl`): `EACCES` as
    /// `set`, `EINVAL` for a file that is not master.
    pub fn drop(m: *Master, f: *Opener, caller_pid: u64, cap_sys_admin: bool) ?E {
        if (!mayChange(f, caller_pid, cap_sys_admin)) return .ACCES;
        if (!m.isMaster(f)) return .INVAL;
        m.holder = null;
        return null;
    }

    /// The file is closed: no longer master. Whether it was.
    pub fn closed(m: *Master, f: *const Opener) bool {
        if (!m.isMaster(f)) return false;
        m.holder = null;
        return true;
    }
};

// What ioctls check.

/// The pitch and size `DRM_IOCTL_MODE_CREATE_DUMB` gives a buffer
/// (`drm_mode_create_dumb`, then `drm_gem_shmem_dumb_create`), or its
/// error: `EINVAL` for a size of nothing or one that does not fit in 32
/// bits.
pub const Dumb = union(enum) { ok: struct { pitch: u32, size: u64 }, err: E };

pub fn dumb(width: u32, height: u32, bpp: u32) Dumb {
    if (width == 0 or height == 0 or bpp == 0) return .{ .err = .INVAL };
    if (bpp > std.math.maxInt(u32) - 8) return .{ .err = .INVAL };
    const cpp = (bpp + 7) / 8;
    if (cpp > std.math.maxInt(u32) / width) return .{ .err = .INVAL };
    const stride = cpp * width;
    if (height > std.math.maxInt(u32) / stride) return .{ .err = .INVAL };
    const size: u64 = @as(u64, height) * stride;
    // (`PAGE_ALIGN(size) == 0`: a size that wraps 32 bits when rounded up.)
    if (std.mem.alignForward(u64, size, 4096) > std.math.maxInt(u32)) return .{ .err = .INVAL };
    const pitch: u32 = @intCast((@as(u64, width) * bpp + 7) / 8);
    return .{ .ok = .{ .pitch = pitch, .size = std.mem.alignForward(u64, @as(u64, pitch) * height, 4096) } };
}

/// The format `DRM_IOCTL_MODE_ADDFB` makes of a depth and bits per pixel
/// (`drm_mode_legacy_fb_format`), or null (`EINVAL`).
pub fn legacyFormat(bpp: u32, depth: u32) ?u32 {
    return switch (bpp) {
        8 => if (depth == 8) uapi.FORMAT.C8 else null,
        16 => switch (depth) {
            15 => uapi.FORMAT.XRGB1555,
            16 => uapi.FORMAT.RGB565,
            else => null,
        },
        24 => if (depth == 24) uapi.FORMAT.RGB888 else null,
        32 => switch (depth) {
            24 => uapi.FORMAT.XRGB8888,
            30 => uapi.FORMAT.XRGB2101010,
            32 => uapi.FORMAT.ARGB8888,
            else => null,
        },
        else => null,
    };
}

/// Bytes per pixel of the formats Linux knows (of those a framebuffer
/// can be asked for here), or null for a format it does not
/// (`__drm_format_info`).
pub fn bytesPerPixel(format: u32) ?u32 {
    const F = uapi.FORMAT;
    return switch (format) {
        F.XRGB8888, F.ARGB8888, F.XBGR8888, F.ABGR8888, F.XRGB2101010 => 4,
        F.RGB888 => 3,
        F.RGB565, F.XRGB1555 => 2,
        F.C8 => 1,
        else => null,
    };
}

/// Whether the plane takes `format` with `modifier`
/// (`drm_any_plane_has_format`).
pub fn planeTakes(format: u32, modifier: u64) bool {
    return std.mem.indexOfScalar(u32, &plane_formats, format) != null and std.mem.indexOfScalar(u64, &plane_modifiers, modifier) != null;
}

/// `DRM_IOCTL_MODE_ADDFB2`'s checks of `cmd` before it looks for the
/// buffer (`drm_internal_framebuffer_create`, `framebuffer_check`):
/// flags, the size against the device's limits, the format, each plane's
/// handle, pitch, offset and modifier, and the unused planes empty.
pub fn checkFb(cmd: *const uapi.FbCmd2, s: Screen) ?E {
    if (cmd.flags & ~(uapi.FB.INTERLACED | uapi.FB.MODIFIERS) != 0) return .INVAL;
    if (cmd.width < minWidth(s) or cmd.width > maxWidth(s)) return .INVAL;
    if (cmd.height < minHeight(s) or cmd.height > maxHeight(s)) return .INVAL;
    const cpp = bytesPerPixel(cmd.pixel_format) orelse return .INVAL;
    if (cmd.width == 0 or cmd.height == 0) return .INVAL;
    const modifiers = cmd.flags & uapi.FB.MODIFIERS != 0;
    // Every format here has one plane.
    const min_pitch = @as(u64, cmd.width) * cpp;
    if (cmd.handles[0] == 0) return .INVAL;
    if (min_pitch > std.math.maxInt(u32)) return .RANGE;
    if (@as(u64, cmd.height) * cmd.pitches[0] + cmd.offsets[0] > std.math.maxInt(u32)) return .RANGE;
    if (cmd.pitches[0] < min_pitch) return .INVAL;
    if (cmd.modifier[0] != 0 and !modifiers) return .INVAL;
    for (1..4) |i| {
        if (cmd.modifier[i] != 0) return .INVAL;
        if (!modifiers) continue; // older programs left these unset
        if (cmd.handles[i] != 0 or cmd.pitches[i] != 0 or cmd.offsets[i] != 0) return .INVAL;
    }
    if (!planeTakes(cmd.pixel_format, if (modifiers) cmd.modifier[0] else uapi.FORMAT_MOD_LINEAR)) return .INVAL;
    return null;
}

/// Whether a buffer of `size` bytes holds the framebuffer `cmd` (whose
/// format `checkFb` found good): `drm_gem_fb_init_with_funcs`.
pub fn bufferHolds(cmd: *const uapi.FbCmd2, size: u64) bool {
    const cpp = bytesPerPixel(cmd.pixel_format).?;
    const least = @as(u64, cmd.height - 1) * cmd.pitches[0] + @as(u64, cmd.width) * cpp + cmd.offsets[0];
    return size >= least;
}

/// Whether `length` bytes from `offset` (a page's start) of a `dma-buf`
/// of `size` bytes in a device's memory may be mapped, `shared` or not:
/// inside it by whole pages, as `dma_buf_mmap_internal` checks, and
/// shared, as TTM refuses a mapping that copies on write
/// (`ttm_bo_mmap_obj`): `EINVAL` otherwise.
pub fn dmabufMap(offset: u64, length: u64, size: u64, shared: bool) ?E {
    if (!shared or length == 0) return .INVAL;
    const pages = std.math.divCeil(u64, length, 4096) catch unreachable;
    const end = std.math.add(u64, offset / 4096, pages) catch return .INVAL;
    if (end > size / 4096) return .INVAL;
    return null;
}

/// A mode a program gives (`SETCRTC`'s, or a blob for `MODE_ID`),
/// checked as `drm_mode_convert_umode` checks it: `ERANGE` for a clock
/// past `INT_MAX`, `EINVAL` for flags or timings that are no mode.
/// Whether it is the screen's is another question (`modeFits`), asked
/// later.
pub fn convertMode(m: *const uapi.ModeInfo) ?E {
    if (m.clock > std.math.maxInt(i32) or m.vrefresh > std.math.maxInt(i32)) return .RANGE;
    if (m.flags & uapi.MODE_FLAG.PIC_AR_MASK > uapi.MODE_FLAG.PIC_AR_MAX) return .INVAL;
    const flags = m.flags & ~uapi.MODE_FLAG.PIC_AR_MASK;
    if (flags & ~uapi.MODE_FLAG.ALL != 0) return .INVAL;
    if (flags & uapi.MODE_FLAG.@"3D_MASK" > uapi.MODE_FLAG.@"3D_MAX") return .INVAL;
    if (m.clock == 0) return .INVAL;
    if (m.hdisplay == 0 or m.hsync_start < m.hdisplay or m.hsync_end < m.hsync_start or m.htotal < m.hsync_end) return .INVAL;
    if (m.vdisplay == 0 or m.vsync_start < m.vdisplay or m.vsync_end < m.vsync_start or m.vtotal < m.vsync_end) return .INVAL;
    return null;
}

/// `DRM_IOCTL_MODE_SETCRTC`'s checks of its mode before anything else of
/// the call (`drm_mode_setcrtc`): `EINVAL` for an aspect ratio from a
/// file that has not asked for `DRM_CLIENT_CAP_ASPECT_RATIO`, then
/// `convertMode`'s.
pub fn checkLegacyMode(m: *const uapi.ModeInfo, aspect_ratio: bool) ?E {
    if (!aspect_ratio and m.flags & uapi.MODE_FLAG.PIC_AR_MASK != 0) return .INVAL;
    return convertMode(m);
}

/// Whether the CRTC takes the mode (`simpledrm_crtc_helper_mode_valid`,
/// `drm_crtc_helper_mode_valid_fixed`): only the screen's size, whatever
/// its timings.
pub fn modeFits(m: *const uapi.ModeInfo, s: Screen) bool {
    // virtio-gpu's (`virtio_gpu_conn_mode_valid` as Linux 6.1 has it):
    // any size within its bounds.
    if (s.any_size) return m.hdisplay >= ANY_MIN and m.vdisplay >= ANY_MIN and m.hdisplay <= ANY_MAX and m.vdisplay <= ANY_MAX;
    return m.hdisplay == s.width and m.vdisplay == s.height;
}

/// The mode as the CRTC keeps it and `DRM_IOCTL_MODE_GETCRTC` gives it
/// back (`drm_mode_convert_umode`, then `drm_mode_convert_to_umode`):
/// the type cut to what a mode may say, the name ended and nothing after
/// its end, the refresh rate worked out anew.
pub fn keptMode(m: *const uapi.ModeInfo) uapi.ModeInfo {
    var k = m.*;
    k.type &= uapi.MODE_TYPE.ALL;
    k.name[uapi.DISPLAY_MODE_LEN - 1] = 0;
    const end = std.mem.indexOfScalar(u8, &k.name, 0).?;
    @memset(k.name[end..], 0);
    k.vrefresh = vrefresh(&k);
    return k;
}

/// `drm_mode_equal`: whether two modes are the same to the hardware
/// (timings, clock, flags, aspect ratio; not the name, the type or the
/// refresh rate said). A commit that gives the CRTC such a mode again
/// sets no mode. Clocks are compared as Linux does, by their period in
/// whole picoseconds.
pub fn modesEqual(a: *const uapi.ModeInfo, b: *const uapi.ModeInfo) bool {
    if (a.hdisplay != b.hdisplay or a.hsync_start != b.hsync_start or a.hsync_end != b.hsync_end or a.htotal != b.htotal or a.hskew != b.hskew) return false;
    if (a.vdisplay != b.vdisplay or a.vsync_start != b.vsync_start or a.vsync_end != b.vsync_end or a.vtotal != b.vtotal or a.vscan != b.vscan) return false;
    if (a.clock != 0 and b.clock != 0) {
        if (1_000_000_000 / a.clock != 1_000_000_000 / b.clock) return false;
    } else if (a.clock != b.clock) return false;
    return a.flags == b.flags;
}

/// `drm_crtc_check_viewport`: whether a framebuffer of `fb_w` by `fb_h`
/// covers the mode from (`x`, `y`): `ENOSPC` if not.
pub fn checkViewport(m: *const uapi.ModeInfo, x: u32, y: u32, fb_w: u32, fb_h: u32) ?E {
    const hd: u32 = m.hdisplay;
    const vd: u32 = m.vdisplay;
    if (hd > fb_w or vd > fb_h or x > fb_w - hd or y > fb_h - vd) return .NOSPC;
    return null;
}

/// `DRM_IOCTL_MODE_PAGE_FLIP`'s checks of its flags (`EINVAL` for one
/// unknown, a target, or an asynchronous flip, which this device cannot
/// do) and of the field that must be 0.
pub fn checkFlip(flags: u32, reserved: u32) ?E {
    if (flags & ~uapi.PAGE_FLIP.FLAGS != 0 or reserved != 0) return .INVAL;
    if (flags & uapi.PAGE_FLIP.ASYNC != 0) return .INVAL;
    if (flags & uapi.PAGE_FLIP.TARGET != 0) return .INVAL;
    return null;
}

/// `DRM_IOCTL_GET_CAP`'s answer for `cap`, or null (`EINVAL`).
pub fn capability(cap: u64) ?u64 {
    return switch (cap) {
        uapi.CAP.TIMESTAMP_MONOTONIC => 1,
        // A dumb buffer leaves as a `dma-buf` and comes back as a handle.
        uapi.CAP.PRIME => uapi.PRIME_CAP.IMPORT | uapi.PRIME_CAP.EXPORT,
        // `simpledrm` has no sync objects (`drm.zig` answers a virtio-gpu's).
        uapi.CAP.SYNCOBJ, uapi.CAP.SYNCOBJ_TIMELINE => 0,
        uapi.CAP.DUMB_BUFFER => 1,
        uapi.CAP.VBLANK_HIGH_CRTC => 1,
        uapi.CAP.DUMB_PREFERRED_DEPTH => 24,
        // Its buffers are memory, as fast to read as any.
        uapi.CAP.DUMB_PREFER_SHADOW => 0,
        uapi.CAP.ASYNC_PAGE_FLIP => 0,
        uapi.CAP.PAGE_FLIP_TARGET => 0,
        uapi.CAP.CURSOR_WIDTH, uapi.CAP.CURSOR_HEIGHT => 64,
        uapi.CAP.ADDFB2_MODIFIERS => 1,
        uapi.CAP.CRTC_IN_VBLANK_EVENT => 1,
        else => null,
    };
}

/// A client's capabilities (`DRM_IOCTL_SET_CLIENT_CAP`,
/// `drm_setclientcap`).
pub const ClientCaps = struct {
    stereo: bool = false,
    universal_planes: bool = false,
    aspect_ratio: bool = false,
    /// `DRM_CLIENT_CAP_ATOMIC`: 0, 1, or 2 (which says the file knows
    /// what to do with an aspect ratio too; nothing more here).
    atomic: u8 = 0,
    /// It has asked for writeback connectors. The device has none.
    writeback: bool = false,

    /// `EINVAL` for a value past what the capability takes (1; 2 for
    /// atomic commits), for writeback connectors from a file that has
    /// not asked for atomic commits, and for a capability unknown.
    /// Atomic commits bring universal planes and aspect ratios with
    /// them, and go with them. `named_x`: the caller's name begins with
    /// an X; such a program asking for atomic commits with 1 is told
    /// `EOPNOTSUPP`, as Linux tells the X server's modesetting driver,
    /// which gets them wrong.
    pub fn set(c: *ClientCaps, cap: u64, value: u64, named_x: bool) ?E {
        switch (cap) {
            uapi.CLIENT_CAP.STEREO_3D => {
                if (value > 1) return .INVAL;
                c.stereo = value == 1;
            },
            uapi.CLIENT_CAP.UNIVERSAL_PLANES => {
                if (value > 1) return .INVAL;
                c.universal_planes = value == 1;
            },
            uapi.CLIENT_CAP.ATOMIC => {
                if (named_x and value == 1) return .OPNOTSUPP;
                if (value > 2) return .INVAL;
                c.atomic = @intCast(value);
                c.universal_planes = value != 0;
                c.aspect_ratio = value != 0;
            },
            uapi.CLIENT_CAP.ASPECT_RATIO => {
                if (value > 1) return .INVAL;
                c.aspect_ratio = value == 1;
            },
            uapi.CLIENT_CAP.WRITEBACK_CONNECTORS => {
                if (c.atomic == 0) return .INVAL;
                if (value > 1) return .INVAL;
                c.writeback = value == 1;
            },
            else => return .INVAL,
        }
        return null;
    }
};

/// `DRM_IOCTL_SET_VERSION` (`drm_setversion`): `EINVAL` for an interface
/// or driver version this one is not; `v` then says the versions there
/// are, either way. An interface of 1.1 or later asked for gives the
/// caller's master the device's name (`unique` set true: `drm_set_busid`,
/// before the driver's version is checked, as on Linux).
pub fn setVersion(v: *uapi.SetVersion, unique: *bool) ?E {
    return setVersionOf(v, unique, &simpledrm);
}

/// `setVersion` of the driver `d`.
pub fn setVersionOf(v: *uapi.SetVersion, unique: *bool, d: *const Driver) ?E {
    var e: ?E = null;
    if (v.drm_di_major != -1) {
        if (v.drm_di_major != IF_MAJOR or v.drm_di_minor < 0 or v.drm_di_minor > IF_MINOR) {
            e = .INVAL;
        } else if (v.drm_di_minor >= 1) unique.* = true;
    }
    if (e == null and v.drm_dd_major != -1) {
        if (v.drm_dd_major != d.major or v.drm_dd_minor < 0 or v.drm_dd_minor > d.minor) e = .INVAL;
    }
    v.* = .{ .drm_di_major = IF_MAJOR, .drm_di_minor = IF_MINOR, .drm_dd_major = d.major, .drm_dd_minor = d.minor };
    return e;
}

// The state, and commits.

/// What the rules need to know of a framebuffer.
pub const FbInfo = struct {
    width: u32,
    height: u32,
    format: u32,
    modifier: u64 = uapi.FORMAT_MOD_LINEAR,
};

/// A rectangle (`drm_rect`): on the screen in pixels, or on a
/// framebuffer in 16.16 fixed point.
pub const Rect = struct {
    x1: i64 = 0,
    y1: i64 = 0,
    x2: i64 = 0,
    y2: i64 = 0,

    pub fn eql(a: Rect, b: Rect) bool {
        return a.x1 == b.x1 and a.y1 == b.y1 and a.x2 == b.x2 and a.y2 == b.y2;
    }

    fn visible(r: Rect) bool {
        return r.x1 < r.x2 and r.y1 < r.y2;
    }
};

/// What the device shows: the state of its plane, its CRTC and its
/// connector, as Linux keeps one for each (`drm_plane_state`,
/// `drm_crtc_state`, `drm_connector_state`). A state that was committed
/// is either all off (no framebuffer, the CRTC not enabled, the
/// connector on no CRTC) or all on: the checks let nothing between
/// through.
pub const State = struct {
    /// The plane's framebuffer by its number, 0 for none, and whether
    /// the plane is on the CRTC.
    fb: u32 = 0,
    plane_crtc: bool = false,
    /// Where it draws on the screen, and what of the framebuffer (16.16).
    crtc_x: i32 = 0,
    crtc_y: i32 = 0,
    crtc_w: u32 = 0,
    crtc_h: u32 = 0,
    src_x: u32 = 0,
    src_y: u32 = 0,
    src_w: u32 = 0,
    src_h: u32 = 0,
    /// Worked out by the check: whether any of the plane is on the
    /// screen, and then the part of the framebuffer that is (16.16).
    visible: bool = false,
    src: Rect = .{},

    /// The CRTC: enabled is having a mode (`mode_blob`, the blob it came
    /// from or was made into), active is showing it.
    enable: bool = false,
    active: bool = false,
    mode: uapi.ModeInfo = .{},
    mode_blob: u32 = 0,
    vrr_enabled: bool = false,

    /// Whether the connector is on the CRTC.
    conn_crtc: bool = false,
    /// The connector's `DPMS`, which is no part of Linux's atomic state
    /// but follows it: on or off as the CRTC is active when a mode is
    /// set, and what `DRM_IOCTL_MODE_SETPROPERTY` made it.
    dpms: u64 = uapi.DPMS.OFF,

    /// Which output of the card this is the state of (its objects'
    /// numbers: `planeId` and the rest), and the blob of its connector's
    /// EDID (0: none), which the driver changes and no commit does.
    head: u8 = 0,
    edid_blob: u32 = 0,

    /// The first pixel of the framebuffer that is on the screen.
    pub fn srcX(s: *const State) u32 {
        return @intCast(s.src.x1 >> 16);
    }
    pub fn srcY(s: *const State) u32 {
        return @intCast(s.src.y1 >> 16);
    }
};

/// The value of the property `prop` of the object of type `obj_type`
/// (`drm_atomic_get_property`, and the properties that are not state).
pub fn propValue(s: *const State, obj_type: u32, prop: u32) u64 {
    return switch (obj_type) {
        uapi.OBJECT.CONNECTOR => switch (prop) {
            ID.PROP_EDID => s.edid_blob,
            ID.PROP_DPMS => s.dpms,
            ID.PROP_LINK_STATUS => uapi.LINK_STATUS.GOOD,
            ID.PROP_CRTC_ID => if (s.conn_crtc) crtcId(s.head) else 0,
            else => 0,
        },
        uapi.OBJECT.CRTC => switch (prop) {
            ID.PROP_ACTIVE => @intFromBool(s.active),
            ID.PROP_MODE_ID => s.mode_blob,
            ID.PROP_VRR_ENABLED => @intFromBool(s.vrr_enabled),
            else => 0,
        },
        uapi.OBJECT.PLANE => switch (prop) {
            ID.PROP_TYPE => uapi.PLANE_TYPE.PRIMARY,
            ID.PROP_FB_ID => s.fb,
            ID.PROP_IN_FENCE_FD => MINUS_ONE,
            ID.PROP_CRTC_ID => if (s.plane_crtc) crtcId(s.head) else 0,
            ID.PROP_CRTC_X => @bitCast(@as(i64, s.crtc_x)),
            ID.PROP_CRTC_Y => @bitCast(@as(i64, s.crtc_y)),
            ID.PROP_CRTC_W => s.crtc_w,
            ID.PROP_CRTC_H => s.crtc_h,
            ID.PROP_SRC_X => s.src_x,
            ID.PROP_SRC_Y => s.src_y,
            ID.PROP_SRC_W => s.src_w,
            ID.PROP_SRC_H => s.src_h,
            ID.PROP_IN_FORMATS => ID.BLOB_IN_FORMATS,
            // Damage is said for one commit and not kept.
            else => 0,
        },
        else => 0,
    };
}

fn typeIs(p: *const Prop, t: u32) bool {
    if (p.flags & P.EXTENDED_TYPE != 0) return p.flags & P.EXTENDED_TYPE == t;
    return p.flags & t != 0;
}

/// Whether the property `p` may be given `value`
/// (`drm_property_change_valid_get`): never one that is immutable; a
/// range within its bounds; a blob or an object that is there, or 0.
/// `objects` answers `fb(id) ?FbInfo` and `blob(id) ?[]const u8`. As on
/// Linux, an object's or a blob's number is the value's low 32 bits.
pub fn valueValid(p: *const Prop, value: u64, objects: anytype) bool {
    return valueValidOn(p, value, objects, 0);
}

/// `valueValid` for an object of output `head`: a CRTC it names must be
/// that output's, the only one its plane and its connector can be on.
pub fn valueValidOn(p: *const Prop, value: u64, objects: anytype, head: u8) bool {
    if (p.flags & P.IMMUTABLE != 0) return false;
    if (typeIs(p, P.RANGE)) return value >= p.values[0] and value <= p.values[1];
    if (typeIs(p, P.SIGNED_RANGE)) {
        const v: i64 = @bitCast(value);
        return v >= @as(i64, @bitCast(p.values[0])) and v <= @as(i64, @bitCast(p.values[1]));
    }
    if (typeIs(p, P.BLOB)) return value == 0 or objects.blob(@truncate(value)) != null;
    if (typeIs(p, P.OBJECT)) {
        if (value == 0) return true;
        const id: u32 = @truncate(value);
        return switch (p.values[0]) {
            uapi.OBJECT.FB => objects.fb(id) != null,
            uapi.OBJECT.CRTC => id == crtcId(head),
            else => false,
        };
    }
    return std.mem.indexOfScalar(u64, p.values, value) != null;
}

/// Where a plane may be asked to draw (`drm_atomic_plane_check`,
/// `__setplane_check`): `ERANGE` for a rectangle that does not fit in a
/// signed 32-bit coordinate.
pub fn checkCrtcCoords(x: i32, y: i32, w: u32, h: u32) ?E {
    const int_max: i64 = std.math.maxInt(i32);
    if (w > int_max or x > int_max - @as(i64, w) or h > int_max or y > int_max - @as(i64, h)) return .RANGE;
    return null;
}

/// `drm_framebuffer_check_src_coords`: `ENOSPC` for a source rectangle
/// (16.16) that is not within a framebuffer of `fb_w` by `fb_h`.
pub fn checkSrc(x: u32, y: u32, w: u32, h: u32, fb_w: u32, fb_h: u32) ?E {
    const fw = @as(u64, fb_w) << 16;
    const fh = @as(u64, fb_h) << 16;
    if (w > fw or x > fw - w or h > fh or y > fh - h) return .NOSPC;
    return null;
}

/// Whether the rectangles of a `FB_DAMAGE_CLIPS` blob are ones
/// (`drm_atomic_plane_check`): none empty, none before the
/// framebuffer's origin. Linux holds their far edges against the
/// framebuffer's size in 16.16 fixed point, though they are in pixels,
/// so one that reaches past the framebuffer is let through, and so here
/// (what is drawn is cut to the framebuffer all the same).
fn damageValid(data: []const u8, fb: FbInfo) bool {
    var i: usize = 0;
    while (i + @sizeOf(uapi.ModeRect) <= data.len) : (i += @sizeOf(uapi.ModeRect)) {
        const r = std.mem.bytesToValue(uapi.ModeRect, data[i..][0..@sizeOf(uapi.ModeRect)]);
        if (r.x1 >= r.x2 or r.y1 >= r.y2 or r.x1 < 0 or r.y1 < 0) return false;
        if (@as(u64, @intCast(r.x2)) > @as(u64, fb.width) << 16 or @as(u64, @intCast(r.y2)) > @as(u64, fb.height) << 16) return false;
    }
    return true;
}

/// A part of the screen, in pixels: `[x0, x1) x [y0, y1)`.
pub const Area = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

/// Where on the screen the damaged rectangle `r` of the framebuffer is
/// shown by a plane in state `s` (`drm_atomic_helper_damage_iter_next`:
/// cut to what of the framebuffer the plane shows), or null if none of
/// it is. A visible plane covers the screen from its origin.
pub fn damageArea(s: *const State, r: uapi.ModeRect) ?Area {
    if (!s.visible) return null;
    const sx1 = s.src.x1 >> 16;
    const sy1 = s.src.y1 >> 16;
    const sx2 = (s.src.x2 >> 16) + @intFromBool(s.src.x2 & 0xFFFF != 0);
    const sy2 = (s.src.y2 >> 16) + @intFromBool(s.src.y2 & 0xFFFF != 0);
    const x1 = @max(@as(i64, r.x1), sx1);
    const y1 = @max(@as(i64, r.y1), sy1);
    const x2 = @min(@as(i64, r.x2), sx2);
    const y2 = @min(@as(i64, r.y2), sy2);
    if (x1 >= x2 or y1 >= y2) return null;
    return .{ .x0 = @intCast(x1 - sx1), .y0 = @intCast(y1 - sy1), .x1 = @intCast(x2 - sx1), .y1 = @intCast(y2 - sy1) };
}

/// A change of the state being put together (Linux's
/// `drm_atomic_state`): the state it would make (`new`), which of the
/// three objects it names or draws in, and what was asked with it.
pub const Commit = struct {
    old: *const State,
    new: State,
    /// Whether it may set a mode (`DRM_MODE_ATOMIC_ALLOW_MODESET`; every
    /// legacy call but a page flip may).
    allow_modeset: bool = true,
    /// An event is to be sent when it is done.
    event: bool = false,
    /// The objects whose state is in it. A plane or a connector brings
    /// the CRTC it is on, or is put on, with it.
    plane: bool = false,
    crtc: bool = false,
    connector: bool = false,
    /// The rectangles of the framebuffer that changed
    /// (`FB_DAMAGE_CLIPS`: a blob's bytes, `uapi.ModeRect` each), for
    /// this commit only; null for all of it.
    damage: ?[]const u8 = null,
    /// The plane was given a fence to wait for (`IN_FENCE_FD`), a sync
    /// file's, which `drm.zig` looked up and waits for before the
    /// commit is put in place.
    in_fence: bool = false,
    /// Worked out by `check`: it sets a mode
    /// (`drm_atomic_crtc_needs_modeset`).
    modeset: bool = false,

    pub fn init(old: *const State) Commit {
        return .{ .old = old, .new = old.* };
    }

    fn takePlane(c: *Commit) void {
        c.plane = true;
        if (c.old.plane_crtc) c.crtc = true;
    }

    fn takeConnector(c: *Commit) void {
        c.connector = true;
        if (c.old.conn_crtc) c.crtc = true;
    }

    /// Set the property `prop_id`, which the object has (`hasProp`), to
    /// `value` (`drm_atomic_set_property`): `EINVAL` for a value it
    /// cannot have (`valueValid`), for the connector's `DPMS`, which an
    /// atomic commit may not set, for a blob that is no mode
    /// (`MODE_ID`) or no list of rectangles (`FB_DAMAGE_CLIPS`), and for
    /// a second fence for the plane (`IN_FENCE_FD` other than -1 once
    /// one was given: `drm_atomic_plane_set_property`). A fence's
    /// descriptor is looked up by the caller, before its lock
    /// (`fenceFds`).
    pub fn set(c: *Commit, obj_type: u32, prop_id: u32, value: u64, objects: anytype) ?E {
        const p = propById(prop_id) orelse return .INVAL;
        if (!valueValidOn(p, value, objects, c.new.head)) return .INVAL;
        const n = &c.new;
        const id: u32 = @truncate(value);
        switch (obj_type) {
            uapi.OBJECT.CONNECTOR => {
                c.takeConnector();
                switch (prop_id) {
                    ID.PROP_CRTC_ID => {
                        n.conn_crtc = id != 0;
                        if (id != 0) c.crtc = true;
                    },
                    // Good it is, and only the hardware could make it bad.
                    ID.PROP_LINK_STATUS => {},
                    else => return .INVAL,
                }
            },
            uapi.OBJECT.CRTC => {
                c.crtc = true;
                switch (prop_id) {
                    ID.PROP_ACTIVE => n.active = value != 0,
                    ID.PROP_VRR_ENABLED => n.vrr_enabled = value != 0,
                    ID.PROP_MODE_ID => {
                        // `drm_atomic_set_mode_prop_for_crtc`.
                        if (id == n.mode_blob) return null;
                        n.mode_blob = 0;
                        n.mode = .{};
                        if (id == 0) {
                            n.enable = false;
                            return null;
                        }
                        const data: []const u8 = objects.blob(id).?;
                        if (data.len != @sizeOf(uapi.ModeInfo)) return .INVAL;
                        const m = std.mem.bytesToValue(uapi.ModeInfo, data[0..@sizeOf(uapi.ModeInfo)]);
                        if (convertMode(&m) != null) return .INVAL;
                        n.mode = keptMode(&m);
                        n.mode_blob = id;
                        n.enable = true;
                    },
                    else => return .INVAL,
                }
            },
            uapi.OBJECT.PLANE => {
                c.takePlane();
                switch (prop_id) {
                    ID.PROP_FB_ID => n.fb = id,
                    ID.PROP_IN_FENCE_FD => if (@as(i64, @bitCast(value)) != -1) {
                        if (c.in_fence) return .INVAL;
                        c.in_fence = true;
                    },
                    ID.PROP_CRTC_ID => {
                        n.plane_crtc = id != 0;
                        if (id != 0) c.crtc = true;
                    },
                    ID.PROP_CRTC_X => n.crtc_x = @truncate(@as(i64, @bitCast(value))),
                    ID.PROP_CRTC_Y => n.crtc_y = @truncate(@as(i64, @bitCast(value))),
                    ID.PROP_CRTC_W => n.crtc_w = @truncate(value),
                    ID.PROP_CRTC_H => n.crtc_h = @truncate(value),
                    ID.PROP_SRC_X => n.src_x = @truncate(value),
                    ID.PROP_SRC_Y => n.src_y = @truncate(value),
                    ID.PROP_SRC_W => n.src_w = @truncate(value),
                    ID.PROP_SRC_H => n.src_h = @truncate(value),
                    ID.PROP_FB_DAMAGE_CLIPS => {
                        if (id == 0) {
                            c.damage = null;
                            return null;
                        }
                        const data: []const u8 = objects.blob(id).?;
                        if (data.len % @sizeOf(uapi.ModeRect) != 0) return .INVAL;
                        c.damage = data;
                    },
                    else => return .INVAL,
                }
            },
            else => return .INVAL,
        }
        return null;
    }

    /// `SETCRTC` on an atomic driver (`__drm_atomic_helper_set_config`):
    /// the CRTC enabled and active in the mode `m` (as it is kept, with the
    /// blob `blob` of it), the plane showing all of the mode from
    /// (`x`, `y`) of the framebuffer `fb`, the connector on the CRTC.
    pub fn setConfig(c: *Commit, m: *const uapi.ModeInfo, blob: u32, fb: u32, x: u32, y: u32) void {
        const n = &c.new;
        c.crtc = true;
        c.takePlane();
        c.connector = true;
        n.mode = m.*;
        n.mode_blob = blob;
        n.enable = true;
        n.active = true;
        n.plane_crtc = true;
        n.fb = fb;
        n.crtc_x = 0;
        n.crtc_y = 0;
        n.crtc_w = m.hdisplay;
        n.crtc_h = m.vdisplay;
        n.src_x = x << 16;
        n.src_y = y << 16;
        n.src_w = @as(u32, m.hdisplay) << 16;
        n.src_h = @as(u32, m.vdisplay) << 16;
        n.conn_crtc = true;
    }

    /// `SETCRTC` with no mode, and a framebuffer that is shown taken
    /// away (`atomic_remove_fb`, when the plane alone cannot go): the
    /// plane off the CRTC, the CRTC without a mode, the connector off
    /// it. The plane's rectangles stay as they were.
    pub fn allOff(c: *Commit) void {
        const n = &c.new;
        c.crtc = true;
        c.takePlane();
        c.connector = true;
        n.mode = .{};
        n.mode_blob = 0;
        n.enable = false;
        n.active = false;
        n.plane_crtc = false;
        n.fb = 0;
        n.conn_crtc = false;
    }

    /// `PAGE_FLIP` on an atomic driver (`page_flip_common`): another
    /// framebuffer on the plane, and no mode set with it; `EINVAL` for a
    /// CRTC that is not active.
    pub fn pageFlip(c: *Commit, fb: u32, event: bool) ?E {
        c.crtc = true;
        c.event = event;
        c.takePlane();
        c.new.plane_crtc = true;
        c.new.fb = fb;
        c.allow_modeset = false;
        if (!c.new.active) return .INVAL;
        return null;
    }

    /// `SETPLANE` with a framebuffer (`drm_atomic_helper_update_plane`).
    pub fn updatePlane(c: *Commit, fb: u32, v: *const uapi.SetPlane) void {
        const n = &c.new;
        c.takePlane();
        c.crtc = true;
        n.plane_crtc = true;
        n.fb = fb;
        n.crtc_x = v.crtc_x;
        n.crtc_y = v.crtc_y;
        n.crtc_w = v.crtc_w;
        n.crtc_h = v.crtc_h;
        n.src_x = v.src_x;
        n.src_y = v.src_y;
        n.src_w = v.src_w;
        n.src_h = v.src_h;
    }

    /// `SETPLANE` without one (`drm_atomic_helper_disable_plane`), and
    /// the first try at taking a shown framebuffer away: the plane off
    /// the CRTC, showing nothing.
    pub fn disablePlane(c: *Commit, zero: bool) void {
        const n = &c.new;
        c.takePlane();
        n.plane_crtc = false;
        n.fb = 0;
        if (!zero) return;
        n.crtc_x = 0;
        n.crtc_y = 0;
        n.crtc_w = 0;
        n.crtc_h = 0;
        n.src_x = 0;
        n.src_y = 0;
        n.src_w = 0;
        n.src_h = 0;
    }

    /// The connector's `DPMS` set by a legacy call, on a connector that
    /// is on the CRTC (`drm_atomic_connector_commit_dpms`): the CRTC
    /// active or not.
    pub fn setActive(c: *Commit, on: bool) void {
        c.takeConnector();
        c.crtc = true;
        c.new.active = on;
    }

    /// `DIRTYFB` of the framebuffer the plane shows
    /// (`drm_atomic_helper_dirtyfb`): the plane, with what changed.
    pub fn dirty(c: *Commit, damage: ?[]const u8) void {
        c.takePlane();
        c.damage = damage;
    }

    /// Check the whole of it, changing nothing but the commit itself:
    /// null if the state it makes may be shown. In Linux's order, each
    /// rule under the name of the function it is from. Every rule is
    /// held against the whole state: Linux checks only the objects in
    /// the commit, but one left out is as it was committed, and that
    /// passed. `objects` as for `valueValid`; `screen` is the one size
    /// a mode may have.
    pub fn check(c: *Commit, screen: Screen, objects: anytype) ?E {
        const old = c.old;
        const n = &c.new;

        // `drm_atomic_plane_check`.
        if (n.plane_crtc and n.fb == 0) return .INVAL;
        if (n.fb != 0 and !n.plane_crtc) return .INVAL;
        if (n.plane_crtc) {
            const fb: FbInfo = objects.fb(n.fb) orelse return .INVAL;
            if (!planeTakes(fb.format, fb.modifier)) return .INVAL;
            if (checkCrtcCoords(n.crtc_x, n.crtc_y, n.crtc_w, n.crtc_h)) |e| return e;
            if (checkSrc(n.src_x, n.src_y, n.src_w, n.src_h, fb.width, fb.height)) |e| return e;
            if (c.damage) |d| if (!damageValid(d, fb)) return .INVAL;
        }

        // `drm_atomic_crtc_check`.
        if (n.active and !n.enable) return .INVAL;
        if (c.event and !n.active and !old.active) return .INVAL;

        // `drm_atomic_helper_check_modeset`, with `mode_valid` in it.
        const mode_changed = old.enable != n.enable or !modesEqual(&old.mode, &n.mode);
        const connectors_changed = old.enable != n.enable or old.conn_crtc != n.conn_crtc;
        const active_changed = old.active != n.active;
        if (n.enable != n.conn_crtc) return .INVAL;
        if (n.conn_crtc and (mode_changed or connectors_changed) and !modeFits(&n.mode, screen)) return .INVAL;
        c.modeset = mode_changed or active_changed or connectors_changed;

        // `drm_atomic_helper_check_planes`: damage counts for nothing in
        // a commit that sets a mode; then the plane as `simpledrm` has
        // it (`drm_plane_helper_atomic_check`: no scaling, and what is
        // on the screen must cover it), and its CRTC
        // (`simpledrm_crtc_helper_atomic_check`: none enabled without
        // the primary plane).
        if (c.modeset) c.damage = null;
        n.visible = false;
        n.src = .{};
        if (n.fb != 0) {
            if (!n.enable) return .INVAL;
            // A plane as wide, or as high, as nothing is not scaled.
            if (n.crtc_w != 0 and n.src_w != @as(u64, n.crtc_w) << 16) return .RANGE;
            if (n.crtc_h != 0 and n.src_h != @as(u64, n.crtc_h) << 16) return .RANGE;
            var src: Rect = .{ .x1 = n.src_x, .y1 = n.src_y, .x2 = @as(i64, n.src_x) + n.src_w, .y2 = @as(i64, n.src_y) + n.src_h };
            var dst: Rect = .{ .x1 = n.crtc_x, .y1 = n.crtc_y, .x2 = @as(i64, n.crtc_x) + n.crtc_w, .y2 = @as(i64, n.crtc_y) + n.crtc_h };
            const clip: Rect = .{ .x2 = n.mode.hdisplay, .y2 = n.mode.vdisplay };
            // `drm_rect_clip_scaled`, at a scale of one.
            if (clip.x1 > dst.x1) {
                src.x1 += (clip.x1 - dst.x1) << 16;
                dst.x1 = clip.x1;
            }
            if (clip.y1 > dst.y1) {
                src.y1 += (clip.y1 - dst.y1) << 16;
                dst.y1 = clip.y1;
            }
            if (dst.x2 > clip.x2) {
                src.x2 -= (dst.x2 - clip.x2) << 16;
                dst.x2 = clip.x2;
            }
            if (dst.y2 > clip.y2) {
                src.y2 -= (dst.y2 - clip.y2) << 16;
                dst.y2 = clip.y2;
            }
            if (dst.visible()) {
                if (!dst.eql(clip)) return .INVAL;
                n.visible = true;
                n.src = src;
            }
        }
        if (n.enable and !(n.fb != 0 and n.plane_crtc)) return .INVAL;

        // `drm_atomic_check_only`, its end.
        if (!c.allow_modeset and c.modeset) return .INVAL;
        return null;
    }

    /// The state a checked commit leaves: `new`, with the connector's
    /// `DPMS` following it (`drm_atomic_helper_update_legacy_modeset_state`:
    /// off when the connector leaves the CRTC; on or off as the CRTC is
    /// active when a mode is set on it).
    pub fn applied(c: *const Commit) State {
        var n = c.new;
        if (!n.conn_crtc and c.old.conn_crtc) {
            n.dpms = uapi.DPMS.OFF;
        } else if (n.conn_crtc and c.modeset) {
            n.dpms = if (n.active) uapi.DPMS.ON else uapi.DPMS.OFF;
        }
        return n;
    }

    /// What of the screen a commit that was applied draws anew.
    pub const Draw = union(enum) {
        nothing,
        all,
        /// Where these rectangles of the framebuffer are shown
        /// (`damageArea` of each).
        damage: []const u8,
    };

    /// `simpledrm`'s plane is drawn when its state is in the commit: it
    /// was named, or the CRTC it was on was (the driver's check of a
    /// CRTC brings its planes in). All of it, unless damage was said and
    /// it shows the same part of the framebuffer as before
    /// (`drm_atomic_helper_damage_iter_init`).
    pub fn draw(c: *const Commit) Draw {
        if (!(c.plane or (c.crtc and c.old.plane_crtc))) return .nothing;
        if (!c.new.plane_crtc) return .nothing;
        if (c.damage) |d| {
            if (c.new.src.eql(c.old.src)) return .{ .damage = d };
        }
        return .all;
    }
};

// Events.

/// The events waiting to be read on one open file: as many as fit in
/// 4096 bytes (`file_priv->event_space`), the oldest first. A page flip
/// that asks for an event when there is no room fails with `ENOMEM`, as
/// on Linux.
pub const Events = struct {
    pub const SPACE = 4096;
    const CAP = SPACE / @sizeOf(uapi.EventVblank);

    ring: [CAP]uapi.EventVblank = undefined,
    head: usize = 0,
    count: usize = 0,

    pub fn empty(q: *const Events) bool {
        return q.count == 0;
    }

    /// At the end; false when there is no room.
    pub fn push(q: *Events, e: uapi.EventVblank) bool {
        if (q.count == CAP) return false;
        q.ring[(q.head + q.count) % CAP] = e;
        q.count += 1;
        return true;
    }

    /// The oldest, taken out.
    pub fn pop(q: *Events) ?uapi.EventVblank {
        if (q.count == 0) return null;
        const e = q.ring[q.head];
        q.head = (q.head + 1) % CAP;
        q.count -= 1;
        return e;
    }

    /// One taken out and not read after all (it did not fit, or could
    /// not be copied): first again.
    pub fn putBack(q: *Events, e: uapi.EventVblank) void {
        std.debug.assert(q.count < CAP);
        q.head = (q.head + CAP - 1) % CAP;
        q.ring[q.head] = e;
        q.count += 1;
    }
};

/// The event of a page flip that asked for one
/// (`DRM_EVENT_FLIP_COMPLETE`), at `nanos` of the monotonic clock. The
/// device has no vertical blank to count (`simpledrm`'s is faked), so
/// its sequence is 0, as Linux gives for a CRTC without one.
pub fn flipEvent(user_data: u64, crtc_id: u32, nanos: u64) uapi.EventVblank {
    return .{
        .base = .{ .type = uapi.EVENT_FLIP_COMPLETE, .length = @sizeOf(uapi.EventVblank) },
        .user_data = user_data,
        .tv_sec = @truncate(nanos / std.time.ns_per_s),
        .tv_usec = @intCast(nanos % std.time.ns_per_s / std.time.ns_per_us),
        .sequence = 0,
        .crtc_id = crtc_id,
    };
}

/// A handle, or a framebuffer's number, given as Linux's `idr_alloc`
/// gives them: the lowest at or above `from` that `used` does not hold.
pub fn lowestFree(used: []const u32, from: u32) u32 {
    var n = from;
    while (std.mem.indexOfScalar(u32, used, n) != null) n += 1;
    return n;
}

// The card in `/sys`.

/// The connector's type and its number among those of its type, as
/// `DRM_IOCTL_MODE_GETCONNECTOR` gives them: `simpledrm`'s one connector
/// is of no known type (`DRM_MODE_CONNECTOR_Unknown`), the first of it.
pub const CONNECTOR_TYPE: u32 = uapi.CONNECTOR_UNKNOWN;
pub const CONNECTOR_TYPE_ID: u32 = 1;

/// Linux's names of the connector types (`drm_connector_enum_list`), by
/// type: what a connector's name begins with.
const connector_type_names = [_][]const u8{
    "Unknown", "VGA",    "DVI-I", "DVI-D", "DVI-A",   "Composite", "SVIDEO", "LVDS",      "Component", "DIN", "DP",
    "HDMI-A",  "HDMI-B", "TV",    "eDP",   "Virtual", "DSI",       "DPI",    "Writeback", "SPI",       "USB",
};

/// The connector's name, `<type>-<number>` (`drm_connector_init`):
/// "Unknown-1". Made when the kernel is built, as every name and link
/// target below: they are asked for deep in a walk's stack, where
/// formatting one would cost more of it than the rest of the walk.
pub const CONNECTOR_NAME = connector_type_names[CONNECTOR_TYPE] ++ std.fmt.comptimePrint("-{d}", .{CONNECTOR_TYPE_ID});

/// The files of the card's directories in `/sys`, as Linux's sysfs has
/// them; their texts are the kernel's (`drm.sysText`, which they number).
pub const SysFile = enum(u8) {
    /// `/sys/class/drm/version`: DRM's own version.
    version = 0,
    /// The card's (`drm_minor`'s): its device number and its `uevent`.
    card_dev = 1,
    card_uevent = 2,
    /// The connector's (`drm_sysfs.c`'s attributes).
    status = 3,
    enabled = 4,
    dpms = 5,
    modes = 6,
    /// The platform device the card is made for, and its connector's
    /// `uevent`.
    platform_uevent = 7,
    platform_modalias = 8,
    connector_uevent = 9,
    /// The connector's EDID, as the display gave it (empty: none).
    edid = 10,
    /// The PCI device a virtio-gpu is (`pci-sysfs.c`'s attributes), and
    /// the virtio device on it (`virtio.c`'s).
    pci_uevent = 11,
    pci_vendor = 12,
    pci_device = 13,
    pci_subsystem_vendor = 14,
    pci_subsystem_device = 15,
    pci_class = 16,
    pci_revision = 17,
    virtio_uevent = 18,
    virtio_vendor = 19,
    virtio_device = 20,
    /// The render node's (`drm_minor`'s, as the card's): its device
    /// number and its `uevent`.
    render_dev = 21,
    render_uevent = 22,
    /// A file of the connector of an output past the first
    /// (`connectorFile`).
    _,
};

/// The files every connector has, in a listing's order.
pub const connector_kinds = [_]SysFile{ .dpms, .edid, .enabled, .modes, .status, .connector_uevent };
const connector_names = [_][]const u8{ "dpms", "edid", "enabled", "modes", "status", "uevent" };

/// The file `kind` of the connector of output `head`: the first's by its
/// own number, another's as `0x80 | head << 3 | ` its place in
/// `connector_kinds`.
pub fn connectorFile(kind: SysFile, head: usize) SysFile {
    if (head == 0) return kind;
    const k = std.mem.indexOfScalar(SysFile, &connector_kinds, kind).?;
    return @fromBackingInt(@intCast(0x80 | @as(u8, @intCast(head)) << 3 | @as(u8, @intCast(k))));
}

/// What `connectorFile` made: the kind and the output.
pub fn fileOf(f: SysFile) struct { kind: SysFile, head: u8 } {
    const v = @backingInt(f);
    if (v < 0x80) return .{ .kind = f, .head = 0 };
    return .{ .kind = connector_kinds[v & 7], .head = @intCast((v >> 3) & 0xF) };
}

/// What a path below `/sys` is, of the card's.
pub const SysNode = union(enum) {
    directory,
    file: SysFile,
    /// The link's target (the kernel's memory, which stays).
    link: []const u8,
};

/// An entry of a listing of one of the card's directories.
pub const SysEntry = struct {
    /// The kernel's memory, which stays.
    name: []const u8,
    kind: enum { directory, file, link },
};

/// The platform device of the firmware's framebuffer, as Linux's
/// `sysfb` makes it on a PC (`simple-framebuffer`, the first: `.0`), and
/// the driver bound to it (`simpledrm`'s platform driver is named after
/// the device it takes).
pub const PLATFORM_DEVICE = "simple-framebuffer.0";
pub const PLATFORM_DRIVER = "simple-framebuffer";

const CONNECTOR_DIR = "card0-" ++ CONNECTOR_NAME;
const DEVICE_DIR = "/sys/devices/platform/" ++ PLATFORM_DEVICE;
const CARD_DIR = DEVICE_DIR ++ "/drm/card0";

/// The directories of the platform device, the card and the connector
/// below `/sys` (their `DEVPATH` in a device event), and the subsystem
/// of each.
pub const DEVPATH_PLATFORM = DEVICE_DIR["/sys".len..];
pub const DEVPATH_CARD = CARD_DIR["/sys".len..];
pub const DEVPATH_CONNECTOR = DEVPATH_CARD ++ "/" ++ CONNECTOR_DIR;
const DRIVER_DIR = "/sys/bus/platform/drivers/" ++ PLATFORM_DRIVER;
const TO_CARD = "devices/platform/" ++ PLATFORM_DEVICE ++ "/drm/card0";

/// The card's entries below `/sys`, by path, but for its connector's
/// files (`connector_files`): what each is, a link with its target as
/// Linux's sysfs makes it.
const sys_nodes = [_]struct { []const u8, SysNode }{
    .{ "/sys/class/drm/card0", .{ .link = "../../" ++ TO_CARD } },
    .{ "/sys/class/drm/" ++ CONNECTOR_DIR, .{ .link = "../../" ++ TO_CARD ++ "/" ++ CONNECTOR_DIR } },
    .{ "/sys/dev/char/226:0", .{ .link = "../../" ++ TO_CARD } },
    .{ "/sys/bus/platform/devices/" ++ PLATFORM_DEVICE, .{ .link = "../../../devices/platform/" ++ PLATFORM_DEVICE } },
    .{ DRIVER_DIR, .directory },
    .{ DRIVER_DIR ++ "/" ++ PLATFORM_DEVICE, .{ .link = "../../../../devices/platform/" ++ PLATFORM_DEVICE } },
    .{ DEVICE_DIR, .directory },
    .{ DEVICE_DIR ++ "/uevent", .{ .file = .platform_uevent } },
    .{ DEVICE_DIR ++ "/modalias", .{ .file = .platform_modalias } },
    .{ DEVICE_DIR ++ "/subsystem", .{ .link = "../../../bus/platform" } },
    .{ DEVICE_DIR ++ "/driver", .{ .link = "../../../bus/platform/drivers/" ++ PLATFORM_DRIVER } },
    .{ DEVICE_DIR ++ "/drm", .directory },
    .{ CARD_DIR, .directory },
    .{ CARD_DIR ++ "/dev", .{ .file = .card_dev } },
    .{ CARD_DIR ++ "/uevent", .{ .file = .card_uevent } },
    .{ CARD_DIR ++ "/device", .{ .link = "../../../" ++ PLATFORM_DEVICE } },
    .{ CARD_DIR ++ "/subsystem", .{ .link = "../../../../../class/drm" } },
    .{ CARD_DIR ++ "/" ++ CONNECTOR_DIR, .directory },
    .{ CARD_DIR ++ "/" ++ CONNECTOR_DIR ++ "/device", .{ .link = "../../card0" } },
    .{ CARD_DIR ++ "/" ++ CONNECTOR_DIR ++ "/subsystem", .{ .link = "../../../../../../class/drm" } },
};

/// The files of the connector's directory, by name, in a listing's
/// order (its links after them).
const connector_files = [_]struct { []const u8, SysFile }{
    .{ "dpms", .dpms },
    .{ "enabled", .enabled },
    .{ "modes", .modes },
    .{ "status", .status },
    .{ "uevent", .connector_uevent },
};

/// What the absolute, normalized `path` is of the card's, as Linux lays
/// it out for `simpledrm` on a PC: the platform device's directory
/// (`/sys/devices/platform/simple-framebuffer.0`) with the card's
/// (`drm/card0`) in it and the connector's in that
/// (`card0-<connector>`), and the links to them, which are what udev
/// and libdrm go by: `/sys/class/drm/card0` and
/// `/sys/class/drm/card0-<connector>`, `/sys/dev/char/226:0`, each
/// directory's `subsystem` and `device`, and the platform bus's
/// `devices` and `drivers`. Null if `path` is not the card's (the
/// caller looks elsewhere: `/sys/class/drm`, `/sys/dev/char` and the
/// bus's directories themselves are not), `error.NotFound` if it is in
/// one of the card's directories and names nothing. With no card
/// (`present` false) nothing is the card's but `/sys/class/drm/version`,
/// which DRM has without one.
pub fn sysFind(path: []const u8, present: bool) error{NotFound}!?SysNode {
    return sysFindIn(path, present, null);
}

/// `sysFind` of the card laid out as `pci` has it if it is not null (a
/// virtio-gpu), as `simpledrm`'s if it is.
pub fn sysFindIn(path: []const u8, present: bool, pci: ?*const PciCard) error{NotFound}!?SysNode {
    if (same(path, "/sys/class/drm/version")) return .{ .file = .version };
    if (!present) return null;
    if (pci) |p| return p.find(path);
    for (sys_nodes) |n| {
        if (same(path, n[0])) return n[1];
    }
    const in_connector = CARD_DIR ++ "/" ++ CONNECTOR_DIR ++ "/";
    if (begins(path, in_connector)) {
        for (connector_files) |f| {
            if (same(path[in_connector.len..], f[0])) return .{ .file = f[1] };
        }
        return error.NotFound;
    }
    if (begins(path, DEVICE_DIR ++ "/") or begins(path, DRIVER_DIR ++ "/")) return error.NotFound;
    return null;
}

/// The entries of the card's directories, in a listing's order.
const sys_listings = [_]struct { []const u8, []const SysEntry }{
    .{ "/sys/dev/char", &.{.{ .name = "226:0", .kind = .link }} },
    .{ "/sys/devices/platform", &.{.{ .name = PLATFORM_DEVICE, .kind = .directory }} },
    .{ "/sys/bus/platform/devices", &.{.{ .name = PLATFORM_DEVICE, .kind = .link }} },
    .{ "/sys/bus/platform/drivers", &.{.{ .name = PLATFORM_DRIVER, .kind = .directory }} },
    .{ DRIVER_DIR, &.{.{ .name = PLATFORM_DEVICE, .kind = .link }} },
    .{ DEVICE_DIR, &.{
        .{ .name = "driver", .kind = .link },
        .{ .name = "drm", .kind = .directory },
        .{ .name = "modalias", .kind = .file },
        .{ .name = "subsystem", .kind = .link },
        .{ .name = "uevent", .kind = .file },
    } },
    .{ DEVICE_DIR ++ "/drm", &.{.{ .name = "card0", .kind = .directory }} },
    .{ CARD_DIR, &.{
        .{ .name = CONNECTOR_DIR, .kind = .directory },
        .{ .name = "dev", .kind = .file },
        .{ .name = "device", .kind = .link },
        .{ .name = "subsystem", .kind = .link },
        .{ .name = "uevent", .kind = .file },
    } },
    .{ CARD_DIR ++ "/" ++ CONNECTOR_DIR, &.{
        .{ .name = "dpms", .kind = .file },
        .{ .name = "enabled", .kind = .file },
        .{ .name = "modes", .kind = .file },
        .{ .name = "status", .kind = .file },
        .{ .name = "uevent", .kind = .file },
        .{ .name = "device", .kind = .link },
        .{ .name = "subsystem", .kind = .link },
    } },
};

const class_entries = [_]SysEntry{
    .{ .name = "version", .kind = .file },
    .{ .name = "card0", .kind = .link },
    .{ .name = CONNECTOR_DIR, .kind = .link },
};

/// The entry at `at.*` of the directory `dir`, of the card's, with `at`
/// moved past it; null after the last, and for a directory that has
/// none of the card's. In `/sys/class/drm`, `/sys/dev/char` and the
/// platform bus's directories the card's entries are among others: the
/// caller lists those besides.
pub fn sysNext(dir: []const u8, at: *u64, present: bool) ?SysEntry {
    return sysNextIn(dir, at, present, null);
}

/// `sysNext` of the card laid out as `pci` has it, if it is not null.
pub fn sysNextIn(dir: []const u8, at: *u64, present: bool, pci: ?*const PciCard) ?SysEntry {
    const entries: []const SysEntry = blk: {
        if (!present and same(dir, "/sys/class/drm")) break :blk class_entries[0..1];
        if (!present) return null;
        if (pci) |p| break :blk p.listing(dir) orelse return null;
        if (same(dir, "/sys/class/drm")) break :blk &class_entries;
        for (sys_listings) |l| {
            if (same(dir, l[0])) break :blk l[1];
        }
        return null;
    };
    if (at.* >= entries.len) return null;
    defer at.* += 1;
    return entries[@intCast(at.*)];
}

/// Whether `a` and `b` are the same bytes. A loop of its own, not
/// `std.mem.eql`: these names are compared at the bottom of the deepest
/// path the kernel has (a directory of `/sys` opened: the walk, the
/// listing, each entry asked what it is), and a Debug build's
/// `std.mem.eql` takes over a kilobyte of stack there.
fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

/// Whether `text` begins with `prefix` (`same`).
fn begins(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and same(text[0..prefix.len], prefix);
}

// A card on PCI: virtio-gpu.

/// What a PCI device says of itself in its configuration space.
pub const PciIds = struct {
    vendor: u16,
    device: u16,
    subsystem_vendor: u16,
    subsystem_device: u16,
    /// Class, subclass and programming interface.
    class: u24,
    revision: u8,
};

/// A virtio-gpu card in `/sys`, as Linux lays it out on a PC: the PCI
/// device (`/sys/devices/pci0000:00/0000:00:<slot>.<function>`), the
/// virtio device on it (`virtio<n>`), the card in that (`drm/card0`)
/// and a connector for each output (`card0-Virtual-<n>`), with the
/// links to them: `/sys/class/drm`, `/sys/dev/char/226:0`, the PCI bus's
/// and the virtio bus's `devices` and `drivers`. libdrm finds the card's
/// bus by its `device` (virtio, then the PCI device above it) and reads
/// the PCI device's IDs from its files; udev finds the card's PCI parent
/// the same way. Made once, when the card is found (`build`): its paths
/// and link targets are in `arena`, so nothing is formatted in a walk.
pub const PciCard = struct {
    heads: u8 = 0,
    ids: PciIds = undefined,
    /// "0000:00:04.0".
    slot: []const u8 = "",
    arena: [12 * 1024]u8 = undefined,
    used: usize = 0,
    nodes: [112]Node = undefined,
    n_nodes: usize = 0,
    listings: [40]Listing = undefined,
    n_listings: usize = 0,
    entries: [208]SysEntry = undefined,
    n_entries: usize = 0,
    /// Each connector's directory, with a slash after it.
    conn_dirs: [MAX_HEADS][]const u8 = undefined,
    /// Each connector's name ("Virtual-1").
    conn_names: [MAX_HEADS][]const u8 = undefined,
    /// The directories below `/sys` of the PCI device, the virtio
    /// device, the card and each connector (their `DEVPATH`).
    devpath_pci: []const u8 = "",
    devpath_virtio: []const u8 = "",
    devpath_card: []const u8 = "",
    /// The render node's, empty for none.
    devpath_render: []const u8 = "",
    /// Whether the card has a render node (`renderD128`).
    render: bool = false,
    devpath_conn: [MAX_HEADS][]const u8 = undefined,
    /// Paths below which everything is the card's.
    owned: [3][]const u8 = undefined,

    const Node = struct { path: []const u8, node: SysNode };
    const Listing = struct { dir: []const u8, entries: []const SysEntry };

    pub const Error = error{NoRoom};

    fn str(c: *PciCard, parts: []const []const u8) Error![]const u8 {
        const start = c.used;
        for (parts) |p| {
            if (c.used + p.len > c.arena.len) return error.NoRoom;
            @memcpy(c.arena[c.used..][0..p.len], p);
            c.used += p.len;
        }
        return c.arena[start..c.used];
    }

    fn print(c: *PciCard, comptime fmt: []const u8, args: anytype) Error![]const u8 {
        const out = std.fmt.bufPrint(c.arena[c.used..], fmt, args) catch return error.NoRoom;
        c.used += out.len;
        return out;
    }

    fn add(c: *PciCard, path: []const u8, node: SysNode) Error!void {
        if (c.n_nodes == c.nodes.len) return error.NoRoom;
        c.nodes[c.n_nodes] = .{ .path = path, .node = node };
        c.n_nodes += 1;
    }

    fn list(c: *PciCard, dir: []const u8, entries: []const SysEntry) Error!void {
        if (c.n_listings == c.listings.len or c.n_entries + entries.len > c.entries.len) return error.NoRoom;
        const at = c.n_entries;
        @memcpy(c.entries[at..][0..entries.len], entries);
        c.n_entries += entries.len;
        c.listings[c.n_listings] = .{ .dir = dir, .entries = c.entries[at..c.n_entries] };
        c.n_listings += 1;
    }

    /// Lay the card out: the PCI device at `bus`:`slot`.`function` with
    /// `ids`, the virtio device numbered `virtio`, `heads` outputs, and
    /// with `render` a render node beside the card.
    pub fn build(c: *PciCard, bus: u8, slot: u8, function: u8, ids: PciIds, virtio: u32, heads: u8, render: bool) Error!void {
        c.* = .{ .heads = heads, .ids = ids, .render = render };
        c.slot = try c.print("0000:{x:0>2}:{x:0>2}.{x}", .{ bus, slot, function });
        const vname = try c.print("virtio{d}", .{virtio});
        const dev = try c.str(&.{ "/sys/devices/pci0000:00/", c.slot });
        const vdev = try c.str(&.{ dev, "/", vname });
        const card = try c.str(&.{ vdev, "/drm/card0" });
        const to_card = try c.str(&.{ "devices/pci0000:00/", c.slot, "/", vname, "/drm/card0" });
        c.devpath_pci = dev["/sys".len..];
        c.devpath_virtio = vdev["/sys".len..];
        c.devpath_card = card["/sys".len..];
        const pci_driver = "/sys/bus/pci/drivers/virtio-pci";
        const virtio_driver = "/sys/bus/virtio/drivers/virtio_gpu";
        c.owned = .{ try c.str(&.{ dev, "/" }), pci_driver ++ "/", virtio_driver ++ "/" };

        // Each part in a function of its own, so that no one frame holds
        // the lists of all of them.
        try c.addBuses(vname);
        try c.addPciDevice(dev, vname);
        try c.addVirtioDevice(vdev);
        try c.addCard(card, vname, to_card, heads);
        if (render) try c.addRender(vdev, vname);
    }

    /// The buses, and the device and its driver on each.
    noinline fn addBuses(c: *PciCard, vname: []const u8) Error!void {
        const pci_driver = "/sys/bus/pci/drivers/virtio-pci";
        const virtio_driver = "/sys/bus/virtio/drivers/virtio_gpu";
        for ([_][]const u8{ "/sys/devices/pci0000:00", "/sys/bus/pci", "/sys/bus/pci/devices", "/sys/bus/pci/drivers", pci_driver, "/sys/bus/virtio", "/sys/bus/virtio/devices", "/sys/bus/virtio/drivers", virtio_driver }) |d| try c.add(d, .directory);
        try c.add(try c.str(&.{ "/sys/bus/pci/devices/", c.slot }), .{ .link = try c.str(&.{ "../../../devices/pci0000:00/", c.slot }) });
        try c.add(try c.str(&.{ pci_driver, "/", c.slot }), .{ .link = try c.str(&.{ "../../../../devices/pci0000:00/", c.slot }) });
        try c.add(try c.str(&.{ "/sys/bus/virtio/devices/", vname }), .{ .link = try c.str(&.{ "../../../devices/pci0000:00/", c.slot, "/", vname }) });
        try c.add(try c.str(&.{ virtio_driver, "/", vname }), .{ .link = try c.str(&.{ "../../../../devices/pci0000:00/", c.slot, "/", vname }) });
        try c.list("/sys/devices", &.{.{ .name = "pci0000:00", .kind = .directory }});
        try c.list("/sys/devices/pci0000:00", &.{.{ .name = c.slot, .kind = .directory }});
        try c.list("/sys/bus", &.{ .{ .name = "pci", .kind = .directory }, .{ .name = "virtio", .kind = .directory } });
        try c.list("/sys/bus/pci", &.{ .{ .name = "devices", .kind = .directory }, .{ .name = "drivers", .kind = .directory } });
        try c.list("/sys/bus/pci/devices", &.{.{ .name = c.slot, .kind = .link }});
        try c.list("/sys/bus/pci/drivers", &.{.{ .name = "virtio-pci", .kind = .directory }});
        try c.list(pci_driver, &.{.{ .name = c.slot, .kind = .link }});
        try c.list("/sys/bus/virtio", &.{ .{ .name = "devices", .kind = .directory }, .{ .name = "drivers", .kind = .directory } });
        try c.list("/sys/bus/virtio/devices", &.{.{ .name = vname, .kind = .link }});
        try c.list("/sys/bus/virtio/drivers", &.{.{ .name = "virtio_gpu", .kind = .directory }});
        try c.list(virtio_driver, &.{.{ .name = vname, .kind = .link }});
    }

    /// The PCI device.
    noinline fn addPciDevice(c: *PciCard, dev: []const u8, vname: []const u8) Error!void {
        try c.add(dev, .directory);
        const pci_files = [_]struct { []const u8, SysFile }{
            .{ "class", .pci_class },
            .{ "device", .pci_device },
            .{ "revision", .pci_revision },
            .{ "subsystem_device", .pci_subsystem_device },
            .{ "subsystem_vendor", .pci_subsystem_vendor },
            .{ "uevent", .pci_uevent },
            .{ "vendor", .pci_vendor },
        };
        for (pci_files) |f| try c.add(try c.str(&.{ dev, "/", f[0] }), .{ .file = f[1] });
        try c.add(try c.str(&.{ dev, "/subsystem" }), .{ .link = "../../../bus/pci" });
        try c.add(try c.str(&.{ dev, "/driver" }), .{ .link = "../../../bus/pci/drivers/virtio-pci" });
        try c.list(dev, &.{
            .{ .name = "class", .kind = .file },
            .{ .name = "device", .kind = .file },
            .{ .name = "driver", .kind = .link },
            .{ .name = "revision", .kind = .file },
            .{ .name = "subsystem", .kind = .link },
            .{ .name = "subsystem_device", .kind = .file },
            .{ .name = "subsystem_vendor", .kind = .file },
            .{ .name = "uevent", .kind = .file },
            .{ .name = "vendor", .kind = .file },
            .{ .name = vname, .kind = .directory },
        });
    }

    /// The virtio device.
    noinline fn addVirtioDevice(c: *PciCard, vdev: []const u8) Error!void {
        try c.add(vdev, .directory);
        try c.add(try c.str(&.{ vdev, "/device" }), .{ .file = .virtio_device });
        try c.add(try c.str(&.{ vdev, "/vendor" }), .{ .file = .virtio_vendor });
        try c.add(try c.str(&.{ vdev, "/uevent" }), .{ .file = .virtio_uevent });
        try c.add(try c.str(&.{ vdev, "/subsystem" }), .{ .link = "../../../../bus/virtio" });
        try c.add(try c.str(&.{ vdev, "/driver" }), .{ .link = "../../../../bus/virtio/drivers/virtio_gpu" });
        try c.add(try c.str(&.{ vdev, "/drm" }), .directory);
        try c.list(vdev, &.{
            .{ .name = "device", .kind = .file },
            .{ .name = "driver", .kind = .link },
            .{ .name = "drm", .kind = .directory },
            .{ .name = "subsystem", .kind = .link },
            .{ .name = "uevent", .kind = .file },
            .{ .name = "vendor", .kind = .file },
        });
        if (c.render) {
            try c.list(try c.str(&.{ vdev, "/drm" }), &.{ .{ .name = "card0", .kind = .directory }, .{ .name = "renderD128", .kind = .directory } });
        } else try c.list(try c.str(&.{ vdev, "/drm" }), &.{.{ .name = "card0", .kind = .directory }});
    }

    /// The card, and its connectors.
    noinline fn addCard(c: *PciCard, card: []const u8, vname: []const u8, to_card: []const u8, heads: u8) Error!void {
        try c.add(card, .directory);
        try c.add(try c.str(&.{ card, "/dev" }), .{ .file = .card_dev });
        try c.add(try c.str(&.{ card, "/uevent" }), .{ .file = .card_uevent });
        try c.add(try c.str(&.{ card, "/device" }), .{ .link = try c.str(&.{ "../../../", vname }) });
        try c.add(try c.str(&.{ card, "/subsystem" }), .{ .link = "../../../../../../class/drm" });
        try c.add("/sys/class/drm/card0", .{ .link = try c.str(&.{ "../../", to_card }) });
        try c.add("/sys/dev/char/226:0", .{ .link = try c.str(&.{ "../../", to_card }) });
        if (c.render) {
            try c.list("/sys/dev/char", &.{ .{ .name = "226:0", .kind = .link }, .{ .name = "226:128", .kind = .link } });
        } else try c.list("/sys/dev/char", &.{.{ .name = "226:0", .kind = .link }});
        var card_entries: [MAX_HEADS + 4]SysEntry = undefined;
        var class: [MAX_HEADS + 3]SysEntry = undefined;
        class[0] = .{ .name = "version", .kind = .file };
        class[1] = .{ .name = "card0", .kind = .link };
        for (0..heads) |h| {
            const dir_name = try c.addConnector(card, to_card, h);
            card_entries[h] = .{ .name = dir_name, .kind = .directory };
            class[2 + h] = .{ .name = dir_name, .kind = .link };
        }
        card_entries[heads] = .{ .name = "dev", .kind = .file };
        card_entries[heads + 1] = .{ .name = "device", .kind = .link };
        card_entries[heads + 2] = .{ .name = "subsystem", .kind = .link };
        card_entries[heads + 3] = .{ .name = "uevent", .kind = .file };
        try c.list(card, card_entries[0 .. heads + 4]);
        var n_class: usize = heads + 2;
        if (c.render) {
            class[n_class] = .{ .name = "renderD128", .kind = .link };
            n_class += 1;
        }
        try c.list("/sys/class/drm", class[0..n_class]);
    }

    /// The render node, beside the card in the virtio device's `drm`.
    noinline fn addRender(c: *PciCard, vdev: []const u8, vname: []const u8) Error!void {
        const dir = try c.str(&.{ vdev, "/drm/renderD128" });
        const to_dir = try c.str(&.{ "../../devices/pci0000:00/", c.slot, "/", vname, "/drm/renderD128" });
        c.devpath_render = dir["/sys".len..];
        try c.add(dir, .directory);
        try c.add(try c.str(&.{ dir, "/dev" }), .{ .file = .render_dev });
        try c.add(try c.str(&.{ dir, "/uevent" }), .{ .file = .render_uevent });
        try c.add(try c.str(&.{ dir, "/device" }), .{ .link = try c.str(&.{ "../../../", vname }) });
        try c.add(try c.str(&.{ dir, "/subsystem" }), .{ .link = "../../../../../../class/drm" });
        try c.add("/sys/class/drm/renderD128", .{ .link = to_dir });
        try c.add("/sys/dev/char/226:128", .{ .link = to_dir });
        try c.list(dir, &.{
            .{ .name = "dev", .kind = .file },
            .{ .name = "device", .kind = .link },
            .{ .name = "subsystem", .kind = .link },
            .{ .name = "uevent", .kind = .file },
        });
    }

    /// Output `h`'s connector: its directory's name.
    noinline fn addConnector(c: *PciCard, card: []const u8, to_card: []const u8, h: usize) Error![]const u8 {
        const name = try c.print("{s}-{d}", .{ connector_type_names[uapi.CONNECTOR_VIRTUAL], h + 1 });
        c.conn_names[h] = name;
        const dir_name = try c.str(&.{ "card0-", name });
        const dir = try c.str(&.{ card, "/", dir_name });
        c.conn_dirs[h] = try c.str(&.{ dir, "/" });
        c.devpath_conn[h] = dir["/sys".len..];
        try c.add(dir, .directory);
        try c.add(try c.str(&.{ dir, "/device" }), .{ .link = "../../card0" });
        try c.add(try c.str(&.{ dir, "/subsystem" }), .{ .link = "../../../../../../../class/drm" });
        try c.add(try c.str(&.{ "/sys/class/drm/", dir_name }), .{ .link = try c.str(&.{ "../../", to_card, "/", dir_name }) });
        var conn: [connector_names.len + 2]SysEntry = undefined;
        for (connector_names, 0..) |n, k| conn[k] = .{ .name = n, .kind = .file };
        conn[connector_names.len] = .{ .name = "device", .kind = .link };
        conn[connector_names.len + 1] = .{ .name = "subsystem", .kind = .link };
        try c.list(dir, &conn);
        return dir_name;
    }

    /// `sysFind`, of this card.
    pub fn find(c: *const PciCard, path: []const u8) error{NotFound}!?SysNode {
        for (c.nodes[0..c.n_nodes]) |n| {
            if (same(path, n.path)) return n.node;
        }
        for (c.conn_dirs[0..c.heads], 0..) |dir, h| {
            if (!begins(path, dir)) continue;
            for (connector_names, connector_kinds) |n, kind| {
                if (same(path[dir.len..], n)) return .{ .file = connectorFile(kind, h) };
            }
            return error.NotFound;
        }
        for (c.owned) |o| if (begins(path, o)) return error.NotFound;
        return null;
    }

    /// The card's entries of the directory `dir`, or null for none.
    pub fn listing(c: *const PciCard, dir: []const u8) ?[]const SysEntry {
        for (c.listings[0..c.n_listings]) |l| {
            if (same(dir, l.dir)) return l.entries;
        }
        return null;
    }
};
