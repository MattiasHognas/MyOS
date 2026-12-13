//! The display through Linux's DRM uAPI: `/dev/dri/card0`, a mode-setting
//! device whose one output is the firmware's framebuffer, as Linux's
//! `simpledrm` makes one of it. What a compositor's DRM backend and
//! libdrm's `modetest` call is here: the device's objects (one plane,
//! one CRTC, one encoder, one connector with one mode: the screen's),
//! their properties, dumb buffers mapped into programs, framebuffers made
//! of them, the legacy mode set (`SETCRTC`), page flips with their events
//! read from the descriptor, `DIRTYFB`, and DRM master. The rules of each
//! call are in `kms.zig`, the structures in `uapi.zig`.
//!
//! ## How the screen is shown
//!
//! As `simpledrm`'s, a framebuffer is never scanned out by the screen
//! itself: a dumb buffer is memory (a memory object, `memfd.zig`), and
//! what is shown is copied from it into the firmware's framebuffer when
//! the CRTC is set, at a page flip and at `DIRTYFB`. So no program ever
//! maps the firmware's framebuffer: the kernel's mapping of it, in the
//! direct map, write-combining (`vmm.framebuffer`), is its only one, and
//! a dumb buffer's pages are write-back in the program's mapping as in
//! the direct map. A page never has two memory types.
//!
//! ## The console and DRM share the screen
//!
//! The screen is DRM's while a file is master and the CRTC is set (has a
//! mode and a framebuffer); otherwise it is the console's. When DRM takes
//! it, the console stops drawing and keeps the characters of its cells
//! (`console.leaveScreen`); when DRM gives it back (the master drops
//! master or is closed, or the CRTC is turned off), the console draws
//! them all again (`console.returnToScreen`). A panic or a kernel fault
//! takes the screen from whoever has it (`console.takeForPanic`, from
//! `seizeConsole`) and draws its report over what was shown.
//!
//! ## Who holds what
//!
//! A buffer (`Gem`) is held by each handle on it and each framebuffer
//! made of it; its memory object by the buffer and by every mapping of
//! it, so a mapping outlives the handle. A framebuffer is its file's and
//! goes when the file closes (`RMFB` too), turning the CRTC off if it was
//! shown. Closing the file also gives up its handles and, if it was
//! master, master. Everything here is under one mutex (`lock`), but each
//! file's events, which have a spinlock of their own so that a read may
//! wait for them.

const std = @import("std");
const root = @import("root");

const abi = @import("abi");
const E = abi.E;
const uapi = @import("uapi.zig");
const kms = @import("kms.zig");
const heap = @import("../heap.zig");
const memfd = @import("../memfd.zig");
const Mutex = @import("../sync/mutex.zig").Mutex;
const SpinLock = @import("../sync/spinlock.zig").SpinLock;
const readiness = @import("../readiness.zig");
const io = @import("../io.zig");
const thread = @import("../thread.zig");
const uaccess = @import("../uaccess.zig");
const clock = @import("../clock.zig");
const console = @import("../console.zig");
const kcred = @import("../cred.zig");
const user_memory = @import("../user_memory.zig");
const limine = @import("../../boot/limine.zig");

const log = std.log.scoped(.drm);

/// Linux's major for DRM's nodes; the primary node of card `n` is minor `n`.
pub const MAJOR = 226;

/// Where the offsets `MAP_DUMB` gives begin: past 4 GiB, as Linux's
/// (`DRM_FILE_PAGE_OFFSET_START`).
const OFFSET_START: u64 = 1 << 32;

/// A dumb buffer.
pub const Gem = struct {
    /// Its handles and framebuffers. Under `lock`.
    refs: u32 = 1,
    /// Its memory, held once by the buffer.
    mem: *memfd.Object,
    size: u64,
    /// What `MAP_DUMB` gives for it: the offset `mmap` maps it at.
    offset: u64,
};

const Handle = struct { id: u32, gem: *Gem };

/// A framebuffer: a buffer seen as pixels.
const Fb = struct {
    id: u32,
    owner: *File,
    gem: *Gem,
    width: u32,
    height: u32,
    pitch: u32,
    offset: u32,
    format: u32,
};

/// What an open file of the device has of its own.
pub const File = struct {
    opener: kms.Opener,
    caps: kms.ClientCaps = .{},
    /// Its handles, by number. Under `lock`.
    handles: std.ArrayListUnmanaged(Handle) = .empty,
    /// The number `GET_MAGIC` gave it, 0 for none; `magic_pending` until
    /// a master has authenticated it by that number. Under `lock`.
    magic: u32 = 0,
    magic_pending: bool = false,
    /// Its events, and the reads waiting for one.
    ev_lock: SpinLock = .{ .rank = .condition },
    events: kms.Events = .{},
    readers: io.Queue = .{},
    /// Moves on with each event: an edge for `epoll`.
    version: u64 = 0,
    source: readiness.Source = .{},
};

// The device. There is one, made at boot from the firmware's
// framebuffer (`init`).

var present = false;
var screen: kms.Screen = .{ .width = 0, .height = 0 };
var pixels: [*]u8 = undefined;
var screen_pitch: usize = 0;

var lock: Mutex = .{};
var master: kms.Master = .{};
var files: std.ArrayListUnmanaged(*File) = .empty;
var gems: std.ArrayListUnmanaged(*Gem) = .empty;
/// The framebuffers, newest first (Linux's lists them so).
var fbs: std.ArrayListUnmanaged(*Fb) = .empty;
var next_offset: u64 = OFFSET_START;

/// What the CRTC shows: a framebuffer from (`x`, `y`) in `mode`, or
/// nothing (`fb` null). The plane, encoder and connector follow it.
var crtc: struct {
    fb: ?*Fb = null,
    x: u32 = 0,
    y: u32 = 0,
    mode: uapi.ModeInfo = .{},
} = .{};
/// The connector's `DPMS`: anything but on blanks the screen.
var dpms: u64 = uapi.DPMS.OFF;
/// Whether DRM has the screen now (the console has left it).
var showing = false;

