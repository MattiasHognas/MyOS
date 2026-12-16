//! virtio-gpu over PCI, the modern interface (virtio 1.x): QEMU's
//! `virtio-gpu-pci` as the display device DRM shows its pictures on
//! (`kernel/drm/drm.zig`), in place of the firmware's framebuffer, as
//! Linux's virtio-gpu takes `simpledrm`'s place; and, where the device
//! has it (`virtio-gpu-gl-pci`, feature `VIRGL`), its 3D side: contexts
//! of the host's renderer, 3D resources and the command streams sent to
//! them (the calls DRM makes of it are `drm.Virgl`'s).
//!
//! The device has outputs (scanouts), each shown in a window of the
//! host's; their sizes and whether the host shows them come with
//! `GET_DISPLAY_INFO`, their EDIDs with `GET_EDID` (feature `EDID`), and
//! the modes each connector lists are the EDID's (`drm/edid.zig`). An
//! output shows a resource: a picture of the host's with memory of the
//! guest's behind it (`ATTACH_BACKING`). As Linux's driver has it, each
//! dumb buffer is a resource of its own, its pages its memory, given to
//! the device as a list of the runs of pages that follow each other in
//! memory (`create`); a commit has an output show the framebuffer's
//! resource (`SET_SCANOUT`), the host take the part of it written
//! (`TRANSFER_TO_HOST_2D`) and show that (`RESOURCE_FLUSH`). Nothing is
//! copied by the kernel.
//!
//! Commands go through the control queue (queue 0): a descriptor the
//! device reads the command from (and, for a backing or a command
//! stream, one for each page of it after it) and one it writes its
//! answer into, taken from the queue's free descriptors. Most commands
//! are sent one at a time and waited for: the driver looks at the used
//! ring until their answer is there, so such a command can be sent at
//! boot and from any thread. A command stream of the 3D side is not
//! waited for: it is sent with a fence (`FLAG_FENCE`), which the host
//! answers only once the work it asks for is done, and the fence
//! (`sync_file.Fence`) is signalled then. Answers that come while
//! nobody waits are found by the driver's thread, woken by the queue's
//! interrupt (MSI-X entry 1), which the device is asked for only while
//! a fenced command is out. The cursor queue is not set up: DRM has no
//! cursor planes.
//!
//! When the host changes an output (its window resized, an output
//! turned on or off), the device sets `EVENT_DISPLAY` in its
//! configuration and interrupts (MSI-X entry 0, the configuration's).
//! The driver's thread then asks the outputs again, as Linux's
//! `virtio_gpu_config_changed_work_func` does, gives DRM their new
//! modes, which sends the card's hotplug event, and clears the event.

const std = @import("std");

