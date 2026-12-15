//! The display through Linux's DRM uAPI: `/dev/dri/card0`, a mode-setting
//! device whose one output is the firmware's framebuffer, as Linux's
//! `simpledrm` makes one of it. What a compositor's DRM backend and
//! libdrm's `modetest` call is here: the device's objects (one plane,
//! one CRTC, one encoder, one connector with one mode: the screen's),
//! their properties, dumb buffers mapped into programs, framebuffers made
//! of them, property blobs, atomic commits (`DRM_IOCTL_MODE_ATOMIC`) and
//! the legacy calls beside them (`SETCRTC`, `PAGE_FLIP`, `SETPLANE`,
//! `DIRTYFB`), the events of both read from the descriptor, and DRM
//! master. The rules of each call are in `kms.zig`, the structures in
//! `uapi.zig`.
//!
//! ## One state, changed by commits
//!
//! What the device shows is one state (`state`, a `kms.State`). An
//! atomic commit builds the state it wants beside it, has it checked
//! whole, and only then puts it in its place (`commit`): a commit that
//! is refused, or only tested (`DRM_MODE_ATOMIC_TEST_ONLY`), has changed
//! nothing, on the screen or in what any call answers. The legacy calls
//! are commits too, built as Linux's helpers for an atomic driver build
//! them, so a program that mixes the two sees one truth, and a
//! compositor that takes over from another reads what the last one left
//! (`GETCRTC`, or the properties) whichever calls that one made.
//!
//! A commit is done when the call returns: there is no vertical blank to
//! wait for (`simpledrm` has none either), so its event, if it asked for
//! one (`DRM_MODE_PAGE_FLIP_EVENT`), is there to read at once, and
//! `DRM_MODE_ATOMIC_NONBLOCK` changes nothing. On Linux a commit that
//! does not wait is finished by a worker, and another sent before that
//! is `EBUSY`; one sent after the event has been read never is, and none
//! is here.
//!
//! ## How the screen is shown
//!
//! As `simpledrm`'s, a framebuffer is never scanned out by the screen
//! itself: a dumb buffer is memory (a memory object, `memfd.zig`), and
//! what is shown is copied from it into the firmware's framebuffer by a
//! commit that has the plane in it (a mode set, a page flip, `DIRTYFB`,
//! and with `FB_DAMAGE_CLIPS` only the rectangles said). So no program
//! ever maps the firmware's framebuffer: the kernel's mapping of it, in
//! the direct map, write-combining (`vmm.framebuffer`), is its only one,
//! and a dumb buffer's pages are write-back in the program's mapping as
//! in the direct map. A page never has two memory types.
//!
//! Two things are drawn otherwise than Linux 6.1's `simpledrm` draws
//! them. A CRTC that is not active (`ACTIVE` 0, `DPMS` off) shows black
//! here, where Linux leaves the last picture on a screen it cannot turn
//! off; so does a plane that is on the CRTC with none of it on the
//! screen. And a plane that shows its framebuffer from another place
//! than its corner (`SETCRTC`'s `x` and `y`, `SRC_X` and `SRC_Y`) shows
//! that part, where Linux's copy goes by the wrong rectangle.
//!
//! ## The console and DRM share the screen
//!
//! The screen is DRM's while a file is master and the plane has a
//! framebuffer; otherwise it is the console's. When DRM takes it, the
//! console stops drawing and keeps the characters of its cells
//! (`console.leaveScreen`); when DRM gives it back (the master drops
//! master or is closed, or the plane is turned off), the console draws
//! them all again (`console.returnToScreen`). A panic or a kernel fault
//! takes the screen from whoever has it (`console.takeForPanic`, from
//! `seizeConsole`) and draws its report over what was shown.
//!
//! The console is the kernel's own, not a client of DRM as Linux's
//! framebuffer console is of `simpledrm`: so no mode is set until a
//! program sets one, where on Linux the console has set it by then.
//!
//! ## The card in `/sys`
//!
//! As Linux lays out `simpledrm`'s on a PC, which is what libdrm's
//! `drmGetDevices2` and udev go by: the platform device the firmware's
//! framebuffer is (`/sys/devices/platform/simple-framebuffer.0`), the
//! card in it and the connector in that, and the links to them from
//! `/sys/class/drm`, `/sys/dev/char` and `/sys/bus/platform`. The paths
//! and listings are `kms.sysFind` and `kms.sysNext`, made when the
//! kernel is built; the files' texts `sysText`; `fs/sysfs.zig` asks
//! them.
//!
//! ## Who holds what
//!
//! A buffer (`Gem`) is held by each handle on it and each framebuffer
//! made of it; its memory object by the buffer and by every mapping of
//! it, so a mapping outlives the handle. A framebuffer is its file's and
//! goes when the file closes (`RMFB` too), turning everything off if it
//! was shown. A blob (`Blob`) is held by the file that made it, until
//! that destroys it or closes, and by the state while it is the CRTC's
//! mode: a compositor may destroy its mode's blob as soon as the commit
//! is in, as wlroots does. The blob of a mode set by `SETCRTC` is the
//! kernel's own and goes with the mode. Closing the file also gives up
//! its handles and, if it was master, master. Everything here is under
//! one mutex (`lock`), but each file's events, which have a spinlock of
//! their own so that a read may wait for them.

const std = @import("std");
const root = @import("root");

