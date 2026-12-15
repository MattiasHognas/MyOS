//! The input devices whose driver is a process: the kernel's side of the
//! memory the two share (what is in it, and the calls, are
//! `drivers/pcidev_uapi.zig`, "An input device whose driver is the
//! process").
//!
//! The kernel keeps one `Group` for each device that can be handed out
//! and that an input driver program matches (`driver_programs.zig`): a
//! virtio keyboard, which is one input device, or a USB controller, which
//! has as many as there are keyboards and mice on it. What each is, only
//! its driver can tell: so an event device (`input/evdev.zig`) is made at
//! the attach of a description the group has not had, and kept for as
//! long as the kernel runs. A driver started again attaches to the same
//! event devices (by their descriptions), and programs that have them
//! open go on reading them; the driver's end lets go of the keys it had
//! down (`evdev.driverGone`).
//!
//! Events: on `INPUT_KICK`, on the process's thread, each event the
//! driver put in each of its rings is copied out of its slot, the slot
//! given back, and the copy given to the input layer (whose rules drop
//! what the device did not say it reports), stamped with the time of the
//! device's first interrupt since the last kick: when the event came, as
//! Linux's drivers stamp it in their interrupt handlers, and not when the
//! driver's process came to run. Under the input's own lock, so two
//! threads of the driver that kick at once take each event once and in
//! order.
//!
//! The console: a USB keyboard's keys give the kernel's terminal its
//! characters too (`input/console_keys.zig`), as the PS/2 keyboard's do,
//! so a machine with only a USB keyboard can be typed at.

const std = @import("std");

