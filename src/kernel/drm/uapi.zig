//! Linux's DRM uAPI as far as MyOS has it: the ioctl numbers, the
//! structures they take, and the constants in them, from Linux's
//! `include/uapi/drm/drm.h`, `drm_mode.h` and `drm_fourcc.h`. Every
//! number and every layout here is held against those headers by the
//! host tests (`tests/host/drm_test.zig`, whose literals were printed by
//! a C program compiled against the headers of Linux 6.1 and later: the
//! uAPI does not change). No dependencies: the kernel (`drm.zig`,
//! `kms.zig`) and the ring-3 test program (`tests/user/drm.zig`) both
//! import it.

/// The ioctls' type byte (`DRM_IOCTL_BASE`).
pub const BASE: u8 = 'd';

/// `_IOC(dir, type, nr, size)` as Linux encodes it on x86-64.
pub fn ioc(dir: u32, nr: u8, size: usize) u32 {
    return dir << 30 | @as(u32, @intCast(size)) << 16 | @as(u32, BASE) << 8 | nr;
}

const NONE: u32 = 0;
const WRITE: u32 = 1; // `_IOW`: user to kernel
const READ: u32 = 2; // `_IOR`: kernel to user

fn io(nr: u8) u32 {
    return ioc(NONE, nr, 0);
}
fn iow(nr: u8, comptime T: type) u32 {
    return ioc(WRITE, nr, @sizeOf(T));
}
fn ior(nr: u8, comptime T: type) u32 {
    return ioc(READ, nr, @sizeOf(T));
}
fn iowr(nr: u8, comptime T: type) u32 {
    return ioc(READ | WRITE, nr, @sizeOf(T));
}

/// What a request's direction bits say: copy in, copy out.
pub fn copiesIn(request: u32) bool {
    return request >> 30 & WRITE != 0;
}
pub fn copiesOut(request: u32) bool {
    return request >> 30 & READ != 0;
}
/// The size a request names (`_IOC_SIZE`).
pub fn sizeOf(request: u32) u32 {
    return request >> 16 & 0x3FFF;
}
/// Its number (`_IOC_NR`): what Linux's `drm_ioctl` goes by.
pub fn nrOf(request: u32) u8 {
    return @truncate(request);
}

// The structures.

pub const Version = extern struct {
    version_major: i32 = 0,
    version_minor: i32 = 0,
    version_patchlevel: i32 = 0,
    name_len: u64 = 0,
    name: u64 = 0,
    date_len: u64 = 0,
    date: u64 = 0,
    desc_len: u64 = 0,
    desc: u64 = 0,
};

pub const Unique = extern struct {
    unique_len: u64 = 0,
    unique: u64 = 0,
};

pub const Auth = extern struct {
    magic: u32 = 0,
};

pub const GetCap = extern struct {
    capability: u64 = 0,
    value: u64 = 0,
};

pub const SetClientCap = extern struct {
    capability: u64 = 0,
    value: u64 = 0,
};

pub const SetVersion = extern struct {
    drm_di_major: i32 = 0,
    drm_di_minor: i32 = 0,
    drm_dd_major: i32 = 0,
    drm_dd_minor: i32 = 0,
};

pub const GemClose = extern struct {
    handle: u32 = 0,
    pad: u32 = 0,
};

pub const PrimeHandle = extern struct {
    handle: u32 = 0,
    flags: u32 = 0,
    fd: i32 = 0,
};

/// `PRIME_HANDLE_TO_FD`'s flags: the descriptor closed by `execve`, and open
/// for writing (`DRM_CLOEXEC`, `DRM_RDWR`: `O_CLOEXEC`, `O_RDWR`).
pub const PRIME_FLAG = struct {
    pub const CLOEXEC: u32 = 0o2000000;
    pub const RDWR: u32 = 0o2;
};

/// `DRM_CAP_PRIME`'s bits.
pub const PRIME_CAP = struct {
    pub const IMPORT: u64 = 0x1;
    pub const EXPORT: u64 = 0x2;
};

pub const WaitVblank = extern struct {
    type: u32 = 0,
    sequence: u32 = 0,
    signal_or_sec: u64 = 0,
    usec: u64 = 0,
};

pub const CardRes = extern struct {
    fb_id_ptr: u64 = 0,
    crtc_id_ptr: u64 = 0,
    connector_id_ptr: u64 = 0,
    encoder_id_ptr: u64 = 0,
    count_fbs: u32 = 0,
    count_crtcs: u32 = 0,
    count_connectors: u32 = 0,
    count_encoders: u32 = 0,
    min_width: u32 = 0,
    max_width: u32 = 0,
    min_height: u32 = 0,
    max_height: u32 = 0,
};