/// Make the device of the firmware's framebuffer `f` (a 32-bit
/// `XRGB8888` one: what QEMU and firmware give; another is no device).
/// At boot, after the framebuffer is mapped.
pub fn init(f: *const limine.Framebuffer) void {
    if (f.bpp != 32 or f.red_mask_shift != 16 or f.green_mask_shift != 8 or f.blue_mask_shift != 0 or f.red_mask_size != 8 or f.green_mask_size != 8 or f.blue_mask_size != 8) {
        log.info("the framebuffer is not XRGB8888: no DRM device", .{});
        return;
    }
    if (f.width == 0 or f.height == 0 or f.width > std.math.maxInt(u16) or f.height > std.math.maxInt(u16)) return;
    screen = .{ .width = @intCast(f.width), .height = @intCast(f.height) };
    pixels = @ptrCast(f.address);
    screen_pitch = f.pitch;
    present = true;
}

/// Whether there is a device (its node, its `/sys/class/drm` entries).
pub fn isPresent() bool {
    return present;
}

/// The screen's size, for `/sys/class/drm`.
pub fn screenSize() kms.Screen {
    return screen;
}

/// The connector's DPMS state's name, for `/sys/class/drm`.
pub fn dpmsName() []const u8 {
    lock.lock();
    defer lock.unlock();
    return if (dpms == uapi.DPMS.ON) "On" else "Off";
}

/// Whether the CRTC shows anything, for `/sys/class/drm`'s `enabled`.
pub fn enabled() bool {
    lock.lock();
    defer lock.unlock();
    return crtc.fb != null;
}

/// The text of a file of `/sys/class/drm` (`procfs.sys_tree`'s
/// argument): DRM's version, the card's device number and its `uevent`,
/// and its connector's state, as Linux's sysfs has them.
pub fn sysText(which: u8) error{OutOfMemory}![]u8 {
    const a = heap.allocator;
    return switch (which) {
        0 => a.dupe(u8, "drm 1.1.0 20060810\n"),
        1 => std.fmt.allocPrint(a, "{d}:0\n", .{MAJOR}),
        2 => std.fmt.allocPrint(a, "MAJOR={d}\nMINOR=0\nDEVNAME=dri/card0\nDEVTYPE=drm_minor\n", .{MAJOR}),
        3 => a.dupe(u8, if (present) "connected\n" else "disconnected\n"),
        4 => a.dupe(u8, if (enabled()) "enabled\n" else "disabled\n"),
        5 => std.fmt.allocPrint(a, "{s}\n", .{dpmsName()}),
        6 => if (present) std.fmt.allocPrint(a, "{d}x{d}\n", .{ screen.width, screen.height }) else a.dupe(u8, ""),
        else => a.dupe(u8, ""),
    };
}

pub const OpenError = error{ NoDevice, OutOfMemory };

/// A new open file of the node of minor `minor`: master if none is.
pub fn open(minor: u32) OpenError!*File {
    if (!present or minor != 0) return error.NoDevice;
    const t = thread.current();
    const f = try heap.allocator.create(File);
    f.* = .{ .opener = .{ .id = @intFromPtr(f), .pid = if (t.process) |p| p.pid else 0 } };
    lock.lock();
    defer lock.unlock();
    files.append(heap.allocator, f) catch {
        heap.allocator.destroy(f);
        return error.OutOfMemory;
    };
    master.opened(&f.opener, kcred.capable(&t.cred, .sys_admin));
    return f;
}

/// The last descriptor of `f` is gone: its framebuffers (the CRTC turned
/// off if it showed one), handles and events go, and master with it.
pub fn close(f: *File) void {
    lock.lock();
    var i: usize = 0;
    while (i < fbs.items.len) {
        if (fbs.items[i].owner == f) removeFb(i) else i += 1;
    }
    for (f.handles.items) |h| putGem(h.gem);
    f.handles.deinit(heap.allocator);
    _ = master.closed(&f.opener);
    if (std.mem.indexOfScalar(*File, files.items, f)) |at| _ = files.orderedRemove(at);
    updateScreen();
    lock.unlock();
    f.source.retire(freeFile);
}

fn freeFile(s: *readiness.Source) void {
    const f: *File = @fieldParentPtr("source", s);
    heap.allocator.destroy(f);
}

/// How many files, buffers and framebuffers there are (tests: none are
/// left once their programs have ended).
pub const Counts = struct { files: usize, gems: usize, fbs: usize };

pub fn counts() Counts {
    lock.lock();
    defer lock.unlock();
    return .{ .files = files.items.len, .gems = gems.items.len, .fbs = fbs.items.len };
}

/// Whether DRM has the screen.
pub fn isShowing() bool {
    return @atomicLoad(bool, &showing, .acquire);
}

/// The pixel at (`x`, `y`) of the screen (tests). Slow: the
/// framebuffer is write-combining.
pub fn pixelAt(x: u32, y: u32) u32 {
    if (!present or x >= screen.width or y >= screen.height) return 0;
    const p: *const volatile u32 = @ptrCast(@alignCast(pixels + y * screen_pitch + @as(usize, x) * 4));
    return p.*;
}

/// Show again what DRM shows (tests, after drawing over it as a panic
/// does).
pub fn redraw() void {
    lock.lock();
    defer lock.unlock();
    if (!showing) return;
    {
        const held = root.lockConsole();
        defer root.unlockConsole(held);
        console.leaveScreen();
    }
    scanout(0, 0, screen.width, screen.height);
}

// The screen.

/// Whether DRM should have the screen: a master, and a CRTC that shows
/// a framebuffer.
fn wantsScreen() bool {
    return master.holder != null and crtc.fb != null;
}

