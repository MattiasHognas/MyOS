//! `/test/drm_prime`: a dumb buffer as a `dma-buf` and back (PRIME), as
//! wlroots' DRM backend and its dumb allocator use them with the pixman
//! renderer: the allocator draws into buffers of a second file of the
//! card, authenticated by the master (`GET_MAGIC`, `AUTH_MAGIC`), and
//! hands each to the backend as a `dma-buf` (`PRIME_HANDLE_TO_FD`); the
//! backend, the master, takes it back as a handle of its own
//! (`PRIME_FD_TO_HANDLE`), makes a framebuffer of it and shows it.
//!
//! Checked: the capability; the descriptor's flags (`DRM_CLOEXEC`,
//! `DRM_RDWR`), its size by `lseek`, its mapping being the buffer's own
//! pages both ways, `DMA_BUF_IOCTL_SYNC`; the same handle again for a
//! file that has one, a new one for another; what the screen shows;
//! the buffer coming back from a `dma-buf` that outlived every handle on
//! it; the `dma-buf` passed over a Unix socket to another process, which
//! takes it in through a file of its own and sees and writes the same
//! pixels; the memory gone with the last handle, descriptor and mapping
//! on it; and what is refused (a flag unknown, a
//! handle or descriptor of nothing, a descriptor of a `memfd` or a
//! pipe, a mapping for writing of a `dma-buf` given read-only).
//!
//! What reached the screen and what is left is asked of the test kernel
//! (`tests/kernel/drm_cases.zig`), as `/test/drm` does; without it (run
//! by hand), those checks are left out. Exits with 0, or with the number
//! of the first failing check.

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
const Ask = enum(u64) { pixel = 0, showing = 1, counts = 2, panic_over = 3, size = 4, row_hash = 5, dmabufs = 11 };

fn screen(what: Ask, a: u64, b: u64) u64 {
    return lib.syscall6(SYS_SCREEN, @backingInt(what), a, b, 0, 0, 0);
}

fn ioctl(fd: u64, request: u32, arg: anytype) u64 {
    return lib.syscall(Sys.ioctl, fd, request, @intFromPtr(arg));
}

fn mmap(len: u64, prot: u64, flags: u64, fd: u64, off: u64) u64 {
    return lib.syscall6(Sys.mmap, 0, len, prot, flags, fd, off);
}

const PROT_READ = 1;
const PROT_RW = 3;
const MAP_SHARED = 1;
const F_GETFD = 1;
const F_GETFL = 3;
const SEEK_END = 2;
/// `DMA_BUF_IOCTL_SYNC` and its flags (`linux/dma-buf.h`).
const DMA_BUF_SYNC = 0x4008_6200;
const SYNC_READ: u64 = 1;
const SYNC_WRITE: u64 = 2;
const SYNC_END: u64 = 4;

fn pattern(x: u32, y: u32) u32 {
    return (x *% 3 +% y *% 5) & 0xFF | ((x ^ y) & 0xFF) << 8 | (y & 0xFF) << 16;
}

/// FNV-1a over a row of pixels, as the test kernel hashes the screen's.
fn rowHash(row: []const u32) u64 {
    var hash: u64 = 0xcbf29ce484222325;
    for (std.mem.sliceAsBytes(row)) |byte| {
        hash ^= byte;
        hash *%= 0x100000001b3;
    }
    return hash;
}

fn openCard() u64 {
    return lib.syscall(Sys.open, @intFromPtr("/dev/dri/card0"), abi.O.RDWR | abi.O.CLOEXEC, 0);
}

fn toFd(fd: u64, handle: u32, flags: u32) struct { rc: u64, fd: i32 } {
    var p: uapi.PrimeHandle = .{ .handle = handle, .flags = flags, .fd = -1 };
    const rc = ioctl(fd, R.PRIME_HANDLE_TO_FD, &p);
    return .{ .rc = rc, .fd = p.fd };
}

fn toHandle(fd: u64, dmabuf: i32) struct { rc: u64, handle: u32 } {
    var p: uapi.PrimeHandle = .{ .fd = dmabuf };
    const rc = ioctl(fd, R.PRIME_FD_TO_HANDLE, &p);
    return .{ .rc = rc, .handle = p.handle };
}

