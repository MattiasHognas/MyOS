//! A PCI device handed to a process, for a driver that runs in ring 3:
//! the kernel's side of `/dev/bus/pci/<address>` (what its calls take and
//! give is `drivers/pcidev_uapi.zig`).
//!
//! **Which devices.** Those no driver in the kernel matched, that are no
//! bridge, and that an IOMMU unit covers (`drivers/iommu.zig`): a device
//! whose DMA cannot be confined is never handed out. Each has a node in
//! `/dev/bus/pci`, root's 0600, and opening it needs `CAP_SYS_RAWIO` too:
//! the device's DMA is held to its memory, but without interrupt
//! remapping a device can still write an interrupt message of its own.
//!
//! **A claim.** Opening the node claims the device for the open file
//! (`EBUSY` while it is claimed): its configuration space's header is
//! kept, its BARs' sizes are found, and it becomes an IOMMU domain of its
//! own with nothing mapped, its bus mastering off. The claim is held by
//! the open file and by every mapping of the device's registers; when
//! the last of them goes (`close`, `munmap`, the process's end, a kill
//! among them), the device is taken back (`release`).
//!
//! **What the process gets.** Its BARs mapped (`mmap`), uncached;
//! memory for DMA, a memory object (`memfd.zig`) whose pages are all
//! made at once and mapped in the domain at bus addresses the kernel
//! gives out one after the other, which the process maps and tells the
//! device, charged to its `RLIMIT_MEMLOCK` as Linux's VFIO charges it;
//! its interrupt (MSI, or MSI-X entry 0) on a vector of the
//! kernel's whose handler counts it and ends the open file's waiting
//! readers (a request on the completion core, `io.zig`) and tells its
//! pollers (`readiness.zig`), so `read`, `poll` and `epoll` wait for it
//! as for any other descriptor; reads of its configuration space, never
//! writes (its BARs, MSI and command register are the kernel's); its I/O
//! ports through a call; and the IOMMU's faults for it.
//!
//! For a network card the kernel made a card of its own for
//! (`pcinet.zig`), the claim can attach to it as its driver: memory it
//! shares with the kernel's network stack, mapped through the same
//! descriptor, whose `read` also ends when there are frames to send. For
//! a device with input devices (`pcinput.zig`), likewise with the input
//! layer: a page of events from the driver to the kernel for each. For a
//! disk the kernel made a block device for (`pcblock.zig`), likewise with
//! the block layer: rings of requests and their ends, whose `read` ends
//! when there are requests; its requests' pages are mapped in the
//! device's domain while they are the driver's.
//! For a display (`pcgpu.zig`), likewise with DRM's card: rings of
//! requests and their ends, and the outputs the driver tells of.
//! For a device whose programs reach it through `ioctl`s of its own
//! (`pcnode.zig`), a node in `/dev` whose `open`s and `ioctl`s the
//! kernel forwards to the driver, through slots of memory the two share.
//! For a radio (`pcradio.zig`), as for a display, with the 802.11 station: a ring
//! of what the station asks and one of what the driver heard.
//!
//! **Taken back.** The device is stopped (MSI and MSI-X off, memory, I/O
//! and bus mastering off), its domain taken down (its DMA stopped and
//! recorded from then on), its DMA memory freed, and its header written
//! back as it was before the claim; then it can be claimed again. Its
//! own state, which only a reset of the function would clear, is not
//! touched: no function-level reset is done yet.
//!
//! **Revoked.** The open file taken back (`revoke.zig`: whoever handed
//! the descriptor on, by `myos_revoke`) stops the device at once, as its
//! end does, while mappings of its registers may still be there: they
//! touch a device that no longer decodes them, and a page of them not
//! yet touched faults. Its header is written back and it can be claimed
//! again when the last of them is unmapped.
//!
//! Nothing here sleeps but `read`: a claim is let go of from wherever its
//! last holder goes, under a process's address-space lock too.

const std = @import("std");

