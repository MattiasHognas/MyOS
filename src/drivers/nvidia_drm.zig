//! The render node NVK talks to: nouveau's uAPI (`nouveau_drm.h`) as Mesa's
//! NVK uses it, served by the driver process over the kernel's served DRM
//! node (`pcidev_uapi.zig`, "A DRM render node whose driver is the
//! process").
//!
//! - `GETPARAM`: the values NVK asks for (`nouveau_abi16.c`).
//! - `NVIF`, the subset NVK's winsys sends (`nouveau_abi16_ioctl`): a
//!   device object and its `NV_DEVICE_V0_INFO`, a channel's classes
//!   (`SCLASS`), engine objects made and deleted on a channel.
//! - `CHANNEL_ALLOC` and `CHANNEL_FREE`: a channel of the graphics
//!   engine or of a copy engine of its own (`NOUVEAU_FIFO_ENGINE_GR`,
//!   `_CE`) in the file's address space.
//! - `GEM_NEW` and `GEM_INFO`: buffers the kernel's GEM handles name,
//!   in VRAM (through BAR 1, `DRM_BUFFER_BAR`) or in system memory
//!   (`DRM_BUFFER_NEW`); `GEM_CPU_PREP`; `GEM_PUSHBUF` only as nouveau
//!   answers it under `VM_INIT` (`ENOSYS`).
//! - `VM_INIT`, `VM_BIND` (sync, and async with sync objects to wait
//!   for and signal), `EXEC` (pushes on a channel, in and out sync
//!   objects), checked as nouveau's `nouveau_uvmm.c` and
//!   `nouveau_exec.c` check them, with their errors.
//! - `GET_ZCULL_INFO`.
//!
//! A request is answered in rounds, as the served node asks: the
//! caller's memory the argument points at (bind ops, pushes, syncs) is
//! asked for first; then the GEM handles it names, eight at a time, and
//! the points of sync objects to wait for, eight at a time, which the
//! kernel waits for on the caller's thread; then it runs. Each round
//! names the memory again, since the kernel reads only what the last
//! answer named. At most `NODE_ROUNDS` rounds: a request that needs more
//! (more than 56 handles or sync points) is refused with `E2BIG`, as is
//! one with more than eight objects to signal. Fences are the kernel's:
//! an answer names a fence id for each object to signal, and the driver
//! signals it (`DRM_FENCE_SIGNAL`) once the work is done, or with
//! `ENODEV` when its channel was killed or freed first.
//!
//! A request that cannot go on yet is held, and answered later from
//! `service`: a `GEM_CPU_PREP` on a buffer still in use, and an `EXEC`
//! whose channel's ring has no room for it or whose file's share of the
//! pending work is full (nouveau's scheduler queues such work; the driver's
//! one thread never waits for a ring on a program's behalf). A channel's
//! held work runs in the order it came. A held request of a file that is
//! closed, or of a channel that is freed, is answered `ENODEV`.
//!
//! A `VM_BIND` whose ops fail part way is undone (nouveau's
//! `nouveau_uvmm_bind_job_submit` unwinds too): the mappings and regions
//! are as before it. Every number a program gives is checked before it
//! is added to or shifted: a range that wraps is `EINVAL`, never a trap
//! in the driver, which serves every program on the card.
//!
//! The memory comes through the memory part's interface
//! (`nvidia_memif.zig`), the channels through `nvidia_chan.zig`, and the
//! node through `Node`, so that the host tests stand in for both.

const std = @import("std");
const chan = @import("nvidia_chan.zig");
const memory = @import("nvidia_memif.zig");
const regs = @import("nvidia_regs.zig");

const Mem = memory.Mem;

// Linux's error numbers.
pub const ENOENT = 2;
pub const E2BIG = 7;
pub const ENOMEM = 12;
pub const EBUSY = 16;
pub const EEXIST = 17;
pub const ENODEV = 19;
pub const EINVAL = 22;
pub const ENOTTY = 25;
pub const ENOSPC = 28;
pub const ENOSYS = 38;

// The served node's limits and layout, as `pcidev_uapi.zig` has them
// (the host tests hold the two against each other).
pub const NODE_RANGES = 16;
pub const NODE_ROUNDS = 8;
pub const NODE_HANDLES = 8;
pub const NODE_GIVES = 4;
pub const NODE_SYNCS = 8;
pub const NODE_DATA: u64 = (64 << 10) - 1024;
pub const NODE_NOWHERE: u32 = 0xFFFF_FFFF;

pub const Range = extern struct { address: u64 = 0, len: u64 = 0 };
pub const Wait = extern struct { handle: u32 = 0, flags: u32 = 0, point: u64 = 0, status: i32 = 0, pad: u32 = 0 };
pub const Signal = extern struct { handle: u32 = 0, flags: u32 = 0, point: u64 = 0, fence: u64 = 0 };
pub const Give = extern struct { id: u64 = 0, handle_at: u32 = NODE_NOWHERE, offset_at: u32 = NODE_NOWHERE };

/// A request as the node gives it: its slot, file and `ioctl` number,
/// the round, its data (the argument, then the ranges the last answer
/// named, each at the next multiple of 8: `layout`), the ids of the
/// handles the last answer named and the statuses of its waits.
pub const Request = struct {
    slot: u32,
    file: u64,
    cmd: u32,
    round: u32,
    data: []u8,
    ids: [NODE_HANDLES]u64 = @splat(0),
    waits: [NODE_SYNCS]Wait = @splat(.{}),
};

/// The answer: done (the result, the argument given back in the data's
/// start), asked again, or held (answered later from `service`).
pub const Answer = struct {
    kind: enum { done, retry, hold } = .done,
    result: i64 = 0,
    n_ranges: u32 = 0,
    ranges: [NODE_RANGES]Range = @splat(.{}),
    n_handles: u32 = 0,
    handles: [NODE_HANDLES]u32 = @splat(0),
    n_gives: u32 = 0,
    gives: [NODE_GIVES]Give = @splat(.{}),
    n_waits: u32 = 0,
    waits: [NODE_SYNCS]Wait = @splat(.{}),
    n_signals: u32 = 0,
    signals: [NODE_SYNCS]Signal = @splat(.{}),
};

/// Where each range is in a request's data after an argument of
/// `arg_size` bytes; null if they do not fit (`pcidev_uapi.nodeLayout`).
pub fn layout(arg_size: u64, ranges: []const Range, at: []u64) ?u64 {
    if (ranges.len > NODE_RANGES or arg_size > NODE_DATA) return null;
    var end: u64 = arg_size;
    for (ranges, 0..) |r, i| {
        const start = (end + 7) & ~@as(u64, 7);
        if (r.len > NODE_DATA or start > NODE_DATA - r.len) return null;
        at[i] = start;
        end = start + r.len;
    }
    return end;
}

/// What the driver asks of the kernel's node besides answers: buffers
/// made and freed, fences signalled.
pub const Node = struct {
    ctx: *anyopaque,
    vt: *const VTable,

    pub const Error = error{Refused};
    pub const VTable = struct {
        /// A buffer of system memory (`DRM_BUFFER_NEW`): its bus address.
        bufferNew: *const fn (ctx: *anyopaque, id: u64, size: u64) Error!u64,
        /// A buffer of BAR `bar`'s pages at `at` (`DRM_BUFFER_BAR`).
        bufferBar: *const fn (ctx: *anyopaque, id: u64, bar: u32, at: u64, size: u64) Error!void,
        bufferFree: *const fn (ctx: *anyopaque, id: u64) void,
        /// `DRM_FENCE_SIGNAL`.
        fenceSignal: *const fn (ctx: *anyopaque, id: u64, err: i32) void,
    };
};

// The uAPI.

pub const DRM_COMMAND_BASE = 0x40;
pub const NOUVEAU_GETPARAM = 0x00;
pub const NOUVEAU_CHANNEL_ALLOC = 0x02;
pub const NOUVEAU_CHANNEL_FREE = 0x03;
pub const NOUVEAU_NVIF = 0x07;
pub const NOUVEAU_VM_INIT = 0x10;
pub const NOUVEAU_VM_BIND = 0x11;
pub const NOUVEAU_EXEC = 0x12;
pub const NOUVEAU_GET_ZCULL_INFO = 0x13;
pub const NOUVEAU_GEM_NEW = 0x40;
pub const NOUVEAU_GEM_PUSHBUF = 0x41;
pub const NOUVEAU_GEM_CPU_PREP = 0x42;
pub const NOUVEAU_GEM_CPU_FINI = 0x43;
pub const NOUVEAU_GEM_INFO = 0x44;