const abi = @import("abi");
const E = abi.E;
const uapi = @import("uapi.zig");
pub const kms = @import("kms.zig");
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

/// A property blob: bytes with a number, as `CREATEPROPBLOB` makes one
/// of a program's and `SETCRTC` one of its mode.
const Blob = struct {
    id: u32,
    /// The file that made it and has not destroyed it; null for one the
    /// kernel made, or one its maker has let go of.
    owner: ?*File,
    /// Its maker, and the state while it is the CRTC's mode. Under
    /// `lock`.
    refs: u32,
    data: []u8,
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
var blobs: std.ArrayListUnmanaged(*Blob) = .empty;
var next_offset: u64 = OFFSET_START;

/// What the device shows. Changed by `commit` alone (and the
/// connector's `DPMS` in it by the legacy call that sets it).
var state: kms.State = .{};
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

/// Whether there is a device (its node, its entries in `/sys`).
pub fn isPresent() bool {
    return present;
}

/// The screen's size, for the connector's `modes` in `/sys`.
pub fn screenSize() kms.Screen {
    return screen;
}

/// The connector's DPMS state's name, for its `dpms` in `/sys`.
pub fn dpmsName() []const u8 {
    lock.lock();
    defer lock.unlock();
    return if (state.dpms == uapi.DPMS.ON) "On" else "Off";
}

/// Whether the connector is on the CRTC, for its `enabled` in `/sys`.
pub fn enabled() bool {
    lock.lock();
    defer lock.unlock();
    return state.conn_crtc;
}

/// The text of a file of the card's in `/sys` (`kms.SysFile`, by its
/// number): DRM's version, the card's device number and its `uevent`,
/// its connector's state, and the platform device's `uevent` and
/// `modalias`, as Linux's sysfs has them.
pub fn sysText(which: u8) error{OutOfMemory}![]u8 {
    const a = heap.allocator;
    const file = std.enums.fromInt(kms.SysFile, which) orelse return a.dupe(u8, "");
    return switch (file) {
        .version => a.dupe(u8, "drm 1.1.0 20060810\n"),
        .card_dev => std.fmt.allocPrint(a, "{d}:0\n", .{MAJOR}),
        .card_uevent => std.fmt.allocPrint(a, "MAJOR={d}\nMINOR=0\nDEVNAME=dri/card0\nDEVTYPE=drm_minor\n", .{MAJOR}),
        .status => a.dupe(u8, if (present) "connected\n" else "disconnected\n"),
        .enabled => a.dupe(u8, if (enabled()) "enabled\n" else "disabled\n"),
        .dpms => std.fmt.allocPrint(a, "{s}\n", .{dpmsName()}),
        .modes => if (present) std.fmt.allocPrint(a, "{d}x{d}\n", .{ screen.width, screen.height }) else a.dupe(u8, ""),
        // What the driver core and the platform bus say of the device
        // (`dev_uevent`, `platform_uevent`): its driver, and the alias
        // a module for it is found by, which libdrm takes the device's
        // name from when it has no device tree's (`drmParseOFBusInfo`).
        .platform_uevent => a.dupe(u8, "DRIVER=" ++ kms.PLATFORM_DRIVER ++ "\nMODALIAS=platform:" ++ kms.PLATFORM_DRIVER ++ "\n"),
        .platform_modalias => a.dupe(u8, "platform:" ++ kms.PLATFORM_DRIVER ++ "\n"),
        // A connector has no device number: only its type (`drm_sysfs.c`).
        .connector_uevent => a.dupe(u8, "DEVTYPE=drm_connector\n"),
    };
}

/// What `path` is below `/sys` of the card's (`kms.sysFind`); with no
/// device, only DRM's version.
pub fn sysFind(path: []const u8) error{NotFound}!?kms.SysNode {
    return kms.sysFind(path, present);
}

/// The next of the card's entries of the directory `dir` of `/sys`
/// (`kms.sysNext`).
pub fn sysNext(dir: []const u8, at: *u64) ?kms.SysEntry {
    return kms.sysNext(dir, at, present);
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
    // Of the master there is: named if it is.
    for (files.items) |o| {
        if (o != f and o.opener.group == f.opener.group) f.opener.unique = o.opener.unique;
    }
    return f;
}

/// The last descriptor of `f` is gone: its framebuffers (everything
/// turned off if one was shown), blobs, handles and events go, and
/// master with it.
pub fn close(f: *File) void {
    lock.lock();
    var i: usize = 0;
    while (i < fbs.items.len) {
        if (fbs.items[i].owner == f) removeFb(i) else i += 1;
    }
    i = 0;
    while (i < blobs.items.len) {
        const b = blobs.items[i];
        if (b.owner != f) {
            i += 1;
            continue;
        }
        b.owner = null;
        // It stays where it is in the list if the state holds it yet.
        if (b.refs > 1) i += 1;
        putBlob(b);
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

/// How many files, buffers, framebuffers and blobs there are (tests:
/// none are left once their programs have ended).
pub const Counts = struct { files: usize, gems: usize, fbs: usize, blobs: usize };

pub fn counts() Counts {
    lock.lock();
    defer lock.unlock();
    return .{ .files = files.items.len, .gems = gems.items.len, .fbs = fbs.items.len, .blobs = blobs.items.len };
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

/// Whether DRM should have the screen: a master, and a plane that has a
/// framebuffer.
fn wantsScreen() bool {
    return master.holder != null and state.fb != 0;
}

/// Give the screen to DRM or to the console as `wantsScreen` says, and
/// show what DRM shows if it has it. Under `lock`.
fn updateScreen() void {
    if (takeOrGive()) scanout(0, 0, screen.width, screen.height);
}

/// The screen changes hands if it should. Whether DRM has it after.
fn takeOrGive() bool {
    const want = wantsScreen();
    if (want != showing) {
        const held = root.lockConsole();
        defer root.unlockConsole(held);
        if (want) console.leaveScreen() else console.returnToScreen();
        @atomicStore(bool, &showing, want, .release);
    }
    return want;
}

/// After a commit: the screen changes hands if it should, and what the
/// commit says is drawn anew (`what`), all of it if DRM has only now
/// taken the screen. Under `lock`.
fn show(what: kms.Commit.Draw) void {
    const had = showing;
    if (!takeOrGive()) return;
    if (!had) return scanout(0, 0, screen.width, screen.height);
    switch (what) {
        .nothing => {},
        .all => scanout(0, 0, screen.width, screen.height),
        .damage => |data| {
            const size = @sizeOf(uapi.ModeRect);
            var i: usize = 0;
            while (i + size <= data.len) : (i += size) {
                const r = std.mem.bytesToValue(uapi.ModeRect, data[i..][0..size]);
                const a = kms.damageArea(&state, r) orelse continue;
                scanout(a.x0, a.y0, @min(a.x1, screen.width), @min(a.y1, screen.height));
            }
        },
    }
}

/// Copy the part `[x0, x1) x [y0, y1)` of the screen from what the plane
/// shows (black for a CRTC that is not active, or a plane with nothing
/// on the screen), if DRM has the screen. Under `lock`.
fn scanout(x0: u32, y0: u32, x1: u32, y1: u32) void {
    if (!showing or x0 >= x1 or y0 >= y1) return;
    const fb = fbById(state.fb) orelse return;
    const lit = state.active and state.visible;
    const node = memfd.node(fb.gem.mem);
    const len = @as(usize, x1 - x0) * 4;
    var y = y0;
    while (y < y1) : (y += 1) {
        const dst = (pixels + y * screen_pitch + @as(usize, x0) * 4)[0..len];
        if (!lit) {
            @memset(dst, 0);
            continue;
        }
        const src = @as(u64, fb.offset) + @as(u64, state.srcY() + y) * fb.pitch + @as(u64, state.srcX() + x0) * 4;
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

fn blobById(id: u32) ?*Blob {
    for (blobs.items) |b| {
        if (b.id == id) return b;
    }
    return null;
}

/// The bytes of the blob numbered `id`: the plane's formats, or one that
/// was made.
fn blobData(id: u32) ?[]const u8 {
    if (id == kms.ID.BLOB_IN_FORMATS) return &kms.in_formats_blob;
    return if (blobById(id)) |b| b.data else null;
}

/// A number for a new framebuffer or blob: the lowest that neither has,
/// as Linux gives them from one space.
fn freeId() error{OutOfMemory}!u32 {
    var used: std.ArrayListUnmanaged(u32) = .empty;
    defer used.deinit(heap.allocator);
    try used.ensureTotalCapacity(heap.allocator, fbs.items.len + blobs.items.len);
    for (fbs.items) |fb| used.appendAssumeCapacity(fb.id);
    for (blobs.items) |b| used.appendAssumeCapacity(b.id);
    return kms.lowestFree(used.items, kms.ID.FIRST_FREE);
}

/// A new blob of `len` bytes, not yet filled: `owner`'s, or the
/// kernel's own, which nothing holds until the state does.
fn createBlob(owner: ?*File, len: usize) error{OutOfMemory}!*Blob {
    const b = try heap.allocator.create(Blob);
    errdefer heap.allocator.destroy(b);
    const data = try heap.allocator.alloc(u8, len);
    errdefer heap.allocator.free(data);
    b.* = .{ .id = try freeId(), .owner = owner, .refs = if (owner != null) 1 else 0, .data = data };
    try blobs.append(heap.allocator, b);
    return b;
}

fn freeBlob(b: *Blob) void {
    if (std.mem.indexOfScalar(*Blob, blobs.items, b)) |at| _ = blobs.orderedRemove(at);
    heap.allocator.free(b.data);
    heap.allocator.destroy(b);
}

fn putBlob(b: *Blob) void {
    b.refs -= 1;
    if (b.refs == 0) freeBlob(b);
}

/// What the rules ask about framebuffers and blobs (`kms.valueValid`,
/// `kms.Commit`).
const Objects = struct {
    pub fn fb(_: Objects, id: u32) ?kms.FbInfo {
        const f = fbById(id) orelse return null;
        return .{ .width = f.width, .height = f.height, .format = f.format };
    }
    pub fn blob(_: Objects, id: u32) ?[]const u8 {
        return blobData(id);
    }
};

/// Check the commit `c`, which was begun on `state`, and, unless it is
/// only tested, put the state it makes in place and show it. Its error
/// if it is refused: then nothing has changed. Under `lock`.
fn commit(c: *kms.Commit, test_only: bool) ?E {
    if (c.check(screen, Objects{})) |e| return e;
    if (test_only) return null;
    const what = c.draw();
    const old_blob = state.mode_blob;
    const next = c.applied();
    state = next;
    if (state.mode_blob != old_blob) {
        if (blobById(state.mode_blob)) |b| b.refs += 1;
        if (blobById(old_blob)) |b| putBlob(b);
    }
    show(what);
    return null;
}

/// The framebuffer at `at` taken away (`RMFB`, its file closed). If the
/// plane shows it, the plane is turned off, and as this device's CRTC is
/// never enabled without its plane, all of it with the plane
/// (`atomic_remove_fb`, which tries the plane alone first).
fn removeFb(at: usize) void {
    const fb = fbs.items[at];
    if (state.fb == fb.id) {
        var plane = kms.Commit.init(&state);
        plane.disablePlane(false);
        if (commit(&plane, false) != null) {
            var all = kms.Commit.init(&state);
            all.allOff();
            _ = commit(&all, false);
        }
    }
    _ = fbs.orderedRemove(at);
    putGem(fb.gem);
    heap.allocator.destroy(fb);
}

/// The type of the object numbered `id`, or null for none.
fn typeOf(id: u32) ?u32 {
    if (kms.fixedType(id)) |t| return t;
    if (fbById(id) != null) return uapi.OBJECT.FB;
    return if (blobById(id) != null) uapi.OBJECT.BLOB else null;
}

fn findCrtc(id: u32) bool {
    return id == kms.ID.CRTC;
}

// The calls.

fn err(e: E) u64 {
    return abi.err(e);
}

/// What `ioctl` asks of the caller's descriptors, for PRIME (`syscall.zig`
/// gives them): the `dma-buf` a descriptor is, and a new descriptor of
/// one. Never called under `lock`: a descriptor's last reference may go
/// with the call, and with it a file of this device.
pub const Descriptors = struct {
    /// The memory of the `dma-buf` descriptor `fd` is, held for the
    /// caller; `EBADF` for no descriptor, `EINVAL` for one that is no
    /// `dma-buf` (Linux's `dma_buf_get`).
    dmabuf: *const fn (fd: i32) Dmabuf,
    /// A new descriptor on `mem`, whose hold it takes: open for writing
    /// too if `writable`, closed by `execve` if `cloexec`. Its number, or
    /// the error (the hold given back then).
    install: *const fn (mem: *memfd.Object, writable: bool, cloexec: bool) Installed,

    pub const Dmabuf = union(enum) { mem: *memfd.Object, err: E };
    pub const Installed = union(enum) { fd: i32, err: E };
};

/// `ioctl` on a descriptor of the device: Linux's `drm_ioctl`. The
/// structure is copied in as far as both the caller's request and the
/// device's own say so, zeroes after it; the call is checked against
/// who may make it; and the structure is copied back out whatever the
/// call answered.
pub fn ioctl(f: *File, request_arg: u64, arg: u64, fds: Descriptors) u64 {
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
    // PRIME: the descriptor a buffer comes in by is looked up before the
    // lock, and the one it leaves by made after it.
    var prime: Prime = .{};
    defer if (prime.in) |m| memfd.release(m);
    defer if (prime.out) |m| memfd.release(m);
    var looked_up: ?E = null;
    if (nr == uapi.nrOf(uapi.IOCTL.PRIME_FD_TO_HANDLE)) switch (fds.dmabuf(as(uapi.PrimeHandle, k.ptr).fd)) {
        .mem => |m| prime.in = m,
        .err => |e| looked_up = e,
    };
    {
        lock.lock();
        defer lock.unlock();
        if (kms.permit(what, master.isMaster(&f.opener), f.opener.authenticated)) |e| {
            result = err(e);
        } else if (looked_up) |e| {
            result = err(e);
        } else if (call(f, nr, k.ptr, &prime)) |e| result = err(e);
    }
    if (result == 0) if (prime.out) |m| {
        const v = as(uapi.PrimeHandle, k.ptr);
        prime.out = null;
        switch (fds.install(m, v.flags & uapi.PRIME_FLAG.RDWR != 0, v.flags & uapi.PRIME_FLAG.CLOEXEC != 0)) {
            .fd => |fd| v.fd = fd,
            .err => |x| result = err(x),
        }
    };
    uaccess.copyToUser(arg, k[0..sz.out]) catch return err(.FAULT);
    return result;
}

/// The memory a PRIME call takes in (`PRIME_FD_TO_HANDLE`) and gives out
/// (`PRIME_HANDLE_TO_FD`), each held.
const Prime = struct {
    in: ?*memfd.Object = null,
    out: ?*memfd.Object = null,
};

fn as(comptime T: type, k: [*]u8) *T {
    return @ptrCast(@alignCast(k));
}

fn put(comptime T: type, ptr: u64, index: usize, value: T) ?E {
    uaccess.copyToUser(ptr + index * @sizeOf(T), std.mem.asBytes(&value)) catch return .FAULT;
    return null;
}

/// The call numbered `nr`, on the structure `k`; PRIME's memory in and
/// out in `prime`. Under `lock`.
fn call(f: *File, nr: u8, k: [*]u8, prime: *Prime) ?E {
    const R = uapi.IOCTL;
    const n = uapi.nrOf;
    return switch (nr) {
        n(R.VERSION) => version(as(uapi.Version, k)),
        n(R.GET_UNIQUE) => unique(as(uapi.Unique, k), if (f.opener.unique) kms.UNIQUE else ""),
        n(R.GET_MAGIC) => getMagic(f, as(uapi.Auth, k)),
        n(R.AUTH_MAGIC) => authMagic(as(uapi.Auth, k).magic),
        n(R.GET_CAP) => blk: {
            const v = as(uapi.GetCap, k);
            v.value = kms.capability(v.capability) orelse break :blk .INVAL;
            break :blk null;
        },
        n(R.SET_CLIENT_CAP) => blk: {
            const v = as(uapi.SetClientCap, k);
            break :blk f.caps.set(v.capability, v.value, thread.current().comm[0] == 'X');
        },
        n(R.SET_VERSION) => blk: {
            var named = false;
            const e = kms.setVersion(as(uapi.SetVersion, k), &named);
            // The caller's master is named, in every file of it.
            if (named) for (files.items) |o| {
                if (o.opener.group == f.opener.group) o.opener.unique = true;
            };
            break :blk e;
        },
        n(R.SET_MASTER), n(R.DROP_MASTER) => blk: {
            const t = thread.current();
            const pid = if (t.process) |p| p.pid else 0;
            const cap = kcred.capable(&t.cred, .sys_admin);
            const e = if (nr == n(R.SET_MASTER)) master.set(&f.opener, pid, cap) else master.drop(&f.opener, pid, cap);
            if (e == null) updateScreen();
            break :blk e;
        },
        n(R.GEM_CLOSE) => deleteHandle(f, as(uapi.GemClose, k).handle),
        n(R.PRIME_HANDLE_TO_FD) => primeExport(f, as(uapi.PrimeHandle, k), prime),
        n(R.PRIME_FD_TO_HANDLE) => primeImport(f, as(uapi.PrimeHandle, k), prime.in.?),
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
            v.crtc_id = if (state.conn_crtc) kms.ID.CRTC else 0;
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
            break :blk properties(f, t, v.props_ptr, v.prop_values_ptr, &v.count_props);
        },
        n(R.MODE_GETPROPBLOB) => blk: {
            const v = as(uapi.GetBlob, k);
            const data = blobData(v.blob_id) orelse break :blk .NOENT;
            if (v.length == data.len) uaccess.copyToUser(v.data, data) catch break :blk .FAULT;
            v.length = @intCast(data.len);
            break :blk null;
        },
        n(R.MODE_CREATEPROPBLOB) => createPropBlob(f, as(uapi.CreateBlob, k)),
        n(R.MODE_DESTROYPROPBLOB) => blk: {
            // `drm_mode_destroyblob_ioctl`: only its maker's to destroy.
            const b = blobById(as(uapi.DestroyBlob, k).blob_id) orelse {
                break :blk if (as(uapi.DestroyBlob, k).blob_id == kms.ID.BLOB_IN_FORMATS) .PERM else .NOENT;
            };
            if (b.owner != f) break :blk .PERM;
            b.owner = null;
            putBlob(b);
            break :blk null;
        },
        n(R.MODE_ATOMIC) => atomic(f, as(uapi.Atomic, k)),
        n(R.MODE_GETFB) => getFb(f, as(uapi.FbCmd, k)),
        n(R.MODE_GETFB2) => getFb2(f, as(uapi.FbCmd2, k)),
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
            v.crtc_id = if (state.plane_crtc) kms.ID.CRTC else 0;
            v.fb_id = state.fb;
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

/// `PRIME_HANDLE_TO_FD` (`drm_prime_handle_to_fd_ioctl`): the buffer of
/// the handle as a `dma-buf`, which is its memory: mapped, it is the
/// buffer's pages, and taken back by `PRIME_FD_TO_HANDLE` it is the same
/// buffer. The memory, held, is left in `prime.out` for the descriptor
/// `ioctl` makes after the lock. `EINVAL` for a flag besides
/// `DRM_CLOEXEC` and `DRM_RDWR`, `ENOENT` for no such handle.
fn primeExport(f: *File, v: *uapi.PrimeHandle, prime: *Prime) ?E {
    if (v.flags & ~(uapi.PRIME_FLAG.CLOEXEC | uapi.PRIME_FLAG.RDWR) != 0) return .INVAL;
    const g = gemOf(f, v.handle) orelse return .NOENT;
    @atomicStore(bool, &g.mem.dmabuf, true, .release);
    memfd.retain(g.mem);
    prime.out = g.mem;
    return null;
}

/// `PRIME_FD_TO_HANDLE` (`drm_prime_fd_to_handle_ioctl`): a handle of
/// `f`'s on the buffer whose memory the `dma-buf` `mem` is: the one it has
/// if it has one (`drm_prime_lookup_buf_handle`), else a new one, on the
/// buffer if it is still there, else on a buffer made anew around that
/// memory (every handle on it was closed; the `dma-buf` kept its memory).
fn primeImport(f: *File, v: *uapi.PrimeHandle, mem: *memfd.Object) ?E {
    for (f.handles.items) |h| {
        if (h.gem.mem != mem) continue;
        v.handle = h.id;
        return null;
    }
    const g = for (gems.items) |g| {
        if (g.mem == mem) break g;
    } else blk: {
        const size = memfd.sizeOf(mem);
        const g = heap.allocator.create(Gem) catch return .NOMEM;
        g.* = .{ .mem = mem, .size = size, .offset = next_offset, .refs = 0 };
        gems.append(heap.allocator, g) catch {
            heap.allocator.destroy(g);
            return .NOMEM;
        };
        memfd.retain(mem);
        next_offset += size;
        break :blk g;
    };
    v.handle = addHandle(f, g) catch {
        if (g.refs == 0) {
            g.refs = 1;
            putGem(g);
        }
        return .NOMEM;
    };
    return null;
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

/// `drm_getunique`: the name the caller's master was given, empty until
/// one was (`kms.Opener.unique`).
fn unique(v: *uapi.Unique, name: []const u8) ?E {
    if (v.unique_len >= name.len and name.len != 0) uaccess.copyToUser(v.unique, name) catch return .FAULT;
    v.unique_len = name.len;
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
    v.fb_id = state.fb;
    v.x = state.src_x >> 16;
    v.y = state.src_y >> 16;
    if (state.enable) {
        v.mode = state.mode;
        v.mode_valid = 1;
    } else v.mode_valid = 0;
    if (!f.caps.aspect_ratio) v.mode.flags &= ~uapi.MODE_FLAG.PIC_AR_MASK;
    return null;
}

/// `SETCRTC` (`drm_mode_setcrtc`, then `drm_atomic_helper_set_config`):
/// show a framebuffer in a mode on the connector, or turn all of it off.
/// A commit, with what the call itself checks before it.
fn setCrtc(f: *File, v: *uapi.Crtc) ?E {
    if (v.x & 0xffff0000 != 0 or v.y & 0xffff0000 != 0) return .RANGE;
    if (!findCrtc(v.crtc_id)) return .NOENT;
    var fb: ?*Fb = null;
    const on = v.mode_valid != 0;
    if (on) {
        // `-1`: the framebuffer it shows now.
        fb = if (v.fb_id == std.math.maxInt(u32)) (fbById(state.fb) orelse return .INVAL) else (fbById(v.fb_id) orelse return .NOENT);
        if (kms.checkLegacyMode(&v.mode, f.caps.aspect_ratio)) |e| return e;
        if (!kms.planeTakes(fb.?.format, uapi.FORMAT_MOD_LINEAR)) return .INVAL;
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
    var c = kms.Commit.init(&state);
    var made: ?*Blob = null;
    if (on) {
        // The mode as a blob, for `MODE_ID` to name: the one there is,
        // if the mode is the one there is (`drm_atomic_set_mode_for_crtc`).
        const m = kms.keptMode(&v.mode);
        var blob = state.mode_blob;
        if (!state.enable or !std.mem.eql(u8, std.mem.asBytes(&m), std.mem.asBytes(&state.mode))) {
            const b = createBlob(null, @sizeOf(uapi.ModeInfo)) catch return .NOMEM;
            @memcpy(b.data, std.mem.asBytes(&m));
            made = b;
            blob = b.id;
        }
        c.setConfig(&m, blob, fb.?.id, v.x, v.y);
    } else c.allOff();
    const e = commit(&c, false);
    if (made) |b| if (b.refs == 0) freeBlob(b); // refused
    return e;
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
    v.connector_type = kms.CONNECTOR_TYPE;
    v.connector_type_id = kms.CONNECTOR_TYPE_ID;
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
    v.encoder_id = if (state.conn_crtc) kms.ID.ENCODER else 0;
    return properties(f, uapi.OBJECT.CONNECTOR, v.props_ptr, v.prop_values_ptr, &v.count_props);
}

/// The properties of the object of type `t` that `f` is shown (the
/// atomic ones only if it asked for atomic commits) and their values, as
/// many as `count` has room for; `count` then says how many there are.
/// `EINVAL` for an object that has none.
fn properties(f: *const File, t: u32, ids_ptr: u64, values_ptr: u64, count: *u32) ?E {
    const list = kms.propsOf(t) orelse return .INVAL;
    var n: u32 = 0;
    for (list) |prop| {
        if (!kms.listed(prop, f.caps.atomic != 0)) continue;
        if (n < count.*) {
            if (put(u32, ids_ptr, n, prop)) |e| return e;
            if (put(u64, values_ptr, n, kms.propValue(&state, t, prop))) |e| return e;
        }
        n += 1;
    }
    count.* = n;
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

/// `SETPROPERTY`, `OBJ_SETPROPERTY` (`drm_mode_obj_set_property_ioctl`,
/// `set_property_atomic`): a commit of the one property, which may set a
/// mode; any file that is master may make it, of any property the
/// object has. `ENOENT` for no such object, `EINVAL` for a property it
/// has not or a value the property cannot have. The connector's `DPMS`
/// is not state and goes its own way (`drm_atomic_connector_commit_dpms`):
/// on, or anything else, which is off, and the CRTC active with it.
fn setProperty(obj: u32, obj_type: u32, prop_id: u32, value: u64) ?E {
    const t = typeOf(obj) orelse return .NOENT;
    if (!kms.typeMatches(obj_type, t)) return .NOENT;
    if (!kms.hasProp(t, prop_id)) return .INVAL;
    var c = kms.Commit.init(&state);
    if (prop_id != kms.ID.PROP_DPMS) {
        if (c.set(t, prop_id, value, Objects{})) |e| return e;
        return commit(&c, false);
    }
    const before = state.dpms;
    state.dpms = if (value == uapi.DPMS.ON) uapi.DPMS.ON else uapi.DPMS.OFF;
    if (!state.conn_crtc) return null;
    c = kms.Commit.init(&state);
    c.setActive(state.dpms == uapi.DPMS.ON);
    if (commit(&c, false)) |e| {
        state.dpms = before;
        return e;
    }
    return null;
}

/// `DRM_IOCTL_MODE_ATOMIC` (`drm_mode_atomic_ioctl`): the properties it
/// names set on a copy of the state, the whole checked, and then put in
/// place, or only checked (`DRM_MODE_ATOMIC_TEST_ONLY`). `EINVAL` for a
/// file that has not asked for atomic commits, for a flag unknown or
/// that this device cannot do (an asynchronous flip), for an event asked
/// of a test, and for one asked of a commit with no CRTC in it;
/// `ENOENT` for an object that is not there or has no properties, and
/// for a property the object has not; `ENOMEM` for an event there is no
/// room for; then what the property (`kms.Commit.set`) or the check
/// (`kms.Commit.check`) says.
fn atomic(f: *File, v: *uapi.Atomic) ?E {
    const A = uapi.ATOMIC;
    if (f.caps.atomic == 0) return .INVAL;
    if (v.flags & ~A.FLAGS != 0) return .INVAL;
    if (v.reserved != 0) return .INVAL;
    if (v.flags & uapi.PAGE_FLIP.ASYNC != 0) return .INVAL;
    const test_only = v.flags & A.TEST_ONLY != 0;
    const event = v.flags & uapi.PAGE_FLIP.EVENT != 0;
    if (test_only and event) return .INVAL;

    var c = kms.Commit.init(&state);
    c.allow_modeset = v.flags & A.ALLOW_MODESET != 0;
    var at: u64 = 0; // how many properties have been read
    for (0..v.count_objs) |i| {
        var obj: u32 = 0;
        uaccess.copyFromUser(std.mem.asBytes(&obj), v.objs_ptr + i * 4) catch return .FAULT;
        const t = typeOf(obj) orelse return .NOENT;
        if (kms.propsOf(t) == null) return .NOENT;
        var count: u32 = 0;
        uaccess.copyFromUser(std.mem.asBytes(&count), v.count_props_ptr + i * 4) catch return .FAULT;
        for (0..count) |_| {
            var prop: u32 = 0;
            uaccess.copyFromUser(std.mem.asBytes(&prop), v.props_ptr + at * 4) catch return .FAULT;
            if (!kms.hasProp(t, prop)) return .NOENT;
            var value: u64 = 0;
            uaccess.copyFromUser(std.mem.asBytes(&value), v.prop_values_ptr + at * 8) catch return .FAULT;
            if (c.set(t, prop, value, Objects{})) |e| return e;
            at += 1;
        }
    }
    // `prepare_signaling`: the event is the CRTC's.
    if (event) {
        if (!c.crtc) return .INVAL;
        if (!eventRoom(f)) return .NOMEM;
        c.event = true;
    }
    if (commit(&c, test_only)) |e| return e;
    if (event) sendEvent(f, kms.flipEvent(v.user_data, kms.ID.CRTC, clock.nanos()));
    return null;
}

/// `CREATEPROPBLOB` (`drm_mode_createblob_ioctl`): a blob of the
/// caller's bytes, its own until it destroys it or closes. `EINVAL` for
/// a length of nothing or past what Linux takes.
fn createPropBlob(f: *File, v: *uapi.CreateBlob) ?E {
    // `INT_MAX` less Linux's own head of a blob.
    const most = std.math.maxInt(i32) - 88;
    if (v.length == 0 or v.length > most) return .INVAL;
    const b = createBlob(f, v.length) catch return .NOMEM;
    uaccess.copyFromUser(b.data, v.data) catch {
        freeBlob(b);
        return .FAULT;
    };
    v.blob_id = b.id;
    return null;
}

/// Whether the caller may be given a handle on a framebuffer's buffer:
/// the master, or a caller with `CAP_SYS_ADMIN`.
fn mayHaveHandle(f: *const File) bool {
    return master.isMaster(&f.opener) or kcred.capable(&thread.current().cred, .sys_admin);
}

fn getFb(f: *File, v: *uapi.FbCmd) ?E {
    const fb = fbById(v.fb_id) orelse return .NOENT;
    v.height = fb.height;
    v.width = fb.width;
    v.depth = 24;
    v.bpp = 32;
    v.pitch = fb.pitch;
    if (!mayHaveHandle(f)) {
        v.handle = 0;
        return null;
    }
    v.handle = addHandle(f, fb.gem) catch return .NOMEM;
    return null;
}

/// `GETFB2` (`drm_mode_getfb2_ioctl`): a framebuffer as `ADDFB2` made
/// it, with its format and modifier.
fn getFb2(f: *File, v: *uapi.FbCmd2) ?E {
    const fb = fbById(v.fb_id) orelse return .NOENT;
    v.* = .{ .fb_id = fb.id, .width = fb.width, .height = fb.height, .pixel_format = fb.format, .flags = uapi.FB.MODIFIERS };
    v.pitches[0] = fb.pitch;
    v.offsets[0] = fb.offset;
    v.modifier[0] = uapi.FORMAT_MOD_LINEAR;
    if (!mayHaveHandle(f)) return null;
    v.handles[0] = addHandle(f, fb.gem) catch return .NOMEM;
    return null;
}

/// `ADDFB2` (and `ADDFB` through it): a framebuffer of `f`'s, of the
/// buffer of its handle.
fn addFb(f: *File, cmd: *uapi.FbCmd2) ?E {
    if (kms.checkFb(cmd, screen)) |e| return e;
    const g = gemOf(f, cmd.handles[0]) orelse return .NOENT;
    if (!kms.bufferHolds(cmd, g.size)) return .INVAL;
    const fb = heap.allocator.create(Fb) catch return .NOMEM;
    fb.* = .{
        .id = freeId() catch {
            heap.allocator.destroy(fb);
            return .NOMEM;
        },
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

/// `PAGE_FLIP` (`drm_mode_page_flip_ioctl`, then
/// `drm_atomic_helper_page_flip`): another framebuffer on the plane, as
/// a commit that may set no mode, done at once (there is no vertical
/// blank to wait for), and with `DRM_MODE_PAGE_FLIP_EVENT` an event for
/// the file to read after it. `EBUSY` for a plane that shows nothing,
/// `EINVAL` for a CRTC that is not active.
fn pageFlip(f: *File, v: *uapi.CrtcPageFlip) ?E {
    if (kms.checkFlip(v.flags, v.reserved)) |e| return e;
    if (!findCrtc(v.crtc_id)) return .NOENT;
    const shown = fbById(state.fb) orelse return .BUSY;
    const fb = fbById(v.fb_id) orelse return .NOENT;
    if (kms.checkSrc(state.src_x, state.src_y, state.src_w, state.src_h, fb.width, fb.height)) |e| return e;
    if (fb.format != shown.format) return .INVAL;
    const event = v.flags & uapi.PAGE_FLIP.EVENT != 0;
    // Room for the event first: no flip without it.
    if (event and !eventRoom(f)) return .NOMEM;
    var c = kms.Commit.init(&state);
    if (c.pageFlip(fb.id, event)) |e| return e;
    if (commit(&c, false)) |e| return e;
    if (event) sendEvent(f, kms.flipEvent(v.user_data, kms.ID.CRTC, clock.nanos()));
    return null;
}

/// Whether `f` has room for another event. Under `lock`, which every
/// event is sent under: the room stays.
fn eventRoom(f: *File) bool {
    const held = f.ev_lock.acquire();
    defer f.ev_lock.release(held);
    return f.events.count < f.events.ring.len;
}

fn sendEvent(f: *File, e: uapi.EventVblank) void {
    const held = f.ev_lock.acquire();
    defer f.ev_lock.release(held);
    if (!f.events.push(e)) return;
    f.version += 1;
    _ = f.readers.endAll(0);
    f.source.changed();
}

/// `DIRTYFB` (`drm_mode_dirtyfb_ioctl`, then
/// `drm_atomic_helper_dirtyfb`): a commit of the plane, if it shows the
/// framebuffer, with the rectangles as its damage (all of it for none),
/// so they are copied to the screen. `EINVAL` for a rectangle that is
/// none, as any damage.
fn dirtyFb(v: *uapi.FbDirtyCmd) ?E {
    const fb = fbById(v.fb_id) orelse return .NOENT;
    if ((v.num_clips == 0) != (v.clips_ptr == 0)) return .INVAL;
    const flags = v.flags & uapi.FB_DIRTY.FLAGS;
    const copy = flags & uapi.FB_DIRTY.ANNOTATE_COPY != 0;
    if (copy and v.num_clips % 2 != 0) return .INVAL;
    if (v.num_clips > uapi.FB_DIRTY.MAX_CLIPS) return .INVAL;
    // Of a copy's pairs, the first of each (as Linux takes them).
    const step: usize = if (copy) 2 else 1;
    const rects = heap.allocator.alloc(uapi.ModeRect, v.num_clips / step) catch return .NOMEM;
    defer heap.allocator.free(rects);
    for (rects, 0..) |*r, i| {
        var clip: uapi.ClipRect = .{};
        uaccess.copyFromUser(std.mem.asBytes(&clip), v.clips_ptr + i * step * @sizeOf(uapi.ClipRect)) catch return .FAULT;
        r.* = .{ .x1 = clip.x1, .y1 = clip.y1, .x2 = clip.x2, .y2 = clip.y2 };
    }
    var c = kms.Commit.init(&state);
    if (state.fb == fb.id) c.dirty(if (rects.len != 0) std.mem.sliceAsBytes(rects) else null);
    return commit(&c, false);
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

/// `SETPLANE` on the one plane, the primary (`drm_mode_setplane`, then
/// `drm_atomic_helper_update_plane` or `drm_atomic_helper_disable_plane`):
/// a commit of the plane, so only the whole screen, unscaled, on a CRTC
/// that is enabled, and turned off only when the CRTC is.
fn setPlane(v: *uapi.SetPlane) ?E {
    if (v.plane_id != kms.ID.PLANE) return .NOENT;
    var c = kms.Commit.init(&state);
    if (v.fb_id == 0) {
        c.disablePlane(true);
        return commit(&c, false);
    }
    const fb = fbById(v.fb_id) orelse return .NOENT;
    if (!findCrtc(v.crtc_id)) return .NOENT;
    // `__setplane_check`.
    if (!kms.planeTakes(fb.format, uapi.FORMAT_MOD_LINEAR)) return .INVAL;
    if (kms.checkCrtcCoords(v.crtc_x, v.crtc_y, v.crtc_w, v.crtc_h)) |e| return e;
    if (kms.checkSrc(v.src_x, v.src_y, v.src_w, v.src_h, fb.width, fb.height)) |e| return e;
    c.updatePlane(fb.id, v);
    return commit(&c, false);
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
