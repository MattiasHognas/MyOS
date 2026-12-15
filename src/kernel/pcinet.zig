//! A network card whose driver is a process: the kernel's side of the
//! memory the two share (what is in it, and the calls, are
//! `drivers/pcidev_uapi.zig`, "A network card whose driver is the
//! process").
//!
//! The card is a network device of the kernel's (`net/netdev.zig`) from
//! boot on, made for a device that can be handed out when a driver
//! program is started for it (`driver_programs.zig`): the stack takes it
//! as it takes any card, its link down until a driver attaches. A driver
//! attaches through the claim of the device's slot (`pcidev.zig`); its
//! end, a kill among the ways, detaches it, and what was in the rings is
//! lost (TCP sends it again). The next driver attaches to the same card.
//!
//! Sending: the stack's frame is copied into the next slot of the frames
//! to send, under the slot's lock (a condition lock, as a card's
//! transmit queue is), and the process is told if it had emptied the
//! ring: its `read` ends. Receiving: on `NET_KICK`, on the process's
//! thread, each frame it put in is copied out of its slot into the
//! card's own buffer, the slot given back, and the copy delivered to the
//! stack, under the card's receive lock (`net_rx`, as a card in the
//! kernel holds its own). The copy is what makes the process unable to
//! change a frame while the stack reads it.

const std = @import("std");