const abi = @import("abi");
const E = abi.E;
const uapi = @import("../drivers/pcidev_uapi.zig");
const pci = @import("../drivers/pci.zig");
const msi = @import("../drivers/msi.zig");
const msix = @import("../drivers/msix.zig");
const iommu = @import("../drivers/iommu.zig");
const idt = @import("../arch/x86_64/idt.zig");
const apic = @import("../arch/x86_64/apic.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const heap = @import("heap.zig");
const memfd = @import("memfd.zig");
const vfs = @import("vfs.zig");
const io = @import("io.zig");
const readiness = @import("readiness.zig");
const uaccess = @import("uaccess.zig");
const user_memory = @import("user_memory.zig");
const kcred = @import("cred.zig");
const pcinet = @import("pcinet.zig");
const pcinput = @import("pcinput.zig");
const pcblock = @import("pcblock.zig");
const pcgpu = @import("pcgpu.zig");
const pcnode = @import("pcnode.zig");
const served = @import("drm/served.zig");
const pcradio = @import("pcradio.zig");
const clock = @import("clock.zig");
const thread = @import("thread.zig");
const stats = @import("stats.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;

const log = std.log.scoped(.pcidev);

fn err(e: E) u64 {
    return abi.err(e);
}

/// The most devices handed out: a machine's few, more than any test has.
const MAX_SLOTS = 8;
/// The most separate allocations of DMA memory one claim makes.
const MAX_DMA = uapi.DMA_PAGES;

/// A device that can be handed out, and its claim if it has one.
pub const Slot = struct {
    dev: pci.Device,
    /// Its node's name in `/dev/bus/pci`, and its path.
    name: [12]u8 = undefined,
    path: [32]u8 = undefined,
    path_len: usize = 0,
    lock: SpinLock = .{ .rank = .condition },
    claim: ?*Claim = null,
    /// Mappings of buffers in its BARs a driver that ended gave programs,
    /// still being taken back (`drm/served.zig`): it is not claimed again
    /// before, so they never reach the next driver's.
    zaps: std.atomic.Value(u32) = .init(0),
    /// The vector each of its interrupts comes on (MSI, or an MSI-X
    /// entry), given the first time (0: none yet); kept for good, its
    /// handler finding the slot and the entry by it.
    vectors: [uapi.IRQ_ENTRIES]u8 = @splat(0),
    /// Its MSI-X table, mapped the first time it is used.
    msix_table: ?msix.Table = null,
    /// The IOMMU's faults for it, ever (a claim counts its own too).
    faults: u64 = 0,
    /// The kernel's network device for it, when it is a card whose driver
    /// is a process (`pcinet.zig`).
    card: ?*pcinet.Card = null,
    /// Its input devices, when it has those whose driver is a process
    /// (`pcinput.zig`).
    inputs: ?*pcinput.Group = null,
    /// Its disk, when it is one whose driver is a process (`pcblock.zig`).
    disk: ?*pcblock.Disk = null,
    /// Its display, when it is one whose driver is a process (`pcgpu.zig`).
    gpu: ?*pcgpu.Gpu = null,
    /// Its node, when its driver made one (`pcnode.zig`): the kernel's
    /// from then on, for every driver after it.
    node: ?*pcnode.Node = null,
    /// Its DRM node, when its driver made one (`drm/served.zig`): the
    /// kernel's from then on, as `node`.
    drm_node: ?*pcnode.Node = null,
    /// Its radio, when it is one whose driver is a process (`pcradio.zig`).
    radio: ?*pcradio.Radio = null,

    pub fn nodeName(s: *const Slot) []const u8 {
        return s.name[0..12];
    }

    /// Its node's minor number, which `open` takes.
    pub fn minor(s: *const Slot) u32 {
        return uapi.minorOf(s.dev.bus, s.dev.dev, s.dev.func);
    }
};

var slots: [MAX_SLOTS]Slot = undefined;
var n_slots: usize = 0;
/// The slot each vector given out serves (`MAX_SLOTS`: none), and which
/// of its interrupts it is.
var vector_slot: [256]u8 = @splat(MAX_SLOTS);
var vector_entry: [256]u8 = @splat(0);

const Bar = struct { phys: u64 = 0, size: u64 = 0, io: bool = false, is64: bool = false };

const Dma = struct { iova: u64, len: u64, mem: *memfd.Object };

/// A device claimed by an open file.
pub const Claim = struct {
    slot: *Slot,
    /// The open file and each mapping of the registers.
    refs: std.atomic.Value(u32) = .init(1),
    /// The device stopped (`stop`): at the end, or once the open file
    /// was revoked (`revoking`) and no `ioctl` that may start it again
    /// is under way (`calls`).
    stopped: std.atomic.Value(bool) = .init(false),
    revoking: std.atomic.Value(bool) = .init(false),
    calls: std.atomic.Value(u32) = .init(0),
    /// The mappings of its registers, of those `refs` counts; and
    /// whether the device was given back (`giveBack`).
    maps: std.atomic.Value(u32) = .init(0),
    given_back: std.atomic.Value(bool) = .init(false),
    /// The first 64 bytes of its configuration space, as before.
    saved: [16]u32 = undefined,
    bars: [6]Bar = @splat(.{}),
    domain: iommu.Domain,
    /// Under the slot's lock: the DMA memory, and the next bus address.
    dma: [MAX_DMA]Dma = undefined,
    n_dma: usize = 0,
    next_iova: u64 = uapi.DMA_BASE,
    next_high: u64 = uapi.DMA_HIGH_BASE,
    dma_bytes: u64 = 0,
    /// Interrupts not yet read, by entry, whether they are on, its
    /// readers and pollers, and what moves with each (for edge-triggered
    /// `epoll`).
    irqs: [uapi.IRQ_ENTRIES]u64 = @splat(0),
    irq_on: bool = false,
    readers: io.Queue = .{},
    source: readiness.Source = .{},
    version: u64 = 0,
    faults: uapi.Faults = .{},
    /// For a card's driver (`pcinet.zig`): the memory it shares with the
    /// kernel. For a disk's (`pcblock.zig`), likewise.
    net_mem: ?*memfd.Object = null,
    block_mem: ?*memfd.Object = null,
    gpu_mem: ?*memfd.Object = null,
    node_mem: ?*memfd.Object = null,
    /// For a node's driver (`pcnode.zig`): the node it serves, set at its
    /// attach under the slot's lock.
    served: ?*pcnode.Node = null,
    wifi_mem: ?*memfd.Object = null,
    /// The times the driver was told of frames to send or requests since
    /// its last `read` (under the slot's lock).
    events: u64 = 0,
    /// For an input device's driver (`pcinput.zig`), under the slot's
    /// lock: the page each of its attaches shares with the kernel, by
    /// the attach's number; and when the first interrupt not yet taken
    /// in came, by the monotonic clock and the wall clock (0: none).
    input_mem: [uapi.INPUT_DEVICES]?*memfd.Object = @splat(null),
    n_inputs: u32 = 0,
    irq_mono: u64 = 0,
    irq_real: u64 = 0,
    /// Where the driver's wake-ups go (a disk's bench note,
    /// `pcblock.zig`), under the slot's lock: when the first interrupt
    /// not yet read came (`clock.nanos`, 0: none) and when the driver
    /// last read one; the reads that took one in, the time from it to
    /// the read, and the part of that the reading thread was ready but
    /// not running (its `wait_cycles`, as it was at the last read).
    irq_at: u64 = 0,
    read_at: u64 = 0,
    wakes: u64 = 0,
    wake_ns: u64 = 0,
    ready_ns: u64 = 0,
    ready_seen: u64 = 0,
};

/// What a mapping of the registers holds: the claim, through its node.
pub const region_ops = vfs.Ops{
    .read = noRead,
    .map_page = noPage,
    .hold_map = holdMap,
    .device_page = devicePage,
    .device_path = pathOf,
};

fn noRead(_: *const vfs.Node, _: u64, _: []u8) usize {
    return 0;
}

fn noPage(_: *const vfs.Node, _: u64) vfs.MapError!u64 {
    return error.PastEnd; // (a device's region is faulted by `pageOf`)
}

fn holdMap(n: *const vfs.Node, take: bool, _: bool) void {
    const c: *Claim = @ptrFromInt(n.ctx);
    if (take) {
        _ = c.refs.fetchAdd(1, .monotonic);
        _ = c.maps.fetchAdd(1, .seq_cst);
        return;
    }
    // The last mapping of a revoked claim: the device is given back.
    _ = c.maps.fetchSub(1, .seq_cst);
    settle(c);
    put(c);
}

/// The devices that can be handed out found, and the IOMMU's faults
/// routed here. After the PCI drivers are bound and the IOMMU's units
/// found, before `/dev` is first mounted.
pub fn init() void {
    iommu.on_fault = &onFault;
    for (pci.devices()) |d| {
        if (n_slots == MAX_SLOTS) break;
        // Not a bridge, nor the display whose BAR holds the firmware's
        // framebuffer, which the console draws on.
        if (pci.isBound(d) or d.class == 0x06 or holdsFramebuffer(d)) continue;
        if (pci.read8(d, 0x0E) & 0x7F != 0) continue; // only an endpoint's header
        if (!iommu.covers(d)) continue;
        const s = &slots[n_slots];
        s.* = .{ .dev = d };
        _ = std.fmt.bufPrint(&s.name, "0000:{x:0>2}:{x:0>2}.{d}", .{ d.bus, d.dev, d.func }) catch unreachable;
        s.path_len = (std.fmt.bufPrint(&s.path, "/dev/bus/pci/{s}", .{s.nodeName()}) catch unreachable).len;
        n_slots += 1;
        log.info("{s} ({x:0>4}:{x:0>4}) can be handed to a process", .{ s.nodeName(), d.vendor, d.device });
    }
}

/// Whether `d` is a display one of whose memory BARs holds the firmware's
/// framebuffer (`vmm.framebuffer`): that one stays the console's.
fn holdsFramebuffer(d: pci.Device) bool {
    if (d.class != 0x03) return false;
    const fb = vmm.framebuffer;
    if (fb.end <= fb.start) return false;
    var i: u8 = 0;
    while (i < 6) : (i += 1) {
        const b = pci.barSize(d, i);
        if (b.size != 0 and !b.io) {
            const base = pci.bar(d, i);
            if (fb.start >= base and fb.start - base < b.size) return true;
        }
        if (b.is64) i += 1;
    }
    return false;
}

/// The devices that can be handed out, for their nodes.
pub fn all() []Slot {
    return slots[0..n_slots];
}

/// The number of slot `s` among those that can be handed out.
pub fn indexOf(s: *const Slot) u32 {
    return @intCast((@intFromPtr(s) - @intFromPtr(&slots[0])) / @sizeOf(Slot));
}

fn slotOf(minor: u32) ?*Slot {
    for (slots[0..n_slots]) |*s| {
        if (uapi.minorOf(s.dev.bus, s.dev.dev, s.dev.func) == minor) return s;
    }
    return null;
}

pub const OpenError = error{ NoDevice, Busy, OutOfMemory };

/// The device of `minor` claimed, for a new open file.
pub fn open(minor: u32) OpenError!*Claim {
    const s = slotOf(minor) orelse return error.NoDevice;
    const c = heap.allocator.create(Claim) catch return error.OutOfMemory;
    {
        const held = s.lock.acquire();
        defer s.lock.release(held);
        if (s.claim != null or s.zaps.load(.seq_cst) != 0) {
            heap.allocator.destroy(c);
            return error.Busy;
        }
        const d = s.dev;
        c.* = .{ .slot = s, .domain = undefined };
        for (&c.saved, 0..) |*w, i| w.* = pci.read32(d, @intCast(i * 4));
        // Bus mastering off until the process asks: the domain is empty
        // anyway.
        pci.write16(d, 0x04, pci.read16(d, 0x04) & ~@as(u16, 1 << 2));
        var i: u8 = 0;
        while (i < 6) : (i += 1) {
            const b = pci.barSize(d, i);
            if (b.size != 0) c.bars[i] = .{ .phys = if (b.io) pci.read32(d, 0x10 + i * 4) & 0xFFFF_FFFC else pci.bar(d, i), .size = b.size, .io = b.io, .is64 = b.is64 };
            if (b.is64) i += 1;
        }
        c.domain = iommu.attach(d) catch |e| {
            heap.allocator.destroy(c);
            log.warn("{s}: no IOMMU domain: {s}", .{ s.nodeName(), @errorName(e) });
            return error.OutOfMemory;
        };
        s.claim = c;
    }
    return c;
}

/// The open file is closed: its hold on the claim given up.
pub fn close(c: *Claim) void {
    put(c);
}

fn put(c: *Claim) void {
    if (c.refs.fetchSub(1, .acq_rel) == 1) release(c);
}

/// Nothing holds the claim any more: the device given back if it was
/// not yet, the claim freed.
fn release(c: *Claim) void {
    giveBack(c);
    c.source.retire(free);
}

/// The device taken back, once: stopped, its header as before the claim,
/// free to be claimed again. When nothing holds the claim any more, or
/// when it is revoked and no mapping of its registers is left: the open
/// file it was revoked from need not be closed for that.
fn giveBack(c: *Claim) void {
    if (c.given_back.swap(true, .seq_cst)) return;
    const s = c.slot;
    const d = s.dev;
    stop(c);
    // The header as it was: the BARs and the rest first, the command
    // register last (its word holds the status, whose bits are cleared by
    // writing ones: the old status is not written back).
    var off: u8 = 0x08;
    while (off < 0x40) : (off += 4) pci.write32(d, off, c.saved[off / 4]);
    pci.write16(d, 0x04, @truncate(c.saved[1]));
    {
        // Free to be claimed again, as it was; the interrupt handler and
        // the fault handler find no claim from here on.
        const held = s.lock.acquire();
        defer s.lock.release(held);
        s.claim = null;
    }
    log.info("{s} taken back", .{s.nodeName()});
}

/// The device stopped, once: no messages, no DMA, no decoding of its
/// registers, its domain taken down and its DMA memory let go of. When
/// the last holder goes (`release`), or at once when the open file is
/// revoked (`revoked`).
fn stop(c: *Claim) void {
    if (c.stopped.swap(true, .seq_cst)) return;
    const d = c.slot.dev;
    // No driver for its card from here on: nothing is sent into the
    // memory that is freed below.
    pcinet.detach(c);
    pcinput.detach(c);
    // A disk's requests the driver had go back to its queue; their pages
    // stay held by the domain until it is taken down below.
    pcblock.detach(c);
    // A display's requests end; its resources are made again by the next.
    pcgpu.detach(c);
    // A node's calls end; the node waits for the next driver.
    pcnode.detach(c);
    // A radio's station goes, on a thread of the kernel's.
    pcradio.detach(c);
    msi.disableAll(d);
    pci.write16(d, 0x04, (pci.read16(d, 0x04) & ~@as(u16, 0b111)) | (1 << 10));
    iommu.detach(&c.domain, d);
    pcblock.released(c);
    pcgpu.released(c);
    for (c.dma[0..c.n_dma]) |m| memfd.release(m.mem);
    if (c.net_mem) |m| memfd.release(m);
    if (c.block_mem) |m| memfd.release(m);
    if (c.gpu_mem) |m| memfd.release(m);
    if (c.node_mem) |m| memfd.release(m);
    if (c.wifi_mem) |m| memfd.release(m);
    for (c.input_mem[0..c.n_inputs]) |m| if (m) |one| memfd.release(one);
}

/// The open file is taken back (`revoke.zig`): the device is stopped at
/// once (or as an `ioctl` under way ends), not when its last holder
/// goes. A mapping of its registers stays as a region whose pages touch
/// nothing (the device decodes them no more) and whose pages not yet
/// touched fault (`pageOf`); the device is given back when the last of
/// them is unmapped, whether the open file is closed or not, and never
/// before, so they never reach another driver's device. Its readers are
/// woken.
pub fn revoked(c: *Claim) void {
    c.revoking.store(true, .seq_cst);
    settle(c);
    const held = c.slot.lock.acquire();
    defer c.slot.lock.release(held);
    c.irq_on = false;
    changedLocked(c);
}

/// What a revoked claim is due, looked at after each change it waits on
/// (the revoke, an `ioctl` ending, a mapping going): stopped once no
/// `ioctl` is under way, given back once no mapping is left either. Each
/// change is made before this looks at the others, so the last of them
/// sees all.
fn settle(c: *Claim) void {
    if (!c.revoking.load(.seq_cst) or c.calls.load(.seq_cst) != 0) return;
    stop(c);
    if (c.maps.load(.seq_cst) == 0) giveBack(c);
}

fn free(src: *readiness.Source) void {
    const c: *Claim = @fieldParentPtr("source", src);
    heap.allocator.destroy(c);
}

/// The physical address of the page at `offset` of the device's
/// registers, for a fault in a mapping of them (`user_memory.zig`); null
/// past a BAR's end, and once the device is stopped (`revoked`).
pub fn pageOf(ctx: u64, offset: u64) ?u64 {
    const c: *Claim = @ptrFromInt(ctx);
    if (c.revoking.load(.seq_cst)) return null; // taken back: no more pages of it
    const index = offset >> uapi.REGION_SHIFT;
    if (index < 1 or index > 6) return null;
    const b = c.bars[index - 1];
    const at = offset & ((@as(u64, 1) << uapi.REGION_SHIFT) - 1);
    if (b.io or at >= std.mem.alignForward(u64, b.size, 4096)) return null;
    return b.phys + at;
}

/// `pageOf` as a mapping's fault asks for it: registers, uncached.
fn devicePage(ctx: u64, offset: u64) ?vfs.DevicePage {
    const phys = pageOf(ctx, offset) orelse return null;
    return .{ .phys = phys, .cache = vmm.PCD | vmm.PWT };
}

/// The node's path, for `/proc/<pid>/maps`.
pub fn pathOf(ctx: u64) []const u8 {
    const c: *Claim = @ptrFromInt(ctx);
    return c.slot.path[0..c.slot.path_len];
}

/// `mmap` of the device's descriptor: a BAR's registers or DMA memory,
/// by the offset (`uapi.barOffset`, `DmaAlloc.offset`), shared only.
pub fn mmap(p: *@import("process.zig").Process, c: *Claim, hint: u64, length: u64, prot: u64, flags: u64, offset: u64, writable: bool) u64 {
    if (flags & abi.MAP.SHARED == 0 or length == 0) return err(.INVAL);
    if (prot & abi.PROT.EXEC != 0) return err(.PERM);
    const how: MapHow = .{ .hint = hint, .length = length, .prot = prot, .flags = flags, .writable = writable };
    // (The highest region first: each test below takes every offset above
    // its own.)
    if (offset >= uapi.WIFI_OFFSET) {
        // A radio's rings.
        if (offset != uapi.WIFI_OFFSET or length > uapi.WIFI_SIZE) return err(.INVAL);
        return mapRings(p, c, .wifi, 0, how);
    }
    if (offset >= uapi.DRM_BUFFER_OFFSET) {
        // A buffer of a DRM node's driver, by its bus address.
        const mem, const at = served.bufferOf(c, offset - uapi.DRM_BUFFER_OFFSET, length) orelse return err(.INVAL);
        defer memfd.release(mem);
        return mapMemory(p, mem, at, how);
    }
    if (offset >= uapi.NODE_OFFSET) {
        // A node's rings and slots.
        if (offset != uapi.NODE_OFFSET or length > uapi.NODE_SIZE) return err(.INVAL);
        return mapRings(p, c, .node, 0, how);
    }
    if (offset >= uapi.GPU_OFFSET) {
        // A display's rings.
        if (offset != uapi.GPU_OFFSET or length > uapi.GPU_SIZE) return err(.INVAL);
        return mapRings(p, c, .gpu, 0, how);
    }
    if (offset >= uapi.BLOCK_OFFSET) {
        // A disk's rings.
        if (offset != uapi.BLOCK_OFFSET or length > uapi.BLOCK_SIZE) return err(.INVAL);
        return mapRings(p, c, .block, 0, how);
    }
    if (offset >= uapi.NET_OFFSET) {
        const input = offset >= uapi.INPUT_OFFSET;
        // An input device's page: the attach the offset names.
        const number: u32 = if (input) uapi.inputOfOffset(offset) orelse return err(.INVAL) else 0;
        if ((!input and offset != uapi.NET_OFFSET) or length > (if (input) uapi.INPUT_SIZE else uapi.NET_SIZE)) return err(.INVAL);
        return mapRings(p, c, if (input) .input else .net, number, how);
    }
    if (offset >= uapi.DMA_OFFSET) return mapDma(p, c, offset - uapi.DMA_OFFSET, how);
    const index = offset >> uapi.REGION_SHIFT;
    if (index < 1 or index > 6) return err(.INVAL);
    const b = c.bars[index - 1];
    const at = offset & ((@as(u64, 1) << uapi.REGION_SHIFT) - 1);
    const span = std.mem.alignForward(u64, b.size, 4096);
    if (b.size == 0 or b.io or at >= span or length > span - at) return err(.INVAL);
    // The MSI-X table is the kernel's: written by the process, it could
    // send any interrupt it liked.
    if (msixTableIn(c.slot.dev, @intCast(index - 1), at, length)) return err(.PERM);
    const node: vfs.Node = .{ .size = 0, .ctx = @intFromPtr(c), .ops = &region_ops };
    return user_memory.mmap(p, hint, length, prot, flags, .{ .node = node, .offset = offset, .writable = writable });
}

/// What `mmap` was asked, passed on to the helpers below.
const MapHow = struct { hint: u64, length: u64, prot: u64, flags: u64, writable: bool };

/// Memory the kernel shares with the driver (its rings, a buffer), at
/// `at` in it. (Out of `mmap`, whose frame stays small.)
noinline fn mapMemory(p: *@import("process.zig").Process, mem: *memfd.Object, at: u64, how: MapHow) u64 {
    return user_memory.mmap(p, how.hint, how.length, how.prot, how.flags, .{ .node = memfd.node(mem), .offset = at, .writable = how.writable });
}

/// The rings of one kind a claim has attached, held while they are
/// mapped.
const Rings = enum { wifi, node, gpu, block, net, input };

noinline fn mapRings(p: *@import("process.zig").Process, c: *Claim, which: Rings, number: u32, how: MapHow) u64 {
    const mem = blk: {
        const held = c.slot.lock.acquire();
        defer c.slot.lock.release(held);
        const m = switch (which) {
            .wifi => c.wifi_mem,
            .node => c.node_mem,
            .gpu => c.gpu_mem,
            .block => c.block_mem,
            .net => c.net_mem,
            .input => c.input_mem[number],
        } orelse return err(.INVAL);
        memfd.retain(m);
        break :blk m;
    };
    defer memfd.release(mem);
    return mapMemory(p, mem, 0, how);
}

/// The DMA memory the claim has at bus address `iova`.
noinline fn mapDma(p: *@import("process.zig").Process, c: *Claim, iova: u64, how: MapHow) u64 {
    const mem, const at = blk: {
        const held = c.slot.lock.acquire();
        defer c.slot.lock.release(held);
        for (c.dma[0..c.n_dma]) |m| {
            if (iova >= m.iova and iova - m.iova < m.len) {
                if (how.length > m.len - (iova - m.iova)) return err(.INVAL);
                memfd.retain(m.mem);
                break :blk .{ m.mem, iova - m.iova };
            }
        }
        return err(.INVAL);
    };
    defer memfd.release(mem);
    return mapMemory(p, mem, at, how);
}

/// Whether `[at, at + len)` of BAR `bar` touches a page of the device's
/// MSI-X table or its pending bits.
pub fn msixTableIn(d: pci.Device, bar: u8, at: u64, len: u64) bool {
    const cap = pci.findCap(d, 0x11, 0) orelse return false;
    const size: u64 = (@as(u64, pci.read16(d, cap + 2) & 0x7FF) + 1) * 16;
    inline for (.{ 4, 8 }) |where| {
        const w = pci.read32(d, cap + where);
        if (w & 7 == bar) {
            const start = std.mem.alignBackward(u64, w & ~@as(u32, 7), 4096);
            const end = std.mem.alignForward(u64, (w & ~@as(u32, 7)) + size, 4096);
            if (at < end and start < at + len) return true;
        }
    }
    return false;
}

/// `ioctl` on the device's descriptor.
pub fn ioctl(c: *Claim, request: u64, arg: u64) u64 {
    // Counted in: a revoke meanwhile stops the device once the last call
    // that may start it again is out (`revoked`).
    _ = c.calls.fetchAdd(1, .seq_cst);
    defer {
        _ = c.calls.fetchSub(1, .seq_cst);
        settle(c);
    }
    if (c.revoking.load(.seq_cst)) return err(.NODEV);
    const r: u32 = @truncate(request);
    return switch (r) {
        uapi.INFO => info(c, arg),
        uapi.DMA_ALLOC => dmaAlloc(c, arg),
        uapi.IRQ_ENABLE => irqEnable(c, arg),
        uapi.BUS_MASTER => blk: {
            pci.enableBusMaster(c.slot.dev);
            break :blk 0;
        },
        uapi.CONFIG_READ => configRead(c, arg),
        uapi.FAULTS => blk: {
            const f = f: {
                const held = c.slot.lock.acquire();
                defer c.slot.lock.release(held);
                break :f c.faults;
            };
            break :blk if (toUser(arg, f)) 0 else err(.FAULT);
        },
        uapi.PORT => port(c, arg),
        uapi.NET_ATTACH => pcinet.attach(c, arg),
        uapi.NET_KICK => pcinet.kick(c),
        uapi.NET_LINK => pcinet.setLink(c, arg),
        uapi.INPUT_ATTACH => pcinput.attach(c, arg),
        uapi.INPUT_KICK => pcinput.kick(c),
        uapi.INPUT_READY => pcinput.setReady(c),
        uapi.BLOCK_ATTACH => pcblock.attach(c, arg),
        uapi.BLOCK_KICK => pcblock.kick(c),
        uapi.BLOCK_READY => pcblock.setReady(c),
        uapi.GPU_ATTACH => pcgpu.attach(c, arg),
        uapi.GPU_KICK => pcgpu.kick(c),
        uapi.GPU_OUTPUTS => pcgpu.setOutputs(c, arg),
        uapi.NODE_ATTACH => pcnode.attach(c, arg),
        uapi.NODE_KICK => pcnode.kick(c),
        uapi.DRM_ATTACH => served.attach(c, arg),
        uapi.DRM_BUFFER_NEW => served.bufferNew(c, arg),
        uapi.DRM_BUFFER_FREE => served.bufferFree(c, arg),
        uapi.DRM_BUFFER_BAR => served.bufferBar(c, arg),
        uapi.DRM_EVENT => served.event(c, arg),
        uapi.WIFI_ATTACH => pcradio.attach(c, arg),
        uapi.WIFI_KICK => pcradio.kick(c),
        uapi.DRM_FENCE_SIGNAL => served.fenceSignal(c, arg),
        else => err(.NOTTY),
    };
}

fn toUser(arg: u64, v: anytype) bool {
    uaccess.copyToUser(arg, std.mem.asBytes(&v)) catch return false;
    return true;
}

fn info(c: *Claim, arg: u64) u64 {
    const d = c.slot.dev;
    var out: uapi.Info = .{
        .vendor = d.vendor,
        .device = d.device,
        .class = d.class,
        .subclass = d.subclass,
        .progif = d.progif,
        .bus = d.bus,
        .dev = d.dev,
        .func = d.func,
        .irq = if (msi.find(d) != null) 1 else if (pci.findCap(d, 0x11, 0) != null) 2 else 0,
        .bars = undefined,
    };
    for (c.bars, &out.bars) |b, *o| {
        o.* = .{ .size = b.size, .flags = if (b.size == 0) 0 else if (b.io) uapi.BAR_IO else uapi.BAR_MEM | (if (b.is64) uapi.BAR_64 else 0) };
    }
    return if (toUser(arg, out)) 0 else err(.FAULT);
}

fn dmaAlloc(c: *Claim, arg: u64) u64 {
    var req: uapi.DmaAlloc = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&req), arg) catch return err(.FAULT);
    if (req.size == 0 or req.size > uapi.DMA_BUS_END - uapi.DMA_HIGH_BASE) return err(.INVAL);
    const len = std.mem.alignForward(u64, req.size, 4096);
    // Pinned memory is charged to the caller's `RLIMIT_MEMLOCK`, as
    // Linux's VFIO charges it (`vfio_lock_acct`): with what the process
    // has locked already, and no limit with `CAP_IPC_LOCK` (`cred.mayLock`,
    // as `mlock`). Checked before the pages are made, and again with the
    // claim's own under the lock.
    const t = thread.current();
    const p = t.process orelse return err(.NOMEM);
    const limit = user_memory.lockLimit(p);
    const locked = user_memory.lockedBytes(p);
    kcred.mayLock(&t.cred, limit, locked, len) catch return err(.NOMEM);
    const pages = heap.allocator.alloc(u64, @intCast(len / 4096)) catch return err(.NOMEM);
    defer heap.allocator.free(pages);
    const mem = memfd.createAnonymous(len) catch return err(.NOMEM);
    if (!memfd.makeAll(mem, pages)) {
        memfd.release(mem);
        return err(.NOMEM);
    }
    // The bus addresses taken, under the lock; mapped after it.
    const iova = blk: {
        const held = c.slot.lock.acquire();
        defer c.slot.lock.release(held);
        const over = if (kcred.mayLock(&t.cred, limit, locked + c.dma_bytes, len)) |_| false else |_| true;
        const place = uapi.dmaPlace(c.next_iova, c.next_high, len);
        if (c.n_dma == MAX_DMA or over or place == null) {
            memfd.release(mem);
            return err(.NOMEM);
        }
        const at = place.?;
        // A page apart: an overrun faults.
        if (at < uapi.DMA_HIGH_BASE) c.next_iova = at + len + 4096 else c.next_high = at + len + 4096;
        c.dma[c.n_dma] = .{ .iova = at, .len = len, .mem = mem };
        c.n_dma += 1;
        c.dma_bytes += len;
        break :blk at;
    };
    iommu.mapPages(&c.domain, iova, pages, true) catch return err(.NOMEM);
    req.iova = iova;
    req.offset = uapi.DMA_OFFSET + iova;
    return if (toUser(arg, req)) 0 else err(.FAULT);
}

