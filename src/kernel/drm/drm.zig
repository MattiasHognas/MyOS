//! The display through Linux's DRM uAPI: `/dev/dri/card0`, a mode-setting
//! device whose one output is the firmware's framebuffer, as Linux's
//! `simpledrm` makes one of it, or whose outputs are a virtio-gpu's, as
//! Linux's `virtio_gpu` makes them (the device's side: `pcgpu.zig`, whose
//! driver is a process, `drivers/virtio_gpu.zig`;
//! a plane, a CRTC, an encoder and a connector for each output, with the
//! modes of its EDID). What a compositor's DRM backend and libdrm's
//! `modetest` call is here: the device's objects (for the firmware's
//! screen one plane, one CRTC, one encoder, one connector with one mode),
//! their properties, dumb buffers mapped into programs, framebuffers made
//! of them, property blobs, atomic commits (`DRM_IOCTL_MODE_ATOMIC`) and
//! the legacy calls beside them (`SETCRTC`, `PAGE_FLIP`, `SETPLANE`,
//! `DIRTYFB`), the events of both read from the descriptor, and DRM
//! master. The rules of each call are in `kms.zig`, the structures in
//! `uapi.zig`.
//!
//! ## One state, changed by commits
//!
//! What each output shows is one state (`states`, a `kms.State` each). An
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
//! A virtio-gpu's output is shown as Linux's driver shows it, with no
//! copy: each dumb buffer is a resource of the device's, its pages (all
//! made, and held while it is) the resource's memory, and a commit has
//! the output show the framebuffer's resource, the host take the part
//! of it the commit says was written and show that (`showVirtio`). So a
//! framebuffer there has its buffer's rows and lies inside it, and dumb
//! buffers are of 32 bits a pixel, as on Linux.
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
//! (The firmware's screen only: a virtio-gpu's outputs are DRM's alone,
//! and the console stays on the firmware's screen.)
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
//! ## The render node
//!
//! A virtio-gpu with a 3D side has a render node beside the card
//! (`/dev/dri/renderD128`, minor 128): a file of it is one of the
//! device's as a file of the card is, but makes only the calls Linux
//! marks `DRM_RENDER_ALLOW` (`kms.renderAllowed`; the rest `EACCES`),
//! needs no authentication and is never master.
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
const pmm = @import("../pmm.zig");
const uevent = @import("../uevent.zig");
const sync_file = @import("../sync_file.zig");
pub const gpu_account = @import("gpu_account.zig");
pub const bar_mem = @import("bar_mem.zig");
const vfs = @import("../vfs.zig");
const pcnode = @import("../pcnode.zig");
const served = @import("served.zig");
pub const syncobj = @import("syncobj.zig");
const syncobj_core = @import("syncobj_core.zig");

const log = std.log.scoped(.drm);

/// Linux's major for DRM's nodes; the primary node of card `n` is minor `n`.
pub const MAJOR = 226;
/// The minor of card 0's render node (`/dev/dri/renderD128`).
pub const RENDER_MINOR = 128;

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
    /// On a virtio-gpu, the device's resource it is (0: none yet), of
    /// `res_width` by `res_height` pixels in rows of `res_width * 4`
    /// bytes, and the pages of its memory, held for the device.
    resource: u32 = 0,
    res_width: u32 = 0,
    res_height: u32 = 0,
    pinned: []u64 = &.{},
    /// A 3D resource (`VIRTGPU_RESOURCE_CREATE`): its picture is the
    /// host's, drawn there by a context, and nothing is sent from its
    /// memory when it is shown.
    host_picture: bool = false,
    /// A blob resource (`VIRTGPU_RESOURCE_CREATE_BLOB`): where its memory
    /// is (`VIRTGPU_BLOB_MEM_*`, 0 for none) and what it is for. One of
    /// the host's alone has no memory of the guest's (`mem` stands only
    /// for the buffer, as a `dma-buf` names it); mappable, its memory of
    /// the host's is shown in the device's host-visible region (`host`),
    /// and that is what `mmap` maps.
    blob_mem: u32 = 0,
    blob_flags: u32 = 0,
    host: ?*HostMap = null,
    /// The fence of the last command stream that named it, held: what
    /// `VIRTGPU_WAIT` waits for (Linux's reservation of the buffer).
    fence: ?*sync_file.Fence = null,
    /// The process it is charged to (`gpu_account.zig`), by its size:
    /// the one that made it, or that a driver process first gave it to
    /// (`served.zig`). Null for one made around a `dma-buf`.
    account: ?*gpu_account.Account = null,
    /// A buffer a driver that is a process made (`served.zig`): the DRM
    /// node it is of, the driver's id for it and the attach it was made
    /// under (null: the kernel's own, or one no driver knows).
    node: ?*pcnode.Node = null,
    driver_id: u64 = 0,
    generation: u32 = 0,
    /// Such a buffer in the device's own memory, held as a user: what
    /// `mmap` maps and a `dma-buf` of it is (`mem` only stands for it),
    /// until the driver takes it back.
    bar: ?*bar_mem.BarMem = null,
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
    /// Opened by the render node: the render calls alone, never master.
    render: bool = false,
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
    /// Its context of the host's renderer on a virtio-gpu with a 3D side (0:
    /// none yet; made at the first call that needs it, as Linux's
    /// `virtio_gpu_create_context`), the capability set it is of (0:
    /// virgl's) and its rings, as `CONTEXT_INIT` chose them. Under `lock`.
    ctx_id: u32 = 0,
    ctx_capset: u32 = 0,
    ctx_rings: u32 = 0,
    /// The device's generation its context was made in (`Virgl.generation`):
    /// in a later one it is lost, and the file's 3D calls `ECANCELED`, as
    /// they are once the context is reset for hanging the GPU (`ctxLost`).
    ctx_gen: u32 = 0,
    /// The contexts the device had reset (`Virgl.resets`) when this one
    /// was last known to be the device's: looked at again only once
    /// that changes.
    ctx_resets: u64 = 0,
    /// The first of the fence timelines of its rings (one for each), as
    /// `CONTEXT_INIT` made them (0: none).
    fence_ctx: u64 = 0,
    /// Moves on with each event: an edge for `epoll`.
    /// Of a DRM node a driver that is a process serves (`served.zig`):
    /// its open file of the node, whose requests are forwarded.
    served: ?*pcnode.File = null,
    /// Its handles on sync objects (`syncobj.zig`), on a device that has
    /// them.
    syncobjs: syncobj.Table = .{},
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
    /// A connector's EDID, which the kernel holds while it is.
    edid: bool = false,
};

// The device. There is one: made at boot from the firmware's
// framebuffer (`init`), and made a virtio-gpu instead if one is found
// (`useVirtioGpu`).

/// What shows the device's pictures: the firmware's framebuffer, as
/// `simpledrm`; or virtio-gpu, whose driver takes them (`VirtioOps`).
const Backend = enum { firmware, virtio };

var present = false;
var backend: Backend = .firmware;
/// The firmware's framebuffer: its size, its pixels.
var screen: kms.Screen = .{ .width = 0, .height = 0 };
var pixels: [*]u8 = undefined;
var screen_pitch: usize = 0;

/// What the driver says it is and its device's name (`GET_UNIQUE`).
var driver: *const kms.Driver = &kms.simpledrm;
var unique_name: []const u8 = kms.UNIQUE;
/// How many outputs it has: one plane, CRTC, encoder and connector each.
var heads: u8 = 1;

pub var lock: Mutex = .{};
var master: kms.Master = .{};
pub var files: std.ArrayListUnmanaged(*File) = .empty;
pub var gems: std.ArrayListUnmanaged(*Gem) = .empty;
/// The framebuffers, newest first (Linux's lists them so).
var fbs: std.ArrayListUnmanaged(*Fb) = .empty;
var blobs: std.ArrayListUnmanaged(*Blob) = .empty;
pub var next_offset: u64 = OFFSET_START;

/// What each output shows. Changed by `commit` alone (and the
/// connector's `DPMS` in it by the legacy call that sets it, and its
/// EDID by the driver).
var states: [kms.MAX_HEADS]kms.State = blk: {
    var s: [kms.MAX_HEADS]kms.State = undefined;
    for (&s, 0..) |*one, i| one.* = .{ .head = i };
    break :blk s;
};
/// Whether DRM has the firmware's screen now (the console has left it).
var showing = false;

/// What the driver of a virtio-gpu says of an output: whether something
/// is on it, the size the host gives it, its modes (its EDID's, or those
/// made without one), and the EDID.
pub const Output = struct {
    connected: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    mm_width: u32 = 0,
    mm_height: u32 = 0,
    /// The kernel's memory, the device's: replaced whole by `outputsChanged`.
    modes: []uapi.ModeInfo = &.{},
    edid: []u8 = &.{},
};
var outputs: [kms.MAX_HEADS]Output = @splat(.{});

/// A rectangle of a resource, in pixels.
pub const Rect = struct { x: u32 = 0, y: u32 = 0, width: u32 = 0, height: u32 = 0 };

/// What DRM asks of a virtio-gpu's driver, under `lock`. As Linux's
/// driver has it, each dumb buffer is a resource of the device's with the
/// buffer's pages as its memory, and an output shows a framebuffer's
/// resource itself: nothing is copied.
pub const VirtioOps = struct {
    /// A resource of `width` by `height` (`XRGB8888`, rows of `width`
    /// pixels) whose memory is the pages at `pages` (physical, in
    /// order, held while it is). Its number, or 0 if it could not be made.
    create: *const fn (width: u32, height: u32, pages: []const u64) u32,
    /// Resource `id` gone; no output shows it.
    destroy: *const fn (id: u32) void,
    /// Output `head` to show the rectangle `r` of resource `id` (0: nothing).
    scanout: *const fn (head: u8, id: u32, r: Rect) void,
    /// The rectangle `r` of resource `id` (rows of `stride` bytes) from
    /// its memory to the host's picture of it.
    transfer: *const fn (id: u32, r: Rect, stride: u32) void,
    /// The rectangle `r` of resource `id` shown anew wherever it is shown.
    flush: *const fn (id: u32, r: Rect) void,
    /// The card's last open file is closed (nothing may be waited for).
    unheld: *const fn () void,
};

var virtio_ops: ?*const VirtioOps = null;

/// A capability set of a virtio-gpu's 3D side: its number, its newest
/// version, how large its data is.
pub const Capset = struct { id: u32, max_version: u32, max_size: u32 };

/// A 3D resource as `VIRTGPU_RESOURCE_CREATE` asks for it (Gallium's
/// terms, which the host's renderer takes as they are).
pub const Resource3d = struct {
    target: u32,
    format: u32,
    bind: u32,
    width: u32,
    height: u32,
    depth: u32,
    array_size: u32,
    last_level: u32,
    nr_samples: u32,
    flags: u32,
};

/// A box of a resource moved between its memory and the host's.
pub const Transfer3d = struct {
    x: u32,
    y: u32,
    z: u32,
    w: u32,
    h: u32,
    d: u32,
    level: u32,
    offset: u64,
    stride: u32,
    layer_stride: u32,
};

/// What DRM asks of a virtio-gpu's 3D side, under `lock`. Every file has
/// a context of its own on the host, and each resource the file has a
/// handle on is attached to that context, and no other: the host's
/// renderer finds a resource a command names only among those attached
/// to the context that sent it, so a program cannot name another's.
pub const Virgl = struct {
    /// Whether a context of a chosen capability set can be made.
    context_init: *const bool,
    capsets: *const fn () []const Capset,
    /// The data of a capability set at a version into `out`.
    getCapset: *const fn (id: u32, version: u32, out: []u8) bool,
    ctxCreate: *const fn (ctx: u32, capset: u32, name: []const u8) bool,
    ctxDestroy: *const fn (ctx: u32) void,
    /// Whether context `ctx`, made and not destroyed, is no longer the
    /// device's: reset for hanging the GPU, or lost with its driver.
    ctxLost: *const fn (ctx: u32) bool,
    /// How many contexts the device has reset for hanging it, read with
    /// no lock.
    resets: *const fn () u64,
    ctxAttach: *const fn (ctx: u32, id: u32, attach: bool) void,
    /// A 3D resource with the pages at `pages` its memory; its number,
    /// or 0 if the host refused it.
    create3d: *const fn (p: Resource3d, pages: []const u64) u32,
    transfer3d: *const fn (ctx: u32, to_host: bool, id: u32, t: Transfer3d) bool,
    /// A command stream of `size` bytes in the pages at `pages` (the
    /// driver's from then on, if it was sent), on ring `ring` of the
    /// context (null: the device's one timeline), with `fence` signalled
    /// once the host has done it. Not waited for. `fence` comes without
    /// its number: it is given one (`nextFenceSeqno`) under the lock the
    /// stream is queued with.
    submit: *const fn (ctx: u32, ring: ?u8, pages: []const u64, size: u32, fence: *sync_file.Fence) bool,
    maxSubmitPages: *const fn () usize,
    /// Whether the device makes blob resources, and has a host-visible
    /// region to show the host's memory of one in.
    resource_blob: *const bool,
    host_visible: *const bool,
    /// The size of the host-visible region, in bytes.
    host_visible_size: *const u64,
    /// A blob resource as `b` says, in context `ctx`, the pages at
    /// `pages` its memory (none for a blob of the host's alone); its
    /// number, or 0 if the host refused it.
    createBlob: *const fn (ctx: u32, b: BlobParams, pages: []const u64) u32,
    /// Blob `id`'s memory of the host's, `size` bytes, shown in a place
    /// of the host-visible region given to it alone; null if there is no
    /// place or the host refused.
    mapBlob: *const fn (id: u32, size: u64) ?*HostMap,
    /// A blob resource gone (one not mapped): unreferenced, no backing
    /// detached (the host lets go of it with the resource).
    destroyBlob: *const fn (id: u32) void,
    /// Nothing holds `m` any more: its place unmapped, the resource
    /// unreferenced and the place given back, later, by the driver's
    /// thread. Called from any context, with any lock held.
    dropMapped: *const fn (m: *HostMap) void,
    /// The device's generation: each start of its driver is one, and what
    /// the host's renderer held (contexts, 3D resources) is lost with the
    /// one it was made in.
    generation: *const fn () u32,
};