fn mapDumb(fd: u64, handle: u32, size: u64) ?[*]u32 {
    var m: uapi.MapDumb = .{ .handle = handle };
    if (ioctl(fd, R.MODE_MAP_DUMB, &m) != 0) return null;
    const addr = mmap(size, PROT_RW, MAP_SHARED, fd, m.offset);
    return if (lib.isError(addr)) null else @ptrFromInt(addr);
}

/// What goes with a `dma-buf` over the socket: the buffer's shape, and a
/// pixel the other process writes.
const Shape = extern struct { width: u32, height: u32, stride: u32, size: u32 };

/// A control buffer for one descriptor (`SCM_RIGHTS`).
const OneFd = extern struct {
    head: abi.CmsgHdr = .{ .len = @sizeOf(abi.CmsgHdr) + 4, .level = abi.SOL.SOCKET, .type = abi.SCM.RIGHTS },
    fd: i32 = -1,
    pad: [4]u8 = @splat(0),
};

fn sendFd(sock: u64, fd: i32, shape: *const Shape) bool {
    var control: OneFd = .{ .fd = fd };
    const one = [_]abi.IoVec{.{ .base = @intFromPtr(shape), .len = @sizeOf(Shape) }};
    const msg: abi.MsgHdr = .{ .iov = @intFromPtr(&one), .iov_len = 1, .control = @intFromPtr(&control), .control_len = @sizeOf(abi.CmsgHdr) + 4 };
    return lib.syscall(Sys.sendmsg, sock, @intFromPtr(&msg), 0) == @sizeOf(Shape);
}

fn recvFd(sock: u64, shape: *Shape) ?i32 {
    var control: OneFd = .{};
    const one = [_]abi.IoVec{.{ .base = @intFromPtr(shape), .len = @sizeOf(Shape) }};
    var msg: abi.MsgHdr = .{ .iov = @intFromPtr(&one), .iov_len = 1, .control = @intFromPtr(&control), .control_len = @sizeOf(OneFd) };
    if (lib.syscall(Sys.recvmsg, sock, @intFromPtr(&msg), 0) != @sizeOf(Shape) or control.fd < 0) return null;
    return control.fd;
}

/// The pixel the other process writes, and where.
const FROM_CHILD: u32 = 0x00654321;
const CHILD_AT = 6;

/// The other process: a `dma-buf` that came over the socket, taken in by
/// a file of its own of the card and seen through that file's mapping
/// and through the descriptor's; a pixel written for the first process
/// to see. Its checks are numbered from 100.
fn other(sock: u64) noreturn {
    var shape: Shape = undefined;
    const dmabuf = recvFd(sock, &shape) orelse lib.exit(100);
    const card = openCard();
    expect(!lib.isError(card), 101);
    expect(lib.syscall(Sys.lseek, @intCast(dmabuf), 0, SEEK_END) == shape.size, 102);
    const in = toHandle(card, dmabuf);
    expect(in.rc == 0 and in.handle != 0, 103);
    const pixels = mapDumb(card, in.handle, shape.size) orelse lib.exit(104);
    const w = shape.width;
    const h = shape.height;
    const s = shape.stride;
    expect(pixels[0] == pattern(0, 0) and pixels[7 * s + 9] == pattern(9, 7) and pixels[(h - 1) * s + w - 1] == pattern(w - 1, h - 1), 105);
    expect(pixels[5] == 0x123456, 106);
    const addr = mmap(shape.size, PROT_RW, MAP_SHARED, @intCast(dmabuf), 0);
    expect(!lib.isError(addr), 107);
    const view: [*]u32 = @ptrFromInt(addr);
    expect(view[(h - 1) * s + w - 1] == pattern(w - 1, h - 1), 108);
    pixels[CHILD_AT] = FROM_CHILD;
    expect(view[CHILD_AT] == FROM_CHILD, 109);
    expect(lib.syscall(Sys.write, sock, @intFromPtr("d"), 1) == 1, 110);
    lib.exit(0);
}

const Counts = struct { files: u64, gems: u64, fbs: u64 };

