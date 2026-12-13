//! The mode-setting core's rules, apart from the kernel: what the one
//! device MyOS has looks like through Linux's uAPI (its objects and
//! their numbers, its one mode, its properties), what each ioctl checks
//! before it changes anything, who may call it, the rules of DRM master,
//! and the queue of events a descriptor reads. Linux 6.1's
//! `drivers/gpu/drm` (`drm_ioctl.c`, `drm_auth.c`, `drm_crtc.c`,
//! `drm_plane.c`, `drm_framebuffer.c`, `drm_dumb_buffers.c`,
//! `drm_property.c`, `drm_mode_config.c`, `drm_modes.c`) as it behaves
//! for `simpledrm`, the driver of a firmware framebuffer, with one
//! difference: MyOS's device is not an atomic one (yet), so atomic
//! commits and the atomic properties are not there, as on a Linux driver
//! without `DRIVER_ATOMIC`. The kernel's side is `drm.zig`.
//!
//! No kernel dependencies: tested on the host (`tests/host/drm_test.zig`).

const std = @import("std");
pub const uapi = @import("uapi.zig");
const E = @import("abi").E;

/// The screen: the firmware's framebuffer, in pixels.
pub const Screen = struct {
    width: u32,
    height: u32,
};

/// The objects' numbers. Linux gives them from one space, in the order
/// the driver makes them (properties first, then the plane, the CRTC,
/// the encoder, the connector), and framebuffers the lowest free number
/// after those; so here.
pub const ID = struct {
    pub const PROP_EDID = 1;
    pub const PROP_DPMS = 2;
    pub const PROP_LINK_STATUS = 3;
    pub const PROP_NON_DESKTOP = 4;
    pub const PROP_TILE = 5;
    pub const PROP_TYPE = 6;
    pub const PROP_IN_FORMATS = 7;
    pub const BLOB_IN_FORMATS = 8;
    pub const PLANE = 31;
    pub const CRTC = 32;
    pub const ENCODER = 33;
    pub const CONNECTOR = 34;
    /// The first a framebuffer may have.
    pub const FIRST_FB = 35;
};