pub const DISPLAY_MODE_LEN = 32;
pub const PROP_NAME_LEN = 32;

pub const ModeInfo = extern struct {
    clock: u32 = 0,
    hdisplay: u16 = 0,
    hsync_start: u16 = 0,
    hsync_end: u16 = 0,
    htotal: u16 = 0,
    hskew: u16 = 0,
    vdisplay: u16 = 0,
    vsync_start: u16 = 0,
    vsync_end: u16 = 0,
    vtotal: u16 = 0,
    vscan: u16 = 0,
    vrefresh: u32 = 0,
    flags: u32 = 0,
    type: u32 = 0,
    name: [DISPLAY_MODE_LEN]u8 = @splat(0),
};

pub const Crtc = extern struct {
    set_connectors_ptr: u64 = 0,
    count_connectors: u32 = 0,
    crtc_id: u32 = 0,
    fb_id: u32 = 0,
    x: u32 = 0,
    y: u32 = 0,
    gamma_size: u32 = 0,
    mode_valid: u32 = 0,
    mode: ModeInfo = .{},
};

pub const SetPlane = extern struct {
    plane_id: u32 = 0,
    crtc_id: u32 = 0,
    fb_id: u32 = 0,
    flags: u32 = 0,
    crtc_x: i32 = 0,
    crtc_y: i32 = 0,
    crtc_w: u32 = 0,
    crtc_h: u32 = 0,
    src_x: u32 = 0,
    src_y: u32 = 0,
    src_h: u32 = 0,
    src_w: u32 = 0,
};

pub const GetPlane = extern struct {
    plane_id: u32 = 0,
    crtc_id: u32 = 0,
    fb_id: u32 = 0,
    possible_crtcs: u32 = 0,
    gamma_size: u32 = 0,
    count_format_types: u32 = 0,
    format_type_ptr: u64 = 0,
};

pub const GetPlaneRes = extern struct {
    plane_id_ptr: u64 = 0,
    count_planes: u32 = 0,
};

pub const GetEncoder = extern struct {
    encoder_id: u32 = 0,
    encoder_type: u32 = 0,
    crtc_id: u32 = 0,
    possible_crtcs: u32 = 0,
    possible_clones: u32 = 0,
};

pub const GetConnector = extern struct {
    encoders_ptr: u64 = 0,
    modes_ptr: u64 = 0,
    props_ptr: u64 = 0,
    prop_values_ptr: u64 = 0,
    count_modes: u32 = 0,
    count_props: u32 = 0,
    count_encoders: u32 = 0,
    encoder_id: u32 = 0,
    connector_id: u32 = 0,
    connector_type: u32 = 0,
    connector_type_id: u32 = 0,
    connection: u32 = 0,
    mm_width: u32 = 0,
    mm_height: u32 = 0,
    subpixel: u32 = 0,
    pad: u32 = 0,
};

pub const GetProperty = extern struct {
    values_ptr: u64 = 0,
    enum_blob_ptr: u64 = 0,
    prop_id: u32 = 0,
    flags: u32 = 0,
    name: [PROP_NAME_LEN]u8 = @splat(0),
    count_values: u32 = 0,
    count_enum_blobs: u32 = 0,
};

pub const PropertyEnum = extern struct {
    value: u64 = 0,
    name: [PROP_NAME_LEN]u8 = @splat(0),
};

pub const ConnectorSetProperty = extern struct {
    value: u64 = 0,
    prop_id: u32 = 0,
    connector_id: u32 = 0,
};

pub const ObjGetProperties = extern struct {
    props_ptr: u64 = 0,
    prop_values_ptr: u64 = 0,
    count_props: u32 = 0,
    obj_id: u32 = 0,
    obj_type: u32 = 0,
};

pub const ObjSetProperty = extern struct {
    value: u64 = 0,
    prop_id: u32 = 0,
    obj_id: u32 = 0,
    obj_type: u32 = 0,
};

pub const GetBlob = extern struct {
    blob_id: u32 = 0,
    length: u32 = 0,
    data: u64 = 0,
};

pub const CreateBlob = extern struct {
    data: u64 = 0,
    length: u32 = 0,
    blob_id: u32 = 0,
};

pub const DestroyBlob = extern struct {
    blob_id: u32 = 0,
};

/// An atomic commit: `count_objs` objects, for each how many properties
/// of it are set (`count_props_ptr`), and the properties and their
/// values, all objects' one after the other.
pub const Atomic = extern struct {
    flags: u32 = 0,
    count_objs: u32 = 0,
    objs_ptr: u64 = 0,
    count_props_ptr: u64 = 0,
    props_ptr: u64 = 0,
    prop_values_ptr: u64 = 0,
    reserved: u64 = 0,
    user_data: u64 = 0,
};