const apic = @import("../arch/x86_64/apic.zig");
const idt = @import("../arch/x86_64/idt.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const pat = @import("../arch/x86_64/pat.zig");
const msix = @import("msix.zig");
const pci = @import("pci.zig");
const driver = @import("driver.zig");
const pmm = @import("../kernel/pmm.zig");
const heap = @import("../kernel/heap.zig");
const thread = @import("../kernel/thread.zig");
const SpinLock = @import("../kernel/sync/spinlock.zig").SpinLock;
const drm = @import("../kernel/drm/drm.zig");
const sync_file = @import("../kernel/sync_file.zig");
const edid = @import("../kernel/drm/edid.zig");
const kms = drm.kms;
const uapi = kms.uapi;
pub const cmd = @import("virtio_gpu_cmd.zig");

const log = std.log.scoped(.virtio_gpu);

const VENDOR: u16 = 0x1AF4;
/// virtio-gpu (device type 16), modern only.
const IDS = [_]u16{0x1050};

/// What the PCI core matches this driver against.
pub const MATCH: pci.Match = .{ .ids = .{ .vendor = VENDOR, .ids = &IDS } };

/// The interrupt vector of the configuration's changes.
pub const CONFIG_VECTOR: u8 = 61;

const CAP_VENDOR: u8 = 0x09;
const CFG_COMMON: u8 = 1;
const CFG_NOTIFY: u8 = 2;
const CFG_DEVICE: u8 = 4;

const STATUS_ACKNOWLEDGE: u8 = 1;
const STATUS_DRIVER: u8 = 2;
const STATUS_DRIVER_OK: u8 = 4;
const STATUS_FEATURES_OK: u8 = 8;
const STATUS_FAILED: u8 = 128;

const F_VERSION_1: u6 = 32;

const C_DEVICE_FEATURE_SELECT = 0;
const C_DEVICE_FEATURE = 4;
const C_DRIVER_FEATURE_SELECT = 8;
const C_DRIVER_FEATURE = 12;
const C_CONFIG_MSIX = 16;
const C_DEVICE_STATUS = 20;
const C_QUEUE_SELECT = 22;
const C_QUEUE_SIZE = 24;
const C_QUEUE_MSIX = 26;
const C_QUEUE_ENABLE = 28;
const C_QUEUE_NOTIFY_OFF = 30;
const C_QUEUE_DESC = 32;
const C_QUEUE_DRIVER = 40;
const C_QUEUE_DEVICE = 48;

// The device's configuration (`cmd.Config`).
const CFG_EVENTS_READ = 0;
const CFG_EVENTS_CLEAR = 4;
const CFG_NUM_SCANOUTS = 8;
const CFG_NUM_CAPSETS = 12;

const DESC_F_NEXT: u16 = 1;
const DESC_F_WRITE: u16 = 2;
/// The avail ring's flag that asks the device for no interrupt.
const AVAIL_F_NO_INTERRUPT: u16 = 1;
/// Entries of the control queue (the descriptors fill a page; the avail
/// ring and, from 1 KiB on, the used ring share another): a command
/// takes two, and a backing's entries or a command stream one more for
/// each page of them.
const QUEUE_LEN = 256;
/// Where the used ring begins in its page.
const USED_AT = 1024;
/// The most pages of entries one backing is sent with: 32256 runs of
/// pages, more than a picture of 8192 by 8192 has unless its memory is
/// scattered page by page.
const MAX_ENTRY_PAGES = 126;
const ENTRIES_PER_PAGE = 4096 / @sizeOf(cmd.MemEntry);
/// Where a fenced command's answer is written, in its own page.
const FENCED_RESP_AT = 2048;

const Desc = extern struct { addr: u64, len: u32, flags: u16, next: u16 };
const UsedElem = extern struct { id: u32, len: u32 };

var common: [*]volatile u8 = undefined;
var device_cfg: [*]volatile u8 = undefined;

/// The control queue.
var q_size: u16 = 0;
var q_desc: [*]volatile Desc = undefined;
var q_avail_flags: *volatile u16 = undefined;
var q_avail_idx: *volatile u16 = undefined;
var q_avail_ring: [*]volatile u16 = undefined;
var q_used_idx: *volatile u16 = undefined;
var q_used_ring: [*]volatile UsedElem = undefined;
var q_notify: *volatile u16 = undefined;
var q_seen: u16 = 0;
/// The descriptors no command holds, a stack.
var free_ids: [QUEUE_LEN]u16 = undefined;
var n_free: u16 = 0;
/// One page for a command waited for, one for its answer.
var cmd_page: u64 = 0;
var resp_page: u64 = 0;
/// The head descriptor of the command waited for, and whether its answer
/// is there.
var sync_head: u16 = 0;
var sync_done = false;
/// The fenced commands out, by their head descriptor: their fences
/// (held) and the pages that are theirs (their command page first), let
/// go of when the answer comes.
const Fenced = struct { fence: ?*sync_file.Fence = null, pages: []u64 = &.{} };
var fenced: [QUEUE_LEN]Fenced = @splat(.{});
var n_fenced: u32 = 0;
/// Fenced commands answered and not yet finished (`finishAnswered`).
var answered: [QUEUE_LEN]Fenced = undefined;
var n_answered: usize = 0;
/// The fences' numbers, one timeline for the device's commands.
var next_fence_id: u64 = 1;
/// The queue, its descriptors and everything above.
var q_lock: SpinLock = .{};

var n_scanouts: u8 = 0;
var has_edid = false;
/// Whether the device runs 3D commands (virgl), and contexts of a chosen
/// capability set.
var has_virgl = false;
var has_context_init = false;
/// Whether it makes blob resources, and where the host-visible region
/// is that it shows the host's memory of mapped ones in (`has_host_visible`).
var has_blob = false;
var has_host_visible = false;
var host_visible_phys: u64 = 0;

/// The number the next resource is given (under DRM's lock, which every
/// resource is made under).
var next_resource: u32 = 1;

var config_thread: ?*thread.Thread = null;
var config_pending: std.atomic.Value(bool) = .init(false);
/// The queue's interrupt came: answers to look for.
var queue_pending: std.atomic.Value(bool) = .init(false);

/// Commands the device refused, and configuration changes (tests).
pub var errors: u64 = 0;
pub var config_changes: u64 = 0;
/// Resources there are now, and made since boot (tests).
pub var resources: u64 = 0;
pub var resources_made: u64 = 0;
/// Contexts of the host's renderer there are now (tests).
pub var contexts: u64 = 0;
/// Command streams sent with a fence (tests).
pub var submitted: u64 = 0;

fn rd8(base: [*]volatile u8, off: usize) u8 {
    return base[off];
}
fn rd16(base: [*]volatile u8, off: usize) u16 {
    return @as(*volatile u16, @ptrCast(@alignCast(base + off))).*;
}
fn rd32(base: [*]volatile u8, off: usize) u32 {
    return @as(*volatile u32, @ptrCast(@alignCast(base + off))).*;
}
fn wr8(base: [*]volatile u8, off: usize, v: u8) void {
    base[off] = v;
}
fn wr16(base: [*]volatile u8, off: usize, v: u16) void {
    @as(*volatile u16, @ptrCast(@alignCast(base + off))).* = v;
}
fn wr32(base: [*]volatile u8, off: usize, v: u32) void {
    @as(*volatile u32, @ptrCast(@alignCast(base + off))).* = v;
}
fn wr64(base: [*]volatile u8, off: usize, v: u64) void {
    wr32(base, off, @truncate(v));
    wr32(base, off + 4, @truncate(v >> 32));
}

/// Map the structure a vendor capability of type `kind` points at.
fn mapCap(d: pci.Device, kind: u8, extra: ?*u32) ?usize {
    var at: u8 = 0;
    while (pci.findCap(d, CAP_VENDOR, at)) |cap| : (at = cap) {
        if (pci.read8(d, cap + 3) != kind) continue;
        const bar_index = pci.read8(d, cap + 4);
        const offset = pci.read32(d, cap + 8);
        const length = pci.read32(d, cap + 12);
        if (extra) |e| e.* = pci.read32(d, cap + 16);
        return vmm.mapMmio(pci.bar(d, bar_index) + offset, @max(length, 4));
    }
    return null;
}

fn fail(why: []const u8) void {
    log.warn("cannot use the device: {s}", .{why});
    wr8(common, C_DEVICE_STATUS, STATUS_FAILED);
}

const virgl_ops: drm.Virgl = .{
    .context_init = &has_context_init,
    .capsets = capsetList,
    .getCapset = getCapset,
    .ctxCreate = ctxCreate,
    .ctxDestroy = ctxDestroy,
    .ctxAttach = ctxAttach,
    .create3d = create3d,
    .transfer3d = transfer3d,
    .submit = submit,
    .maxSubmitPages = maxSubmitPages,
    .resource_blob = &has_blob,
    .host_visible = &has_host_visible,
    .createBlob = createBlob,
    .mapBlob = mapBlob,
    .destroyBlob = destroyBlob,
    .dropMapped = dropMapped,
};

const ops: drm.VirtioOps = .{
    .create = create,
    .destroy = destroy,
    .scanout = setScanout,
    .transfer = transfer,
    .flush = flush,
};

/// What the PCI core calls for a virtio-gpu: bring it up, ask what its
/// outputs are, and make it DRM's device. Only the first is used.
pub fn probe(api: *const driver.Api, d: pci.Device, boot: pci.Boot) void {
    _ = api;
    _ = boot;
    if (n_scanouts != 0) return log.warn("a second virtio-gpu is left out", .{});
    pci.enableBusMaster(d);
    common = @ptrFromInt(mapCap(d, CFG_COMMON, null) orelse return log.warn("no common configuration", .{}));
    device_cfg = @ptrFromInt(mapCap(d, CFG_DEVICE, null) orelse return fail("no device configuration"));
    var multiplier: u32 = 0;
    const notify_base = mapCap(d, CFG_NOTIFY, &multiplier) orelse return fail("no notification area");

    // Reset, then say who we are: version 1, and EDIDs if there are.
    wr8(common, C_DEVICE_STATUS, 0);
    while (rd8(common, C_DEVICE_STATUS) != 0) std.atomic.spinLoopHint();
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE);
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER);
    wr32(common, C_DEVICE_FEATURE_SELECT, 0);
    const low = rd32(common, C_DEVICE_FEATURE);
    wr32(common, C_DEVICE_FEATURE_SELECT, 1);
    if (rd32(common, C_DEVICE_FEATURE) & (1 << (F_VERSION_1 - 32)) == 0) return fail("no virtio 1.0");
    has_edid = low & (1 << cmd.F_EDID) != 0;
    has_virgl = low & (1 << cmd.F_VIRGL) != 0;
    has_context_init = has_virgl and low & (1 << cmd.F_CONTEXT_INIT) != 0;
    has_blob = has_virgl and low & (1 << cmd.F_RESOURCE_BLOB) != 0;
    var wanted: u32 = 0;
    if (has_edid) wanted |= 1 << cmd.F_EDID;
    if (has_virgl) wanted |= 1 << cmd.F_VIRGL;
    if (has_context_init) wanted |= 1 << cmd.F_CONTEXT_INIT;
    if (has_blob) wanted |= 1 << cmd.F_RESOURCE_BLOB;
    wr32(common, C_DRIVER_FEATURE_SELECT, 0);
    wr32(common, C_DRIVER_FEATURE, wanted);
    wr32(common, C_DRIVER_FEATURE_SELECT, 1);
    wr32(common, C_DRIVER_FEATURE, 1 << (F_VERSION_1 - 32));
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK);
    if (rd8(common, C_DEVICE_STATUS) & STATUS_FEATURES_OK == 0) return fail("features refused");

    const scanouts = rd32(device_cfg, CFG_NUM_SCANOUTS);
    if (scanouts == 0) return fail("no outputs");
    const n: u8 = @intCast(@min(scanouts, kms.MAX_HEADS));

    // The control queue: descriptors in one page, the rings in another.
    wr16(common, C_QUEUE_SELECT, cmd.CONTROLQ);
    const offered = rd16(common, C_QUEUE_SIZE);
    if (offered == 0) return fail("no control queue");
    q_size = @min(offered, QUEUE_LEN);
    wr16(common, C_QUEUE_SIZE, q_size);
    const desc_page = pmm.allocZeroed() orelse return fail("no memory");
    const rings_page = pmm.allocZeroed() orelse return fail("no memory");
    cmd_page = pmm.allocZeroed() orelse return fail("no memory");
    resp_page = pmm.allocZeroed() orelse return fail("no memory");
    const rings: [*]u8 = pmm.physToVirt(rings_page);
    q_desc = @ptrCast(@alignCast(pmm.physToVirt(desc_page)));
    q_avail_flags = @ptrCast(@alignCast(rings));
    q_avail_idx = @ptrCast(@alignCast(rings + 2));
    q_avail_ring = @ptrCast(@alignCast(rings + 4));
    q_used_idx = @ptrCast(@alignCast(rings + USED_AT + 2));
    q_used_ring = @ptrCast(@alignCast(rings + USED_AT + 4));
    q_notify = @ptrFromInt(notify_base + @as(usize, rd16(common, C_QUEUE_NOTIFY_OFF)) * multiplier);
    wr64(common, C_QUEUE_DESC, desc_page);
    wr64(common, C_QUEUE_DRIVER, rings_page);
    wr64(common, C_QUEUE_DEVICE, rings_page + USED_AT);
    for (0..q_size) |i| free_ids[i] = @intCast(q_size - 1 - i);
    n_free = q_size;
    // Its answers are looked for; the interrupt is asked for only while
    // a fenced command is out.
    q_avail_flags.* = AVAIL_F_NO_INTERRUPT;
    const table = msix.find(d) orelse return fail("no MSI-X");
    const queue_vector = idt.claimVector(onQueueInterrupt);
    if (queue_vector) |v| msix.route(table, 1, v, apic.id());
    wr16(common, C_QUEUE_MSIX, if (queue_vector != null) 1 else 0xFFFF);
    if (queue_vector == null or rd16(common, C_QUEUE_MSIX) != 1) log.warn("no interrupt for the queue: fences are signalled only as other commands are answered", .{});
    wr16(common, C_QUEUE_ENABLE, 1);

    // The configuration's interrupt: the outputs changed.
    idt.register(CONFIG_VECTOR, onConfigInterrupt);
    msix.route(table, 0, CONFIG_VECTOR, apic.id());
    msix.enable(table);
    wr16(common, C_CONFIG_MSIX, 0);
    if (rd16(common, C_CONFIG_MSIX) != 0) log.warn("no interrupt for the outputs' changes", .{});
    wr8(common, C_DEVICE_STATUS, STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK);
    n_scanouts = n;

    const ids: kms.PciIds = .{
        .vendor = pci.read16(d, 0x00),
        .device = pci.read16(d, 0x02),
        .revision = pci.read8(d, 0x08),
        .class = @truncate(pci.read32(d, 0x08) >> 8),
        .subsystem_vendor = pci.read16(d, 0x2C),
        .subsystem_device = pci.read16(d, 0x2E),
    };
    if (!drm.useVirtioGpu(&ops, n, d.bus, d.dev, d.func, ids, 0, has_virgl)) return fail("no room for the card in /sys");
    // Events seen before now are in what is asked now.
    wr32(device_cfg, CFG_EVENTS_CLEAR, cmd.EVENT_DISPLAY);
    askOutputs(false);
    config_thread = thread.spawn(configWorker, null) catch blk: {
        log.warn("no thread for the outputs' changes", .{});
        break :blk null;
    };
    if (has_blob) findHostVisible(d);
    if (has_virgl) {
        askCapsets(rd32(device_cfg, CFG_NUM_CAPSETS));
        drm.useVirgl(&virgl_ops);
    }
    log.info("{d} output(s), EDID {s}, 3D {s}", .{ n, if (has_edid) "yes" else "no", if (has_virgl) "yes" else "no" });
    if (has_blob) log.info("blob resources, host-visible region of {d} MiB", .{space.size >> 20});
    if (has_virgl) for (capsetList()) |c| log.info("capability set {d}, version {d}, {d} bytes", .{ c.id, c.max_version, c.max_size });
}

