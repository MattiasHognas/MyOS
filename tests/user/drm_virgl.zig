//! `/test/drm_virgl`: virtio-gpu's 3D side through Linux's `virtgpu` uAPI,
//! on a machine whose virtio-gpu has one (QEMU's `virtio-gpu-gl-pci`, its
//! commands run by virglrenderer on the host), as Mesa's virgl drives it:
//! what the device has (`GETPARAM`, `GET_CAPS`), a context of the file's
//! own (`CONTEXT_INIT`), a 3D resource (`RESOURCE_CREATE`) whose memory is
//! mapped (`MAP`) and moved to and from the host's picture
//! (`TRANSFER_TO_HOST`, `TRANSFER_FROM_HOST`), and a command stream
//! (`EXECBUFFER`) that has the host's renderer clear it.
//!
//! All of it through the render node (`/dev/dri/renderD128`), which
//! answers the render calls alone (mode setting, master and
//! authentication are `EACCES`), is never master, and is in `/sys` as
//! libdrm looks for it; and with fences: each stream's fence out as a
//! sync file (`FENCE_FD_OUT`), readable once the host is done, merged
//! and asked about as Linux's, and given back in (`FENCE_FD_IN`).
//!
//! And that one program cannot reach another's resources: another
//! process, told the number of this one's resource, has none of its
//! handles (`ENOENT` for each call that names one), and a command stream
//! of its own that names that resource leaves it as it was, while the
//! same commands on a resource of its own do what they say.
//!
//! And that the device's memory is shared out: one process's mapped
//! blobs are refused past half of the host-visible region (`ENOMEM`),
//! while another's are not.
//!
//! And that a context that hangs the GPU is reset alone: another
//! process's stream is kept from the device (the test kernel's
//! `pcgpu.hang_test`), its fence signalled with `ETIME` after the time,
//! its calls `ECANCELED`, while this one draws on through it all.
//!
//! And that a file's context is lost with the device's driver, a
//! process: its calls `ECANCELED` once the next has started, and a file
//! opened after drawn by the next.
//!
//! Exits with 0, or with the number of the first failing check (from
//! 100 for the other process's).

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const uapi = @import("drm_uapi");
const V = uapi.VIRTGPU;

/// The test kernel's call (`tests/kernel/drm_cases.zig`): 12 has the
/// display's driver killed, and says 1 once the next has attached.
const SYS_SCREEN = abi.Sys.PRIVATE_BASE + 0x120;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn ioctl(fd: u64, request: u32, arg: anytype) u64 {
    return lib.syscall(Sys.ioctl, fd, request, @intFromPtr(arg));
}

fn openCard() u64 {
    return lib.syscall(Sys.open, @intFromPtr("/dev/dri/card0"), abi.O.RDWR | abi.O.CLOEXEC, 0);
}

fn openRender() u64 {
    return lib.syscall(Sys.open, @intFromPtr("/dev/dri/renderD128"), abi.O.RDWR | abi.O.CLOEXEC, 0);
}

fn getParam(fd: u64, param: u64) ?i32 {
    var value: i32 = -1;
    var p: uapi.VirtgpuGetparam = .{ .param = param, .value = @intFromPtr(&value) };
    if (ioctl(fd, V.GETPARAM, &p) != 0) return null;
    return value;
}

// Gallium's and virgl's numbers (Mesa's `p_defines.h`, `virgl_hw.h`,
// `virgl_protocol.h`), which the host's renderer takes as they are.
const PIPE_TEXTURE_2D = 2;
const VIRGL_FORMAT_B8G8R8X8_UNORM = 2;
const VIRGL_BIND_RENDER_TARGET = 1 << 1;
const CCMD_CREATE_OBJECT = 1;
const CCMD_SET_FRAMEBUFFER_STATE = 5;
const CCMD_CLEAR = 7;
const OBJECT_SURFACE = 8;
const PIPE_CLEAR_COLOR0 = 1 << 2;

fn cmd0(command: u32, object: u32, len: u32) u32 {
    return command | object << 8 | len << 16;
}

const W = 64;
const H = 64;
const STRIDE = W * 4;
const SIZE = STRIDE * H;

const RED: u32 = 0x00FF0000;
const GREEN: u32 = 0x0000FF00;
const ONE: u32 = 0x3f800000; // 1.0

/// A command stream that clears resource `res` to `color` (red or green)
/// through a surface numbered `surface`: the surface made, the
/// framebuffer made of it, and the clear (its color, then a depth of
/// two words and a stencil).
fn clearStream(res: u32, surface: u32, color: u32) [19]u32 {
    const r: u32 = if (color == RED) ONE else 0;
    const g: u32 = if (color == GREEN) ONE else 0;
    return .{
        cmd0(CCMD_CREATE_OBJECT, OBJECT_SURFACE, 5), surface, res, VIRGL_FORMAT_B8G8R8X8_UNORM, 0,                      0,
        cmd0(CCMD_SET_FRAMEBUFFER_STATE, 0, 3),      1,       0,   surface,                     cmd0(CCMD_CLEAR, 0, 8), PIPE_CLEAR_COLOR0,
        r,                                           g,       0,   ONE,                         0,                      0,
        0,
    };
}

fn submit(fd: u64, words: []const u32, handles: []const u32) u64 {
    var x: uapi.VirtgpuExecbuffer = .{
        .size = @intCast(words.len * 4),
        .command = @intFromPtr(words.ptr),
        .bo_handles = @intFromPtr(handles.ptr),
        .num_bo_handles = @intCast(handles.len),
    };
    return ioctl(fd, V.EXECBUFFER, &x);
}

/// Clear resource `res` (handle `handle` of `fd`'s) to `color`.
fn clear(fd: u64, handle: u32, res: u32, surface: u32, color: u32) u64 {
    const s = clearStream(res, surface, color);
    return submit(fd, &s, &.{handle});
}

const Resource = struct { handle: u32, res: u32, pixels: [*]u32 };

fn create(fd: u64, check: u64) Resource {
    var rc: uapi.VirtgpuResourceCreate = .{
        .target = PIPE_TEXTURE_2D,
        .format = VIRGL_FORMAT_B8G8R8X8_UNORM,
        .bind = VIRGL_BIND_RENDER_TARGET,
        .width = W,
        .height = H,
        .depth = 1,
        .array_size = 1,
        .size = SIZE,
        .stride = STRIDE,
    };
    expect(ioctl(fd, V.RESOURCE_CREATE, &rc) == 0 and rc.bo_handle != 0 and rc.res_handle != 0, check);
    var m: uapi.VirtgpuMap = .{ .handle = rc.bo_handle };
    expect(ioctl(fd, V.MAP, &m) == 0, check + 1);
    const addr = lib.syscall6(Sys.mmap, 0, SIZE, 3, 1, fd, m.offset);
    expect(!lib.isError(addr), check + 2);
    return .{ .handle = rc.bo_handle, .res = rc.res_handle, .pixels = @ptrFromInt(addr) };
}

fn move(fd: u64, handle: u32, to_host: bool) u64 {
    var t: uapi.VirtgpuTransfer = .{ .bo_handle = handle, .box = .{ .w = W, .h = H, .d = 1 }, .stride = STRIDE };
    return ioctl(fd, if (to_host) V.TRANSFER_TO_HOST else V.TRANSFER_FROM_HOST, &t);
}

/// Whether every pixel of `p` is `color` (the unused byte aside).
fn all(p: [*]const u32, color: u32) bool {
    for (0..W * H) |i| {
        if (p[i] & 0x00FFFFFF != color) return false;
    }
    return true;
}

fn pattern(i: usize) u32 {
    return @truncate((i *% 2654435761) & 0x00FFFFFF);
}

