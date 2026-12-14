//! `/test/drm_atomic`: atomic mode setting through Linux's DRM uAPI, as
//! a Wayland compositor's DRM backend and libdrm's `modetest -a` use it.
//! The client capability and what it changes in what is listed; every
//! property found by its name; property blobs; `GETFB2`; wlroots'
//! sequence (everything off, a tested and then a real first mode set
//! with `DRM_MODE_ATOMIC_ALLOW_MODESET`, flips with
//! `DRM_MODE_ATOMIC_NONBLOCK | DRM_MODE_PAGE_FLIP_EVENT` and their
//! events, damage, the output turned off) and modetest's; what a commit
//! refuses, and that a refused or only tested commit changed nothing;
//! a plane that shows another part of a larger framebuffer; the legacy
//! calls and the atomic ones seeing one state; a master killed with a
//! mode, a blob and a framebuffer of its own.
//!
//! What reached the screen is asked of the test kernel as `/test/drm`
//! asks it (`tests/kernel/drm_cases.zig`). Exits with 0, or with the
//! number of the first failing check.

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
const A = uapi.ATOMIC;
const EVENT = uapi.PAGE_FLIP.EVENT;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

const SYS_SCREEN = abi.Sys.PRIVATE_BASE + 0x120;
const Ask = enum(u64) { pixel = 0, showing = 1, counts = 2, size = 4, row_hash = 5, screen_hash = 6 };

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

/// The picture `k` at (`x`, `y`), as `/test/drm` draws them.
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
    fb: u32 = 0,
};

/// A dumb buffer of `bw` by `bh`, mapped, with picture `k` drawn on it,
/// and a framebuffer of it.
fn makeBuffer(fd: u64, bw: u32, bh: u32, k: u32, check: u64) Buffer {
    var c: uapi.CreateDumb = .{ .width = bw, .height = bh, .bpp = 32 };
    expect(ioctl(fd, R.MODE_CREATE_DUMB, &c) == 0 and c.handle != 0, check);
    var m: uapi.MapDumb = .{ .handle = c.handle };
    expect(ioctl(fd, R.MODE_MAP_DUMB, &m) == 0, check + 1);
    const addr = lib.syscall6(Sys.mmap, 0, c.size, 3, 1, fd, m.offset);
    expect(!lib.isError(addr), check + 2);
    var b: Buffer = .{ .handle = c.handle, .pitch = c.pitch, .size = c.size, .pixels = @ptrFromInt(addr) };
    draw(b, bw, bh, k);
    var f: uapi.FbCmd2 = .{ .width = bw, .height = bh, .pixel_format = uapi.FORMAT.XRGB8888 };
    f.handles[0] = c.handle;
    f.pitches[0] = c.pitch;
    expect(ioctl(fd, R.MODE_ADDFB2, &f) == 0 and f.fb_id != 0, check + 3);
    b.fb = f.fb_id;
    return b;
}

fn draw(b: Buffer, bw: u32, bh: u32, k: u32) void {
    const stride = b.pitch / 4;
    var y: u32 = 0;
    while (y < bh) : (y += 1) {
        var x: u32 = 0;
        while (x < bw) : (x += 1) b.pixels[y * stride + x] = pattern(x, y, k);
    }
}

fn rowHash(row: []const u32) u64 {
    var hash: u64 = 0xcbf29ce484222325;
    for (std.mem.sliceAsBytes(row)) |byte| {
        hash ^= byte;
        hash *%= 0x100000001b3;
    }
    return hash;
}

/// Whether the screen shows the buffer `b` from (`ox`, `oy`) of it:
/// a few pixels and whole rows, when the test kernel can say.
fn showsFrom(b: Buffer, ox: u32, oy: u32) bool {
    if (!checking_screen) return true;
    if (screen(.showing, 0, 0) != 1) return false;
    const stride = b.pitch / 4;
    const points = [_][2]u32{ .{ 0, 0 }, .{ w - 1, 0 }, .{ 0, h - 1 }, .{ w - 1, h - 1 }, .{ w / 2, h / 2 }, .{ 17, 301 % h } };
    for (points) |p| {
        if (screen(.pixel, p[0], p[1]) != b.pixels[(p[1] + oy) * stride + p[0] + ox]) return false;
    }
    for ([_]u32{ 0, 1, h / 3, h / 2, h - 1 }) |y| {
        if (screen(.row_hash, y, 0) != rowHash(b.pixels[(y + oy) * stride + ox ..][0..w])) return false;
    }
    return true;
}

fn shows(b: Buffer) bool {
    return showsFrom(b, 0, 0);
}

fn notShowing() bool {
    return !checking_screen or screen(.showing, 0, 0) == 0;
}

fn pixelIs(x: u32, y: u32, value: u32) bool {
    return !checking_screen or screen(.pixel, x, y) == value;
}

fn blobCount() u64 {
    return if (checking_screen) screen(.counts, 0, 0) >> 48 else 0;
}

fn pollIn(fd: u64, timeout_ms: i64) i16 {
    var pfd = [_]abi.PollFd{.{ .fd = @intCast(fd), .events = abi.POLL.IN, .revents = 0 }};
    const n = lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, @bitCast(timeout_ms));
    return if (n == 1) pfd[0].revents else 0;
}

/// The next event of `fd`, which must be there.
fn event(fd: u64) uapi.EventVblank {
    var bytes: [32]u8 align(8) = undefined;
    if (pollIn(fd, 1000) & abi.POLL.IN == 0 or lib.read(fd, &bytes) != 32) return .{};
    return std.mem.bytesToValue(uapi.EventVblank, &bytes);
}

fn flipped(e: uapi.EventVblank, data: u64) bool {
    return e.base.type == uapi.EVENT_FLIP_COMPLETE and e.base.length == 32 and e.user_data == data and e.crtc_id == crtc_id and e.sequence == 0;
}

fn signed(v: i64) u64 {
    return @bitCast(v);
}

/// An atomic commit being put together, as libdrm's `drmModeAtomicReq`:
/// properties of objects, sent grouped by object.
const Req = struct {
    objs: [4]u32 = undefined,
    counts: [4]u32 = undefined,
    props: [40]u32 = undefined,
    values: [40]u64 = undefined,
    n_objs: u32 = 0,
    n_props: u32 = 0,

    fn add(r: *Req, obj: u32, prop: u32, value: u64) void {
        if (r.n_objs == 0 or r.objs[r.n_objs - 1] != obj) {
            r.objs[r.n_objs] = obj;
            r.counts[r.n_objs] = 0;
            r.n_objs += 1;
        }
        r.counts[r.n_objs - 1] += 1;
        r.props[r.n_props] = prop;
        r.values[r.n_props] = value;
        r.n_props += 1;
    }

    fn arg(r: *Req, flags: u32, data: u64) uapi.Atomic {
        return .{ .flags = flags, .count_objs = r.n_objs, .objs_ptr = @intFromPtr(&r.objs), .count_props_ptr = @intFromPtr(&r.counts), .props_ptr = @intFromPtr(&r.props), .prop_values_ptr = @intFromPtr(&r.values), .user_data = data };
    }

    fn commit(r: *Req, fd: u64, flags: u32, data: u64) u64 {
        var a = r.arg(flags, data);
        return ioctl(fd, R.MODE_ATOMIC, &a);
    }
};