const abi = @import("abi");
const E = abi.E;
const uapi = @import("../drivers/pcidev_uapi.zig");
const driver = @import("../drivers/driver.zig");
const netdev = @import("net/netdev.zig");
const memfd = @import("memfd.zig");
const pmm = @import("pmm.zig");
const uaccess = @import("uaccess.zig");
const pcidev = @import("pcidev.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;

const log = std.log.scoped(.pcinet);

fn err(e: E) u64 {
    return abi.err(e);
}

/// The most cards with drivers in processes: a machine's few.
pub const MAX_CARDS = 4;

const PAGES: usize = @intCast(uapi.NET_SIZE / 4096);

pub const Card = struct {
    slot: *pcidev.Slot,
    /// The kernel's network device for it.
    dev: *netdev.Device,
    name: [16]u8 = undefined,
    name_len: usize = 0,
    /// Under the slot's lock (and, to change, the receive lock too): the
    /// claim attached and its shared memory, page by page.
    claim: ?*pcidev.Claim = null,
    pages: [PAGES]u64 = undefined,
    /// Under the slot's lock: the frames to send put in so far (the
    /// kernel's own count: the one in the shared header is only written).
    tx_head: u32 = 0,
    /// Under the receive lock: the frames received taken in so far.
    rx_tail: u32 = 0,
    /// The link as the driver last said it.
    link: std.atomic.Value(bool) = .init(false),
    /// What the stack was last told of the link.
    link_told: std.atomic.Value(bool) = .init(false),
    /// The link as the stack has it: set once `netdev.linkChanged` has
    /// returned, so a waiter knows the stack itself has the change.
    link_known: std.atomic.Value(bool) = .init(false),
    rx_lock: SpinLock = .{ .rank = .net_rx },
    /// Under the receive lock: a frame received, copied out of its slot.
    rx_frame: [uapi.NET_BUF]u8 = undefined,
    stats: Stats = .{},
};

/// What a card did, counted from boot.
pub const Stats = struct {
    /// Frames handed to the driver, and refused because its ring was full
    /// or no driver was attached.
    sent: u64 = 0,
    send_full: u64 = 0,
    send_detached: u64 = 0,
    /// Times the driver was told of frames to send.
    tx_told: u64 = 0,
    /// Frames taken in, `NET_KICK`s that brought them, frames dropped for
    /// a length that cannot be, and counters that could not be.
    received: u64 = 0,
    kicks: u64 = 0,
    bad_frames: u64 = 0,
    bad_counters: u64 = 0,
    /// Drivers attached, ever.
    attaches: u64 = 0,
};

var cards: [MAX_CARDS]Card = undefined;
var n_cards: usize = 0;

fn count(field: *u64) void {
    _ = @atomicRmw(u64, field, .Add, 1, .monotonic);
}

/// The cards made, for tests and the boot's messages.
pub fn all() []Card {
    return cards[0..n_cards];
}

/// A card for the device of `slot`, named `name`: a network device of the
/// kernel's whose link is down until a driver attaches. Null when no card
/// or network device is left.
pub fn make(slot: *pcidev.Slot, name: []const u8) ?*Card {
    if (n_cards == MAX_CARDS or slot.card != null) return null;
    const i = n_cards;
    const c = &cards[i];
    c.* = .{ .slot = slot, .dev = undefined };
    c.name_len = @min(name.len, c.name.len);
    @memcpy(c.name[0..c.name_len], name[0..c.name_len]);
    c.dev = netdev.register(.{
        .name = c.name[0..c.name_len],
        .mac = @splat(0),
        .send = switch (i) {
            inline 0...MAX_CARDS - 1 => |k| &Wrap(k).send,
            else => unreachable,
        },
        .link_up = switch (i) {
            inline 0...MAX_CARDS - 1 => |k| &Wrap(k).linkUp,
            else => unreachable,
        },
        .poll = switch (i) {
            inline 0...MAX_CARDS - 1 => |k| &Wrap(k).poll,
            else => unreachable,
        },
    }) orelse return null;
    n_cards += 1;
    slot.card = c;
    return c;
}

/// The network device's functions for card `i`: the device carries no
/// context to its functions, so each card has its own.
fn Wrap(comptime i: usize) type {
    return struct {
        fn send(frame: []const u8) netdev.SendError!void {
            return sendFrame(&cards[i], frame);
        }
        fn linkUp() bool {
            const c = &cards[i];
            return c.link.load(.acquire) and attached(c);
        }
        fn poll() void {
            takeIn(&cards[i]);
        }
    };
}

fn attached(c: *Card) bool {
    return @atomicLoad(?*pcidev.Claim, &c.claim, .acquire) != null;
}

pub fn header(c: *Card) *uapi.NetHeader {
    return @ptrCast(@alignCast(pmm.physToVirt(c.pages[0])));
}

/// The kernel's address of `len` bytes at `offset` of the shared memory,
/// which are in one page (a slot never crosses one).
fn bytesAt(c: *Card, offset: u64) [*]u8 {
    return pmm.physToVirt(c.pages[@intCast(offset / 4096)]) + @as(usize, @intCast(offset % 4096));
}

/// The stack sends `frame` through the card.
fn sendFrame(c: *Card, frame: []const u8) netdev.SendError!void {
    if (frame.len > uapi.NET_BUF) return error.TooLong;
    const s = c.slot;
    const held = s.lock.acquire();
    defer s.lock.release(held);
    const claim = c.claim orelse {
        count(&c.stats.send_detached);
        return error.NotReady;
    };
    const h = header(c);
    const head = c.tx_head;
    const tail = @atomicLoad(u32, &h.tx_tail, .acquire);
    // A count that cannot be is a full ring: the driver's to put right.
    const filled = uapi.netFilled(head, tail) orelse uapi.NET_SLOTS;
    if (filled >= uapi.NET_SLOTS) {
        count(&c.stats.send_full);
        return error.Busy;
    }
    @memcpy(bytesAt(c, uapi.netTxBuf(head))[0..frame.len], frame);
    h.tx_len[head % uapi.NET_SLOTS] = @intCast(frame.len);
    @atomicStore(u32, &h.tx_head, head +% 1, .seq_cst);
    c.tx_head = head +% 1;
    count(&c.stats.sent);
    // (The fence pairs with the driver's: it writes its counter, then
    // reads ours again before it waits.)
    asm volatile ("mfence" ::: .{ .memory = true });
    if (uapi.netMustTell(head, @atomicLoad(u32, &h.tx_tail, .seq_cst))) {
        count(&c.stats.tx_told);
        pcidev.netEventLocked(claim);
    }
}

/// Every frame the driver has put in taken in: copied out, its slot given
/// back, the copy delivered. False if the driver's counter cannot be.
fn takeIn(c: *Card) void {
    _ = takeInChecked(c);
}

fn takeInChecked(c: *Card) bool {
    const held = c.rx_lock.acquire();
    defer c.rx_lock.release(held);
    if (!attached(c)) return true;
    const h = header(c);
    while (true) {
        const head = @atomicLoad(u32, &h.rx_head, .acquire);
        const n = uapi.netFilled(head, c.rx_tail) orelse {
            count(&c.stats.bad_counters);
            return false;
        };
        if (n == 0) return true;
        for (0..n) |_| {
            const i = c.rx_tail;
            const len = @atomicLoad(u32, &h.rx_len[i % uapi.NET_SLOTS], .monotonic);
            const ok = len >= uapi.NET_MIN_FRAME and len <= uapi.NET_BUF;
            if (ok) @memcpy(c.rx_frame[0..len], bytesAt(c, uapi.netRxBuf(i))[0..len]);
            c.rx_tail = i +% 1;
            @atomicStore(u32, &h.rx_tail, c.rx_tail, .release);
            if (ok) {
                count(&c.stats.received);
                netdev.deliver(c.dev, c.rx_frame[0..len]);
            } else count(&c.stats.bad_frames);
        }
    }
}

/// `NET_ATTACH`: the claim becomes the card's driver.
pub fn attach(claim: *pcidev.Claim, arg: u64) u64 {
    const s = claim.slot;
    const c = s.card orelse return err(.NODEV);
    var req: uapi.NetAttach = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&req), arg) catch return err(.FAULT);
    const mem = memfd.createAnonymous(uapi.NET_SIZE) catch return err(.NOMEM);
    var pages: [PAGES]u64 = undefined;
    if (!memfd.makeAll(mem, &pages)) {
        memfd.release(mem);
        return err(.NOMEM);
    }
    {
        const rx = c.rx_lock.acquire();
        defer c.rx_lock.release(rx);
        const held = s.lock.acquire();
        defer s.lock.release(held);
        if (claim.net_mem != null or c.claim != null) {
            memfd.release(mem);
            return err(.BUSY);
        }
        claim.net_mem = mem;
        @memcpy(&c.pages, &pages);
        c.tx_head = 0;
        c.rx_tail = 0;
        c.dev.mac = req.mac;
        c.link.store(req.link != 0, .release);
        @atomicStore(?*pcidev.Claim, &c.claim, claim, .release);
    }
    count(&c.stats.attaches);
    log.info("{s}: driver attached, {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{ c.name[0..c.name_len], req.mac[0], req.mac[1], req.mac[2], req.mac[3], req.mac[4], req.mac[5] });
    // A link the stack still has up is the last driver's, whose end it
    // was not told of yet: down first, so the link coming up is a change
    // (TCP sends again at once what was lost).
    if (c.link_told.swap(false, .acq_rel)) {
        netdev.linkChanged(c.dev, false);
        c.link_known.store(false, .release);
    }
    tellLink(c);
    req.size = uapi.NET_SIZE;
    req.offset = uapi.NET_OFFSET;
    uaccess.copyToUser(arg, std.mem.asBytes(&req)) catch return err(.FAULT);
    return 0;
}