/// Put a command on the queue: `len` bytes at `cmd_addr`, then
/// `more_len` bytes in the pages at `more`, then room for an answer of
/// `resp_len` bytes at `resp_addr`. Its head descriptor, or null if the
/// queue has too few free descriptors now. Under `q_lock`.
fn put(cmd_addr: u64, len: usize, more: []const u64, more_len: usize, resp_addr: u64, resp_len: usize) ?u16 {
    if (n_free < more.len + 2) return null;
    const head = takeDesc();
    var d = head;
    q_desc[d] = .{ .addr = cmd_addr, .len = @intCast(len), .flags = DESC_F_NEXT, .next = 0 };
    var left = more_len;
    for (more) |page| {
        const n = @min(left, 4096);
        const next = takeDesc();
        q_desc[d].next = next;
        d = next;
        q_desc[d] = .{ .addr = page, .len = @intCast(n), .flags = DESC_F_NEXT, .next = 0 };
        left -= n;
    }
    const last = takeDesc();
    q_desc[d].next = last;
    q_desc[last] = .{ .addr = resp_addr, .len = @intCast(resp_len), .flags = DESC_F_WRITE, .next = 0 };
    const at = q_avail_idx.*;
    q_avail_ring[at % q_size] = head;
    asm volatile ("" ::: .{ .memory = true });
    q_avail_idx.* = at +% 1;
    asm volatile ("mfence" ::: .{ .memory = true });
    q_notify.* = cmd.CONTROLQ;
    return head;
}