fn irqEnable(c: *Claim, arg: u64) u64 {
    const s = c.slot;
    const d = s.dev;
    const kind = arg & 0xFF;
    const entry_wide = arg >> 8;
    if (entry_wide >= uapi.IRQ_ENTRIES) return err(.INVAL);
    const entry: u8 = @intCast(entry_wide);
    const has_msix = pci.findCap(d, 0x11, 0) != null;
    const msi_cap = msi.find(d);
    const use_msi = msi_cap != null and !(kind == uapi.IRQ_MSIX and has_msix);
    // Only MSI-X has more than one interrupt here.
    if (entry != 0 and (use_msi or !has_msix)) return err(.INVAL);
    if (!use_msi and has_msix) {
        if (s.msix_table == null) s.msix_table = msix.find(d);
        if (entry >= s.msix_table.?.size) return err(.INVAL);
    }
    if (s.vectors[entry] == 0) {
        const v = idt.claimVector(onIrq) orelse return err(.NOSPC);
        vector_slot[v] = @intCast((@intFromPtr(s) - @intFromPtr(&slots[0])) / @sizeOf(Slot));
        vector_entry[v] = entry;
        s.vectors[entry] = v;
    }
    if (use_msi) {
        msi.route(d, msi_cap.?, s.vectors[0], apic.id());
    } else if (has_msix) {
        msix.route(s.msix_table.?, entry, s.vectors[entry], apic.id());
        msix.enable(s.msix_table.?);
    } else return err(.NODEV); // INTx is not handed out
    // A message is a write of the device's: it needs bus mastering, as
    // DMA does (which the IOMMU holds to the device's memory).
    pci.enableBusMaster(d);
    const held = s.lock.acquire();
    defer s.lock.release(held);
    c.irq_on = true;
    return 0;
}