/// Give the screen to DRM or to the console as `wantsScreen` says, and
/// show what DRM shows if it has it. Under `lock`.
fn updateScreen() void {
    const want = wantsScreen();
    if (want != showing) {
        const held = root.lockConsole();
        defer root.unlockConsole(held);
        if (want) console.leaveScreen() else console.returnToScreen();
        @atomicStore(bool, &showing, want, .release);
    }
    if (want) scanout(0, 0, screen.width, screen.height);
}

/// Copy the part `[x0, x1) x [y0, y1)` of the screen from what the CRTC
/// shows (black where DPMS is not on), if DRM has the screen. Under
/// `lock`.
fn scanout(x0: u32, y0: u32, x1: u32, y1: u32) void {
    if (!showing or x0 >= x1 or y0 >= y1) return;
    const fb = crtc.fb orelse return;
    const node = memfd.node(fb.gem.mem);
    const len = @as(usize, x1 - x0) * 4;
    var y = y0;
    while (y < y1) : (y += 1) {
        const dst = (pixels + y * screen_pitch + @as(usize, x0) * 4)[0..len];
        if (dpms != uapi.DPMS.ON) {
            @memset(dst, 0);
            continue;
        }
        const src = @as(u64, fb.offset) + @as(u64, crtc.y + y) * fb.pitch + @as(u64, crtc.x + x0) * 4;
        _ = memfd.ops.read(&node, src, dst);
    }
    // Out of the CPU's write-combining buffers, onto the screen.
    asm volatile ("sfence" ::: .{ .memory = true });
}

// Objects.

fn gemOf(f: *const File, handle: u32) ?*Gem {
    for (f.handles.items) |h| {
        if (h.id == handle) return h.gem;
    }
    return null;
}

/// A new handle of `f` on `g`, which takes a reference of its own.
fn addHandle(f: *File, g: *Gem) error{OutOfMemory}!u32 {
    // The lowest number free, as Linux's handles are given.
    var id: u32 = 1;
    while (gemOf(f, id) != null) id += 1;
    try f.handles.append(heap.allocator, .{ .id = id, .gem = g });
    g.refs += 1;
    return id;
}

/// `GEM_CLOSE`, `DESTROY_DUMB`: the handle goes (`EINVAL` for none).
fn deleteHandle(f: *File, handle: u32) ?E {
    for (f.handles.items, 0..) |h, i| {
        if (h.id != handle) continue;
        _ = f.handles.orderedRemove(i);
        putGem(h.gem);
        return null;
    }
    return .INVAL;
}

fn putGem(g: *Gem) void {
    g.refs -= 1;
    if (g.refs != 0) return;
    if (std.mem.indexOfScalar(*Gem, gems.items, g)) |at| _ = gems.orderedRemove(at);
    memfd.release(g.mem);
    heap.allocator.destroy(g);
}

fn fbById(id: u32) ?*Fb {
    for (fbs.items) |fb| {
        if (fb.id == id) return fb;
    }
    return null;
}

/// The framebuffer at `at` taken away (`RMFB`, its file closed): the
/// CRTC turned off if it shows it.
fn removeFb(at: usize) void {
    const fb = fbs.orderedRemove(at);
    if (crtc.fb == fb) disableCrtc();
    putGem(fb.gem);
    heap.allocator.destroy(fb);
}

fn disableCrtc() void {
    crtc.fb = null;
    crtc.x = 0;
    crtc.y = 0;
    crtc.mode = .{};
    dpms = uapi.DPMS.OFF;
}

/// The type of the object numbered `id`, or null for none.
fn typeOf(id: u32) ?u32 {
    if (kms.fixedType(id)) |t| return t;
    return if (fbById(id) != null) uapi.OBJECT.FB else null;
}

fn findCrtc(id: u32) bool {
    return id == kms.ID.CRTC;
}

/// The value of property `prop` of object `obj`.
fn propValue(obj: u32, prop: u32) u64 {
    return switch (obj) {
        kms.ID.CONNECTOR => if (prop == kms.ID.PROP_DPMS) dpms else 0,
        kms.ID.PLANE => switch (prop) {
            kms.ID.PROP_TYPE => uapi.PLANE_TYPE.PRIMARY,
            kms.ID.PROP_IN_FORMATS => kms.ID.BLOB_IN_FORMATS,
            else => 0,
        },
        else => 0,
    };
}

// The calls.

fn err(e: E) u64 {
    return abi.err(e);
}

/// `ioctl` on a descriptor of the device: Linux's `drm_ioctl`. The
/// structure is copied in as far as both the caller's request and the
/// device's own say so, zeroes after it; the call is checked against
/// who may make it; and the structure is copied back out whatever the
/// call answered.
pub fn ioctl(f: *File, request_arg: u64, arg: u64) u64 {
    const request: u32 = @truncate(request_arg); // `cmd` is an `unsigned int`
    const nr = uapi.nrOf(request);
    const what = kms.need(nr) orelse return err(.INVAL);
    const sz = kms.sizes(request, kms.ownRequest(nr).?);
    var small: [16]u64 = undefined;
    var big: []u64 = &.{};
    defer if (big.len != 0) heap.allocator.free(big);
    const words = (sz.kernel + 7) / 8;
    const k: []u8 = if (words <= small.len) std.mem.sliceAsBytes(small[0..words]) else blk: {
        big = heap.allocator.alloc(u64, words) catch return err(.NOMEM);
        break :blk std.mem.sliceAsBytes(big);
    };
    @memset(k, 0);
    uaccess.copyFromUser(k[0..sz.in], arg) catch return err(.FAULT);
    var result: u64 = 0;
    {
        lock.lock();
        defer lock.unlock();
        if (kms.permit(what, master.isMaster(&f.opener), f.opener.authenticated)) |e| {
            result = err(e);
        } else if (call(f, nr, k.ptr)) |e| result = err(e);
    }
    uaccess.copyToUser(arg, k[0..sz.out]) catch return err(.FAULT);
    return result;
}