fn takeDesc() u16 {
    n_free -= 1;
    return free_ids[n_free];
}

/// The chain of descriptors from `head` free again.
fn freeChain(head: u16) void {
    var d = head;
    while (true) {
        const flags = q_desc[d].flags;
        const next = q_desc[d].next;
        free_ids[n_free] = d;
        n_free += 1;
        if (flags & DESC_F_NEXT == 0) break;
        d = next;
    }
}

/// Take in the answers the device has given since the last look: the
/// command waited for done, each fenced command moved to `answered`.
/// Under `q_lock`.
fn reap() void {
    while (q_used_idx.* != q_seen) {
        asm volatile ("" ::: .{ .memory = true });
        const head: u16 = @intCast(q_used_ring[q_seen % q_size].id);
        q_seen +%= 1;
        freeChain(head);
        if (fenced[head].pages.len != 0) {
            answered[n_answered] = fenced[head];
            n_answered += 1;
            fenced[head] = .{};
            n_fenced -= 1;
            if (n_fenced == 0) q_avail_flags.* = AVAIL_F_NO_INTERRUPT;
        } else if (head == sync_head) sync_done = true;
    }
}

/// Wait until `n` descriptors are free: fenced commands still out hold
/// the rest until the host is done with them. Whether they came within
/// the time a live device takes. Under `q_lock`.
fn waitForRoom(n: usize) bool {
    var spins: u64 = 0;
    while (n_free < n) : (spins += 1) {
        reap();
        if (spins > 2_000_000_000) return false;
        std.atomic.spinLoopHint();
    }
    return true;
}

/// Let go of `q_lock` (`held`), then finish the fenced commands answered
/// meanwhile: their fences signalled, their pages let go of.
fn unlock(held: SpinLock.Held) void {
    q_lock.release(held);
    finishAnswered();
}

/// The fenced commands answered: each one's answer looked at, its fence
/// signalled and its pages freed. With `q_lock` not held.
fn finishAnswered() void {
    while (true) {
        var batch: [16]Fenced = undefined;
        const n = blk: {
            const held = q_lock.acquire();
            defer q_lock.release(held);
            const n = @min(n_answered, batch.len);
            @memcpy(batch[0..n], answered[n_answered - n .. n_answered]);
            n_answered -= n;
            break :blk n;
        };
        if (n == 0) return;
        for (batch[0..n]) |a| {
            const page: [*]u8 = pmm.physToVirt(a.pages[0]);
            const resp: *const cmd.Header = @ptrCast(@alignCast(page + FENCED_RESP_AT));
            if (resp.type >= cmd.RESP.ERR_FIRST) {
                errors += 1;
                const sent: *const cmd.Header = @ptrCast(@alignCast(page));
                log.warn("command 0x{x} refused: 0x{x}", .{ sent.type, resp.type });
            }
            if (a.fence) |f| {
                sync_file.signal(f);
                sync_file.release(f);
            }
            for (a.pages) |p| pmm.free(p);
            heap.allocator.free(a.pages);
        }
    }
}

/// Send the command of `len` bytes in the command page, followed by
/// `more_len` bytes in the pages at `more` (a backing's entries), and
/// wait for the answer of up to `resp_len` bytes in the answer page. Its
/// type, or 0 if none came. Under `q_lock`.
fn sendWith(len: usize, more: []const u64, more_len: usize, resp_len: usize) u32 {
    const resp: *volatile cmd.Header = @ptrCast(@alignCast(pmm.physToVirt(resp_page)));
    resp.type = 0;
    if (!waitForRoom(more.len + 2)) {
        log.err("the device did not give its queue back", .{});
        return 0;
    }
    sync_done = false;
    sync_head = put(cmd_page, len, more, more_len, resp_page, resp_len).?;
    // The host answers from its own thread: a few microseconds, or
    // milliseconds for a large transfer. Two seconds is a dead device.
    var spins: u64 = 0;
    while (true) : (spins += 1) {
        reap();
        if (sync_done) break;
        if (spins > 500_000_000) {
            log.err("the device did not answer", .{});
            return 0;
        }
        std.atomic.spinLoopHint();
    }
    asm volatile ("" ::: .{ .memory = true });
    const t = resp.type;
    if (t >= cmd.RESP.ERR_FIRST) {
        errors += 1;
        const sent: *const cmd.Header = @ptrCast(@alignCast(pmm.physToVirt(cmd_page)));
        log.warn("command 0x{x} refused: 0x{x}", .{ sent.type, t });
    }
    return t;
}

fn send(len: usize, resp_len: usize) u32 {
    return sendWith(len, &.{}, 0, resp_len);
}