/// A handed-out device's interrupt: counted for its claim, by entry, its
/// readers ended, its pollers told.
fn onIrq(frame: *idt.Frame) void {
    const index = vector_slot[frame.vector];
    if (index >= n_slots) return;
    const s = &slots[index];
    const held = s.lock.acquire();
    defer s.lock.release(held);
    const c = s.claim orelse return;
    c.irqs[vector_entry[frame.vector]] += 1;
    if (c.irq_at == 0) c.irq_at = clock.nanos();
    // When an input device's events came (`pcinput.zig`).
    if (s.inputs != null and c.irq_mono == 0) {
        c.irq_mono = clock.nanos();
        c.irq_real = clock.wallNanos();
    }
    changedLocked(c);
}

fn changedLocked(c: *Claim) void {
    c.version +%= 1;
    _ = c.readers.endAll(0);
    c.source.changed();
}

/// When the first interrupt the claim's driver has not taken in yet came
/// (`pcinput.zig`), and none from here on: null if none came.
pub fn takeIrqTime(c: *Claim) ?struct { mono: u64, real: u64 } {
    const held = c.slot.lock.acquire();
    defer c.slot.lock.release(held);
    if (c.irq_mono == 0) return null;
    defer c.irq_mono = 0;
    return .{ .mono = c.irq_mono, .real = c.irq_real };
}