fn as(comptime T: type, k: [*]u8) *T {
    return @ptrCast(@alignCast(k));
}

fn put(comptime T: type, ptr: u64, index: usize, value: T) ?E {
    uaccess.copyToUser(ptr + index * @sizeOf(T), std.mem.asBytes(&value)) catch return .FAULT;
    return null;
}

/// The call numbered `nr`, on the structure `k`. Under `lock`.
fn call(f: *File, nr: u8, k: [*]u8) ?E {
    const R = uapi.IOCTL;
    const n = uapi.nrOf;
    return switch (nr) {
        n(R.VERSION) => version(as(uapi.Version, k)),
        n(R.GET_UNIQUE) => unique(as(uapi.Unique, k)),
        n(R.GET_MAGIC) => getMagic(f, as(uapi.Auth, k)),
        n(R.AUTH_MAGIC) => authMagic(as(uapi.Auth, k).magic),
        n(R.GET_CAP) => blk: {
            const v = as(uapi.GetCap, k);
            v.value = kms.capability(v.capability) orelse break :blk .INVAL;
            break :blk null;
        },
        n(R.SET_CLIENT_CAP) => blk: {
            const v = as(uapi.SetClientCap, k);
            break :blk f.caps.set(v.capability, v.value);
        },
        n(R.SET_VERSION) => kms.setVersion(as(uapi.SetVersion, k)),
        n(R.SET_MASTER), n(R.DROP_MASTER) => blk: {
            const t = thread.current();
            const pid = if (t.process) |p| p.pid else 0;
            const cap = kcred.capable(&t.cred, .sys_admin);
            const e = if (nr == n(R.SET_MASTER)) master.set(&f.opener, pid, cap) else master.drop(&f.opener, pid, cap);
            if (e == null) updateScreen();
            break :blk e;
        },
        n(R.GEM_CLOSE) => deleteHandle(f, as(uapi.GemClose, k).handle),
        // No `dma-buf` yet: what Linux 6.1 says for a driver without it.
        n(R.PRIME_HANDLE_TO_FD), n(R.PRIME_FD_TO_HANDLE) => .NOSYS,
        // No vertical blank to wait for (`simpledrm` has none).
        n(R.WAIT_VBLANK) => .OPNOTSUPP,
        n(R.MODE_GETRESOURCES) => resources(f, as(uapi.CardRes, k)),
        n(R.MODE_GETCRTC) => getCrtc(f, as(uapi.Crtc, k)),
        n(R.MODE_SETCRTC) => setCrtc(f, as(uapi.Crtc, k)),
        n(R.MODE_CURSOR) => cursor(as(uapi.Cursor, k).flags, as(uapi.Cursor, k).crtc_id),
        n(R.MODE_CURSOR2) => cursor(as(uapi.Cursor2, k).flags, as(uapi.Cursor2, k).crtc_id),
        n(R.MODE_GETGAMMA) => blk: {
            const v = as(uapi.CrtcLut, k);
            if (!findCrtc(v.crtc_id)) break :blk .NOENT;
            break :blk if (v.gamma_size != 0) .INVAL else null;
        },
        n(R.MODE_SETGAMMA) => if (!findCrtc(as(uapi.CrtcLut, k).crtc_id)) .NOENT else .NOSYS,
        n(R.MODE_GETENCODER) => blk: {
            const v = as(uapi.GetEncoder, k);
            if (v.encoder_id != kms.ID.ENCODER) break :blk .NOENT;
            v.crtc_id = if (crtc.fb != null) kms.ID.CRTC else 0;
            v.encoder_type = uapi.ENCODER_NONE;
            v.possible_crtcs = 1;
            v.possible_clones = 1;
            break :blk null;
        },
        n(R.MODE_GETCONNECTOR) => getConnector(f, as(uapi.GetConnector, k)),
        n(R.MODE_GETPROPERTY) => getProperty(as(uapi.GetProperty, k)),
        n(R.MODE_SETPROPERTY) => blk: {
            const v = as(uapi.ConnectorSetProperty, k);
            break :blk setProperty(v.connector_id, uapi.OBJECT.CONNECTOR, v.prop_id, v.value);
        },
        n(R.MODE_OBJ_SETPROPERTY) => blk: {
            const v = as(uapi.ObjSetProperty, k);
            break :blk setProperty(v.obj_id, v.obj_type, v.prop_id, v.value);
        },
        n(R.MODE_OBJ_GETPROPERTIES) => blk: {
            const v = as(uapi.ObjGetProperties, k);
            const t = typeOf(v.obj_id) orelse break :blk .NOENT;
            if (!kms.typeMatches(v.obj_type, t)) break :blk .NOENT;
            break :blk properties(t, v.obj_id, v.props_ptr, v.prop_values_ptr, &v.count_props);
        },
        n(R.MODE_GETPROPBLOB) => blk: {
            const v = as(uapi.GetBlob, k);
            if (v.blob_id != kms.ID.BLOB_IN_FORMATS) break :blk .NOENT;
            const blob = &kms.in_formats_blob;
            if (v.length == blob.len) uaccess.copyToUser(v.data, blob) catch break :blk .FAULT;
            v.length = blob.len;
            break :blk null;
        },
        n(R.MODE_GETFB) => getFb(f, as(uapi.FbCmd, k)),
        n(R.MODE_ADDFB) => blk: {
            const v = as(uapi.FbCmd, k);
            var cmd: uapi.FbCmd2 = .{ .width = v.width, .height = v.height, .pixel_format = kms.legacyFormat(v.bpp, v.depth) orelse break :blk .INVAL };
            cmd.pitches[0] = v.pitch;
            cmd.handles[0] = v.handle;
            if (addFb(f, &cmd)) |e| break :blk e;
            v.fb_id = cmd.fb_id;
            break :blk null;
        },
        n(R.MODE_ADDFB2) => addFb(f, as(uapi.FbCmd2, k)),
        n(R.MODE_RMFB) => blk: {
            const id = as(uapi.RmFb, k).fb_id;
            for (fbs.items, 0..) |fb, i| {
                if (fb.id != id) continue;
                if (fb.owner != f) break :blk .NOENT; // only its own file's
                removeFb(i);
                updateScreen();
                break :blk null;
            }
            break :blk .NOENT;
        },
        n(R.MODE_PAGE_FLIP) => pageFlip(f, as(uapi.CrtcPageFlip, k)),
        n(R.MODE_DIRTYFB) => dirtyFb(as(uapi.FbDirtyCmd, k)),
        n(R.MODE_CREATE_DUMB) => createDumb(f, as(uapi.CreateDumb, k)),
        n(R.MODE_MAP_DUMB) => blk: {
            const v = as(uapi.MapDumb, k);
            const g = gemOf(f, v.handle) orelse break :blk .NOENT;
            v.offset = g.offset;
            break :blk null;
        },
        n(R.MODE_DESTROY_DUMB) => deleteHandle(f, as(uapi.DestroyDumb, k).handle),
        n(R.MODE_GETPLANERESOURCES) => blk: {
            const v = as(uapi.GetPlaneRes, k);
            // Only overlay planes for a file that has not asked for the
            // others: this device has none.
            const count: u32 = if (f.caps.universal_planes) 1 else 0;
            if (count != 0 and v.count_planes >= 1) if (put(u32, v.plane_id_ptr, 0, kms.ID.PLANE)) |e| break :blk e;
            v.count_planes = count;
            break :blk null;
        },
        n(R.MODE_GETPLANE) => blk: {
            const v = as(uapi.GetPlane, k);
            if (v.plane_id != kms.ID.PLANE) break :blk .NOENT;
            v.crtc_id = if (crtc.fb != null) kms.ID.CRTC else 0;
            v.fb_id = if (crtc.fb) |fb| fb.id else 0;
            v.possible_crtcs = 1;
            v.gamma_size = 0;
            if (v.count_format_types >= kms.plane_formats.len) {
                uaccess.copyToUser(v.format_type_ptr, std.mem.sliceAsBytes(&kms.plane_formats)) catch break :blk .FAULT;
            }
            v.count_format_types = kms.plane_formats.len;
            break :blk null;
        },
        n(R.MODE_SETPLANE) => setPlane(as(uapi.SetPlane, k)),
        else => .INVAL,
    };
}

