//! A DRM render node whose driver is a process: the kernel's side of
//! `/dev/dri/renderD<n>` for a GPU driven from ring 3 (what the driver's
//! calls take and give is `drivers/pcidev_uapi.zig`, "A DRM render node
//! whose driver is the process").
//!
//! **The node.** A node of `pcnode.zig` (its shared memory, rings and
//! requests, its end when the driver ends), made at the first
//! `DRM_ATTACH` of a driver of its device, and the DRM device on it
//! (`Dev`): `/dev/dri/renderD<n>` of major 226 and minor
//! `uapi.DRM_MINOR_BASE` and the device's number, root's 0600, and in
//! `/sys` the PCI device (`/sys/devices/pci0000:00/<address>`, its IDs'
//! files) with the node in its `drm` directory, and the links to them
//! from `/sys/class/drm`, `/sys/dev/char` and `/sys/bus/pci/devices`, as
//! Linux lays out a GPU's render node: libdrm's `drmGetDevice2` reads
//! the device's bus and IDs from there, and Mesa's loader picks its
//! driver by them. Both are the kernel's from then on, for every driver
//! after the first.
//!
//! **An open file** is one of DRM's (`drm.File`, a render node's: never
//! master, the render calls alone) holding an open file of the node
//! (`pcnode.File`): its `open` asked of the driver, its last `close` told
//! it. DRM's own requests are answered here and in `drm.zig`
//! (`VERSION` with the driver's names, `GET_CAP`, `GEM_CLOSE` and
//! PRIME on the kernel's handles); the driver's range is forwarded
//! (`forward`), the handles in a request named for the driver by its ids
//! and the buffers it gives made the caller's handles (`resolve`,
//! `give`). Every request of a file opened under a driver that has ended
//! is `ENODEV`, as on a device unplugged in Linux.
//!
//! **Buffers.** A driver's buffer is memory of the kernel's (a memory
//! object, all its pages made) mapped in the device's domain through a
//! window of bus addresses of its own (`iommu.Window`), held by the
//! driver's table (`Dev.bufs`) until the driver frees it or ends. Given
//! to a caller it is a `drm.Gem` around the same memory, which DRM's
//! calls treat as any: mapped by its offset, exported and imported as a
//! `dma-buf`. The GEM object is charged to the caller it is first given
//! to, against its profile's `limit gpu` as a buffer of virtio-gpu's is
//! (`drm.chargeGem`); past it the call is `ENOMEM` and the driver told
//! the buffer is gone. A GEM object holds the memory, not the driver's
//! buffer, so what a program holds stays valid when the driver ends; the
//! driver is told when the last handle on one of its buffers is gone
//! (`pcnode.bufferGone`, from `drm.putGem`).
//!
//! **Buffers in a BAR.** A driver's buffer may instead be pages of its
//! device's memory BAR (`bufferBar`, `bar_mem.zig`): its GEM object maps
//! them, and so does its `dma-buf`, which goes back in as the same buffer
//! on this node alone. Its GEM objects, `dma-buf`s and mappings hold it,
//! as on Linux: the driver is told it is gone when the last of them goes
//! (`bar_mem.drop`). The kernel takes every program's mapping of it back when
//! the driver frees the buffer (at once) or ends (on a thread of the
//! kernel's, `zapGone`, the device unclaimed until then: `Slot.zaps`).
//!
//! **The window** of bus addresses is as large as the device's DMA reach
//! lets it be (`uapi.drmWindow`), up to half of the machine's memory.
//!
//! **Events** a driver sends (`event`) go into the open file's queue of
//! DRM events, which `read` and `poll` take as any DRM file's.
//!
//! Locks: DRM's mutex (`drm.lock`) before the device's slot's spinlock,
//! never the other way; no heap under the spinlock.

const std = @import("std");

const abi = @import("abi");
const E = abi.E;
const uapi = @import("../../drivers/pcidev_uapi.zig");
const iommu = @import("../../drivers/iommu.zig");
const pci = @import("../../drivers/pci.zig");
const duapi = @import("uapi.zig");
const drm = @import("drm.zig");
const kms = @import("kms.zig");
const heap = @import("../heap.zig");
const memfd = @import("../memfd.zig");
const uaccess = @import("../uaccess.zig");
const pcidev = @import("../pcidev.zig");
const pcnode = @import("../pcnode.zig");
const thread = @import("../thread.zig");
const uevent = @import("../uevent.zig");
const devtmpfs = @import("../fs/devtmpfs.zig");
const sync_file = @import("../sync_file.zig");
const syncobj = @import("syncobj.zig");
const bar_mem = @import("bar_mem.zig");
const pmm = @import("../pmm.zig");

const log = std.log.scoped(.drm);

fn err(e: E) u64 {
    return abi.err(e);
}

/// The most DRM nodes: one for each device that can be handed out.
pub const MAX_DEVS = 8;
/// The first render node's minor.
pub const FIRST_MINOR = uapi.DRM_MINOR_BASE;

/// A buffer of the driver's, in its table: its id (0: a free entry), its
/// memory, its bus address and pages. One in the device's own memory
/// (`bar`) has no bus address of the window: its memory stands for it (a
/// GEM object and its handles go by it) and is never mapped. An entry
/// with no id and a buffer of a BAR is one whose mappings are being
/// taken back after the driver's end (`zapGone`).
const Buf = struct { id: u64 = 0, mem: ?*memfd.Object = null, iova: u64 = 0, pages: u64 = 0, bar: ?*bar_mem.BarMem = null };

/// A fence the kernel made for the driver: its id (0: a free entry) and the
/// fence, held by the table until the driver signals it or ends.
const DriverFence = struct { id: u64 = 0, fence: ?*sync_file.Fence = null };

/// What the kernel's side did, counted (tests).
pub const Stats = struct {
    buffers: u64 = 0,
    freed: u64 = 0,
    /// Buffers given in answers (`give`), to a handle there was or a new one.
    given: u64 = 0,
    events: u64 = 0,
    /// Fences made for the driver, signalled by it, and signalled with
    /// `ENODEV` at its end.
    fences: u64 = 0,
    signalled: u64 = 0,
    orphaned: u64 = 0,
    /// Buffers made in a BAR, and those whose programs' mappings were
    /// taken back.
    bar_buffers: u64 = 0,
    zapped: u64 = 0,
};