/// A driver is told of frames to send (`pcinet.zig`) or of requests
/// (`pcblock.zig`), under the slot's lock: its `read` ends, and its
/// pollers are told.
pub fn eventLocked(c: *Claim) void {
    c.events += 1;
    changedLocked(c);
}

/// A fault the IOMMU recorded, counted for the device that made it.
fn onFault(f: iommu.Fault) void {
    for (slots[0..n_slots]) |*s| {
        if (iommu.sourceId(s.dev.bus, s.dev.dev, s.dev.func) != f.source) continue;
        const held = s.lock.acquire();
        defer s.lock.release(held);
        s.faults += 1;
        if (s.claim) |c| {
            c.faults.count += 1;
            c.faults.address = f.address;
            c.faults.reason = f.reason;
            c.faults.write = @intFromBool(f.write);
        }
    }
}

/// `read`: how many interrupts came since the last read, waiting while
/// none has (`EAGAIN` with `nonblock`): 8 bytes, all of them; 16 or more,
/// each entry's (`uapi.IRQ_ENTRIES` words at most). `EINVAL` for less
/// than 8 bytes or before an interrupt is on.
pub fn read(c: *Claim, ptr: u64, count: u64, nonblock: bool) u64 {
    if (count < 8) return err(.INVAL);
    const s = c.slot;
    var counts: [uapi.IRQ_ENTRIES]u64 = undefined;
    {
        const held = s.lock.acquire();
        defer s.lock.release(held);
        if (!c.irq_on) return err(.INVAL);
        while (pendingLocked(c) == 0 and c.events == 0) {
            if (nonblock) return err(.AGAIN);
            if (!io.waitKillable(&c.readers, &s.lock)) return err(.INTR);
        }
        counts = c.irqs;
        c.irqs = @splat(0);
        c.events = 0;
        const now = clock.nanos();
        const waited = thread.current().wait_cycles;
        if (c.irq_at != 0) {
            c.wakes += 1;
            c.wake_ns += now -| c.irq_at;
            c.ready_ns += stats.toNs(waited -% c.ready_seen);
            c.irq_at = 0;
        }
        c.ready_seen = waited;
        c.read_at = now;
    }
    if (count < 16) {
        var n: u64 = 0;
        for (counts) |k| n += k;
        return if (toUser(ptr, n)) 8 else err(.FAULT);
    }
    const len: usize = @as(usize, @intCast(@min(count / 8, uapi.IRQ_ENTRIES))) * 8;
    uaccess.copyToUser(ptr, std.mem.sliceAsBytes(&counts)[0..len]) catch return err(.FAULT);
    return len;
}

