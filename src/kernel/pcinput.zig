//! An input device whose driver is a process: the kernel's side of the
//! memory the two share (what is in it, and the calls, are
//! `drivers/pcidev_uapi.zig`, "An input device whose driver is the
//! process").
//!
//! The kernel keeps one `Input` for each device that can be handed out
//! and that an input driver program matches (`driver_programs.zig`).
//! What the device is, only its driver can tell: so its event device
//! (`input/evdev.zig`) is made at the first driver's attach, from the
//! description the driver gives, and kept for as long as the kernel
//! runs. A driver started again attaches to the same event device, and
//! programs that have it open go on reading it; the driver's end lets go
//! of the keys it had down (`evdev.driverGone`).
//!
//! Events: on `INPUT_KICK`, on the process's thread, each event the
//! driver put in is copied out of its slot, the slot given back, and the
//! copy given to the input layer (whose rules drop what the device did
//! not say it reports), stamped with the time of the device's first
//! interrupt since the last kick: when the event came, as Linux's
//! drivers stamp it in their interrupt handlers, and not when the
//! driver's process came to run. Under the input's own lock, so two
//! threads of the driver that kick at once take each event once and in
//! order.

const std = @import("std");

const abi = @import("abi");
const E = abi.E;
const uapi = @import("../drivers/pcidev_uapi.zig");
const driver = @import("../drivers/driver.zig");
const evdev = @import("input/evdev.zig");
const heap = @import("heap.zig");
const memfd = @import("memfd.zig");
const pmm = @import("pmm.zig");
const uaccess = @import("uaccess.zig");
const pcidev = @import("pcidev.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;

const log = std.log.scoped(.pcinput);

fn err(e: E) u64 {
    return abi.err(e);
}

/// The most input devices with drivers in processes: one per device that
/// can be handed out.
pub const MAX_INPUTS = 8;

pub const Input = struct {
    slot: *pcidev.Slot,
    /// Its event device, from the first attach on.
    dev: ?*evdev.Device = null,
    /// What the first driver said the device is: a driver started again
    /// must say the same.
    desc: driver.InputDescription = .{},
    /// An attach under way: one at a time.
    attaching: std.atomic.Value(bool) = .init(false),
    /// Under the input's lock and the slot's: the claim attached, and the
    /// page the two share.
    claim: ?*pcidev.Claim = null,
    page: u64 = 0,
    /// Under the input's lock: the events taken in so far.
    tail: u32 = 0,
    lock: SpinLock = .{ .rank = .input_rx },
    stats: Stats = .{},
};

/// What an input did, counted from boot.
pub const Stats = struct {
    /// Events taken in, `INPUT_KICK`s, counters that could not be.
    received: u64 = 0,
    kicks: u64 = 0,
    bad_counters: u64 = 0,
    /// Drivers attached, ever, and drivers that ended.
    attaches: u64 = 0,
    gone: u64 = 0,
};

var inputs: [MAX_INPUTS]Input = undefined;
var n_inputs: usize = 0;

fn count(field: *u64) void {
    _ = @atomicRmw(u64, field, .Add, 1, .monotonic);
}

/// The inputs made, for tests.
pub fn all() []Input {
    return inputs[0..n_inputs];
}

/// An input for the device of `slot`, whose event device comes with its
/// first driver. Null when none is left.
pub fn make(slot: *pcidev.Slot) ?*Input {
    if (n_inputs == MAX_INPUTS or slot.input != null) return null;
    const i = &inputs[n_inputs];
    i.* = .{ .slot = slot };
    n_inputs += 1;
    slot.input = i;
    return i;
}

/// Whether a driver is attached to `i` now.
pub fn attached(i: *Input) bool {
    return @atomicLoad(?*pcidev.Claim, &i.claim, .acquire) != null;
}

/// The input layer's description of what `src` says, its strings slices
/// of `src`'s arrays.
pub fn describe(src: *const driver.InputDescription, out: *evdev.Description) void {
    out.* = .{
        .name = std.mem.sliceTo(&src.name, 0),
        .phys = std.mem.sliceTo(&src.phys, 0),
        .uniq = std.mem.sliceTo(&src.uniq, 0),
        .id = .{ .bustype = src.bustype, .vendor = src.vendor, .product = src.product, .version = src.version },
        .caps = .{},
    };
    const c = &out.caps;
    c.ev.words = src.ev;
    c.key.words = src.key;
    c.rel.words = src.rel;
    c.abs.words = src.abs;
    c.msc.words = src.msc;
    c.led.words = src.led;
    c.snd.words = src.snd;
    c.ff.words = src.ff;
    c.sw.words = src.sw;
    c.prop.words = src.prop;
    for (&c.absinfo, src.absinfo) |*a, s| a.* = .{
        .value = s[0],
        .minimum = s[1],
        .maximum = s[2],
        .fuzz = s[3],
        .flat = s[4],
        .resolution = s[5],
    };
}

/// An event device for `src`: the input layer's, registered. From a
/// thread. Null when none could be made.
pub fn register(src: *const driver.InputDescription) ?*evdev.Device {
    // (Too large for a kernel stack's frame.)
    const desc = heap.allocator.create(evdev.Description) catch return null;
    defer heap.allocator.destroy(desc);
    describe(src, desc);
    return evdev.register(desc);
}

/// `INPUT_ATTACH`: the claim becomes the input's driver; its event device
/// made the first time.
pub fn attach(claim: *pcidev.Claim, arg: u64) u64 {
    const i = claim.slot.input orelse return err(.NODEV);
    var req: uapi.InputAttach = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&req), arg) catch return err(.FAULT);
    if (i.attaching.swap(true, .acquire)) return err(.BUSY);
    defer i.attaching.store(false, .release);
    if (attached(i)) return err(.BUSY);
    if (describedBy(i, req.description)) |e| return err(e);
    const mem = memfd.createAnonymous(uapi.INPUT_SIZE) catch return err(.NOMEM);
    var pages: [1]u64 = undefined;
    if (!memfd.makeAll(mem, &pages)) {
        memfd.release(mem);
        return err(.NOMEM);
    }
    {
        const in = i.lock.acquire();
        defer i.lock.release(in);
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        if (claim.input_mem != null or i.claim != null) {
            memfd.release(mem);
            return err(.BUSY);
        }
        claim.input_mem = mem;
        i.page = pages[0];
        i.tail = 0;
        @atomicStore(?*pcidev.Claim, &i.claim, claim, .release);
    }
    count(&i.stats.attaches);
    log.info("{s}: driver attached to event{d}", .{ claim.slot.nodeName(), i.dev.?.index });
    req.size = uapi.INPUT_SIZE;
    req.offset = uapi.INPUT_OFFSET;
    req.index = i.dev.?.index;
    uaccess.copyToUser(arg, std.mem.asBytes(&req)) catch return err(.FAULT);
    return 0;
}