/// One property set, alone in a commit.
fn one(fd: u64, flags: u32, obj: u32, prop: u32, value: u64) u64 {
    var r: Req = .{};
    r.add(obj, prop, value);
    return r.commit(fd, flags, 0);
}

var w: u32 = 0;
var h: u32 = 0;
var crtc_id: u32 = 0;
var connector_id: u32 = 0;
var encoder_id: u32 = 0;
var plane_id: u32 = 0;

/// The properties by their numbers, found by their names as a client
/// finds them.
var p_fb: u32 = 0;
var p_crtc: u32 = 0;
var p_src_x: u32 = 0;
var p_src_y: u32 = 0;
var p_src_w: u32 = 0;
var p_src_h: u32 = 0;
var p_crtc_x: u32 = 0;
var p_crtc_y: u32 = 0;
var p_crtc_w: u32 = 0;
var p_crtc_h: u32 = 0;
var p_damage: u32 = 0;
var p_fence: u32 = 0;
var p_type: u32 = 0;
var c_active: u32 = 0;
var c_mode: u32 = 0;
var c_vrr: u32 = 0;
var n_crtc: u32 = 0;
var n_dpms: u32 = 0;
var n_link: u32 = 0;

/// How many properties `fd` is shown of an object.
fn listed(fd: u64, obj: u32) u32 {
    var op: uapi.ObjGetProperties = .{ .obj_id = obj, .obj_type = uapi.OBJECT.ANY };
    if (ioctl(fd, R.MODE_OBJ_GETPROPERTIES, &op) != 0) return 999;
    return op.count_props;
}

/// The number of the object's property called `name`, 0 if it has none.
fn find(fd: u64, obj: u32, name: []const u8) u32 {
    var ids: [16]u32 = undefined;
    var values: [16]u64 = undefined;
    var op: uapi.ObjGetProperties = .{ .obj_id = obj, .obj_type = uapi.OBJECT.ANY, .count_props = 16, .props_ptr = @intFromPtr(&ids), .prop_values_ptr = @intFromPtr(&values) };
    if (ioctl(fd, R.MODE_OBJ_GETPROPERTIES, &op) != 0) return 0;
    for (ids[0..op.count_props]) |id| {
        var p: uapi.GetProperty = .{ .prop_id = id };
        if (ioctl(fd, R.MODE_GETPROPERTY, &p) != 0) return 0;
        if (std.mem.eql(u8, std.mem.sliceTo(&p.name, 0), name)) return id;
    }
    return 0;
}

/// The value of the object's property, all ones if it is not listed.
fn get(fd: u64, obj: u32, prop: u32) u64 {
    var ids: [16]u32 = undefined;
    var values: [16]u64 = undefined;
    var op: uapi.ObjGetProperties = .{ .obj_id = obj, .obj_type = uapi.OBJECT.ANY, .count_props = 16, .props_ptr = @intFromPtr(&ids), .prop_values_ptr = @intFromPtr(&values) };
    if (ioctl(fd, R.MODE_OBJ_GETPROPERTIES, &op) != 0) return std.math.maxInt(u64);
    for (ids[0..op.count_props], values[0..op.count_props]) |id, value| {
        if (id == prop) return value;
    }
    return std.math.maxInt(u64);
}

fn setObj(fd: u64, obj: u32, prop: u32, value: u64) u64 {
    var sp: uapi.ObjSetProperty = .{ .obj_id = obj, .obj_type = uapi.OBJECT.ANY, .prop_id = prop, .value = value };
    return ioctl(fd, R.MODE_OBJ_SETPROPERTY, &sp);
}

/// All there is to see of the state: every property's value, what the
/// legacy calls say, and the screen itself.
const Snap = struct {
    values: [3][16]u64,
    counts: [3]u32,
    fb: u32,
    mode_valid: u32,
    x: u32,
    y: u32,
    showing: u64,
    hash: u64,
    objects: u64,
};

fn snap(fd: u64) Snap {
    var s: Snap = std.mem.zeroes(Snap);
    for ([_]u32{ plane_id, crtc_id, connector_id }, 0..) |obj, i| {
        var ids: [16]u32 = undefined;
        var op: uapi.ObjGetProperties = .{ .obj_id = obj, .obj_type = uapi.OBJECT.ANY, .count_props = 16, .props_ptr = @intFromPtr(&ids), .prop_values_ptr = @intFromPtr(&s.values[i]) };
        _ = ioctl(fd, R.MODE_OBJ_GETPROPERTIES, &op);
        s.counts[i] = op.count_props;
    }
    var crtc: uapi.Crtc = .{ .crtc_id = crtc_id };
    _ = ioctl(fd, R.MODE_GETCRTC, &crtc);
    s.fb = crtc.fb_id;
    s.mode_valid = crtc.mode_valid;
    s.x = crtc.x;
    s.y = crtc.y;
    if (checking_screen) {
        s.showing = screen(.showing, 0, 0);
        // The console's own picture may change under the test.
        if (s.showing == 1) s.hash = screen(.screen_hash, 0, 0);
        s.objects = screen(.counts, 0, 0);
    }
    return s;
}

fn same(fd: u64, before: *const Snap) bool {
    const now = snap(fd);
    return std.meta.eql(now, before.*);
}

/// What wlroots' atomic backend sets to show the framebuffer `fb` from
/// (`sx`, `sy`) of it in the mode of the blob `blob`
/// (`backend/drm/atomic.c`), in the order libdrm sends it: by object.
fn on(r: *Req, fb: u32, blob: u32, sx: u32, sy: u32) void {
    r.add(plane_id, p_src_x, @as(u64, sx) << 16);
    r.add(plane_id, p_src_y, @as(u64, sy) << 16);
    r.add(plane_id, p_src_w, @as(u64, w) << 16);
    r.add(plane_id, p_src_h, @as(u64, h) << 16);
    r.add(plane_id, p_crtc_x, 0);
    r.add(plane_id, p_crtc_y, 0);
    r.add(plane_id, p_crtc_w, w);
    r.add(plane_id, p_crtc_h, h);
    r.add(plane_id, p_fb, fb);
    r.add(plane_id, p_crtc, crtc_id);
    r.add(crtc_id, c_active, 1);
    r.add(crtc_id, c_mode, blob);
    r.add(crtc_id, c_vrr, 0);
    r.add(connector_id, n_link, uapi.LINK_STATUS.GOOD);
    r.add(connector_id, n_crtc, crtc_id);
}

/// What it sets to turn the output off, and at its start
/// (`drm_atomic_reset`).
fn off(r: *Req) void {
    r.add(plane_id, p_fb, 0);
    r.add(plane_id, p_crtc, 0);
    r.add(crtc_id, c_active, 0);
    r.add(crtc_id, c_mode, 0);
    r.add(connector_id, n_crtc, 0);
}