/// A blob resource as `VIRTGPU_RESOURCE_CREATE_BLOB` asks for it.
pub const BlobParams = struct { mem: u32, flags: u32, id: u64, size: u64 };

/// A blob's memory of the host's, shown to the guest in a place of the
/// device's host-visible region that is its alone (as Linux's
/// `virtio_gpu_object_vram`): the buffer holds it, and so does every
/// mapping of it, and the place is unmapped and given back only when the
/// last of them goes. The resource goes with it: until then a program
/// may still reach the host's memory through a mapping.
pub const HostMap = struct {
    refs: std.atomic.Value(u32) = .init(1),
    resource: u32,
    /// Where it is in the region, and in the guest's physical memory.
    offset: u64,
    phys: u64,
    size: u64,
    /// The page-table bits of its memory type, as the host's `map_info`
    /// asks (cached, uncached or write-combining).
    cache: u64,
    /// For the driver's list of those to unmap.
    next: ?*HostMap = null,
    /// The process its place is charged to (`gpu_account.zig`).
    account: ?*gpu_account.Account = null,

    fn retain(m: *HostMap) void {
        _ = m.refs.fetchAdd(1, .monotonic);
    }

    fn put(m: *HostMap) void {
        if (m.refs.fetchSub(1, .acq_rel) == 1) {
            if (m.account) |a| gpu_account.uncharge(a, .visible, m.size);
            m.account = null;
            virgl.?.dropMapped(m);
        }
    }
};

/// What a mapping of a blob's host memory maps: the `HostMap`, held by
/// each region of it. One for each node, for `/proc/<pid>/maps`.
const host_map_ops = hostMapOps("/dev/dri/card0");
const host_map_render_ops = hostMapOps("/dev/dri/renderD128");

fn hostMapOps(comptime path: []const u8) vfs.Ops {
    const S = struct {
        fn name(_: u64) []const u8 {
            return path;
        }
    };
    return .{ .read = noRead, .map_page = noPage, .hold_map = holdHostMap, .device_page = hostPage, .device_path = S.name };
}

fn noRead(_: *const vfs.Node, _: u64, _: []u8) usize {
    return 0;
}

fn noPage(_: *const vfs.Node, _: u64) vfs.MapError!u64 {
    return error.PastEnd; // (a device's region is faulted by `device_page`)
}

fn holdHostMap(n: *const vfs.Node, take: bool, _: bool) void {
    const m: *HostMap = @ptrFromInt(n.ctx);
    if (take) m.retain() else m.put();
}

fn hostPage(ctx: u64, offset: u64) ?vfs.DevicePage {
    const m: *HostMap = @ptrFromInt(ctx);
    if (offset >= m.size) return null;
    return .{ .phys = m.phys + (offset & ~@as(u64, 4095)), .cache = m.cache };
}

var virgl: ?*const Virgl = null;

/// The virtio-gpu has a 3D side, as `v` drives it. At boot, after
/// `useVirtioGpu`.
pub fn useVirgl(v: *const Virgl) void {
    lock.lock();
    defer lock.unlock();
    virgl = v;
}
/// What each output of a virtio-gpu shows: the resource (0: none) and
/// the rectangle of it, and the buffer it is.
const Scanned = struct { id: u32 = 0, r: Rect = .{}, gem: ?*Gem = null };
var scanned: [kms.MAX_HEADS]Scanned = @splat(.{});
/// The card in `/sys`, for a virtio-gpu.
var pci_card: kms.PciCard = .{};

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
    firmware_present = true;
}

/// Why `useVirtioGpu` made no card.
pub const UseError = error{
    /// A program has the firmware's card open, and the switch was not
    /// to go ahead under it.
    Busy,
    /// The card's entries in `/sys` could not be made.
    NoRoom,
};

/// The device a virtio-gpu, the firmware's framebuffer left to the
/// console (as Linux's virtio-gpu takes the place of `simpledrm`): with
/// `n` outputs as `ops` drives them, the PCI device at `bus`:`slot`.
/// `function` with `ids`, the virtio device numbered `virtio`, with a
/// render node in `/sys` if `render` (its 3D side, which `useVirgl` then
/// gives). `outputsChanged` then says what the outputs are. With
/// `under_programs`, as Linux unplugs `simpledrm`, a program that has
/// the firmware's card open finds it another's (the display's driver
/// the kernel started); without, the switch is `Busy` then (a driver
/// run by hand, which announced it with `beginSwitch`).
pub fn useVirtioGpu(ops: *const VirtioOps, n: u8, bus: u8, slot: u8, function: u8, ids: kms.PciIds, virtio: u32, render: bool, under_programs: bool) UseError!void {
    lock.lock();
    defer lock.unlock();
    defer switching = false;
    if (!under_programs and firmwareOpens() != 0) return error.Busy;
    pci_card.build(bus, slot, function, ids, virtio, n, render) catch return error.NoRoom;
    virtio_ops = ops;
    heads = n;
    backend = .virtio;
    driver = &kms.virtio_gpu;
    unique_name = pci_card.slot;
    present = true;
}

/// The firmware's card is about to become the display of a driver run
/// by hand (`useVirtioGpu` follows, or `endSwitch`): false, and nothing
/// changed, while a program has it open, whose framebuffers and mode
/// are of the firmware's card (Linux unplugs `simpledrm` under its
/// programs, and so does the driver the kernel starts; one run by hand
/// is refused, and tries again once they are gone). Until the switch is
/// over the card is `ENODEV` to open.
pub fn beginSwitch() bool {
    lock.lock();
    defer lock.unlock();
    if (backend != .firmware) return true;
    if (firmwareOpens() != 0) return false;
    switching = true;
    return true;
}

/// The switch `beginSwitch` announced does not come.
pub fn endSwitch() void {
    lock.lock();
    defer lock.unlock();
    switching = false;
}

/// The card `useVirtioGpu` made of `ops` is the firmware's again (its
/// driver, run by hand, is gone): false, and nothing changed, while a
/// program has the card open or holds a buffer that is a resource of
/// the device's, or the card has a 3D side. Every output is off by
/// then (a framebuffer goes with its file), so nothing is asked of the
/// driver.
pub fn dropVirtioGpu(ops: *const VirtioOps) bool {
    lock.lock();
    defer lock.unlock();
    if (backend != .virtio or virtio_ops != ops) return false;
    if (firmwareOpens() != 0 or @atomicLoad(?*const Virgl, &virgl, .acquire) != null) return false;
    for (gems.items) |g| if (g.resource != 0) return false;
    for (scanned[0..heads]) |s| if (s.id != 0) return false;
    for (0..heads) |h| {
        // What the state holds (a mode's blob) let go of.
        var off = kms.Commit.init(&states[h]);
        off.allOff();
        if (commit(&off, false) != null) if (blobById(states[h].mode_blob)) |b| putBlob(b);
        if (blobById(states[h].edid_blob)) |b| putBlob(b);
        states[h] = .{ .head = @intCast(h) };
        heap.allocator.free(outputs[h].modes);
        heap.allocator.free(outputs[h].edid);
        outputs[h] = .{};
    }
    virtio_ops = null;
    heads = 1;
    backend = .firmware;
    driver = &kms.simpledrm;
    unique_name = kms.UNIQUE;
    present = firmware_present;
    return true;
}

/// Whether the firmware gave a framebuffer DRM's card can be (`init`).
var firmware_present = false;

/// Whether the card is the firmware's still (tests).
pub fn isFirmware() bool {
    lock.lock();
    defer lock.unlock();
    return backend == .firmware;
}

/// How many open files the card itself has (not a served node's). Under
/// `lock`.
fn firmwareOpens() usize {
    var n: usize = 0;
    for (files.items) |f| {
        if (f.served == null) n += 1;
    }
    return n;
}

var switching = false;

/// What a virtio-gpu's outputs are now (`list`, one for each; their
/// modes and EDIDs are the kernel's memory, and DRM's from here on):
/// connected or not, their modes and EDIDs replaced. With no lock held.
/// With `announce` (a change, from the driver's thread), the card's
/// hotplug event is sent then, as Linux's `drm_kms_helper_hotplug_event`
/// sends it, for the compositor to look again.
pub fn outputsChanged(list: []const Output, announce: bool) void {
    {
        lock.lock();
        defer lock.unlock();
        for (list[0..@min(list.len, heads)], 0..) |o, h| {
            const old = outputs[h];
            heap.allocator.free(old.modes);
            heap.allocator.free(old.edid);
            outputs[h] = o;
            // The connector's `EDID` property: a blob of the kernel's.
            const s = &states[h];
            if (blobById(s.edid_blob)) |b| putBlob(b);
            s.edid_blob = 0;
            if (o.edid.len != 0) {
                if (createBlob(null, o.edid.len)) |b| {
                    @memcpy(b.data, o.edid);
                    b.refs = 1;
                    b.edid = true;
                    s.edid_blob = b.id;
                } else |_| {}
            }
        }
    }
    if (announce) hotplugEvent();
}

/// `drm_sysfs_hotplug_event`: the card changed, `HOTPLUG=1`.
fn hotplugEvent() void {
    const devpath = if (backend == .virtio) pci_card.devpath_card else kms.DEVPATH_CARD;
    const card = std.fmt.comptimePrint("MAJOR={d}\nMINOR=0\nDEVNAME=dri/card0\nDEVTYPE=drm_minor\n", .{MAJOR});
    // Counted before it is sent: who hears the event finds it counted.
    _ = @atomicRmw(u64, &hotplugs, .Add, 1, .release);
    uevent.send(.{ .action = .change, .devpath = devpath, .subsystem = "drm", .synth = "HOTPLUG=1\x00", .device = card, .seqnum = 0 }) catch |e| log.warn("the hotplug event was not sent: {s}", .{@errorName(e)});
}

/// How many hotplug events have been sent (tests).
pub var hotplugs: u64 = 0;

/// Whether there is a device (its node, its entries in `/sys`).
pub fn isPresent() bool {
    return present;
}

/// The firmware's screen's size (tests).
pub fn screenSize() kms.Screen {
    return screen;
}

/// What output `head` may show: the firmware's one size, or any size of
/// virtio-gpu's (`kms.Screen.any_size`), the host's size of the output
/// the one it prefers.
fn screenOf(head: usize) kms.Screen {
    if (backend == .firmware) return screen;
    return .{ .width = outputs[head].width, .height = outputs[head].height, .any_size = true };
}

/// Output `head`'s connector's DPMS state's name, for its `dpms` in `/sys`.
pub fn dpmsName(head: usize) []const u8 {
    lock.lock();
    defer lock.unlock();
    return if (states[head].dpms == uapi.DPMS.ON) "On" else "Off";
}

/// Whether output `head`'s connector is on its CRTC, for its `enabled`
/// in `/sys`.
pub fn enabled(head: usize) bool {
    lock.lock();
    defer lock.unlock();
    return states[head].conn_crtc;
}

/// Whether something is on output `head`'s connector.
fn connected(head: usize) bool {
    return backend == .firmware or outputs[head].connected;
}

