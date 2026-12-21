//! `/test/drm_virtio`: the display through virtio-gpu, on a machine with
//! one of two outputs (QEMU's `virtio-gpu-pci,max_outputs=2`), as a
//! Wayland compositor's DRM backend uses it, and as the host changes it.
//!
//! Checked: the card's name; two of each object, each encoder for its
//! own CRTC; the first output connected with its modes from QEMU's EDID
//! (the host's size preferred, first) and the EDID as the connector's
//! property, the second not connected; the connectors in `/sys`; an
//! atomic mode set on the first output and a page flip with its event,
//! each shown; a flip with a fence to wait for (`IN_FENCE_FD`, a sync
//! file's) shown, and a descriptor that is no sync file and a second
//! fence for one plane refused; then, when the host turns the second output on and
//! resizes the first (`MYOS_VIRTIO_GPU_RESIZE`: the `virtio_gpu`
//! scenario, `tools/vnc-resize`), the hotplug event (`HOTPLUG=1` from
//! the card) and the outputs' new modes, and one commit that sets both
//! outputs to them, each shown; what a commit refuses across outputs;
//! the display's driver killed (it is a process), and the pictures
//! shown again and flips going through once the next has attached.
//!
//! What reached each output is asked of the test kernel
//! (`tests/kernel/drm_cases.zig`). Exits with 0, or with the number of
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
const A = uapi.ATOMIC;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

const SYS_SCREEN = abi.Sys.PRIVATE_BASE + 0x120;
const Ask = enum(u64) { output_pixel = 8, output_size = 9, hotplugs = 10, restart_driver = 12 };

fn screen(what: Ask, a: u64, b: u64) u64 {
    return lib.syscall6(SYS_SCREEN, @backingInt(what), a, b, 0, 0, 0);
}

fn ioctl(fd: u64, request: u32, arg: anytype) u64 {
    return lib.syscall(Sys.ioctl, fd, request, @intFromPtr(arg));
}

/// The picture `k` at (`x`, `y`).
fn pattern(x: u32, y: u32, k: u32) u32 {
    const r = (x *% 7 +% y *% 13 +% k *% 0x55) & 0xFF;
    const g = (x ^ y ^ (k *% 0x3C)) & 0xFF;
    const b = (y +% k *% 31 +% (x >> 3)) & 0xFF;
    return r << 16 | g << 8 | b;
}

const Buffer = struct { handle: u32, fb: u32, w: u32, h: u32, k: u32 };

/// A dumb buffer of `w` by `h` with picture `k` drawn on it, and a
/// framebuffer of it.
fn makeBuffer(fd: u64, w: u32, h: u32, k: u32, check: u64) Buffer {
    var c: uapi.CreateDumb = .{ .width = w, .height = h, .bpp = 32 };
    expect(ioctl(fd, R.MODE_CREATE_DUMB, &c) == 0 and c.handle != 0 and c.pitch >= w * 4, check);
    var m: uapi.MapDumb = .{ .handle = c.handle };
    expect(ioctl(fd, R.MODE_MAP_DUMB, &m) == 0, check + 1);
    const addr = lib.syscall6(Sys.mmap, 0, c.size, 3, 1, fd, m.offset);
    expect(!lib.isError(addr), check + 2);
    const px: [*]u32 = @ptrFromInt(addr);
    const stride = c.pitch / 4;
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) px[y * stride + x] = pattern(x, y, k);
    }
    _ = lib.syscall(Sys.munmap, addr, c.size, 0);
    var f: uapi.FbCmd2 = .{ .width = w, .height = h, .pixel_format = uapi.FORMAT.XRGB8888 };
    f.handles[0] = c.handle;
    f.pitches[0] = c.pitch;
    expect(ioctl(fd, R.MODE_ADDFB2, &f) == 0 and f.fb_id != 0, check + 3);
    return .{ .handle = c.handle, .fb = f.fb_id, .w = w, .h = h, .k = k };
}

fn dropBuffer(fd: u64, b: Buffer) void {
    var rm: uapi.RmFb = .{ .fb_id = b.fb };
    _ = ioctl(fd, R.MODE_RMFB, &rm);
    var d: uapi.DestroyDumb = .{ .handle = b.handle };
    _ = ioctl(fd, R.MODE_DESTROY_DUMB, &d);
}