pub fn main() noreturn {
    var pipe_fds: [2]i32 = .{ -1, -1 };
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&pipe_fds), 0, 0) == 0, 1);

    // The render node, before the card: never master.
    const fd = openRender();
    expect(!lib.isError(fd), 4);
    renderNode(fd);
    const card = openCard();
    expect(!lib.isError(card), 70);
    expect(lib.syscall(Sys.ioctl, card, uapi.IOCTL.SET_MASTER, 0) == 0, 71); // master already

    // The other process, its card opened after this one's.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child), 3);
    if (child == 0) {
        // (The pipe's other end is the first one's alone: if it ends
        // early, this one reads an end of file, not a wait for ever.)
        _ = lib.close(@intCast(pipe_fds[1]));
        other(@intCast(pipe_fds[0]));
    }
    _ = lib.close(@intCast(pipe_fds[0]));

    // What the device has.
    expect(getParam(fd, uapi.VIRTGPU_PARAM.@"3D_FEATURES") == 1, 5);
    expect(getParam(fd, uapi.VIRTGPU_PARAM.CAPSET_QUERY_FIX) == 1, 6);
    const has_blob = getParam(fd, uapi.VIRTGPU_PARAM.RESOURCE_BLOB) orelse 9;
    const visible = getParam(fd, uapi.VIRTGPU_PARAM.HOST_VISIBLE) orelse 9;
    expect(has_blob <= 1 and visible <= has_blob and getParam(fd, uapi.VIRTGPU_PARAM.CROSS_DEVICE) == 0, 7);
    const ids = getParam(fd, uapi.VIRTGPU_PARAM.SUPPORTED_CAPSET_IDS) orelse 0;
    expect(ids & (1 << 1 | 1 << 2) != 0, 8); // virgl's, or its second
    expect(getParam(fd, 999) == null, 9);
    const set: u32 = if (ids & (1 << 2) != 0) 2 else 1;
    var caps: [64]u32 = @splat(0);
    var gc: uapi.VirtgpuGetCaps = .{ .cap_set_id = set, .cap_set_ver = set, .addr = @intFromPtr(&caps), .size = @sizeOf(@TypeOf(caps)) };
    expect(ioctl(fd, V.GET_CAPS, &gc) == 0, 10);
    // virgl's capabilities begin with their version.
    expect(caps[0] >= 1, 11);
    gc.size = 0;
    expect(ioctl(fd, V.GET_CAPS, &gc) == lib.err(.INVAL), 12);
    gc.size = 4;
    gc.cap_set_id = 99;
    expect(ioctl(fd, V.GET_CAPS, &gc) == lib.err(.INVAL), 13);
    gc.cap_set_id = set;
    gc.cap_set_ver = 1000;
    expect(ioctl(fd, V.GET_CAPS, &gc) == lib.err(.INVAL), 14);

    // A context of a chosen capability set, where the device makes them.
    if (getParam(fd, uapi.VIRTGPU_PARAM.CONTEXT_INIT) == 1) {
        const P = uapi.VIRTGPU_CONTEXT_PARAM;
        var params = [_]uapi.VirtgpuContextSetParam{ .{ .param = P.CAPSET_ID, .value = set }, .{ .param = P.NUM_RINGS, .value = 1 } };
        var ci: uapi.VirtgpuContextInit = .{ .num_params = 0, .ctx_set_params = @intFromPtr(&params) };
        expect(ioctl(fd, V.CONTEXT_INIT, &ci) == lib.err(.INVAL), 15);
        params[1].value = 65;
        ci.num_params = 2;
        expect(ioctl(fd, V.CONTEXT_INIT, &ci) == lib.err(.INVAL), 16);
        params[1] = .{ .param = 77, .value = 0 };
        expect(ioctl(fd, V.CONTEXT_INIT, &ci) == lib.err(.INVAL), 17);
        params[1] = .{ .param = P.CAPSET_ID, .value = set };
        expect(ioctl(fd, V.CONTEXT_INIT, &ci) == lib.err(.INVAL), 18); // twice
        params[0].value = 99;
        ci.num_params = 1;
        expect(ioctl(fd, V.CONTEXT_INIT, &ci) == lib.err(.INVAL), 19);
        params[0].value = set;
        params[1] = .{ .param = P.POLL_RINGS_MASK, .value = 2 };
        ci.num_params = 2;
        expect(ioctl(fd, V.CONTEXT_INIT, &ci) == lib.err(.INVAL), 20); // no second ring
        params[1] = .{ .param = P.NUM_RINGS, .value = 1 };
        expect(ioctl(fd, V.CONTEXT_INIT, &ci) == 0, 21);
        expect(ioctl(fd, V.CONTEXT_INIT, &ci) == lib.err(.EXIST), 22);
    }

    // A resource, its memory there and back.
    const a = create(fd, 23);
    var info: uapi.VirtgpuResourceInfo = .{ .bo_handle = a.handle };
    expect(ioctl(fd, V.RESOURCE_INFO, &info) == 0 and info.res_handle == a.res and info.size == SIZE, 26);
    for (0..W * H) |i| a.pixels[i] = pattern(i);
    expect(move(fd, a.handle, true) == 0, 27);
    @memset(a.pixels[0 .. W * H], 0);
    expect(move(fd, a.handle, false) == 0, 28);
    for (0..W * H) |i| expect(a.pixels[i] & 0x00FFFFFF == pattern(i), 29);

    // Cleared red by the host's renderer.
    expect(clear(fd, a.handle, a.res, 1, RED) == 0, 30);
    var wait: uapi.VirtgpuWait = .{ .handle = a.handle };
    expect(ioctl(fd, V.WAIT, &wait) == 0, 31);
    expect(move(fd, a.handle, false) == 0, 32);
    expect(all(a.pixels, RED), 33);

    fences(fd, a);
    syncobjs(fd, a);
    fenceOrder(fd);

    // What is refused.
    var none: uapi.VirtgpuWait = .{ .handle = 999 };
    expect(ioctl(fd, V.WAIT, &none) == lib.err(.NOENT), 34);
    const one = [_]u32{cmd0(0, 0, 0)};
    expect(submit(fd, &one, &.{999}) == lib.err(.NOENT), 35);
    var x: uapi.VirtgpuExecbuffer = .{ .flags = 0x80, .size = 4, .command = @intFromPtr(&one) };
    expect(ioctl(fd, V.EXECBUFFER, &x) == lib.err(.INVAL), 36);
    x.flags = uapi.EXECBUF.RING_IDX;
    x.ring_idx = 5;
    expect(ioctl(fd, V.EXECBUFFER, &x) == lib.err(.INVAL), 37);
    var host_blob: HostBlob = .{};
    if (has_blob == 0) {
        var blob: uapi.VirtgpuResourceCreateBlob = .{ .blob_mem = uapi.VIRTGPU_BLOB_MEM.GUEST, .size = 4096 };
        expect(ioctl(fd, V.RESOURCE_CREATE_BLOB, &blob) == lib.err(.INVAL), 38);
    } else host_blob = blobs(fd, visible == 1);

    // The other process, told this resource's number and where this
    // one's blob of the host's is mapped from, cannot reach either.
    const told = [2]u64{ a.res, host_blob.offset };
    expect(lib.syscall(Sys.write, @intCast(pipe_fds[1]), @intFromPtr(&told), 16) == 16, 39);
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    const code: u64 = if (status & 0x7f == 0) @intCast((status >> 8) & 0xff) else 199;
    if (code != 0) lib.exit(code);
    @memset(a.pixels[0 .. W * H], 0);
    expect(move(fd, a.handle, false) == 0, 40);
    expect(all(a.pixels, RED), 41);
    blobAfter(fd, host_blob);
    if (visible == 1) regionShare();
    hang(fd, a);

    // Its handle closed, the resource goes (the test kernel counts them).
    expect(ioctl(fd, uapi.IOCTL.GEM_CLOSE, &uapi.GemClose{ .handle = a.handle }) == 0, 42);
    expect(move(fd, a.handle, false) == lib.err(.NOENT), 43);

    // The device's driver killed (it is a process, `tests/kernel/drm_cases.zig`
    // asks the next to start): what the host's renderer held for this
    // file is lost with it, and the file's calls that need its context
    // are `ECANCELED` until it is closed; a file opened after gets a new
    // context, drawn by the next driver.
    const b = create(fd, 160);
    expect(lib.syscall6(SYS_SCREEN, 12, 0, 0, 0, 0, 0) == 1, 163);
    expect(clear(fd, b.handle, b.res, 1, RED) == lib.err(.CANCELED), 164);
    expect(move(fd, b.handle, false) == lib.err(.CANCELED), 165);
    _ = lib.syscall(Sys.munmap, @intFromPtr(b.pixels), SIZE, 0);
    _ = lib.close(fd);
    const again = openRender();
    expect(!lib.isError(again), 166);
    const c = create(again, 167);
    expect(clear(again, c.handle, c.res, 1, RED) == 0, 170);
    var wait_c: uapi.VirtgpuWait = .{ .handle = c.handle };
    expect(ioctl(again, V.WAIT, &wait_c) == 0, 171);
    expect(move(again, c.handle, false) == 0 and all(c.pixels, RED), 172);
    lib.exit(0);
}