/// An ioctl number of nouveau's: `DRM_IOC(dir, 'd', DRM_COMMAND_BASE +
/// nr, size)`.
pub fn ioctlNumber(nr: u32, size: u32, dir: u32) u32 {
    return (dir << 30) | (size << 16) | ('d' << 8) | (DRM_COMMAND_BASE + nr);
}
pub const IOC_W: u32 = 1;
pub const IOC_R: u32 = 2;
pub const IOC_RW: u32 = 3;

pub const GetParam = extern struct { param: u64, value: u64 };
pub const GETPARAM_PCI_VENDOR = 3;
pub const GETPARAM_PCI_DEVICE = 4;
pub const GETPARAM_BUS_TYPE = 5;
pub const GETPARAM_FB_SIZE = 8;
pub const GETPARAM_AGP_SIZE = 9;
pub const GETPARAM_CHIPSET_ID = 11;
pub const GETPARAM_VM_VRAM_BASE = 12;
pub const GETPARAM_GRAPH_UNITS = 13;
pub const GETPARAM_PTIMER_TIME = 14;
pub const GETPARAM_HAS_BO_USAGE = 15;
pub const GETPARAM_HAS_PAGEFLIP = 16;
pub const GETPARAM_EXEC_PUSH_MAX = 17;
pub const GETPARAM_VRAM_BAR_SIZE = 18;
pub const GETPARAM_VRAM_USED = 19;
pub const GETPARAM_HAS_VMA_TILEMODE = 20;

pub const ChannelAlloc = extern struct {
    fb_ctxdma_handle: u32 = 0,
    tt_ctxdma_handle: u32 = 0,
    channel: i32 = 0,
    pushbuf_domains: u32 = 0,
    notifier_handle: u32 = 0,
    subchan: [8][2]u32 = std.mem.zeroes([8][2]u32),
    nr_subchan: u32 = 0,
};
pub const FIFO_ENGINE_GR: u32 = 0x01;
pub const FIFO_ENGINE_CE: u32 = 0x30;
pub const FIFO_ENGINE_NVDEC: u32 = 0x300;

pub const GEM_DOMAIN_CPU: u32 = 1 << 0;
pub const GEM_DOMAIN_VRAM: u32 = 1 << 1;
pub const GEM_DOMAIN_GART: u32 = 1 << 2;
pub const GEM_DOMAIN_MAPPABLE: u32 = 1 << 3;
pub const GEM_DOMAIN_COHERENT: u32 = 1 << 4;
pub const GEM_DOMAIN_NO_SHARE: u32 = 1 << 5;

pub const GemInfo = extern struct {
    handle: u32 = 0,
    domain: u32 = 0,
    size: u64 = 0,
    offset: u64 = 0,
    map_handle: u64 = 0,
    tile_mode: u32 = 0,
    tile_flags: u32 = 0,
};
pub const GemNew = extern struct { info: GemInfo = .{}, channel_hint: u32 = 0, alignment: u32 = 0 };
pub const GemCpuPrep = extern struct { handle: u32, flags: u32 };
pub const CPU_PREP_NOWAIT: u32 = 1;
pub const GemPushbuf = extern struct {
    channel: u32 = 0,
    nr_buffers: u32 = 0,
    buffers: u64 = 0,
    nr_relocs: u32 = 0,
    nr_push: u32 = 0,
    relocs: u64 = 0,
    push: u64 = 0,
    suffix0: u32 = 0,
    suffix1: u32 = 0,
    vram_available: u64 = 0,
    gart_available: u64 = 0,
};

pub const VmInit = extern struct { kernel_managed_addr: u64, kernel_managed_size: u64 };
pub const Sync = extern struct { flags: u32, handle: u32, timeline_value: u64 };
pub const SYNC_SYNCOBJ: u32 = 0;
pub const SYNC_TIMELINE_SYNCOBJ: u32 = 1;
pub const SYNC_TYPE_MASK: u32 = 0xf;
pub const BindOp = extern struct { op: u32, flags: u32, handle: u32, pad: u32, addr: u64, bo_offset: u64, range: u64 };
pub const BIND_OP_MAP: u32 = 0;
pub const BIND_OP_UNMAP: u32 = 1;
pub const BIND_SPARSE: u32 = 1 << 8;
pub const VmBind = extern struct { op_count: u32, flags: u32, wait_count: u32, sig_count: u32, wait_ptr: u64, sig_ptr: u64, op_ptr: u64 };
pub const BIND_RUN_ASYNC: u32 = 1;
pub const ExecPush = extern struct { va: u64, va_len: u32, flags: u32 };
pub const EXEC_PUSH_NO_PREFETCH: u32 = 1;
pub const Exec = extern struct { channel: u32, push_count: u32, wait_count: u32, sig_count: u32, wait_ptr: u64, sig_ptr: u64, push_ptr: u64 };
pub const ZcullInfo = extern struct { v: [12]u32 = @splat(0) };

// NVIF.
pub const NvifIoctl = extern struct { version: u8, type: u8, pad: [4]u8, owner: u8, route: u8, token: u64 align(4), object: u64 align(4) };
pub const NVIF_SCLASS = 1;
pub const NVIF_NEW = 2;
pub const NVIF_DEL = 3;
pub const NVIF_MTHD = 4;
pub const NvifNew = extern struct { version: u8, pad: [6]u8, route: u8, token: u64 align(4), object: u64 align(4), handle: u32, oclass: i32 };
pub const NvifMthd = extern struct { version: u8, method: u8, pad: [6]u8 };
pub const NvifSclass = extern struct { version: u8, count: u8, pad: [6]u8 };
pub const NvifOclass = extern struct { oclass: i32, minver: i16, maxver: i16 };
pub const NV_DEVICE: i32 = 0x80;
pub const NV_DEVICE_V0_INFO: u8 = 0;
pub const DeviceInfo = extern struct {
    version: u8 = 0,
    platform: u8 = 0,
    chipset: u16 = 0,
    revision: u8 = 0,
    family: u8 = 0,
    pad: [2]u8 = .{ 0, 0 },
    ram_size: u64 = 0,
    ram_user: u64 = 0,
    chip: [16]u8 = @splat(0),
    name: [64]u8 = @splat(0),
};
pub const PLATFORM_PCIE: u8 = 3;
pub const FAMILY_BLACKWELL: u8 = 0x10;

comptime {
    std.debug.assert(@sizeOf(GetParam) == 16);
    std.debug.assert(@sizeOf(ChannelAlloc) == 88);
    std.debug.assert(@sizeOf(GemInfo) == 40);
    std.debug.assert(@sizeOf(GemNew) == 48);
    std.debug.assert(@sizeOf(GemPushbuf) == 64);
    std.debug.assert(@sizeOf(VmInit) == 16);
    std.debug.assert(@sizeOf(Sync) == 16);
    std.debug.assert(@sizeOf(BindOp) == 40);
    std.debug.assert(@sizeOf(VmBind) == 40);
    std.debug.assert(@sizeOf(ExecPush) == 16);
    std.debug.assert(@sizeOf(Exec) == 40);
    std.debug.assert(@sizeOf(ZcullInfo) == 48);
    std.debug.assert(@sizeOf(NvifIoctl) == 24);
    std.debug.assert(@sizeOf(NvifNew) == 32);
    std.debug.assert(@sizeOf(NvifMthd) == 8);
    std.debug.assert(@sizeOf(DeviceInfo) == 104);
}

/// What the render node says of the card.
pub const Info = struct {
    vendor: u16,
    device: u16,
    /// `NV_PMC_BOOT_42`'s chip id (0x1b3 for GB203) and revision.
    chipset: u16,
    revision: u8 = 0,
    fb_size: u64,
    gart_size: u64,
    bar1_size: u64,
    chip: []const u8 = "GB20x",
    name: []const u8 = "NVIDIA GeForce",
};

// Limits.