/// A DRM node's device.
pub const Dev = struct {
    node: *pcnode.Node,
    index: u32,
    minor: u32,
    /// What `VERSION` says, as the last attach gave it. Under the slot's
    /// lock.
    name: [32]u8 = @splat(0),
    name_len: usize = 0,
    desc: [64]u8 = @splat(0),
    desc_len: usize = 0,
    date: [16]u8 = @splat(0),
    date_len: usize = 0,
    version: [3]i32 = @splat(0),
    /// The PCI device's IDs, read once.
    ids: kms.PciIds,
    /// Under the slot's lock: the driver's buffers, how many, and whether
    /// its window of bus addresses is there (while a driver is).
    bufs: []Buf,
    n_bufs: u32 = 0,
    window: iommu.Window = undefined,
    window_on: bool = false,
    window_size: u64 = 0,
    /// Its buffers in a BAR, of a driver that ended, wait for `zapGone`.
    zap_pending: std.atomic.Value(bool) = .init(false),
    /// Under the slot's lock: the fences made for the driver it has not
    /// signalled, and how many.
    fences: []DriverFence,
    n_fences: u32 = 0,
    stats: Stats = .{},
    /// Its texts in `/sys`, made once: the PCI device's address, the
    /// node's name and number, and the paths and link targets.
    slot_name: [12]u8 = undefined,
    render_name: Text(16) = .{},
    char_name: Text(16) = .{},
    dev_dir: Text(48) = .{},
    render_dir: Text(80) = .{},
    render_link: Text(80) = .{},
    bus_link: Text(64) = .{},
    device_link: Text(32) = .{},
};

fn Text(comptime n: usize) type {
    return struct {
        buf: [n]u8 = undefined,
        len: usize = 0,

        fn get(t: *const @This()) []const u8 {
            return t.buf[0..t.len];
        }

        fn set(t: *@This(), comptime fmt: []const u8, args: anytype) void {
            t.len = (std.fmt.bufPrint(&t.buf, fmt, args) catch unreachable).len;
        }
    };
}

/// The devices made, by the device's number.
var devs: [MAX_DEVS]?*Dev = @splat(null);

fn devAt(i: usize) ?*Dev {
    return @atomicLoad(?*Dev, &devs[i], .acquire);
}

/// The device of the render node of minor `minor`, if one was made.
pub fn byMinor(minor: u32) ?*Dev {
    if (minor < uapi.DRM_MINOR_BASE or minor - uapi.DRM_MINOR_BASE >= MAX_DEVS) return null;
    return devAt(minor - uapi.DRM_MINOR_BASE);
}

/// Each render node made, by its minor, for `/dev`'s first fill.
pub fn each(f: *const fn (minor: u32) void) void {
    for (0..MAX_DEVS) |i| if (devAt(i)) |d| f(d.minor);
}

/// The device of the node the claim serves, if it is a DRM node's.
fn devOf(claim: *pcidev.Claim) ?*Dev {
    const n = claim.served orelse return null;
    return n.drm;
}

/// Whether the claim is its node's driver now. Under the slot's lock.
fn isDriver(d: *const Dev, claim: *const pcidev.Claim) bool {
    return d.node.claim == claim;
}

// The driver's calls (`pcidev.ioctl`).

/// A new device for the slot `s`, its `/sys` texts made; null for no
/// memory.
fn makeDev(s: *pcidev.Slot, index: u32) ?*Dev {
    const bufs = heap.allocator.alloc(Buf, uapi.DRM_BUFFERS) catch return null;
    @memset(bufs, .{});
    const fences = heap.allocator.alloc(DriverFence, uapi.DRM_FENCES) catch {
        heap.allocator.free(bufs);
        return null;
    };
    @memset(fences, .{});
    const d = heap.allocator.create(Dev) catch {
        heap.allocator.free(fences);
        heap.allocator.free(bufs);
        return null;
    };
    const p = s.dev;
    d.* = .{
        .node = undefined,
        .index = index,
        .minor = uapi.DRM_MINOR_BASE + index,
        .bufs = bufs,
        .fences = fences,
        .ids = .{
            .vendor = pci.read16(p, 0x00),
            .device = pci.read16(p, 0x02),
            .revision = pci.read8(p, 0x08),
            .class = @truncate(pci.read32(p, 0x08) >> 8),
            .subsystem_vendor = pci.read16(p, 0x2C),
            .subsystem_device = pci.read16(p, 0x2E),
        },
    };
    @memcpy(&d.slot_name, s.nodeName());
    const slot = &d.slot_name;
    d.render_name.set("renderD{d}", .{d.minor});
    d.char_name.set("{d}:{d}", .{ drm.MAJOR, d.minor });
    d.dev_dir.set("/sys/devices/pci0000:00/{s}", .{slot});
    d.render_dir.set("{s}/drm/{s}", .{ d.dev_dir.get(), d.render_name.get() });
    d.render_link.set("../../devices/pci0000:00/{s}/drm/{s}", .{ slot, d.render_name.get() });
    d.bus_link.set("../../../devices/pci0000:00/{s}", .{slot});
    d.device_link.set("../../../{s}", .{slot});
    return d;
}

fn freeDev(d: *Dev) void {
    heap.allocator.free(d.fences);
    heap.allocator.free(d.bufs);
    heap.allocator.destroy(d);
}