/// Send `c` (a command structure) and wait for an answer with no data.
/// Whether it was OK.
fn simple(c: anytype) bool {
    const held = q_lock.acquire();
    defer unlock(held);
    const page: [*]u8 = pmm.physToVirt(cmd_page);
    const bytes = std.mem.asBytes(&c);
    @memcpy(page[0..bytes.len], bytes);
    return send(bytes.len, @sizeOf(cmd.Header)) == cmd.RESP.OK_NODATA;
}

/// The pages a backing's entries are written in while it is sent: here,
/// not on the stack (`create` is called under DRM's lock, one at a time).
var entry_pages: [MAX_ENTRY_PAGES]u64 = undefined;

/// DRM's `create`: a resource of `width` by `height` (`XRGB8888`, rows
/// of `width` pixels) whose memory is the pages at `pages`, as Linux's
/// `virtio_gpu_object_create` makes one for a dumb buffer. Its number,
/// or 0 if it could not be made.
fn create(width: u32, height: u32, pages: []const u64) u32 {
    const id = next_resource;
    next_resource += 1;
    if (!simple(cmd.ResourceCreate2d{ .resource_id = id, .format = cmd.FORMAT_B8G8R8X8_UNORM, .width = width, .height = height })) return 0;
    if (!attachBacking(id, pages)) {
        _ = simple(cmd.ResourceUnref{ .resource_id = id });
        return 0;
    }
    _ = @atomicRmw(u64, &resources, .Add, 1, .monotonic);
    resources_made += 1;
    return id;
}

/// The pages at `pages` resource `id`'s memory (`ATTACH_BACKING`), given
/// as the runs of pages that follow each other. Whether the device took
/// them.
fn attachBacking(id: u32, pages: []const u64) bool {
    const c: cmd.AttachBacking = .{ .resource_id = id, .nr_entries = @intCast(cmd.countRuns(pages)) };
    return withEntries(std.mem.asBytes(&c), pages);
}

/// Send the command `head`, the entries of the backing of the pages at
/// `pages` after it (as the runs of pages that follow each other; its
/// `nr_entries` is theirs), and wait for its answer. Whether it was OK.
fn withEntries(head: []const u8, pages: []const u64) bool {
    const n_entries = cmd.countRuns(pages);
    const n_pages = std.math.divCeil(usize, n_entries, ENTRIES_PER_PAGE) catch unreachable;
    if (n_pages > @min(MAX_ENTRY_PAGES, q_size - 2)) {
        log.warn("a buffer in {d} pieces is more than a backing is sent with", .{n_entries});
        return false;
    }
    for (0..n_pages) |i| {
        entry_pages[i] = pmm.alloc() orelse {
            for (entry_pages[0..i]) |p| pmm.free(p);
            return false;
        };
    }
    defer for (entry_pages[0..n_pages]) |p| pmm.free(p);
    var next: usize = 0;
    for (entry_pages[0..n_pages]) |p| {
        const room: [*]cmd.MemEntry = @ptrCast(@alignCast(pmm.physToVirt(p)));
        next = cmd.runs(pages, next, room[0..ENTRIES_PER_PAGE]).next;
    }
    const held = q_lock.acquire();
    defer unlock(held);
    const page: [*]u8 = pmm.physToVirt(cmd_page);
    @memcpy(page[0..head.len], head);
    const t = sendWith(head.len, entry_pages[0..n_pages], n_entries * @sizeOf(cmd.MemEntry), @sizeOf(cmd.Header));
    return t == cmd.RESP.OK_NODATA;
}

/// DRM's `destroy`: resource `id` gone, its memory the kernel's alone
/// again (`DETACH_BACKING`, then `RESOURCE_UNREF`, as Linux's
/// `virtio_gpu_cleanup_object`). On no output by then.
fn destroy(id: u32) void {
    _ = simple(cmd.DetachBacking{ .resource_id = id });
    _ = simple(cmd.ResourceUnref{ .resource_id = id });
    _ = @atomicRmw(u64, &resources, .Sub, 1, .monotonic);
}

/// DRM's `scanout`: output `head` to show the rectangle `r` of resource
/// `id`, or nothing for 0.
fn setScanout(head: u8, id: u32, r: drm.Rect) void {
    const rect: cmd.Rect = if (id == 0) .{} else .{ .x = r.x, .y = r.y, .width = r.width, .height = r.height };
    _ = simple(cmd.SetScanout{ .r = rect, .scanout_id = head, .resource_id = id });
}

/// DRM's `transfer`: the rectangle `r` of resource `id`, whose rows are
/// `stride` bytes, from its memory to the host's picture.
fn transfer(id: u32, r: drm.Rect, stride: u32) void {
    const rect: cmd.Rect = .{ .x = r.x, .y = r.y, .width = r.width, .height = r.height };
    _ = simple(cmd.TransferToHost2d{ .r = rect, .offset = @as(u64, r.y) * stride + @as(u64, r.x) * 4, .resource_id = id });
}

/// DRM's `flush`: the rectangle `r` of resource `id` shown again on
/// every output that shows it.
fn flush(id: u32, r: drm.Rect) void {
    _ = simple(cmd.ResourceFlush{ .r = .{ .x = r.x, .y = r.y, .width = r.width, .height = r.height }, .resource_id = id });
}

/// What the outputs are, from the device, made into DRM's: each
/// enabled one connected, its modes its EDID's (or, with none, those of
/// any size up to the most, the host's size preferred), as Linux's
/// virtio-gpu lists them. `announce`: a change, which DRM tells programs
/// of.
fn askOutputs(announce: bool) void {
    var info: [cmd.MAX_SCANOUTS]cmd.Output = undefined;
    {
        const held = q_lock.acquire();
        defer unlock(held);
        const page: [*]u8 = pmm.physToVirt(cmd_page);
        const c: cmd.Header = .{ .type = cmd.CMD.GET_DISPLAY_INFO };
        @memcpy(page[0..@sizeOf(cmd.Header)], std.mem.asBytes(&c));
        _ = send(@sizeOf(cmd.Header), @sizeOf(cmd.RespDisplayInfo));
        const resp: *const cmd.RespDisplayInfo = @ptrCast(@alignCast(pmm.physToVirt(resp_page)));
        cmd.displayInfo(resp, n_scanouts, &info) orelse {
            log.warn("no display info", .{});
            return;
        };
    }
    var list: [kms.MAX_HEADS]drm.Output = @splat(.{});
    for (list[0..n_scanouts], info[0..n_scanouts], 0..) |*o, in, h| {
        o.connected = in.enabled;
        o.width = in.width;
        o.height = in.height;
        if (has_edid) o.edid = getEdid(@intCast(h));
        o.modes = modesOf(o);
    }
    drm.outputsChanged(list[0..n_scanouts], announce);
}

