//! `/test/drm`: the display through Linux's DRM uAPI, as libdrm's
//! `modetest` and a compositor's DRM backend use it. The device's
//! version, capabilities and objects (two calls each: how many, then
//! them), the connector's mode and properties, the plane's formats and
//! `IN_FORMATS`; two dumb buffers made, mapped and drawn on, framebuffers
//! made of them (`ADDFB`, `ADDFB2`), the mode set (`SETCRTC`), a page
//! flip with its event read from the descriptor (`poll`, a short read, a
//! nonblocking one), `DIRTYFB`; what each call refuses; DRM master (the
//! first opener, `SET_MASTER`, `DROP_MASTER`, the rule of a file that
//! was master in its own process, a caller without `CAP_SYS_ADMIN`, what
//! a file that is not master may not call, `GET_MAGIC` and
//! `AUTH_MAGIC`); a master killed with its buffers mapped and shown, and
//! all of it gone after; the card in `/sys` as libdrm's `drmGetDevices2`
//! and udev find it (`/sys/dev/char/226:0`, the links into
//! `/sys/devices/platform`).
//!
//! What reached the screen is asked of the test kernel through a call of
//! its own (`tests/kernel/drm_cases.zig`): a pixel, a row's hash, whether
//! DRM has the screen, how many files, buffers and framebuffers there
//! are, and a panic's text drawn over the picture. Without it (run by
//! hand), those checks are left out. Exits with 0, or with the number of
//! the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const uapi = @import("drm_uapi");
const R = uapi.IOCTL;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

/// The test kernel's call (`drm_cases.zig`), and what it is asked.
const SYS_SCREEN = abi.Sys.PRIVATE_BASE + 0x120;
const Ask = enum(u64) { pixel = 0, showing = 1, counts = 2, panic_over = 3, size = 4, row_hash = 5 };

fn screen(what: Ask, a: u64, b: u64) u64 {
    return lib.syscall6(SYS_SCREEN, @backingInt(what), a, b, 0, 0, 0);
}

var checking_screen = false;

fn ioctl(fd: u64, request: u32, arg: anytype) u64 {
    return lib.syscall(Sys.ioctl, fd, request, @intFromPtr(arg));
}

fn openCard(flags: u64) u64 {
    return lib.syscall(Sys.open, @intFromPtr("/dev/dri/card0"), flags, 0);
}

fn mmap(len: u64, prot: u64, flags: u64, fd: u64, off: u64) u64 {
    return lib.syscall6(Sys.mmap, 0, len, prot, flags, fd, off);
}

const PROT_RW = 3;
const MAP_SHARED = 1;
const MAP_PRIVATE = 2;

/// The picture `k` at (`x`, `y`): every pixel different from its
/// neighbours and from the other pictures'.
fn pattern(x: u32, y: u32, k: u32) u32 {
    const r = (x *% 7 +% y *% 13 +% k *% 0x55) & 0xFF;
    const g = (x ^ y ^ (k *% 0x3C)) & 0xFF;
    const b = (y +% k *% 31 +% (x >> 3)) & 0xFF;
    return r << 16 | g << 8 | b;
}

const Buffer = struct {
    handle: u32,
    pitch: u32,
    size: u64,
    pixels: [*]u32,
};

fn makeBuffer(fd: u64, w: u32, h: u32, check: u64) Buffer {
    var c: uapi.CreateDumb = .{ .width = w, .height = h, .bpp = 32 };
    expect(ioctl(fd, R.MODE_CREATE_DUMB, &c) == 0, check);
    expect(c.handle != 0 and c.pitch == w * 4 and c.size >= @as(u64, c.pitch) * h and c.size % 4096 == 0, check + 1);
    var m: uapi.MapDumb = .{ .handle = c.handle };
    expect(ioctl(fd, R.MODE_MAP_DUMB, &m) == 0 and m.offset >= 1 << 32, check + 2);
    const addr = mmap(c.size, PROT_RW, MAP_SHARED, fd, m.offset);
    expect(!lib.isError(addr), check + 3);
    return .{ .handle = c.handle, .pitch = c.pitch, .size = c.size, .pixels = @ptrFromInt(addr) };
}

fn draw(b: Buffer, w: u32, h: u32, k: u32) void {
    const stride = b.pitch / 4;
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) b.pixels[y * stride + x] = pattern(x, y, k);
    }
}

/// FNV-1a over a row of pixels, as the test kernel hashes the screen's.
fn rowHash(row: []const u32) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (std.mem.sliceAsBytes(row)) |byte| {
        h ^= byte;
        h *%= 0x100000001b3;
    }
    return h;
}

/// Whether the screen shows picture `k` (a few pixels and rows of it),
/// when the test kernel can say.
fn shows(w: u32, h: u32, k: u32, b: Buffer) bool {
    if (!checking_screen) return true;
    if (screen(.showing, 0, 0) != 1) return false;
    const points = [_][2]u32{ .{ 0, 0 }, .{ w - 1, 0 }, .{ 0, h - 1 }, .{ w - 1, h - 1 }, .{ w / 2, h / 2 }, .{ 17, 301 % h } };
    for (points) |p| {
        if (screen(.pixel, p[0], p[1]) != pattern(p[0], p[1], k)) return false;
    }
    const stride = b.pitch / 4;
    for ([_]u32{ 0, 1, h / 3, h / 2, h - 1 }) |y| {
        if (screen(.row_hash, y, 0) != rowHash(b.pixels[y * stride ..][0..w])) return false;
    }
    return true;
}

fn showing() bool {
    return !checking_screen or screen(.showing, 0, 0) == 1;
}