/// The text of a file of the card's in `/sys` (`kms.SysFile`, by its
/// number): DRM's version, the card's device number and its `uevent`,
/// each connector's state, and the platform device's `uevent` and
/// `modalias`, or the PCI device's and the virtio device's files, as
/// Linux's sysfs has them.
pub fn sysText(which: u8) error{OutOfMemory}![]u8 {
    const a = heap.allocator;
    const f = kms.fileOf(@fromBackingInt(@intCast(which)));
    const h = f.head;
    if (h >= heads) return a.dupe(u8, "");
    const ids = pci_card.ids;
    return switch (f.kind) {
        .version => a.dupe(u8, "drm 1.1.0 20060810\n"),
        .card_dev => std.fmt.allocPrint(a, "{d}:0\n", .{MAJOR}),
        .card_uevent => std.fmt.allocPrint(a, "MAJOR={d}\nMINOR=0\nDEVNAME=dri/card0\nDEVTYPE=drm_minor\n", .{MAJOR}),
        .render_dev => std.fmt.allocPrint(a, "{d}:{d}\n", .{ MAJOR, RENDER_MINOR }),
        .render_uevent => std.fmt.allocPrint(a, "MAJOR={d}\nMINOR={d}\nDEVNAME=dri/renderD128\nDEVTYPE=drm_minor\n", .{ MAJOR, RENDER_MINOR }),
        .status => a.dupe(u8, if (present and connected(h)) "connected\n" else "disconnected\n"),
        .enabled => a.dupe(u8, if (enabled(h)) "enabled\n" else "disabled\n"),
        .dpms => std.fmt.allocPrint(a, "{s}\n", .{dpmsName(h)}),
        .modes => modesText(h),
        .edid => blk: {
            lock.lock();
            defer lock.unlock();
            break :blk a.dupe(u8, outputs[h].edid);
        },
        // What the driver core and the platform bus say of the device
        // (`dev_uevent`, `platform_uevent`): its driver, and the alias
        // a module for it is found by, which libdrm takes the device's
        // name from when it has no device tree's (`drmParseOFBusInfo`).
        .platform_uevent => a.dupe(u8, "DRIVER=" ++ kms.PLATFORM_DRIVER ++ "\nMODALIAS=platform:" ++ kms.PLATFORM_DRIVER ++ "\n"),
        .platform_modalias => a.dupe(u8, "platform:" ++ kms.PLATFORM_DRIVER ++ "\n"),
        // A connector has no device number: only its type (`drm_sysfs.c`).
        .connector_uevent => a.dupe(u8, "DEVTYPE=drm_connector\n"),
        // The PCI device's (`pci_uevent`, `pci-sysfs.c`), and the virtio
        // device's (`virtio_uevent`, `virtio.c`).
        .pci_uevent => std.fmt.allocPrint(a, "DRIVER=virtio-pci\nPCI_CLASS={X}\nPCI_ID={X:0>4}:{X:0>4}\nPCI_SUBSYS_ID={X:0>4}:{X:0>4}\nPCI_SLOT_NAME={s}\nMODALIAS=pci:v{X:0>8}d{X:0>8}sv{X:0>8}sd{X:0>8}bc{X:0>2}sc{X:0>2}i{X:0>2}\n", .{
            ids.class,                     ids.vendor, ids.device,           ids.subsystem_vendor, ids.subsystem_device,                pci_card.slot,
            ids.vendor,                    ids.device, ids.subsystem_vendor, ids.subsystem_device, @as(u8, @truncate(ids.class >> 16)), @as(u8, @truncate(ids.class >> 8)),
            @as(u8, @truncate(ids.class)),
        }),
        .pci_vendor => std.fmt.allocPrint(a, "0x{x:0>4}\n", .{ids.vendor}),
        .pci_device => std.fmt.allocPrint(a, "0x{x:0>4}\n", .{ids.device}),
        .pci_subsystem_vendor => std.fmt.allocPrint(a, "0x{x:0>4}\n", .{ids.subsystem_vendor}),
        .pci_subsystem_device => std.fmt.allocPrint(a, "0x{x:0>4}\n", .{ids.subsystem_device}),
        .pci_class => std.fmt.allocPrint(a, "0x{x:0>6}\n", .{ids.class}),
        .pci_revision => std.fmt.allocPrint(a, "0x{x:0>2}\n", .{ids.revision}),
        // The virtio device's ID (16, a GPU) and its vendor's.
        .virtio_uevent => std.fmt.allocPrint(a, "DRIVER=virtio_gpu\nMODALIAS=virtio:d{X:0>8}v{X:0>8}\n", .{ VIRTIO_ID_GPU, ids.vendor }),
        .virtio_vendor => std.fmt.allocPrint(a, "0x{x:0>4}\n", .{ids.vendor}),
        .virtio_device => std.fmt.allocPrint(a, "0x{x:0>4}\n", .{VIRTIO_ID_GPU}),
        _ => a.dupe(u8, ""),
    };
}

/// virtio's number for a GPU.
const VIRTIO_ID_GPU = 16;

/// A connector's `modes` in `/sys`: one line for each, its name.
fn modesText(h: usize) error{OutOfMemory}![]u8 {
    const a = heap.allocator;
    if (!present) return a.dupe(u8, "");
    if (backend == .firmware) return std.fmt.allocPrint(a, "{d}x{d}\n", .{ screen.width, screen.height });
    lock.lock();
    defer lock.unlock();
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    if (outputs[h].connected) for (outputs[h].modes) |m| {
        try out.appendSlice(a, std.mem.sliceTo(&m.name, 0));
        try out.append(a, '\n');
    };
    return out.toOwnedSlice(a);
}

/// What `path` is below `/sys` of the card's (`kms.sysFind`); with no
/// device, only DRM's version.
pub fn sysFind(path: []const u8) error{NotFound}!?kms.SysNode {
    return kms.sysFindIn(path, present, if (backend == .virtio) &pci_card else null);
}

/// The next of the card's entries of the directory `dir` of `/sys`
/// (`kms.sysNext`).
pub fn sysNext(dir: []const u8, at: *u64) ?kms.SysEntry {
    return kms.sysNextIn(dir, at, present, if (backend == .virtio) &pci_card else null);
}

/// The device's directory below `/sys` of the file `which` (its
/// `DEVPATH`), and its subsystem, for a write of its `uevent`; null for
/// a file that is no device's `uevent`.
pub fn ueventDevice(which: u8) ?struct { devpath: []const u8, subsystem: []const u8 } {
    const f = kms.fileOf(@fromBackingInt(@intCast(which)));
    if (backend == .firmware) return switch (f.kind) {
        .card_uevent => .{ .devpath = kms.DEVPATH_CARD, .subsystem = "drm" },
        .connector_uevent => .{ .devpath = kms.DEVPATH_CONNECTOR, .subsystem = "drm" },
        .platform_uevent => .{ .devpath = kms.DEVPATH_PLATFORM, .subsystem = "platform" },
        else => null,
    };
    return switch (f.kind) {
        .card_uevent => .{ .devpath = pci_card.devpath_card, .subsystem = "drm" },
        .render_uevent => if (pci_card.render) .{ .devpath = pci_card.devpath_render, .subsystem = "drm" } else null,
        .connector_uevent => if (f.head < heads) .{ .devpath = pci_card.devpath_conn[f.head], .subsystem = "drm" } else null,
        .pci_uevent => .{ .devpath = pci_card.devpath_pci, .subsystem = "pci" },
        .virtio_uevent => .{ .devpath = pci_card.devpath_virtio, .subsystem = "virtio" },
        else => null,
    };
}

pub const OpenError = error{ NoDevice, OutOfMemory };

/// Whether the card has a render node: a virtio-gpu with a 3D side, the
/// one thing a render node is for here (a device that draws nothing but
/// what a program sends it has nothing to render with).
pub fn hasRenderNode() bool {
    return present and backend == .virtio and @atomicLoad(?*const Virgl, &virgl, .acquire) != null;
}

/// A new open file of the node of minor `minor`: the primary node's
/// master if none is; the render node's never.
pub fn open(minor: u32) OpenError!*File {
    const render = minor == RENDER_MINOR;
    if (!present or (minor != 0 and !render) or (render and !hasRenderNode())) return error.NoDevice;
    const t = thread.current();
    const f = try heap.allocator.create(File);
    f.* = .{ .render = render, .opener = .{ .id = @intFromPtr(f), .pid = if (t.process) |p| p.pid else 0 } };
    lock.lock();
    defer lock.unlock();
    if (switching) {
        heap.allocator.destroy(f);
        return error.NoDevice;
    }
    files.append(heap.allocator, f) catch {
        heap.allocator.destroy(f);
        return error.OutOfMemory;
    };
    if (render) return f;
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
    // Its context first: the host lets go of what was attached to it.
    if (f.ctx_id != 0) {
        virgl.?.ctxDestroy(f.ctx_id);
        f.ctx_id = 0;
    }
    for (f.handles.items) |h| putGem(h.gem);
    f.handles.deinit(heap.allocator);
    // The accounts its buffers let go of, if they hold nothing more.
    accounts.prune(heap.allocator);
    _ = master.closed(&f.opener);
    if (std.mem.indexOfScalar(*File, files.items, f)) |at| _ = files.orderedRemove(at);
    if (backend == .virtio and f.served == null and firmwareOpens() == 0) if (virtio_ops) |o| o.unheld();
    updateScreen();
    lock.unlock();
    syncobj.closeTable(&f.syncobjs);
    if (f.served) |pf| pcnode.close(pf);
    f.source.retire(freeFile);
}

/// `f` is taken back (`revoke.zig`, a seat manager's `myos_revoke`): no
/// longer master if it was, the screen the console's again if DRM had it
/// through it, and its readers woken (its calls are `ENODEV` from then
/// on). Its framebuffers, buffers and handles stay until it is closed,
/// as after `DROP_MASTER`, and so do its mappings of buffers.
pub fn revoked(f: *File) void {
    {
        lock.lock();
        defer lock.unlock();
        if (master.closed(&f.opener)) updateScreen();
    }
    const held = f.ev_lock.acquire();
    defer f.ev_lock.release(held);
    f.version += 1;
    _ = f.readers.endAll(0);
    f.source.changed();
}

fn freeFile(s: *readiness.Source) void {
    const f: *File = @fieldParentPtr("source", s);
    heap.allocator.destroy(f);
}

/// How many files, buffers, framebuffers and blobs there are (tests:
/// none are left once their programs have ended). The connectors' EDIDs,
/// which are the kernel's, are not counted.
pub const Counts = struct { files: usize, gems: usize, fbs: usize, blobs: usize };

pub fn counts() Counts {
    lock.lock();
    defer lock.unlock();
    var n: usize = 0;
    for (blobs.items) |b| n += @intFromBool(!b.edid);
    return .{ .files = files.items.len, .gems = gems.items.len, .fbs = fbs.items.len, .blobs = n };
}

/// Whether DRM has the screen.
pub fn isShowing() bool {
    return @atomicLoad(bool, &showing, .acquire);
}

/// The pixel at (`x`, `y`) of the screen (tests). Slow: the
/// framebuffer is write-combining.
pub fn pixelAt(x: u32, y: u32) u32 {
    if (!present or backend != .firmware or x >= screen.width or y >= screen.height) return 0;
    const p: *const volatile u32 = @ptrCast(@alignCast(pixels + y * screen_pitch + @as(usize, x) * 4));
    return p.*;
}

/// The pixel at (`x`, `y`) of what virtio-gpu's output `head` shows
/// (tests: the memory of the resource the host is told to show, where
/// the host reads it), and the size of it, width in the low half; 0 for
/// an output that shows nothing.
pub fn outputPixel(head: u8, x: u32, y: u32) u32 {
    lock.lock();
    defer lock.unlock();
    const s = scanned[head];
    const g = s.gem orelse return 0;
    if (x >= s.r.width or y >= s.r.height) return 0;
    const at = @as(u64, s.r.y + y) * g.res_width * 4 + @as(u64, s.r.x + x) * 4;
    const page = g.pinned[@intCast(at / 4096)];
    return @as(*const u32, @ptrCast(@alignCast(pmm.physToVirt(page) + at % 4096))).*;
}