fn isOff(fd: u64) bool {
    var crtc: uapi.Crtc = .{ .crtc_id = crtc_id };
    if (ioctl(fd, R.MODE_GETCRTC, &crtc) != 0 or crtc.mode_valid != 0 or crtc.fb_id != 0) return false;
    return get(fd, plane_id, p_fb) == 0 and get(fd, plane_id, p_crtc) == 0 and get(fd, crtc_id, c_active) == 0 and get(fd, crtc_id, c_mode) == 0 and
        get(fd, connector_id, n_crtc) == 0 and get(fd, connector_id, n_dpms) == uapi.DPMS.OFF and notShowing();
}

fn createBlob(fd: u64, bytes: []const u8) u32 {
    var cb: uapi.CreateBlob = .{ .data = @intFromPtr(bytes.ptr), .length = @intCast(bytes.len) };
    if (ioctl(fd, R.MODE_CREATEPROPBLOB, &cb) != 0) return 0;
    return cb.blob_id;
}

fn destroyBlob(fd: u64, id: u32) u64 {
    var d: uapi.DestroyBlob = .{ .blob_id = id };
    return ioctl(fd, R.MODE_DESTROYPROPBLOB, &d);
}

fn setCap(fd: u64, cap: u64, value: u64) u64 {
    var cc: uapi.SetClientCap = .{ .capability = cap, .value = value };
    return ioctl(fd, R.SET_CLIENT_CAP, &cc);
}

fn legacyFlip(fd: u64, fb: u32, flags: u32, data: u64) u64 {
    var p: uapi.CrtcPageFlip = .{ .crtc_id = crtc_id, .fb_id = fb, .flags = flags, .user_data = data };
    return ioctl(fd, R.MODE_PAGE_FLIP, &p);
}

fn setCrtc(fd: u64, fb: u32, mode: *const uapi.ModeInfo) u64 {
    var c: uapi.Crtc = .{ .crtc_id = crtc_id, .fb_id = fb, .mode_valid = 1, .mode = mode.*, .set_connectors_ptr = @intFromPtr(&connector_id), .count_connectors = 1 };
    return ioctl(fd, R.MODE_SETCRTC, &c);
}