fn notShowing() bool {
    return !checking_screen or screen(.showing, 0, 0) == 0;
}

const Counts = struct { files: u64, gems: u64, fbs: u64, blobs: u64 = 0 };

fn counts() Counts {
    const c = screen(.counts, 0, 0);
    return .{ .files = c & 0xFFFF, .gems = c >> 16 & 0xFFFF, .fbs = c >> 32 & 0xFFFF, .blobs = c >> 48 };
}

fn setCrtc(fd: u64, fb: u32, mode: *const uapi.ModeInfo, x: u32, connector: *const u32, count: u32) u64 {
    var c: uapi.Crtc = .{ .crtc_id = crtc_id, .fb_id = fb, .x = x, .mode_valid = 1, .mode = mode.*, .set_connectors_ptr = @intFromPtr(connector), .count_connectors = count };
    return ioctl(fd, R.MODE_SETCRTC, &c);
}

fn flip(fd: u64, fb: u32, flags: u32, data: u64) u64 {
    var p: uapi.CrtcPageFlip = .{ .crtc_id = crtc_id, .fb_id = fb, .flags = flags, .user_data = data };
    return ioctl(fd, R.MODE_PAGE_FLIP, &p);
}

fn setMaster(fd: u64) u64 {
    return lib.syscall(Sys.ioctl, fd, R.SET_MASTER, 0);
}

fn dropMaster(fd: u64) u64 {
    return lib.syscall(Sys.ioctl, fd, R.DROP_MASTER, 0);
}

fn pollIn(fd: u64, timeout_ms: i64) i16 {
    var pfd = [_]abi.PollFd{.{ .fd = @intCast(fd), .events = abi.POLL.IN, .revents = 0 }};
    const n = lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, @bitCast(timeout_ms));
    return if (n == 1) pfd[0].revents else 0;
}

var crtc_id: u32 = 0;