/// The EDID of output `scanout`, a copy of the kernel's; empty for none.
noinline fn getEdid(scanout: u32) []u8 {
    const held = q_lock.acquire();
    defer unlock(held);
    const page: [*]u8 = pmm.physToVirt(cmd_page);
    const c: cmd.GetEdid = .{ .scanout = scanout };
    @memcpy(page[0..@sizeOf(cmd.GetEdid)], std.mem.asBytes(&c));
    _ = send(@sizeOf(cmd.GetEdid), @sizeOf(cmd.RespEdid));
    const resp: *const cmd.RespEdid = @ptrCast(@alignCast(pmm.physToVirt(resp_page)));
    const bytes = cmd.edidOf(resp) orelse return &.{};
    if (!edid.valid(bytes)) return &.{};
    return heap.allocator.dupe(u8, edid.trimmed(bytes)) catch &.{};
}

/// The most modes a connector lists here.
const MAX_MODES = 64;

/// The modes of output `o` (the kernel's memory). Made in the heap's
/// memory, not on the stack: they are over 4 KiB.
noinline fn modesOf(o: *drm.Output) []uapi.ModeInfo {
    const buf = heap.allocator.alloc(uapi.ModeInfo, MAX_MODES) catch return &.{};
    defer heap.allocator.free(buf);
    var n: usize = 0;
    if (o.edid.len != 0) {
        n = edid.modes(o.edid, buf);
        const i = edid.info(o.edid);
        o.mm_width = i.mm_width;
        o.mm_height = i.mm_height;
    }
    if (n == 0) {
        n = edid.modesWithout(kms.ANY_MAX, kms.ANY_MAX, o.width, o.height, buf);
    }
    return heap.allocator.dupe(uapi.ModeInfo, buf[0..n]) catch &.{};
}

fn onConfigInterrupt(_: *idt.Frame) void {
    config_pending.store(true, .release);
    if (config_thread) |t| thread.wake(t);
}

fn onQueueInterrupt(_: *idt.Frame) void {
    queue_pending.store(true, .release);
    if (config_thread) |t| thread.wake(t);
}

/// The driver's thread: when the configuration says the outputs changed,
/// asks them again (`askOutputs`) and clears the event; when the queue
/// interrupts, takes in the answers to fenced commands and signals their
/// fences.
fn configWorker() void {
    _ = cpu.saveAndDisableInterrupts(); // `block` wants them off
    while (true) {
        while (!config_pending.load(.acquire) and !queue_pending.load(.acquire) and !unmap_pending.load(.acquire)) thread.block();
        cpu.restoreInterrupts(1 << 9);
        if (queue_pending.swap(false, .acq_rel)) {
            const held = q_lock.acquire();
            reap();
            unlock(held);
        }
        if (unmap_pending.swap(false, .acq_rel)) unmapDropped();
        if (config_pending.swap(false, .acq_rel)) {
            const events = rd32(device_cfg, CFG_EVENTS_READ);
            if (events & cmd.EVENT_DISPLAY != 0) {
                config_changes += 1;
                // Cleared first: a change while they are asked comes again.
                wr32(device_cfg, CFG_EVENTS_CLEAR, cmd.EVENT_DISPLAY);
                askOutputs(true);
            }
        }
        _ = cpu.saveAndDisableInterrupts();
    }
}

/// Whether a virtio-gpu is DRM's device (tests).
pub fn isPresent() bool {
    return n_scanouts != 0;
}
// The 3D side.

/// A capability set the device has: its number, its newest version, and
/// how large its data is.
pub const Capset = drm.Capset;

var capsets: [cmd.MAX_CAPSETS]Capset = undefined;
var n_capsets: usize = 0;

/// What the device has of the 3D side, asked at boot (`probe`).
fn askCapsets(count: u32) void {
    for (0..@min(count, cmd.MAX_CAPSETS)) |i| {
        const held = q_lock.acquire();
        defer unlock(held);
        const page: [*]u8 = pmm.physToVirt(cmd_page);
        const c: cmd.GetCapsetInfo = .{ .capset_index = @intCast(i) };
        @memcpy(page[0..@sizeOf(cmd.GetCapsetInfo)], std.mem.asBytes(&c));
        if (send(@sizeOf(cmd.GetCapsetInfo), @sizeOf(cmd.RespCapsetInfo)) != cmd.RESP3D.OK_CAPSET_INFO) continue;
        const resp: *const cmd.RespCapsetInfo = @ptrCast(@alignCast(pmm.physToVirt(resp_page)));
        // Of more than a page, there is no room for the answer.
        if (resp.capset_max_size == 0 or resp.capset_max_size > 4096 - @sizeOf(cmd.Header)) continue;
        capsets[n_capsets] = .{ .id = resp.capset_id, .max_version = resp.capset_max_version, .max_size = resp.capset_max_size };
        n_capsets += 1;
    }
}

fn capsetList() []const Capset {
    return capsets[0..n_capsets];
}

/// DRM's `getCapset`: the data of capability set `id` at `version` into
/// `out` (as much as fits). Whether the device gave it.
fn getCapset(id: u32, version: u32, out: []u8) bool {
    const held = q_lock.acquire();
    defer unlock(held);
    const size = for (capsetList()) |c| {
        if (c.id == id) break c.max_size;
    } else return false;
    const page: [*]u8 = pmm.physToVirt(cmd_page);
    const c: cmd.GetCapset = .{ .capset_id = id, .capset_version = version };
    @memcpy(page[0..@sizeOf(cmd.GetCapset)], std.mem.asBytes(&c));
    if (send(@sizeOf(cmd.GetCapset), @sizeOf(cmd.Header) + size) != cmd.RESP3D.OK_CAPSET) return false;
    const resp: [*]const u8 = pmm.physToVirt(resp_page);
    const n = @min(out.len, size);
    @memcpy(out[0..n], resp[@sizeOf(cmd.Header)..][0..n]);
    return true;
}