fn copyField(text: []const u8, len: *u64, ptr: u64) ?E {
    const n = kms.fieldCopy(text.len, len.*);
    len.* = text.len;
    if (n != 0 and ptr != 0) uaccess.copyToUser(ptr, text[0..n]) catch return .FAULT;
    return null;
}

fn version(v: *uapi.Version) ?E {
    v.version_major = kms.DRIVER_MAJOR;
    v.version_minor = kms.DRIVER_MINOR;
    v.version_patchlevel = 0;
    if (copyField(kms.DRIVER_NAME, &v.name_len, v.name)) |e| return e;
    if (copyField(kms.DRIVER_DATE, &v.date_len, v.date)) |e| return e;
    return copyField(kms.DRIVER_DESC, &v.desc_len, v.desc);
}

fn unique(v: *uapi.Unique) ?E {
    if (v.unique_len >= kms.UNIQUE.len) uaccess.copyToUser(v.unique, kms.UNIQUE) catch return .FAULT;
    v.unique_len = kms.UNIQUE.len;
    return null;
}

/// `GET_MAGIC`: a number for the file, the lowest free, the same one
/// each time it asks.
fn getMagic(f: *File, v: *uapi.Auth) ?E {
    if (f.magic == 0) {
        var m: u32 = 1;
        while (true) : (m += 1) {
            const clash = for (files.items) |o| {
                if (o.magic == m) break true;
            } else false;
            if (!clash) break;
        }
        f.magic = m;
        f.magic_pending = true;
    }
    v.magic = f.magic;
    return null;
}

/// `AUTH_MAGIC`: the file that was given `magic`, authenticated, once
/// (`EINVAL` for none).
fn authMagic(magic: u32) ?E {
    if (magic == 0) return .INVAL;
    for (files.items) |o| {
        if (o.magic != magic or !o.magic_pending) continue;
        o.magic_pending = false;
        o.opener.authenticated = true;
        return null;
    }
    return .INVAL;
}

fn resources(f: *File, v: *uapi.CardRes) ?E {
    var count: u32 = 0;
    for (fbs.items) |fb| {
        if (fb.owner != f) continue; // its own only
        if (count < v.count_fbs) if (put(u32, v.fb_id_ptr, count, fb.id)) |e| return e;
        count += 1;
    }
    v.count_fbs = count;
    v.min_width = kms.minWidth(screen);
    v.max_width = kms.maxWidth(screen);
    v.min_height = kms.minHeight(screen);
    v.max_height = kms.maxHeight(screen);
    if (v.count_crtcs >= 1) if (put(u32, v.crtc_id_ptr, 0, kms.ID.CRTC)) |e| return e;
    v.count_crtcs = 1;
    if (v.count_encoders >= 1) if (put(u32, v.encoder_id_ptr, 0, kms.ID.ENCODER)) |e| return e;
    v.count_encoders = 1;
    if (v.count_connectors >= 1) if (put(u32, v.connector_id_ptr, 0, kms.ID.CONNECTOR)) |e| return e;
    v.count_connectors = 1;
    return null;
}

fn getCrtc(f: *File, v: *uapi.Crtc) ?E {
    if (!findCrtc(v.crtc_id)) return .NOENT;
    v.gamma_size = 0;
    v.fb_id = if (crtc.fb) |fb| fb.id else 0;
    v.x = crtc.x;
    v.y = crtc.y;
    if (crtc.fb != null) {
        v.mode = crtc.mode;
        v.mode_valid = 1;
    } else v.mode_valid = 0;
    if (!f.caps.aspect_ratio) v.mode.flags &= ~uapi.MODE_FLAG.PIC_AR_MASK;
    return null;
}