/// The other process: a file of its own, with a resource of its own that
/// its commands clear green; told the first one's resource's number, it
/// has no handle that reaches it, and the same commands naming it leave
/// it red.
fn other(from: u64) noreturn {
    const fd = openCard();
    expect(!lib.isError(fd), 100);
    const b = create(fd, 101);
    expect(clear(fd, b.handle, b.res, 1, GREEN) == 0, 104);
    expect(move(fd, b.handle, false) == 0, 105);
    expect(all(b.pixels, GREEN), 106);

    var told: [2]u64 = .{ 0, 0 };
    expect(lib.read(from, std.mem.asBytes(&told)) == 16 and told[0] != 0 and told[0] != b.res, 107);
    const res: u32 = @intCast(told[0]);
    // The first one's blob, mapped there: not to be mapped here, by its
    // offset (the buffer is the first file's alone).
    if (told[1] != 0) expect(lib.syscall6(Sys.mmap, 0, BLOB_SIZE, 3, 1, fd, told[1]) == lib.err(.ACCES), 112);
    // Handles are the file's: the first one's numbers name nothing here
    // but its own.
    var info: uapi.VirtgpuResourceInfo = .{ .bo_handle = 2 };
    expect(ioctl(fd, V.RESOURCE_INFO, &info) == lib.err(.NOENT), 108);
    var m: uapi.VirtgpuMap = .{ .handle = 2 };
    expect(ioctl(fd, V.MAP, &m) == lib.err(.NOENT), 109);
    var t: uapi.VirtgpuTransfer = .{ .bo_handle = 2, .box = .{ .w = W, .h = H, .d = 1 }, .stride = STRIDE };
    expect(ioctl(fd, V.TRANSFER_FROM_HOST, &t) == lib.err(.NOENT), 110);
    // Its commands naming the first one's resource: the host's renderer
    // finds no such resource in this context.
    _ = clear(fd, b.handle, res, 2, GREEN);
    lib.exit(0);
}

var text_buf: [256]u8 = undefined;

fn fileText(path: [*:0]const u8) []const u8 {
    const f = lib.open(path);
    if (lib.isError(f)) return "";
    defer _ = lib.close(f);
    const n = lib.read(f, &text_buf);
    return if (lib.isError(n)) "" else text_buf[0..n];
}

fn linkText(path: [*:0]const u8) []const u8 {
    const n = lib.syscall(Sys.readlink, @intFromPtr(path), @intFromPtr(&text_buf), text_buf.len);
    return if (lib.isError(n)) "" else text_buf[0..n];
}

/// The render node: its node and its place in `/sys`, the calls it
/// refuses (`EACCES`, as Linux's for a call without `DRM_RENDER_ALLOW`)
/// and those it makes.
fn renderNode(fd: u64) void {
    var st: abi.Stat = .{};
    expect(lib.syscall(Sys.stat, @intFromPtr("/dev/dri/renderD128"), @intFromPtr(&st), 0) == 0, 44);
    expect(st.mode & abi.S.IFMT == abi.S.IFCHR and st.mode & 0o777 == 0o600 and st.rdev == 226 << 8 | 128, 45);
    expect(std.mem.eql(u8, fileText("/sys/class/drm/renderD128/dev"), "226:128\n"), 46);
    expect(std.mem.startsWith(u8, linkText("/sys/dev/char/226:128"), "../../devices/pci0000:00/"), 47);
    expect(std.mem.eql(u8, linkText("/sys/dev/char/226:128/device/subsystem"), "../../../../bus/virtio"), 48);
    expect(std.mem.indexOf(u8, fileText("/sys/class/drm/renderD128/uevent"), "DEVNAME=dri/renderD128\n") != null, 49);
    // Root's alone until a rule gives it to others: a process of another
    // user is refused it.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child), 76);
    if (child == 0) {
        if (lib.syscall(Sys.setresuid, 1000, 1000, 1000) != 0) lib.exit(1);
        lib.exit(if (openRender() == lib.err(.ACCES)) 0 else 2);
    }
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    expect(status == 0, 77);

    const R = uapi.IOCTL;
    var name: [16]u8 = undefined;
    var v: uapi.Version = .{ .name_len = name.len, .name = @intFromPtr(&name) };
    expect(ioctl(fd, R.VERSION, &v) == 0 and std.mem.eql(u8, name[0..v.name_len], "virtio_gpu"), 50);
    var cap: uapi.GetCap = .{ .capability = uapi.CAP.PRIME };
    expect(ioctl(fd, R.GET_CAP, &cap) == 0, 51);
    var res: uapi.CardRes = .{};
    expect(ioctl(fd, R.MODE_GETRESOURCES, &res) == lib.err(.ACCES), 52);
    var dumb: uapi.CreateDumb = .{ .width = 64, .height = 64, .bpp = 32 };
    expect(ioctl(fd, R.MODE_CREATE_DUMB, &dumb) == lib.err(.ACCES), 53);
    expect(lib.syscall(Sys.ioctl, fd, R.SET_MASTER, 0) == lib.err(.ACCES), 54);
    var auth: uapi.Auth = .{};
    expect(ioctl(fd, R.GET_MAGIC, &auth) == lib.err(.ACCES), 55);
    var cc: uapi.SetClientCap = .{ .capability = uapi.CLIENT_CAP.ATOMIC, .value = 1 };
    expect(ioctl(fd, R.SET_CLIENT_CAP, &cc) == lib.err(.ACCES), 56);
}

fn pollIn(fd: i32, timeout_ms: i32) bool {
    var pfd = [_]abi.PollFd{.{ .fd = fd, .events = abi.POLL.IN, .revents = 0 }};
    const n = lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, @bitCast(@as(i64, timeout_ms)));
    return n == 1 and pfd[0].revents & abi.POLL.IN != 0;
}