/// DRM's `ctxCreate`: context `ctx` of the host's renderer, of capability
/// set `capset` (0: virgl's), named `name` for the host's logs.
fn ctxCreate(ctx: u32, capset: u32, name: []const u8) bool {
    var c: cmd.CtxCreate = .{ .hdr = .{ .type = cmd.CMD3D.CTX_CREATE, .ctx_id = ctx }, .context_init = capset };
    const n = @min(name.len, c.debug_name.len);
    @memcpy(c.debug_name[0..n], name[0..n]);
    c.nlen = @intCast(n);
    if (!simple(c)) return false;
    contexts += 1;
    return true;
}

fn ctxDestroy(ctx: u32) void {
    _ = simple(cmd.CtxDestroy{ .hdr = .{ .type = cmd.CMD3D.CTX_DESTROY, .ctx_id = ctx } });
    contexts -= 1;
}

/// DRM's `ctxAttach`: resource `id` one context `ctx` may name (attach),
/// or may no longer.
fn ctxAttach(ctx: u32, id: u32, attach: bool) void {
    const t = if (attach) cmd.CMD3D.CTX_ATTACH_RESOURCE else cmd.CMD3D.CTX_DETACH_RESOURCE;
    _ = simple(cmd.CtxResource{ .hdr = .{ .type = t, .ctx_id = ctx }, .resource_id = id });
}

/// DRM's `create3d`: a 3D resource as `p` says, its memory the pages at
/// `pages` (attached as a 2D one's is). Its number, or 0.
fn create3d(p: drm.Resource3d, pages: []const u64) u32 {
    const id = next_resource;
    next_resource += 1;
    if (!simple(cmd.ResourceCreate3d{
        .resource_id = id,
        .target = p.target,
        .format = p.format,
        .bind = p.bind,
        .width = p.width,
        .height = p.height,
        .depth = p.depth,
        .array_size = p.array_size,
        .last_level = p.last_level,
        .nr_samples = p.nr_samples,
        .flags = p.flags,
    })) return 0;
    if (!attachBacking(id, pages)) {
        _ = simple(cmd.ResourceUnref{ .resource_id = id });
        return 0;
    }
    _ = @atomicRmw(u64, &resources, .Add, 1, .monotonic);
    resources_made += 1;
    return id;
}

/// DRM's `transfer3d`: a box of resource `id` between its memory and the
/// host's, for context `ctx`. Whether the device took it.
fn transfer3d(ctx: u32, to_host: bool, id: u32, t: drm.Transfer3d) bool {
    const kind = if (to_host) cmd.CMD3D.TRANSFER_TO_HOST_3D else cmd.CMD3D.TRANSFER_FROM_HOST_3D;
    return simple(cmd.TransferHost3d{
        .hdr = .{ .type = kind, .ctx_id = ctx },
        .box = .{ .x = t.x, .y = t.y, .z = t.z, .w = t.w, .h = t.h, .d = t.d },
        .offset = t.offset,
        .resource_id = id,
        .level = t.level,
        .stride = t.stride,
        .layer_stride = t.layer_stride,
    });
}

/// DRM's `submit`: the command stream of `size` bytes in the pages at
/// `pages` to context `ctx`, on its ring `ring` (null: on the device's
/// one timeline), with `fence` signalled once the host has done what it
/// asks. Not waited for: the pages are the driver's from here on (not
/// the list of them), freed with the answer. Whether it was sent (if
/// not, the pages are still the caller's). The host's renderer says
/// nothing of the commands in it: one it refuses counts against the
/// context, on the host.
fn submit(ctx: u32, ring: ?u8, pages: []const u64, size: u32, fence: *sync_file.Fence) bool {
    if (pages.len > maxSubmitPages()) return false;
    const page = pmm.allocZeroed() orelse return false;
    const all = heap.allocator.alloc(u64, pages.len + 1) catch {
        pmm.free(page);
        return false;
    };
    all[0] = page;
    @memcpy(all[1..], pages);
    var c: cmd.CmdSubmit = .{ .hdr = .{ .type = cmd.CMD3D.SUBMIT_3D, .flags = cmd.FLAG_FENCE, .ctx_id = ctx }, .size = size };
    if (ring) |r| {
        c.hdr.flags |= cmd.FLAG_INFO_RING_IDX;
        c.hdr.ring_idx = r;
    }
    const held = q_lock.acquire();
    defer unlock(held);
    if (!waitForRoom(pages.len + 2)) {
        log.err("the device did not give its queue back", .{});
        pmm.free(page);
        heap.allocator.free(all);
        return false;
    }
    c.hdr.fence_id = next_fence_id;
    next_fence_id += 1;
    @memcpy(pmm.physToVirt(page)[0..@sizeOf(cmd.CmdSubmit)], std.mem.asBytes(&c));
    // The answer interrupts from now on, until no fenced command is out.
    q_avail_flags.* = 0;
    asm volatile ("mfence" ::: .{ .memory = true });
    const head = put(page, @sizeOf(cmd.CmdSubmit), pages, size, page + FENCED_RESP_AT, @sizeOf(cmd.Header)).?;
    sync_file.retain(fence);
    fenced[head] = .{ .fence = fence, .pages = all };
    n_fenced += 1;
    submitted += 1;
    return true;
}

/// The most pages of commands one submission is sent with: half the
/// queue, so that a stream the host is still working on leaves room for
/// other commands.
pub fn maxSubmitPages() usize {
    return q_size / 2 - 2;
}

/// Whether the device has a 3D side (tests).
pub fn has3d() bool {
    return has_virgl;
}

// Blob resources, and the host's memory shown in the host-visible region.

/// The places of the host-visible region given to mapped blobs, and the
/// lock over them (taken in any context: a place is given back from the
/// driver's thread).
var space: cmd.Space = .{};
var space_lock: SpinLock = .{};

/// The mapped blobs nothing holds any more, to be unmapped by the
/// driver's thread, and the lock over the list (taken with any lock
/// held, as `dropMapped` is called).
var to_unmap: ?*drm.HostMap = null;
var unmap_lock: SpinLock = .{};
var unmap_pending: std.atomic.Value(bool) = .init(false);

/// Mapped blobs there are now, and unmapped since boot (tests).
pub var mapped: u64 = 0;
pub var unmapped: u64 = 0;