/// Whether output `head` shows `b` whole, at its own size: its corners,
/// middle and a few pixels besides.
fn shows(head: u32, b: Buffer) bool {
    const size = screen(.output_size, head, 0);
    if (size != (@as(u64, b.h) << 32 | b.w)) return false;
    const points = [_][2]u32{ .{ 0, 0 }, .{ b.w - 1, 0 }, .{ 0, b.h - 1 }, .{ b.w - 1, b.h - 1 }, .{ b.w / 2, b.h / 2 }, .{ 17, 301 % b.h }, .{ b.w - 5, b.h / 3 } };
    for (points) |p| {
        if (screen(.output_pixel, head, @as(u64, p[1]) << 32 | p[0]) != pattern(p[0], p[1], b.k)) return false;
    }
    return true;
}

/// An atomic commit being put together, as libdrm's `drmModeAtomicReq`.
const Req = struct {
    objs: [8]u32 = undefined,
    counts: [8]u32 = undefined,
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

    fn commit(r: *Req, fd: u64, flags: u32, data: u64) u64 {
        var a: uapi.Atomic = .{ .flags = flags, .count_objs = r.n_objs, .objs_ptr = @intFromPtr(&r.objs), .count_props_ptr = @intFromPtr(&r.counts), .props_ptr = @intFromPtr(&r.props), .prop_values_ptr = @intFromPtr(&r.values), .user_data = data };
        return ioctl(fd, R.MODE_ATOMIC, &a);
    }
};

/// The number of the object's property called `name`, 0 if it has none.
fn find(fd: u64, obj: u32, name: []const u8) u32 {
    var ids: [16]u32 = undefined;
    var values: [16]u64 = undefined;
    var op: uapi.ObjGetProperties = .{ .obj_id = obj, .obj_type = uapi.OBJECT.ANY, .count_props = 16, .props_ptr = @intFromPtr(&ids), .prop_values_ptr = @intFromPtr(&values) };
    if (ioctl(fd, R.MODE_OBJ_GETPROPERTIES, &op) != 0) return 0;
    for (ids[0..@min(op.count_props, 16)]) |id| {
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
    for (ids[0..@min(op.count_props, 16)], values[0..@min(op.count_props, 16)]) |id, value| {
        if (id == prop) return value;
    }
    return std.math.maxInt(u64);
}

/// One output's objects, and its properties by name.
const Head = struct {
    crtc: u32 = 0,
    connector: u32 = 0,
    encoder: u32 = 0,
    plane: u32 = 0,
};

var heads: [2]Head = .{ .{}, .{} };
var p_fb: u32 = 0;
var p_crtc: u32 = 0;
var p_src_w: u32 = 0;
var p_src_h: u32 = 0;
var p_crtc_w: u32 = 0;
var p_crtc_h: u32 = 0;
var c_active: u32 = 0;
var c_mode: u32 = 0;
var n_crtc: u32 = 0;
var n_edid: u32 = 0;

/// What a connector says of itself, its modes copied.
const Conn = struct {
    c: uapi.GetConnector,
    modes: [64]uapi.ModeInfo,
};

fn connector(fd: u64, id: u32, out: *Conn) bool {
    out.c = .{ .connector_id = id };
    if (ioctl(fd, R.MODE_GETCONNECTOR, &out.c) != 0) return false;
    if (out.c.count_modes > out.modes.len) return false;
    out.c.modes_ptr = @intFromPtr(&out.modes);
    out.c.count_props = 0;
    out.c.count_encoders = 0;
    return ioctl(fd, R.MODE_GETCONNECTOR, &out.c) == 0;
}

fn modeIs(m: *const uapi.ModeInfo, w: u32, h: u32) bool {
    return m.hdisplay == w and m.vdisplay == h;
}

/// A blob of `m`, for a CRTC's `MODE_ID`.
fn modeBlob(fd: u64, m: *const uapi.ModeInfo, check: u64) u32 {
    var c: uapi.CreateBlob = .{ .data = @intFromPtr(m), .length = @sizeOf(uapi.ModeInfo) };
    expect(ioctl(fd, R.MODE_CREATEPROPBLOB, &c) == 0 and c.blob_id != 0, check);
    return c.blob_id;
}

/// Output `h` set to the mode in blob `mode`, showing `b` whole.
fn addOutput(r: *Req, h: usize, mode: u32, b: Buffer) void {
    const o = heads[h];
    r.add(o.connector, n_crtc, o.crtc);
    r.add(o.crtc, c_active, 1);
    r.add(o.crtc, c_mode, mode);
    r.add(o.plane, p_fb, b.fb);
    r.add(o.plane, p_crtc, o.crtc);
    r.add(o.plane, p_src_w, @as(u64, b.w) << 16);
    r.add(o.plane, p_src_h, @as(u64, b.h) << 16);
    r.add(o.plane, p_crtc_w, b.w);
    r.add(o.plane, p_crtc_h, b.h);
}

fn readFile(path: [*:0]const u8, buf: []u8) []const u8 {
    const fd = lib.syscall(Sys.open, @intFromPtr(path), abi.O.RDONLY | abi.O.CLOEXEC, 0);
    if (lib.isError(fd)) return "";
    defer _ = lib.syscall(Sys.close, fd, 0, 0);
    const n = lib.read(fd, buf);
    return if (lib.isError(n)) "" else buf[0..n];
}

fn pollIn(fd: u64, timeout_ms: i64) bool {
    var pfd = [_]abi.PollFd{.{ .fd = @intCast(fd), .events = abi.POLL.IN, .revents = 0 }};
    const n = lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, @bitCast(timeout_ms));
    return n == 1 and pfd[0].revents & abi.POLL.IN != 0;
}