pub const MAX_FILES = 32;
pub const MAX_BUFFERS = 1024;
pub const MAX_MAPPINGS = 1024;
pub const MAX_REGIONS = 64;
pub const MAX_CHANNELS = 8;
pub const MAX_NVIF = 32;
pub const MAX_JOBS = 1024;
pub const MAX_PENDING_SIGNALS = 1024;
/// What one file holds at most of the tables all files share: half the
/// buffers (those it made) and half the pending work, so that one
/// program leaves the others some. Linux has no such tables, and no
/// limit of this kind; a file's channels, mappings, regions and NVIF
/// objects are tables of its own.
pub const MAX_FILE_BUFFERS = MAX_BUFFERS / 2;
pub const MAX_FILE_JOBS = MAX_JOBS / 2;
/// Handles of one request, across its rounds (one round asks for the
/// caller's memory).
pub const MAX_REQ_HANDLES = NODE_HANDLES * (NODE_ROUNDS - 1);
/// A held request answered `EBUSY` after this: a `GEM_CPU_PREP`, as
/// nouveau's 30 s wait would have, and an `EXEC` whose channel's ring
/// or whose file's share of the pending work stayed full (nouveau's
/// scheduler would keep it, and call its channel hung after 10 s);
/// below the node's 10 s.
pub const HOLD_US: u64 = 5_000_000;
pub const SLOTS = 16;
/// The GPU's timer read again at most this often while its high word
/// changes under the read.
pub const PTIMER_TRIES = 8;

const Bo = struct {
    id: u64 = 0,
    /// The file that made it (`MAX_FILE_BUFFERS`).
    file: u64 = 0,
    size: u64 = 0,
    domain: u32 = 0,
    tile_flags: u32 = 0,
    tile_mode: u32 = 0,
    vram: ?memory.Vram = null,
    sys_iova: u64 = 0,
    /// The kernel let go of it (its last handle gone): freed once no
    /// mapping holds it.
    released: bool = false,
    maps: u32 = 0,
};

const Mapping = struct { va: u64 = 0, range: u64 = 0, bo: u64 = 0, bo_offset: u64 = 0, kind: u8 = 0 };
const Region = struct { va: u64 = 0, range: u64 = 0 };
const Nvif = struct { token: u64 = 0, used: bool = false, device: bool = false, chid: u32 = 0, handle: u32 = 0 };