/// A rectangle of a framebuffer: what a `FB_DAMAGE_CLIPS` blob is made of.
pub const ModeRect = extern struct {
    x1: i32 = 0,
    y1: i32 = 0,
    x2: i32 = 0,
    y2: i32 = 0,
};

pub const FbCmd = extern struct {
    fb_id: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    pitch: u32 = 0,
    bpp: u32 = 0,
    depth: u32 = 0,
    handle: u32 = 0,
};

pub const FbCmd2 = extern struct {
    fb_id: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    pixel_format: u32 = 0,
    flags: u32 = 0,
    handles: [4]u32 = @splat(0),
    pitches: [4]u32 = @splat(0),
    offsets: [4]u32 = @splat(0),
    modifier: [4]u64 = @splat(0),
};

pub const FbDirtyCmd = extern struct {
    fb_id: u32 = 0,
    flags: u32 = 0,
    color: u32 = 0,
    num_clips: u32 = 0,
    clips_ptr: u64 = 0,
};

pub const ClipRect = extern struct {
    x1: u16 = 0,
    y1: u16 = 0,
    x2: u16 = 0,
    y2: u16 = 0,
};

pub const Cursor = extern struct {
    flags: u32 = 0,
    crtc_id: u32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    handle: u32 = 0,
};

pub const Cursor2 = extern struct {
    flags: u32 = 0,
    crtc_id: u32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    handle: u32 = 0,
    hot_x: i32 = 0,
    hot_y: i32 = 0,
};

pub const CrtcLut = extern struct {
    crtc_id: u32 = 0,
    gamma_size: u32 = 0,
    red: u64 = 0,
    green: u64 = 0,
    blue: u64 = 0,
};

pub const CrtcPageFlip = extern struct {
    crtc_id: u32 = 0,
    fb_id: u32 = 0,
    flags: u32 = 0,
    reserved: u32 = 0,
    user_data: u64 = 0,
};

pub const CreateDumb = extern struct {
    height: u32 = 0,
    width: u32 = 0,
    bpp: u32 = 0,
    flags: u32 = 0,
    handle: u32 = 0,
    pitch: u32 = 0,
    size: u64 = 0,
};

pub const MapDumb = extern struct {
    handle: u32 = 0,
    pad: u32 = 0,
    offset: u64 = 0,
};

pub const DestroyDumb = extern struct {
    handle: u32 = 0,
};

pub const RmFb = extern struct {
    fb_id: u32 = 0,
};

/// What a read of the descriptor gives: an event's head...
pub const Event = extern struct {
    type: u32 = 0,
    length: u32 = 0,
};

/// ...and the whole of a vblank or page-flip event.
pub const EventVblank = extern struct {
    base: Event = .{},
    user_data: u64 = 0,
    tv_sec: u32 = 0,
    tv_usec: u32 = 0,
    sequence: u32 = 0,
    crtc_id: u32 = 0,
};

pub const FormatModifierBlob = extern struct {
    version: u32 = 0,
    flags: u32 = 0,
    count_formats: u32 = 0,
    formats_offset: u32 = 0,
    count_modifiers: u32 = 0,
    modifiers_offset: u32 = 0,
};

pub const FormatModifier = extern struct {
    formats: u64 = 0,
    offset: u32 = 0,
    pad: u32 = 0,
    modifier: u64 = 0,
};

// The ioctls.