pub fn main() noreturn {
    checking_screen = !lib.isError(screen(.size, 0, 0));
    const fd = openCard(abi.O.RDWR | abi.O.CLOEXEC);
    expect(!lib.isError(fd), 1);
    const base = if (checking_screen) counts() else Counts{ .files = 0, .gems = 0, .fbs = 0 };
    expect(!checking_screen or base.files == 1, 2); // this file and no other

    // The device: what it is called, and what it can do.
    var v: uapi.Version = .{};
    expect(ioctl(fd, R.VERSION, &v) == 0, 3);
    expect(v.version_major == 1 and v.name_len == 9 and v.date_len == 8 and v.desc_len > 10, 4);
    var name: [9]u8 = undefined;
    var date: [4]u8 = undefined;
    v = .{ .name_len = name.len, .name = @intFromPtr(&name), .date_len = date.len, .date = @intFromPtr(&date) };
    expect(ioctl(fd, R.VERSION, &v) == 0 and std.mem.eql(u8, &name, "simpledrm") and std.mem.eql(u8, &date, "2020") and v.date_len == 8, 5);
    // No name until the master asks for interface 1.1 or later: libdrm
    // opens a device by its driver's name only if it has none
    // (`drmOpenByName`, `modetest -M simpledrm`).
    var u: uapi.Unique = .{};
    expect(ioctl(fd, R.GET_UNIQUE, &u) == 0 and u.unique_len == 0, 6);
    var sv: uapi.SetVersion = .{ .drm_di_major = 1, .drm_di_minor = 4, .drm_dd_major = -1, .drm_dd_minor = 0 };
    expect(ioctl(fd, R.SET_VERSION, &sv) == 0 and sv.drm_di_minor == 4, 18);
    var unique_name: [24]u8 = undefined;
    u = .{ .unique_len = unique_name.len, .unique = @intFromPtr(&unique_name) };
    expect(ioctl(fd, R.GET_UNIQUE, &u) == 0 and std.mem.eql(u8, unique_name[0..u.unique_len], "simple-framebuffer.0"), 19);
    var cap: uapi.GetCap = .{ .capability = uapi.CAP.DUMB_BUFFER };
    expect(ioctl(fd, R.GET_CAP, &cap) == 0 and cap.value == 1, 7);
    cap = .{ .capability = uapi.CAP.CRTC_IN_VBLANK_EVENT };
    expect(ioctl(fd, R.GET_CAP, &cap) == 0 and cap.value == 1, 8);
    cap = .{ .capability = 0x99 };
    expect(ioctl(fd, R.GET_CAP, &cap) == lib.err(.INVAL), 9);
    // No sync objects on the firmware's framebuffer, as `simpledrm`.
    cap = .{ .capability = uapi.CAP.SYNCOBJ_TIMELINE };
    expect(ioctl(fd, R.GET_CAP, &cap) == 0 and cap.value == 0, 262);
    var sc: uapi.SyncobjCreate = .{};
    expect(ioctl(fd, R.SYNCOBJ_CREATE, &sc) == lib.err(.OPNOTSUPP), 263);
    // Atomic commits are there to ask for (`/test/drm_atomic` does); this
    // program stays a client that has not, and sees the device as one.
    var cc: uapi.SetClientCap = .{ .capability = uapi.CLIENT_CAP.ATOMIC, .value = 3 };
    expect(ioctl(fd, R.SET_CLIENT_CAP, &cc) == lib.err(.INVAL), 10); // 0, 1 or 2
    // Without universal planes, the primary plane is not listed.
    var pr: uapi.GetPlaneRes = .{};
    expect(ioctl(fd, R.MODE_GETPLANERESOURCES, &pr) == 0 and pr.count_planes == 0, 11);
    cc = .{ .capability = uapi.CLIENT_CAP.UNIVERSAL_PLANES, .value = 1 };
    expect(ioctl(fd, R.SET_CLIENT_CAP, &cc) == 0, 12);
    // An unknown number, and one Linux has that this device does not.
    expect(lib.syscall(Sys.ioctl, fd, uapi.ioc(3, 0x40, 8), @intFromPtr(&cap)) == lib.err(.INVAL), 13);
    expect(lib.syscall(Sys.ioctl, fd, uapi.ioc(3, uapi.NR.GEM_FLINK, 12), @intFromPtr(&cap)) == lib.err(.INVAL), 14);
    expect(lib.syscall(Sys.ioctl, fd, R.VERSION, 16) == lib.err(.FAULT), 15);
    // `write` it has not.
    expect(lib.syscall(Sys.write, fd, @intFromPtr(&name), 1) == lib.err(.INVAL), 16);
    var st: abi.Stat = .{};
    expect(lib.syscall(Sys.fstat, fd, @intFromPtr(&st), 0) == 0 and st.mode & abi.S.IFMT == abi.S.IFCHR and st.rdev == 226 << 8, 17);

    // Its objects: how many, then which.
    var res: uapi.CardRes = .{};
    expect(ioctl(fd, R.MODE_GETRESOURCES, &res) == 0, 20);
    expect(res.count_fbs == 0 and res.count_crtcs == 1 and res.count_connectors == 1 and res.count_encoders == 1, 21);
    var connector_id: u32 = 0;
    var encoder_id: u32 = 0;
    res = .{ .count_crtcs = 1, .count_connectors = 1, .count_encoders = 1, .crtc_id_ptr = @intFromPtr(&crtc_id), .connector_id_ptr = @intFromPtr(&connector_id), .encoder_id_ptr = @intFromPtr(&encoder_id) };
    expect(ioctl(fd, R.MODE_GETRESOURCES, &res) == 0 and crtc_id != 0 and connector_id != 0 and encoder_id != 0, 22);
    const w = res.min_width;
    const h = res.min_height;
    expect(w >= 640 and h >= 400 and res.max_width >= w and res.max_height >= h, 23);
    if (checking_screen) expect(screen(.size, 0, 0) == w | @as(u64, h) << 32, 24);

    // The connector: connected, one mode (the screen's), five properties.
    var con: uapi.GetConnector = .{ .connector_id = connector_id };
    expect(ioctl(fd, R.MODE_GETCONNECTOR, &con) == 0, 30);
    expect(con.connection == uapi.CONNECTED and con.count_modes == 1 and con.count_encoders == 1 and con.count_props == 5 and con.encoder_id == 0, 31);
    var mode: uapi.ModeInfo = .{};
    var enc_list: u32 = 0;
    var prop_ids: [5]u32 = undefined;
    var prop_values: [5]u64 = undefined;
    con = .{ .connector_id = connector_id, .count_modes = 1, .modes_ptr = @intFromPtr(&mode), .count_encoders = 1, .encoders_ptr = @intFromPtr(&enc_list), .count_props = 5, .props_ptr = @intFromPtr(&prop_ids), .prop_values_ptr = @intFromPtr(&prop_values) };
    expect(ioctl(fd, R.MODE_GETCONNECTOR, &con) == 0, 32);
    expect(mode.hdisplay == w and mode.vdisplay == h and mode.vrefresh == 60 and mode.type & uapi.MODE_TYPE.PREFERRED != 0 and enc_list == encoder_id, 33);
    expect(con.mm_width > 0 and con.mm_height > 0, 34);
    // Each property by its number: DPMS, an enum of four, off for now.
    var dpms_id: u32 = 0;
    for (prop_ids, prop_values) |id, value| {
        var p: uapi.GetProperty = .{ .prop_id = id };
        expect(ioctl(fd, R.MODE_GETPROPERTY, &p) == 0, 35);
        if (!std.mem.eql(u8, std.mem.sliceTo(&p.name, 0), "DPMS")) continue;
        dpms_id = id;
        expect(p.flags == uapi.PROP.ENUM and p.count_enum_blobs == 4 and p.count_values == 4 and value == uapi.DPMS.OFF, 36);
        var enums: [4]uapi.PropertyEnum = undefined;
        p = .{ .prop_id = id, .count_enum_blobs = 4, .enum_blob_ptr = @intFromPtr(&enums) };
        expect(ioctl(fd, R.MODE_GETPROPERTY, &p) == 0 and std.mem.eql(u8, std.mem.sliceTo(&enums[3].name, 0), "Off") and enums[3].value == 3, 37);
    }
    expect(dpms_id != 0, 38);
    var gp: uapi.GetProperty = .{ .prop_id = 9999 };
    expect(ioctl(fd, R.MODE_GETPROPERTY, &gp) == lib.err(.NOENT), 39);

    // The encoder and the CRTC: nothing shown yet.
    var enc: uapi.GetEncoder = .{ .encoder_id = encoder_id };
    expect(ioctl(fd, R.MODE_GETENCODER, &enc) == 0 and enc.possible_crtcs == 1 and enc.crtc_id == 0, 40);
    var crtc: uapi.Crtc = .{ .crtc_id = crtc_id };
    expect(ioctl(fd, R.MODE_GETCRTC, &crtc) == 0 and crtc.mode_valid == 0 and crtc.fb_id == 0, 41);
    crtc = .{ .crtc_id = connector_id };
    expect(ioctl(fd, R.MODE_GETCRTC, &crtc) == lib.err(.NOENT), 42); // a number of another type

    // The plane: primary, XRGB8888, linear.
    var plane_id: u32 = 0;
    pr = .{ .count_planes = 1, .plane_id_ptr = @intFromPtr(&plane_id) };
    expect(ioctl(fd, R.MODE_GETPLANERESOURCES, &pr) == 0 and pr.count_planes == 1 and plane_id != 0, 43);
    var format: u32 = 0;
    var gpl: uapi.GetPlane = .{ .plane_id = plane_id, .count_format_types = 1, .format_type_ptr = @intFromPtr(&format) };
    expect(ioctl(fd, R.MODE_GETPLANE, &gpl) == 0 and gpl.count_format_types == 1 and format == uapi.FORMAT.XRGB8888 and gpl.possible_crtcs == 1 and gpl.fb_id == 0, 44);
    var plane_props: [2]u32 = undefined;
    var plane_values: [2]u64 = undefined;
    var op: uapi.ObjGetProperties = .{ .obj_id = plane_id, .obj_type = uapi.OBJECT.PLANE, .count_props = 2, .props_ptr = @intFromPtr(&plane_props), .prop_values_ptr = @intFromPtr(&plane_values) };
    expect(ioctl(fd, R.MODE_OBJ_GETPROPERTIES, &op) == 0 and op.count_props == 2 and plane_values[0] == uapi.PLANE_TYPE.PRIMARY, 45);
    var blob: [56]u8 = undefined;
    var gb: uapi.GetBlob = .{ .blob_id = @intCast(plane_values[1]) };
    expect(ioctl(fd, R.MODE_GETPROPBLOB, &gb) == 0 and gb.length == blob.len, 46);
    gb = .{ .blob_id = @intCast(plane_values[1]), .length = blob.len, .data = @intFromPtr(&blob) };
    expect(ioctl(fd, R.MODE_GETPROPBLOB, &gb) == 0 and std.mem.readInt(u32, blob[24..28], .little) == uapi.FORMAT.XRGB8888, 47);
    op = .{ .obj_id = encoder_id, .obj_type = uapi.OBJECT.ANY };
    expect(ioctl(fd, R.MODE_OBJ_GETPROPERTIES, &op) == lib.err(.INVAL), 48); // an encoder has none
    op = .{ .obj_id = plane_id, .obj_type = uapi.OBJECT.CRTC };
    expect(ioctl(fd, R.MODE_OBJ_GETPROPERTIES, &op) == lib.err(.NOENT), 49);

    // Two buffers, drawn on, and a framebuffer of each.
    const a = makeBuffer(fd, w, h, 50);
    const b = makeBuffer(fd, w, h, 54);
    expect(b.handle != a.handle, 58);
    draw(a, w, h, 0);
    draw(b, w, h, 1);
    var fa: uapi.FbCmd = .{ .width = w, .height = h, .pitch = a.pitch, .bpp = 32, .depth = 24, .handle = a.handle };
    expect(ioctl(fd, R.MODE_ADDFB, &fa) == 0 and fa.fb_id != 0, 59);
    var fb2: uapi.FbCmd2 = .{ .width = w, .height = h, .pixel_format = uapi.FORMAT.XRGB8888 };
    fb2.handles[0] = b.handle;
    fb2.pitches[0] = b.pitch;
    expect(ioctl(fd, R.MODE_ADDFB2, &fb2) == 0 and fb2.fb_id != 0 and fb2.fb_id != fa.fb_id, 60);
    const fb_a = fa.fb_id;
    const fb_b = fb2.fb_id;
    // Listed for this file, the newest first.
    var fb_ids: [2]u32 = undefined;
    res = .{ .count_fbs = 2, .fb_id_ptr = @intFromPtr(&fb_ids) };
    expect(ioctl(fd, R.MODE_GETRESOURCES, &res) == 0 and res.count_fbs == 2 and fb_ids[0] == fb_b and fb_ids[1] == fb_a, 61);
    var gf: uapi.FbCmd = .{ .fb_id = fb_a };
    expect(ioctl(fd, R.MODE_GETFB, &gf) == 0 and gf.width == w and gf.bpp == 32 and gf.depth == 24 and gf.pitch == a.pitch and gf.handle != 0 and gf.handle != a.handle, 62);
    expect(lib.syscall(Sys.ioctl, fd, R.GEM_CLOSE, @intFromPtr(&uapi.GemClose{ .handle = gf.handle })) == 0, 63);
    // What ADDFB2 refuses.
    var bad = fb2;
    bad.pixel_format = uapi.FORMAT.ARGB8888;
    expect(ioctl(fd, R.MODE_ADDFB2, &bad) == lib.err(.INVAL), 64);
    bad = fb2;
    bad.handles[0] = 99;
    expect(ioctl(fd, R.MODE_ADDFB2, &bad) == lib.err(.NOENT), 65);
    bad = fb2;
    bad.pitches[0] = b.pitch - 4;
    expect(ioctl(fd, R.MODE_ADDFB2, &bad) == lib.err(.INVAL), 66);
    bad = fb2;
    bad.width = w - 1; // less than the screen
    expect(ioctl(fd, R.MODE_ADDFB2, &bad) == lib.err(.INVAL), 67);
    var small: uapi.CreateDumb = .{ .width = 16, .height = 16, .bpp = 32 };
    expect(ioctl(fd, R.MODE_CREATE_DUMB, &small) == 0, 68);
    bad = fb2;
    bad.handles[0] = small.handle; // a buffer too small for it
    expect(ioctl(fd, R.MODE_ADDFB2, &bad) == lib.err(.INVAL), 69);
    expect(ioctl(fd, R.MODE_DESTROY_DUMB, &uapi.DestroyDumb{ .handle = small.handle }) == 0, 70);
    expect(ioctl(fd, R.MODE_DESTROY_DUMB, &uapi.DestroyDumb{ .handle = small.handle }) == lib.err(.INVAL), 71);
    var cd: uapi.CreateDumb = .{ .width = 0, .height = 16, .bpp = 32 };
    expect(ioctl(fd, R.MODE_CREATE_DUMB, &cd) == lib.err(.INVAL), 72);
    // What mmap refuses: a private mapping, an offset of no buffer.
    var md: uapi.MapDumb = .{ .handle = a.handle };
    expect(ioctl(fd, R.MODE_MAP_DUMB, &md) == 0, 73);
    expect(mmap(4096, PROT_RW, MAP_PRIVATE, fd, md.offset) == lib.err(.INVAL), 74);
    expect(mmap(4096, PROT_RW, MAP_SHARED, fd, 4096) == lib.err(.INVAL), 75);
    expect(mmap(a.size + 4096, PROT_RW, MAP_SHARED, fd, md.offset) == lib.err(.INVAL), 76);
    md = .{ .handle = 77 };
    expect(ioctl(fd, R.MODE_MAP_DUMB, &md) == lib.err(.NOENT), 77);
    if (checking_screen) {
        const c = counts();
        expect(c.gems == base.gems + 2 and c.fbs == base.fbs + 2 and c.blobs == 0, 78);
        expect(notShowing(), 79);
    }

    // What SETCRTC refuses.
    expect(setCrtc(fd, fb_a, &mode, 1, &connector_id, 1) == lib.err(.NOSPC), 80); // the framebuffer does not reach
    expect(setCrtc(fd, fb_a, &mode, 0x10000, &connector_id, 1) == lib.err(.RANGE), 81);
    expect(setCrtc(fd, 999, &mode, 0, &connector_id, 1) == lib.err(.NOENT), 82);
    expect(setCrtc(fd, fb_a, &mode, 0, &connector_id, 0) == lib.err(.INVAL), 83);
    expect(setCrtc(fd, fb_a, &mode, 0, &crtc_id, 1) == lib.err(.NOENT), 84); // no such connector
    var other = mode;
    other.hdisplay -= 8; // a size the screen has not
    other.hsync_start -= 8;
    other.hsync_end -= 8;
    other.htotal -= 8;
    expect(setCrtc(fd, fb_a, &other, 0, &connector_id, 1) == lib.err(.INVAL), 85);
    expect(setCrtc(fd, std.math.maxInt(u32), &mode, 0, &connector_id, 1) == lib.err(.INVAL), 86); // "the current one": none
    expect(flip(fd, fb_b, uapi.PAGE_FLIP.EVENT, 1) == lib.err(.BUSY), 87); // nothing shown to flip

    // The mode set: the screen is DRM's and shows the first picture.
    expect(setCrtc(fd, fb_a, &mode, 0, &connector_id, 1) == 0, 90);
    expect(shows(w, h, 0, a), 91);
    crtc = .{ .crtc_id = crtc_id };
    expect(ioctl(fd, R.MODE_GETCRTC, &crtc) == 0 and crtc.mode_valid == 1 and crtc.fb_id == fb_a and crtc.mode.hdisplay == w, 92);
    enc = .{ .encoder_id = encoder_id };
    expect(ioctl(fd, R.MODE_GETENCODER, &enc) == 0 and enc.crtc_id == crtc_id, 93);
    con = .{ .connector_id = connector_id, .count_props = 5, .props_ptr = @intFromPtr(&prop_ids), .prop_values_ptr = @intFromPtr(&prop_values) };
    expect(ioctl(fd, R.MODE_GETCONNECTOR, &con) == 0 and con.encoder_id == encoder_id, 94);
    for (prop_ids, prop_values) |id, value| {
        if (id == dpms_id) expect(value == uapi.DPMS.ON, 95);
    }
    gpl = .{ .plane_id = plane_id };
    expect(ioctl(fd, R.MODE_GETPLANE, &gpl) == 0 and gpl.fb_id == fb_a and gpl.crtc_id == crtc_id, 96);

    // A page flip, and its event.
    expect(pollIn(fd, 0) == 0, 100);
    expect(flip(fd, fb_b, uapi.PAGE_FLIP.EVENT, 0x1234_5678_9abc) == 0, 101);
    expect(shows(w, h, 1, b), 102);
    expect(pollIn(fd, 1000) & abi.POLL.IN != 0, 103);
    var events: [64]u8 align(8) = undefined;
    expect(lib.read(fd, &events) == 32, 104);
    const ev = std.mem.bytesToValue(uapi.EventVblank, events[0..32]);
    expect(ev.base.type == uapi.EVENT_FLIP_COMPLETE and ev.base.length == 32 and ev.user_data == 0x1234_5678_9abc and ev.crtc_id == crtc_id and ev.sequence == 0, 105);
    expect(ev.tv_sec != 0 or ev.tv_usec != 0, 106);
    expect(pollIn(fd, 0) == 0, 107);
    // Nonblocking: nothing to read is EAGAIN.
    expect(lib.syscall(Sys.fcntl, fd, 4, abi.O.RDWR | abi.O.NONBLOCK) == 0, 108); // F_SETFL
    expect(lib.read(fd, &events) == lib.err(.AGAIN), 109);
    // Two events: a buffer too small for one reads nothing, a large one
    // reads both, whole.
    expect(flip(fd, fb_a, uapi.PAGE_FLIP.EVENT, 1) == 0, 110);
    expect(flip(fd, fb_b, uapi.PAGE_FLIP.EVENT, 2) == 0, 111);
    expect(lib.read(fd, events[0..16]) == 0, 112);
    expect(lib.read(fd, events[0..40]) == 32 and std.mem.bytesToValue(uapi.EventVblank, events[0..32]).user_data == 1, 113);
    expect(flip(fd, fb_a, uapi.PAGE_FLIP.EVENT, 3) == 0, 114);
    expect(lib.read(fd, &events) == 64 and std.mem.bytesToValue(uapi.EventVblank, events[0..32]).user_data == 2 and std.mem.bytesToValue(uapi.EventVblank, events[32..64]).user_data == 3, 115);
    expect(lib.syscall(Sys.fcntl, fd, 4, abi.O.RDWR) == 0, 116);
    // A flip without an event; what a flip refuses.
    expect(flip(fd, fb_a, 0, 0) == 0 and pollIn(fd, 0) == 0, 117);
    expect(shows(w, h, 0, a), 118);
    expect(flip(fd, fb_b, 0x10, 0) == lib.err(.INVAL), 119);
    expect(flip(fd, fb_b, uapi.PAGE_FLIP.ASYNC, 0) == lib.err(.INVAL), 120);
    expect(flip(fd, 999, 0, 0) == lib.err(.NOENT), 121);
    var pf: uapi.CrtcPageFlip = .{ .crtc_id = connector_id, .fb_id = fb_b };
    expect(ioctl(fd, R.MODE_PAGE_FLIP, &pf) == lib.err(.NOENT), 122);
    expect(lib.syscall(Sys.ioctl, fd, R.WAIT_VBLANK, @intFromPtr(&events)) == lib.err(.OPNOTSUPP), 123);

    // DIRTYFB: what is drawn into the buffer shown reaches the screen
    // when it is said, and not before.
    const stride = a.pitch / 4;
    for (100..110) |y| {
        for (200..260) |x| a.pixels[y * stride + x] = 0x00FF00FF;
    }
    if (checking_screen) expect(screen(.pixel, 210, 105) == pattern(210, 105, 0), 130);
    var clip: uapi.ClipRect = .{ .x1 = 200, .y1 = 100, .x2 = 260, .y2 = 110 };
    var dirty: uapi.FbDirtyCmd = .{ .fb_id = fb_a, .num_clips = 1, .clips_ptr = @intFromPtr(&clip) };
    expect(ioctl(fd, R.MODE_DIRTYFB, &dirty) == 0, 131);
    if (checking_screen) expect(screen(.pixel, 210, 105) == 0x00FF00FF and screen(.pixel, 199, 105) == pattern(199, 105, 0), 132);
    dirty = .{ .fb_id = fb_a, .num_clips = 1 };
    expect(ioctl(fd, R.MODE_DIRTYFB, &dirty) == lib.err(.INVAL), 133); // a count and no rectangles
    draw(a, w, h, 0);
    dirty = .{ .fb_id = fb_a };
    expect(ioctl(fd, R.MODE_DIRTYFB, &dirty) == 0, 134); // the whole of it
    expect(shows(w, h, 0, a), 135);

    // DPMS off blanks the screen, on shows the picture again.
    var sp: uapi.ConnectorSetProperty = .{ .connector_id = connector_id, .prop_id = dpms_id, .value = uapi.DPMS.OFF };
    expect(ioctl(fd, R.MODE_SETPROPERTY, &sp) == 0, 136);
    if (checking_screen) expect(screen(.pixel, w / 2, h / 2) == 0 and screen(.showing, 0, 0) == 1, 137);
    sp.value = 7;
    // Any other value is taken, and is off (Linux does not check it on
    // a driver with atomic commits).
    expect(ioctl(fd, R.MODE_SETPROPERTY, &sp) == 0, 138);
    sp.value = uapi.DPMS.ON;
    expect(ioctl(fd, R.MODE_SETPROPERTY, &sp) == 0, 139);
    expect(shows(w, h, 0, a), 140);
    sp = .{ .connector_id = connector_id, .prop_id = prop_ids[0], .value = 0 }; // EDID: not to be set
    expect(ioctl(fd, R.MODE_SETPROPERTY, &sp) == lib.err(.INVAL), 141);

    // A panic draws over the picture.
    if (checking_screen) expect(screen(.panic_over, 0, 0) == 1, 142);
    expect(shows(w, h, 0, a), 143);

    // A second file: not master, and what it may not do.
    const fd2 = openCard(abi.O.RDWR | abi.O.CLOEXEC);
    expect(!lib.isError(fd2), 150);
    expect(setCrtc(fd2, fb_a, &mode, 0, &connector_id, 1) == lib.err(.ACCES), 151);
    expect(flip(fd2, fb_b, 0, 0) == lib.err(.ACCES), 152);
    sp = .{ .connector_id = connector_id, .prop_id = dpms_id, .value = uapi.DPMS.OFF };
    expect(ioctl(fd2, R.MODE_SETPROPERTY, &sp) == lib.err(.ACCES), 153);
    expect(setMaster(fd2) == lib.err(.BUSY), 154); // user 0 may try; another is master
    expect(dropMaster(fd2) == lib.err(.INVAL), 155);
    res = .{};
    expect(ioctl(fd2, R.MODE_GETRESOURCES, &res) == 0 and res.count_fbs == 0 and res.count_crtcs == 1, 156); // its own framebuffers: none
    // Its buffers are its own: mapped through the other file, refused.
    const c2 = makeBuffer(fd2, 64, 64, 157);
    md = .{ .handle = c2.handle };
    expect(ioctl(fd2, R.MODE_MAP_DUMB, &md) == 0, 161);
    expect(mmap(4096, PROT_RW, MAP_SHARED, fd, md.offset) == lib.err(.ACCES), 162);
    expect(lib.syscall(Sys.munmap, @intFromPtr(c2.pixels), c2.size, 0) == 0, 163);
    // Authenticated by the master, by the number it was given, once.
    var magic: uapi.Auth = .{};
    expect(ioctl(fd2, R.GET_MAGIC, &magic) == 0 and magic.magic != 0, 164);
    var again: uapi.Auth = .{};
    expect(ioctl(fd2, R.GET_MAGIC, &again) == 0 and again.magic == magic.magic, 165);
    expect(ioctl(fd2, R.AUTH_MAGIC, &magic) == lib.err(.ACCES), 166);
    expect(ioctl(fd, R.AUTH_MAGIC, &magic) == 0, 167);
    expect(ioctl(fd, R.AUTH_MAGIC, &magic) == lib.err(.INVAL), 168);
    // Master handed over: the screen goes back to the console while
    // nobody is master, and to DRM again when the other takes it.
    expect(dropMaster(fd) == 0, 170);
    expect(notShowing(), 171);
    expect(dropMaster(fd) == lib.err(.INVAL), 172);
    expect(setMaster(fd2) == 0, 173);
    expect(shows(w, h, 0, a), 174);
    expect(setCrtc(fd, fb_a, &mode, 0, &connector_id, 1) == lib.err(.ACCES), 175);
    expect(flip(fd2, fb_b, 0, 0) == 0, 176); // any file's framebuffer
    expect(shows(w, h, 1, b), 177);
    expect(lib.close(fd2) == 0, 178); // master goes with it
    expect(notShowing(), 179);
    expect(setMaster(fd) == 0, 180);
    expect(shows(w, h, 1, b), 181);

    // Without CAP_SYS_ADMIN: master again only for a file that was, in
    // its own process.
    expect(dropMaster(fd) == 0, 190);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        const mine = openCard(abi.O.RDWR); // nobody is master: this one is
        expect(!lib.isError(mine), 191);
        const theirs = openCard(abi.O.RDWR);
        expect(!lib.isError(theirs), 192);
        expect(dropMaster(mine) == 0, 193);
        expect(lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0, 194);
        expect(setMaster(theirs) == lib.err(.ACCES), 195); // never master
        expect(dropMaster(theirs) == lib.err(.ACCES), 196);
        expect(setMaster(mine) == 0, 197);
        expect(dropMaster(mine) == 0, 198);
        expect(openCard(abi.O.RDWR) == lib.err(.ACCES), 199); // the node is user 0's alone
        lib.exit(0);
    }
    var status: i32 = -1;
    expect(lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0) == child, 200);
    expect(status == 0, if (status & 0x7F == 0) @as(u64, @intCast(status >> 8 & 0xFF)) else 200); // the child's own check
    expect(notShowing(), 201);

    // A master killed with its buffer mapped and shown: all of it goes.
    var pipe_fds: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe, @intFromPtr(&pipe_fds), 0, 0) == 0, 210);
    const before = if (checking_screen) counts() else base;
    const killed = lib.syscall(Sys.fork, 0, 0, 0);
    if (killed == 0) {
        const mine = openCard(abi.O.RDWR);
        expect(!lib.isError(mine), 211);
        const buf = makeBuffer(mine, w, h, 212);
        draw(buf, w, h, 2);
        var f: uapi.FbCmd2 = .{ .width = w, .height = h, .pixel_format = uapi.FORMAT.XRGB8888 };
        f.handles[0] = buf.handle;
        f.pitches[0] = buf.pitch;
        expect(ioctl(mine, R.MODE_ADDFB2, &f) == 0, 216);
        expect(setCrtc(mine, f.fb_id, &mode, 0, &connector_id, 1) == 0, 217);
        _ = lib.syscall(Sys.write, @intCast(pipe_fds[1]), @intFromPtr("!"), 1);
        while (true) {
            var ts: abi.TimeSpec = .{ .sec = 10, .nsec = 0 };
            _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
        }
    }
    var byte: [1]u8 = undefined;
    expect(lib.read(@intCast(pipe_fds[0]), &byte) == 1, 220);
    if (checking_screen) {
        const c = counts();
        // The mode is the one that was set: its blob is the one there was.
        expect(c.files == before.files + 1 and c.gems == before.gems + 1 and c.fbs == before.fbs + 1 and c.blobs == 1 and before.blobs == 1, 221);
        expect(screen(.showing, 0, 0) == 1 and screen(.pixel, 5, 5) == pattern(5, 5, 2), 222);
    }
    expect(lib.syscall(Sys.kill, killed, 9, 0) == 0, 223);
    expect(lib.syscall6(Sys.wait4, killed, @intFromPtr(&status), 0, 0, 0, 0) == killed, 224);
    if (checking_screen) {
        const c = counts();
        expect(c.files == before.files and c.gems == before.gems and c.fbs == before.fbs and c.blobs == 0, 225);
    }
    expect(notShowing(), 226);
    // Its framebuffer was shown: the CRTC is off now.
    crtc = .{ .crtc_id = crtc_id };
    expect(ioctl(fd, R.MODE_GETCRTC, &crtc) == 0 and crtc.mode_valid == 0 and crtc.fb_id == 0, 227);
    expect(setMaster(fd) == 0, 228);
    expect(notShowing(), 229); // master, but nothing to show
    expect(setCrtc(fd, fb_b, &mode, 0, &connector_id, 1) == 0, 230);
    expect(shows(w, h, 1, b), 231);

    // /sys/class/drm, as libdrm finds the device by it.
    const sys = lib.open("/sys/class/drm/card0/dev");
    expect(!lib.isError(sys), 240);
    var text: [16]u8 = undefined;
    const n = lib.read(sys, &text);
    expect(n == 6 and std.mem.eql(u8, text[0..6], "226:0\n"), 241);
    _ = lib.close(sys);
    sysCard();

    // Taken apart: the framebuffer shown removed turns the CRTC off and
    // gives the screen back.
    var rm: uapi.RmFb = .{ .fb_id = fb_b };
    expect(ioctl(fd, R.MODE_RMFB, &rm) == 0, 250);
    expect(notShowing(), 251);
    expect(ioctl(fd, R.MODE_RMFB, &rm) == lib.err(.NOENT), 252);
    rm = .{ .fb_id = fb_a };
    expect(ioctl(fd, R.MODE_RMFB, &rm) == 0, 253);
    expect(ioctl(fd, R.MODE_DESTROY_DUMB, &uapi.DestroyDumb{ .handle = b.handle }) == 0, 254);
    expect(lib.syscall(Sys.munmap, @intFromPtr(b.pixels), b.size, 0) == 0, 255);
    // The other stays mapped and its handle open: both go with the
    // process.
    lib.exit(0);
}