/// What the driver says the device is, at `user` in its memory: the
/// first time, the event device made from it; after, the same as the
/// first driver said (`EINVAL` otherwise). Null when it is so. Not
/// inlined: the description is copied through the heap, never a frame.
noinline fn describedBy(i: *Input, user: u64) ?E {
    const desc = heap.allocator.create(driver.InputDescription) catch return .NOMEM;
    defer heap.allocator.destroy(desc);
    uaccess.copyFromUser(std.mem.asBytes(desc), user) catch return .FAULT;
    if (i.dev != null) {
        // The device is what it was: programs have it open as that.
        return if (std.mem.eql(u8, std.mem.asBytes(desc), std.mem.asBytes(&i.desc))) null else .INVAL;
    }
    @memcpy(std.mem.asBytes(&i.desc), std.mem.asBytes(desc));
    i.dev = register(desc) orelse return .NOMEM;
    return null;
}

fn header(i: *Input) *uapi.InputHeader {
    return @ptrCast(@alignCast(pmm.physToVirt(i.page)));
}

/// `INPUT_KICK`: what the driver put in, taken in.
pub fn kick(claim: *pcidev.Claim) u64 {
    const i = claim.slot.input orelse return err(.NODEV);
    if (@atomicLoad(?*pcidev.Claim, &i.claim, .acquire) != claim) return err(.INVAL);
    count(&i.stats.kicks);
    return if (takeIn(i, claim)) 0 else err(.INVAL);
}

/// Every event the driver has put in taken in. False if its counter
/// cannot be.
fn takeIn(i: *Input, claim: *pcidev.Claim) bool {
    const in = i.lock.acquire();
    defer i.lock.release(in);
    if (i.claim != claim) return true;
    const d = i.dev orelse return true;
    const h = header(i);
    // When the device's interrupt came; now, if none came since the last.
    const t = if (pcidev.takeIrqTime(claim)) |at| evdev.core.Time{ .mono = at.mono, .real = at.real } else evdev.timeNow();
    while (true) {
        const head = @atomicLoad(u32, &h.head, .acquire);
        const n = uapi.inputFilled(head, i.tail) orelse {
            count(&i.stats.bad_counters);
            return false;
        };
        if (n == 0) return true;
        for (0..n) |_| {
            // One load of the whole event: the process cannot change it
            // between the look and the use.
            const slot: *const u64 = @ptrCast(&h.events[i.tail % uapi.INPUT_SLOTS]);
            const word = @atomicLoad(u64, slot, .monotonic);
            const ev: uapi.InputEvent = .{ .type = @truncate(word), .code = @truncate(word >> 16), .value = @bitCast(@as(u32, @truncate(word >> 32))) };
            i.tail +%= 1;
            @atomicStore(u32, &h.tail, i.tail, .release);
            count(&i.stats.received);
            evdev.reportAt(d, ev.type, ev.code, ev.value, t);
        }
    }
}

/// The claim is let go of (`pcidev.release`): the input has no driver
/// from here on, the page is the caller's to free, and the keys the
/// driver had down are let go of.
pub fn detach(claim: *pcidev.Claim) void {
    const i = claim.slot.input orelse return;
    const was = blk: {
        const in = i.lock.acquire();
        defer i.lock.release(in);
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        if (i.claim != claim) break :blk false;
        @atomicStore(?*pcidev.Claim, &i.claim, null, .release);
        break :blk true;
    };
    if (!was) return;
    count(&i.stats.gone);
    if (i.dev) |d| evdev.driverGone(d);
}