/// Clear resource `r` to red again, the stream's fence out as a sync
/// file, `in` given in (-1: none).
fn fencedClear(fd: u64, r: Resource, surface: u32, in: i32) uapi.VirtgpuExecbuffer {
    const s = clearStream(r.res, surface, RED);
    const handles = [_]u32{r.handle};
    var x: uapi.VirtgpuExecbuffer = .{
        .flags = uapi.EXECBUF.FENCE_FD_OUT | if (in >= 0) uapi.EXECBUF.FENCE_FD_IN else 0,
        .size = @sizeOf(@TypeOf(s)),
        .command = @intFromPtr(&s),
        .bo_handles = @intFromPtr(&handles),
        .num_bo_handles = 1,
        .fence_fd = in,
    };
    if (ioctl(fd, V.EXECBUFFER, &x) != 0) x.fence_fd = -100;
    return x;
}

/// Fences: out as sync files, readable once the host is done, asked
/// about, merged, and given back in.
fn fences(fd: u64, r: Resource) void {
    const one = fencedClear(fd, r, 10, -1);
    expect(one.fence_fd >= 0, 57);
    expect(pollIn(one.fence_fd, 5000), 58);
    const sf: u64 = @intCast(one.fence_fd);
    // Closed by `execve`, as Linux makes it; no `read`.
    expect(lib.syscall(Sys.fcntl, sf, 1, 0) == 1, 59); // F_GETFD: FD_CLOEXEC
    var byte: [8]u8 = undefined;
    expect(lib.syscall(Sys.read, sf, @intFromPtr(&byte), byte.len) == lib.err(.INVAL), 60);
    // What it is: one fence, signalled, of virtio-gpu's.
    var info: uapi.SyncFileInfo = .{};
    expect(ioctl(sf, uapi.SYNC_IOC.FILE_INFO, &info) == 0 and info.num_fences == 1 and info.status == 1, 61);
    var fi: uapi.SyncFenceInfo = .{};
    info = .{ .num_fences = 1, .sync_fence_info = @intFromPtr(&fi) };
    expect(ioctl(sf, uapi.SYNC_IOC.FILE_INFO, &info) == 0 and fi.status == 1 and fi.timestamp_ns != 0, 62);
    expect(std.mem.eql(u8, std.mem.sliceTo(&fi.driver_name, 0), "virtio_gpu"), 63);
    info = .{ .flags = 1 };
    expect(ioctl(sf, uapi.SYNC_IOC.FILE_INFO, &info) == lib.err(.INVAL), 64);
    // Given back in, and a second out.
    const two = fencedClear(fd, r, 11, one.fence_fd);
    expect(two.fence_fd >= 0 and two.fence_fd != one.fence_fd, 65);
    expect(pollIn(two.fence_fd, 5000), 66);
    // Merged: a new sync file, named as asked, readable.
    var m: uapi.SyncMergeData = .{ .fd2 = two.fence_fd };
    @memcpy(m.name[0..4], "both");
    expect(ioctl(sf, uapi.SYNC_IOC.MERGE, &m) == 0 and m.fence >= 0, 67);
    info = .{};
    expect(ioctl(@intCast(m.fence), uapi.SYNC_IOC.FILE_INFO, &info) == 0 and info.status == 1 and std.mem.eql(u8, std.mem.sliceTo(&info.name, 0), "both"), 68);
    expect(pollIn(m.fence, 0), 69);
    const merged = m.fence;
    // What is refused: a merge with a descriptor that is no sync file
    // (`ENOENT`), a fence in that is none (`EINVAL`).
    m = .{ .fd2 = @intCast(fd) };
    expect(ioctl(sf, uapi.SYNC_IOC.MERGE, &m) == lib.err(.NOENT), 72);
    expect(fencedClear(fd, r, 12, @intCast(fd)).fence_fd == -100, 73);
    // The buffer's fence is the last stream's, signalled: no wait.
    var w: uapi.VirtgpuWait = .{ .handle = r.handle, .flags = uapi.VIRTGPU_WAIT_NOWAIT };
    expect(ioctl(fd, V.WAIT, &w) == 0, 75);
    _ = lib.close(sf);
    _ = lib.close(@intCast(two.fence_fd));
    _ = lib.close(@intCast(merged));
}

// Blob resources (`RESOURCE_CREATE_BLOB`), where the device makes them.

const CCMD_PIPE_RESOURCE_CREATE = 48;
const PIPE_BUFFER = 0;
const VIRGL_FORMAT_R8_UNORM = 64;
const VIRGL_BIND_VERTEX_BUFFER = 1 << 4;
const VIRGL_RESOURCE_FLAG_MAP_PERSISTENT = 1 << 1;
const VIRGL_RESOURCE_FLAG_MAP_COHERENT = 1 << 2;
const BLOB_SIZE = 4096;

/// The commands that have the host's renderer make a buffer of
/// `BLOB_SIZE` bytes under `blob_id`, mappable (persistent and coherent)
/// if `mappable`, as Mesa's virgl makes a blob of the host's.
fn pipeBuffer(blob_id: u32, mappable: bool) [12]u32 {
    return pipeBufferOf(blob_id, mappable, BLOB_SIZE);
}

/// As `pipeBuffer`, of `size` bytes.
fn pipeBufferOf(blob_id: u32, mappable: bool, size: u32) [12]u32 {
    return .{
        cmd0(CCMD_PIPE_RESOURCE_CREATE, 0, 11), PIPE_BUFFER, VIRGL_FORMAT_R8_UNORM,                                                                      VIRGL_BIND_VERTEX_BUFFER,
        size,                                   1,           1,                                                                                          1,
        0,                                      0,           if (mappable) VIRGL_RESOURCE_FLAG_MAP_PERSISTENT | VIRGL_RESOURCE_FLAG_MAP_COHERENT else 0, blob_id,
    };
}

/// A mapped blob of the host's: its handle, where `MAP` put it, and its
/// mapping.
const HostBlob = struct { handle: u32 = 0, offset: u64 = 0, bytes: ?[*]volatile u32 = null };

fn createBlob(fd: u64, b: *uapi.VirtgpuResourceCreateBlob) u64 {
    return ioctl(fd, V.RESOURCE_CREATE_BLOB, b);
}