var sys_buf: [256]u8 = undefined;

fn readlinkText(path: [*:0]const u8) []const u8 {
    const n = lib.syscall(Sys.readlink, @intFromPtr(path), @intFromPtr(&sys_buf), sys_buf.len);
    return if (lib.isError(n)) "" else sys_buf[0..n];
}

fn fileText(path: [*:0]const u8) []const u8 {
    const fd = lib.open(path);
    if (lib.isError(fd)) return "";
    defer _ = lib.close(fd);
    const n = lib.read(fd, &sys_buf);
    return if (lib.isError(n)) "" else sys_buf[0..n];
}

/// Whether the directory `dir` lists `name`, as a directory (`d_type` 4)
/// or a link (10).
fn lists(dir: [*:0]const u8, name: []const u8, d_type: u8) bool {
    const fd = lib.syscall(Sys.open, @intFromPtr(dir), abi.O.RDONLY | abi.O.DIRECTORY, 0);
    if (lib.isError(fd)) return false;
    defer _ = lib.close(fd);
    var dents: [1024]u8 align(8) = undefined;
    while (true) {
        const n = lib.syscall(Sys.getdents64, fd, @intFromPtr(&dents), dents.len);
        if (lib.isError(n) or n == 0) return false;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            if (std.mem.eql(u8, std.mem.sliceTo(dents[at + 19 .. at + reclen], 0), name)) return dents[at + 18] == d_type;
            at += reclen;
        }
    }
}