/// Whether the NUL-separated strings of `msg` hold `want`.
fn has(msg: []const u8, want: []const u8) bool {
    var it = std.mem.splitScalar(u8, msg, 0);
    while (it.next()) |s| if (std.mem.eql(u8, s, want)) return true;
    return false;
}

fn nowNs() u64 {
    var ts: abi.TimeSpec = .{ .sec = 0, .nsec = 0 };
    _ = lib.syscall(Sys.clock_gettime, 1, @intFromPtr(&ts), 0); // CLOCK_MONOTONIC
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// The median and the 90th percentile of `t`, in microseconds (sorted).
fn spread(t: []u64) [2]u64 {
    std.mem.sort(u64, t, {}, std.sort.asc(u64));
    return .{ t[t.len / 2] / 1000, t[t.len * 9 / 10] / 1000 };
}

/// What a commit costs, for the measurements (docs/development.md, "A
/// display whose driver is a process"): page flips between `a` and `b`
/// on the first output, each to its event, and a small part of the
/// buffer shown told written (`DIRTYFB`), each timed. Ends with `b`
/// shown. Printed as a line of its own.
fn timeCommits(fd: u64, a: Buffer, b: Buffer) void {
    const N = 64;
    var flips: [N]u64 = undefined;
    for (&flips, 0..) |*t, i| {
        const to = if (i % 2 == 0) a else b;
        var flip: uapi.CrtcPageFlip = .{ .crtc_id = heads[0].crtc, .fb_id = to.fb, .flags = uapi.PAGE_FLIP.EVENT, .user_data = 1 };
        const t0 = nowNs();
        expect(ioctl(fd, R.MODE_PAGE_FLIP, &flip) == 0, 120);
        var ev: uapi.EventVblank = .{};
        expect(pollIn(fd, 1000) and lib.read(fd, std.mem.asBytes(&ev)) == 32, 121);
        t.* = nowNs() - t0;
    }
    var dirty: [N]u64 = undefined;
    for (&dirty) |*t| {
        var clip: uapi.ClipRect = .{ .x2 = 64, .y2 = 64 };
        var d: uapi.FbDirtyCmd = .{ .fb_id = b.fb, .num_clips = 1, .clips_ptr = @intFromPtr(&clip) };
        const t0 = nowNs();
        expect(ioctl(fd, R.MODE_DIRTYFB, &d) == 0, 122);
        t.* = nowNs() - t0;
    }
    const f = spread(&flips);
    const d = spread(&dirty);
    lib.print("MYOS_DRM_COMMIT_US flip={d} flip_p90={d} dirty={d} dirty_p90={d} size={d}x{d}\n", .{ f[0], f[1], d[0], d[1], a.w, a.h });
}

/// The sizes the host is asked for (`scripts/test-qemu.sh`).
const FIRST_W = 1024;
const FIRST_H = 768;
const SECOND_W = 800;
const SECOND_H = 600;

pub fn main() noreturn {
    const fd = lib.syscall(Sys.open, @intFromPtr("/dev/dri/card0"), abi.O.RDWR | abi.O.CLOEXEC, 0);
    expect(!lib.isError(fd), 1);
    // The card is virtio-gpu's, as Linux names it.
    var name: [32]u8 = undefined;
    var v: uapi.Version = .{ .name_len = name.len, .name = @intFromPtr(&name) };
    expect(ioctl(fd, R.VERSION, &v) == 0 and std.mem.eql(u8, name[0..v.name_len], "virtio_gpu"), 2);
    var cap: uapi.SetClientCap = .{ .capability = uapi.CLIENT_CAP.UNIVERSAL_PLANES, .value = 1 };
    expect(ioctl(fd, R.SET_CLIENT_CAP, &cap) == 0, 3);
    cap = .{ .capability = uapi.CLIENT_CAP.ATOMIC, .value = 1 };
    expect(ioctl(fd, R.SET_CLIENT_CAP, &cap) == 0, 4);

    // Two of each, any size from 32 to 8192.
    var crtcs: [4]u32 = undefined;
    var conns: [4]u32 = undefined;
    var encs: [4]u32 = undefined;
    var res: uapi.CardRes = .{ .crtc_id_ptr = @intFromPtr(&crtcs), .connector_id_ptr = @intFromPtr(&conns), .encoder_id_ptr = @intFromPtr(&encs), .count_crtcs = 4, .count_connectors = 4, .count_encoders = 4 };
    expect(ioctl(fd, R.MODE_GETRESOURCES, &res) == 0, 5);
    expect(res.count_crtcs == 2 and res.count_connectors == 2 and res.count_encoders == 2, 6);
    expect(res.min_width == 32 and res.max_width == 8192 and res.min_height == 32 and res.max_height == 8192, 7);
    var planes: [4]u32 = undefined;
    var pr: uapi.GetPlaneRes = .{ .plane_id_ptr = @intFromPtr(&planes), .count_planes = 4 };
    expect(ioctl(fd, R.MODE_GETPLANERESOURCES, &pr) == 0 and pr.count_planes == 2, 8);
    for (0..2) |h| {
        heads[h] = .{ .crtc = crtcs[h], .connector = conns[h], .encoder = encs[h], .plane = planes[h] };
        var e: uapi.GetEncoder = .{ .encoder_id = encs[h] };
        expect(ioctl(fd, R.MODE_GETENCODER, &e) == 0, 9);
        expect(e.encoder_type == uapi.ENCODER_VIRTUAL and e.possible_crtcs == @as(u32, 1) << @intCast(h), 10);
        var p: uapi.GetPlane = .{ .plane_id = planes[h] };
        expect(ioctl(fd, R.MODE_GETPLANE, &p) == 0 and p.possible_crtcs == @as(u32, 1) << @intCast(h), 11);
    }
    p_fb = find(fd, heads[0].plane, "FB_ID");
    p_crtc = find(fd, heads[0].plane, "CRTC_ID");
    p_src_w = find(fd, heads[0].plane, "SRC_W");
    p_src_h = find(fd, heads[0].plane, "SRC_H");
    p_crtc_w = find(fd, heads[0].plane, "CRTC_W");
    p_crtc_h = find(fd, heads[0].plane, "CRTC_H");
    c_active = find(fd, heads[0].crtc, "ACTIVE");
    c_mode = find(fd, heads[0].crtc, "MODE_ID");
    n_crtc = find(fd, heads[0].connector, "CRTC_ID");
    n_edid = find(fd, heads[0].connector, "EDID");
    expect(p_fb != 0 and p_crtc != 0 and p_src_w != 0 and c_active != 0 and c_mode != 0 and n_crtc != 0 and n_edid != 0, 12);
    // The second output's objects have the same properties.
    expect(find(fd, heads[1].plane, "FB_ID") == p_fb and find(fd, heads[1].crtc, "MODE_ID") == c_mode and find(fd, heads[1].connector, "EDID") == n_edid, 13);

    // The first output: connected, virtual, its modes QEMU's EDID's, the
    // host's size preferred and first; the second not connected.
    var conn: Conn = undefined;
    expect(connector(fd, heads[0].connector, &conn), 14);
    expect(conn.c.connection == uapi.CONNECTED and conn.c.connector_type == uapi.CONNECTOR_VIRTUAL and conn.c.connector_type_id == 1, 15);
    expect(conn.c.count_modes >= 2 and conn.modes[0].type & uapi.MODE_TYPE.PREFERRED != 0, 16);
    const first_w: u32 = conn.modes[0].hdisplay;
    const first_h: u32 = conn.modes[0].vdisplay;
    expect(first_w >= 640 and first_h >= 480, 17);
    expect(conn.c.mm_width != 0 and conn.c.mm_height != 0, 18);
    // The EDID, as a blob of the connector's.
    const edid_id = get(fd, heads[0].connector, n_edid);
    var edid: [512]u8 = undefined;
    // Its size first, then its bytes, as libdrm asks.
    var blob: uapi.GetBlob = .{ .blob_id = @intCast(edid_id) };
    expect(edid_id != 0 and ioctl(fd, R.MODE_GETPROPBLOB, &blob) == 0 and blob.length <= edid.len, 19);
    blob.data = @intFromPtr(&edid);
    expect(ioctl(fd, R.MODE_GETPROPBLOB, &blob) == 0, 19);
    expect(blob.length >= 128 and blob.length % 128 == 0 and std.mem.eql(u8, edid[0..8], &[_]u8{ 0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0 }), 20);
    var sum: u8 = 0;
    for (edid[0..128]) |b| sum +%= b;
    expect(sum == 0, 21);
    // Its preferred mode's size is the EDID's first detailed timing's.
    const dw = @as(u32, edid[56]) | @as(u32, edid[58] >> 4) << 8;
    const dh = @as(u32, edid[59]) | @as(u32, edid[61] >> 4) << 8;
    expect(dw == first_w and dh == first_h, 22);
    expect(connector(fd, heads[1].connector, &conn), 23);
    expect(conn.c.connection == uapi.DISCONNECTED and conn.c.connector_type_id == 2 and conn.c.count_modes == 0, 24);

    // The connectors in /sys.
    var text: [4096]u8 = undefined;
    expect(std.mem.eql(u8, readFile("/sys/class/drm/card0-Virtual-1/status", &text), "connected\n"), 25);
    expect(std.mem.eql(u8, readFile("/sys/class/drm/card0-Virtual-2/status", &text), "disconnected\n"), 26);
    var want_buf: [32]u8 = undefined;
    const want_line = std.fmt.bufPrint(&want_buf, "{d}x{d}\n", .{ first_w, first_h }) catch unreachable;
    expect(std.mem.startsWith(u8, readFile("/sys/class/drm/card0-Virtual-1/modes", &text), want_line), 27);
    expect(std.mem.eql(u8, readFile("/sys/class/drm/card0-Virtual-1/edid", &text), edid[0..blob.length]), 28);

    // A mode set on the first output, then a flip with its event.
    expect(connector(fd, heads[0].connector, &conn), 30);
    const mode0 = modeBlob(fd, &conn.modes[0], 31);
    const a = makeBuffer(fd, first_w, first_h, 1, 32);
    const b = makeBuffer(fd, first_w, first_h, 2, 36);
    var r: Req = .{};
    addOutput(&r, 0, mode0, a);
    expect(r.commit(fd, A.ALLOW_MODESET | A.TEST_ONLY, 0) == 0, 40);
    expect(screen(.output_size, 0, 0) == 0, 41); // only tested
    expect(r.commit(fd, A.ALLOW_MODESET, 0) == 0, 42);
    expect(shows(0, a), 43);
    var flip: uapi.CrtcPageFlip = .{ .crtc_id = heads[0].crtc, .fb_id = b.fb, .flags = uapi.PAGE_FLIP.EVENT, .user_data = 0x77 };
    expect(ioctl(fd, R.MODE_PAGE_FLIP, &flip) == 0, 44);
    var ev: uapi.EventVblank = .{};
    expect(pollIn(fd, 1000) and lib.read(fd, std.mem.asBytes(&ev)) == 32, 45);
    expect(ev.base.type == uapi.EVENT_FLIP_COMPLETE and ev.user_data == 0x77 and ev.crtc_id == heads[0].crtc, 46);
    expect(shows(0, b), 47);
    timeCommits(fd, a, b);
    expect(shows(0, b), 47);
    // A flip with a fence to wait for (`IN_FENCE_FD`), as a compositor
    // gives the one its rendering ends with: a sync file's is taken and
    // the picture shown once it is signalled; a descriptor that is no
    // sync file, and a second fence for one plane, are refused.
    {
        const p_fence = find(fd, heads[0].plane, "IN_FENCE_FD");
        var so: uapi.SyncobjCreate = .{ .flags = uapi.SYNCOBJ.CREATE_SIGNALED };
        expect(p_fence != 0 and ioctl(fd, R.SYNCOBJ_CREATE, &so) == 0, 123);
        var out: uapi.SyncobjHandle = .{ .handle = so.handle, .flags = uapi.SYNCOBJ.HANDLE_TO_FD_EXPORT_SYNC_FILE };
        expect(ioctl(fd, R.SYNCOBJ_HANDLE_TO_FD, &out) == 0 and out.fd >= 0, 124);
        const sync_fd: u64 = @intCast(out.fd);
        r = .{};
        r.add(heads[0].plane, p_fb, a.fb);
        r.add(heads[0].plane, p_fence, sync_fd);
        expect(r.commit(fd, A.TEST_ONLY, 0) == 0, 125);
        expect(r.commit(fd, A.NONBLOCK | uapi.PAGE_FLIP.EVENT, 0x78) == 0, 126);
        ev = .{};
        expect(pollIn(fd, 1000) and lib.read(fd, std.mem.asBytes(&ev)) == 32 and ev.user_data == 0x78, 127);
        expect(shows(0, a), 128);
        r = .{};
        r.add(heads[0].plane, p_fb, b.fb);
        r.add(heads[0].plane, p_fence, 0); // standard input: no sync file
        expect(r.commit(fd, 0, 0) == lib.err(.INVAL), 129);
        r = .{};
        r.add(heads[0].plane, p_fence, sync_fd);
        r.add(heads[0].plane, p_fence, sync_fd);
        expect(r.commit(fd, A.TEST_ONLY, 0) == lib.err(.INVAL), 130);
        expect(shows(0, a), 131); // nothing refused changed the screen
        _ = lib.close(sync_fd);
        // Back to b, which the checks below expect the first output to show.
        r = .{};
        r.add(heads[0].plane, p_fb, b.fb);
        expect(r.commit(fd, 0, 0) == 0 and shows(0, b), 132);
    }
    // The second output's CRTC, plane or connector are not the first's.
    r = .{};
    r.add(heads[0].plane, p_crtc, heads[1].crtc);
    expect(r.commit(fd, A.TEST_ONLY, 0) == lib.err(.INVAL), 48);
    r = .{};
    r.add(heads[1].connector, n_crtc, heads[0].crtc);
    expect(r.commit(fd, A.TEST_ONLY | A.ALLOW_MODESET, 0) == lib.err(.INVAL), 49);

    // The host turns the second output on and resizes the first; each
    // reaches a listener of the kernel's device events as a hotplug
    // event of the card.
    const ue = lib.syscall(Sys.socket, abi.AF.NETLINK, abi.SOCK.RAW | abi.SOCK.CLOEXEC, abi.NETLINK.KOBJECT_UEVENT);
    expect(!lib.isError(ue), 50);
    const addr: abi.SockaddrNl = .{ .groups = 1 };
    expect(lib.syscall(Sys.bind, ue, @intFromPtr(&addr), @sizeOf(abi.SockaddrNl)) == 0, 51);
    const hotplugs = screen(.hotplugs, 0, 0);
    lib.write("MYOS_VIRTIO_GPU_RESIZE\n");
    var seen_event = false;
    var waited: u32 = 0;
    while (waited < 60) : (waited += 1) {
        if (pollIn(ue, 1000)) {
            var msg: [2048]u8 = undefined;
            const n = lib.syscall6(Sys.recvfrom, ue, @intFromPtr(&msg), msg.len, abi.MSG.DONTWAIT, 0, 0);
            if (!lib.isError(n)) {
                const m = msg[0..n];
                if (has(m, "SUBSYSTEM=drm") and has(m, "HOTPLUG=1") and has(m, "ACTION=change") and has(m, "DEVNAME=dri/card0")) seen_event = true;
            }
        }
        if (!seen_event) continue;
        var c0: Conn = undefined;
        var c1: Conn = undefined;
        if (!connector(fd, heads[0].connector, &c0) or !connector(fd, heads[1].connector, &c1)) continue;
        if (c1.c.connection == uapi.CONNECTED and c1.c.count_modes != 0 and modeIs(&c1.modes[0], SECOND_W, SECOND_H) and
            c0.c.count_modes != 0 and modeIs(&c0.modes[0], FIRST_W, FIRST_H)) break;
    }
    lib.write("MYOS_VIRTIO_GPU_RESIZED\n");
    expect(seen_event, 52);
    expect(screen(.hotplugs, 0, 0) > hotplugs, 53);
    expect(waited < 60, 54);
    expect(std.mem.eql(u8, readFile("/sys/class/drm/card0-Virtual-2/status", &text), "connected\n"), 55);
    expect(std.mem.startsWith(u8, readFile("/sys/class/drm/card0-Virtual-2/modes", &text), "800x600\n"), 56);
    expect(std.mem.startsWith(u8, readFile("/sys/class/drm/card0-Virtual-1/modes", &text), "1024x768\n"), 57);
    // The second output has an EDID of its own now.
    const edid1 = get(fd, heads[1].connector, n_edid);
    expect(edid1 != 0 and edid1 != std.math.maxInt(u64), 58);
    // The first output still shows the picture it showed: the host's new
    // size is a mode offered, not one set.
    expect(shows(0, b), 59);

    // One commit: both outputs, each at its new preferred mode.
    var c0: Conn = undefined;
    var c1: Conn = undefined;
    expect(connector(fd, heads[0].connector, &c0) and connector(fd, heads[1].connector, &c1), 60);
    const m0 = modeBlob(fd, &c0.modes[0], 61);
    const m1 = modeBlob(fd, &c1.modes[0], 62);
    const big = makeBuffer(fd, FIRST_W, FIRST_H, 3, 63);
    const small = makeBuffer(fd, SECOND_W, SECOND_H, 4, 67);
    r = .{};
    addOutput(&r, 0, m0, big);
    addOutput(&r, 1, m1, small);
    expect(r.commit(fd, A.ALLOW_MODESET | uapi.PAGE_FLIP.EVENT, 0x99) == 0, 71);
    // An event for each CRTC.
    var got: u32 = 0;
    var i: u32 = 0;
    while (i < 2) : (i += 1) {
        ev = .{};
        if (!pollIn(fd, 1000) or lib.read(fd, std.mem.asBytes(&ev)) != 32) break;
        if (ev.base.type != uapi.EVENT_FLIP_COMPLETE or ev.user_data != 0x99) break;
        if (ev.crtc_id == heads[0].crtc) got |= 1;
        if (ev.crtc_id == heads[1].crtc) got |= 2;
    }
    expect(got == 3, 72);
    expect(shows(0, big), 73);
    expect(shows(1, small), 74);
    // Each output's CRTC says its own mode.
    var crtc: uapi.Crtc = .{ .crtc_id = heads[1].crtc };
    expect(ioctl(fd, R.MODE_GETCRTC, &crtc) == 0 and crtc.mode_valid == 1 and modeIs(&crtc.mode, SECOND_W, SECOND_H) and crtc.fb_id == small.fb, 75);
    crtc = .{ .crtc_id = heads[0].crtc };
    expect(ioctl(fd, R.MODE_GETCRTC, &crtc) == 0 and modeIs(&crtc.mode, FIRST_W, FIRST_H) and crtc.fb_id == big.fb, 76);
    // A flip on the second output alone leaves the first as it is.
    const small2 = makeBuffer(fd, SECOND_W, SECOND_H, 5, 77);
    flip = .{ .crtc_id = heads[1].crtc, .fb_id = small2.fb, .flags = uapi.PAGE_FLIP.EVENT, .user_data = 0x55 };
    expect(ioctl(fd, R.MODE_PAGE_FLIP, &flip) == 0, 81);
    ev = .{};
    expect(pollIn(fd, 1000) and lib.read(fd, std.mem.asBytes(&ev)) == 32 and ev.crtc_id == heads[1].crtc and ev.user_data == 0x55, 82);
    expect(shows(1, small2) and shows(0, big), 83);

    // The display's driver killed while both outputs show their
    // pictures: the next one makes the display again as it was, the
    // pictures the host is about to take of the device's outputs those
    // shown before; a commit goes through it as before.
    expect(screen(.restart_driver, 0, 0) == 1, 87);
    expect(shows(1, small2) and shows(0, big), 88);
    flip = .{ .crtc_id = heads[1].crtc, .fb_id = small.fb, .flags = uapi.PAGE_FLIP.EVENT, .user_data = 0x56 };
    expect(ioctl(fd, R.MODE_PAGE_FLIP, &flip) == 0, 89);
    ev = .{};
    expect(pollIn(fd, 1000) and lib.read(fd, std.mem.asBytes(&ev)) == 32 and ev.user_data == 0x56, 89);
    flip = .{ .crtc_id = heads[1].crtc, .fb_id = small2.fb, .flags = uapi.PAGE_FLIP.EVENT, .user_data = 0x57 };
    expect(ioctl(fd, R.MODE_PAGE_FLIP, &flip) == 0, 89);
    ev = .{};
    expect(pollIn(fd, 1000) and lib.read(fd, std.mem.asBytes(&ev)) == 32 and ev.user_data == 0x57, 89);

    // The host takes a picture of each output (the device's own), then
    // resizes the second once more: a resize while it shows a picture
    // leaves the mode set as it is, and offers the new size.
    const before = screen(.hotplugs, 0, 0);
    lib.write("MYOS_VIRTIO_GPU_SHOWN\n");
    waited = 0;
    while (waited < 600) : (waited += 1) {
        if (screen(.hotplugs, 0, 0) != before and connector(fd, heads[1].connector, &c1) and c1.c.count_modes != 0 and modeIs(&c1.modes[0], 640, 480)) break;
        _ = lib.syscall(Sys.nanosleep, @intFromPtr(&abi.TimeSpec{ .sec = 0, .nsec = 100_000_000 }), 0, 0);
    }
    lib.write("MYOS_VIRTIO_GPU_DUMPED\n");
    expect(waited < 600, 90);
    expect(shows(1, small2) and shows(0, big), 91);
    crtc = .{ .crtc_id = heads[1].crtc };
    expect(ioctl(fd, R.MODE_GETCRTC, &crtc) == 0 and modeIs(&crtc.mode, SECOND_W, SECOND_H), 92);

    // Each dumb buffer is a resource of the device's, which is shown
    // itself: of 32 bits a pixel alone (as Linux's virtio-gpu makes
    // them), and a framebuffer's rows must be its buffer's.
    var c16: uapi.CreateDumb = .{ .width = 64, .height = 64, .bpp = 16 };
    expect(ioctl(fd, R.MODE_CREATE_DUMB, &c16) == lib.err(.INVAL), 93);
    var c32: uapi.CreateDumb = .{ .width = 64, .height = 60, .bpp = 32 };
    expect(ioctl(fd, R.MODE_CREATE_DUMB, &c32) == 0 and c32.pitch == 256, 94);
    var part: uapi.FbCmd2 = .{ .width = 32, .height = 32, .pixel_format = uapi.FORMAT.XRGB8888 };
    part.handles[0] = c32.handle;
    part.pitches[0] = c32.pitch * 2;
    expect(ioctl(fd, R.MODE_ADDFB2, &part) == lib.err(.INVAL), 95);
    // A part of the buffer, from (4, 8) on, is a framebuffer.
    part.pitches[0] = c32.pitch;
    part.offsets[0] = c32.pitch * 8 + 16;
    expect(ioctl(fd, R.MODE_ADDFB2, &part) == 0 and part.fb_id != 0, 96);
    // One past its last row is not, though the page the buffer ends in
    // holds it.
    var past = part;
    past.offsets[0] = c32.pitch * 30;
    expect(ioctl(fd, R.MODE_ADDFB2, &past) == lib.err(.INVAL), 97);
    dropBuffer(fd, .{ .handle = c32.handle, .fb = part.fb_id, .w = 32, .h = 32, .k = 0 });

    // Everything off, in one commit.
    r = .{};
    for (0..2) |h| {
        r.add(heads[h].connector, n_crtc, 0);
        r.add(heads[h].crtc, c_active, 0);
        r.add(heads[h].crtc, c_mode, 0);
        r.add(heads[h].plane, p_fb, 0);
        r.add(heads[h].plane, p_crtc, 0);
    }
    expect(r.commit(fd, A.ALLOW_MODESET, 0) == 0, 84);
    expect(screen(.output_size, 0, 0) == 0 and screen(.output_size, 1, 0) == 0, 85);
    for ([_]Buffer{ a, b, big, small, small2 }) |buf| dropBuffer(fd, buf);
    for ([_]u32{ mode0, m0, m1 }) |id| {
        var d: uapi.DestroyBlob = .{ .blob_id = id };
        expect(ioctl(fd, R.MODE_DESTROYPROPBLOB, &d) == 0, 86);
    }
    _ = lib.syscall(Sys.close, ue, 0, 0);
    _ = lib.syscall(Sys.close, fd, 0, 0);
    lib.exit(0);
}