/// `DRM_ATTACH`: the claim becomes the driver of its device's DRM node,
/// made now with its device if this is the first.
pub fn attach(claim: *pcidev.Claim, arg: u64) u64 {
    var req: uapi.DrmAttach = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&req), arg) catch return err(.FAULT);
    const texts = uapi.drmTexts(&req) orelse return err(.INVAL);
    if (req.pad != 0) return err(.INVAL);
    const span = uapi.drmWindow(req.dma_bits, @as(u64, pmm.totalPages()) * pmm.PAGE_SIZE) orelse return err(.INVAL);
    const s = claim.slot;
    const index = pcidev.indexOf(s);
    if (index >= MAX_DEVS) return err(.NODEV);
    const minor = uapi.DRM_MINOR_BASE + index;
    // Made before the locks, kept if it is the first.
    var fresh: ?*Dev = null;
    if (devAt(index) == null) fresh = makeDev(s, index) orelse return err(.NOMEM);
    var window: iommu.Window = undefined;
    window.init(&claim.domain, span.base, span.size / 4096) catch {
        if (fresh) |d| freeDev(d);
        return err(.NOMEM);
    };
    const n = pcnode.attachAs(claim, texts.name, .drm, minor) catch |e| {
        window.deinit();
        if (fresh) |d| freeDev(d);
        return err(pcnode.attachErrno(e));
    };
    var made = false;
    const d = blk: {
        const held = s.lock.acquire();
        defer s.lock.release(held);
        if (n.drm == null) {
            fresh.?.node = n;
            n.drm = fresh;
            made = true;
        }
        const d = n.drm.?;
        @memcpy(d.name[0..texts.name.len], texts.name);
        d.name_len = texts.name.len;
        @memcpy(d.desc[0..texts.desc.len], texts.desc);
        d.desc_len = texts.desc.len;
        @memcpy(d.date[0..texts.date.len], texts.date);
        d.date_len = texts.date.len;
        d.version = .{ req.major, req.minor, req.patchlevel };
        d.window = window;
        d.window_on = true;
        d.window_size = span.size;
        break :blk d;
    };
    if (!made) if (fresh) |one| freeDev(one);
    if (made) {
        @atomicStore(?*Dev, &devs[index], d, .release);
        devtmpfs.drmServedAdded(minor);
        log.info("/dev/dri/{s}: a DRM node of {s} ({s}), served by its driver", .{ d.render_name.get(), s.nodeName(), texts.name });
        var device: [96]u8 = undefined;
        const text = std.fmt.bufPrint(&device, "MAJOR={d}\nMINOR={d}\nDEVNAME=dri/{s}\nDEVTYPE=drm_minor\n", .{ drm.MAJOR, minor, d.render_name.get() }) catch "";
        uevent.send(.{ .action = .add, .devpath = d.render_dir.get()["/sys".len..], .subsystem = "drm", .device = text, .seqnum = 0 }) catch {};
    } else log.info("/dev/dri/{s}: driver attached again", .{d.render_name.get()});
    req.size = uapi.NODE_SIZE;
    req.offset = uapi.NODE_OFFSET;
    req.node_minor = minor;
    req.window = span.size;
    uaccess.copyToUser(arg, std.mem.asBytes(&req)) catch return err(.FAULT);
    return 0;
}

/// The driver ended (`pcnode.detach`, its node's calls already ended):
/// the fences made for it signalled with `ENODEV` (their work will not be
/// done), its buffers freed, their memory left to those that hold it, and
/// its window gone. Their bus addresses are let go of with the domain, which
/// `pcidev.stop` takes down next.
pub fn detach(d: *Dev) void {
    const s = d.node.slot;
    {
        const held = s.lock.acquire();
        defer s.lock.release(held);
        if (!d.window_on) return;
        d.window_on = false;
    }
    for (d.fences) |*slot| {
        const f = blk: {
            const held = s.lock.acquire();
            defer s.lock.release(held);
            const f = slot.fence orelse break :blk null;
            slot.* = .{};
            d.n_fences -= 1;
            d.stats.orphaned += 1;
            break :blk f;
        };
        if (f) |one| {
            sync_file.signalError(one, -@as(i32, @backingInt(E.NODEV)));
            sync_file.release(one);
        }
    }
    var in_bars = false;
    for (d.bufs) |*b| {
        const mem = blk: {
            const held = s.lock.acquire();
            defer s.lock.release(held);
            const m = b.mem;
            if (m == null) break :blk null;
            d.n_bufs -= 1;
            if (b.bar) |bar| {
                // Its programs' mappings taken back by `zapGone`, which
                // frees it then.
                bar_mem.revoke(bar);
                b.id = 0;
                in_bars = true;
                break :blk null;
            }
            b.* = .{};
            break :blk m;
        };
        if (mem) |m| memfd.release(m);
    }
    d.window.deinit();
    if (!in_bars) return;
    // (Here a mapping's last hold may be going, under its process's
    // address-space lock: the mappings are taken back on a thread of the
    // kernel's, and the device is not claimed again until then.)
    _ = s.zaps.fetchAdd(1, .seq_cst);
    d.zap_pending.store(true, .seq_cst);
    _ = thread.spawn(zapGone, null) catch {
        log.err("/dev/dri/{s}: no thread to take its buffers' mappings back: its device stays unclaimed", .{d.render_name.get()});
    };
}

/// Each node whose driver ended with buffers in a BAR: every program's
/// mapping of them taken back (`bar_mem.zap`), then the buffers freed,
/// and the device free to be claimed again.
fn zapGone() void {
    for (0..MAX_DEVS) |i| {
        const d = devAt(i) orelse continue;
        if (!d.zap_pending.swap(false, .seq_cst)) continue;
        const s = d.node.slot;
        for (d.bufs) |*b| {
            const one = blk: {
                const held = s.lock.acquire();
                defer s.lock.release(held);
                if (b.id != 0 or b.bar == null) break :blk null;
                const one = b.*;
                b.* = .{};
                break :blk one;
            };
            const gone = one orelse continue;
            bar_mem.zap(gone.bar.?);
            bar_mem.put(gone.bar.?);
            memfd.release(gone.mem.?);
            _ = @atomicRmw(u64, &d.stats.zapped, .Add, 1, .monotonic);
        }
        _ = s.zaps.fetchSub(1, .seq_cst);
    }
}