pub fn Drm(comptime Bus: type) type {
    return struct {
        const Self = @This();
        pub const FifoT = chan.Fifo(Bus);
        pub const Channel = FifoT.Channel;

        fifo: *FifoT,
        mem: Mem,
        node: Node,
        info: Info,
        files: [MAX_FILES]File = @splat(.{}),
        bos: [MAX_BUFFERS]Bo = @splat(.{}),
        next_bo: u64 = 1,
        next_fence: u64 = 1,
        vram_used: u64 = 0,
        jobs: [MAX_JOBS]Job = @splat(.{}),
        job_serial: u64 = 0,
        /// Fences to signal once the answer that named them is out.
        signals: [MAX_PENDING_SIGNALS]struct { id: u64, err: i32 } = undefined,
        n_signals: u32 = 0,
        slots: [SLOTS]Slot = @splat(.{}),
        /// Held requests answered by `service`, for the caller to post.
        done: [SLOTS]?struct { slot: u32, answer: Answer } = @splat(null),
        /// The order held requests came in.
        hold_serial: u64 = 0,
        /// A file's mappings and regions as a `VM_BIND` found them, put
        /// back if one of its ops fails; and buffers not freed while it
        /// runs (so that what is put back still has its memory).
        undo_maps: [MAX_MAPPINGS]Mapping = undefined,
        undo_n: u32 = 0,
        undo_regions: [MAX_REGIONS]Region = undefined,
        binding: bool = false,

        pub const File = struct {
            used: bool = false,
            file: u64 = 0,
            vm: bool = false,
            vas: memory.VaSpace = undefined,
            kernel: chan.VaRange = undefined,
            maps: [MAX_MAPPINGS]Mapping = @splat(.{}),
            n_maps: u32 = 0,
            regions: [MAX_REGIONS]Region = @splat(.{}),
            channels: [MAX_CHANNELS]?*Channel = @splat(null),
            nvif: [MAX_NVIF]Nvif = @splat(.{}),
        };

        const Job = struct {
            used: bool = false,
            serial: u64 = 0,
            file: u64 = 0,
            ch: ?*Channel = null,
            seq: u32 = 0,
            fences: [NODE_SYNCS]u64 = @splat(0),
            n: u32 = 0,
        };

        const Held = enum { no, prep, exec };

        /// A request's state across its rounds.
        const Slot = struct {
            ids: [MAX_REQ_HANDLES]struct { handle: u32, id: u64 } = undefined,
            n_ids: u32 = 0,
            /// The handles the last answer named.
            asked: [NODE_HANDLES]u32 = @splat(0),
            n_asked: u32 = 0,
            /// Waits done, and those the last answer named.
            waited: u32 = 0,
            n_waiting: u32 = 0,
            /// A held request: its file, when it came and until when it
            /// is held.
            held: Held = .no,
            file: u64 = 0,
            order: u64 = 0,
            deadline: u64 = 0,
            /// A held `GEM_CPU_PREP`: its buffer and the work it waits
            /// for.
            bo: u64 = 0,
            upto: u64 = 0,
            /// A held `EXEC`: its channel, pushes and objects to signal,
            /// kept here until the ring and the file's share of the
            /// pending work have room.
            ch: ?*Channel = null,
            n_push: u32 = 0,
            pushes: [chan.EXEC_PUSH_MAX]chan.Push = undefined,
            n_sigs: u32 = 0,
            sigs: [NODE_SYNCS]Sync = undefined,
        };

        /// Set up in place: the state is large (a file's mappings).
        pub fn setup(d: *Self, fifo: *FifoT, mem: Mem, node: Node, info: Info) void {
            d.* = .{ .fifo = fifo, .mem = mem, .node = node, .info = info };
        }

        fn nowUs(d: *Self) u64 {
            return d.fifo.rm.x.nowUs();
        }

        // Files.

        /// An `open`: 0, or `-ENOMEM` when no room for another file.
        pub fn open(d: *Self, file: u64) i32 {
            for (&d.files) |*f| if (!f.used) {
                f.* = .{ .used = true, .file = file };
                return 0;
            };
            return -ENOMEM;
        }

        pub fn fileOf(d: *Self, file: u64) ?*File {
            for (&d.files) |*f| if (f.used and f.file == file) return f;
            return null;
        }

        /// The last `close` of a file: its channels, mappings, address
        /// space and objects gone; its pending work's fences signalled
        /// with `ENODEV`.
        pub fn close(d: *Self, file: u64) void {
            const f = d.fileOf(file) orelse return;
            for (&f.channels) |*c| if (c.*) |ch| {
                d.dropChannel(f, ch);
                c.* = null;
            };
            if (f.vm) {
                while (f.n_maps > 0) d.unmapAt(f, f.n_maps - 1);
                for (&f.regions) |*r| if (r.range != 0) {
                    d.mem.sparse(f.vas, r.va, r.range, false) catch {};
                    r.* = .{};
                };
                d.mem.freeVaSpace(f.vas);
            }
            // What it still waits for is answered, whoever still listens.
            for (&d.slots, 0..) |*s, i| if (s.held != .no and s.file == file) d.endHeld(i, -ENODEV);
            f.* = .{};
        }

        /// A held request answered with `result` (`takeDone` gives it
        /// out).
        fn endHeld(d: *Self, i: usize, result: i64) void {
            d.slots[i].held = .no;
            d.slots[i].ch = null;
            d.done[i] = .{ .slot = @intCast(i), .answer = .{ .result = result } };
        }

        /// The kernel let go of a buffer (its last handle): freed now, or
        /// when its last mapping goes.
        pub fn release(d: *Self, id: u64) void {
            const b = d.bo(id) orelse return;
            b.released = true;
            if (b.maps == 0 and !d.binding) d.freeBo(b);
        }

        pub fn bo(d: *Self, id: u64) ?*Bo {
            if (id == 0) return null;
            for (&d.bos) |*b| if (b.id == id) return b;
            return null;
        }

        /// The buffer gone. Once the card may still reach what is given
        /// back (`Mem.quarantined`), a buffer of the kernel's memory is
        /// left with the kernel as it is, pinned: the driver does not
        /// say it is free.
        fn freeBo(d: *Self, b: *Bo) void {
            if (b.vram != null or !d.mem.quarantined()) d.node.vt.bufferFree(d.node.ctx, b.id);
            if (b.vram) |v| {
                d.mem.freeVram(v);
                d.vram_used -= v.size;
            }
            b.* = .{};
        }

        /// Buffers held (tests).
        pub fn buffers(d: *const Self) u32 {
            var n: u32 = 0;
            for (d.bos) |b| n += @intFromBool(b.id != 0);
            return n;
        }

        pub fn filesOpen(d: *const Self) u32 {
            var n: u32 = 0;
            for (d.files) |f| n += @intFromBool(f.used);
            return n;
        }

        // Requests.

        /// A request's round answered into `a`.
        pub fn ioctl(d: *Self, req: *Request, a: *Answer) void {
            a.* = .{};
            const s = &d.slots[req.slot % SLOTS];
            if (req.round == 0) s.* = .{};
            const r = d.dispatch(req, s, a);
            if (r >= 0 and a.kind == .hold) return;
            if (r >= 0 and a.kind == .retry) {
                if (req.round + 1 > NODE_ROUNDS) a.* = .{ .result = -E2BIG };
                return;
            }
            // Done: nothing of the caller's written back but the
            // argument; on an error, nothing given or signalled.
            a.kind = .done;
            a.result = r;
            a.n_ranges = 0;
            a.n_handles = 0;
            a.n_waits = 0;
            if (r < 0) {
                a.n_gives = 0;
                a.n_signals = 0;
            }
        }

        fn dispatch(d: *Self, req: *Request, s: *Slot, a: *Answer) i64 {
            const cmd = req.cmd;
            if ((cmd >> 8) & 0xff != 'd' or cmd & 0xff < DRM_COMMAND_BASE) return -ENOTTY;
            const nr = (cmd & 0xff) - DRM_COMMAND_BASE;
            const size = (cmd >> 16) & 0x3fff;
            const f = d.fileOf(req.file) orelse return -ENODEV;
            const arg = req.data[0..@min(size, req.data.len)];
            return switch (nr) {
                NOUVEAU_GETPARAM => d.getParam(arg),
                NOUVEAU_CHANNEL_ALLOC => d.channelAlloc(f, arg),
                NOUVEAU_CHANNEL_FREE => d.channelFree(f, arg),
                NOUVEAU_NVIF => d.nvif(f, arg),
                NOUVEAU_VM_INIT => d.vmInit(f, arg),
                NOUVEAU_VM_BIND => d.vmBind(f, req, s, a, arg),
                NOUVEAU_EXEC => d.exec(f, req, s, a, arg),
                NOUVEAU_GET_ZCULL_INFO => d.zcull(arg),
                NOUVEAU_GEM_NEW => d.gemNew(f, arg, a),
                NOUVEAU_GEM_INFO => d.gemInfo(req, s, a, arg),
                NOUVEAU_GEM_CPU_PREP => d.cpuPrep(f, req, s, a, arg),
                NOUVEAU_GEM_CPU_FINI => 0,
                NOUVEAU_GEM_PUSHBUF => d.pushbuf(f, arg),
                else => -EINVAL,
            };
        }

        /// The argument as `T`, bytes the caller did not give read as 0
        /// (as Linux's `drm_ioctl` copies a shorter argument).
        fn get(comptime T: type, arg: []const u8) T {
            var v = std.mem.zeroes(T);
            const n = @min(arg.len, @sizeOf(T));
            @memcpy(std.mem.asBytes(&v)[0..n], arg[0..n]);
            return v;
        }

        fn put(comptime T: type, arg: []u8, v: *const T) void {
            const n = @min(arg.len, @sizeOf(T));
            @memcpy(arg[0..n], std.mem.asBytes(v)[0..n]);
        }

        fn getParam(d: *Self, arg: []u8) i64 {
            var p = get(GetParam, arg);
            p.value = switch (p.param) {
                GETPARAM_PCI_VENDOR => d.info.vendor,
                GETPARAM_PCI_DEVICE => d.info.device,
                GETPARAM_BUS_TYPE => 2,
                GETPARAM_FB_SIZE => d.info.fb_size,
                GETPARAM_AGP_SIZE => d.info.gart_size,
                GETPARAM_CHIPSET_ID => d.info.chipset,
                GETPARAM_VM_VRAM_BASE => 0,
                GETPARAM_GRAPH_UNITS => d.fifo.graphUnits(),
                GETPARAM_PTIMER_TIME => d.ptimer(),
                GETPARAM_HAS_BO_USAGE, GETPARAM_HAS_PAGEFLIP, GETPARAM_HAS_VMA_TILEMODE => 1,
                GETPARAM_EXEC_PUSH_MAX => chan.EXEC_PUSH_MAX,
                GETPARAM_VRAM_BAR_SIZE => d.info.bar1_size,
                GETPARAM_VRAM_USED => d.vram_used,
                else => return -EINVAL,
            };
            put(GetParam, arg, &p);
            return 0;
        }

        fn ptimer(d: *Self) u64 {
            return timerRead(d.fifo.rm.x);
        }

        fn zcull(d: *Self, arg: []u8) i64 {
            const z = d.fifo.zcull;
            if (z.width_align_pixels == 0) return -ENOTTY;
            var out: ZcullInfo = .{};
            @memcpy(std.mem.asBytes(&out)[0..40], std.mem.asBytes(&z));
            out.v[10] = d.fifo.zcull_ctxsw.size;
            out.v[11] = d.fifo.zcull_ctxsw.alignment;
            put(ZcullInfo, arg, &out);
            return 0;
        }

        // Channels.

        fn channelAlloc(d: *Self, f: *File, arg: []u8) i64 {
            var p = get(ChannelAlloc, arg);
            if (!f.vm) return -ENOSYS;
            const kind: chan.Kind = if (p.fb_ctxdma_handle != 0xffff_ffff) .gr else switch (p.tt_ctxdma_handle) {
                FIFO_ENGINE_GR => .gr,
                FIFO_ENGINE_CE => .ce,
                else => return -EINVAL,
            };
            const slot = for (&f.channels) |*c| {
                if (c.* == null) break c;
            } else return -ENOSPC;
            const ch = d.fifo.newChannel(kind, f.vas, &f.kernel) catch |e| return errno(e);
            slot.* = ch;
            p.channel = @intCast(ch.chid);
            p.pushbuf_domains = GEM_DOMAIN_VRAM | GEM_DOMAIN_GART;
            p.nr_subchan = 0;
            put(ChannelAlloc, arg, &p);
            return 0;
        }

        fn findChannel(f: *File, chid: u32) ?*?*Channel {
            for (&f.channels) |*c| if (c.*) |ch| if (ch.chid == chid) return c;
            return null;
        }

        fn channelFree(d: *Self, f: *File, arg: []u8) i64 {
            const chid = get(extern struct { channel: i32 }, arg).channel;
            if (chid < 0) return -ENOENT;
            const c = findChannel(f, @intCast(chid)) orelse return -ENOENT;
            d.dropChannel(f, c.*.?);
            c.* = null;
            return 0;
        }

        /// A channel freed: its NVIF objects, its pending work's fences
        /// (`ENODEV`), its objects on GSP-RM and its memory.
        fn dropChannel(d: *Self, f: *File, ch: *Channel) void {
            for (&f.nvif) |*o| if (o.used and !o.device and o.chid == ch.chid) {
                o.* = .{};
            };
            for (&d.jobs) |*j| if (j.used and j.ch == ch) d.endJob(j, -ENODEV);
            for (&d.slots, 0..) |*s, i| if (s.held == .exec and s.ch == ch) d.endHeld(i, -ENODEV);
            d.fifo.freeChannel(ch);
        }

        // NVIF.

        fn nvif(d: *Self, f: *File, arg: []u8) i64 {
            if (arg.len < @sizeOf(NvifIoctl)) return -EINVAL;
            const h = get(NvifIoctl, arg);
            if (h.version != 0 or (h.route != 0 and h.route != 0xff)) return -EINVAL;
            const body = arg[@sizeOf(NvifIoctl)..];
            return switch (h.type) {
                NVIF_SCLASS => d.nvifSclass(f, h, body),
                NVIF_NEW => d.nvifNew(f, h, body),
                NVIF_DEL => nvifDel(d, f, h, body),
                NVIF_MTHD => d.nvifMthd(f, h, body),
                else => -EINVAL,
            };
        }

        fn nvifFind(f: *File, token: u64) ?*Nvif {
            for (&f.nvif) |*o| if (o.used and o.token == token) return o;
            return null;
        }

        fn nvifSclass(d: *Self, f: *File, h: NvifIoctl, body: []u8) i64 {
            _ = d;
            if (h.route == 0 or body.len < @sizeOf(NvifSclass)) return -EINVAL;
            var s = get(NvifSclass, body);
            const rest = body[@sizeOf(NvifSclass)..];
            if (rest.len != @as(usize, s.count) * @sizeOf(NvifOclass)) return -EINVAL;
            if (h.token > 0xffff_ffff) return -EINVAL;
            const c = findChannel(f, @intCast(h.token)) orelse return -EINVAL;
            const classes = c.*.?.classes();
            for (classes[0..@min(classes.len, s.count)], 0..) |class, i| {
                const o: NvifOclass = .{ .oclass = @intCast(class), .minver = -1, .maxver = -1 };
                @memcpy(rest[i * 8 ..][0..8], std.mem.asBytes(&o));
            }
            s.count = @intCast(classes.len);
            put(NvifSclass, body, &s);
            return 0;
        }

        fn nvifNew(d: *Self, f: *File, h: NvifIoctl, body: []u8) i64 {
            if (body.len < @sizeOf(NvifNew)) return -EINVAL;
            const n = get(NvifNew, body);
            if (n.version != 0) return -EINVAL;
            const slot = for (&f.nvif) |*o| {
                if (!o.used) break o;
            } else return -ENOMEM;
            if (nvifFind(f, n.object) != null) return -EEXIST;
            if (h.route == 0) {
                if (h.object != 0 or n.oclass != NV_DEVICE) return -EINVAL;
                slot.* = .{ .used = true, .token = n.object, .device = true };
                return 0;
            }
            if (h.token > 0xffff_ffff) return -EINVAL;
            const c = findChannel(f, @intCast(h.token)) orelse return -EINVAL;
            const ch = c.*.?;
            if (n.oclass < 0) return -EINVAL;
            const handle = d.fifo.newObject(ch, @intCast(n.oclass)) catch |e| return switch (e) {
                error.BadClass => -ENODEV,
                else => errno(e),
            };
            slot.* = .{ .used = true, .token = n.object, .chid = ch.chid, .handle = handle };
            return 0;
        }

        fn nvifDel(d: *Self, f: *File, h: NvifIoctl, body: []u8) i64 {
            if (h.route != 0 or body.len != 0) return -EINVAL;
            const o = nvifFind(f, h.object) orelse return 0;
            if (!o.device) if (findChannel(f, o.chid)) |c| d.fifo.freeObject(c.*.?, o.handle);
            o.* = .{};
            return 0;
        }

        fn nvifMthd(d: *Self, f: *File, h: NvifIoctl, body: []u8) i64 {
            if (h.route != 0 or body.len < @sizeOf(NvifMthd)) return -EINVAL;
            const m = get(NvifMthd, body);
            const o = nvifFind(f, h.object) orelse return -EINVAL;
            if (!o.device) return -EINVAL;
            const rest = body[@sizeOf(NvifMthd)..];
            if (m.method != NV_DEVICE_V0_INFO or rest.len != @sizeOf(DeviceInfo)) return -EINVAL;
            if (rest[0] != 0) return -EINVAL;
            var info: DeviceInfo = .{
                .platform = PLATFORM_PCIE,
                .chipset = d.info.chipset,
                .revision = d.info.revision,
                .family = FAMILY_BLACKWELL,
                .ram_size = d.info.fb_size,
                .ram_user = d.info.fb_size,
            };
            const cn = @min(d.info.chip.len, 15);
            @memcpy(info.chip[0..cn], d.info.chip[0..cn]);
            const nn = @min(d.info.name.len, 63);
            @memcpy(info.name[0..nn], d.info.name[0..nn]);
            @memcpy(rest, std.mem.asBytes(&info));
            return 0;
        }

        // Buffers.

        fn gemNew(d: *Self, f: *File, arg: []u8, a: *Answer) i64 {
            var p = get(GemNew, arg);
            const domain = p.info.domain;
            if (p.info.size == 0 or p.info.size > memory.VA_END) return -EINVAL;
            if (domain & (GEM_DOMAIN_VRAM | GEM_DOMAIN_GART) == 0) return -EINVAL;
            if (p.alignment != 0 and !std.math.isPowerOfTwo(p.alignment)) return -EINVAL;
            const size = std.mem.alignForward(u64, p.info.size, memory.PAGE);
            var mine: u32 = 0;
            for (d.bos) |x| mine += @intFromBool(x.id != 0 and x.file == f.file);
            if (mine >= MAX_FILE_BUFFERS) return -ENOMEM;
            const b = for (&d.bos) |*x| {
                if (x.id == 0) break x;
            } else return -ENOMEM;
            const id = d.next_bo;
            var placed: u32 = 0;
            // Never more than the card has, or than it reaches of the
            // machine's memory: neither is asked for.
            if (domain & GEM_DOMAIN_VRAM != 0 and size <= d.info.fb_size) vram: {
                const v = d.mem.allocVram(size, @max(p.alignment, memory.PAGE), true) catch break :vram;
                const at = v.bar1 orelse {
                    d.mem.freeVram(v);
                    break :vram;
                };
                d.node.vt.bufferBar(d.node.ctx, id, 1, at, v.size) catch {
                    d.mem.freeVram(v);
                    break :vram;
                };
                b.* = .{ .id = id, .size = size, .domain = GEM_DOMAIN_VRAM, .vram = v };
                d.vram_used += v.size;
                placed = GEM_DOMAIN_VRAM;
            }
            if (placed == 0) {
                if (domain & GEM_DOMAIN_GART == 0 or size > d.info.gart_size) return -ENOMEM;
                const iova = d.node.vt.bufferNew(d.node.ctx, id, size) catch return -ENOMEM;
                b.* = .{ .id = id, .size = size, .domain = GEM_DOMAIN_GART, .sys_iova = iova };
                placed = GEM_DOMAIN_GART;
            }
            d.next_bo += 1;
            b.file = f.file;
            b.tile_flags = p.info.tile_flags;
            b.tile_mode = p.info.tile_mode;
            p.info.domain = placed;
            p.info.size = size;
            p.info.offset = 0;
            put(GemNew, arg, &p);
            a.gives[0] = .{ .id = id, .handle_at = 0, .offset_at = @offsetOf(GemInfo, "map_handle") };
            a.n_gives = 1;
            return 0;
        }

        /// The handles in `want` resolved, asking for those not yet
        /// (the first round names them; the next gives their ids). True
        /// once all are known.
        fn resolve(s: *Slot, req: *const Request, want: []const u32, a: *Answer) bool {
            takeIds(s, req);
            var all = true;
            for (want) |h| {
                if (idIn(s, h) != null) continue;
                all = false;
                if (a.n_handles < NODE_HANDLES and std.mem.indexOfScalar(u32, a.handles[0..a.n_handles], h) == null) {
                    a.handles[a.n_handles] = h;
                    a.n_handles += 1;
                }
            }
            if (!all) {
                s.asked = a.handles;
                s.n_asked = a.n_handles;
                a.kind = .retry;
            }
            return all;
        }

        fn takeIds(s: *Slot, req: *const Request) void {
            for (s.asked[0..s.n_asked], 0..) |h, i| {
                if (idIn(s, h) == null and s.n_ids < MAX_REQ_HANDLES) {
                    s.ids[s.n_ids] = .{ .handle = h, .id = req.ids[i] };
                    s.n_ids += 1;
                }
            }
            s.n_asked = 0;
        }

        fn idIn(s: *const Slot, h: u32) ?u64 {
            for (s.ids[0..s.n_ids]) |e| if (e.handle == h) return e.id;
            return null;
        }

        fn gemInfo(d: *Self, req: *Request, s: *Slot, a: *Answer, arg: []u8) i64 {
            var p = get(GemInfo, arg);
            if (!resolve(s, req, &.{p.handle}, a)) return 0;
            const b = d.bo(idIn(s, p.handle).?) orelse return -ENOENT;
            p.domain = b.domain;
            p.size = b.size;
            p.offset = 0;
            p.tile_flags = b.tile_flags;
            p.tile_mode = b.tile_mode;
            put(GemInfo, arg, &p);
            a.gives[0] = .{ .id = b.id, .offset_at = @offsetOf(GemInfo, "map_handle") };
            a.n_gives = 1;
            return 0;
        }

        /// Whether work up to `upto` that may touch buffer `id` is pending:
        /// work of a file that maps it.
        fn busy(d: *Self, id: u64, upto: u64) bool {
            for (d.jobs) |j| {
                if (!j.used or j.serial > upto) continue;
                const f = d.fileOf(j.file) orelse continue;
                for (f.maps[0..f.n_maps]) |m| if (m.bo == id) return true;
            }
            return false;
        }

        fn cpuPrep(d: *Self, f: *File, req: *Request, s: *Slot, a: *Answer, arg: []u8) i64 {
            const p = get(GemCpuPrep, arg);
            if (!resolve(s, req, &.{p.handle}, a)) return 0;
            const b = d.bo(idIn(s, p.handle).?) orelse return -ENOENT;
            if (!d.busy(b.id, d.job_serial)) return 0;
            if (p.flags & CPU_PREP_NOWAIT != 0) return -EBUSY;
            s.bo = b.id;
            s.upto = d.job_serial;
            d.hold(s, .prep, f, a);
            return 0;
        }

        /// The request held: answered from `service`.
        fn hold(d: *Self, s: *Slot, kind: Held, f: *const File, a: *Answer) void {
            d.hold_serial += 1;
            s.held = kind;
            s.file = f.file;
            s.order = d.hold_serial;
            s.deadline = d.nowUs() +| HOLD_US;
            a.kind = .hold;
        }

        fn pushbuf(d: *Self, f: *File, arg: []u8) i64 {
            _ = d;
            // nouveau refuses it outright once the file has a VM_BIND
            // address space, before it looks at the channel.
            if (f.vm) return -ENOSYS;
            const p = get(GemPushbuf, arg);
            if (findChannel(f, p.channel) == null) return -ENOENT;
            return -ENOSYS;
        }

        // The address space.

        fn vmInit(d: *Self, f: *File, arg: []u8) i64 {
            const p = get(VmInit, arg);
            const end = std.math.add(u64, p.kernel_managed_addr, p.kernel_managed_size) catch return -EINVAL;
            // nouveau takes any range of its 47 bits; here the range
            // holds the channels' rings and semaphores, whose addresses a
            // GPFIFO entry and the semaphore's methods say in 40 bits
            // (NVK asks for 2^39 to 2^40).
            if (end > chan.PUSH_VA_END) return -EINVAL;
            if (p.kernel_managed_addr % memory.PAGE != 0 or p.kernel_managed_size % memory.PAGE != 0) return -EINVAL;
            if (f.vm) return -EEXIST;
            f.vas = d.mem.newVaSpace() catch return -ENOMEM;
            f.kernel = chan.VaRange.init(p.kernel_managed_addr, end);
            f.vm = true;
            return 0;
        }

        fn inKernel(f: *const File, va: u64, range: u64) bool {
            return va < f.kernel.end and f.kernel.start < va + range;
        }

        fn regionAt(f: *File, va: u64, range: u64) ?*Region {
            for (&f.regions) |*r| if (r.range != 0 and va < r.va + r.range and r.va < va + range) return r;
            return null;
        }

        /// The sync objects at `ptr` (`count` of them) in the request's
        /// data, as named by range `i`.
        fn syncs(data: []const u8, at: u64, count: u32) []align(1) const Sync {
            return std.mem.bytesAsSlice(Sync, data[@intCast(at)..][0 .. count * @sizeOf(Sync)]);
        }

        /// The caller's memory named again (first round, and each after
        /// it, as the node reads only what the last answer names), the
        /// empty ranges left out; where each is in the data (0 for an
        /// empty one) into `at`. Null when they do not fit a request's
        /// data.
        fn ranges(a: *Answer, rs: []const Range, arg_size: u64, at: []u64) ?void {
            var named: [NODE_RANGES]Range = undefined;
            var n: usize = 0;
            for (rs) |r| if (r.len != 0) {
                named[n] = r;
                n += 1;
            };
            var where: [NODE_RANGES]u64 = undefined;
            _ = layout(arg_size, named[0..n], &where) orelse return null;
            var k: usize = 0;
            for (rs, 0..) |r, i| {
                if (r.len == 0) {
                    at[i] = 0;
                    continue;
                }
                at[i] = where[k];
                k += 1;
            }
            for (named[0..n], 0..) |r, i| a.ranges[i] = r;
            a.n_ranges = @intCast(n);
        }

        /// The waits of `ws` done, asking for those not yet, eight at a
        /// time. 0 once all are reached, an error a wait ended with, or 1
        /// while asking.
        fn waitFor(s: *Slot, req: *const Request, ws: []align(1) const Sync, a: *Answer) i64 {
            for (req.waits[0..s.n_waiting]) |w| if (w.status != 0) return w.status;
            s.waited += s.n_waiting;
            s.n_waiting = 0;
            if (s.waited >= ws.len) return 0;
            const n = @min(ws.len - s.waited, NODE_SYNCS);
            for (ws[s.waited..][0..n], 0..) |w, i| {
                a.waits[i] = .{ .handle = w.handle, .point = if (w.flags & SYNC_TYPE_MASK == SYNC_TIMELINE_SYNCOBJ) w.timeline_value else 0 };
            }
            a.n_waits = @intCast(n);
            s.n_waiting = @intCast(n);
            a.kind = .retry;
            return 1;
        }

        fn checkSyncs(ss: []align(1) const Sync) bool {
            for (ss) |x| {
                const t = x.flags & SYNC_TYPE_MASK;
                if (t != SYNC_SYNCOBJ and t != SYNC_TIMELINE_SYNCOBJ) return false;
                if (x.flags & ~SYNC_TYPE_MASK != 0) return false;
            }
            return true;
        }

        /// Fences for the objects to signal, named in the answer; they
        /// are signalled by `complete` (or at once, for `now`).
        fn signalsFor(d: *Self, a: *Answer, ss: []align(1) const Sync, fences: []u64) void {
            for (ss, 0..) |x, i| {
                const id = d.next_fence;
                d.next_fence += 1;
                a.signals[i] = .{ .handle = x.handle, .point = if (x.flags & SYNC_TYPE_MASK == SYNC_TIMELINE_SYNCOBJ) x.timeline_value else 0, .fence = id };
                fences[i] = id;
            }
            a.n_signals = @intCast(ss.len);
        }

        fn vmBind(d: *Self, f: *File, req: *Request, s: *Slot, a: *Answer, arg: []u8) i64 {
            const p = get(VmBind, arg);
            if (!f.vm) return -ENOSYS;
            const run_async = p.flags & BIND_RUN_ASYNC != 0;
            if (p.flags & ~BIND_RUN_ASYNC != 0) return -EINVAL;
            if (!run_async and (p.wait_count != 0 or p.sig_count != 0)) return -EINVAL;
            if (p.sig_count > NODE_SYNCS) return -E2BIG;
            if (p.op_count == 0 and p.sig_count == 0 and p.wait_count == 0) return 0;
            const rs = [_]Range{
                .{ .address = p.op_ptr, .len = @as(u64, p.op_count) * @sizeOf(BindOp) },
                .{ .address = p.wait_ptr, .len = @as(u64, p.wait_count) * @sizeOf(Sync) },
                .{ .address = p.sig_ptr, .len = @as(u64, p.sig_count) * @sizeOf(Sync) },
            };
            var at: [3]u64 = undefined;
            ranges(a, &rs, @sizeOf(VmBind), &at) orelse return -E2BIG;
            if (req.round == 0 and a.n_ranges > 0) {
                a.kind = .retry;
                return 0;
            }
            const ops = std.mem.bytesAsSlice(BindOp, req.data[@intCast(at[0])..][0..@intCast(rs[0].len)]);
            const waits = syncs(req.data, at[1], p.wait_count);
            const sigs = syncs(req.data, at[2], p.sig_count);
            if (!checkSyncs(waits) or !checkSyncs(sigs)) return -EINVAL;
            // The handles the maps name, then the waits.
            var want: [MAX_REQ_HANDLES]u32 = undefined;
            var n_want: usize = 0;
            for (ops) |op| {
                if (op.op != BIND_OP_MAP or op.flags & BIND_SPARSE != 0) continue;
                if (std.mem.indexOfScalar(u32, want[0..n_want], op.handle) != null) continue;
                if (n_want == want.len) return -E2BIG;
                want[n_want] = op.handle;
                n_want += 1;
            }
            if (req.round == 1 and 1 + @max(divCeil(n_want, NODE_HANDLES), divCeil(p.wait_count, NODE_SYNCS)) > NODE_ROUNDS) return -E2BIG;
            const have = resolve(s, req, want[0..n_want], a);
            const w = waitFor(s, req, waits, a);
            if (w < 0) return w;
            if (!have or w == 1) {
                a.kind = .retry;
                return 0;
            }
            a.kind = .done;
            a.n_ranges = 0;
            const r = d.applyBind(f, s, ops);
            if (r < 0) return r;
            if (run_async) {
                var fences: [NODE_SYNCS]u64 = undefined;
                d.signalsFor(a, sigs, &fences);
                for (fences[0..sigs.len]) |id| d.queueSignal(id, 0);
            }
            return 0;
        }

        /// The ops checked, all of them, as nouveau checks them; then run
        /// in order. If one fails, what the ones before it (and it) did
        /// is undone: the address space is as the request found it, as
        /// nouveau leaves it (`nouveau_uvmm_bind_job_submit` unwinds).
        fn applyBind(d: *Self, f: *File, s: *Slot, ops: []align(1) const BindOp) i64 {
            for (ops) |op| {
                if (op.op != BIND_OP_MAP and op.op != BIND_OP_UNMAP) return -EINVAL;
                if (op.flags & ~(BIND_SPARSE | 0xff) != 0) return -EINVAL;
                if (op.addr % memory.PAGE != 0 or op.range % memory.PAGE != 0 or op.range == 0) return -EINVAL;
                const end = std.math.add(u64, op.addr, op.range) catch return -EINVAL;
                if (end > memory.VA_END or inKernel(f, op.addr, op.range)) return -EINVAL;
                if (op.op == BIND_OP_MAP and op.flags & BIND_SPARSE == 0) {
                    const b = d.bo(idIn(s, op.handle) orelse 0) orelse return -ENOENT;
                    if (op.bo_offset % memory.PAGE != 0 or op.bo_offset >= b.size or op.range > b.size - op.bo_offset) return -EINVAL;
                }
            }
            @memcpy(d.undo_maps[0..f.n_maps], f.maps[0..f.n_maps]);
            d.undo_n = f.n_maps;
            d.undo_regions = f.regions;
            // No buffer is freed until the ops are through: one that an
            // op unmapped may have to be mapped again.
            d.binding = true;
            var result: i64 = 0;
            for (ops, 0..) |op, i| {
                const sparse = op.flags & BIND_SPARSE != 0;
                const r: i64 = switch (op.op) {
                    BIND_OP_MAP => if (sparse) d.regionNew(f, op.addr, op.range) else d.mapBo(f, op, idIn(s, op.handle).?),
                    else => if (sparse) d.regionFree(f, op.addr, op.range) else blk: {
                        d.unmapRange(f, op.addr, op.range);
                        break :blk 0;
                    },
                };
                if (r < 0) {
                    d.unbind(f, ops[0 .. i + 1]);
                    result = r;
                    break;
                }
            }
            d.binding = false;
            for (&d.bos) |*b| if (b.id != 0 and b.released and b.maps == 0) d.freeBo(b);
            return result;
        }

        fn regionIn(list: []const Region, r: Region) bool {
            for (list) |x| if (x.range != 0 and x.va == r.va and x.range == r.range) return true;
            return false;
        }

        /// What `ops` (the last of which failed) did to the file's
        /// address space undone: the regions and mappings as `applyBind`
        /// noted them. Nothing outside the ops' ranges was touched, so
        /// only those are unmapped and mapped again. A piece that cannot
        /// be mapped again (the page tables' memory gone meanwhile) stays
        /// in the list unmapped: the card faults there.
        fn unbind(d: *Self, f: *File, ops: []align(1) const BindOp) void {
            for (&f.regions) |*r| if (r.range != 0 and !regionIn(&d.undo_regions, r.*)) {
                d.mem.sparse(f.vas, r.va, r.range, false) catch {};
                r.* = .{};
            };
            for (ops) |op| d.unmapRange(f, op.addr, op.range);
            for (d.undo_regions) |r| if (r.range != 0 and !regionIn(&f.regions, r)) {
                d.mem.sparse(f.vas, r.va, r.range, true) catch {};
                for (&f.regions) |*slot| if (slot.range == 0) {
                    slot.* = r;
                    break;
                };
            };
            // The buffers' counts follow the list.
            for (f.maps[0..f.n_maps]) |m| if (d.bo(m.bo)) |b| {
                b.maps -= 1;
            };
            @memcpy(f.maps[0..d.undo_n], d.undo_maps[0..d.undo_n]);
            f.n_maps = d.undo_n;
            for (f.maps[0..f.n_maps]) |m| if (d.bo(m.bo)) |b| {
                b.maps += 1;
            };
            for (f.maps[0..f.n_maps]) |m| {
                const b = d.bo(m.bo) orelse continue;
                for (ops) |op| {
                    const lo = @max(m.va, op.addr);
                    const hi = @min(m.va + m.range, op.addr + op.range);
                    if (lo >= hi) continue;
                    const off = m.bo_offset + (lo - m.va);
                    const target: memory.Target = if (b.vram) |v| .{ .vram = v.offset + off } else .{ .sys = b.sys_iova + off };
                    // Two ops' ranges may both hold the piece.
                    d.mem.unmap(f.vas, lo, hi - lo);
                    d.mem.map(f.vas, lo, target, hi - lo, .{ .kind = m.kind }) catch {};
                }
            }
        }

        fn regionNew(d: *Self, f: *File, va: u64, range: u64) i64 {
            if (regionAt(f, va, range) != null) return -EEXIST;
            for (f.maps[0..f.n_maps]) |m| if (va < m.va + m.range and m.va < va + range) return -ENOSPC;
            const slot = for (&f.regions) |*r| {
                if (r.range == 0) break r;
            } else return -ENOMEM;
            d.mem.sparse(f.vas, va, range, true) catch return -ENOMEM;
            slot.* = .{ .va = va, .range = range };
            return 0;
        }

        fn regionFree(d: *Self, f: *File, va: u64, range: u64) i64 {
            for (&f.regions) |*r| if (r.range != 0 and r.va == va and r.range == range) {
                d.unmapRange(f, va, range);
                d.mem.sparse(f.vas, va, range, false) catch {};
                r.* = .{};
                return 0;
            };
            return -ENOENT;
        }

        fn mapBo(d: *Self, f: *File, op: BindOp, id: u64) i64 {
            // Outside every region, or wholly inside one.
            if (regionAt(f, op.addr, op.range)) |r| {
                if (r.va > op.addr or r.va + r.range < op.addr + op.range) return -ENOSPC;
            }
            const b = d.bo(id) orelse return -ENOENT;
            d.unmapRange(f, op.addr, op.range);
            if (f.n_maps == MAX_MAPPINGS) return -ENOMEM;
            const target: memory.Target = if (b.vram) |v| .{ .vram = v.offset + op.bo_offset } else .{ .sys = b.sys_iova + op.bo_offset };
            const kind: u8 = @truncate(op.flags);
            d.mem.map(f.vas, op.addr, target, op.range, .{ .kind = kind }) catch return -ENOMEM;
            f.maps[f.n_maps] = .{ .va = op.addr, .range = op.range, .bo = id, .bo_offset = op.bo_offset, .kind = kind };
            f.n_maps += 1;
            b.maps += 1;
            return 0;
        }

        /// Every mapping in the range unmapped, those across its edges cut
        /// back to what lies outside it (drm_gpuvm's remap).
        fn unmapRange(d: *Self, f: *File, va: u64, range: u64) void {
            const end = va + range;
            var i: u32 = 0;
            while (i < f.n_maps) {
                const m = f.maps[i];
                if (!(va < m.va + m.range and m.va < end)) {
                    i += 1;
                    continue;
                }
                const lo = @max(va, m.va);
                const hi = @min(end, m.va + m.range);
                d.mem.unmap(f.vas, lo, hi - lo);
                const b = d.bo(m.bo);
                var keep: u32 = 0;
                if (m.va < va) {
                    f.maps[i].range = va - m.va;
                    keep += 1;
                }
                if (m.va + m.range > end) {
                    const right: Mapping = .{ .va = end, .range = m.va + m.range - end, .bo = m.bo, .bo_offset = m.bo_offset + (end - m.va), .kind = m.kind };
                    if (keep == 1) {
                        if (f.n_maps < MAX_MAPPINGS) {
                            f.maps[f.n_maps] = right;
                            f.n_maps += 1;
                            if (b) |x| x.maps += 1;
                        } else d.mem.unmap(f.vas, right.va, right.range);
                    } else f.maps[i] = right;
                    keep += 1;
                }
                if (keep == 0) {
                    d.dropMapping(f, i);
                    continue;
                }
                i += 1;
            }
        }

        /// Mapping `i` gone from the list (unmapped by the caller); its
        /// buffer freed if the kernel let go of it and nothing maps it.
        fn dropMapping(d: *Self, f: *File, i: u32) void {
            const m = f.maps[i];
            f.maps[i] = f.maps[f.n_maps - 1];
            f.n_maps -= 1;
            if (d.bo(m.bo)) |b| {
                b.maps -= 1;
                if (b.maps == 0 and b.released and !d.binding) d.freeBo(b);
            }
        }

        fn unmapAt(d: *Self, f: *File, i: u32) void {
            d.mem.unmap(f.vas, f.maps[i].va, f.maps[i].range);
            d.dropMapping(f, i);
        }

        /// Mappings of a file (tests).
        pub fn mappings(d: *Self, file: u64) []const Mapping {
            const f = d.fileOf(file) orelse return &.{};
            return f.maps[0..f.n_maps];
        }

        // Work.

        fn exec(d: *Self, f: *File, req: *Request, s: *Slot, a: *Answer, arg: []u8) i64 {
            const p = get(Exec, arg);
            if (!f.vm) return -ENOSYS;
            const c = findChannel(f, p.channel) orelse return -ENOENT;
            const ch = c.*.?;
            if (ch.killed) return -ENODEV;
            if (p.push_count > chan.EXEC_PUSH_MAX) return -EINVAL;
            if (p.sig_count > NODE_SYNCS) return -E2BIG;
            const rs = [_]Range{
                .{ .address = p.push_ptr, .len = @as(u64, p.push_count) * @sizeOf(ExecPush) },
                .{ .address = p.wait_ptr, .len = @as(u64, p.wait_count) * @sizeOf(Sync) },
                .{ .address = p.sig_ptr, .len = @as(u64, p.sig_count) * @sizeOf(Sync) },
            };
            var at: [3]u64 = undefined;
            ranges(a, &rs, @sizeOf(Exec), &at) orelse return -E2BIG;
            if (req.round == 0 and a.n_ranges > 0) {
                if (1 + divCeil(p.wait_count, NODE_SYNCS) > NODE_ROUNDS) return -E2BIG;
                a.kind = .retry;
                return 0;
            }
            const pushes = std.mem.bytesAsSlice(ExecPush, req.data[@intCast(at[0])..][0..@intCast(rs[0].len)]);
            const waits = syncs(req.data, at[1], p.wait_count);
            const sigs = syncs(req.data, at[2], p.sig_count);
            if (!checkSyncs(waits) or !checkSyncs(sigs)) return -EINVAL;
            const w = waitFor(s, req, waits, a);
            if (w < 0) return w;
            if (w == 1) return 0;
            a.kind = .done;
            a.n_ranges = 0;
            for (pushes, 0..) |x, i| {
                if (x.flags & ~EXEC_PUSH_NO_PREFETCH != 0) return -EINVAL;
                s.pushes[i] = .{ .va = x.va, .len = x.va_len, .no_prefetch = x.flags & EXEC_PUSH_NO_PREFETCH != 0 };
                if (!chan.pushOk(s.pushes[i])) return -EINVAL;
            }
            s.n_push = @intCast(pushes.len);
            s.n_sigs = @intCast(sigs.len);
            @memcpy(s.sigs[0..sigs.len], sigs);
            s.ch = ch;
            s.file = f.file;
            // In its turn: after the work of its channel that is held.
            var first = true;
            for (d.slots) |o| {
                if (o.held == .exec and o.ch == ch) first = false;
            }
            if (first) {
                if (d.start(s, a)) |r| return r;
                // No room: the work done taken off first, once.
                d.reap();
                if (d.start(s, a)) |r| return r;
            }
            d.hold(s, .exec, f, a);
            return 0;
        }

        /// The work of slot `s` given to its channel, its fences named in
        /// `a`: 0, or an error; null while the channel's ring, the file's
        /// share of the pending work or the table of it has no room (it
        /// is held then, as nouveau's scheduler would keep it).
        fn start(d: *Self, s: *Slot, a: *Answer) ?i64 {
            const ch = s.ch.?;
            if (ch.killed) return -ENODEV;
            if (!ch.hasRoom(s.n_push)) return null;
            var mine: u32 = 0;
            for (d.jobs) |j| mine += @intFromBool(j.used and j.file == s.file);
            if (mine >= MAX_FILE_JOBS) return null;
            const job = for (&d.jobs) |*j| {
                if (!j.used) break j;
            } else return null;
            const seq = d.fifo.submit(ch, s.pushes[0..s.n_push]) catch |e| return if (e == error.RingFull) null else errno(e);
            d.job_serial += 1;
            job.* = .{ .used = true, .serial = d.job_serial, .file = s.file, .ch = ch, .seq = seq };
            d.signalsFor(a, s.sigs[0..s.n_sigs], &job.fences);
            job.n = s.n_sigs;
            return 0;
        }

        fn endJob(d: *Self, j: *Job, err: i32) void {
            for (j.fences[0..j.n]) |id| d.queueSignal(id, err);
            j.* = .{};
        }

        fn queueSignal(d: *Self, id: u64, err: i32) void {
            if (d.n_signals == MAX_PENDING_SIGNALS) d.flushSignals();
            d.signals[d.n_signals] = .{ .id = id, .err = err };
            d.n_signals += 1;
        }

        /// The fences whose work is done, signalled: after the answers
        /// that named them are out.
        pub fn flushSignals(d: *Self) void {
            for (d.signals[0..d.n_signals]) |x| d.node.vt.fenceSignal(d.node.ctx, x.id, x.err);
            d.n_signals = 0;
        }

        /// The channels' completions and errors taken; the jobs done
        /// ended, those of killed channels with `ENODEV`.
        fn reap(d: *Self) void {
            _ = d.fifo.service() catch {};
            for (&d.jobs) |*j| {
                if (!j.used) continue;
                const ch = j.ch.?;
                if (ch.isDone(j.seq)) {
                    d.endJob(j, 0);
                } else if (ch.killed) d.endJob(j, -ENODEV);
            }
        }

        /// The card serviced (`reap`); held requests answered (`done`),
        /// in the order they came: a `GEM_CPU_PREP` once its buffer's
        /// work is done, an `EXEC` once its work is on its channel (never
        /// before an earlier one of that channel), either with `EBUSY`
        /// once `HOLD_US` have passed. Then `flushSignals`, by the
        /// caller, once the answers are out.
        pub fn service(d: *Self) void {
            d.reap();
            var after: u64 = 0;
            // Channels with work still held this round.
            var waiting: [SLOTS]?*Channel = @splat(null);
            while (true) {
                var next: ?usize = null;
                for (d.slots, 0..) |s, i| {
                    if (s.held == .no or s.order <= after) continue;
                    if (next == null or s.order < d.slots[next.?].order) next = i;
                }
                const i = next orelse break;
                const s = &d.slots[i];
                after = s.order;
                const late = d.nowUs() >= s.deadline;
                switch (s.held) {
                    .no => unreachable,
                    .prep => if (!d.busy(s.bo, s.upto) or late) d.endHeld(i, if (late) -EBUSY else 0),
                    .exec => {
                        const ch = s.ch.?;
                        var a: Answer = .{};
                        const r: ?i64 = if (std.mem.indexOfScalar(?*Channel, &waiting, ch) != null) null else d.start(s, &a);
                        if (r) |result| {
                            d.endHeld(i, result);
                            if (result == 0) d.done[i].?.answer = a;
                        } else if (late) {
                            d.endHeld(i, -EBUSY);
                        } else waiting[i] = ch;
                    },
                }
            }
        }

        /// A held request's answer, once `service` has it.
        pub fn takeDone(d: *Self) ?struct { slot: u32, answer: Answer } {
            for (&d.done) |*x| if (x.*) |v| {
                x.* = null;
                return .{ .slot = v.slot, .answer = v.answer };
            };
            return null;
        }

        /// Pending work (tests).
        pub fn jobsPending(d: *const Self) u32 {
            var n: u32 = 0;
            for (d.jobs) |j| n += @intFromBool(j.used);
            return n;
        }
    };
}