pub const IOCTL = struct {
    pub const VERSION = iowr(0x00, Version);
    pub const GET_UNIQUE = iowr(0x01, Unique);
    pub const GET_MAGIC = ior(0x02, Auth);
    pub const SET_VERSION = iowr(0x07, SetVersion);
    pub const GEM_CLOSE = iow(0x09, GemClose);
    pub const GET_CAP = iowr(0x0c, GetCap);
    pub const SET_CLIENT_CAP = iow(0x0d, SetClientCap);
    pub const AUTH_MAGIC = iow(0x11, Auth);
    pub const SET_MASTER = io(0x1e);
    pub const DROP_MASTER = io(0x1f);
    pub const PRIME_HANDLE_TO_FD = iowr(0x2d, PrimeHandle);
    pub const PRIME_FD_TO_HANDLE = iowr(0x2e, PrimeHandle);
    pub const WAIT_VBLANK = iowr(0x3a, WaitVblank);
    pub const MODE_GETRESOURCES = iowr(0xA0, CardRes);
    pub const MODE_GETCRTC = iowr(0xA1, Crtc);
    pub const MODE_SETCRTC = iowr(0xA2, Crtc);
    pub const MODE_CURSOR = iowr(0xA3, Cursor);
    pub const MODE_GETGAMMA = iowr(0xA4, CrtcLut);
    pub const MODE_SETGAMMA = iowr(0xA5, CrtcLut);
    pub const MODE_GETENCODER = iowr(0xA6, GetEncoder);
    pub const MODE_GETCONNECTOR = iowr(0xA7, GetConnector);
    pub const MODE_GETPROPERTY = iowr(0xAA, GetProperty);
    pub const MODE_SETPROPERTY = iowr(0xAB, ConnectorSetProperty);
    pub const MODE_GETPROPBLOB = iowr(0xAC, GetBlob);
    pub const MODE_GETFB = iowr(0xAD, FbCmd);
    pub const MODE_ADDFB = iowr(0xAE, FbCmd);
    pub const MODE_RMFB = iowr(0xAF, RmFb);
    pub const MODE_PAGE_FLIP = iowr(0xB0, CrtcPageFlip);
    pub const MODE_DIRTYFB = iowr(0xB1, FbDirtyCmd);
    pub const MODE_CREATE_DUMB = iowr(0xB2, CreateDumb);
    pub const MODE_MAP_DUMB = iowr(0xB3, MapDumb);
    pub const MODE_DESTROY_DUMB = iowr(0xB4, DestroyDumb);
    pub const MODE_GETPLANERESOURCES = iowr(0xB5, GetPlaneRes);
    pub const MODE_GETPLANE = iowr(0xB6, GetPlane);
    pub const MODE_SETPLANE = iowr(0xB7, SetPlane);
    pub const MODE_ADDFB2 = iowr(0xB8, FbCmd2);
    pub const MODE_OBJ_GETPROPERTIES = iowr(0xB9, ObjGetProperties);
    pub const MODE_OBJ_SETPROPERTY = iowr(0xBA, ObjSetProperty);
    pub const MODE_CURSOR2 = iowr(0xBB, Cursor2);
    pub const MODE_ATOMIC = iowr(0xBC, Atomic);
    pub const MODE_CREATEPROPBLOB = iowr(0xBD, CreateBlob);
    pub const MODE_DESTROYPROPBLOB = iowr(0xBE, DestroyBlob);
    pub const SYNCOBJ_CREATE = iowr(0xBF, SyncobjCreate);
    pub const SYNCOBJ_DESTROY = iowr(0xC0, SyncobjDestroy);
    pub const SYNCOBJ_HANDLE_TO_FD = iowr(0xC1, SyncobjHandle);
    pub const SYNCOBJ_FD_TO_HANDLE = iowr(0xC2, SyncobjHandle);
    pub const SYNCOBJ_WAIT = iowr(0xC3, SyncobjWait);
    pub const SYNCOBJ_RESET = iowr(0xC4, SyncobjArray);
    pub const SYNCOBJ_SIGNAL = iowr(0xC5, SyncobjArray);
    pub const SYNCOBJ_TIMELINE_WAIT = iowr(0xCA, SyncobjTimelineWait);
    pub const SYNCOBJ_QUERY = iowr(0xCB, SyncobjTimelineArray);
    pub const SYNCOBJ_TRANSFER = iowr(0xCC, SyncobjTransfer);
    pub const SYNCOBJ_TIMELINE_SIGNAL = iowr(0xCD, SyncobjTimelineArray);
    pub const MODE_GETFB2 = iowr(0xCE, FbCmd2);
    pub const SYNCOBJ_EVENTFD = iowr(0xCF, SyncobjEventfd);
};

/// The numbers (`_IOC_NR`) of the ioctls Linux 6.1 has on a primary node
/// and MyOS does not: GEM's names, which Linux's newer drivers leave out
/// too. Each is `EINVAL` here, as an unknown number is on Linux.
pub const NR = struct {
    pub const GEM_FLINK = 0x0a;
    pub const GEM_OPEN = 0x0b;
};

// Capabilities (`DRM_CAP_*`) and client capabilities (`DRM_CLIENT_CAP_*`).

pub const CAP = struct {
    pub const DUMB_BUFFER = 0x1;
    pub const VBLANK_HIGH_CRTC = 0x2;
    pub const DUMB_PREFERRED_DEPTH = 0x3;
    pub const DUMB_PREFER_SHADOW = 0x4;
    pub const PRIME = 0x5;
    pub const TIMESTAMP_MONOTONIC = 0x6;
    pub const ASYNC_PAGE_FLIP = 0x7;
    pub const CURSOR_WIDTH = 0x8;
    pub const CURSOR_HEIGHT = 0x9;
    pub const ADDFB2_MODIFIERS = 0x10;
    pub const PAGE_FLIP_TARGET = 0x11;
    pub const CRTC_IN_VBLANK_EVENT = 0x12;
    pub const SYNCOBJ = 0x13;
    pub const SYNCOBJ_TIMELINE = 0x14;
};