/// Blobs: what is refused, one of the guest's memory mapped from its
/// pages, and, with a host-visible region, one of the host's memory
/// mapped from it. The latter is left open for the other process to try.
fn blobs(fd: u64, visible: bool) HostBlob {
    const M = uapi.VIRTGPU_BLOB_MEM;
    const F = uapi.VIRTGPU_BLOB_FLAG;
    var b: uapi.VirtgpuResourceCreateBlob = .{ .blob_mem = 9, .size = BLOB_SIZE };
    expect(createBlob(fd, &b) == lib.err(.INVAL), 80);
    b = .{ .blob_mem = M.GUEST, .blob_flags = 8, .size = BLOB_SIZE };
    expect(createBlob(fd, &b) == lib.err(.INVAL), 81);
    b = .{ .blob_mem = M.GUEST, .blob_flags = F.USE_CROSS_DEVICE, .size = BLOB_SIZE };
    expect(createBlob(fd, &b) == lib.err(.INVAL), 82);
    b = .{ .blob_mem = M.GUEST, .size = 0 };
    expect(createBlob(fd, &b) == lib.err(.INVAL), 83);
    b = .{ .blob_mem = M.GUEST, .size = BLOB_SIZE, .blob_id = 5 };
    expect(createBlob(fd, &b) == lib.err(.INVAL), 84);
    const words = pipeBuffer(1, true);
    b = .{ .blob_mem = M.HOST3D, .size = BLOB_SIZE, .blob_id = 1, .cmd = @intFromPtr(&words), .cmd_size = 3 };
    expect(createBlob(fd, &b) == lib.err(.INVAL), 85);

    // Of the guest's memory, mappable: its pages, as a dumb buffer's.
    b = .{ .blob_mem = M.GUEST, .blob_flags = F.USE_MAPPABLE, .size = 2 * BLOB_SIZE };
    expect(createBlob(fd, &b) == 0 and b.bo_handle != 0 and b.res_handle != 0, 86);
    var info: uapi.VirtgpuResourceInfo = .{ .bo_handle = b.bo_handle };
    expect(ioctl(fd, V.RESOURCE_INFO, &info) == 0 and info.blob_mem == M.GUEST and info.size == 2 * BLOB_SIZE and info.res_handle == b.res_handle, 87);
    var m: uapi.VirtgpuMap = .{ .handle = b.bo_handle };
    expect(ioctl(fd, V.MAP, &m) == 0, 88);
    const addr = lib.syscall6(Sys.mmap, 0, 2 * BLOB_SIZE, 3, 1, fd, m.offset);
    expect(!lib.isError(addr), 89);
    const words_g: [*]volatile u32 = @ptrFromInt(addr);
    for (0..2 * BLOB_SIZE / 4) |i| words_g[i] = pattern(i);
    for (0..2 * BLOB_SIZE / 4) |i| expect(words_g[i] == pattern(i), 90);
    expect(ioctl(fd, uapi.IOCTL.GEM_CLOSE, &uapi.GemClose{ .handle = b.bo_handle }) == 0, 91);
    expect(lib.syscall(Sys.munmap, addr, 2 * BLOB_SIZE, 0) == 0, 92);
    if (!visible) {
        // Of the host's alone and mappable: nowhere to show it.
        b = .{ .blob_mem = M.HOST3D, .blob_flags = F.USE_MAPPABLE, .size = BLOB_SIZE, .blob_id = 1 };
        expect(createBlob(fd, &b) == lib.err(.INVAL), 93);
        return .{};
    }

    // Of the host's memory, made by the context's commands, shown in the
    // host-visible region and mapped from there.
    b = .{ .blob_mem = M.HOST3D, .blob_flags = F.USE_MAPPABLE, .size = BLOB_SIZE, .blob_id = 1, .cmd = @intFromPtr(&words), .cmd_size = @sizeOf(@TypeOf(words)) };
    expect(createBlob(fd, &b) == 0 and b.bo_handle != 0, 94);
    info = .{ .bo_handle = b.bo_handle };
    expect(ioctl(fd, V.RESOURCE_INFO, &info) == 0 and info.blob_mem == M.HOST3D and info.size == BLOB_SIZE, 95);
    m = .{ .handle = b.bo_handle };
    expect(ioctl(fd, V.MAP, &m) == 0, 96);
    expect(lib.isError(lib.syscall6(Sys.mmap, 0, BLOB_SIZE, 7, 1, fd, m.offset)), 97); // not executable
    const host = lib.syscall6(Sys.mmap, 0, BLOB_SIZE, 3, 1, fd, m.offset);
    expect(!lib.isError(host), 98);
    const hw: [*]volatile u32 = @ptrFromInt(host);
    // What is written is there to be read: the host's memory, not the
    // region's bare addresses (which read all ones and drop writes).
    for (0..BLOB_SIZE / 4) |i| hw[i] = pattern(i);
    for (0..BLOB_SIZE / 4) |i| expect(hw[i] == pattern(i), 99);
    expect(mappedShared(mapsText(), host, "/dev/dri/renderD128"), 130);

    // Of the host's alone, not mappable: nothing to map.
    const plain = pipeBuffer(2, false);
    var p: uapi.VirtgpuResourceCreateBlob = .{ .blob_mem = M.HOST3D, .size = BLOB_SIZE, .blob_id = 2, .cmd = @intFromPtr(&plain), .cmd_size = @sizeOf(@TypeOf(plain)) };
    expect(createBlob(fd, &p) == 0, 131);
    var pm: uapi.VirtgpuMap = .{ .handle = p.bo_handle };
    expect(ioctl(fd, V.MAP, &pm) == 0, 132);
    expect(lib.syscall6(Sys.mmap, 0, BLOB_SIZE, 3, 1, fd, pm.offset) == lib.err(.INVAL), 133);
    expect(ioctl(fd, uapi.IOCTL.GEM_CLOSE, &uapi.GemClose{ .handle = p.bo_handle }) == 0, 134);
    return .{ .handle = b.bo_handle, .offset = m.offset, .bytes = hw };
}

var maps_buf: [16384]u8 = undefined;

fn mapsText() []const u8 {
    const f = lib.open("/proc/self/maps");
    if (lib.isError(f)) return "";
    defer _ = lib.close(f);
    var n: usize = 0;
    while (n < maps_buf.len) {
        const got = lib.read(f, maps_buf[n..]);
        if (lib.isError(got) or got == 0) break;
        n += got;
    }
    return maps_buf[0..n];
}

/// The blob of the host's once the other process has tried it: its
/// handle closed while it is still mapped, the mapping still the host's
/// memory: its place is given to no other blob until it goes, so a second
/// blob mapped meanwhile and written all over leaves it as it was. Then
/// both unmapped, which lets their places go (the test kernel counts
/// them).
fn blobAfter(fd: u64, h: HostBlob) void {
    const hw = h.bytes orelse return;
    expect(ioctl(fd, uapi.IOCTL.GEM_CLOSE, &uapi.GemClose{ .handle = h.handle }) == 0, 135);
    const words = pipeBuffer(3, true);
    var b: uapi.VirtgpuResourceCreateBlob = .{ .blob_mem = uapi.VIRTGPU_BLOB_MEM.HOST3D, .blob_flags = uapi.VIRTGPU_BLOB_FLAG.USE_MAPPABLE, .size = BLOB_SIZE, .blob_id = 3, .cmd = @intFromPtr(&words), .cmd_size = @sizeOf(@TypeOf(words)) };
    expect(createBlob(fd, &b) == 0, 136);
    var m: uapi.VirtgpuMap = .{ .handle = b.bo_handle };
    expect(ioctl(fd, V.MAP, &m) == 0, 137);
    const second = lib.syscall6(Sys.mmap, 0, BLOB_SIZE, 3, 1, fd, m.offset);
    expect(!lib.isError(second), 138);
    const sw: [*]volatile u32 = @ptrFromInt(second);
    for (0..BLOB_SIZE / 4) |i| sw[i] = ~pattern(i);
    for (0..BLOB_SIZE / 4) |i| expect(hw[i] == pattern(i) and sw[i] == ~pattern(i), 139);
    expect(lib.syscall(Sys.munmap, @intFromPtr(hw), BLOB_SIZE, 0) == 0, 140);
    expect(lib.syscall(Sys.munmap, second, BLOB_SIZE, 0) == 0, 141);
}

/// Whether `maps` lists a shared mapping at `addr` of the file `path`.
fn mappedShared(maps: []const u8, addr: u64, path: []const u8) bool {
    var lines = std.mem.splitScalar(u8, maps, '\n');
    var want: [16]u8 = undefined;
    const start = std.fmt.bufPrint(&want, "{x:0>8}-", .{addr}) catch return false;
    while (lines.next()) |l| {
        if (std.mem.startsWith(u8, l, start)) return std.mem.indexOf(u8, l, " rw-s ") != null and std.mem.endsWith(u8, l, path);
    }
    return false;
}

// Fences numbered in the order of the queue: streams sent from two
// threads at once on one timeline.

const CLONE_THREAD_FLAGS = 0x100 | 0x200 | 0x400 | 0x800 | 0x10000 | 0x100000 | 0x200000; // VM, FS, FILES, SIGHAND, THREAD, PARENT_SETTID, CHILD_CLEARTID