pub fn outputSize(head: u8) u64 {
    lock.lock();
    defer lock.unlock();
    const s = scanned[head];
    if (s.id == 0) return 0;
    return s.r.width | @as(u64, s.r.height) << 32;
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

/// Whether DRM should have the firmware's screen: a master, and a plane
/// that has a framebuffer. A virtio-gpu's outputs are never the
/// console's.
fn wantsScreen() bool {
    return backend == .firmware and master.holder != null and states[0].fb != 0;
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

/// After a commit of output `head`: what the commit says is drawn anew
/// (`what`). On the firmware's screen, which changes hands first if it
/// should, all of it if DRM has only now taken it. Under `lock`.
fn show(head: u8, what: kms.Commit.Draw) void {
    if (backend == .virtio) return showVirtio(head, what);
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
                const a = kms.damageArea(&states[0], r) orelse continue;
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
    const state = &states[0];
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

/// After a commit of virtio-gpu's output `head`, as Linux's
/// `virtio_gpu_primary_plane_update`: if its CRTC is active and its plane
/// on it, the part of the framebuffer's resource the commit says sent to
/// the host (all of it for another framebuffer or rectangle than
/// before), the output told to show that resource if it showed another,
/// and the part flushed; if not, the output shows nothing. Whatever
/// master there is or is not. Under `lock`.
fn showVirtio(head: u8, what: kms.Commit.Draw) void {
    const ops = virtio_ops orelse return;
    const s = &states[head];
    const fb = fbById(s.fb);
    if (!s.enable or !s.active or !s.visible or fb == null or fb.?.gem.resource == 0) {
        if (scanned[head].id != 0) ops.scanout(head, 0, .{});
        scanned[head] = .{};
        return;
    }
    const g = fb.?.gem;
    const stride = g.res_width * 4;
    // Where the framebuffer begins in its buffer, and the part of it shown.
    const r: Rect = .{
        .x = (fb.?.offset % stride) / 4 + s.srcX(),
        .y = fb.?.offset / stride + s.srcY(),
        .width = s.mode.hdisplay,
        .height = s.mode.vdisplay,
    };
    const now: Scanned = .{ .id = g.resource, .r = r, .gem = g };
    const changed = !std.meta.eql(scanned[head], now);
    // A 3D resource's picture is the host's already: only flushed.
    if (g.host_picture) {
        if (changed) {
            ops.scanout(head, g.resource, r);
            scanned[head] = now;
        }
        return ops.flush(g.resource, r);
    }
    if (changed or what == .all) {
        ops.transfer(g.resource, r, stride);
    } else switch (what) {
        .nothing => return,
        .all => {},
        .damage => |data| {
            const size = @sizeOf(uapi.ModeRect);
            var i: usize = 0;
            while (i + size <= data.len) : (i += size) {
                const d = std.mem.bytesToValue(uapi.ModeRect, data[i..][0..size]);
                const a = kms.damageArea(s, d) orelse continue;
                const x1 = @min(a.x1, r.width);
                const y1 = @min(a.y1, r.height);
                if (a.x0 >= x1 or a.y0 >= y1) continue;
                const part: Rect = .{ .x = r.x + a.x0, .y = r.y + a.y0, .width = x1 - a.x0, .height = y1 - a.y0 };
                ops.transfer(g.resource, part, stride);
                ops.flush(g.resource, part);
            }
            return;
        },
    }
    if (changed) {
        ops.scanout(head, g.resource, r);
        scanned[head] = now;
    }
    ops.flush(g.resource, r);
}

/// Make buffer `g` a resource of the virtio-gpu's of `width` by `height`
/// pixels, its pages (all made now, as Linux's driver pins a dumb
/// buffer's) its memory. Whether it was made. Under `lock`.
fn makeResource(g: *Gem, width: u32, height: u32) bool {
    const ops = virtio_ops orelse return false;
    const n: usize = @intCast(std.math.divCeil(u64, g.size, 4096) catch unreachable);
    const pages = heap.allocator.alloc(u64, n) catch return false;
    memfd.pinPages(g.mem, pages) catch {
        heap.allocator.free(pages);
        return false;
    };
    const id = ops.create(width, height, pages);
    if (id == 0) {
        memfd.unpinPages(pages);
        heap.allocator.free(pages);
        return false;
    }
    g.resource = id;
    g.res_width = width;
    g.res_height = height;
    g.pinned = pages;
    return true;
}

/// Buffer `g`'s resource gone, taken off any output that shows it first,
/// and its pages let go of. Under `lock`.
fn dropResource(g: *Gem) void {
    if (g.resource == 0) return;
    const ops = virtio_ops.?;
    for (&scanned, 0..) |*s, h| {
        if (s.id != g.resource) continue;
        ops.scanout(@intCast(h), 0, .{});
        s.* = .{};
    }
    if (g.host) |m| {
        // The resource goes with the last mapping of its memory.
        g.host = null;
        m.put();
    } else if (g.blob_mem != 0) virgl.?.destroyBlob(g.resource) else ops.destroy(g.resource);
    memfd.unpinPages(g.pinned);
    heap.allocator.free(g.pinned);
    g.resource = 0;
    g.pinned = &.{};
}

/// Whether framebuffer `cmd` on buffer `g` can be shown by a virtio-gpu:
/// its rows the resource's, and all of it in the resource. A buffer
/// that has no resource (one made anew around a `dma-buf`'s memory) is
/// made one, its rows the framebuffer's. Under `lock`.
fn fbOnResource(cmd: *const uapi.FbCmd2, g: *Gem) bool {
    const pitch = cmd.pitches[0];
    const offset = cmd.offsets[0];
    if (pitch % 4 != 0 or offset % 4 != 0) return false;
    if (g.resource == 0) {
        const rows: u64 = g.size / pitch;
        if (rows == 0 or rows > std.math.maxInt(u32)) return false;
        if (!makeResource(g, pitch / 4, @intCast(rows))) return false;
        attachToHolders(g);
    }
    const stride = g.res_width * 4;
    if (pitch != stride) return false;
    const x = (offset % stride) / 4;
    const y = offset / stride;
    return @as(u64, x) + cmd.width <= g.res_width and @as(u64, y) + cmd.height <= g.res_height;
}

// Objects.

pub fn gemOf(f: *const File, handle: u32) ?*Gem {
    for (f.handles.items) |h| {
        if (h.id == handle) return h.gem;
    }
    return null;
}

/// A new handle of `f` on `g`, which takes a reference of its own.
pub fn addHandle(f: *File, g: *Gem) error{OutOfMemory}!u32 {
    // The lowest number free, as Linux's handles are given.
    var id: u32 = 1;
    while (gemOf(f, id) != null) id += 1;
    const first = handlesOn(f, g) == 0;
    try f.handles.append(heap.allocator, .{ .id = id, .gem = g });
    g.refs += 1;
    if (first) attach(f, g, true);
    return id;
}

/// `GEM_CLOSE`, `DESTROY_DUMB`: the handle goes (`EINVAL` for none).
pub fn deleteHandle(f: *File, handle: u32) ?E {
    for (f.handles.items, 0..) |h, i| {
        if (h.id != handle) continue;
        _ = f.handles.orderedRemove(i);
        if (handlesOn(f, h.gem) == 0) attach(f, h.gem, false);
        putGem(h.gem);
        return null;
    }
    return .INVAL;
}

/// How many handles `f` has on `g`.
fn handlesOn(f: *const File, g: *const Gem) usize {
    var n: usize = 0;
    for (f.handles.items) |h| n += @intFromBool(h.gem == g);
    return n;
}

/// `g`'s resource one `f`'s context may name, or no longer: a file's
/// context has the resources the file has handles on, as Linux's
/// `virtio_gpu_gem_object_open` and `_close` attach and detach them.
fn attach(f: *const File, g: *const Gem, on: bool) void {
    const v = virgl orelse return;
    if (f.ctx_id == 0 or g.resource == 0) return;
    v.ctxAttach(f.ctx_id, g.resource, on);
}

/// `g` was made a resource after files had handles on it: attached to
/// each of their contexts.
fn attachToHolders(g: *const Gem) void {
    for (files.items) |f| {
        if (handlesOn(f, g) != 0) attach(f, g, true);
    }
}

/// `f`'s context of the host's renderer, made if it has none yet, with
/// every resource it has a handle on attached. `ENOMEM` if the host
/// would not make it.
fn ensureContext(f: *File) ?E {
    const v = virgl orelse return .NODEV;
    if (f.ctx_id != 0) {
        if (f.ctx_gen != v.generation()) return .CANCELED;
        const resets = v.resets();
        if (resets == f.ctx_resets) return null;
        if (v.ctxLost(f.ctx_id)) return .CANCELED;
        f.ctx_resets = resets;
        return null;
    }
    var id: u32 = 1;
    while (for (files.items) |o| {
        if (o.ctx_id == id) break true;
    } else false) id += 1;
    f.ctx_resets = v.resets();
    const t = thread.current();
    if (!v.ctxCreate(id, f.ctx_capset, t.comm[0..t.comm_len])) return .NOMEM;
    f.ctx_id = id;
    f.ctx_gen = v.generation();
    for (f.handles.items, 0..) |h, i| {
        // Once for each buffer, at its first handle.
        const seen = for (f.handles.items[0..i]) |e| {
            if (e.gem == h.gem) break true;
        } else false;
        if (!seen) attach(f, h.gem, true);
    }
    return null;
}

/// What each process holds of the GPU's memory. Charged under `lock`.
var accounts: gpu_account.Table = .{};

/// The process a buffer made now is charged to: the caller's (0 for a
/// kernel thread).
fn callerPid() u64 {
    return if (thread.current().process) |p| p.pid else 0;
}

/// The most bytes of buffers the caller may hold: half of the machine's
/// memory, as `tmpfs` takes by default, so one program cannot take every
/// page the others draw with; less where its profile says less
/// (`limit gpu`).
pub fn memoryLimit() u64 {
    const half = pmm.totalPages() / 2 * pmm.PAGE_SIZE;
    const p = thread.current().process orelse return half;
    return @min(half, p.limits.max_gpu_bytes);
}

/// The most of the host-visible region one process's mapped blobs may
/// hold: half of it, so one program cannot take every place the others
/// map theirs in.
pub fn visibleLimit(v: *const Virgl) u64 {
    return v.host_visible_size.* / 2;
}

/// Buffer `g`, being made, charged to the caller by its size. `ENOMEM`
/// past the caller's limit (as Linux's GEM gives for memory it cannot
/// have), with nothing charged.
pub fn chargeGem(g: *Gem) ?E {
    g.account = accounts.charge(heap.allocator, callerPid(), .memory, g.size, memoryLimit()) catch return .NOMEM;
    return null;
}

/// How many processes hold some of the GPU's memory (tests: none once
/// their programs and buffers have gone).
pub fn accountsLive() usize {
    lock.lock();
    defer lock.unlock();
    return accounts.live();
}

pub fn putGem(g: *Gem) void {
    g.refs -= 1;
    if (g.refs != 0) return;
    // A driver's buffer: the driver told the last handle is gone (one in
    // its BAR when its `dma-buf`s and mappings are gone too: `drop`).
    if (g.node) |n| if (g.bar == null) pcnode.bufferGone(n, g.generation, g.driver_id);
    if (std.mem.indexOfScalar(*Gem, gems.items, g)) |at| _ = gems.orderedRemove(at);
    if (g.account) |a| gpu_account.uncharge(a, .memory, g.size);
    g.account = null;
    if (g.fence) |fence| sync_file.release(fence);
    dropResource(g);
    if (g.bar) |m| bar_mem.drop(m);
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
    return kms.lowestFree(used.items, kms.firstFree(heads));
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
    if (c.check(screenOf(c.new.head), Objects{})) |e| return e;
    if (test_only) return null;
    apply(c);
    return null;
}

/// Put the state a checked commit makes in its output's place, and show
/// it. Under `lock`.
fn apply(c: *kms.Commit) void {
    const h = c.new.head;
    const what = c.draw();
    const old_blob = states[h].mode_blob;
    states[h] = c.applied();
    if (states[h].mode_blob != old_blob) {
        if (blobById(states[h].mode_blob)) |b| b.refs += 1;
        if (blobById(old_blob)) |b| putBlob(b);
    }
    show(h, what);
}

/// The framebuffer at `at` taken away (`RMFB`, its file closed). On each
/// output whose plane shows it, the plane is turned off, and as a CRTC
/// is never enabled without its plane, all of that output with the plane
/// (`atomic_remove_fb`, which tries the plane alone first).
fn removeFb(at: usize) void {
    const fb = fbs.items[at];
    for (states[0..heads]) |*s| {
        if (s.fb != fb.id) continue;
        var plane = kms.Commit.init(s);
        plane.disablePlane(false);
        if (commit(&plane, false) != null) {
            var all = kms.Commit.init(s);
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
    if (kms.fixedOf(id, heads)) |o| return o.type;
    if (fbById(id) != null) return uapi.OBJECT.FB;
    return if (blobById(id) != null) uapi.OBJECT.BLOB else null;
}

/// The output whose object of type `t` is numbered `id`, or null.
fn headOf(id: u32, t: u32) ?u8 {
    const o = kms.fixedOf(id, heads) orelse return null;
    return if (o.type == t) o.head else null;
}

/// The output of the fixed object numbered `id`; 0 for another.
fn anyHead(id: u32) u8 {
    return if (kms.fixedOf(id, heads)) |o| o.head else 0;
}

fn findCrtc(id: u32) ?u8 {
    return headOf(id, uapi.OBJECT.CRTC);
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
    /// The memory of the `dma-buf` descriptor `fd` is, or the buffer in
    /// a device's memory it is of, held for the caller; `EBADF` for no
    /// descriptor, `EINVAL` for one that is no `dma-buf` (Linux's
    /// `dma_buf_get`).
    dmabuf: *const fn (fd: i32) Dmabuf,
    /// A new descriptor on `node` (a `dma-buf`'s), whose hold it takes:
    /// open for writing too if `writable`, closed by `execve` if
    /// `cloexec`. Its number, or the error (the hold given back then).
    install: *const fn (node: vfs.Node, writable: bool, cloexec: bool) Installed,
    /// The sync files' calls on the caller's descriptors: the fences of
    /// one, and a new descriptor of one.
    sync: sync_file.Descriptors,
    /// The sync objects' calls on them.
    syncobj: syncobj.Descriptors,

    pub const Dmabuf = union(enum) { mem: *memfd.Object, bar: *bar_mem.BarMem, err: E };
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
    if (f.served) |pf| {
        // A DRM node a driver serves: its range forwarded to the driver,
        // DRM's own requests here, all `ENODEV` once that driver ended.
        if (nr >= uapi.COMMAND_BASE and nr < uapi.COMMAND_END) return served.forward(f, pf, request, arg);
        if (!pcnode.current(pf)) return err(.NODEV);
    }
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
    if (syncobj_core.isSyncobj(nr)) {
        // The sync objects' calls, with no lock held (a wait sleeps):
        // `EOPNOTSUPP` on a device without them, as Linux answers for a
        // driver without `DRIVER_SYNCOBJ` (`simpledrm`). (On a node whose
        // driver has ended they are `ENODEV`, above, as every call on a
        // device unplugged; waits already made end as its fences do.)
        const e: ?E = if (!hasSyncobjs(f)) .OPNOTSUPP else syncobj.ioctl(&f.syncobjs, nr, k.ptr, fds.syncobj);
        uaccess.copyToUser(arg, k[0..sz.out]) catch return err(.FAULT);
        return if (e) |x| err(x) else 0;
    }
    var result: u64 = 0;
    // What crosses the lock: the descriptor a buffer or a fence comes in
    // by is looked up before it (and a fence that comes in waited for),
    // the one it leaves by made after it, and a wait for a buffer's
    // fence done after it.
    var prime: Prime = .{};
    defer prime.release();
    // The sync objects an `EXECBUFFER` names, held across the lock.
    var deps: Deps = .{};
    defer deps.finish();
    var looked_up: ?E = null;
    if (f.render and !kms.renderAllowed(nr)) {
        // `drm_ioctl_permit`: a render node's file makes the render
        // calls alone (`DRM_RENDER_ALLOW`).
        looked_up = .ACCES;
    } else if (nr == uapi.nrOf(uapi.IOCTL.PRIME_FD_TO_HANDLE)) switch (fds.dmabuf(as(uapi.PrimeHandle, k.ptr).fd)) {
        .mem => |m| prime.in = m,
        .bar => |m| prime.in_bar = m,
        .err => |e| looked_up = e,
    } else if (nr == uapi.nrOf(uapi.VIRTGPU.EXECBUFFER) and backend == .virtio) {
        const x = as(uapi.VirtgpuExecbuffer, k.ptr);
        looked_up = syncobjsIn(f, x, &deps);
        if (looked_up == null) looked_up = fenceIn(f, x, fds);
    } else if (nr == uapi.nrOf(uapi.IOCTL.MODE_ATOMIC)) {
        looked_up = fenceFds(as(uapi.Atomic, k.ptr), fds);
    }
    if (looked_up == null) {
        lock.lock();
        defer lock.unlock();
        // A render node's file needs no authentication (`DRM_AUTH` is
        // for primary nodes).
        if (kms.permit(what, master.isMaster(&f.opener), f.opener.authenticated or f.render)) |e| {
            result = err(e);
        } else if (call(f, nr, k.ptr, &prime)) |e| result = err(e);
    } else result = err(looked_up.?);
    if (result == 0) if (prime.out) |node| {
        const v = as(uapi.PrimeHandle, k.ptr);
        prime.out = null;
        switch (fds.install(node, v.flags & uapi.PRIME_FLAG.RDWR != 0, v.flags & uapi.PRIME_FLAG.CLOEXEC != 0)) {
            .fd => |fd| v.fd = fd,
            .err => |x| result = err(x),
        }
    };
    if (result == 0) if (prime.fence_out) |fence| {
        prime.fence_out = null;
        const x = as(uapi.VirtgpuExecbuffer, k.ptr);
        const made = sync_file.ofFence(fence);
        sync_file.release(fence);
        if (made) |s| switch (fds.sync.install(s)) {
            .fd => |fd| x.fence_fd = fd,
            .err => |e| result = err(e),
        } else |_| result = err(.NOMEM);
    };
    if (result == 0) if (prime.fence_post) |fence| deps.post(fence);
    if (result == 0) if (prime.wait) |fence| {
        result = waitBuffer(fence, prime.nowait);
    };
    uaccess.copyToUser(arg, k[0..sz.out]) catch return err(.FAULT);
    return result;
}

/// Whether `f`'s device has sync objects: a virtio-gpu's card and render
/// node (Linux's `virtio_gpu` has `DRIVER_SYNCOBJ` and
/// `DRIVER_SYNCOBJ_TIMELINE`), and a node a driver serves; not the
/// firmware's framebuffer, as `simpledrm` has none.
fn hasSyncobjs(f: *const File) bool {
    return f.served != null or backend == .virtio;
}

/// What a call takes in and gives out across the lock, each held: the
/// `dma-buf` of a PRIME call (`PRIME_FD_TO_HANDLE` in, as memory or a
/// buffer in a device's memory; `PRIME_HANDLE_TO_FD` out, as the node its
/// descriptor is made on), the fence `EXECBUFFER` gives out
/// (`FENCE_FD_OUT`), and the fence of a buffer `VIRTGPU_WAIT` waits for
/// (without waiting: `nowait`).
const Prime = struct {
    in: ?*memfd.Object = null,
    in_bar: ?*bar_mem.BarMem = null,
    out: ?vfs.Node = null,
    fence_out: ?*sync_file.Fence = null,
    /// The fence `EXECBUFFER` puts in the sync objects it names.
    fence_post: ?*sync_file.Fence = null,
    wait: ?*sync_file.Fence = null,
    nowait: bool = false,

    fn release(p: *Prime) void {
        if (p.in) |m| memfd.release(m);
        if (p.in_bar) |m| bar_mem.put(m);
        if (p.out) |*n| vfs.release(n);
        if (p.fence_out) |x| sync_file.release(x);
        if (p.fence_post) |x| sync_file.release(x);
        if (p.wait) |x| sync_file.release(x);
    }
};

/// How long `VIRTGPU_WAIT` waits for a buffer (Linux's 15 seconds).
const WAIT_NS: u64 = 15 * std.time.ns_per_s;

/// `VIRTGPU_WAIT`'s wait for the fence of a buffer: `EBUSY` while it is
/// not signalled, for `nowait` at once and else after 15 seconds;
/// `EINTR` for a signal.
fn waitBuffer(fence: *sync_file.Fence, nowait: bool) u64 {
    if (sync_file.isSignalled(fence)) return 0;
    if (nowait) return err(.BUSY);
    const one = [_]*sync_file.Fence{fence};
    return switch (sync_file.wait(&one, clock.nanos() + WAIT_NS)) {
        .changed => 0,
        .timed_out => err(.BUSY),
        .interrupted => err(.INTR),
    };
}

/// `EXECBUFFER`'s `FENCE_FD_IN`, before the lock: the sync file's fences
/// waited for, but those on the timeline the stream goes on, which the
/// host keeps in order itself (Linux's `virtio_gpu_dma_fence_wait`).
/// `EINVAL` for a descriptor that is no sync file, `EINTR` for a signal.
fn fenceIn(f: *File, x: *const uapi.VirtgpuExecbuffer, fds: Descriptors) ?E {
    if (x.flags & uapi.EXECBUF.FENCE_FD_IN == 0) return null;
    const list = switch (fds.sync.fences(x.fence_fd)) {
        .list => |l| l,
        .err => return .INVAL,
    };
    defer sync_file.releaseAll(list);
    return waitForeign(list, timelineOf(f, x));
}

/// The sync files an atomic commit gives its planes (`IN_FENCE_FD`),
/// looked up before the lock: `EINVAL` for a descriptor that is no sync
/// file (`sync_file_get_fence` in `drm_atomic_plane_set_property`). A
/// commit that is not only a test then waits for their fences before it
/// is put in place, as Linux's commit does (`drm_atomic_helper_wait_for_fences`):
/// `EINTR` for a signal. What else the arrays say is read again under
/// the lock, and refused there (`atomic`).
fn fenceFds(v: *const uapi.Atomic, fds: Descriptors) ?E {
    var at: u64 = 0;
    for (0..v.count_objs) |i| {
        var obj: u32 = 0;
        uaccess.copyFromUser(std.mem.asBytes(&obj), v.objs_ptr + i * 4) catch return null;
        var count: u32 = 0;
        uaccess.copyFromUser(std.mem.asBytes(&count), v.count_props_ptr + i * 4) catch return null;
        // An object that is not there ends the commit under the lock.
        const plane = (typeOf(obj) orelse return null) == uapi.OBJECT.PLANE;
        for (0..count) |_| {
            defer at += 1;
            if (!plane) continue;
            var prop: u32 = 0;
            uaccess.copyFromUser(std.mem.asBytes(&prop), v.props_ptr + at * 4) catch return null;
            if (prop != kms.ID.PROP_IN_FENCE_FD) continue;
            var value: u64 = 0;
            uaccess.copyFromUser(std.mem.asBytes(&value), v.prop_values_ptr + at * 8) catch return null;
            const fd: i64 = @bitCast(value);
            if (fd == -1) continue;
            if (fd < 0 or fd > std.math.maxInt(i32)) return .INVAL;
            const list = switch (fds.sync.fences(@intCast(fd))) {
                .list => |l| l,
                .err => return .INVAL,
            };
            defer sync_file.releaseAll(list);
            if (v.flags & uapi.ATOMIC.TEST_ONLY != 0) continue;
            switch (sync_file.wait(list, null)) {
                .changed => {},
                .timed_out, .interrupted => return .INTR,
            }
        }
    }
    return null;
}
/// The sync objects an `EXECBUFFER` names (`virtgpu_submit.c`), held
/// across the lock: those to put its fence in (`post`, a point of each or
/// its fence replaced), and those waited for that it resets after
/// (`VIRTGPU_EXECBUF_SYNCOBJ_RESET`), which `finish` resets whether the
/// stream was sent or not, as Linux's cleanup does.
const Deps = struct {
    outs: []Out = &.{},
    resets: []?*syncobj.Syncobj = &.{},

    const Out = struct { obj: *syncobj.Syncobj, point: u64 };

    /// The stream's fence put in each object to put it in.
    fn post(d: *Deps, fence: *sync_file.Fence) void {
        for (d.outs) |o| {
            if (o.point != 0) {
                syncobj.addPoint(o.obj, fence, o.point) catch {};
            } else syncobj.replace(o.obj, fence);
        }
    }

    fn finish(d: *Deps) void {
        for (d.outs) |o| syncobj.release(o.obj);
        if (d.outs.len != 0) heap.allocator.free(d.outs);
        for (d.resets) |r| if (r) |o| {
            syncobj.replace(o, null);
            syncobj.release(o);
        };
        if (d.resets.len != 0) heap.allocator.free(d.resets);
    }
};

/// One entry of `EXECBUFFER`'s sync objects: as much of it as the
/// caller's stride says, zeroes after (Linux's `min(stride, size)`).
fn syncobjEntry(base: u64, stride: u32, i: usize) ?uapi.VirtgpuExecbufferSyncobj {
    var e: uapi.VirtgpuExecbufferSyncobj = .{};
    const n = @min(stride, @sizeOf(uapi.VirtgpuExecbufferSyncobj));
    uaccess.copyFromUser(std.mem.asBytes(&e)[0..n], base + i * stride) catch return null;
    return e;
}

/// `EXECBUFFER`'s sync objects, before the lock (Linux's
/// `virtio_gpu_parse_post_deps` and `_parse_deps`): those to signal
/// looked up (`EINVAL` for a flag or a handle there is not), then each
/// one to wait for, its point's fence waited for unless it is of the
/// timeline the stream goes on (`ENOENT` for no such handle, `EINVAL`
/// for a flag unknown or no fence, `EINTR` for a signal). A stream with
/// a flag unknown is left to `execbuffer`'s `EINVAL`.
fn syncobjsIn(f: *File, x: *const uapi.VirtgpuExecbuffer, d: *Deps) ?E {
    if (x.flags & ~uapi.EXECBUF.FLAGS != 0) return null;
    if (x.num_out_syncobjs > syncobj_core.MAX_HANDLES or x.num_in_syncobjs > syncobj_core.MAX_HANDLES) return .INVAL;
    if (x.num_out_syncobjs != 0) {
        const outs = heap.allocator.alloc(Deps.Out, x.num_out_syncobjs) catch return .NOMEM;
        for (0..outs.len) |i| {
            const fail: ?E = blk: {
                const e = syncobjEntry(x.out_syncobjs, x.syncobj_stride, i) orelse break :blk .FAULT;
                if (e.flags != 0) break :blk .INVAL;
                const o = syncobj.find(&f.syncobjs, e.handle) orelse break :blk .INVAL;
                outs[i] = .{ .obj = o, .point = e.point };
                break :blk null;
            };
            if (fail) |e| {
                for (outs[0..i]) |o| syncobj.release(o.obj);
                heap.allocator.free(outs);
                return e;
            }
        }
        d.outs = outs;
    }
    if (x.num_in_syncobjs == 0) return null;
    const resets = heap.allocator.alloc(?*syncobj.Syncobj, x.num_in_syncobjs) catch return .NOMEM;
    @memset(resets, null);
    const timeline = timelineOf(f, x);
    for (0..resets.len) |i| {
        const fail: ?E = blk: {
            const e = syncobjEntry(x.in_syncobjs, x.syncobj_stride, i) orelse break :blk .FAULT;
            if (e.flags & ~uapi.VIRTGPU_EXECBUF_SYNCOBJ_RESET != 0) break :blk .INVAL;
            const o = syncobj.find(&f.syncobjs, e.handle) orelse break :blk .NOENT;
            defer syncobj.release(o);
            const fence = switch (syncobj.findFence(o, e.point, 0)) {
                .fence => |one| one,
                .err => |x2| break :blk x2,
            };
            defer sync_file.release(fence);
            if (waitForeign(&.{fence}, timeline)) |x2| break :blk x2;
            if (e.flags & uapi.VIRTGPU_EXECBUF_SYNCOBJ_RESET != 0) {
                syncobj.retain(o);
                resets[i] = o;
            }
            break :blk null;
        };
        if (fail) |e| {
            for (resets[0..i]) |r| if (r) |o| syncobj.release(o);
            heap.allocator.free(resets);
            return e;
        }
    }
    d.resets = resets;
    return null;
}

/// Wait for the fences under `fences` but those on `timeline`, which the
/// host keeps in order itself (Linux's `virtio_gpu_dma_fence_wait`):
/// `EINTR` for a signal.
fn waitForeign(fences: []const *sync_file.Fence, timeline: u64) ?E {
    const leaves = sync_file.F.leaves(fences) catch return .NOMEM;
    defer sync_file.releaseAll(leaves);
    const foreign = heap.allocator.alloc(*sync_file.Fence, leaves.len) catch return .NOMEM;
    defer heap.allocator.free(foreign);
    var n: usize = 0;
    for (leaves) |one| {
        if (one.context == timeline) continue;
        foreign[n] = one;
        n += 1;
    }
    return switch (sync_file.wait(foreign[0..n], null)) {
        .changed => null,
        .timed_out, .interrupted => .INTR,
    };
}

/// The timeline a stream of `f`'s goes on: its context's ring, or the
/// device's one timeline.
fn timelineOf(f: *const File, x: *const uapi.VirtgpuExecbuffer) u64 {
    const base = @atomicLoad(u64, &f.fence_ctx, .acquire);
    if (x.flags & uapi.EXECBUF.RING_IDX != 0 and base != 0) return base + x.ring_idx;
    return deviceTimeline();
}

/// The device's one timeline, made the first time it is asked for.
var device_timeline: std.atomic.Value(u64) = .init(0);

fn deviceTimeline() u64 {
    const t = device_timeline.load(.acquire);
    if (t != 0) return t;
    const made = sync_file.newContexts(1);
    return device_timeline.cmpxchgStrong(0, made, .acq_rel, .acquire) orelse made;
}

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
        n(R.VERSION) => if (f.served) |pf| served.version(pf.node, as(uapi.Version, k)) else version(as(uapi.Version, k)),
        n(R.GET_UNIQUE) => unique(as(uapi.Unique, k), if (f.opener.unique) unique_name else ""),
        n(R.GET_MAGIC) => getMagic(f, as(uapi.Auth, k)),
        n(R.AUTH_MAGIC) => authMagic(as(uapi.Auth, k).magic),
        n(R.GET_CAP) => blk: {
            const v = as(uapi.GetCap, k);
            v.value = (if (f.served != null) served.capability(v.capability) else kms.capability(v.capability)) orelse break :blk .INVAL;
            if (f.served == null and backend == .virtio and (v.capability == uapi.CAP.SYNCOBJ or v.capability == uapi.CAP.SYNCOBJ_TIMELINE)) v.value = 1;
            break :blk null;
        },
        n(R.SET_CLIENT_CAP) => blk: {
            const v = as(uapi.SetClientCap, k);
            break :blk f.caps.set(v.capability, v.value, thread.current().comm[0] == 'X');
        },
        n(R.SET_VERSION) => blk: {
            var named = false;
            const e = kms.setVersionOf(as(uapi.SetVersion, k), &named, driver);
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
        n(R.PRIME_FD_TO_HANDLE) => if (prime.in_bar) |m| primeImportBar(f, as(uapi.PrimeHandle, k), m) else primeImport(f, as(uapi.PrimeHandle, k), prime.in.?),
        // No vertical blank to wait for (`simpledrm` has none).
        n(R.WAIT_VBLANK) => .OPNOTSUPP,
        n(R.MODE_GETRESOURCES) => resources(f, as(uapi.CardRes, k)),
        n(R.MODE_GETCRTC) => getCrtc(f, as(uapi.Crtc, k)),
        n(R.MODE_SETCRTC) => setCrtc(f, as(uapi.Crtc, k)),
        n(R.MODE_CURSOR) => cursor(as(uapi.Cursor, k).flags, as(uapi.Cursor, k).crtc_id),
        n(R.MODE_CURSOR2) => cursor(as(uapi.Cursor2, k).flags, as(uapi.Cursor2, k).crtc_id),
        n(R.MODE_GETGAMMA) => blk: {
            const v = as(uapi.CrtcLut, k);
            if (findCrtc(v.crtc_id) == null) break :blk .NOENT;
            break :blk if (v.gamma_size != 0) .INVAL else null;
        },
        n(R.MODE_SETGAMMA) => if (findCrtc(as(uapi.CrtcLut, k).crtc_id) == null) .NOENT else .NOSYS,
        n(R.MODE_GETENCODER) => blk: {
            const v = as(uapi.GetEncoder, k);
            const h = headOf(v.encoder_id, uapi.OBJECT.ENCODER) orelse break :blk .NOENT;
            v.crtc_id = if (states[h].conn_crtc) kms.crtcId(h) else 0;
            v.encoder_type = if (backend == .virtio) uapi.ENCODER_VIRTUAL else uapi.ENCODER_NONE;
            v.possible_crtcs = @as(u32, 1) << @intCast(h);
            v.possible_clones = @as(u32, 1) << @intCast(h);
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
            break :blk properties(f, t, anyHead(v.obj_id), v.props_ptr, v.prop_values_ptr, &v.count_props);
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
            const count: u32 = if (f.caps.universal_planes) heads else 0;
            if (v.count_planes >= count) for (0..count) |h| {
                if (put(u32, v.plane_id_ptr, h, kms.planeId(h))) |e| break :blk e;
            };
            v.count_planes = count;
            break :blk null;
        },
        n(R.MODE_GETPLANE) => blk: {
            const v = as(uapi.GetPlane, k);
            const h = headOf(v.plane_id, uapi.OBJECT.PLANE) orelse break :blk .NOENT;
            v.crtc_id = if (states[h].plane_crtc) kms.crtcId(h) else 0;
            v.fb_id = states[h].fb;
            v.possible_crtcs = @as(u32, 1) << @intCast(h);
            v.gamma_size = 0;
            if (v.count_format_types >= kms.plane_formats.len) {
                uaccess.copyToUser(v.format_type_ptr, std.mem.sliceAsBytes(&kms.plane_formats)) catch break :blk .FAULT;
            }
            v.count_format_types = kms.plane_formats.len;
            break :blk null;
        },
        n(R.MODE_SETPLANE) => setPlane(as(uapi.SetPlane, k)),
        else => if (nr >= uapi.COMMAND_BASE and backend == .virtio) virtgpu(f, nr, k, prime) else .INVAL,
    };
}

/// `PRIME_HANDLE_TO_FD` (`drm_prime_handle_to_fd_ioctl`): the buffer of
/// the handle as a `dma-buf`, which is its memory: mapped, it is the
/// buffer's pages, and taken back by `PRIME_FD_TO_HANDLE` it is the same
/// buffer. One in a device's own memory is a file of its own that maps
/// the device's pages and holds the buffer (`bar_mem.dmabufNode`). The
/// node, held, is left in `prime.out` for the descriptor `ioctl` makes
/// after the lock. `EINVAL` for a flag besides `DRM_CLOEXEC` and
/// `DRM_RDWR`, `ENOENT` for no such handle.
fn primeExport(f: *File, v: *uapi.PrimeHandle, prime: *Prime) ?E {
    if (v.flags & ~(uapi.PRIME_FLAG.CLOEXEC | uapi.PRIME_FLAG.RDWR) != 0) return .INVAL;
    const g = gemOf(f, v.handle) orelse return .NOENT;
    if (g.bar) |m| {
        prime.out = bar_mem.dmabufNode(m);
        return null;
    }
    memfd.markDmabuf(g.mem);
    memfd.retain(g.mem);
    prime.out = memfd.node(g.mem);
    return null;
}

/// `PRIME_FD_TO_HANDLE` of a `dma-buf` of a buffer in a device's own
/// memory: a handle on it as `primeImport` gives one, on the node it is
/// of alone. Another device would reach it only peer to peer, which
/// nothing here lets it (no other device's DMA reaches a BAR), and the
/// buffer cannot move to the machine's memory: `EINVAL`, as Linux's
/// `amdgpu` answers an importer that cannot reach a buffer held in VRAM
/// (`amdgpu_dma_buf_map`). A GEM object made now around it is the
/// driver's buffer to the driver, not charged, as one taken in through
/// a `dma-buf` is not.
fn primeImportBar(f: *File, v: *uapi.PrimeHandle, m: *bar_mem.BarMem) ?E {
    const pf = f.served orelse return .INVAL;
    if (m.owner != pf.node) return .INVAL;
    for (f.handles.items) |h| {
        if (h.gem.mem != m.mem) continue;
        v.handle = h.id;
        return null;
    }
    const g = for (gems.items) |g| {
        if (g.mem == m.mem) break g;
    } else blk: {
        const g = heap.allocator.create(Gem) catch return .NOMEM;
        g.* = .{ .mem = m.mem, .size = m.size, .offset = next_offset, .refs = 0, .node = m.owner, .driver_id = m.id, .generation = m.generation, .bar = m };
        gems.append(heap.allocator, g) catch {
            heap.allocator.destroy(g);
            return .NOMEM;
        };
        memfd.retain(m.mem);
        bar_mem.hold(m);
        next_offset += m.size;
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

// virtio-gpu's own calls (`virtgpu_ioctl.c`): its 3D side, where the
// device has one, as Mesa's virgl and Venus drive it. Without a 3D side
// only `GETPARAM` answers (no 3D); the rest is `ENOSYS`, as Linux's
// `EXECBUFFER` and `GET_CAPS` are there.

/// The call numbered `nr` of virtio-gpu's own. Under `lock`.
fn virtgpu(f: *File, nr: u8, k: [*]u8, prime: *Prime) ?E {
    const V = uapi.VIRTGPU;
    const n = uapi.nrOf;
    if (nr == n(V.GETPARAM)) return getParam(as(uapi.VirtgpuGetparam, k));
    const v = virgl orelse return .NOSYS;
    return switch (nr) {
        n(V.GET_CAPS) => getCaps(v, as(uapi.VirtgpuGetCaps, k)),
        n(V.CONTEXT_INIT) => contextInit(f, v, as(uapi.VirtgpuContextInit, k)),
        n(V.RESOURCE_CREATE) => resourceCreate(f, v, as(uapi.VirtgpuResourceCreate, k)),
        n(V.RESOURCE_INFO) => blk: {
            const r = as(uapi.VirtgpuResourceInfo, k);
            const g = gemOf(f, r.bo_handle) orelse break :blk .NOENT;
            r.res_handle = g.resource;
            r.size = @truncate(g.size);
            r.blob_mem = g.blob_mem;
            break :blk null;
        },
        n(V.MAP) => blk: {
            const m = as(uapi.VirtgpuMap, k);
            const g = gemOf(f, m.handle) orelse break :blk .NOENT;
            m.offset = g.offset;
            break :blk null;
        },
        n(V.TRANSFER_TO_HOST) => transfer(f, v, as(uapi.VirtgpuTransfer, k), true),
        n(V.TRANSFER_FROM_HOST) => transfer(f, v, as(uapi.VirtgpuTransfer, k), false),
        n(V.EXECBUFFER) => execbuffer(f, v, as(uapi.VirtgpuExecbuffer, k), prime),
        n(V.WAIT) => blk: {
            // The fence of the last stream that named it, waited for
            // after the lock.
            const w = as(uapi.VirtgpuWait, k);
            const g = gemOf(f, w.handle) orelse break :blk .NOENT;
            if (g.fence) |fence| {
                sync_file.retain(fence);
                prime.wait = fence;
                prime.nowait = w.flags & uapi.VIRTGPU_WAIT_NOWAIT != 0;
            }
            break :blk null;
        },
        n(V.RESOURCE_CREATE_BLOB) => resourceCreateBlob(f, v, as(uapi.VirtgpuResourceCreateBlob, k)),
        else => .INVAL,
    };
}

/// `GETPARAM`: what the device has, as an `int` where `value` says.
fn getParam(p: *uapi.VirtgpuGetparam) ?E {
    const P = uapi.VIRTGPU_PARAM;
    const v = virgl;
    const value: i32 = switch (p.param) {
        P.@"3D_FEATURES" => @intFromBool(v != null),
        P.CAPSET_QUERY_FIX => 1,
        P.RESOURCE_BLOB => @intFromBool(v != null and v.?.resource_blob.*),
        P.HOST_VISIBLE => @intFromBool(v != null and v.?.host_visible.*),
        P.CROSS_DEVICE => 0,
        P.CONTEXT_INIT => @intFromBool(v != null and v.?.context_init.*),
        P.SUPPORTED_CAPSET_IDS => blk: {
            var mask: u32 = 0;
            if (v) |x| for (x.capsets()) |c| {
                if (c.id < 32) mask |= @as(u32, 1) << @intCast(c.id);
            };
            break :blk @bitCast(mask);
        },
        else => return .INVAL,
    };
    uaccess.copyToUser(p.value, std.mem.asBytes(&value)) catch return .FAULT;
    return null;
}

fn capsetOf(v: *const Virgl, id: u32) ?Capset {
    for (v.capsets()) |c| {
        if (c.id == id) return c;
    }
    return null;
}

/// `GET_CAPS`: the data of a capability set, as much as `size` asks
/// and the set has. `EINVAL` for a size of nothing, a set the device has
/// not or a version past its newest.
fn getCaps(v: *const Virgl, c: *uapi.VirtgpuGetCaps) ?E {
    if (c.size == 0) return .INVAL;
    const set = capsetOf(v, c.cap_set_id) orelse return .INVAL;
    if (c.cap_set_ver > set.max_version) return .INVAL;
    const buf = heap.allocator.alloc(u8, set.max_size) catch return .NOMEM;
    defer heap.allocator.free(buf);
    if (!v.getCapset(set.id, c.cap_set_ver, buf)) return .IO;
    const size = @min(c.size, set.max_size);
    uaccess.copyToUser(c.addr, buf[0..size]) catch return .FAULT;
    return null;
}

/// `CONTEXT_INIT`: the file's context made, of the capability set and
/// with the rings its parameters say. `EINVAL` without the device's
/// `CONTEXT_INIT`, for no parameters, one unknown or given twice, a set
/// the device has not, more than 64 rings or a ring polled that is not
/// there; `EEXIST` if the file has a context already.
fn contextInit(f: *File, v: *const Virgl, c: *uapi.VirtgpuContextInit) ?E {
    const P = uapi.VIRTGPU_CONTEXT_PARAM;
    if (!v.context_init.* or c.num_params == 0) return .INVAL;
    if (f.ctx_id != 0) return .EXIST;
    var capset: ?u32 = null;
    var rings: u64 = 0;
    var poll: u64 = 0;
    for (0..c.num_params) |i| {
        var p: uapi.VirtgpuContextSetParam = .{};
        uaccess.copyFromUser(std.mem.asBytes(&p), c.ctx_set_params + i * @sizeOf(uapi.VirtgpuContextSetParam)) catch return .FAULT;
        switch (p.param) {
            P.CAPSET_ID => {
                if (capset != null) return .INVAL;
                if (p.value > std.math.maxInt(u32) or capsetOf(v, @intCast(p.value)) == null) return .INVAL;
                capset = @intCast(p.value);
            },
            P.NUM_RINGS => {
                if (p.value > 64) return .INVAL;
                rings = p.value;
            },
            P.POLL_RINGS_MASK => poll = p.value,
            P.DEBUG_NAME => {},
            else => return .INVAL,
        }
    }
    const valid: u64 = if (rings >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(rings)) - 1;
    if (poll & ~valid != 0) return .INVAL;
    f.ctx_capset = capset orelse 0;
    f.ctx_rings = @intCast(rings);
    if (rings != 0) @atomicStore(u64, &f.fence_ctx, sync_file.newContexts(rings), .release);
    return ensureContext(f);
}

/// `RESOURCE_CREATE` on the 3D side: a buffer of `size` bytes (a page
/// for 0), its pages all made and held, as a 3D resource of the host's
/// in the file's context, with a handle of the file's. `EINVAL` for one
/// the host refuses.
fn resourceCreate(f: *File, v: *const Virgl, rc: *uapi.VirtgpuResourceCreate) ?E {
    if (ensureContext(f)) |e| return e;
    const size: u64 = std.mem.alignForward(u64, if (rc.size == 0) 4096 else rc.size, 4096);
    const mem = memfd.createAnonymous(size) catch return .NOMEM;
    const g = heap.allocator.create(Gem) catch {
        memfd.release(mem);
        return .NOMEM;
    };
    g.* = .{ .mem = mem, .size = size, .offset = next_offset, .refs = 1, .host_picture = true };
    if (chargeGem(g)) |e| {
        putGem(g);
        return e;
    }
    const pages = heap.allocator.alloc(u64, @intCast(size / 4096)) catch {
        putGem(g);
        return .NOMEM;
    };
    memfd.pinPages(mem, pages) catch {
        heap.allocator.free(pages);
        putGem(g);
        return .NOMEM;
    };
    const id = v.create3d(.{
        .target = rc.target,
        .format = rc.format,
        .bind = rc.bind,
        .width = rc.width,
        .height = rc.height,
        .depth = rc.depth,
        .array_size = rc.array_size,
        .last_level = rc.last_level,
        .nr_samples = rc.nr_samples,
        .flags = rc.flags,
    }, pages);
    if (id == 0) {
        memfd.unpinPages(pages);
        heap.allocator.free(pages);
        putGem(g);
        return .INVAL;
    }
    g.resource = id;
    g.res_width = rc.width;
    g.res_height = rc.height;
    g.pinned = pages;
    gems.append(heap.allocator, g) catch {
        putGem(g);
        return .NOMEM;
    };
    next_offset += size;
    const handle = addHandle(f, g) catch {
        putGem(g);
        return .NOMEM;
    };
    // The buffer is held by its handle alone from here on.
    g.refs -= 1;
    rc.bo_handle = handle;
    rc.res_handle = id;
    return null;
}

/// `RESOURCE_CREATE_BLOB` (Linux's `virtio_gpu_resource_create_blob_ioctl`
/// and `verify_blob`): a blob resource, with a handle of the file's.
/// One of the guest's memory (`BLOB_MEM_GUEST`, `HOST3D_GUEST`) has its
/// pages all made and held, given to the host as its backing; one of the
/// host's (`HOST3D`, `HOST3D_GUEST`) is the object the file's context
/// made under `blob_id`, by the commands in `cmd` sent first (as a
/// stream of their own, in order before it). One of the host's alone
/// that is `MAPPABLE` is shown in a place of the host-visible region of
/// its own from the start (Linux's `virtio_gpu_vram_map`). `EINVAL`
/// without the device's blobs, for a kind or flag unknown, cross-device
/// use (no UUIDs here), a size of nothing, a `blob_id` or commands for
/// a blob of the guest's alone, commands not whole words, and a
/// mappable blob of the host's without a host-visible region or one
/// the host refuses; `ENOSPC` when the region has no place left.
fn resourceCreateBlob(f: *File, v: *const Virgl, rc: *uapi.VirtgpuResourceCreateBlob) ?E {
    const M = uapi.VIRTGPU_BLOB_MEM;
    const F = uapi.VIRTGPU_BLOB_FLAG;
    if (!v.resource_blob.*) return .INVAL;
    if (rc.blob_flags & ~(F.USE_MAPPABLE | F.USE_SHAREABLE | F.USE_CROSS_DEVICE) != 0) return .INVAL;
    if (rc.blob_flags & F.USE_CROSS_DEVICE != 0) return .INVAL;
    const guest = rc.blob_mem == M.GUEST or rc.blob_mem == M.HOST3D_GUEST;
    const host3d = rc.blob_mem == M.HOST3D or rc.blob_mem == M.HOST3D_GUEST;
    if (!guest and !host3d) return .INVAL;
    if (host3d) {
        if (rc.cmd_size % 4 != 0) return .INVAL;
    } else if (rc.blob_id != 0 or rc.cmd_size != 0) return .INVAL;
    if (rc.size == 0 or rc.size > MAX_BLOB) return .INVAL;
    const size = std.mem.alignForward(u64, rc.size, 4096);
    const mapped = rc.blob_mem == M.HOST3D and rc.blob_flags & F.USE_MAPPABLE != 0;
    if (mapped and (!v.host_visible.* or size > MAX_MAPPED)) return .INVAL;
    if (ensureContext(f)) |e| return e;
    // Refused before the host makes anything, past the caller's limits.
    if (!accounts.fits(callerPid(), .memory, size, memoryLimit())) return .NOMEM;
    if (mapped and !accounts.fits(callerPid(), .visible, size, visibleLimit(v))) return .NOMEM;
    if (rc.cmd_size != 0) {
        // The commands that make the host's object, sent as `EXECBUFFER`
        // sends a stream (copied first), on the device's timeline.
        switch (sendStream(f, v, rc.cmd, rc.cmd_size, null)) {
            .fence => |fence| sync_file.release(fence),
            .err => |e| return e,
        }
    }
    const mem = memfd.createAnonymous(size) catch return .NOMEM;
    const g = heap.allocator.create(Gem) catch {
        memfd.release(mem);
        return .NOMEM;
    };
    g.* = .{ .mem = mem, .size = size, .offset = next_offset, .refs = 1, .host_picture = host3d, .blob_mem = rc.blob_mem, .blob_flags = rc.blob_flags };
    if (chargeGem(g)) |e| {
        putGem(g);
        return e;
    }
    var pages: []u64 = &.{};
    if (guest) {
        pages = heap.allocator.alloc(u64, @intCast(size / 4096)) catch {
            putGem(g);
            return .NOMEM;
        };
        memfd.pinPages(mem, pages) catch {
            heap.allocator.free(pages);
            putGem(g);
            return .NOMEM;
        };
    }
    const id = v.createBlob(if (host3d) f.ctx_id else 0, .{ .mem = rc.blob_mem, .flags = rc.blob_flags, .id = rc.blob_id, .size = size }, pages);
    if (id == 0) {
        if (pages.len != 0) {
            memfd.unpinPages(pages);
            heap.allocator.free(pages);
        }
        putGem(g);
        return .INVAL;
    }
    g.resource = id;
    g.pinned = pages;
    if (mapped) {
        const a = accounts.charge(heap.allocator, callerPid(), .visible, size, visibleLimit(v)) catch {
            putGem(g);
            return .NOMEM;
        };
        const m = v.mapBlob(id, size) orelse {
            gpu_account.uncharge(a, .visible, size);
            putGem(g);
            return .NOSPC;
        };
        m.account = a;
        g.host = m;
    }
    gems.append(heap.allocator, g) catch {
        putGem(g);
        return .NOMEM;
    };
    next_offset += size;
    const handle = addHandle(f, g) catch {
        putGem(g);
        return .NOMEM;
    };
    // The buffer is held by its handle alone from here on.
    g.refs -= 1;
    rc.bo_handle = handle;
    rc.res_handle = id;
    return null;
}

/// The largest blob made (Linux's are bounded by memory alone; this
/// keeps the sizes within what a `u64` rounds and pages count), and the
/// largest shown in the host-visible region.
const MAX_BLOB: u64 = 1 << 40;
const MAX_MAPPED: u64 = 1 << 34;

/// `TRANSFER_TO_HOST`, `TRANSFER_FROM_HOST`: a box of the handle's
/// resource between its memory and the host's, in the file's context.
/// `ENOENT` for a handle the file has not.
fn transfer(f: *File, v: *const Virgl, t: *uapi.VirtgpuTransfer, to_host: bool) ?E {
    const g = gemOf(f, t.bo_handle) orelse return .NOENT;
    if (g.resource == 0) return .INVAL;
    if (ensureContext(f)) |e| return e;
    const ok = v.transfer3d(f.ctx_id, to_host, g.resource, .{
        .x = t.box.x,
        .y = t.box.y,
        .z = t.box.z,
        .w = t.box.w,
        .h = t.box.h,
        .d = t.box.d,
        .level = t.level,
        .offset = t.offset,
        .stride = t.stride,
        .layer_stride = t.layer_stride,
    });
    return if (ok) null else .INVAL;
}

/// `EXECBUFFER`: the caller's command stream to its context, sent with a
/// fence of its own, as Linux sends each, and not waited for: the host
/// runs a context's commands in order, so what comes after it (a
/// transfer back, another stream) sees what it did. Each buffer it
/// names must be one of the file's handles (`ENOENT`), and holds its
/// fence from then on, for `WAIT`. With `FENCE_FD_OUT` the fence goes
/// out as a sync file (`fence_fd`, made after the lock), and it is put in
/// the sync objects the call names to signal (`syncobjsIn`, after the
/// lock). `EINVAL` for a flag unknown, a ring that is not there, a
/// stream larger than the device's queue takes at once.
fn execbuffer(f: *File, v: *const Virgl, x: *uapi.VirtgpuExecbuffer, prime: *Prime) ?E {
    const B = uapi.EXECBUF;
    if (x.flags & ~B.FLAGS != 0) return .INVAL;
    if (x.flags & B.RING_IDX != 0 and x.ring_idx >= f.ctx_rings) return .INVAL;
    const named = heap.allocator.alloc(*Gem, x.num_bo_handles) catch return .NOMEM;
    defer heap.allocator.free(named);
    for (named, 0..) |*g, i| {
        var h: u32 = 0;
        uaccess.copyFromUser(std.mem.asBytes(&h), x.bo_handles + i * 4) catch return .FAULT;
        g.* = gemOf(f, h) orelse return .NOENT;
    }
    if (ensureContext(f)) |e| return e;
    const ring: ?u8 = if (x.flags & B.RING_IDX != 0) @intCast(x.ring_idx) else null;
    const fence = switch (sendStream(f, v, x.command, x.size, ring)) {
        .fence => |fence| fence,
        .err => |e| return e,
    };
    defer sync_file.release(fence);
    for (named) |g| {
        sync_file.retain(fence);
        if (g.fence) |old| sync_file.release(old);
        g.fence = fence;
    }
    if (x.flags & B.FENCE_FD_OUT != 0) {
        sync_file.retain(fence);
        prime.fence_out = fence;
    }
    if (x.num_out_syncobjs != 0) {
        sync_file.retain(fence);
        prime.fence_post = fence;
    }
    return null;
}

/// The command stream of `size` bytes at `ptr` copied into pages of the
/// kernel's (so the program cannot change it while the host reads it)
/// and sent to `f`'s context, on its ring `ring` (null: the device's
/// timeline), with a fence of its own: the fence, held for the caller.
/// `EINVAL` for a stream larger than the device's queue takes at once.
fn sendStream(f: *File, v: *const Virgl, ptr: u64, size: u32, ring: ?u8) union(enum) { fence: *sync_file.Fence, err: E } {
    const count = std.math.divCeil(usize, size, 4096) catch unreachable;
    if (count > v.maxSubmitPages()) return .{ .err = .INVAL };
    const pages = heap.allocator.alloc(u64, count) catch return .{ .err = .NOMEM };
    defer heap.allocator.free(pages);
    var made: usize = 0;
    var sent = false;
    defer if (!sent) for (pages[0..made]) |p| pmm.free(p);
    while (made < count) : (made += 1) pages[made] = pmm.alloc() orelse return .{ .err = .NOMEM };
    for (pages, 0..) |p, i| {
        const len = @min(4096, size - i * 4096);
        uaccess.copyFromUser(pmm.physToVirt(p)[0..len], ptr + i * 4096) catch return .{ .err = .FAULT };
    }
    const base = @atomicLoad(u64, &f.fence_ctx, .acquire);
    const timeline = if (ring != null and base != 0) base + ring.? else deviceTimeline();
    // Its number comes as it is queued (`v.submit`, `nextFenceSeqno`),
    // not here: DRM's lock is not what keeps a timeline's numbers in the
    // order its streams reach the device.
    const fence = sync_file.create(timeline, 0, "virtio_gpu", "controlq") catch return .{ .err = .NOMEM };
    if (!v.submit(f.ctx_id, ring, pages, size, fence)) {
        sync_file.release(fence);
        return .{ .err = .IO };
    }
    sent = true;
    return .{ .fence = fence };
}

/// The last fence's number: one count for every timeline, so each
/// timeline's go up.
var fence_seqno: std.atomic.Value(u64) = .init(0);

/// A stream's fence's number, taken by the backend's `submit` under the
/// lock it puts the stream in its queue with, so that the numbers of a
/// timeline go up in the order the device takes its streams in (a merge
/// of sync files keeps a timeline's later number, and must keep the
/// fence signalled last).
pub fn nextFenceSeqno() u64 {
    return fence_seqno.fetchAdd(1, .monotonic) + 1;
}

pub fn copyField(text: []const u8, len: *u64, ptr: u64) ?E {
    const n = kms.fieldCopy(text.len, len.*);
    len.* = text.len;
    if (n != 0 and ptr != 0) uaccess.copyToUser(ptr, text[0..n]) catch return .FAULT;
    return null;
}

fn version(v: *uapi.Version) ?E {
    v.version_major = driver.major;
    v.version_minor = driver.minor;
    v.version_patchlevel = driver.patchlevel;
    if (copyField(driver.name, &v.name_len, v.name)) |e| return e;
    if (copyField(driver.date, &v.date_len, v.date)) |e| return e;
    return copyField(driver.desc, &v.desc_len, v.desc);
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
    const s = screenOf(0);
    v.min_width = kms.minWidth(s);
    v.max_width = kms.maxWidth(s);
    v.min_height = kms.minHeight(s);
    v.max_height = kms.maxHeight(s);
    // Each list is copied only if all of it fits (`drm_mode_getresources`).
    if (v.count_crtcs >= heads) for (0..heads) |h| if (put(u32, v.crtc_id_ptr, h, kms.crtcId(h))) |e| return e;
    v.count_crtcs = heads;
    if (v.count_encoders >= heads) for (0..heads) |h| if (put(u32, v.encoder_id_ptr, h, kms.encoderId(h))) |e| return e;
    v.count_encoders = heads;
    if (v.count_connectors >= heads) for (0..heads) |h| if (put(u32, v.connector_id_ptr, h, kms.connectorId(h))) |e| return e;
    v.count_connectors = heads;
    return null;
}

fn getCrtc(f: *File, v: *uapi.Crtc) ?E {
    const h = findCrtc(v.crtc_id) orelse return .NOENT;
    const state = &states[h];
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
    const h = findCrtc(v.crtc_id) orelse return .NOENT;
    const state = &states[h];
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
    // Each CRTC has its one connector: more is more than it can drive.
    if (v.count_connectors > 1) return .INVAL;
    if (v.count_connectors == 1) {
        var id: u32 = 0;
        uaccess.copyFromUser(std.mem.asBytes(&id), v.set_connectors_ptr) catch return .FAULT;
        const ch = headOf(id, uapi.OBJECT.CONNECTOR) orelse return .NOENT;
        // Another output's connector: its encoder cannot reach this CRTC.
        if (ch != h) return .INVAL;
    }
    var c = kms.Commit.init(state);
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
    if (findCrtc(crtc_id) == null) return .NOENT;
    if (flags & BO != 0) return .NXIO;
    return .FAULT; // a move without a cursor to move, as Linux answers it
}

/// `GETCONNECTOR` (`drm_mode_getconnector`): `simpledrm`'s one connector
/// with its one mode, or a virtio-gpu's of output `h`: of type
/// `Virtual`, connected while the host shows the output, with its modes
/// then (`outputsChanged`) and none while not.
fn getConnector(f: *File, v: *uapi.GetConnector) ?E {
    const h = headOf(v.connector_id, uapi.OBJECT.CONNECTOR) orelse return .NOENT;
    if (v.count_encoders >= 1) if (put(u32, v.encoders_ptr, 0, kms.encoderId(h))) |e| return e;
    v.count_encoders = 1;
    v.subpixel = 0; // `SubPixelUnknown`
    if (backend == .firmware) {
        v.connector_type = kms.CONNECTOR_TYPE;
        v.connector_type_id = kms.CONNECTOR_TYPE_ID;
        v.mm_width = kms.millimetres(screen.width);
        v.mm_height = kms.millimetres(screen.height);
        v.connection = uapi.CONNECTED;
        if (v.count_modes >= 1) {
            var m = kms.mode(screen);
            if (!f.caps.aspect_ratio) m.flags &= ~uapi.MODE_FLAG.PIC_AR_MASK;
            uaccess.copyToUser(v.modes_ptr, std.mem.asBytes(&m)) catch return .FAULT;
        }
        v.count_modes = 1;
    } else {
        const o = &outputs[h];
        v.connector_type = uapi.CONNECTOR_VIRTUAL;
        v.connector_type_id = h + 1;
        v.connection = if (o.connected) uapi.CONNECTED else uapi.DISCONNECTED;
        const list: []const uapi.ModeInfo = if (o.connected) o.modes else &.{};
        v.mm_width = if (o.connected) o.mm_width else 0;
        v.mm_height = if (o.connected) o.mm_height else 0;
        // All of them, or none if they do not all fit.
        if (v.count_modes >= list.len) for (list, 0..) |mode, i| {
            var m = mode;
            if (!f.caps.aspect_ratio) m.flags &= ~uapi.MODE_FLAG.PIC_AR_MASK;
            if (put(uapi.ModeInfo, v.modes_ptr, i, m)) |e| return e;
        };
        v.count_modes = @intCast(list.len);
    }
    v.encoder_id = if (states[h].conn_crtc) kms.encoderId(h) else 0;
    return properties(f, uapi.OBJECT.CONNECTOR, h, v.props_ptr, v.prop_values_ptr, &v.count_props);
}

/// The properties of the object of type `t` of output `h` that `f` is
/// shown (the atomic ones only if it asked for atomic commits) and their
/// values, as many as `count` has room for; `count` then says how many
/// there are. `EINVAL` for an object that has none.
fn properties(f: *const File, t: u32, h: u8, ids_ptr: u64, values_ptr: u64, count: *u32) ?E {
    const list = kms.propsOf(t) orelse return .INVAL;
    var n: u32 = 0;
    for (list) |prop| {
        if (!kms.listed(prop, f.caps.atomic != 0)) continue;
        if (n < count.*) {
            if (put(u32, ids_ptr, n, prop)) |e| return e;
            if (put(u64, values_ptr, n, kms.propValue(&states[h], t, prop))) |e| return e;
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
    const state = &states[anyHead(obj)];
    var c = kms.Commit.init(state);
    if (prop_id != kms.ID.PROP_DPMS) {
        if (c.set(t, prop_id, value, Objects{})) |e| return e;
        return commit(&c, false);
    }
    const before = state.dpms;
    state.dpms = if (value == uapi.DPMS.ON) uapi.DPMS.ON else uapi.DPMS.OFF;
    if (!state.conn_crtc) return null;
    c = kms.Commit.init(state);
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

    // A commit for each output; the objects it names say whose.
    const cs = heap.allocator.alloc(kms.Commit, heads) catch return .NOMEM;
    defer heap.allocator.free(cs);
    for (cs, 0..) |*c, h| {
        c.* = kms.Commit.init(&states[h]);
        c.allow_modeset = v.flags & A.ALLOW_MODESET != 0;
    }
    var at: u64 = 0; // how many properties have been read
    for (0..v.count_objs) |i| {
        var obj: u32 = 0;
        uaccess.copyFromUser(std.mem.asBytes(&obj), v.objs_ptr + i * 4) catch return .FAULT;
        const t = typeOf(obj) orelse return .NOENT;
        if (kms.propsOf(t) == null) return .NOENT;
        const c = &cs[anyHead(obj)];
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
    // `prepare_signaling`: an event for each CRTC in the commit.
    var crtcs: usize = 0;
    for (cs) |*c| crtcs += @intFromBool(c.crtc);
    if (event) {
        if (crtcs == 0) return .INVAL;
        if (!eventRoomFor(f, crtcs)) return .NOMEM;
        for (cs) |*c| c.event = c.crtc;
    }
    // All checked before any is put in place: all or nothing.
    for (cs) |*c| {
        if (!c.plane and !c.crtc and !c.connector) continue;
        if (c.check(screenOf(c.new.head), Objects{})) |e| return e;
    }
    if (test_only) return null;
    for (cs) |*c| {
        if (c.plane or c.crtc or c.connector) apply(c);
    }
    if (event) for (cs, 0..) |*c, h| {
        if (c.crtc) sendEvent(f, kms.flipEvent(v.user_data, kms.crtcId(h), clock.nanos()));
    };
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
    if (kms.checkFb(cmd, screenOf(0))) |e| return e;
    const g = gemOf(f, cmd.handles[0]) orelse return .NOENT;
    if (!kms.bufferHolds(cmd, g.size)) return .INVAL;
    // A virtio-gpu shows the buffer's resource itself.
    if (backend == .virtio and !fbOnResource(cmd, g)) return .INVAL;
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
    const h = findCrtc(v.crtc_id) orelse return .NOENT;
    const state = &states[h];
    const shown = fbById(state.fb) orelse return .BUSY;
    const fb = fbById(v.fb_id) orelse return .NOENT;
    if (kms.checkSrc(state.src_x, state.src_y, state.src_w, state.src_h, fb.width, fb.height)) |e| return e;
    if (fb.format != shown.format) return .INVAL;
    const event = v.flags & uapi.PAGE_FLIP.EVENT != 0;
    // Room for the event first: no flip without it.
    if (event and !eventRoom(f)) return .NOMEM;
    var c = kms.Commit.init(state);
    if (c.pageFlip(fb.id, event)) |e| return e;
    if (commit(&c, false)) |e| return e;
    if (event) sendEvent(f, kms.flipEvent(v.user_data, kms.crtcId(h), clock.nanos()));
    return null;
}

/// Whether `f` has room for another event. Under `lock`, which every
/// event is sent under: the room stays.
pub fn eventRoom(f: *File) bool {
    return eventRoomFor(f, 1);
}

/// Whether `f` has room for `n` more events.
fn eventRoomFor(f: *File, n: usize) bool {
    const held = f.ev_lock.acquire();
    defer f.ev_lock.release(held);
    return f.events.count + n <= f.events.ring.len;
}

pub fn sendEvent(f: *File, e: uapi.EventVblank) void {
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
    // Each plane that shows it.
    for (states[0..heads]) |*s| {
        if (s.fb != fb.id) continue;
        var c = kms.Commit.init(s);
        c.dirty(if (rects.len != 0) std.mem.sliceAsBytes(rects) else null);
        if (commit(&c, false)) |e| return e;
    }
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
    // Linux's virtio-gpu makes dumb buffers of 32 bits a pixel alone.
    if (backend == .virtio and v.bpp != 32) return .INVAL;
    const mem = memfd.createAnonymous(d.size) catch return .NOMEM;
    const g = heap.allocator.create(Gem) catch {
        memfd.release(mem);
        return .NOMEM;
    };
    g.* = .{ .mem = mem, .size = d.size, .offset = next_offset, .refs = 0 };
    if (chargeGem(g)) |e| {
        memfd.release(mem);
        heap.allocator.destroy(g);
        return e;
    }
    // On a virtio-gpu each dumb buffer is a resource of the device's, as
    // Linux's `virtio_gpu_mode_dumb_create` makes it.
    if (backend == .virtio and !makeResource(g, v.width, v.height)) {
        g.refs = 1;
        putGem(g);
        return .NOMEM;
    }
    gems.append(heap.allocator, g) catch {
        g.refs = 1;
        putGem(g);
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
    const h = headOf(v.plane_id, uapi.OBJECT.PLANE) orelse return .NOENT;
    var c = kms.Commit.init(&states[h]);
    if (v.fb_id == 0) {
        c.disablePlane(true);
        return commit(&c, false);
    }
    const fb = fbById(v.fb_id) orelse return .NOENT;
    const ch = findCrtc(v.crtc_id) orelse return .NOENT;
    // `__setplane_check`: a plane only on its own output's CRTC.
    if (ch != h) return .INVAL;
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
    const mem, const host, const bar, const at = blk: {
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
        if (g.host) |m| {
            m.retain();
            break :blk .{ null, m, null, offset - g.offset };
        }
        if (g.bar) |m| {
            bar_mem.retain(m);
            break :blk .{ null, null, m, offset - g.offset };
        }
        // A blob of the host's alone that is not shown in the
        // host-visible region has no memory here to map (Linux's
        // `virtio_gpu_vram_mmap`).
        if (g.blob_mem == uapi.VIRTGPU_BLOB_MEM.HOST3D) return err(.INVAL);
        memfd.retain(g.mem);
        break :blk .{ g.mem, null, null, offset - g.offset };
    };
    if (bar) |m| {
        // A driver's buffer in its device's BAR: its pages faulted from
        // there, until the driver takes them back.
        defer bar_mem.put(m);
        return bar_mem.map(p, m, hint, length, prot, flags, at, writable);
    }
    if (host) |m| {
        // The host's memory in the device's region, as a device's: its
        // pages never the process's, of the memory type the host asked
        // for, the mapping holding the place (and the resource) until it
        // goes.
        defer m.put();
        if (prot & abi.PROT.EXEC != 0) return err(.PERM);
        const node: vfs.Node = .{ .size = 0, .ctx = @intFromPtr(m), .ops = if (f.render) &host_map_render_ops else &host_map_ops };
        return user_memory.mmap(p, hint, length, prot, flags, .{ .node = node, .offset = at, .writable = writable });
    }
    defer memfd.release(mem.?);
    return user_memory.mmap(p, hint, length, prot, flags, .{ .node = memfd.node(mem.?), .offset = at, .writable = writable });
}