/// `NET_KICK`: what the driver received, taken in.
pub fn kick(claim: *pcidev.Claim) u64 {
    const c = claim.slot.card orelse return err(.NODEV);
    if (@atomicLoad(?*pcidev.Claim, &c.claim, .acquire) != claim) return err(.INVAL);
    count(&c.stats.kicks);
    return if (takeInChecked(c)) 0 else err(.INVAL);
}

/// `NET_LINK`: the link came up (1) or went down (0).
pub fn setLink(claim: *pcidev.Claim, up: u64) u64 {
    const c = claim.slot.card orelse return err(.NODEV);
    if (@atomicLoad(?*pcidev.Claim, &c.claim, .acquire) != claim) return err(.INVAL);
    c.link.store(up != 0, .release);
    tellLink(c);
    return 0;
}

/// The stack told of the link as it is now, if that is not what it was
/// last told. With no lock held: the stack takes its own.
fn tellLink(c: *Card) void {
    const up = c.link.load(.acquire) and attached(c);
    if (c.link_told.swap(up, .acq_rel) != up) {
        netdev.linkChanged(c.dev, up);
        c.link_known.store(up, .release);
    }
}

/// The claim is let go of (`pcidev.release`): its card has no driver from
/// here on, and the shared memory is the caller's to free. The stack is
/// told by `lost`, from where no lock is held.
pub fn detach(claim: *pcidev.Claim) void {
    const c = claim.slot.card orelse return;
    const rx = c.rx_lock.acquire();
    defer c.rx_lock.release(rx);
    const held = claim.slot.lock.acquire();
    defer claim.slot.lock.release(held);
    if (c.claim == claim) @atomicStore(?*pcidev.Claim, &c.claim, null, .release);
}

/// The card's driver has ended (`driver_programs.zig`, with no lock
/// held): the stack is told its link is down.
pub fn lost(c: *Card) void {
    tellLink(c);
}

/// Whether the card has a driver attached and its link is up.
pub fn isUp(c: *Card) bool {
    return c.link.load(.acquire) and attached(c);
}

/// Whether the card is up as the stack has it: its link told and taken
/// in, so a frame sent now goes out (`driver_programs.waitCards`).
pub fn stackHasLink(c: *Card) bool {
    return isUp(c) and c.link_known.load(.acquire);
}

/// The counters the card's driver keeps in the memory the two share
/// (`driver.NetCounters`): what the driver says it did, for the tests and
/// the benchmarks only; null while no driver is attached. Read without a
/// lock: a driver that ends takes them with it, so they are copied out.
pub fn counters(c: *Card) ?driver.NetCounters {
    const held = c.slot.lock.acquire();
    defer c.slot.lock.release(held);
    if (c.claim == null) return null;
    const words = &header(c).counters;
    var out: driver.NetCounters = .{};
    const n = @sizeOf(driver.NetCounters) / 8;
    const dst: *[n]u64 = @ptrCast(&out);
    for (dst, words[0..n]) |*d, *w| d.* = @atomicLoad(u64, w, .monotonic);
    return out;
}

/// The card's driver process's raw interrupts not yet read (what a driver
/// that is stopped has not taken: one for each frame its device put in
/// while its interrupt was on), for the tests.
pub fn unreadInterrupts(c: *Card) u64 {
    const held = c.slot.lock.acquire();
    defer c.slot.lock.release(held);
    const claim = c.claim orelse return 0;
    return pcidev.pendingLocked(claim);
}