/// The card in `/sys`, read the way libdrm's `drmGetDevices2` reads it
/// (`drmNodeIsDRM`: `/sys/dev/char/226:0/device/drm` there;
/// `get_subsystem_type`: the last name of `device/subsystem`'s target;
/// `drmParseOFBusInfo`: `MODALIAS` of `device/uevent`;
/// `drmGetMinorNameForFD`: the card's name in `device/drm`) and udev
/// does (`/sys/dev/char/226:0` resolved to a directory with `uevent`,
/// its `subsystem`).
fn sysCard() void {
    expect(std.mem.eql(u8, readlinkText("/sys/class/drm/card0"), "../../devices/platform/simple-framebuffer.0/drm/card0"), 242);
    expect(std.mem.eql(u8, readlinkText("/sys/dev/char/226:0"), "../../devices/platform/simple-framebuffer.0/drm/card0"), 243);
    var st: abi.Stat = undefined;
    expect(lib.syscall(Sys.stat, @intFromPtr("/sys/dev/char/226:0/device/drm"), @intFromPtr(&st), 0) == 0 and st.mode & 0o170000 == 0o040000, 244);
    expect(std.mem.endsWith(u8, readlinkText("/sys/dev/char/226:0/device/subsystem"), "/platform"), 245);
    expect(std.mem.indexOf(u8, fileText("/sys/dev/char/226:0/device/uevent"), "MODALIAS=platform:simple-framebuffer\n") != null, 246);
    expect(lists("/sys/dev/char/226:0/device/drm", "card0", 4), 247);
    expect(std.mem.eql(u8, fileText("/sys/dev/char/226:0/uevent"), "MAJOR=226\nMINOR=0\nDEVNAME=dri/card0\nDEVTYPE=drm_minor\n"), 248);
    expect(std.mem.endsWith(u8, readlinkText("/sys/class/drm/card0/subsystem"), "/class/drm"), 249);
    // The connector, named by its type; the class lists both as links.
    expect(std.mem.eql(u8, fileText("/sys/class/drm/card0-Unknown-1/status"), "connected\n"), 256);
    expect(std.mem.eql(u8, fileText("/sys/class/drm/card0/card0-Unknown-1/uevent"), "DEVTYPE=drm_connector\n"), 257);
    expect(lists("/sys/class/drm", "card0", 10) and lists("/sys/class/drm", "card0-Unknown-1", 10), 258);
    expect(lists("/sys/dev/char", "226:0", 10), 259);
    // The platform bus has the device and its driver.
    expect(std.mem.eql(u8, readlinkText("/sys/bus/platform/devices/simple-framebuffer.0"), "../../../devices/platform/simple-framebuffer.0"), 260);
    expect(lib.syscall(Sys.stat, @intFromPtr("/sys/devices/platform/simple-framebuffer.0/driver/simple-framebuffer.0/drm/card0/dev"), @intFromPtr(&st), 0) == 0, 261);
}