pub fn main() noreturn {
    checking_screen = !lib.isError(screen(.size, 0, 0));
    const fd = openCard(abi.O.RDWR | abi.O.CLOEXEC);
    expect(!lib.isError(fd), 1);
    expect(blobCount() == 0, 2);

    // The device before atomic commits are asked for: its objects, the
    // primary plane not listed, and few properties.
    var res: uapi.CardRes = .{ .count_crtcs = 1, .count_connectors = 1, .count_encoders = 1, .crtc_id_ptr = @intFromPtr(&crtc_id), .connector_id_ptr = @intFromPtr(&connector_id), .encoder_id_ptr = @intFromPtr(&encoder_id) };
    expect(ioctl(fd, R.MODE_GETRESOURCES, &res) == 0 and crtc_id != 0 and connector_id != 0 and encoder_id != 0, 3);
    w = res.min_width;
    h = res.min_height;
    var pr: uapi.GetPlaneRes = .{};
    expect(ioctl(fd, R.MODE_GETPLANERESOURCES, &pr) == 0 and pr.count_planes == 0, 4);
    expect(listed(fd, crtc_id) == 1 and listed(fd, connector_id) == 5, 5);
    var nothing: Req = .{};
    expect(nothing.commit(fd, 0, 0) == lib.err(.INVAL), 6); // not asked for

    // Asked for: 0, 1 or 2; writeback connectors only after it. With it
    // come universal planes, and the atomic properties are listed.
    expect(setCap(fd, uapi.CLIENT_CAP.ATOMIC, 3) == lib.err(.INVAL), 7);
    expect(setCap(fd, uapi.CLIENT_CAP.WRITEBACK_CONNECTORS, 1) == lib.err(.INVAL), 8);
    expect(setCap(fd, uapi.CLIENT_CAP.ATOMIC, 1) == 0, 9);
    expect(setCap(fd, uapi.CLIENT_CAP.WRITEBACK_CONNECTORS, 1) == 0, 10);
    pr = .{ .count_planes = 1, .plane_id_ptr = @intFromPtr(&plane_id) };
    expect(ioctl(fd, R.MODE_GETPLANERESOURCES, &pr) == 0 and pr.count_planes == 1 and plane_id != 0, 11);
    expect(listed(fd, plane_id) == 14 and listed(fd, crtc_id) == 3 and listed(fd, connector_id) == 6, 12);

    // Every property a compositor looks for, by its name.
    p_fb = find(fd, plane_id, "FB_ID");
    p_crtc = find(fd, plane_id, "CRTC_ID");
    p_src_x = find(fd, plane_id, "SRC_X");
    p_src_y = find(fd, plane_id, "SRC_Y");
    p_src_w = find(fd, plane_id, "SRC_W");
    p_src_h = find(fd, plane_id, "SRC_H");
    p_crtc_x = find(fd, plane_id, "CRTC_X");
    p_crtc_y = find(fd, plane_id, "CRTC_Y");
    p_crtc_w = find(fd, plane_id, "CRTC_W");
    p_crtc_h = find(fd, plane_id, "CRTC_H");
    p_damage = find(fd, plane_id, "FB_DAMAGE_CLIPS");
    p_fence = find(fd, plane_id, "IN_FENCE_FD");
    p_type = find(fd, plane_id, "type");
    c_active = find(fd, crtc_id, "ACTIVE");
    c_mode = find(fd, crtc_id, "MODE_ID");
    c_vrr = find(fd, crtc_id, "VRR_ENABLED");
    n_crtc = find(fd, connector_id, "CRTC_ID");
    n_dpms = find(fd, connector_id, "DPMS");
    n_link = find(fd, connector_id, "link-status");
    expect(p_fb != 0 and p_crtc != 0 and p_src_x != 0 and p_src_y != 0 and p_src_w != 0 and p_src_h != 0, 13);
    expect(p_crtc_x != 0 and p_crtc_y != 0 and p_crtc_w != 0 and p_crtc_h != 0 and p_damage != 0 and p_fence != 0 and p_type != 0, 14);
    expect(c_active != 0 and c_mode != 0 and c_vrr != 0 and n_crtc != 0 and n_dpms != 0 and n_link != 0 and n_crtc == p_crtc, 15);
    expect(find(fd, plane_id, "IN_FORMATS") != 0 and find(fd, crtc_id, "OUT_FENCE_PTR") == 0 and find(fd, crtc_id, "GAMMA_LUT") == 0, 16);
    // What kind each is: an object, a signed range, one that is not atomic.
    var range: [2]u64 = undefined;
    var gp: uapi.GetProperty = .{ .prop_id = p_fb, .count_values = 2, .values_ptr = @intFromPtr(&range) };
    expect(ioctl(fd, R.MODE_GETPROPERTY, &gp) == 0 and gp.flags == uapi.PROP.OBJECT | uapi.PROP.ATOMIC and gp.count_values == 1 and range[0] == uapi.OBJECT.FB, 17);
    gp = .{ .prop_id = p_crtc_x, .count_values = 2, .values_ptr = @intFromPtr(&range) };
    expect(ioctl(fd, R.MODE_GETPROPERTY, &gp) == 0 and gp.flags == uapi.PROP.SIGNED_RANGE | uapi.PROP.ATOMIC and range[0] == signed(-2147483648) and range[1] == 2147483647, 18);
    gp = .{ .prop_id = c_vrr };
    expect(ioctl(fd, R.MODE_GETPROPERTY, &gp) == 0 and gp.flags == uapi.PROP.RANGE, 19);
    expect(get(fd, plane_id, p_type) == uapi.PLANE_TYPE.PRIMARY and get(fd, plane_id, p_fence) == signed(-1), 20);

    // Nothing is on. A commit of nothing is fine; wlroots begins by
    // turning everything off.
    expect(isOff(fd), 21);
    expect(nothing.commit(fd, 0, 0) == 0 and nothing.commit(fd, A.TEST_ONLY, 0) == 0, 22);
    var r: Req = .{};
    off(&r);
    expect(r.commit(fd, A.ALLOW_MODESET, 0) == 0 and isOff(fd), 23);

    // What the call refuses before it looks at any state.
    expect(nothing.commit(fd, A.TEST_ONLY | EVENT, 0) == lib.err(.INVAL), 24);
    expect(nothing.commit(fd, 0x800, 0) == lib.err(.INVAL), 25);
    expect(nothing.commit(fd, uapi.PAGE_FLIP.ASYNC, 0) == lib.err(.INVAL), 26);
    var raw = nothing.arg(0, 0);
    raw.reserved = 1;
    expect(ioctl(fd, R.MODE_ATOMIC, &raw) == lib.err(.INVAL), 27);
    expect(one(fd, 0, 9999, p_fb, 0) == lib.err(.NOENT), 28); // no such object
    expect(one(fd, 0, encoder_id, p_crtc, 0) == lib.err(.NOENT), 29); // one without properties
    expect(one(fd, 0, crtc_id, p_fb, 0) == lib.err(.NOENT), 30); // a property it has not
    expect(one(fd, 0, plane_id, 9999, 0) == lib.err(.NOENT), 31);
    raw = .{ .count_objs = 1, .objs_ptr = 16 };
    expect(ioctl(fd, R.MODE_ATOMIC, &raw) == lib.err(.FAULT), 32);
    expect(nothing.commit(fd, EVENT, 0) == lib.err(.INVAL), 33); // an event of no CRTC
    expect(one(fd, EVENT, crtc_id, c_vrr, 0) == lib.err(.INVAL), 34); // of one that is off and stays off
    // What a property refuses.
    expect(one(fd, 0, connector_id, n_dpms, uapi.DPMS.ON) == lib.err(.INVAL), 35); // not an atomic commit's
    expect(one(fd, 0, plane_id, p_type, 1) == lib.err(.INVAL), 36);
    expect(one(fd, 0, crtc_id, c_active, 2) == lib.err(.INVAL), 37);
    expect(one(fd, 0, plane_id, p_fb, crtc_id) == lib.err(.INVAL), 38); // no framebuffer
    expect(one(fd, 0, plane_id, p_crtc, connector_id) == lib.err(.INVAL), 39);
    expect(one(fd, 0, plane_id, p_fence, 0) == lib.err(.INVAL) and one(fd, 0, plane_id, p_fence, signed(-1)) == 0, 40);
    expect(one(fd, A.ALLOW_MODESET, crtc_id, c_active, 1) == lib.err(.INVAL), 41); // active without a mode
    expect(isOff(fd), 42);

    // The connector's mode, and blobs: the mode as one, read back; what
    // making and destroying one refuses; another file's.
    var mode: uapi.ModeInfo = .{};
    var con: uapi.GetConnector = .{ .connector_id = connector_id, .count_modes = 1, .modes_ptr = @intFromPtr(&mode) };
    expect(ioctl(fd, R.MODE_GETCONNECTOR, &con) == 0 and mode.hdisplay == w and mode.vdisplay == h, 43);
    const blob = createBlob(fd, std.mem.asBytes(&mode));
    expect(blob != 0 and blobCount() == @intFromBool(checking_screen), 44);
    var back: uapi.ModeInfo = .{};
    var gb: uapi.GetBlob = .{ .blob_id = blob };
    expect(ioctl(fd, R.MODE_GETPROPBLOB, &gb) == 0 and gb.length == 68, 45);
    gb = .{ .blob_id = blob, .length = 68, .data = @intFromPtr(&back) };
    expect(ioctl(fd, R.MODE_GETPROPBLOB, &gb) == 0 and std.mem.eql(u8, std.mem.asBytes(&back), std.mem.asBytes(&mode)), 46);
    var cb: uapi.CreateBlob = .{ .data = @intFromPtr(&mode), .length = 0 };
    expect(ioctl(fd, R.MODE_CREATEPROPBLOB, &cb) == lib.err(.INVAL), 47);
    cb = .{ .data = 16, .length = 68 };
    expect(ioctl(fd, R.MODE_CREATEPROPBLOB, &cb) == lib.err(.FAULT) and blobCount() == @intFromBool(checking_screen), 48);
    expect(destroyBlob(fd, 9999) == lib.err(.NOENT), 49);
    expect(destroyBlob(fd, @intCast(get(fd, plane_id, find(fd, plane_id, "IN_FORMATS")))) == lib.err(.PERM), 50); // the device's own
    const fd2 = openCard(abi.O.RDWR | abi.O.CLOEXEC);
    expect(!lib.isError(fd2), 51);
    expect(destroyBlob(fd2, blob) == lib.err(.PERM), 52); // only its maker
    gb = .{ .blob_id = blob };
    expect(ioctl(fd2, R.MODE_GETPROPBLOB, &gb) == 0 and gb.length == 68, 53); // any file reads it
    const theirs = createBlob(fd2, "any file may make one"); // master or not
    expect(theirs != 0 and theirs != blob and blobCount() == 2 * @as(u64, @intFromBool(checking_screen)), 54);
    expect(nothing.commit(fd2, 0, 0) == lib.err(.ACCES), 55); // not master: before anything else
    expect(lib.close(fd2) == 0 and blobCount() == @intFromBool(checking_screen), 56); // its blob goes with it
    gb = .{ .blob_id = theirs };
    expect(ioctl(fd, R.MODE_GETPROPBLOB, &gb) == lib.err(.NOENT), 57);
    // Blobs that are no mode for this screen.
    const short = createBlob(fd, std.mem.asBytes(&mode)[0..67]);
    var small_mode = mode;
    small_mode.hdisplay -= 8;
    small_mode.hsync_start -= 8;
    small_mode.hsync_end -= 8;
    small_mode.htotal -= 8;
    const small = createBlob(fd, std.mem.asBytes(&small_mode));
    expect(short != 0 and small != 0, 58);

    // Three pictures: two of the screen's size, one larger.
    const a = makeBuffer(fd, w, h, 0, 60);
    const b = makeBuffer(fd, w, h, 1, 64);
    const big = makeBuffer(fd, w + 64, h + 32, 2, 68);
    // GETFB2: the framebuffer as it was made, and a handle for master.
    var f2: uapi.FbCmd2 = .{ .fb_id = big.fb };
    expect(ioctl(fd, R.MODE_GETFB2, &f2) == 0 and f2.width == w + 64 and f2.height == h + 32 and f2.pixel_format == uapi.FORMAT.XRGB8888, 72);
    expect(f2.flags == uapi.FB.MODIFIERS and f2.modifier[0] == uapi.FORMAT_MOD_LINEAR and f2.pitches[0] == big.pitch and f2.offsets[0] == 0 and f2.handles[1] == 0, 73);
    expect(f2.handles[0] != 0 and f2.handles[0] != big.handle and ioctl(fd, R.GEM_CLOSE, &uapi.GemClose{ .handle = f2.handles[0] }) == 0, 74);
    f2 = .{ .fb_id = 9999 };
    expect(ioctl(fd, R.MODE_GETFB2, &f2) == lib.err(.NOENT), 75);
    f2 = .{ .fb_id = blob }; // a blob is no framebuffer
    expect(ioctl(fd, R.MODE_GETFB2, &f2) == lib.err(.NOENT), 76);

    // wlroots' first mode set: tested, which changes nothing; refused
    // without ALLOW_MODESET, which changes nothing; then done.
    var s = snap(fd);
    r = .{};
    on(&r, a.fb, blob, 0, 0);
    expect(r.commit(fd, A.TEST_ONLY | A.ALLOW_MODESET, 0) == 0 and same(fd, &s) and isOff(fd), 80);
    expect(r.commit(fd, 0, 0) == lib.err(.INVAL) and same(fd, &s), 81);
    expect(r.commit(fd, A.NONBLOCK, 0) == lib.err(.INVAL) and same(fd, &s), 82);
    expect(r.commit(fd, A.ALLOW_MODESET, 0) == 0, 83);
    expect(shows(a), 84);
    expect(get(fd, plane_id, p_fb) == a.fb and get(fd, plane_id, p_crtc) == crtc_id and get(fd, plane_id, p_src_w) == @as(u64, w) << 16 and get(fd, plane_id, p_crtc_h) == h, 85);
    expect(get(fd, crtc_id, c_active) == 1 and get(fd, crtc_id, c_mode) == blob and get(fd, connector_id, n_crtc) == crtc_id and get(fd, connector_id, n_dpms) == uapi.DPMS.ON, 86);
    // The legacy calls see the same.
    var crtc: uapi.Crtc = .{ .crtc_id = crtc_id };
    expect(ioctl(fd, R.MODE_GETCRTC, &crtc) == 0 and crtc.mode_valid == 1 and crtc.fb_id == a.fb and crtc.mode.hdisplay == w and crtc.x == 0, 87);
    var enc: uapi.GetEncoder = .{ .encoder_id = encoder_id };
    expect(ioctl(fd, R.MODE_GETENCODER, &enc) == 0 and enc.crtc_id == crtc_id, 88);
    var gpl: uapi.GetPlane = .{ .plane_id = plane_id };
    expect(ioctl(fd, R.MODE_GETPLANE, &gpl) == 0 and gpl.fb_id == a.fb and gpl.crtc_id == crtc_id, 89);

    // A page flip as wlroots makes it: every property again, another
    // framebuffer, NONBLOCK and an event.
    expect(pollIn(fd, 0) == 0, 90);
    r = .{};
    on(&r, b.fb, blob, 0, 0);
    expect(r.commit(fd, A.NONBLOCK | EVENT, 0x1234_5678_9abc) == 0, 91);
    expect(shows(b), 92);
    expect(flipped(event(fd), 0x1234_5678_9abc) and pollIn(fd, 0) == 0, 93);
    // Two, the second before the first's event is read: a flip is done
    // when the call returns, so none is ever pending.
    expect(one(fd, A.NONBLOCK | EVENT, plane_id, p_fb, a.fb) == 0 and one(fd, A.NONBLOCK | EVENT, plane_id, p_fb, b.fb) == 0, 94);
    var r2: Req = .{};
    r2.add(plane_id, p_fb, a.fb);
    expect(r2.commit(fd, A.NONBLOCK | EVENT, 7) == 0 and r.commit(fd, A.NONBLOCK | EVENT, 8) == 0, 95);
    expect(flipped(event(fd), 0) and flipped(event(fd), 0) and flipped(event(fd), 7) and flipped(event(fd), 8) and pollIn(fd, 0) == 0, 96);
    // The same mode in another blob is no mode set. The old blob
    // destroyed after, as wlroots does.
    const blob2 = createBlob(fd, std.mem.asBytes(&mode));
    r = .{};
    on(&r, a.fb, blob2, 0, 0);
    const blobs_before = blobCount();
    expect(blob2 != 0 and r.commit(fd, A.NONBLOCK | EVENT, 9) == 0 and flipped(event(fd), 9) and get(fd, crtc_id, c_mode) == blob2, 97);
    expect(destroyBlob(fd, blob) == 0 and destroyBlob(fd, blob) == lib.err(.NOENT) and (!checking_screen or blobCount() == blobs_before - 1), 98);
    expect(shows(a), 99);

    // Damage: only the rectangles said reach the screen.
    const stride = a.pitch / 4;
    for (100..110) |y| {
        for (200..260) |x| a.pixels[y * stride + x] = 0x00FF00FF;
    }
    a.pixels[300 * stride + 300] = 0x00FFFFFF;
    const rects = [_]uapi.ModeRect{ .{ .x1 = 200, .y1 = 100, .x2 = 260, .y2 = 110 }, .{ .x1 = 0, .y1 = 0, .x2 = 4, .y2 = 4 } };
    const damage = createBlob(fd, std.mem.sliceAsBytes(&rects));
    r = .{};
    on(&r, a.fb, blob2, 0, 0);
    r.add(plane_id, p_damage, damage);
    expect(damage != 0 and r.commit(fd, A.NONBLOCK, 0) == 0, 100);
    expect(pixelIs(210, 105, 0x00FF00FF) and pixelIs(199, 105, pattern(199, 105, 0)) and pixelIs(300, 300, pattern(300, 300, 0)), 101);
    expect(get(fd, plane_id, p_damage) == 0, 102); // said for the one commit
    expect(one(fd, 0, plane_id, p_fb, a.fb) == 0 and pixelIs(300, 300, 0x00FFFFFF), 103); // without: all of it
    draw(a, w, h, 0);
    const odd = createBlob(fd, std.mem.sliceAsBytes(&rects)[0..20]);
    const empty_rect = [_]uapi.ModeRect{.{ .x1 = 5, .y1 = 5, .x2 = 5, .y2 = 9 }};
    const empty = createBlob(fd, std.mem.sliceAsBytes(&empty_rect));
    s = snap(fd);
    expect(one(fd, 0, plane_id, p_damage, odd) == lib.err(.INVAL) and one(fd, 0, plane_id, p_damage, empty) == lib.err(.INVAL) and same(fd, &s), 104);
    expect(pixelIs(210, 105, 0x00FF00FF), 105); // the refused commits drew nothing
    expect(destroyBlob(fd, damage) == 0 and destroyBlob(fd, odd) == 0 and destroyBlob(fd, empty) == 0, 106);
    expect(one(fd, 0, plane_id, p_fb, a.fb) == 0 and shows(a), 107);

    // Commits that are refused, each with Linux's error, and each
    // leaving every property, the legacy calls' answers and the screen
    // as they were.
    s = snap(fd);
    r = .{};
    on(&r, a.fb, small, 0, 0);
    expect(r.commit(fd, A.ALLOW_MODESET, 0) == lib.err(.INVAL) and same(fd, &s), 110); // a mode the screen has not
    expect(one(fd, A.ALLOW_MODESET, crtc_id, c_mode, short) == lib.err(.INVAL) and same(fd, &s), 111); // a blob that is no mode
    expect(one(fd, A.ALLOW_MODESET, crtc_id, c_mode, 9999) == lib.err(.INVAL) and same(fd, &s), 112);
    r = .{};
    r.add(plane_id, p_crtc_w, w / 2);
    r.add(plane_id, p_src_w, @as(u64, w / 2) << 16);
    expect(r.commit(fd, 0, 0) == lib.err(.INVAL) and same(fd, &s), 113); // a part of the screen
    expect(one(fd, 0, plane_id, p_src_w, @as(u64, w / 2) << 16) == lib.err(.RANGE) and same(fd, &s), 114); // scaled
    expect(one(fd, 0, plane_id, p_src_x, 1 << 16) == lib.err(.NOSPC) and same(fd, &s), 115); // past the framebuffer
    r = .{};
    r.add(plane_id, p_crtc_x, 1);
    r.add(plane_id, p_crtc_w, 0x7FFF_FFFF);
    expect(r.commit(fd, 0, 0) == lib.err(.RANGE) and same(fd, &s), 116);
    expect(one(fd, 0, plane_id, p_fb, 0) == lib.err(.INVAL) and same(fd, &s), 117); // on a CRTC, showing nothing
    r = .{};
    r.add(plane_id, p_fb, 0);
    r.add(plane_id, p_crtc, 0);
    expect(r.commit(fd, A.ALLOW_MODESET, 0) == lib.err(.INVAL) and same(fd, &s), 118); // the CRTC without its plane
    expect(one(fd, 0, crtc_id, c_active, 0) == lib.err(.INVAL) and same(fd, &s), 119); // a mode set, not allowed
    r = .{};
    off(&r);
    expect(r.commit(fd, 0, 0) == lib.err(.INVAL) and same(fd, &s), 120);
    expect(one(fd, A.ALLOW_MODESET, connector_id, n_crtc, 0) == lib.err(.INVAL) and same(fd, &s), 121); // the connector alone
    // Whole or not at all: the plane's part is fine, the CRTC's is not.
    r = .{};
    r.add(plane_id, p_fb, b.fb);
    r.add(crtc_id, c_mode, short);
    expect(r.commit(fd, A.ALLOW_MODESET, 0) == lib.err(.INVAL) and same(fd, &s) and get(fd, plane_id, p_fb) == a.fb, 122);
    r = .{};
    r.add(plane_id, p_fb, b.fb);
    r.add(crtc_id, c_vrr, 1);
    r.add(connector_id, n_crtc, 0);
    expect(r.commit(fd, A.ALLOW_MODESET, 0) == lib.err(.INVAL) and same(fd, &s), 123);
    r = .{};
    r.add(plane_id, p_fb, b.fb);
    raw = r.arg(0, 0);
    raw.prop_values_ptr = 16;
    expect(ioctl(fd, R.MODE_ATOMIC, &raw) == lib.err(.FAULT) and same(fd, &s), 124);
    // Only tested: a flip that would be fine, and all of it off.
    expect(r.commit(fd, A.TEST_ONLY, 0) == 0 and same(fd, &s), 125);
    r = .{};
    off(&r);
    expect(r.commit(fd, A.TEST_ONLY | A.ALLOW_MODESET, 0) == 0 and same(fd, &s), 126);
    expect(shows(a), 127);
    // No room for the event: no flip. 4096 bytes of events wait at most.
    var i: u32 = 0;
    while (i < 128) : (i += 1) {
        expect(one(fd, A.NONBLOCK | EVENT, plane_id, p_fb, if (i % 2 == 0) b.fb else a.fb) == 0, 128);
    }
    s = snap(fd);
    expect(one(fd, A.NONBLOCK | EVENT, plane_id, p_fb, b.fb) == lib.err(.NOMEM) and same(fd, &s), 129);
    expect(legacyFlip(fd, b.fb, EVENT, 0) == lib.err(.NOMEM) and same(fd, &s), 130);
    var many: [4096]u8 align(8) = undefined;
    expect(lib.read(fd, &many) == 4096 and pollIn(fd, 0) == 0 and shows(a), 131);

    // A larger framebuffer: the plane shows the part of it that is
    // asked, and a plane larger than the screen the part that is on it.
    r = .{};
    on(&r, big.fb, blob2, 64, 32);
    expect(r.commit(fd, A.NONBLOCK, 0) == 0 and showsFrom(big, 64, 32), 140);
    expect(pixelIs(0, 0, pattern(64, 32, 2)) and pixelIs(w - 1, h - 1, pattern(w + 63, h + 31, 2)), 141);
    crtc = .{ .crtc_id = crtc_id };
    expect(ioctl(fd, R.MODE_GETCRTC, &crtc) == 0 and crtc.x == 64 and crtc.y == 32 and crtc.fb_id == big.fb, 142);
    expect(one(fd, 0, plane_id, p_src_x, 65 << 16) == lib.err(.NOSPC) and showsFrom(big, 64, 32), 143);
    r = .{};
    r.add(plane_id, p_src_x, 0);
    r.add(plane_id, p_src_y, 0);
    r.add(plane_id, p_src_w, @as(u64, w + 64) << 16);
    r.add(plane_id, p_src_h, @as(u64, h + 32) << 16);
    r.add(plane_id, p_crtc_x, signed(-16));
    r.add(plane_id, p_crtc_y, signed(-8));
    r.add(plane_id, p_crtc_w, w + 64);
    r.add(plane_id, p_crtc_h, h + 32);
    expect(r.commit(fd, 0, 0) == 0 and showsFrom(big, 16, 8) and get(fd, plane_id, p_crtc_x) == signed(-16), 144);
    // None of it on the screen: nothing to show, which is allowed.
    r = .{};
    on(&r, a.fb, blob2, 0, 0);
    r.add(plane_id, p_crtc_x, w);
    expect(r.commit(fd, 0, 0) == 0 and pixelIs(w / 2, h / 2, 0) and pixelIs(0, 0, 0), 145);
    expect(one(fd, 0, plane_id, p_crtc_x, 0) == 0 and shows(a), 146);

    // ACTIVE: off is a mode set that keeps the mode and the plane; the
    // screen is black and DPMS says off.
    expect(one(fd, A.ALLOW_MODESET, crtc_id, c_active, 0) == 0, 150);
    expect(pixelIs(w / 2, h / 2, 0) and pixelIs(5, 5, 0) and (!checking_screen or screen(.showing, 0, 0) == 1), 151);
    expect(get(fd, crtc_id, c_active) == 0 and get(fd, crtc_id, c_mode) == blob2 and get(fd, plane_id, p_fb) == a.fb and get(fd, connector_id, n_dpms) == uapi.DPMS.OFF, 152);
    expect(legacyFlip(fd, b.fb, 0, 0) == lib.err(.INVAL), 153); // a CRTC that is not active
    expect(one(fd, EVENT, plane_id, p_fb, b.fb) == lib.err(.INVAL) and get(fd, plane_id, p_fb) == a.fb, 154); // no event of it either
    expect(one(fd, 0, plane_id, p_fb, b.fb) == 0 and get(fd, plane_id, p_fb) == b.fb and pixelIs(5, 5, 0), 155); // the plane may change in the dark
    expect(one(fd, 0, crtc_id, c_active, 1) == lib.err(.INVAL) and pixelIs(5, 5, 0), 156);
    expect(one(fd, A.ALLOW_MODESET, crtc_id, c_active, 1) == 0 and shows(b) and get(fd, connector_id, n_dpms) == uapi.DPMS.ON, 157);
    // Going off and coming on, an event may be asked.
    expect(one(fd, A.ALLOW_MODESET | EVENT, crtc_id, c_active, 0) == 0 and flipped(event(fd), 0), 158);
    expect(one(fd, A.ALLOW_MODESET | EVENT, crtc_id, c_active, 1) == 0 and flipped(event(fd), 0) and shows(b), 159);

    // The legacy calls and the atomic ones: one state.
    expect(setCrtc(fd, a.fb, &mode) == 0 and shows(a), 160);
    expect(get(fd, plane_id, p_fb) == a.fb and get(fd, crtc_id, c_active) == 1 and get(fd, crtc_id, c_mode) == blob2, 161); // the mode that was: its blob
    var timings = mode;
    timings.htotal += 8;
    const blobs_now = blobCount();
    expect(setCrtc(fd, b.fb, &timings) == 0 and shows(b), 162);
    const made: u32 = @intCast(get(fd, crtc_id, c_mode)); // another mode: a blob of the kernel's making
    expect(made != 0 and made != blob2 and (!checking_screen or blobCount() == blobs_now + 1), 163);
    gb = .{ .blob_id = made, .length = 68, .data = @intFromPtr(&back) };
    expect(ioctl(fd, R.MODE_GETPROPBLOB, &gb) == 0 and gb.length == 68 and back.htotal == timings.htotal and back.hdisplay == w, 164);
    expect(destroyBlob(fd, made) == lib.err(.PERM), 165); // not this file's
    r = .{};
    on(&r, b.fb, blob2, 0, 0);
    expect(r.commit(fd, 0, 0) == lib.err(.INVAL), 166); // other timings: a mode set
    expect(r.commit(fd, A.ALLOW_MODESET, 0) == 0 and (!checking_screen or blobCount() == blobs_now), 167); // and the kernel's blob is gone
    gb = .{ .blob_id = made };
    expect(ioctl(fd, R.MODE_GETPROPBLOB, &gb) == lib.err(.NOENT), 168);
    expect(legacyFlip(fd, a.fb, EVENT, 11) == 0 and get(fd, plane_id, p_fb) == a.fb and flipped(event(fd), 11) and shows(a), 169);
    // DPMS by the legacy call is the CRTC's ACTIVE, and back.
    var sp: uapi.ConnectorSetProperty = .{ .connector_id = connector_id, .prop_id = n_dpms, .value = uapi.DPMS.OFF };
    expect(ioctl(fd, R.MODE_SETPROPERTY, &sp) == 0 and get(fd, crtc_id, c_active) == 0 and pixelIs(5, 5, 0), 170);
    expect(one(fd, A.ALLOW_MODESET, crtc_id, c_active, 1) == 0 and get(fd, connector_id, n_dpms) == uapi.DPMS.ON and shows(a), 171);
    expect(setObj(fd, connector_id, n_dpms, 7) == 0 and get(fd, connector_id, n_dpms) == uapi.DPMS.OFF and get(fd, crtc_id, c_active) == 0, 172); // anything but on is off
    expect(setObj(fd, connector_id, n_dpms, uapi.DPMS.ON) == 0 and get(fd, crtc_id, c_active) == 1 and shows(a), 173);
    // SETPLANE is a commit of the plane.
    var spl: uapi.SetPlane = .{ .plane_id = plane_id, .crtc_id = crtc_id, .fb_id = big.fb, .crtc_w = w, .crtc_h = h, .src_x = 64 << 16, .src_y = 32 << 16, .src_w = w << 16, .src_h = h << 16 };
    expect(ioctl(fd, R.MODE_SETPLANE, &spl) == 0 and showsFrom(big, 64, 32), 174);
    expect(get(fd, plane_id, p_src_x) == 64 << 16 and get(fd, plane_id, p_src_y) == 32 << 16 and get(fd, plane_id, p_fb) == big.fb, 175);
    s = snap(fd);
    spl.fb_id = 0;
    expect(ioctl(fd, R.MODE_SETPLANE, &spl) == lib.err(.INVAL) and same(fd, &s), 176); // not while the CRTC is on
    spl.fb_id = big.fb;
    spl.crtc_w = w / 2;
    spl.src_w = (w / 2) << 16;
    expect(ioctl(fd, R.MODE_SETPLANE, &spl) == lib.err(.INVAL) and same(fd, &s), 177);
    // OBJ_SETPROPERTY is a commit of one property, of any object.
    expect(setObj(fd, plane_id, p_fb, a.fb) == lib.err(.NOSPC) and same(fd, &s), 178); // from (64, 32) it does not reach
    expect(setObj(fd, plane_id, p_src_x, 0) == 0 and showsFrom(big, 0, 32), 179);
    expect(setObj(fd, plane_id, p_src_y, 0) == 0 and setObj(fd, plane_id, p_fb, a.fb) == 0 and shows(a), 180);
    expect(setObj(fd, crtc_id, c_active, 0) == 0 and pixelIs(5, 5, 0) and get(fd, connector_id, n_dpms) == uapi.DPMS.OFF, 181);
    expect(setObj(fd, crtc_id, c_active, 1) == 0 and shows(a), 182);
    expect(setObj(fd, plane_id, p_type, 1) == lib.err(.INVAL) and setObj(fd, plane_id, c_active, 1) == lib.err(.INVAL) and setObj(fd, 9999, p_fb, 0) == lib.err(.NOENT), 183);
    // DIRTYFB is a commit of the plane with its damage.
    for (100..110) |y| {
        for (200..260) |x| a.pixels[y * stride + x] = 0x0000FF00;
    }
    var clip: uapi.ClipRect = .{ .x1 = 200, .y1 = 100, .x2 = 260, .y2 = 110 };
    var dirty: uapi.FbDirtyCmd = .{ .fb_id = a.fb, .num_clips = 1, .clips_ptr = @intFromPtr(&clip) };
    expect(pixelIs(210, 105, pattern(210, 105, 0)) and ioctl(fd, R.MODE_DIRTYFB, &dirty) == 0 and pixelIs(210, 105, 0x0000FF00), 184);
    draw(a, w, h, 0);
    dirty = .{ .fb_id = a.fb };
    expect(ioctl(fd, R.MODE_DIRTYFB, &dirty) == 0 and shows(a), 185);
    // A file that has not asked for atomic commits is listed less, and
    // may still ask about any property by its number.
    const fd3 = openCard(abi.O.RDWR | abi.O.CLOEXEC);
    expect(!lib.isError(fd3) and listed(fd3, crtc_id) == 1 and listed(fd3, connector_id) == 5 and get(fd3, plane_id, p_fb) == std.math.maxInt(u64), 186);
    gp = .{ .prop_id = p_fb };
    expect(ioctl(fd3, R.MODE_GETPROPERTY, &gp) == 0 and std.mem.eql(u8, std.mem.sliceTo(&gp.name, 0), "FB_ID"), 187);
    crtc = .{ .crtc_id = crtc_id };
    expect(ioctl(fd3, R.MODE_GETCRTC, &crtc) == 0 and crtc.fb_id == a.fb and crtc.mode_valid == 1, 188);
    expect(setCap(fd3, uapi.CLIENT_CAP.ATOMIC, 2) == 0 and listed(fd3, crtc_id) == 3 and setCap(fd3, uapi.CLIENT_CAP.ATOMIC, 0) == 0 and listed(fd3, crtc_id) == 1, 189);
    expect(lib.close(fd3) == 0, 190);

    // The output turned off, as wlroots does it.
    r = .{};
    off(&r);
    expect(r.commit(fd, A.ALLOW_MODESET, 0) == 0 and isOff(fd), 200);
    expect(legacyFlip(fd, a.fb, 0, 0) == lib.err(.BUSY), 201);

    // `modetest -a`: the mode's blob made, one commit with the
    // connector, the CRTC and the plane; and its end, everything nought.
    const blob3 = createBlob(fd, std.mem.asBytes(&mode));
    r = .{};
    r.add(connector_id, n_crtc, crtc_id);
    r.add(crtc_id, c_mode, blob3);
    r.add(crtc_id, c_active, 1);
    r.add(plane_id, p_fb, b.fb);
    r.add(plane_id, p_crtc, crtc_id);
    r.add(plane_id, p_src_x, 0);
    r.add(plane_id, p_src_y, 0);
    r.add(plane_id, p_src_w, @as(u64, w) << 16);
    r.add(plane_id, p_src_h, @as(u64, h) << 16);
    r.add(plane_id, p_crtc_x, 0);
    r.add(plane_id, p_crtc_y, 0);
    r.add(plane_id, p_crtc_w, w);
    r.add(plane_id, p_crtc_h, h);
    expect(blob3 != 0 and r.commit(fd, A.ALLOW_MODESET, 0) == 0 and shows(b), 202);
    r = .{};
    for ([_]u32{ p_fb, p_crtc, p_src_x, p_src_y, p_src_w, p_src_h, p_crtc_x, p_crtc_y, p_crtc_w, p_crtc_h }) |prop| r.add(plane_id, prop, 0);
    r.add(connector_id, n_crtc, 0);
    r.add(crtc_id, c_mode, 0);
    r.add(crtc_id, c_active, 0);
    expect(r.commit(fd, A.ALLOW_MODESET, 0) == 0 and isOff(fd) and get(fd, plane_id, p_src_w) == 0, 203);
    expect(destroyBlob(fd, blob3) == 0, 204);

    // A framebuffer that is shown removed: all of it off, at once.
    r = .{};
    on(&r, b.fb, blob2, 0, 0);
    expect(r.commit(fd, A.ALLOW_MODESET, 0) == 0 and shows(b), 205);
    var rm: uapi.RmFb = .{ .fb_id = b.fb };
    expect(ioctl(fd, R.MODE_RMFB, &rm) == 0 and isOff(fd), 206);
    expect(one(fd, 0, plane_id, p_fb, b.fb) == lib.err(.INVAL), 207); // it is no framebuffer now

    // A program whose name begins with an X is not given 1 (Linux keeps
    // an X server off atomic commits that way), but 2.
    const named = lib.syscall(Sys.fork, 0, 0, 0);
    if (named == 0) {
        expect(lib.syscall(Sys.prctl, abi.PR.SET_NAME, @intFromPtr("Xtest"), 0) == 0, 210);
        const mine = openCard(abi.O.RDWR);
        expect(!lib.isError(mine), 211);
        expect(setCap(mine, uapi.CLIENT_CAP.ATOMIC, 1) == lib.err(.OPNOTSUPP) and listed(mine, crtc_id) == 1, 212);
        expect(setCap(mine, uapi.CLIENT_CAP.ATOMIC, 2) == 0 and listed(mine, crtc_id) == 3, 213);
        lib.exit(0);
    }
    var status: i32 = -1;
    expect(lib.syscall6(Sys.wait4, named, @intFromPtr(&status), 0, 0, 0, 0) == named, 214);
    expect(status == 0, if (status & 0x7F == 0) @as(u64, @intCast(status >> 8 & 0xFF)) else 214);

    // A master killed with a mode set by an atomic commit, with a blob,
    // a buffer and a framebuffer of its own: all of it goes.
    expect(lib.syscall(Sys.ioctl, fd, R.DROP_MASTER, 0) == 0, 220);
    var pipe_fds: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe, @intFromPtr(&pipe_fds), 0, 0) == 0, 221);
    const before = if (checking_screen) screen(.counts, 0, 0) else 0;
    const killed = lib.syscall(Sys.fork, 0, 0, 0);
    if (killed == 0) {
        const mine = openCard(abi.O.RDWR); // nobody is master: this one is
        expect(!lib.isError(mine) and setCap(mine, uapi.CLIENT_CAP.ATOMIC, 1) == 0, 222);
        const its = makeBuffer(mine, w, h, 3, 223);
        const its_blob = createBlob(mine, std.mem.asBytes(&mode));
        const unused = createBlob(mine, "left for the kernel to free");
        var c: Req = .{};
        on(&c, its.fb, its_blob, 0, 0);
        expect(its_blob != 0 and unused != 0 and c.commit(mine, A.ALLOW_MODESET, 0) == 0, 227);
        expect(one(mine, A.NONBLOCK | EVENT, plane_id, p_fb, its.fb) == 0, 228); // an event left unread
        _ = lib.syscall(Sys.write, @intCast(pipe_fds[1]), @intFromPtr("!"), 1);
        while (true) {
            var ts: abi.TimeSpec = .{ .sec = 10, .nsec = 0 };
            _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
        }
    }
    var byte: [1]u8 = undefined;
    expect(lib.read(@intCast(pipe_fds[0]), &byte) == 1, 230);
    if (checking_screen) {
        // A file, a buffer, a framebuffer and two blobs more.
        expect(screen(.counts, 0, 0) == before + 1 + (1 << 16) + (1 << 32) + (2 << 48), 231);
        expect(screen(.showing, 0, 0) == 1 and screen(.pixel, 5, 5) == pattern(5, 5, 3), 232);
    }
    expect(lib.syscall(Sys.kill, killed, 9, 0) == 0, 233);
    expect(lib.syscall6(Sys.wait4, killed, @intFromPtr(&status), 0, 0, 0, 0) == killed, 234);
    if (checking_screen) expect(screen(.counts, 0, 0) == before, 235);
    expect(lib.syscall(Sys.ioctl, fd, R.SET_MASTER, 0) == 0 and isOff(fd), 236);

    // Shown once more, and left so: the blobs, the buffers, the
    // framebuffers and the mode go with the process.
    r = .{};
    on(&r, a.fb, blob2, 0, 0);
    expect(r.commit(fd, A.ALLOW_MODESET, 0) == 0 and shows(a), 240);
    lib.exit(0);
}