const abi = @import("abi");
const E = abi.E;
const uapi = @import("../drivers/pcidev_uapi.zig");
const driver = @import("../drivers/driver.zig");
const evdev = @import("input/evdev.zig");
const console_keys = @import("input/console_keys.zig");
const heap = @import("heap.zig");
const memfd = @import("memfd.zig");
const pmm = @import("pmm.zig");
const tty = @import("tty.zig");
const uaccess = @import("uaccess.zig");
const pcidev = @import("pcidev.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;

const log = std.log.scoped(.pcinput);

fn err(e: E) u64 {
    return abi.err(e);
}

/// The most groups: one per device that can be handed out.
pub const MAX_GROUPS = 8;

/// The input devices of one device that can be handed out.
pub const Group = struct {
    slot: *pcidev.Slot,
    /// Its input devices, made as their descriptions come; `n` is written
    /// only by an attach (one at a time) and never goes down.
    inputs: [uapi.INPUT_DEVICES]*Input = undefined,
    n: std.atomic.Value(u32) = .init(0),
    /// An attach under way: one at a time.
    attaching: std.atomic.Value(bool) = .init(false),
    /// The claim whose driver said it attached all it found
    /// (`INPUT_READY`): 0 while none has.
    ready: std.atomic.Value(usize) = .init(0),
    /// `INPUT_KICK`s.
    kicks: u64 = 0,

    /// Its input devices made so far.
    pub fn all(g: *Group) []*Input {
        return g.inputs[0..g.n.load(.acquire)];
    }
};

pub const Input = struct {
    group: *Group,
    /// Its event device, made with it.
    dev: *evdev.Device,
    /// What the driver said the device is.
    desc: driver.InputDescription,
    /// Whether its keys give the console characters, and its modifiers.
    console: bool,
    keys: console_keys.State = .{},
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
    /// Events taken in, counters that could not be.
    received: u64 = 0,
    bad_counters: u64 = 0,
    /// Drivers attached, ever, and drivers that ended.
    attaches: u64 = 0,
    gone: u64 = 0,
};

var groups: [MAX_GROUPS]Group = undefined;
var n_groups: usize = 0;

fn count(field: *u64) void {
    _ = @atomicRmw(u64, field, .Add, 1, .monotonic);
}

/// The groups made, for tests.
pub fn all() []Group {
    return groups[0..n_groups];
}

/// A group for the device of `slot`, whose input devices come with its
/// drivers. Null when none is left.
pub fn make(slot: *pcidev.Slot) ?*Group {
    if (n_groups == MAX_GROUPS or slot.inputs != null) return null;
    const g = &groups[n_groups];
    g.* = .{ .slot = slot };
    n_groups += 1;
    slot.inputs = g;
    return g;
}

/// Whether a driver is attached to `i` now.
pub fn attached(i: *Input) bool {
    return @atomicLoad(?*pcidev.Claim, &i.claim, .acquire) != null;
}

/// Whether the group's driver now has attached every device it found at
/// its start (`INPUT_READY`).
pub fn ready(g: *Group) bool {
    const c = g.ready.load(.acquire);
    return c != 0 and c == @intFromPtr(@atomicLoad(?*pcidev.Claim, &g.slot.claim, .acquire));
}

/// The input device of `g` whose event device is named `name`, or null.
pub fn byName(g: *Group, name: []const u8) ?*Input {
    for (g.all()) |i| if (std.mem.eql(u8, i.dev.name, name)) return i;
    return null;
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

/// Whether the device `src` describes gives the console characters: a
/// keyboard (it has the letter A) on USB.
fn isConsoleKeyboard(src: *const driver.InputDescription) bool {
    const KEY_A = 30;
    return src.bustype == evdev.core.BUS.USB and
        driver.InputDescription.has(&src.ev, evdev.core.EV.KEY) and
        driver.InputDescription.has(&src.key, KEY_A);
}

/// `INPUT_ATTACH`: the claim becomes the driver of the input device it
/// describes, the one of the group's that has this description and no
/// driver now, or a new one.
pub fn attach(claim: *pcidev.Claim, arg: u64) u64 {
    const g = claim.slot.inputs orelse return err(.NODEV);
    var req: uapi.InputAttach = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&req), arg) catch return err(.FAULT);
    if (g.attaching.swap(true, .acquire)) return err(.BUSY);
    defer g.attaching.store(false, .release);
    const i = inputFor(g, req.description) catch |e| return err(switch (e) {
        error.Fault => .FAULT,
        error.OutOfMemory => .NOMEM,
        error.NoSpace => .NOSPC,
    });
    const mem = memfd.createAnonymous(uapi.INPUT_SIZE) catch return err(.NOMEM);
    var pages: [1]u64 = undefined;
    if (!memfd.makeAll(mem, &pages)) {
        memfd.release(mem);
        return err(.NOMEM);
    }
    const number = blk: {
        const in = i.lock.acquire();
        defer i.lock.release(in);
        const held = claim.slot.lock.acquire();
        defer claim.slot.lock.release(held);
        if (i.claim != null or claim.n_inputs == uapi.INPUT_DEVICES) {
            memfd.release(mem);
            return err(if (i.claim != null) .BUSY else .NOSPC);
        }
        const n = claim.n_inputs;
        claim.input_mem[n] = mem;
        claim.n_inputs += 1;
        i.page = pages[0];
        i.tail = 0;
        i.keys = .{};
        @atomicStore(?*pcidev.Claim, &i.claim, claim, .release);
        break :blk n;
    };
    count(&i.stats.attaches);
    log.info("{s}: driver attached to event{d}", .{ claim.slot.nodeName(), i.dev.index });
    req.size = uapi.INPUT_SIZE;
    req.offset = uapi.inputOffset(number);
    req.index = i.dev.index;
    uaccess.copyToUser(arg, std.mem.asBytes(&req)) catch return err(.FAULT);
    return 0;
}

/// The input of `g` the description at `user` in the driver's memory
/// names: one with that description and no driver now, or a new one with
/// its event device. Not inlined: the description is copied through the
/// heap, never a frame. Under the group's `attaching`.
noinline fn inputFor(g: *Group, user: u64) error{ Fault, OutOfMemory, NoSpace }!*Input {
    const desc = heap.allocator.create(driver.InputDescription) catch return error.OutOfMemory;
    defer heap.allocator.destroy(desc);
    uaccess.copyFromUser(std.mem.asBytes(desc), user) catch return error.Fault;
    for (g.all()) |i| {
        if (attached(i)) continue;
        if (std.mem.eql(u8, std.mem.asBytes(desc), std.mem.asBytes(&i.desc))) return i;
    }
    const n = g.n.load(.monotonic);
    if (n == uapi.INPUT_DEVICES) return error.NoSpace;
    const i = heap.allocator.create(Input) catch return error.OutOfMemory;
    const dev = register(desc) orelse {
        heap.allocator.destroy(i);
        return error.OutOfMemory;
    };
    // Field by field: the whole would be a value in this frame first.
    i.group = g;
    i.dev = dev;
    @memcpy(std.mem.asBytes(&i.desc), std.mem.asBytes(desc));
    i.console = isConsoleKeyboard(desc);
    i.keys = .{};
    i.claim = null;
    i.page = 0;
    i.tail = 0;
    i.lock = .{ .rank = .input_rx };
    i.stats = .{};
    g.inputs[n] = i;
    g.n.store(n + 1, .release);
    return i;
}