/// `SETCRTC` (`drm_mode_setcrtc`): show a framebuffer in a mode on the
/// connector, or turn the CRTC off.
fn setCrtc(f: *File, v: *uapi.Crtc) ?E {
    if (v.x & 0xffff0000 != 0 or v.y & 0xffff0000 != 0) return .RANGE;
    if (!findCrtc(v.crtc_id)) return .NOENT;
    var fb: ?*Fb = null;
    const on = v.mode_valid != 0;
    if (on) {
        // `-1`: the framebuffer it shows now.
        fb = if (v.fb_id == std.math.maxInt(u32)) (crtc.fb orelse return .INVAL) else (fbById(v.fb_id) orelse return .NOENT);
        if (kms.checkMode(&v.mode, screen, f.caps.aspect_ratio)) |e| return e;
        if (kms.checkViewport(&v.mode, v.x, v.y, fb.?.width, fb.?.height)) |e| return e;
    }
    if (v.count_connectors == 0 and on) return .INVAL;
    if (v.count_connectors > 0 and !on) return .INVAL;
    if (v.count_connectors > 1) return .INVAL; // more than the device has
    if (v.count_connectors == 1) {
        var id: u32 = 0;
        uaccess.copyFromUser(std.mem.asBytes(&id), v.set_connectors_ptr) catch return .FAULT;
        if (id != kms.ID.CONNECTOR) return .NOENT;
    }
    if (on) {
        crtc.fb = fb;
        crtc.x = v.x;
        crtc.y = v.y;
        crtc.mode = kms.keptMode(&v.mode);
        dpms = uapi.DPMS.ON;
    } else disableCrtc();
    updateScreen();
    return null;
}

/// `CURSOR`, `CURSOR2`: the device has no cursor plane
/// (`drm_mode_cursor_common` without the driver's cursor calls).
fn cursor(flags: u32, crtc_id: u32) ?E {
    const BO = 1;
    const MOVE = 2;
    if (flags == 0 or flags & ~@as(u32, BO | MOVE) != 0) return .INVAL;
    if (!findCrtc(crtc_id)) return .NOENT;
    if (flags & BO != 0) return .NXIO;
    return .FAULT; // a move without a cursor to move, as Linux answers it
}

fn getConnector(f: *File, v: *uapi.GetConnector) ?E {
    if (v.connector_id != kms.ID.CONNECTOR) return .NOENT;
    if (v.count_encoders >= 1) if (put(u32, v.encoders_ptr, 0, kms.ID.ENCODER)) |e| return e;
    v.count_encoders = 1;
    v.connector_type = uapi.CONNECTOR_UNKNOWN;
    v.connector_type_id = 1;
    v.mm_width = kms.millimetres(screen.width);
    v.mm_height = kms.millimetres(screen.height);
    v.subpixel = 0; // `SubPixelUnknown`
    v.connection = uapi.CONNECTED;
    if (v.count_modes >= 1) {
        var m = kms.mode(screen);
        if (!f.caps.aspect_ratio) m.flags &= ~uapi.MODE_FLAG.PIC_AR_MASK;
        uaccess.copyToUser(v.modes_ptr, std.mem.asBytes(&m)) catch return .FAULT;
    }
    v.count_modes = 1;
    v.encoder_id = if (crtc.fb != null) kms.ID.ENCODER else 0;
    return properties(uapi.OBJECT.CONNECTOR, kms.ID.CONNECTOR, v.props_ptr, v.prop_values_ptr, &v.count_props);
}

/// The properties of object `id` of type `t` and their values, as many
/// as `count` has room for; `count` then says how many there are.
/// `EINVAL` for an object that has none.
fn properties(t: u32, id: u32, ids_ptr: u64, values_ptr: u64, count: *u32) ?E {
    const list = kms.propsOf(t) orelse return .INVAL;
    for (list, 0..) |prop, i| {
        if (i >= count.*) continue;
        if (put(u32, ids_ptr, i, prop)) |e| return e;
        if (put(u64, values_ptr, i, propValue(id, prop))) |e| return e;
    }
    count.* = @intCast(list.len);
    return null;
}

fn getProperty(v: *uapi.GetProperty) ?E {
    const p = kms.propById(v.prop_id) orelse return .NOENT;
    v.name = @splat(0);
    @memcpy(v.name[0..p.name.len], p.name);
    v.flags = p.flags;
    for (p.values, 0..) |value, i| {
        if (i < v.count_values) if (put(u64, v.values_ptr, i, value)) |e| return e;
    }
    v.count_values = @intCast(p.values.len);
    if (p.flags & (uapi.PROP.ENUM | uapi.PROP.BITMASK) != 0) {
        for (p.enums, 0..) |en, i| {
            if (i >= v.count_enum_blobs) continue;
            var out: uapi.PropertyEnum = .{ .value = en.value };
            @memcpy(out.name[0..en.name.len], en.name);
            uaccess.copyToUser(v.enum_blob_ptr + i * @sizeOf(uapi.PropertyEnum), std.mem.asBytes(&out)) catch return .FAULT;
        }
        v.count_enum_blobs = @intCast(p.enums.len);
    }
    if (p.flags & uapi.PROP.BLOB != 0) v.count_enum_blobs = 0;
    return null;
}