pub const CLIENT_CAP = struct {
    pub const STEREO_3D = 1;
    pub const UNIVERSAL_PLANES = 2;
    pub const ATOMIC = 3;
    pub const ASPECT_RATIO = 4;
    pub const WRITEBACK_CONNECTORS = 5;
};

// Mode objects.

pub const OBJECT = struct {
    pub const ANY: u32 = 0;
    pub const CRTC: u32 = 0xcccccccc;
    pub const CONNECTOR: u32 = 0xc0c0c0c0;
    pub const ENCODER: u32 = 0xe0e0e0e0;
    pub const MODE: u32 = 0xdededede;
    pub const PROPERTY: u32 = 0xb0b0b0b0;
    pub const FB: u32 = 0xfbfbfbfb;
    pub const BLOB: u32 = 0xbbbbbbbb;
    pub const PLANE: u32 = 0xeeeeeeee;
};

pub const CONNECTOR_UNKNOWN = 0;
pub const CONNECTOR_VIRTUAL = 15;
pub const ENCODER_NONE = 0;
pub const ENCODER_VIRTUAL = 5;
pub const CONNECTED = 1;
pub const DISCONNECTED = 2;

/// Plane types, the values of its `type` property.
pub const PLANE_TYPE = struct {
    pub const OVERLAY = 0;
    pub const PRIMARY = 1;
    pub const CURSOR = 2;
};

pub const DPMS = struct {
    pub const ON = 0;
    pub const STANDBY = 1;
    pub const SUSPEND = 2;
    pub const OFF = 3;
};

pub const PROP = struct {
    pub const PENDING: u32 = 1 << 0;
    pub const RANGE: u32 = 1 << 1;
    pub const IMMUTABLE: u32 = 1 << 2;
    pub const ENUM: u32 = 1 << 3;
    pub const BLOB: u32 = 1 << 4;
    pub const BITMASK: u32 = 1 << 5;
    pub const OBJECT: u32 = 1 << 6;
    pub const SIGNED_RANGE: u32 = 2 << 6;
    pub const EXTENDED_TYPE: u32 = 0x0000ffc0;
    pub const ATOMIC: u32 = 0x80000000;
};

pub const MODE_TYPE = struct {
    pub const BUILTIN: u32 = 1 << 0;
    pub const PREFERRED: u32 = 1 << 3;
    pub const DEFAULT: u32 = 1 << 4;
    pub const USERDEF: u32 = 1 << 5;
    pub const DRIVER: u32 = 1 << 6;
    /// What a mode from a program may say (Linux's `DRM_MODE_TYPE_ALL`,
    /// of `drm_modes.h`).
    pub const ALL: u32 = PREFERRED | USERDEF | DRIVER;
};

pub const MODE_FLAG = struct {
    pub const PHSYNC: u32 = 1 << 0;
    pub const NHSYNC: u32 = 1 << 1;
    pub const PVSYNC: u32 = 1 << 2;
    pub const NVSYNC: u32 = 1 << 3;
    pub const INTERLACE: u32 = 1 << 4;
    pub const DBLSCAN: u32 = 1 << 5;
    pub const CSYNC: u32 = 1 << 6;
    pub const PCSYNC: u32 = 1 << 7;
    pub const NCSYNC: u32 = 1 << 8;
    pub const HSKEW: u32 = 1 << 9;
    pub const DBLCLK: u32 = 1 << 12;
    pub const CLKDIV2: u32 = 1 << 13;
    pub const @"3D_MASK": u32 = 0x1f << 14;
    pub const @"3D_MAX": u32 = 8 << 14; // side by side, half
    pub const PIC_AR_MASK: u32 = 0x0f << 19;
    /// What a mode may have set (Linux's `DRM_MODE_FLAG_ALL`).
    pub const ALL: u32 = PHSYNC | NHSYNC | PVSYNC | NVSYNC | INTERLACE | DBLSCAN | CSYNC | PCSYNC | NCSYNC | HSKEW | DBLCLK | CLKDIV2 | @"3D_MASK";
    /// The aspect ratios a mode may name: none, 4:3, 16:9, 64:27, 256:135.
    pub const PIC_AR_MAX: u32 = 4 << 19;
};

pub const FB = struct {
    pub const INTERLACED: u32 = 1 << 0;
    pub const MODIFIERS: u32 = 1 << 1;
};