/// The interrupts not yet read, of every entry. Under the slot's lock.
pub fn pendingLocked(c: *const Claim) u64 {
    var n: u64 = 0;
    for (c.irqs) |k| n += k;
    return n;
}

/// Whether an interrupt waits to be read.
pub fn readable(c: *Claim) bool {
    const held = c.slot.lock.acquire();
    defer c.slot.lock.release(held);
    return pendingLocked(c) != 0 or c.events != 0;
}

pub fn sourceOf(c: *Claim) *readiness.Source {
    return &c.source;
}

pub fn versionOf(c: *Claim) u64 {
    const held = c.slot.lock.acquire();
    defer c.slot.lock.release(held);
    return c.version;
}

fn configRead(c: *Claim, arg: u64) u64 {
    var req: uapi.ConfigRead = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&req), arg) catch return err(.FAULT);
    if (req.offset >= 256 or (req.size != 1 and req.size != 2 and req.size != 4) or req.offset % req.size != 0) return err(.INVAL);
    const d = c.slot.dev;
    const off: u8 = @intCast(req.offset);
    req.value = switch (req.size) {
        1 => pci.read8(d, off),
        2 => pci.read16(d, off),
        else => pci.read32(d, off),
    };
    return if (toUser(arg, req)) 0 else err(.FAULT);
}

fn port(c: *Claim, arg: u64) u64 {
    var req: uapi.Port = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&req), arg) catch return err(.FAULT);
    if (req.bar >= 6 or (req.size != 1 and req.size != 2 and req.size != 4) or req.offset % req.size != 0) return err(.INVAL);
    const b = c.bars[req.bar];
    if (!b.io or req.offset >= b.size or req.size > b.size - req.offset) return err(.INVAL);
    const at: u16 = @intCast(b.phys + req.offset);
    if (req.write != 0) switch (req.size) {
        1 => cpu.outb(at, @truncate(req.value)),
        2 => cpu.outw(at, @truncate(req.value)),
        else => cpu.outl(at, req.value),
    } else req.value = switch (req.size) {
        1 => cpu.inb(at),
        2 => cpu.inw(at),
        else => cpu.inl(at),
    };
    return if (toUser(arg, req)) 0 else err(.FAULT);
}