// clone(flags, stack, ptid, ctid, tls) -> tid, as in `/test/threads`: the
// new thread pops its argument and its function from its stack.
comptime {
    asm (
        \\.section .text
        \\.global virgl_clone
        \\virgl_clone:
        \\  mov %rcx, %r10
        \\  mov $56, %eax
        \\  syscall
        \\  test %rax, %rax
        \\  jnz 1f
        \\  pop %rdi
        \\  pop %rax
        \\  call *%rax
        \\  mov %eax, %edi
        \\  mov $60, %eax
        \\  syscall
        \\  ud2
        \\1:
        \\  ret
    );
}
extern fn virgl_clone(flags: u64, stack: u64, ptid: u64, ctid: u64, tls: u64) callconv(.c) u64;

/// Streams each thread sends.
const ORDER_SENT = 64;
/// Each thread's sync files, in the order it sent their streams.
var order_fds: [2][ORDER_SENT]i32 = @splat(@splat(-1));
var order_card: u64 = 0;
var order_ready: std.atomic.Value(u32) = .init(0);
var order_go: std.atomic.Value(u32) = .init(0);
var order_tid: std.atomic.Value(u32) = .init(0);
var order_stack: [64 * 1024]u8 align(16) = undefined;

/// Sends `ORDER_SENT` streams (a virgl `NOP` each) on the device's
/// timeline, each fence out as a sync file, once both threads are there.
fn sendNops(t: u64) callconv(.c) u32 {
    const nop = [_]u32{cmd0(0, 0, 0)};
    _ = order_ready.fetchAdd(1, .acq_rel);
    while (order_go.load(.acquire) == 0) std.atomic.spinLoopHint();
    for (&order_fds[t]) |*out| {
        var x: uapi.VirtgpuExecbuffer = .{ .flags = uapi.EXECBUF.FENCE_FD_OUT, .size = 4, .command = @intFromPtr(&nop) };
        out.* = if (ioctl(order_card, V.EXECBUFFER, &x) == 0) x.fence_fd else -1;
    }
    return 0;
}

/// A sync file's one fence: its number (the last of its name,
/// "virtio_gpu-controlq<timeline>-<number>", as Linux names it) and when
/// it was signalled, waited for.
const Seen = struct { seqno: u64, at: u64, thread: u8 };

fn seen(sf: i32, thread: u8, check: u64) Seen {
    expect(sf >= 0 and pollIn(sf, 5000), check);
    var fi: uapi.SyncFenceInfo = .{};
    var info: uapi.SyncFileInfo = .{ .num_fences = 1, .sync_fence_info = @intFromPtr(&fi) };
    expect(ioctl(@intCast(sf), uapi.SYNC_IOC.FILE_INFO, &info) == 0 and info.num_fences == 1 and fi.status == 1, check + 1);
    const name = std.mem.sliceTo(&info.name, 0);
    const dash = std.mem.lastIndexOfScalar(u8, name, '-') orelse 0;
    const seqno = std.fmt.parseInt(u64, name[dash + 1 ..], 10) catch 0;
    expect(dash != 0 and seqno != 0 and fi.timestamp_ns != 0, check + 2);
    return .{ .seqno = seqno, .at = fi.timestamp_ns, .thread = thread };
}

/// Two threads send streams on one timeline at once: every fence has a
/// number of its own, each thread's go up in the order it sent them, and
/// in the order of their numbers the fences were signalled, which is the
/// order the device took them in (it ends a timeline's fences in its
/// queue's order): a merge, which keeps the later number of a timeline,
/// keeps the fence signalled last.
fn fenceOrder(fd: u64) void {
    order_card = fd;
    const top: [*]u64 = @ptrCast(@alignCast(&order_stack[order_stack.len - 16]));
    (top - 1)[0] = @intFromPtr(&sendNops);
    (top - 2)[0] = 1;
    expect(!lib.isError(virgl_clone(CLONE_THREAD_FLAGS, @intFromPtr(top - 2), @intFromPtr(&order_tid), @intFromPtr(&order_tid), 0)), 180);
    while (order_ready.load(.acquire) < 1) std.atomic.spinLoopHint();
    order_go.store(1, .release);
    _ = sendNops(0);
    while (true) {
        const tid = order_tid.load(.acquire);
        if (tid == 0) break;
        _ = lib.syscall6(Sys.futex, @intFromPtr(&order_tid), abi.FUTEX.WAIT, tid, 0, 0, 0);
    }
    var got: [2 * ORDER_SENT]Seen = undefined;
    for (0..2) |t| {
        for (order_fds[t], 0..) |sf, i| {
            got[t * ORDER_SENT + i] = seen(sf, @intCast(t), 181);
            if (i > 0) expect(got[t * ORDER_SENT + i].seqno > got[t * ORDER_SENT + i - 1].seqno, 184);
            _ = lib.close(@intCast(sf));
        }
    }
    std.mem.sort(Seen, &got, {}, struct {
        fn lt(_: void, a: Seen, b: Seen) bool {
            return a.seqno < b.seqno;
        }
    }.lt);
    for (got[1..], got[0 .. got.len - 1]) |b, a| {
        expect(b.seqno != a.seqno, 185);
        expect(b.at >= a.at, 186);
    }
}

// The host-visible region shared out: one process's mapped blobs may
// hold half of it.

const BIG: u32 = 32 << 20;

/// A mapped blob of the host's of `BIG` bytes, under `blob_id`, on `fd`:
/// its handle, or the error.
fn bigBlob(fd: u64, blob_id: u32) union(enum) { handle: u32, err: u64 } {
    const words = pipeBufferOf(blob_id, true, BIG);
    var b: uapi.VirtgpuResourceCreateBlob = .{ .blob_mem = uapi.VIRTGPU_BLOB_MEM.HOST3D, .blob_flags = uapi.VIRTGPU_BLOB_FLAG.USE_MAPPABLE, .size = BIG, .blob_id = blob_id, .cmd = @intFromPtr(&words), .cmd_size = @sizeOf(@TypeOf(words)) };
    const r = createBlob(fd, &b);
    return if (r == 0) .{ .handle = b.bo_handle } else .{ .err = r };
}

/// Blobs made until this process is refused (`ENOMEM`, its share of the
/// region, before the region is full); another process is still given
/// one meanwhile; once this one lets go of them, it is given one again.
fn regionShare() void {
    const fd = openRender();
    expect(!lib.isError(fd), 180);
    var handles: [64]u32 = undefined;
    var n: usize = 0;
    const refused: u64 = while (n < handles.len) : (n += 1) {
        switch (bigBlob(fd, @intCast(10 + n))) {
            .handle => |h| handles[n] = h,
            .err => |e| break e,
        }
    } else 0;
    expect(refused == lib.err(.NOMEM) and n >= 1, 181);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child), 182);
    if (child == 0) {
        const cfd = openRender();
        expect(!lib.isError(cfd), 185);
        expect(bigBlob(cfd, 10) == .handle, 186);
        lib.exit(0);
    }
    expect(waitCode(child) == 0, 183);
    for (handles[0..n]) |h| expect(ioctl(fd, uapi.IOCTL.GEM_CLOSE, &uapi.GemClose{ .handle = h }) == 0, 184);
    expect(bigBlob(fd, 100) == .handle, 187);
    _ = lib.close(fd);
}

/// The exit code of child `pid`, waited for (199 for one killed).
fn waitCode(pid: u64) u64 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return if (status & 0x7f == 0) @intCast((status >> 8) & 0xff) else 199;
}

// A context that hangs the GPU: the test kernel has the driver keep the
// streams of a context made by a thread named `virgl-hang` from the
// device (`pcgpu.hang_test`), and gives a stream 2 s.

const PR_SET_NAME = 15;