/// `DRM_BUFFER_NEW`: a buffer of `size` bytes named `id`, its memory made
/// and mapped in the device's domain: its bus address and `mmap` offset.
/// `EINVAL` for a size or id that cannot be, `EEXIST` for an id the
/// driver has, `ENOMEM` past `uapi.DRM_BUFFERS` or the window.
pub fn bufferNew(claim: *pcidev.Claim, arg: u64) u64 {
    var req: uapi.DrmBuffer = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&req), arg) catch return err(.FAULT);
    const d = devOf(claim) orelse return err(.INVAL);
    if (!uapi.drmBufferValid(req.size, req.id, @atomicLoad(u64, &d.window_size, .monotonic))) return err(.INVAL);
    const s = claim.slot;
    const len = std.mem.alignForward(u64, req.size, 4096);
    const count = len / 4096;
    const pages = heap.allocator.alloc(u64, @intCast(count)) catch return err(.NOMEM);
    defer heap.allocator.free(pages);
    const mem = memfd.createAnonymous(len) catch return err(.NOMEM);
    if (!memfd.makeAll(mem, pages)) {
        memfd.release(mem);
        return err(.NOMEM);
    }
    {
        const held = s.lock.acquire();
        defer s.lock.release(held);
        if (!isDriver(d, claim) or !d.window_on) {
            memfd.release(mem);
            return err(.INVAL);
        }
    }
    // (No detach meanwhile: the device is stopped only once no call of
    // its claim is under way.)
    const iova = d.window.map(pages, true) catch {
        memfd.release(mem);
        return err(.NOMEM);
    };
    const failed: ?E = blk: {
        const held = s.lock.acquire();
        defer s.lock.release(held);
        var free: ?*Buf = null;
        for (d.bufs) |*b| {
            if (b.id == req.id) break :blk .EXIST;
            if (b.id == 0 and b.mem == null and free == null) free = b;
        }
        const b = free orelse break :blk .NOMEM;
        b.* = .{ .id = req.id, .mem = mem, .iova = iova, .pages = count };
        d.n_bufs += 1;
        d.stats.buffers += 1;
        break :blk null;
    };
    if (failed) |e| {
        d.window.unmap(&.{.{ .iova = iova, .pages = count }});
        memfd.release(mem);
        return err(e);
    }
    req.iova = iova;
    req.offset = uapi.DRM_BUFFER_OFFSET + iova;
    uaccess.copyToUser(arg, std.mem.asBytes(&req)) catch return err(.FAULT);
    return 0;
}

/// `DRM_BUFFER_BAR`: a buffer of the device's own memory, `size` bytes at
/// `at` of its BAR `bar`, named `id` (`bar_mem.zig`). `EINVAL` for one
/// that cannot be (`uapi.drmBarValid`; a BAR of I/O ports, none, or the
/// pages of its MSI-X table, which are the kernel's), `EEXIST` for an id
/// the driver has, `ENOMEM` past `uapi.DRM_BUFFERS`.
pub fn bufferBar(claim: *pcidev.Claim, arg: u64) u64 {
    var req: uapi.DrmBarBuffer = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&req), arg) catch return err(.FAULT);
    const d = devOf(claim) orelse return err(.INVAL);
    if (req.bar >= 6) return err(.INVAL);
    const bar = claim.bars[req.bar];
    if (bar.io or !uapi.drmBarValid(&req, bar.size)) return err(.INVAL);
    if (pcidev.msixTableIn(claim.slot.dev, @intCast(req.bar), req.at, req.size)) return err(.INVAL);
    var path: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&path, "/dev/dri/{s}", .{d.render_name.get()}) catch unreachable;
    // Its memory stands for it (no page of it is made: it is never
    // mapped).
    const mem = memfd.createAnonymous(req.size) catch return err(.NOMEM);
    const m = bar_mem.create(bar.phys + req.at, req.size, mem, name) catch {
        memfd.release(mem);
        return err(.NOMEM);
    };
    const s = claim.slot;
    const failed: ?E = blk: {
        const held = s.lock.acquire();
        defer s.lock.release(held);
        if (!isDriver(d, claim) or !d.window_on) break :blk .INVAL;
        var free: ?*Buf = null;
        for (d.bufs) |*b| {
            if (b.id == req.id) break :blk .EXIST;
            if (b.id == 0 and b.mem == null and free == null) free = b;
        }
        const b = free orelse break :blk .NOMEM;
        m.owner = d.node;
        m.generation = d.node.generation;
        m.id = req.id;
        b.* = .{ .id = req.id, .mem = mem, .pages = req.size / 4096, .bar = m };
        d.n_bufs += 1;
        d.stats.buffers += 1;
        d.stats.bar_buffers += 1;
        break :blk null;
    };
    if (failed) |e| {
        bar_mem.put(m);
        memfd.release(mem);
        return err(e);
    }
    return 0;
}

/// `DRM_BUFFER_FREE`: the driver's buffer `id` gone from its table, its
/// bus addresses unmapped; its memory stays its holders'. One in a BAR
/// has every program's mapping of it taken back first (`bar_mem.zap`):
/// once this returns, its pages are the driver's again. `ENOENT` for
/// none.
pub fn bufferFree(claim: *pcidev.Claim, arg: u64) u64 {
    var id: u64 = 0;
    uaccess.copyFromUser(std.mem.asBytes(&id), arg) catch return err(.FAULT);
    const d = devOf(claim) orelse return err(.INVAL);
    const s = claim.slot;
    const b = blk: {
        const held = s.lock.acquire();
        defer s.lock.release(held);
        if (!isDriver(d, claim)) return err(.INVAL);
        if (id == 0) return err(.NOENT);
        for (d.bufs) |*b| {
            if (b.id != id) continue;
            const one = b.*;
            b.* = .{};
            d.n_bufs -= 1;
            d.stats.freed += 1;
            break :blk one;
        }
        return err(.NOENT);
    };
    if (b.bar) |m| {
        bar_mem.revoke(m);
        bar_mem.zap(m);
        bar_mem.put(m);
        _ = @atomicRmw(u64, &d.stats.zapped, .Add, 1, .monotonic);
    } else d.window.unmap(&.{.{ .iova = b.iova, .pages = b.pages }});
    memfd.release(b.mem.?);
    return 0;
}

/// The memory of the driver's buffer at bus address `iova`, for its
/// `mmap` of `length` bytes from there: held, and where in it; null for
/// none, or a length past its end.
pub fn bufferOf(claim: *pcidev.Claim, iova: u64, length: u64) ?struct { *memfd.Object, u64 } {
    const d = devOf(claim) orelse return null;
    const held = claim.slot.lock.acquire();
    defer claim.slot.lock.release(held);
    if (!isDriver(d, claim)) return null;
    for (d.bufs) |b| {
        const m = b.mem orelse continue;
        if (b.bar != null) continue; // (the driver maps its BAR itself)
        const size = b.pages * 4096;
        if (iova < b.iova or iova - b.iova >= size) continue;
        if (length > size - (iova - b.iova)) return null;
        memfd.retain(m);
        return .{ m, iova - b.iova };
    }
    return null;
}