/// `SETPROPERTY`, `OBJ_SETPROPERTY` (`drm_mode_obj_set_property_ioctl`
/// for a driver without atomic commits): only the connector's DPMS can
/// be set; `ENOENT` for no such object, `EINVAL` for a property it has
/// not, one that cannot be set, or a value it cannot have.
fn setProperty(obj: u32, obj_type: u32, prop_id: u32, value: u64) ?E {
    const t = typeOf(obj) orelse return .NOENT;
    if (!kms.typeMatches(obj_type, t)) return .NOENT;
    const list = kms.propsOf(t) orelse return .INVAL;
    if (std.mem.indexOfScalar(u32, list, prop_id) == null) return .INVAL;
    const p = kms.propById(prop_id).?;
    if (p.flags & uapi.PROP.IMMUTABLE != 0) return .INVAL;
    if (p.flags & uapi.PROP.ENUM != 0 and std.mem.indexOfScalar(u64, p.values, value) == null) return .INVAL;
    if (prop_id != kms.ID.PROP_DPMS) return .INVAL; // no other is the driver's to set
    // Only a CRTC that shows something can be turned on.
    if (crtc.fb == null) return null;
    dpms = value;
    updateScreen();
    return null;
}

fn getFb(f: *File, v: *uapi.FbCmd) ?E {
    const fb = fbById(v.fb_id) orelse return .NOENT;
    v.height = fb.height;
    v.width = fb.width;
    v.depth = 24;
    v.bpp = 32;
    v.pitch = fb.pitch;
    // A handle only for the master, or a caller with `CAP_SYS_ADMIN`.
    if (!master.isMaster(&f.opener) and !kcred.capable(&thread.current().cred, .sys_admin)) {
        v.handle = 0;
        return null;
    }
    v.handle = addHandle(f, fb.gem) catch return .NOMEM;
    return null;
}

/// `ADDFB2` (and `ADDFB` through it): a framebuffer of `f`'s, of the
/// buffer of its handle.
fn addFb(f: *File, cmd: *uapi.FbCmd2) ?E {
    if (kms.checkFb(cmd, screen)) |e| return e;
    const g = gemOf(f, cmd.handles[0]) orelse return .NOENT;
    if (!kms.bufferHolds(cmd, g.size)) return .INVAL;
    var used: std.ArrayListUnmanaged(u32) = .empty;
    defer used.deinit(heap.allocator);
    for (fbs.items) |fb| used.append(heap.allocator, fb.id) catch return .NOMEM;
    const fb = heap.allocator.create(Fb) catch return .NOMEM;
    fb.* = .{
        .id = kms.lowestFree(used.items, kms.ID.FIRST_FB),
        .owner = f,
        .gem = g,
        .width = cmd.width,
        .height = cmd.height,
        .pitch = cmd.pitches[0],
        .offset = cmd.offsets[0],
        .format = cmd.pixel_format,
    };
    fbs.insert(heap.allocator, 0, fb) catch {
        heap.allocator.destroy(fb);
        return .NOMEM;
    };
    g.refs += 1;
    cmd.fb_id = fb.id;
    return null;
}

/// `PAGE_FLIP` (`drm_mode_page_flip_ioctl`): show another framebuffer,
/// at once (there is no vertical blank to wait for), and with
/// `DRM_MODE_PAGE_FLIP_EVENT` an event for the file to read after it.
fn pageFlip(f: *File, v: *uapi.CrtcPageFlip) ?E {
    if (kms.checkFlip(v.flags, v.reserved)) |e| return e;
    if (!findCrtc(v.crtc_id)) return .NOENT;
    if (crtc.fb == null) return .BUSY; // nothing shown: no mode to flip in
    const fb = fbById(v.fb_id) orelse return .NOENT;
    if (kms.checkViewport(&crtc.mode, crtc.x, crtc.y, fb.width, fb.height)) |e| return e;
    if (fb.format != crtc.fb.?.format) return .INVAL;
    if (v.flags & uapi.PAGE_FLIP.EVENT != 0) {
        // Room for the event first: no flip without it.
        const held = f.ev_lock.acquire();
        defer f.ev_lock.release(held);
        if (f.events.count == f.events.ring.len) return .NOMEM;
    }
    crtc.fb = fb;
    scanout(0, 0, screen.width, screen.height);
    if (v.flags & uapi.PAGE_FLIP.EVENT != 0) sendEvent(f, kms.flipEvent(v.user_data, kms.ID.CRTC, clock.nanos()));
    return null;
}

fn sendEvent(f: *File, e: uapi.EventVblank) void {
    const held = f.ev_lock.acquire();
    defer f.ev_lock.release(held);
    if (!f.events.push(e)) return;
    f.version += 1;
    _ = f.readers.endAll(0);
    f.source.changed();
}

/// `DIRTYFB`: what changed in a framebuffer copied to the screen if it
/// is shown (the bounding box of the rectangles, or all of it).
fn dirtyFb(v: *uapi.FbDirtyCmd) ?E {
    const fb = fbById(v.fb_id) orelse return .NOENT;
    if ((v.num_clips == 0) != (v.clips_ptr == 0)) return .INVAL;
    const flags = v.flags & uapi.FB_DIRTY.FLAGS;
    if (flags & uapi.FB_DIRTY.ANNOTATE_COPY != 0 and v.num_clips % 2 != 0) return .INVAL;
    var x0: u32 = 0;
    var y0: u32 = 0;
    var x1: u32 = screen.width;
    var y1: u32 = screen.height;
    if (v.num_clips != 0) {
        if (v.num_clips > uapi.FB_DIRTY.MAX_CLIPS) return .INVAL;
        x0 = std.math.maxInt(u32);
        y0 = std.math.maxInt(u32);
        x1 = 0;
        y1 = 0;
        for (0..v.num_clips) |i| {
            var c: uapi.ClipRect = .{};
            uaccess.copyFromUser(std.mem.asBytes(&c), v.clips_ptr + i * @sizeOf(uapi.ClipRect)) catch return .FAULT;
            x0 = @min(x0, c.x1);
            y0 = @min(y0, c.y1);
            x1 = @max(x1, c.x2);
            y1 = @max(y1, c.y2);
        }
    }
    if (crtc.fb != fb) return null;
    // The rectangles are in the framebuffer: the screen shows it from
    // (`crtc.x`, `crtc.y`).
    const sx0 = @min(x0 -| crtc.x, screen.width);
    const sy0 = @min(y0 -| crtc.y, screen.height);
    const sx1 = @min(x1 -| crtc.x, screen.width);
    const sy1 = @min(y1 -| crtc.y, screen.height);
    scanout(sx0, sy0, sx1, sy1);
    return null;
}