pub const FB_DIRTY = struct {
    pub const ANNOTATE_COPY: u32 = 0x01;
    pub const ANNOTATE_FILL: u32 = 0x02;
    pub const FLAGS: u32 = 0x03;
    pub const MAX_CLIPS: u32 = 256;
};

pub const PAGE_FLIP = struct {
    pub const EVENT: u32 = 0x01;
    pub const ASYNC: u32 = 0x02;
    pub const TARGET_ABSOLUTE: u32 = 0x4;
    pub const TARGET_RELATIVE: u32 = 0x8;
    pub const TARGET: u32 = TARGET_ABSOLUTE | TARGET_RELATIVE;
    pub const FLAGS: u32 = EVENT | ASYNC | TARGET;
};

/// The flags of an atomic commit: the page flip's event and its
/// asynchronous flip, and three of its own.
pub const ATOMIC = struct {
    pub const TEST_ONLY: u32 = 0x0100;
    pub const NONBLOCK: u32 = 0x0200;
    pub const ALLOW_MODESET: u32 = 0x0400;
    pub const FLAGS: u32 = PAGE_FLIP.EVENT | PAGE_FLIP.ASYNC | TEST_ONLY | NONBLOCK | ALLOW_MODESET;
};

/// The values of a connector's `link-status`.
pub const LINK_STATUS = struct {
    pub const GOOD = 0;
    pub const BAD = 1;
};

pub const EVENT_VBLANK: u32 = 0x01;
pub const EVENT_FLIP_COMPLETE: u32 = 0x02;

/// `drm_fourcc.h`'s codes: four characters, little-endian.
fn fourcc(comptime s: *const [4]u8) u32 {
    return @as(u32, s[0]) | @as(u32, s[1]) << 8 | @as(u32, s[2]) << 16 | @as(u32, s[3]) << 24;
}

pub const FORMAT = struct {
    pub const XRGB8888 = fourcc("XR24");
    pub const ARGB8888 = fourcc("AR24");
    pub const XBGR8888 = fourcc("XB24");
    pub const ABGR8888 = fourcc("AB24");
    pub const RGB565 = fourcc("RG16");
    pub const XRGB1555 = fourcc("XR15");
    pub const RGB888 = fourcc("RG24");
    pub const XRGB2101010 = fourcc("XR30");
    pub const C8 = fourcc("C8  ");
};

pub const FORMAT_MOD_LINEAR: u64 = 0;
pub const FORMAT_MOD_INVALID: u64 = 0x00ff_ffff_ffff_ffff;

// virtio-gpu's own ioctls (`include/uapi/drm/virtgpu_drm.h`), numbered
// from `DRM_COMMAND_BASE`: what Mesa's virgl and Venus drive the 3D side
// with.

pub const COMMAND_BASE: u8 = 0x40;
/// Where the drivers' own numbers end (`DRM_COMMAND_END`): mode setting's
/// begin there.
pub const COMMAND_END: u8 = 0xA0;

pub const VirtgpuMap = extern struct {
    offset: u64 = 0,
    handle: u32 = 0,
    pad: u32 = 0,
};

pub const VirtgpuExecbuffer = extern struct {
    flags: u32 = 0,
    size: u32 = 0,
    command: u64 = 0,
    bo_handles: u64 = 0,
    num_bo_handles: u32 = 0,
    fence_fd: i32 = -1,
    ring_idx: u32 = 0,
    syncobj_stride: u32 = 0,
    num_in_syncobjs: u32 = 0,
    num_out_syncobjs: u32 = 0,
    in_syncobjs: u64 = 0,
    out_syncobjs: u64 = 0,
};

/// `EXECBUFFER`'s flags.
pub const EXECBUF = struct {
    pub const FENCE_FD_IN: u32 = 0x01;
    pub const FENCE_FD_OUT: u32 = 0x02;
    pub const RING_IDX: u32 = 0x04;
    pub const FLAGS: u32 = FENCE_FD_IN | FENCE_FD_OUT | RING_IDX;
};

pub const VirtgpuGetparam = extern struct {
    param: u64 = 0,
    /// Where the value (an `int`) is written.
    value: u64 = 0,
};

/// `GETPARAM`'s parameters.
pub const VIRTGPU_PARAM = struct {
    pub const @"3D_FEATURES": u64 = 1;
    pub const CAPSET_QUERY_FIX: u64 = 2;
    pub const RESOURCE_BLOB: u64 = 3;
    pub const HOST_VISIBLE: u64 = 4;
    pub const CROSS_DEVICE: u64 = 5;
    pub const CONTEXT_INIT: u64 = 6;
    pub const SUPPORTED_CAPSET_IDS: u64 = 7;
};