/// `DRM_EVENT`: the event in the queue of the open file the driver names,
/// its readers and pollers woken. `EINVAL` for an event that cannot be
/// (`uapi.drmEventLength`), `ENOENT` for no such file of this driver's,
/// `ENOMEM` when its queue is full (Linux's `drm_event_reserve_init`).
pub fn event(claim: *pcidev.Claim, arg: u64) u64 {
    var req: uapi.DrmEvent = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&req), arg) catch return err(.FAULT);
    const len = uapi.drmEventLength(&req) orelse return err(.INVAL);
    const d = devOf(claim) orelse return err(.INVAL);
    const n = d.node;
    const generation = blk: {
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        if (!isDriver(d, claim)) return err(.INVAL);
        break :blk n.generation;
    };
    var e: duapi.EventVblank = .{};
    @memcpy(std.mem.asBytes(&e)[0..len], req.event[0..len]);
    drm.lock.lock();
    defer drm.lock.unlock();
    for (drm.files.items) |f| {
        const pf = f.served orelse continue;
        if (pf.node != n or pf.id != req.file or pf.generation != generation) continue;
        if (!drm.eventRoom(f)) return err(.NOMEM);
        drm.sendEvent(f, e);
        _ = @atomicRmw(u64, &d.stats.events, .Add, 1, .monotonic);
        return 0;
    }
    return err(.NOENT);
}

// The node's calls.

pub const OpenError = pcnode.OpenError;

/// `open` of the render node of minor `minor`: the open asked of its
/// driver (`pcnode.openNode`: waited for, refused with the driver's
/// error in `refused`), a new open file of DRM's around it.
pub fn open(minor: u32, flags: u64, refused: *u64) OpenError!*drm.File {
    const d = byMinor(minor) orelse return error.NoDevice;
    const pf = try pcnode.openNode(d.node, flags, refused);
    const t = thread.current();
    const f = heap.allocator.create(drm.File) catch {
        pcnode.close(pf);
        return error.OutOfMemory;
    };
    f.* = .{ .render = true, .served = pf, .opener = .{ .id = @intFromPtr(f), .pid = if (t.process) |p| p.pid else 0 } };
    drm.lock.lock();
    defer drm.lock.unlock();
    drm.files.append(heap.allocator, f) catch {
        heap.allocator.destroy(f);
        pcnode.close(pf);
        return error.OutOfMemory;
    };
    return f;
}

/// A request of the driver's range on `f`, forwarded (`pcnode.ioctlWith`).
pub fn forward(f: *drm.File, pf: *pcnode.File, request: u64, arg: u64) u64 {
    const buffers: pcnode.Buffers = .{ .ctx = f, .resolve = resolve, .give = give, .take_back = takeBack, .wait = waitSyncs, .signal = signalSyncs };
    return pcnode.ioctlWith(pf, request, arg, &buffers);
}

/// For a forwarded request: the driver's id of the buffer the caller's
/// handle is on, if it is one of this driver's that it has not freed.
fn resolve(ctx: *anyopaque, handle: u32) u64 {
    const f: *drm.File = @ptrCast(@alignCast(ctx));
    const pf = f.served.?;
    const n = pf.node;
    const d = n.drm.?;
    drm.lock.lock();
    defer drm.lock.unlock();
    const g = drm.gemOf(f, handle) orelse return 0;
    if (g.node != n or g.generation != pf.generation) return 0;
    const held = n.slot.lock.acquire();
    defer n.slot.lock.release(held);
    if (n.claim == null or n.generation != pf.generation) return 0;
    for (d.bufs) |b| {
        if (b.id == g.driver_id and b.mem == g.mem) return b.id;
    }
    return 0;
}

/// For a forwarded request's answer: the caller's handle on the driver's
/// buffer `id` (the one it has, or a new one on the buffer's GEM object,
/// made now if it has none), and the offset its file maps it at.
/// `NoBuffer` if the driver has no such buffer. A GEM object made now is
/// charged to the caller (`drm.chargeGem`): `OutOfMemory` past its
/// limit or for no memory, and the driver told the buffer is gone, as
/// when the last handle on it goes, so it frees it.
fn give(ctx: *anyopaque, id: u64) pcnode.GiveError!pcnode.Given {
    const f: *drm.File = @ptrCast(@alignCast(ctx));
    const pf = f.served.?;
    const n = pf.node;
    const d = n.drm.?;
    drm.lock.lock();
    defer drm.lock.unlock();
    const mem, const bar = blk: {
        const held = n.slot.lock.acquire();
        defer n.slot.lock.release(held);
        if (n.claim == null or n.generation != pf.generation or id == 0) return error.NoBuffer;
        for (d.bufs) |b| {
            if (b.id != id) continue;
            memfd.retain(b.mem.?);
            if (b.bar) |m| bar_mem.retain(m);
            break :blk .{ b.mem.?, b.bar };
        }
        return error.NoBuffer;
    };
    defer memfd.release(mem);
    defer if (bar) |m| bar_mem.put(m);
    // Its GEM object: the one there is (a `dma-buf` of it imported again
    // makes none, and it is charged to whom it was given first), or one
    // made now.
    var made = false;
    const g = for (drm.gems.items) |g| {
        if (g.mem == mem) break g;
    } else blk: {
        const size = memfd.sizeOf(mem);
        const g = heap.allocator.create(drm.Gem) catch return error.OutOfMemory;
        memfd.retain(mem);
        g.* = .{ .mem = mem, .size = size, .offset = drm.next_offset, .node = n, .driver_id = id, .generation = pf.generation, .bar = bar };
        if (bar) |m| bar_mem.hold(m);
        if (drm.chargeGem(g) != null) {
            drm.putGem(g);
            return error.OutOfMemory;
        }
        drm.gems.append(heap.allocator, g) catch {
            drm.putGem(g);
            return error.OutOfMemory;
        };
        g.refs = 0;
        drm.next_offset += size;
        made = true;
        break :blk g;
    };
    if (g.node == null) {
        g.node = n;
        g.driver_id = id;
        g.generation = pf.generation;
    }
    var fresh = false;
    const handle = for (f.handles.items) |h| {
        if (h.gem == g) break h.id;
    } else fresh: {
        fresh = true;
        break :fresh drm.addHandle(f, g) catch {
            if (made) {
                g.refs = 1;
                drm.putGem(g);
            }
            return error.OutOfMemory;
        };
    };
    _ = @atomicRmw(u64, &d.stats.given, .Add, 1, .monotonic);
    return .{ .handle = handle, .offset = g.offset, .fresh = fresh };
}

/// For a forwarded request's failed answer: a handle `give` made taken
/// back, as `GEM_CLOSE` would.
fn takeBack(ctx: *anyopaque, handle: u32) void {
    const f: *drm.File = @ptrCast(@alignCast(ctx));
    drm.lock.lock();
    defer drm.lock.unlock();
    _ = drm.deleteHandle(f, handle);
}