fn createDumb(f: *File, v: *uapi.CreateDumb) ?E {
    const d = switch (kms.dumb(v.width, v.height, v.bpp)) {
        .ok => |d| d,
        .err => |e| return e,
    };
    v.handle = 0;
    v.pitch = 0;
    v.size = 0;
    const mem = memfd.createAnonymous(d.size) catch return .NOMEM;
    const g = heap.allocator.create(Gem) catch {
        memfd.release(mem);
        return .NOMEM;
    };
    g.* = .{ .mem = mem, .size = d.size, .offset = next_offset, .refs = 0 };
    gems.append(heap.allocator, g) catch {
        memfd.release(mem);
        heap.allocator.destroy(g);
        return .NOMEM;
    };
    const handle = addHandle(f, g) catch {
        g.refs = 1;
        putGem(g);
        return .NOMEM;
    };
    next_offset += d.size;
    v.handle = handle;
    v.pitch = d.pitch;
    v.size = d.size;
    return null;
}

/// `SETPLANE` on the one plane, the primary: as Linux's helper for a
/// primary plane of a driver without atomic commits, only the whole
/// screen, unscaled, on a CRTC that is on; turning it off is `EINVAL`.
fn setPlane(v: *uapi.SetPlane) ?E {
    if (v.plane_id != kms.ID.PLANE) return .NOENT;
    if (v.fb_id == 0) return .INVAL;
    const fb = fbById(v.fb_id) orelse return .NOENT;
    if (!findCrtc(v.crtc_id)) return .NOENT;
    if (!kms.planeTakes(fb.format, uapi.FORMAT_MOD_LINEAR)) return .INVAL;
    const int_max: i64 = std.math.maxInt(i32);
    if (v.crtc_w > int_max or v.crtc_x > int_max - v.crtc_w or v.crtc_h > int_max or v.crtc_y > int_max - v.crtc_h) return .RANGE;
    const fw = @as(u64, fb.width) << 16;
    const fh = @as(u64, fb.height) << 16;
    if (v.src_w > fw or v.src_x > fw - v.src_w or v.src_h > fh or v.src_y > fh - v.src_h) return .NOSPC;
    if (crtc.fb == null) return .INVAL;
    if (v.src_w >> 16 != v.crtc_w or v.src_h >> 16 != v.crtc_h) return .RANGE;
    if (v.crtc_x != 0 or v.crtc_y != 0 or v.crtc_w != crtc.mode.hdisplay or v.crtc_h != crtc.mode.vdisplay) return .INVAL;
    crtc.fb = fb;
    crtc.x = v.src_x >> 16;
    crtc.y = v.src_y >> 16;
    scanout(0, 0, screen.width, screen.height);
    return null;
}

// Reading events, `poll`, `mmap`.

/// `read`: whole events, as many as fit in `count` bytes (0 if the first
/// does not), waiting for one unless `nonblock` (`EAGAIN`).
pub fn read(f: *File, ptr: u64, count: u64, nonblock: bool) u64 {
    var done: u64 = 0;
    while (true) {
        const held = f.ev_lock.acquire();
        const e = f.events.pop() orelse {
            if (done != 0) {
                f.ev_lock.release(held);
                return done;
            }
            if (nonblock) {
                f.ev_lock.release(held);
                return err(.AGAIN);
            }
            const woken = io.waitKillable(&f.readers, &f.ev_lock);
            f.ev_lock.release(held);
            if (!woken) return err(.INTR);
            continue;
        };
        f.ev_lock.release(held);
        const len = e.base.length;
        if (len > count - done) {
            putBack(f, e);
            return done;
        }
        uaccess.copyToUser(ptr + done, std.mem.asBytes(&e)[0..len]) catch {
            putBack(f, e);
            return if (done == 0) err(.FAULT) else done;
        };
        done += len;
    }
}

fn putBack(f: *File, e: uapi.EventVblank) void {
    const held = f.ev_lock.acquire();
    defer f.ev_lock.release(held);
    f.events.putBack(e);
    f.source.changed();
}

/// Whether there is an event to read (`POLLIN`).
pub fn readable(f: *File) bool {
    const held = f.ev_lock.acquire();
    defer f.ev_lock.release(held);
    return !f.events.empty();
}

pub fn sourceOf(f: *File) *readiness.Source {
    return &f.source;
}

/// What moves on with each event (an edge for `epoll`).
pub fn versionOf(f: *File) u64 {
    return @atomicLoad(u64, &f.version, .monotonic);
}

/// `mmap` of the descriptor at `offset`: the dumb buffer `MAP_DUMB` gave
/// that offset for, shared (`EINVAL` for a private mapping, an offset no
/// buffer has or a length past its end; `EACCES` for a buffer the file
/// has no handle on). The mapping holds the buffer's memory, not the
/// buffer.
pub fn mmap(p: *@import("../process.zig").Process, f: *File, hint: u64, length: u64, prot: u64, flags: u64, offset: u64, writable: bool) u64 {
    if (flags & abi.MAP.SHARED == 0) return err(.INVAL);
    const mem, const at = blk: {
        lock.lock();
        defer lock.unlock();
        const g = for (gems.items) |g| {
            if (offset >= g.offset and offset - g.offset < g.size) break g;
        } else return err(.INVAL);
        if (length > g.size - (offset - g.offset)) return err(.INVAL);
        const mine = for (f.handles.items) |h| {
            if (h.gem == g) break true;
        } else false;
        if (!mine) return err(.ACCES);
        memfd.retain(g.mem);
        break :blk .{ g.mem, offset - g.offset };
    };
    defer memfd.release(mem);
    return user_memory.mmap(p, hint, length, prot, flags, .{ .node = memfd.node(mem), .offset = at, .writable = writable });
}