pub const VirtgpuResourceCreate = extern struct {
    target: u32 = 0,
    format: u32 = 0,
    bind: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    depth: u32 = 0,
    array_size: u32 = 0,
    last_level: u32 = 0,
    nr_samples: u32 = 0,
    flags: u32 = 0,
    bo_handle: u32 = 0,
    res_handle: u32 = 0,
    size: u32 = 0,
    stride: u32 = 0,
};

pub const VirtgpuResourceInfo = extern struct {
    bo_handle: u32 = 0,
    res_handle: u32 = 0,
    size: u32 = 0,
    blob_mem: u32 = 0,
};

pub const Virtgpu3dBox = extern struct { x: u32 = 0, y: u32 = 0, z: u32 = 0, w: u32 = 0, h: u32 = 0, d: u32 = 0 };

/// `TRANSFER_TO_HOST`, `TRANSFER_FROM_HOST`.
pub const VirtgpuTransfer = extern struct {
    bo_handle: u32 = 0,
    box: Virtgpu3dBox = .{},
    level: u32 = 0,
    offset: u32 = 0,
    stride: u32 = 0,
    layer_stride: u32 = 0,
};

pub const VirtgpuWait = extern struct {
    handle: u32 = 0,
    flags: u32 = 0,
};

pub const VIRTGPU_WAIT_NOWAIT: u32 = 1;

pub const VirtgpuGetCaps = extern struct {
    cap_set_id: u32 = 0,
    cap_set_ver: u32 = 0,
    addr: u64 = 0,
    size: u32 = 0,
    pad: u32 = 0,
};

pub const VirtgpuResourceCreateBlob = extern struct {
    blob_mem: u32 = 0,
    blob_flags: u32 = 0,
    bo_handle: u32 = 0,
    res_handle: u32 = 0,
    size: u64 = 0,
    pad: u32 = 0,
    cmd_size: u32 = 0,
    cmd: u64 = 0,
    blob_id: u64 = 0,
};

/// `RESOURCE_CREATE_BLOB`'s kinds of memory.
pub const VIRTGPU_BLOB_MEM = struct {
    pub const GUEST: u32 = 1;
    pub const HOST3D: u32 = 2;
    pub const HOST3D_GUEST: u32 = 3;
};

/// `RESOURCE_CREATE_BLOB`'s flags.
pub const VIRTGPU_BLOB_FLAG = struct {
    pub const USE_MAPPABLE: u32 = 1;
    pub const USE_SHAREABLE: u32 = 2;
    pub const USE_CROSS_DEVICE: u32 = 4;
};

pub const VirtgpuContextInit = extern struct {
    num_params: u32 = 0,
    pad: u32 = 0,
    ctx_set_params: u64 = 0,
};

pub const VirtgpuContextSetParam = extern struct {
    param: u64 = 0,
    value: u64 = 0,
};

/// `CONTEXT_INIT`'s parameters.
pub const VIRTGPU_CONTEXT_PARAM = struct {
    pub const CAPSET_ID: u64 = 1;
    pub const NUM_RINGS: u64 = 2;
    pub const POLL_RINGS_MASK: u64 = 3;
    pub const DEBUG_NAME: u64 = 4;
};

pub const VIRTGPU = struct {
    pub const MAP = iowr(COMMAND_BASE + 0x01, VirtgpuMap);
    pub const EXECBUFFER = iowr(COMMAND_BASE + 0x02, VirtgpuExecbuffer);
    pub const GETPARAM = iowr(COMMAND_BASE + 0x03, VirtgpuGetparam);
    pub const RESOURCE_CREATE = iowr(COMMAND_BASE + 0x04, VirtgpuResourceCreate);
    pub const RESOURCE_INFO = iowr(COMMAND_BASE + 0x05, VirtgpuResourceInfo);
    pub const TRANSFER_FROM_HOST = iowr(COMMAND_BASE + 0x06, VirtgpuTransfer);
    pub const TRANSFER_TO_HOST = iowr(COMMAND_BASE + 0x07, VirtgpuTransfer);
    pub const WAIT = iowr(COMMAND_BASE + 0x08, VirtgpuWait);
    pub const GET_CAPS = iowr(COMMAND_BASE + 0x09, VirtgpuGetCaps);
    pub const RESOURCE_CREATE_BLOB = iowr(COMMAND_BASE + 0x0a, VirtgpuResourceCreateBlob);
    pub const CONTEXT_INIT = iowr(COMMAND_BASE + 0x0b, VirtgpuContextInit);
};

// Sync files (`include/uapi/linux/sync_file.h`): a fence as a descriptor,
// which `EXECBUFFER` gives out and takes in.

/// The sync files' ioctls' type byte (`SYNC_IOC_MAGIC`).
pub const SYNC_BASE: u8 = '>';