/// For a forwarded request's answer `NODE_RETRY`: the points of the
/// caller's sync objects it names, waited for on the caller's thread
/// (as Linux's virtio-gpu waits for a submit's), each one's status
/// (`uapi.NodeWait`); `EINTR` for a signal.
fn waitSyncs(ctx: *anyopaque, waits: []const uapi.NodeWait, status: []i32) ?E {
    const f: *drm.File = @ptrCast(@alignCast(ctx));
    var fences: [uapi.NODE_SYNCS]?*sync_file.Fence = @splat(null);
    defer for (fences) |one| if (one) |x| sync_file.release(x);
    for (waits, status, 0..) |w, *st, i| {
        const o = syncobj.find(&f.syncobjs, w.handle) orelse {
            st.* = -@as(i32, @backingInt(E.NOENT));
            continue;
        };
        defer syncobj.release(o);
        if (w.flags & uapi.NODE_WAIT_EXISTS != 0) continue;
        fences[i] = switch (syncobj.findFence(o, w.point, 0)) {
            .fence => |x| x,
            .err => |e| {
                st.* = -@as(i32, @backingInt(e));
                continue;
            },
        };
    }
    var list: [uapi.NODE_SYNCS]*sync_file.Fence = undefined;
    var n: usize = 0;
    for (fences[0..waits.len]) |one| if (one) |x| {
        list[n] = x;
        n += 1;
    };
    switch (sync_file.wait(list[0..n], null)) {
        .changed => {},
        .timed_out, .interrupted => return .INTR,
    }
    for (fences[0..waits.len], status) |one, *st| if (one) |x| {
        const s = sync_file.F.status(x);
        st.* = if (s < 0) s else 0;
    };
    return null;
}

/// For a forwarded request's last answer: the driver's fences it names
/// put in the caller's sync objects (made now if the driver has none of
/// that id), at a point or in place of the fence. `ENOENT`, and none put
/// in, for a handle the caller has not; `ENOMEM` past `DRM_FENCES`;
/// `ENODEV` if the driver has ended.
fn signalSyncs(ctx: *anyopaque, signals: []const uapi.NodeSignal) ?E {
    const f: *drm.File = @ptrCast(@alignCast(ctx));
    const pf = f.served.?;
    var objs: [uapi.NODE_SYNCS]*syncobj.Syncobj = undefined;
    for (signals, 0..) |s, i| {
        objs[i] = syncobj.find(&f.syncobjs, s.handle) orelse {
            for (objs[0..i]) |o| syncobj.release(o);
            return .NOENT;
        };
    }
    defer for (objs[0..signals.len]) |o| syncobj.release(o);
    for (signals, objs[0..signals.len]) |s, o| {
        const fence = switch (fenceFor(pf.node.drm.?, pf.generation, s.fence)) {
            .fence => |x| x,
            .err => |e| return e,
        };
        defer sync_file.release(fence);
        if (s.point != 0) {
            syncobj.addPoint(o, fence, s.point) catch return .NOMEM;
        } else syncobj.replace(o, fence);
    }
    return null;
}

/// The driver's fence `id`, held: the one in its table, or one made now
/// and put there. `ENOMEM` for no memory or a table full, `ENODEV` if the
/// driver of attach `generation` has ended.
const Got = union(enum) { fence: *sync_file.Fence, err: E };

fn fenceFor(d: *Dev, generation: u32, id: u64) Got {
    const n = d.node;
    if (lookupFence(d, generation, id)) |got| return got;
    // Made before the lock (no heap under it), dropped if it was made
    // meanwhile.
    const made = sync_file.create(0, id, d.render_name.get(), "driver") catch return .{ .err = .NOMEM };
    const out: Got = blk: {
        const held = n.slot.lock.acquire();
        defer n.slot.lock.release(held);
        if (n.claim == null or n.generation != generation) break :blk .{ .err = .NODEV };
        var free: ?*DriverFence = null;
        for (d.fences) |*e| {
            if (e.id == id) {
                sync_file.retain(e.fence.?);
                break :blk .{ .fence = e.fence.? };
            }
            if (e.id == 0 and free == null) free = e;
        }
        const e = free orelse break :blk .{ .err = .NOMEM };
        e.* = .{ .id = id, .fence = made };
        d.n_fences += 1;
        d.stats.fences += 1;
        sync_file.retain(made);
        return .{ .fence = made };
    };
    sync_file.release(made);
    return out;
}

fn lookupFence(d: *Dev, generation: u32, id: u64) ?Got {
    const n = d.node;
    const held = n.slot.lock.acquire();
    defer n.slot.lock.release(held);
    if (n.claim == null or n.generation != generation) return .{ .err = .NODEV };
    for (d.fences) |e| {
        if (e.id != id) continue;
        sync_file.retain(e.fence.?);
        return .{ .fence = e.fence.? };
    }
    return null;
}

/// `DRM_FENCE_SIGNAL`: the driver's fence signalled (with its error, if
/// it gives one), its waiters woken, and gone from its table. `EINVAL`
/// for a signal that cannot be (`uapi.drmFenceValid`), `ENOENT` for a
/// fence it has not.
pub fn fenceSignal(claim: *pcidev.Claim, arg: u64) u64 {
    var req: uapi.DrmFence = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&req), arg) catch return err(.FAULT);
    if (!uapi.drmFenceValid(&req)) return err(.INVAL);
    const d = devOf(claim) orelse return err(.INVAL);
    const f = blk: {
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        if (!isDriver(d, claim)) return err(.INVAL);
        for (d.fences) |*e| {
            if (e.id != req.id) continue;
            const f = e.fence.?;
            e.* = .{};
            d.n_fences -= 1;
            d.stats.signalled += 1;
            break :blk f;
        }
        return err(.NOENT);
    };
    if (req.err != 0) sync_file.signalError(f, req.err) else sync_file.signal(f);
    sync_file.release(f);
    return 0;
}