fn counts() Counts {
    const c = screen(.counts, 0, 0);
    return .{ .files = c & 0xFFFF, .gems = c >> 16 & 0xFFFF, .fbs = c >> 32 & 0xFFFF };
}

pub fn main() noreturn {
    // The other process, made before anything is open: what it has of
    // the buffer comes over the socket alone.
    var sv: [2]i32 = .{ -1, -1 };
    expect(lib.syscall6(Sys.socketpair, abi.AF.UNIX, abi.SOCK.STREAM | abi.SOCK.CLOEXEC, 0, @intFromPtr(&sv), 0, 0) == 0, 60);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(child), 61);
    if (child == 0) {
        _ = lib.close(@intCast(sv[0]));
        other(@intCast(sv[1]));
    }
    _ = lib.close(@intCast(sv[1]));
    const sock: u64 = @intCast(sv[0]);

    const checking_screen = !lib.isError(screen(.size, 0, 0));
    const base_dmabufs = if (checking_screen) screen(.dmabufs, 0, 0) else 0;
    // The master (the first file opened: the backend's, which seatd's
    // `SET_MASTER` makes it on Linux), and the allocator's file.
    const master = openCard();
    expect(!lib.isError(master), 1);
    const base = if (checking_screen) counts() else Counts{ .files = 0, .gems = 0, .fbs = 0 };
    var cap: uapi.GetCap = .{ .capability = uapi.CAP.PRIME };
    expect(ioctl(master, R.GET_CAP, &cap) == 0 and cap.value == uapi.PRIME_CAP.IMPORT | uapi.PRIME_CAP.EXPORT, 2);
    const alloc = openCard();
    expect(!lib.isError(alloc), 3);

    // The screen's size, mode and objects.
    var crtc_id: u32 = 0;
    var connector_id: u32 = 0;
    var encoder_id: u32 = 0;
    var res: uapi.CardRes = .{ .count_crtcs = 1, .count_connectors = 1, .count_encoders = 1, .crtc_id_ptr = @intFromPtr(&crtc_id), .connector_id_ptr = @intFromPtr(&connector_id), .encoder_id_ptr = @intFromPtr(&encoder_id) };
    expect(ioctl(master, R.MODE_GETRESOURCES, &res) == 0, 4);
    const w = res.min_width;
    const h = res.min_height;
    var mode: uapi.ModeInfo = .{};
    var con: uapi.GetConnector = .{ .connector_id = connector_id, .count_modes = 1, .modes_ptr = @intFromPtr(&mode) };
    expect(ioctl(master, R.MODE_GETCONNECTOR, &con) == 0 and mode.hdisplay == w, 5);

    // A buffer of the allocator's file, drawn on through its mapping.
    var cd: uapi.CreateDumb = .{ .width = w, .height = h, .bpp = 32 };
    expect(ioctl(alloc, R.MODE_CREATE_DUMB, &cd) == 0, 6);
    const pixels = mapDumb(alloc, cd.handle, cd.size) orelse lib.exit(7);
    const stride = cd.pitch / 4;
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) pixels[y * stride + x] = pattern(x, y);
    }

    // wlroots authenticates its second file through the master (the
    // file of a caller with `CAP_SYS_ADMIN`, as this one, is from the
    // start, as on Linux).
    var magic: uapi.Auth = .{};
    expect(ioctl(alloc, R.GET_MAGIC, &magic) == 0 and ioctl(master, R.AUTH_MAGIC, &magic) == 0, 9);

    // Out as a `dma-buf`, as the dumb allocator asks for it.
    const out = toFd(alloc, cd.handle, uapi.PRIME_FLAG.RDWR | uapi.PRIME_FLAG.CLOEXEC);
    expect(out.rc == 0 and out.fd >= 0, 10);
    const dmabuf: u64 = @intCast(out.fd);
    expect(lib.syscall(Sys.fcntl, dmabuf, F_GETFD, 0) == 1, 11); // FD_CLOEXEC
    expect(lib.syscall(Sys.fcntl, dmabuf, F_GETFL, 0) & 3 == abi.O.RDWR, 12);
    expect(lib.syscall(Sys.lseek, dmabuf, 0, SEEK_END) == cd.size, 13);
    // Its mapping is the buffer's own pages, both ways.
    const addr = mmap(cd.size, PROT_RW, MAP_SHARED, dmabuf, 0);
    expect(!lib.isError(addr), 14);
    const view: [*]u32 = @ptrFromInt(addr);
    expect(view[0] == pattern(0, 0) and view[7 * stride + 9] == pattern(9, 7) and view[(h - 1) * stride + w - 1] == pattern(w - 1, h - 1), 15);
    view[3] = 0x00ABCDEF;
    expect(pixels[3] == 0x00ABCDEF, 16);
    pixels[3] = pattern(3, 0);
    // Its one request: what the CPU does needs no syncing, but the flags
    // are held to Linux's rules.
    var sync: u64 = SYNC_READ | SYNC_WRITE;
    expect(ioctl(dmabuf, DMA_BUF_SYNC, &sync) == 0, 17);
    sync = SYNC_READ | SYNC_WRITE | SYNC_END;
    expect(ioctl(dmabuf, DMA_BUF_SYNC, &sync) == 0, 18);
    sync = SYNC_END;
    expect(ioctl(dmabuf, DMA_BUF_SYNC, &sync) == lib.err(.INVAL), 19);
    sync = 8 | SYNC_READ;
    expect(ioctl(dmabuf, DMA_BUF_SYNC, &sync) == lib.err(.INVAL), 20);
    expect(ioctl(dmabuf, abi.TIOC.TCGETS, &sync) == lib.err(.NOTTY), 21);

    // Back in: the same handle for the file that has one, a new one for
    // the master, made a framebuffer of and shown.
    const again = toHandle(alloc, out.fd);
    expect(again.rc == 0 and again.handle == cd.handle, 22);
    const in = toHandle(master, out.fd);
    expect(in.rc == 0 and in.handle != 0, 23);
    expect(toHandle(master, out.fd).handle == in.handle, 24);
    var fb: uapi.FbCmd2 = .{ .width = w, .height = h, .pixel_format = uapi.FORMAT.XRGB8888 };
    fb.handles[0] = in.handle;
    fb.pitches[0] = cd.pitch;
    expect(ioctl(master, R.MODE_ADDFB2, &fb) == 0 and fb.fb_id != 0, 25);
    var c: uapi.Crtc = .{ .crtc_id = crtc_id, .fb_id = fb.fb_id, .mode_valid = 1, .mode = mode, .set_connectors_ptr = @intFromPtr(&connector_id), .count_connectors = 1 };
    expect(ioctl(master, R.MODE_SETCRTC, &c) == 0, 26);
    if (checking_screen) {
        expect(screen(.showing, 0, 0) == 1, 27);
        expect(screen(.pixel, 0, 0) == pattern(0, 0) and screen(.pixel, w - 1, h - 1) == pattern(w - 1, h - 1) and screen(.pixel, w / 2, h / 3) == pattern(w / 2, h / 3), 28);
        // Every row of the screen, the buffer's.
        var row: u32 = 0;
        while (row < h) : (row += 1) expect(screen(.row_hash, row, 0) == rowHash(pixels[row * stride ..][0..w]), 29);
    }

    // What is refused.
    expect(toFd(alloc, cd.handle, 0x10).rc == lib.err(.INVAL), 30);
    expect(toFd(alloc, 999, 0).rc == lib.err(.NOENT), 31);
    expect(toHandle(master, -1).rc == lib.err(.BADF), 32);
    expect(toHandle(master, 900).rc == lib.err(.BADF), 33);
    const memfd = lib.syscall(Sys.memfd_create, @intFromPtr("not a dma-buf"), 0, 0);
    expect(!lib.isError(memfd), 34);
    expect(toHandle(master, @intCast(memfd)).rc == lib.err(.INVAL), 35);
    var p: [2]i32 = .{ -1, -1 };
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&p), 0, 0) == 0, 36);
    expect(toHandle(master, p[0]).rc == lib.err(.INVAL), 37);
    expect(toHandle(master, @intCast(master)).rc == lib.err(.INVAL), 38);
    // A `dma-buf` given without `DRM_RDWR` is read-only: it maps for
    // reading, and not shared for writing.
    const ro = toFd(alloc, cd.handle, 0);
    expect(ro.rc == 0 and lib.syscall(Sys.fcntl, @intCast(ro.fd), F_GETFD, 0) == 0, 39);
    expect(lib.syscall(Sys.fcntl, @intCast(ro.fd), F_GETFL, 0) & 3 == abi.O.RDONLY, 40);
    const ro_map = mmap(4096, PROT_READ, MAP_SHARED, @intCast(ro.fd), 0);
    expect(!lib.isError(ro_map), 41);
    expect(mmap(4096, PROT_RW, MAP_SHARED, @intCast(ro.fd), 0) == lib.err(.ACCES), 42);

    // Every handle on the buffer closed: the `dma-buf` keeps its memory,
    // and taken back it is a buffer again, with the same pixels.
    var rm: uapi.RmFb = .{ .fb_id = fb.fb_id };
    expect(ioctl(master, R.MODE_RMFB, &rm) == 0, 43);
    expect(ioctl(alloc, R.MODE_DESTROY_DUMB, &uapi.DestroyDumb{ .handle = cd.handle }) == 0, 44);
    expect(ioctl(master, R.GEM_CLOSE, &uapi.GemClose{ .handle = in.handle }) == 0, 45);
    if (checking_screen) expect(counts().gems == base.gems, 46);
    const back = toHandle(master, out.fd);
    expect(back.rc == 0 and back.handle != 0, 47);
    if (checking_screen) expect(counts().gems == base.gems + 1, 48);
    const back_pixels = mapDumb(master, back.handle, cd.size) orelse lib.exit(49);
    expect(back_pixels[0] == pattern(0, 0) and back_pixels[(h - 1) * stride + w - 1] == pattern(w - 1, h - 1), 50);
    back_pixels[5] = 0x123456;
    expect(view[5] == 0x123456, 51);

    // To another process over a Unix socket: it takes the buffer in
    // through a file of its own and sees the same pixels, and what it
    // writes is seen here, through the handle and the descriptor.
    const shape: Shape = .{ .width = w, .height = h, .stride = stride, .size = @intCast(cd.size) };
    expect(sendFd(sock, out.fd, &shape), 62);
    var done: [1]u8 = undefined;
    const got = lib.read(sock, &done);
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    const code: u64 = if (status & 0x7f == 0) @intCast((status >> 8) & 0xff) else 99;
    if (code != 0) lib.exit(code);
    expect(got == 1, 63);
    expect(back_pixels[CHILD_AT] == FROM_CHILD and view[CHILD_AT] == FROM_CHILD, 64);

    // Every handle closed, the memory is held by the descriptors and
    // mappings alone; with the last of those it is gone.
    expect(ioctl(master, R.GEM_CLOSE, &uapi.GemClose{ .handle = back.handle }) == 0, 65);
    if (checking_screen) expect(counts().gems == base.gems, 66);
    if (checking_screen) expect(counts().files == base.files + 1, 75);
    if (checking_screen) expect(screen(.dmabufs, 0, 0) == base_dmabufs + 1, 67);
    expect(lib.syscall(Sys.munmap, @intFromPtr(back_pixels), cd.size, 0) == 0, 68);
    expect(lib.syscall(Sys.munmap, @intFromPtr(pixels), cd.size, 0) == 0, 69);
    expect(lib.syscall(Sys.munmap, ro_map, 4096, 0) == 0, 70);
    expect(lib.close(@intCast(ro.fd)) == 0 and lib.close(dmabuf) == 0, 71);
    if (checking_screen) expect(screen(.dmabufs, 0, 0) == base_dmabufs + 1, 72);
    // The last: the descriptor's mapping.
    expect(lib.syscall(Sys.munmap, addr, cd.size, 0) == 0, 73);
    if (checking_screen) expect(screen(.dmabufs, 0, 0) == base_dmabufs, 74);

    // What is left goes with the process (`/test/drm_prime`'s case
    // checks that nothing is).
    lib.exit(0);
}