/// The device's host-visible region (`VIRTIO_GPU_SHM_ID_HOST_VISIBLE`),
/// where a vendor capability of shared memory (virtio 1.2, 4.1.4.7)
/// says it is: in a BAR, at an offset and of a size of 64 bits each.
fn findHostVisible(d: pci.Device) void {
    var at: u8 = 0;
    while (pci.findCap(d, CAP_VENDOR, at)) |c| : (at = c) {
        if (pci.read8(d, c + 3) != cmd.PCI_CAP_SHARED_MEMORY or pci.read8(d, c + 5) != cmd.SHM_ID_HOST_VISIBLE) continue;
        const bar_index = pci.read8(d, c + 4);
        const offset = @as(u64, pci.read32(d, c + 8)) | @as(u64, pci.read32(d, c + 16)) << 32;
        const length = @as(u64, pci.read32(d, c + 12)) | @as(u64, pci.read32(d, c + 20)) << 32;
        const base = pci.bar(d, bar_index);
        if (base == 0 or length < 4096) return log.warn("the host-visible region is not in a BAR the firmware placed", .{});
        host_visible_phys = base + offset;
        space.size = length & ~@as(u64, 4095);
        has_host_visible = true;
        return;
    }
}

/// DRM's `createBlob`: a blob resource as `b` says, in context `ctx` (0
/// for one of the guest's alone), the pages at `pages` its memory. Its
/// number, or 0.
fn createBlob(ctx: u32, b: drm.BlobParams, pages: []const u64) u32 {
    const id = next_resource;
    next_resource += 1;
    const c: cmd.ResourceCreateBlob = .{
        .hdr = .{ .type = cmd.CMD_BLOB.RESOURCE_CREATE_BLOB, .ctx_id = ctx },
        .resource_id = id,
        .blob_mem = b.mem,
        .blob_flags = b.flags,
        .nr_entries = @intCast(cmd.countRuns(pages)),
        .blob_id = b.id,
        .size = b.size,
    };
    if (!withEntries(std.mem.asBytes(&c), pages)) return 0;
    _ = @atomicRmw(u64, &resources, .Add, 1, .monotonic);
    resources_made += 1;
    return id;
}

/// DRM's `destroyBlob`: a blob that is not mapped unreferenced; the host
/// lets go of its backing with it.
fn destroyBlob(id: u32) void {
    _ = simple(cmd.ResourceUnref{ .resource_id = id });
    _ = @atomicRmw(u64, &resources, .Sub, 1, .monotonic);
}

/// DRM's `mapBlob`: blob `id`'s memory of the host's, `size` bytes, shown
/// at a place of the host-visible region that is its alone
/// (`RESOURCE_MAP_BLOB`), of the memory type the host says (Linux's
/// `virtio_gpu_vram_map` and `virtio_gpu_vram_mmap`). Null if there is
/// no place, or the host refused.
fn mapBlob(id: u32, size: u64) ?*drm.HostMap {
    const m = heap.allocator.create(drm.HostMap) catch return null;
    const offset = blk: {
        const held = space_lock.acquire();
        defer space_lock.release(held);
        break :blk space.take(heap.allocator, size);
    } orelse {
        heap.allocator.destroy(m);
        return null;
    };
    const info = blk: {
        const held = q_lock.acquire();
        defer unlock(held);
        const page: [*]u8 = pmm.physToVirt(cmd_page);
        const c: cmd.ResourceMapBlob = .{ .resource_id = id, .offset = offset };
        @memcpy(page[0..@sizeOf(cmd.ResourceMapBlob)], std.mem.asBytes(&c));
        if (send(@sizeOf(cmd.ResourceMapBlob), @sizeOf(cmd.RespMapInfo)) != cmd.RESP_OK_MAP_INFO) break :blk null;
        const resp: *const cmd.RespMapInfo = @ptrCast(@alignCast(pmm.physToVirt(resp_page)));
        break :blk resp.map_info;
    } orelse {
        giveBack(offset);
        heap.allocator.destroy(m);
        return null;
    };
    const cache: u64 = switch (info & cmd.MAP_CACHE.MASK) {
        cmd.MAP_CACHE.CACHED => 0,
        cmd.MAP_CACHE.WC => pat.writeCombining(false),
        else => vmm.PCD | vmm.PWT,
    };
    m.* = .{ .resource = id, .offset = offset, .phys = host_visible_phys + offset, .size = size, .cache = cache };
    _ = @atomicRmw(u64, &mapped, .Add, 1, .monotonic);
    return m;
}

fn giveBack(offset: u64) void {
    const held = space_lock.acquire();
    defer space_lock.release(held);
    _ = space.give(offset);
}

/// DRM's `dropMapped`: nothing holds `m` any more. Put on the list the
/// driver's thread unmaps from (`unmapDropped`): this may be called with
/// a process's address-space lock held, where no command can be waited
/// for.
fn dropMapped(m: *drm.HostMap) void {
    {
        const held = unmap_lock.acquire();
        defer unmap_lock.release(held);
        m.next = to_unmap;
        to_unmap = m;
    }
    unmap_pending.store(true, .release);
    if (config_thread) |t| thread.wake(t);
}

/// The mapped blobs nothing holds: each one's place unmapped
/// (`RESOURCE_UNMAP_BLOB`), its resource unreferenced, and only then its
/// place given back, so that no place is given to a second blob while
/// the first's memory is still shown there. In the driver's thread.
fn unmapDropped() void {
    const list = blk: {
        const held = unmap_lock.acquire();
        defer unmap_lock.release(held);
        const l = to_unmap;
        to_unmap = null;
        break :blk l;
    };
    var next = list;
    while (next) |m| {
        next = m.next;
        _ = simple(cmd.ResourceUnmapBlob{ .resource_id = m.resource });
        _ = simple(cmd.ResourceUnref{ .resource_id = m.resource });
        _ = @atomicRmw(u64, &resources, .Sub, 1, .monotonic);
        giveBack(m.offset);
        heap.allocator.destroy(m);
        _ = @atomicRmw(u64, &unmapped, .Add, 1, .monotonic);
        _ = @atomicRmw(u64, &mapped, .Sub, 1, .monotonic);
    }
}

/// Whether the device makes blob resources and has a host-visible region
/// (tests).
pub fn hasHostVisible() bool {
    return has_host_visible;
}