/// `VERSION` of the node: the driver's names and version, as its last
/// attach gave them.
pub fn version(n: *pcnode.Node, v: *duapi.Version) ?E {
    const d = n.drm.?;
    var name: [32]u8 = undefined;
    var desc: [64]u8 = undefined;
    var date: [16]u8 = undefined;
    const lens, const numbers = blk: {
        const held = n.slot.lock.acquire();
        defer n.slot.lock.release(held);
        @memcpy(&name, &d.name);
        @memcpy(&desc, &d.desc);
        @memcpy(&date, &d.date);
        break :blk .{ [3]usize{ d.name_len, d.desc_len, d.date_len }, d.version };
    };
    v.version_major = numbers[0];
    v.version_minor = numbers[1];
    v.version_patchlevel = numbers[2];
    if (drm.copyField(name[0..lens[0]], &v.name_len, v.name)) |e| return e;
    if (drm.copyField(date[0..lens[2]], &v.date_len, v.date)) |e| return e;
    return drm.copyField(desc[0..lens[1]], &v.desc_len, v.desc);
}

/// `GET_CAP` on the node, as Linux's `drm_getcap` answers a render node:
/// the monotonic clock, PRIME both ways, sync objects and their
/// timelines; every other capability `EINVAL`.
pub fn capability(cap: u64) ?u64 {
    return switch (cap) {
        duapi.CAP.TIMESTAMP_MONOTONIC => 1,
        duapi.CAP.PRIME => duapi.PRIME_CAP.IMPORT | duapi.PRIME_CAP.EXPORT,
        duapi.CAP.SYNCOBJ, duapi.CAP.SYNCOBJ_TIMELINE => 1,
        else => null,
    };
}

/// For the tests: the device's counts, and how many buffers its driver
/// has now.
pub fn statsOf(d: *Dev) struct { Stats, u32 } {
    const held = d.node.slot.lock.acquire();
    defer d.node.slot.lock.release(held);
    return .{ d.stats, d.n_bufs };
}

/// For the tests: the fences the driver has made and not signalled.
pub fn fencesOf(d: *Dev) u32 {
    const held = d.node.slot.lock.acquire();
    defer d.node.slot.lock.release(held);
    return d.n_fences;
}

// The node in `/sys`.

/// What a path below `/sys` is, of a DRM node's: a directory, a file (its
/// argument, `sysText`) or a link (its target, the kernel's memory).
pub const SysNode = union(enum) {
    directory,
    file: u8,
    link: []const u8,
};

/// The files of `/sys`, by their argument's low bits (the device's
/// number is the high).
const SysFile = enum(u4) {
    render_dev,
    render_uevent,
    pci_uevent,
    pci_vendor,
    pci_device,
    pci_subsystem_vendor,
    pci_subsystem_device,
    pci_class,
    pci_revision,
};

/// The PCI device's files, by name, in a listing's order.
const pci_files = [_]struct { []const u8, SysFile }{
    .{ "class", .pci_class },
    .{ "device", .pci_device },
    .{ "revision", .pci_revision },
    .{ "subsystem_device", .pci_subsystem_device },
    .{ "subsystem_vendor", .pci_subsystem_vendor },
    .{ "uevent", .pci_uevent },
    .{ "vendor", .pci_vendor },
};

fn fileArg(d: *const Dev, f: SysFile) u8 {
    return @intCast(d.index << 4 | @backingInt(f));
}

const TO_BUS = "../../../bus/pci";
const TO_CLASS = "../../../../../class/drm";

/// The directories some DRM node's entries are in that `/sys` has only
/// when one is there.
const shared_dirs = [_][]const u8{ "/sys/devices/pci0000:00", "/sys/bus/pci", "/sys/bus/pci/devices" };

fn any() bool {
    for (0..MAX_DEVS) |i| if (devAt(i) != null) return true;
    return false;
}

/// What the absolute, normalized `path` is of a DRM node's: the PCI
/// device's directory and files, the node's directory in its `drm`, and
/// the links to them. Null if it is none of theirs (the caller looks
/// elsewhere), `error.NotFound` in one of their directories naming
/// nothing.
pub fn sysFind(path: []const u8) error{NotFound}!?SysNode {
    if (!any()) return null;
    for (shared_dirs) |dir| if (same(path, dir)) return .directory;
    for (0..MAX_DEVS) |i| {
        const d = devAt(i) orelse continue;
        if (in(path, "/sys/class/drm/", d.render_name.get()) or in(path, "/sys/dev/char/", d.char_name.get())) return .{ .link = d.render_link.get() };
        if (in(path, "/sys/bus/pci/devices/", &d.slot_name)) return .{ .link = d.bus_link.get() };
        const dir = d.dev_dir.get();
        if (same(path, dir)) return .directory;
        if (!begins(path, dir) or path.len == dir.len or path[dir.len] != '/') continue;
        const rest = path[dir.len + 1 ..];
        for (pci_files) |f| if (same(rest, f[0])) return .{ .file = fileArg(d, f[1]) };
        if (same(rest, "subsystem")) return .{ .link = TO_BUS };
        if (same(rest, "drm")) return .directory;
        const render = d.render_dir.get()[dir.len + 1 ..];
        if (same(rest, render)) return .directory;
        if (!begins(rest, render) or rest.len == render.len or rest[render.len] != '/') return error.NotFound;
        const leaf = rest[render.len + 1 ..];
        if (same(leaf, "dev")) return .{ .file = fileArg(d, .render_dev) };
        if (same(leaf, "uevent")) return .{ .file = fileArg(d, .render_uevent) };
        if (same(leaf, "device")) return .{ .link = d.device_link.get() };
        if (same(leaf, "subsystem")) return .{ .link = TO_CLASS };
        return error.NotFound;
    }
    return null;
}

/// An entry of a listing of a DRM node's directory: its name (the
/// kernel's memory) and kind.
pub const SysEntry = kms.SysEntry;

/// The entry at `at.*` of the directory `dir`, of the DRM nodes', with
/// `at` moved past it; null after the last. Where the display card has
/// the same entry (`/sys/devices/pci0000:00` and the PCI bus with a
/// virtio-gpu), it is left to the card's listing.
pub fn sysNext(dir: []const u8, at: *u64) ?SysEntry {
    if (!any()) return null;
    while (true) {
        const e = entryAt(dir, at.*) orelse return null;
        at.* += 1;
        if (!cardHas(dir, e.name)) return e;
    }
}

/// Whether the display card's layout in `/sys` has `name` in `dir` too.
fn cardHas(dir: []const u8, name: []const u8) bool {
    var buf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch return false;
    const found = drm.sysFind(path) catch return true;
    return found != null;
}