fn header(i: *Input) *uapi.InputHeader {
    return @ptrCast(@alignCast(pmm.physToVirt(i.page)));
}

/// `INPUT_KICK`: what the driver put in each of its rings, taken in.
pub fn kick(claim: *pcidev.Claim) u64 {
    const g = claim.slot.inputs orelse return err(.NODEV);
    count(&g.kicks);
    // When the device's interrupt came; now, if none came since the last.
    const t = if (pcidev.takeIrqTime(claim)) |at| evdev.core.Time{ .mono = at.mono, .real = at.real } else evdev.timeNow();
    var ok = true;
    for (g.all()) |i| {
        if (@atomicLoad(?*pcidev.Claim, &i.claim, .acquire) != claim) continue;
        if (!takeIn(i, claim, t)) ok = false;
    }
    return if (ok) 0 else err(.INVAL);
}

/// `INPUT_READY`: the driver has attached every device it found.
pub fn setReady(claim: *pcidev.Claim) u64 {
    const g = claim.slot.inputs orelse return err(.NODEV);
    g.ready.store(@intFromPtr(claim), .release);
    return 0;
}

/// The most events taken in under the input's lock at once: the
/// characters they give the console go to the terminal after it.
const CHUNK = 32;

/// Every event the driver has put in `i`'s ring taken in. False if its
/// counter cannot be.
fn takeIn(i: *Input, claim: *pcidev.Claim, t: evdev.core.Time) bool {
    while (true) {
        var chars: [CHUNK]u8 = undefined;
        var n_chars: usize = 0;
        const more = blk: {
            const in = i.lock.acquire();
            defer i.lock.release(in);
            if (i.claim != claim) return true;
            const h = header(i);
            const head = @atomicLoad(u32, &h.head, .acquire);
            const n = uapi.inputFilled(head, i.tail) orelse {
                count(&i.stats.bad_counters);
                return false;
            };
            if (n == 0) return true;
            for (0..@min(n, CHUNK)) |_| {
                // One load of the whole event: the process cannot change
                // it between the look and the use.
                const slot: *const u64 = @ptrCast(&h.events[i.tail % uapi.INPUT_SLOTS]);
                const word = @atomicLoad(u64, slot, .monotonic);
                const ev: uapi.InputEvent = .{ .type = @truncate(word), .code = @truncate(word >> 16), .value = @bitCast(@as(u32, @truncate(word >> 32))) };
                i.tail +%= 1;
                @atomicStore(u32, &h.tail, i.tail, .release);
                count(&i.stats.received);
                evdev.reportAt(i.dev, ev.type, ev.code, ev.value, t);
                if (i.console and ev.type == evdev.core.EV.KEY) {
                    if (i.keys.key(ev.code, ev.value)) |c| {
                        chars[n_chars] = c;
                        n_chars += 1;
                    }
                }
            }
            break :blk n > CHUNK;
        };
        // To the terminal once the input's lock is let go of: it shows the
        // key and may signal a program.
        for (chars[0..n_chars]) |c| tty.input(c);
        if (!more) return true;
    }
}

/// The claim is let go of (`pcidev.release`): the group's inputs it drove
/// have no driver from here on, their pages are the caller's to free, and
/// the keys the driver had down are let go of.
pub fn detach(claim: *pcidev.Claim) void {
    const g = claim.slot.inputs orelse return;
    _ = g.ready.cmpxchgStrong(@intFromPtr(claim), 0, .acq_rel, .monotonic);
    for (g.all()) |i| {
        const was = blk: {
            const in = i.lock.acquire();
            defer i.lock.release(in);
            const held = claim.slot.lock.acquire();
            defer claim.slot.lock.release(held);
            if (i.claim != claim) break :blk false;
            @atomicStore(?*pcidev.Claim, &i.claim, null, .release);
            break :blk true;
        };
        if (!was) continue;
        count(&i.stats.gone);
        evdev.driverGone(i.dev);
    }
}