/// Another process's context hangs while this one draws on: every
/// stream of this one done and its picture read back, before, during
/// and after the reset.
fn hang(fd: u64, a: Resource) void {
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child), 190);
    if (child == 0) hangs();
    var frames: u32 = 0;
    var status: i32 = -1;
    while (true) : (frames += 1) {
        const color = if (frames % 2 == 0) GREEN else RED;
        expect(clear(fd, a.handle, a.res, 100 + frames, color) == 0, 191);
        var w: uapi.VirtgpuWait = .{ .handle = a.handle };
        expect(ioctl(fd, V.WAIT, &w) == 0, 192);
        expect(move(fd, a.handle, false) == 0 and all(a.pixels, color), 193);
        // (`WNOHANG`.)
        if (lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 1, 0, 0, 0) == child) break;
        expect(frames < 1_000_000, 194);
    }
    const code: u64 = if (status & 0x7f == 0) @intCast((status >> 8) & 0xff) else 199;
    if (code != 0) lib.exit(code);
    // Drawn on through the 2 s of the hang.
    expect(frames >= 10, 195);
    // Red again, as the checks after it want it.
    expect(clear(fd, a.handle, a.res, 99, RED) == 0, 196);
    var w: uapi.VirtgpuWait = .{ .handle = a.handle };
    expect(ioctl(fd, V.WAIT, &w) == 0, 197);
}

/// The process whose context hangs: its stream's fence signalled with
/// `ETIME` once the time is up, its calls `ECANCELED` from then on, and
/// a file opened after (by a thread of another name) drawn again.
fn hangs() noreturn {
    expect(lib.syscall6(Sys.prctl, PR_SET_NAME, @intFromPtr("virgl-hang"), 0, 0, 0, 0) == 0, 200);
    const fd = openRender();
    expect(!lib.isError(fd), 201);
    const r = create(fd, 202);
    const x = fencedClear(fd, r, 1, -1);
    expect(x.fence_fd >= 0, 205);
    expect(pollIn(x.fence_fd, 20000), 206);
    var fi: uapi.SyncFenceInfo = .{};
    var info: uapi.SyncFileInfo = .{ .num_fences = 1, .sync_fence_info = @intFromPtr(&fi) };
    const etime = -@as(i32, @backingInt(abi.E.TIME));
    expect(ioctl(@intCast(x.fence_fd), uapi.SYNC_IOC.FILE_INFO, &info) == 0 and fi.status == etime and info.status == etime and fi.timestamp_ns != 0, 207);
    expect(clear(fd, r.handle, r.res, 2, RED) == lib.err(.CANCELED), 208);
    expect(move(fd, r.handle, false) == lib.err(.CANCELED), 209);
    expect(lib.syscall6(Sys.prctl, PR_SET_NAME, @intFromPtr("drm_virgl"), 0, 0, 0, 0) == 0, 210);
    const again = openRender();
    expect(!lib.isError(again), 211);
    const c = create(again, 212);
    expect(clear(again, c.handle, c.res, 1, RED) == 0, 215);
    var w: uapi.VirtgpuWait = .{ .handle = c.handle };
    expect(ioctl(again, V.WAIT, &w) == 0, 216);
    expect(move(again, c.handle, false) == 0 and all(c.pixels, RED), 217);
    lib.exit(0);
}

// DRM's sync objects (`SYNCOBJ_*`), as Mesa and a compositor use them:
// binary and timelines, signalled by the streams that name them, shared
// as descriptors and as sync files, waited for with a time and through an
// eventfd.

const SY = uapi.SYNCOBJ;

fn monotonicNs() i64 {
    var ts: [2]i64 = .{ 0, 0 };
    _ = lib.syscall(Sys.clock_gettime, 1, @intFromPtr(&ts), 0);
    return ts[0] * std.time.ns_per_s + ts[1];
}

fn newSyncobj(fd: u64, flags: u32) u32 {
    var c: uapi.SyncobjCreate = .{ .flags = flags };
    expect(ioctl(fd, uapi.IOCTL.SYNCOBJ_CREATE, &c) == 0 and c.handle != 0, 220);
    return c.handle;
}

/// A wait for `handle` at `point` (0: its fence) with `flags`, giving up
/// at `timeout` (absolute, 0: a look).
fn waitPoint(fd: u64, handle: u32, point: u64, flags: u32, timeout: i64) u64 {
    var h = handle;
    var p = point;
    var w: uapi.SyncobjTimelineWait = .{ .handles = @intFromPtr(&h), .points = @intFromPtr(&p), .count_handles = 1, .flags = flags, .timeout_nsec = timeout };
    return ioctl(fd, uapi.IOCTL.SYNCOBJ_TIMELINE_WAIT, &w);
}

fn query(fd: u64, handle: u32) u64 {
    var h = handle;
    var p: u64 = 99;
    var q: uapi.SyncobjTimelineArray = .{ .handles = @intFromPtr(&h), .points = @intFromPtr(&p), .count_handles = 1 };
    if (ioctl(fd, uapi.IOCTL.SYNCOBJ_QUERY, &q) != 0) return 999;
    return p;
}

/// Clear resource `r` red with sync objects in and out.
fn syncedClear(fd: u64, r: Resource, ins: []const uapi.VirtgpuExecbufferSyncobj, outs: []const uapi.VirtgpuExecbufferSyncobj) u64 {
    const s = clearStream(r.res, 14, RED);
    const handles = [_]u32{r.handle};
    var x: uapi.VirtgpuExecbuffer = .{
        .size = @sizeOf(@TypeOf(s)),
        .command = @intFromPtr(&s),
        .bo_handles = @intFromPtr(&handles),
        .num_bo_handles = 1,
        .num_in_syncobjs = @intCast(ins.len),
        .num_out_syncobjs = @intCast(outs.len),
        .in_syncobjs = @intFromPtr(ins.ptr),
        .out_syncobjs = @intFromPtr(outs.ptr),
        .syncobj_stride = @sizeOf(uapi.VirtgpuExecbufferSyncobj),
    };
    return ioctl(fd, V.EXECBUFFER, &x);
}