/// The `k`th entry of `dir` of the DRM nodes': in a directory every
/// node has an entry in, one for each; in a node's own, its entries.
fn entryAt(dir: []const u8, k: u64) ?SysEntry {
    // One entry for each node.
    const per_node: ?struct { []const u8, @FieldType(SysEntry, "kind") } = if (same(dir, "/sys/class/drm"))
        .{ "render", .link }
    else if (same(dir, "/sys/dev/char"))
        .{ "char", .link }
    else if (same(dir, "/sys/devices/pci0000:00"))
        .{ "slot", .directory }
    else if (same(dir, "/sys/bus/pci/devices"))
        .{ "slot", .link }
    else
        null;
    if (per_node) |p| {
        var seen: u64 = 0;
        for (0..MAX_DEVS) |i| {
            const d = devAt(i) orelse continue;
            if (seen == k) return .{ .name = if (p[0][0] == 'r') d.render_name.get() else if (p[0][0] == 'c') d.char_name.get() else &d.slot_name, .kind = p[1] };
            seen += 1;
        }
        return null;
    }
    const fixed: []const SysEntry = if (same(dir, "/sys/devices"))
        &.{.{ .name = "pci0000:00", .kind = .directory }}
    else if (same(dir, "/sys/bus"))
        &.{.{ .name = "pci", .kind = .directory }}
    else if (same(dir, "/sys/bus/pci"))
        &.{.{ .name = "devices", .kind = .directory }}
    else
        &.{};
    if (fixed.len != 0) return if (k < fixed.len) fixed[@intCast(k)] else null;
    for (0..MAX_DEVS) |i| {
        const d = devAt(i) orelse continue;
        const dev = d.dev_dir.get();
        if (same(dir, dev)) {
            const list = [_]SysEntry{
                .{ .name = "class", .kind = .file },
                .{ .name = "device", .kind = .file },
                .{ .name = "drm", .kind = .directory },
                .{ .name = "revision", .kind = .file },
                .{ .name = "subsystem", .kind = .link },
                .{ .name = "subsystem_device", .kind = .file },
                .{ .name = "subsystem_vendor", .kind = .file },
                .{ .name = "uevent", .kind = .file },
                .{ .name = "vendor", .kind = .file },
            };
            return if (k < list.len) list[@intCast(k)] else null;
        }
        if (begins(dir, dev) and same(dir[dev.len..], "/drm")) return if (k == 0) .{ .name = d.render_name.get(), .kind = .directory } else null;
        if (same(dir, d.render_dir.get())) {
            const list = [_]SysEntry{
                .{ .name = "dev", .kind = .file },
                .{ .name = "device", .kind = .link },
                .{ .name = "subsystem", .kind = .link },
                .{ .name = "uevent", .kind = .file },
            };
            return if (k < list.len) list[@intCast(k)] else null;
        }
    }
    return null;
}

/// The text of the file `arg` (`sysFind`'s), as Linux's sysfs has it.
pub fn sysText(arg: u8) error{OutOfMemory}![]u8 {
    const a = heap.allocator;
    const d = devAt(arg >> 4) orelse return a.dupe(u8, "");
    const ids = d.ids;
    const f = fileOf(arg) orelse return a.dupe(u8, "");
    return switch (f) {
        .render_dev => std.fmt.allocPrint(a, "{s}\n", .{d.char_name.get()}),
        .render_uevent => std.fmt.allocPrint(a, "MAJOR={d}\nMINOR={d}\nDEVNAME=dri/{s}\nDEVTYPE=drm_minor\n", .{ drm.MAJOR, d.minor, d.render_name.get() }),
        // `pci_uevent`: no driver of the kernel's is bound to it.
        .pci_uevent => std.fmt.allocPrint(a, "PCI_CLASS={X}\nPCI_ID={X:0>4}:{X:0>4}\nPCI_SUBSYS_ID={X:0>4}:{X:0>4}\nPCI_SLOT_NAME={s}\nMODALIAS=pci:v{X:0>8}d{X:0>8}sv{X:0>8}sd{X:0>8}bc{X:0>2}sc{X:0>2}i{X:0>2}\n", .{
            ids.class,                     ids.vendor, ids.device,           ids.subsystem_vendor, ids.subsystem_device,                &d.slot_name,
            ids.vendor,                    ids.device, ids.subsystem_vendor, ids.subsystem_device, @as(u8, @truncate(ids.class >> 16)), @as(u8, @truncate(ids.class >> 8)),
            @as(u8, @truncate(ids.class)),
        }),
        .pci_vendor => std.fmt.allocPrint(a, "0x{x:0>4}\n", .{ids.vendor}),
        .pci_device => std.fmt.allocPrint(a, "0x{x:0>4}\n", .{ids.device}),
        .pci_subsystem_vendor => std.fmt.allocPrint(a, "0x{x:0>4}\n", .{ids.subsystem_vendor}),
        .pci_subsystem_device => std.fmt.allocPrint(a, "0x{x:0>4}\n", .{ids.subsystem_device}),
        .pci_class => std.fmt.allocPrint(a, "0x{x:0>6}\n", .{ids.class}),
        .pci_revision => std.fmt.allocPrint(a, "0x{x:0>2}\n", .{ids.revision}),
    };
}

/// The device whose `uevent` the file `arg` is (its directory below
/// `/sys` and its subsystem), for a write of it; null for another file.
pub fn ueventDevice(arg: u8) ?struct { devpath: []const u8, subsystem: []const u8 } {
    const d = devAt(arg >> 4) orelse return null;
    const f = fileOf(arg) orelse return null;
    return switch (f) {
        .render_uevent => .{ .devpath = d.render_dir.get()["/sys".len..], .subsystem = "drm" },
        .pci_uevent => .{ .devpath = d.dev_dir.get()["/sys".len..], .subsystem = "pci" },
        else => null,
    };
}

/// Whether `path` is `prefix` and `name`.
fn in(path: []const u8, comptime prefix: []const u8, name: []const u8) bool {
    return path.len == prefix.len + name.len and begins(path, prefix) and same(path[prefix.len..], name);
}

/// As `fs/sysfs.zig`'s: a loop of its own, small in a Debug build's
/// stack, deep under a walk.
fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

fn begins(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and same(text[0..prefix.len], prefix);
}

fn fileOf(arg: u8) ?SysFile {
    const v: u4 = @truncate(arg);
    if (v > @backingInt(SysFile.pci_revision)) return null;
    return @fromBackingInt(@intCast(v));
}