/// What `simpledrm` calls itself (`DRM_IOCTL_VERSION`), and the name of
/// its device (`DRM_IOCTL_GET_UNIQUE`: the platform device's).
pub const DRIVER_NAME = "simpledrm";
pub const DRIVER_DATE = "20200625";
pub const DRIVER_DESC = "DRM driver for simple-framebuffer platform devices";
pub const DRIVER_MAJOR = 1;
pub const DRIVER_MINOR = 0;
pub const UNIQUE = "simple-framebuffer.0";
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
    return s.width;
}
pub fn maxWidth(s: Screen) u32 {
    return @max(s.width, SHADOW_MAX);
}
pub fn minHeight(s: Screen) u32 {
    return s.height;
}
pub fn maxHeight(s: Screen) u32 {
    return @max(s.height, SHADOW_MAX);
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

/// Every property the device has, as `drm_mode_config_init` and the
/// connector's and plane's setup make them for a driver without atomic
/// commits.
pub const props = [_]Prop{
    .{ .id = ID.PROP_EDID, .name = "EDID", .flags = uapi.PROP.BLOB | uapi.PROP.IMMUTABLE },
    .{ .id = ID.PROP_DPMS, .name = "DPMS", .flags = uapi.PROP.ENUM, .values = &dpms_values, .enums = &dpms_enums },
    .{ .id = ID.PROP_LINK_STATUS, .name = "link-status", .flags = uapi.PROP.ENUM, .values = &link_values, .enums = &link_enums },
    .{ .id = ID.PROP_NON_DESKTOP, .name = "non-desktop", .flags = uapi.PROP.RANGE | uapi.PROP.IMMUTABLE, .values = &.{ 0, 1 } },
    .{ .id = ID.PROP_TILE, .name = "TILE", .flags = uapi.PROP.BLOB | uapi.PROP.IMMUTABLE },
    .{ .id = ID.PROP_TYPE, .name = "type", .flags = uapi.PROP.ENUM | uapi.PROP.IMMUTABLE, .values = &type_values, .enums = &type_enums },
    .{ .id = ID.PROP_IN_FORMATS, .name = "IN_FORMATS", .flags = uapi.PROP.BLOB | uapi.PROP.IMMUTABLE },
};

pub fn propById(id: u32) ?*const Prop {
    for (&props) |*p| {
        if (p.id == id) return p;
    }
    return null;
}

/// The properties an object has, in the order Linux attaches them, and
/// null for an object that has none at all (an encoder, a framebuffer:
/// `OBJ_GETPROPERTIES` on one is `EINVAL`). A CRTC has a list, empty
/// without atomic commits.
pub fn propsOf(obj_type: u32) ?[]const u32 {
    return switch (obj_type) {
        uapi.OBJECT.CONNECTOR => &.{ ID.PROP_EDID, ID.PROP_DPMS, ID.PROP_LINK_STATUS, ID.PROP_NON_DESKTOP, ID.PROP_TILE },
        uapi.OBJECT.PLANE => &.{ ID.PROP_TYPE, ID.PROP_IN_FORMATS },
        uapi.OBJECT.CRTC => &.{},
        else => null,
    };
}

/// The type of the object numbered `id` among the fixed ones; null for
/// another number (a framebuffer's, or none).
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
    const n = uapi.nrOf;
    return switch (nr) {
        n(R.VERSION), n(R.GET_UNIQUE), n(R.GET_MAGIC), n(R.GET_CAP), n(R.SET_CLIENT_CAP), n(R.SET_MASTER), n(R.DROP_MASTER), n(R.GEM_CLOSE), n(R.WAIT_VBLANK) => .anyone,
        n(R.MODE_GETRESOURCES), n(R.MODE_GETCRTC), n(R.MODE_GETGAMMA), n(R.MODE_GETENCODER), n(R.MODE_GETCONNECTOR), n(R.MODE_GETPROPERTY), n(R.MODE_GETPROPBLOB), n(R.MODE_GETFB), n(R.MODE_ADDFB), n(R.MODE_ADDFB2), n(R.MODE_RMFB), n(R.MODE_CREATE_DUMB), n(R.MODE_MAP_DUMB), n(R.MODE_DESTROY_DUMB), n(R.MODE_GETPLANERESOURCES), n(R.MODE_GETPLANE), n(R.MODE_OBJ_GETPROPERTIES) => .anyone,
        n(R.PRIME_HANDLE_TO_FD), n(R.PRIME_FD_TO_HANDLE) => .authenticated,
        n(R.SET_VERSION), n(R.AUTH_MAGIC), n(R.MODE_SETCRTC), n(R.MODE_CURSOR), n(R.MODE_SETGAMMA), n(R.MODE_SETPROPERTY), n(R.MODE_PAGE_FLIP), n(R.MODE_DIRTYFB), n(R.MODE_SETPLANE), n(R.MODE_OBJ_SETPROPERTY), n(R.MODE_CURSOR2) => .master,
        else => null,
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
};

/// Who is master of the device: one open file at a time.
pub const Master = struct {
    holder: ?u64 = null,

    pub fn isMaster(m: *const Master, f: *const Opener) bool {
        return m.holder == f.id;
    }

    fn become(m: *Master, f: *Opener) void {
        m.holder = f.id;
        f.was_master = true;
        f.authenticated = true;
    }

    /// A file just opened: master if nobody is (`drm_master_open`), and
    /// authenticated with `CAP_SYS_ADMIN`.
    pub fn opened(m: *Master, f: *Opener, cap_sys_admin: bool) void {
        f.authenticated = cap_sys_admin;
        if (m.holder == null) m.become(f);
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

/// A mode a program asks `DRM_IOCTL_MODE_SETCRTC` for, checked as
/// `drm_mode_convert_umode` and the driver check it (`ERANGE` for a
/// clock past `INT_MAX`, `EINVAL` for flags or timings that are no mode,
/// or a size other than the screen's: `simpledrm` has one mode only).
/// `aspect_ratio`: the caller asked for `DRM_CLIENT_CAP_ASPECT_RATIO`.
pub fn checkMode(m: *const uapi.ModeInfo, s: Screen, aspect_ratio: bool) ?E {
    if (!aspect_ratio and m.flags & uapi.MODE_FLAG.PIC_AR_MASK != 0) return .INVAL;
    if (m.clock > std.math.maxInt(i32) or m.vrefresh > std.math.maxInt(i32)) return .RANGE;
    if (m.flags & uapi.MODE_FLAG.PIC_AR_MASK > uapi.MODE_FLAG.PIC_AR_MAX) return .INVAL;
    const flags = m.flags & ~uapi.MODE_FLAG.PIC_AR_MASK;
    if (flags & ~uapi.MODE_FLAG.ALL != 0) return .INVAL;
    if (flags & uapi.MODE_FLAG.@"3D_MASK" > uapi.MODE_FLAG.@"3D_MAX") return .INVAL;
    if (m.clock == 0) return .INVAL;
    if (m.hdisplay == 0 or m.hsync_start < m.hdisplay or m.hsync_end < m.hsync_start or m.htotal < m.hsync_end) return .INVAL;
    if (m.vdisplay == 0 or m.vsync_start < m.vdisplay or m.vsync_end < m.vsync_start or m.vtotal < m.vsync_end) return .INVAL;
    if (m.hdisplay != s.width or m.vdisplay != s.height) return .INVAL;
    return null;
}

/// The mode as the CRTC keeps it and `DRM_IOCTL_MODE_GETCRTC` gives it
/// back (`drm_mode_convert_to_umode`): the type cut to what a mode may
/// say, the name ended, the refresh rate worked out anew.
pub fn keptMode(m: *const uapi.ModeInfo) uapi.ModeInfo {
    var k = m.*;
    k.type &= uapi.MODE_TYPE.ALL;
    k.name[uapi.DISPLAY_MODE_LEN - 1] = 0;
    k.vrefresh = vrefresh(&k);
    return k;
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
        // Neither import nor export: `dma-buf` is not there yet.
        uapi.CAP.PRIME => 0,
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

/// A client's capabilities (`DRM_IOCTL_SET_CLIENT_CAP`).
pub const ClientCaps = struct {
    stereo: bool = false,
    universal_planes: bool = false,
    aspect_ratio: bool = false,

    /// `EOPNOTSUPP` for atomic commits, which this device has not (a
    /// driver without `DRIVER_ATOMIC`), `EINVAL` for a value past 1, for
    /// writeback connectors (atomic first) and for a capability unknown.
    pub fn set(c: *ClientCaps, cap: u64, value: u64) ?E {
        switch (cap) {
            uapi.CLIENT_CAP.ATOMIC => return .OPNOTSUPP,
            uapi.CLIENT_CAP.WRITEBACK_CONNECTORS => return .INVAL,
            uapi.CLIENT_CAP.STEREO_3D, uapi.CLIENT_CAP.UNIVERSAL_PLANES, uapi.CLIENT_CAP.ASPECT_RATIO => {},
            else => return .INVAL,
        }
        if (value > 1) return .INVAL;
        const on = value == 1;
        switch (cap) {
            uapi.CLIENT_CAP.STEREO_3D => c.stereo = on,
            uapi.CLIENT_CAP.UNIVERSAL_PLANES => c.universal_planes = on,
            else => c.aspect_ratio = on,
        }
        return null;
    }
};

/// `DRM_IOCTL_SET_VERSION` (`drm_setversion`): `EINVAL` for an interface
/// or driver version this one is not; `v` then says the versions there
/// are, either way.
pub fn setVersion(v: *uapi.SetVersion) ?E {
    var e: ?E = null;
    if (v.drm_di_major != -1) {
        if (v.drm_di_major != IF_MAJOR or v.drm_di_minor < 0 or v.drm_di_minor > IF_MINOR) e = .INVAL;
    }
    if (e == null and v.drm_dd_major != -1) {
        if (v.drm_dd_major != DRIVER_MAJOR or v.drm_dd_minor < 0 or v.drm_dd_minor > DRIVER_MINOR) e = .INVAL;
    }
    v.* = .{ .drm_di_major = IF_MAJOR, .drm_di_minor = IF_MINOR, .drm_dd_major = DRIVER_MAJOR, .drm_dd_minor = DRIVER_MINOR };
    return e;
}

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