/// The GPU's timer, read high, low, high (nouveau's `nvkm_timer_read`),
/// at most `PTIMER_TRIES` times: a card whose high word never reads the
/// same twice (one that fell off the bus, a broken one) gets the last
/// pair read, and does not keep the driver's only thread. `x` reads a
/// register (`r32`).
pub fn timerRead(x: anytype) u64 {
    var hi = x.r32(regs.PTIMER_TIME_1);
    var lo: u32 = 0;
    for (0..PTIMER_TRIES) |_| {
        lo = x.r32(regs.PTIMER_TIME_0);
        const hi2 = x.r32(regs.PTIMER_TIME_1);
        if (hi2 == hi) break;
        hi = hi2;
    }
    return @as(u64, hi) << 32 | lo;
}

fn divCeil(a: usize, b: usize) usize {
    return (a + b - 1) / b;
}

/// The error a call ends with, as Linux's number.
pub fn errno(e: chan.Error) i64 {
    return switch (e) {
        error.OutOfMemory, error.RmNoMemory, error.NoVa, error.NoHandles => -ENOMEM,
        error.NoChannel, error.NoHandlerRoom => -ENOSPC,
        error.Killed => -ENODEV,
        error.RingFull, error.RmBusy => -EBUSY,
        error.BadPush, error.BadRange, error.BadClass => -EINVAL,
        error.NoEngine => -ENODEV,
        else => -5,
    };
}