fn syncobjs(fd: u64, r: Resource) void {
    const R = uapi.IOCTL;
    // Both capabilities there, on the render node as on the card.
    var cap: uapi.GetCap = .{ .capability = uapi.CAP.SYNCOBJ };
    expect(ioctl(fd, R.GET_CAP, &cap) == 0 and cap.value == 1, 221);
    cap = .{ .capability = uapi.CAP.SYNCOBJ_TIMELINE };
    expect(ioctl(fd, R.GET_CAP, &cap) == 0 and cap.value == 1, 221);
    var bad_create: uapi.SyncobjCreate = .{ .flags = 2 };
    expect(ioctl(fd, R.SYNCOBJ_CREATE, &bad_create) == lib.err(.INVAL), 222);

    // One made signalled is reached; one with no fence is `EINVAL` to
    // wait for, and with `WAIT_FOR_SUBMIT` waits until the time.
    const done = newSyncobj(fd, SY.CREATE_SIGNALED);
    const bin = newSyncobj(fd, 0);
    const tl = newSyncobj(fd, 0);
    expect(waitPoint(fd, done, 0, 0, 0) == 0, 223);
    expect(waitPoint(fd, bin, 0, 0, 0) == lib.err(.INVAL), 224);
    const t0 = monotonicNs();
    expect(waitPoint(fd, tl, 1, SY.WAIT_FOR_SUBMIT, t0 + 50 * std.time.ns_per_ms) == lib.err(.TIME), 225);
    expect(monotonicNs() - t0 >= 40 * std.time.ns_per_ms, 225);
    expect(query(fd, tl) == 0, 226);

    // A stream signals a binary object and point 1 of a timeline.
    const outs = [_]uapi.VirtgpuExecbufferSyncobj{ .{ .handle = bin }, .{ .handle = tl, .point = 1 } };
    expect(syncedClear(fd, r, &.{}, &outs) == 0, 227);
    expect(waitPoint(fd, tl, 1, 0, monotonicNs() + 5 * std.time.ns_per_s) == 0, 228);
    expect(waitPoint(fd, bin, 0, 0, monotonicNs() + 5 * std.time.ns_per_s) == 0, 228);
    expect(query(fd, tl) == 1, 229);
    // What `EXECBUFFER` refuses of them: a flag on one to signal or an
    // unknown one there (`EINVAL`), one to wait for that is not
    // (`ENOENT`), or has no fence at its point (`EINVAL`).
    expect(syncedClear(fd, r, &.{}, &.{.{ .handle = bin, .flags = 1 }}) == lib.err(.INVAL), 230);
    expect(syncedClear(fd, r, &.{}, &.{.{ .handle = 999 }}) == lib.err(.INVAL), 230);
    expect(syncedClear(fd, r, &.{.{ .handle = 999 }}, &.{}) == lib.err(.NOENT), 231);
    expect(syncedClear(fd, r, &.{.{ .handle = tl, .point = 7 }}, &.{}) == lib.err(.INVAL), 231);
    expect(syncedClear(fd, r, &.{.{ .handle = tl, .flags = 2 }}, &.{}) == lib.err(.INVAL), 231);
    // Waited for in, and reset after.
    const ins = [_]uapi.VirtgpuExecbufferSyncobj{ .{ .handle = tl, .point = 1 }, .{ .handle = bin, .flags = uapi.VIRTGPU_EXECBUF_SYNCOBJ_RESET } };
    expect(syncedClear(fd, r, &ins, &.{.{ .handle = tl, .point = 2 }}) == 0, 232);
    expect(waitPoint(fd, bin, 0, 0, 0) == lib.err(.INVAL), 233);
    expect(waitPoint(fd, tl, 2, 0, monotonicNs() + 5 * std.time.ns_per_s) == 0, 234);
    expect(query(fd, tl) == 2, 234);

    // A point out as a sync file, readable; and taken in at a point of
    // another timeline.
    var h: uapi.SyncobjHandle = .{ .handle = tl, .flags = SY.HANDLE_TO_FD_EXPORT_SYNC_FILE | SY.HANDLE_TO_FD_TIMELINE, .point = 2 };
    expect(ioctl(fd, R.SYNCOBJ_HANDLE_TO_FD, &h) == 0 and h.fd >= 0, 235);
    expect(pollIn(h.fd, 1000), 236);
    expect(lib.syscall(Sys.fcntl, @intCast(h.fd), 1, 0) == 1, 236); // FD_CLOEXEC
    const sf = h.fd;
    const tl2 = newSyncobj(fd, 0);
    h = .{ .handle = tl2, .flags = SY.FD_TO_HANDLE_IMPORT_SYNC_FILE | SY.FD_TO_HANDLE_TIMELINE, .fd = sf, .point = 5 };
    expect(ioctl(fd, R.SYNCOBJ_FD_TO_HANDLE, &h) == 0, 237);
    expect(query(fd, tl2) == 5, 237);
    _ = lib.close(@intCast(sf));
    // A point not there is `EINVAL` to export; a point without the sync
    // file's flag too.
    h = .{ .handle = tl, .flags = SY.HANDLE_TO_FD_EXPORT_SYNC_FILE | SY.HANDLE_TO_FD_TIMELINE, .point = 9 };
    expect(ioctl(fd, R.SYNCOBJ_HANDLE_TO_FD, &h) == lib.err(.INVAL), 238);
    h = .{ .handle = tl, .point = 1 };
    expect(ioctl(fd, R.SYNCOBJ_HANDLE_TO_FD, &h) == lib.err(.INVAL), 238);

    // The object itself as a descriptor, and back as a second handle on
    // it: reset through one, it has no fence through the other.
    h = .{ .handle = done };
    expect(ioctl(fd, R.SYNCOBJ_HANDLE_TO_FD, &h) == 0 and h.fd >= 0, 239);
    const objfd = h.fd;
    h = .{ .fd = objfd };
    expect(ioctl(fd, R.SYNCOBJ_FD_TO_HANDLE, &h) == 0 and h.handle != done, 240);
    const again = h.handle;
    var one = [_]u32{done};
    var arr: uapi.SyncobjArray = .{ .handles = @intFromPtr(&one), .count_handles = 1 };
    expect(ioctl(fd, R.SYNCOBJ_RESET, &arr) == 0, 241);
    expect(waitPoint(fd, again, 0, 0, 0) == lib.err(.INVAL), 241);
    expect(ioctl(fd, R.SYNCOBJ_SIGNAL, &arr) == 0, 242);
    expect(waitPoint(fd, again, 0, 0, 0) == 0, 242);
    arr.count_handles = 0;
    expect(ioctl(fd, R.SYNCOBJ_SIGNAL, &arr) == lib.err(.INVAL), 243);
    // A descriptor that is none is `EINVAL` to take in.
    h = .{ .fd = @intCast(fd) };
    expect(ioctl(fd, R.SYNCOBJ_FD_TO_HANDLE, &h) == lib.err(.INVAL), 243);
    _ = lib.close(@intCast(objfd));

    // A point moved to a binary object, a point signalled from here.
    var tr: uapi.SyncobjTransfer = .{ .src_handle = tl, .src_point = 2, .dst_handle = bin };
    expect(ioctl(fd, R.SYNCOBJ_TRANSFER, &tr) == 0, 244);
    expect(waitPoint(fd, bin, 0, 0, 0) == 0, 244);
    var p10: u64 = 10;
    var ht = [_]u32{tl};
    var ts: uapi.SyncobjTimelineArray = .{ .handles = @intFromPtr(&ht), .points = @intFromPtr(&p10), .count_handles = 1 };
    expect(ioctl(fd, R.SYNCOBJ_TIMELINE_SIGNAL, &ts) == 0 and query(fd, tl) == 10, 245);

    // An eventfd told of a point when it is reached.
    const efd = lib.syscall(Sys.eventfd2, 0, abi.O.NONBLOCK, 0);
    expect(!lib.isError(efd), 246);
    var ev: uapi.SyncobjEventfd = .{ .handle = tl, .point = 12, .fd = @intCast(efd) };
    expect(ioctl(fd, R.SYNCOBJ_EVENTFD, &ev) == 0, 247);
    var count: u64 = 0;
    expect(lib.syscall(Sys.read, efd, @intFromPtr(&count), 8) == lib.err(.AGAIN), 247);
    p10 = 12;
    expect(ioctl(fd, R.SYNCOBJ_TIMELINE_SIGNAL, &ts) == 0, 248);
    expect(pollIn(@intCast(efd), 2000), 248);
    expect(lib.syscall(Sys.read, efd, @intFromPtr(&count), 8) == 8 and count == 1, 248);
    ev.flags = 1 << 1;
    expect(ioctl(fd, R.SYNCOBJ_EVENTFD, &ev) == lib.err(.INVAL), 249);
    ev = .{ .handle = 999, .fd = @intCast(efd) };
    expect(ioctl(fd, R.SYNCOBJ_EVENTFD, &ev) == lib.err(.NOENT), 249);
    _ = lib.close(efd);

    // Gone with `DESTROY`, once.
    for ([_]u32{ done, bin, tl, tl2, again }) |handle| {
        var d: uapi.SyncobjDestroy = .{ .handle = handle };
        expect(ioctl(fd, R.SYNCOBJ_DESTROY, &d) == 0, 250);
        expect(ioctl(fd, R.SYNCOBJ_DESTROY, &d) == lib.err(.INVAL), 250);
    }
}