pub const SyncMergeData = extern struct {
    name: [32]u8 = @splat(0),
    fd2: i32 = -1,
    fence: i32 = -1,
    flags: u32 = 0,
    pad: u32 = 0,
};

pub const SyncFenceInfo = extern struct {
    obj_name: [32]u8 = @splat(0),
    driver_name: [32]u8 = @splat(0),
    status: i32 = 0,
    flags: u32 = 0,
    timestamp_ns: u64 = 0,
};

pub const SyncFileInfo = extern struct {
    name: [32]u8 = @splat(0),
    status: i32 = 0,
    flags: u32 = 0,
    num_fences: u32 = 0,
    pad: u32 = 0,
    sync_fence_info: u64 = 0,
};

pub const SYNC_IOC = struct {
    pub const MERGE: u32 = READ_WRITE << 30 | @as(u32, @sizeOf(SyncMergeData)) << 16 | @as(u32, SYNC_BASE) << 8 | 3;
    pub const FILE_INFO: u32 = READ_WRITE << 30 | @as(u32, @sizeOf(SyncFileInfo)) << 16 | @as(u32, SYNC_BASE) << 8 | 4;
};

const READ_WRITE: u32 = READ | WRITE;

// DRM's sync objects (`include/uapi/drm/drm.h`): a fence a file holds by
// a handle, binary or a timeline of points.

pub const SyncobjCreate = extern struct {
    handle: u32 = 0,
    flags: u32 = 0,
};

pub const SyncobjDestroy = extern struct {
    handle: u32 = 0,
    pad: u32 = 0,
};

pub const SyncobjHandle = extern struct {
    handle: u32 = 0,
    flags: u32 = 0,
    fd: i32 = -1,
    pad: u32 = 0,
    point: u64 = 0,
};

pub const SyncobjTransfer = extern struct {
    src_handle: u32 = 0,
    dst_handle: u32 = 0,
    src_point: u64 = 0,
    dst_point: u64 = 0,
    flags: u32 = 0,
    pad: u32 = 0,
};

pub const SyncobjWait = extern struct {
    handles: u64 = 0,
    /// Absolute, of `CLOCK_MONOTONIC`; 0 to look without waiting.
    timeout_nsec: i64 = 0,
    count_handles: u32 = 0,
    flags: u32 = 0,
    first_signaled: u32 = 0,
    pad: u32 = 0,
    deadline_nsec: u64 = 0,
};

pub const SyncobjTimelineWait = extern struct {
    handles: u64 = 0,
    points: u64 = 0,
    timeout_nsec: i64 = 0,
    count_handles: u32 = 0,
    flags: u32 = 0,
    first_signaled: u32 = 0,
    pad: u32 = 0,
    deadline_nsec: u64 = 0,
};

pub const SyncobjEventfd = extern struct {
    handle: u32 = 0,
    flags: u32 = 0,
    point: u64 = 0,
    fd: i32 = -1,
    pad: u32 = 0,
};

pub const SyncobjArray = extern struct {
    handles: u64 = 0,
    count_handles: u32 = 0,
    pad: u32 = 0,
};

pub const SyncobjTimelineArray = extern struct {
    handles: u64 = 0,
    points: u64 = 0,
    count_handles: u32 = 0,
    flags: u32 = 0,
};

pub const SYNCOBJ = struct {
    pub const CREATE_SIGNALED: u32 = 1 << 0;
    pub const FD_TO_HANDLE_IMPORT_SYNC_FILE: u32 = 1 << 0;
    pub const FD_TO_HANDLE_TIMELINE: u32 = 1 << 1;
    pub const HANDLE_TO_FD_EXPORT_SYNC_FILE: u32 = 1 << 0;
    pub const HANDLE_TO_FD_TIMELINE: u32 = 1 << 1;
    pub const WAIT_ALL: u32 = 1 << 0;
    pub const WAIT_FOR_SUBMIT: u32 = 1 << 1;
    pub const WAIT_AVAILABLE: u32 = 1 << 2;
    pub const WAIT_DEADLINE: u32 = 1 << 3;
    pub const QUERY_LAST_SUBMITTED: u32 = 1 << 0;
};

/// virtio-gpu's `EXECBUFFER` names sync objects so: a handle, its flags
/// (`VIRTGPU_EXECBUF_SYNCOBJ_RESET` for one waited for: reset after) and
/// a point.
pub const VirtgpuExecbufferSyncobj = extern struct {
    handle: u32 = 0,
    flags: u32 = 0,
    point: u64 = 0,
};

pub const VIRTGPU_EXECBUF_SYNCOBJ_RESET: u32 = 0x01;
