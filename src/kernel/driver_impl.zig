//! The kernel's side of the driver interface (`drivers/driver.zig`):
//! the instance of the interface a driver is handed, and the wrapper
//! behind each of its functions. A driver written against the interface
//! reaches nothing of the kernel but this, and what the wrappers wrap is
//! the kernel's own machinery unchanged.
//!
//! The instance is handed to every driver's probe by the PCI core
//! (`pci.bind`); a driver that is loaded as a binary of its own later
//! is handed the same one.

const std = @import("std");

const driver = @import("../drivers/driver.zig");
const pci = @import("../drivers/pci.zig");
const msix = @import("../drivers/msix.zig");
const idt = @import("../arch/x86_64/idt.zig");
const apic = @import("../arch/x86_64/apic.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const pmm = @import("../kernel/pmm.zig");
const thread = @import("../kernel/thread.zig");
const SpinLock = @import("../kernel/sync/spinlock.zig").SpinLock;
const lock_order = @import("../kernel/sync/lock_order.zig");
const netdev = @import("../kernel/net/netdev.zig");

const log = std.log.scoped(.driver);

/// The interface as a driver receives it.
pub const api: driver.Api = .{
    .version = driver.VERSION,
    .pci_bar = &pciBar,
    .pci_bus_master = &pciBusMaster,
    .map_registers = &mapRegisters,
    .msix_setup = &msixSetup,
    .alloc_page = &allocPage,
    .page_address = &pageAddress,
    .lock_new = &lockNew,
    .lock_acquire = &lockAcquire,
    .lock_release = &lockRelease,
    .thread_spawn = &threadSpawn,
    .thread_wake = &threadWake,
    .wait_while = &waitWhile,
    .thread_yield = &threadYield,
    .log = &logLine,
    .netdev_register = &netdevRegister,
    .netdev_deliver = &netdevDeliver,
    .netdev_link_changed = &netdevLinkChanged,
};

fn pciBar(d: pci.Device, idx: u8) callconv(.c) u64 {
    return pci.bar(d, idx);
}

fn pciBusMaster(d: pci.Device) callconv(.c) void {
    pci.enableBusMaster(d);
}

fn mapRegisters(phys: u64, size: usize) callconv(.c) usize {
    return vmm.mapMmio(phys, size);
}

// MSI-X: the vector a driver is given comes out of the frame that tells
// it, so one trampoline serves every vector given out, and the handlers
// stand by the vector numbers.

/// The handler given out for each vector, if any.
var msix_handlers: [256]?*const fn () callconv(.c) void = @splat(null);

fn msixTrampoline(frame: *idt.Frame) void {
    if (msix_handlers[frame.vector]) |h| h();
}

/// The first vector at or above 64 that no handler is installed for:
/// the kernel's fixed vectors (the timer, the IPIs, the cards' own) are
/// below it, and a vector given out is never given out twice.
fn freeVector() ?u8 {
    for (64..256) |v| {
        const vector: u8 = @intCast(v);
        if (idt.registered(vector) == null) return vector;
    }
    return null;
}

fn msixSetup(d: pci.Device, entry: u16, handler: *const fn () callconv(.c) void) callconv(.c) bool {
    const table = msix.find(d) orelse return false;
    const vector = freeVector() orelse return false;
    msix_handlers[vector] = handler;
    idt.register(vector, msixTrampoline);
    msix.route(table, entry, vector, apic.id());
    msix.enable(table);
    return true;
}

fn allocPage() callconv(.c) u64 {
    return pmm.allocZeroed() orelse 0;
}

fn pageAddress(phys: u64) callconv(.c) usize {
    return @intFromPtr(pmm.physToVirt(phys));
}

// Locks: few, and never let go of, so they stand in a table of their
// own. The rank a driver asks for is mapped onto the kernel's, by name
// at compile time.

const MAX_LOCKS = 16;

var lock_pool: [MAX_LOCKS]SpinLock = undefined;
var locks_taken: [MAX_LOCKS]bool = @splat(false);

fn kernelRank(r: driver.Rank) lock_order.Rank {
    return switch (r) {
        .condition => .condition,
        .net_rx => .net_rx,
    };
}

fn lockNew(rank: driver.Rank) callconv(.c) ?*anyopaque {
    for (&locks_taken, 0..) |*taken, i| {
        if (taken.*) continue;
        taken.* = true;
        lock_pool[i] = .{ .rank = kernelRank(rank) };
        return &lock_pool[i];
    }
    return null;
}

fn lockAcquire(l: ?*anyopaque) callconv(.c) u64 {
    const held = (@as(*SpinLock, @ptrCast(@alignCast(l orelse return 0)))).acquire();
    return held.flags;
}

fn lockRelease(l: ?*anyopaque, flags: u64) callconv(.c) void {
    const lock: *SpinLock = @ptrCast(@alignCast(l orelse return));
    lock.release(.{ .flags = flags });
}

fn threadSpawn(entry: *const fn () callconv(.c) void) callconv(.c) ?*anyopaque {
    const t = thread.spawn(@ptrCast(entry), null) catch return null;
    return t;
}

fn threadWake(t: ?*anyopaque) callconv(.c) void {
    if (t) |handle| thread.wake(@ptrCast(@alignCast(handle)));
}

fn waitWhile(check: *const fn (?*anyopaque) callconv(.c) bool, arg: ?*anyopaque) callconv(.c) void {
    _ = cpu.saveAndDisableInterrupts(); // `block` wants them off
    while (!check(arg)) thread.block();
    cpu.restoreInterrupts(1 << 9);
}

fn threadYield() callconv(.c) void {
    thread.yieldIfWaiting();
}

fn logLine(level: driver.Level, msg: [*:0]const u8) callconv(.c) void {
    const line = std.mem.span(msg);
    switch (level) {
        .err => log.err("{s}", .{line}),
        .warn => log.warn("{s}", .{line}),
        .info => log.info("{s}", .{line}),
        .debug => log.debug("{s}", .{line}),
    }
}

// Network devices: the callbacks a driver gives come by handle, so they
// stand in a table of their own, and the wrapper each card is registered
// with is made at compile time for its slot.

const MAX_CARDS = 4;

const CardCallbacks = struct {
    send: *const fn (data: [*]const u8, len: usize) callconv(.c) bool,
    link_up: *const fn () callconv(.c) bool,
    poll: *const fn () callconv(.c) void,
};

var cards: [MAX_CARDS]CardCallbacks = undefined;
var cards_taken: [MAX_CARDS]bool = @splat(false);

fn cardSend(comptime i: usize) *const fn (frame: []const u8) netdev.SendError!void {
    return struct {
        fn f(frame: []const u8) netdev.SendError!void {
            if (!cards[i].send(frame.ptr, frame.len)) return error.NotReady;
        }
    }.f;
}

fn cardLinkUp(comptime i: usize) *const fn () bool {
    return struct {
        fn f() bool {
            return cards[i].link_up();
        }
    }.f;
}

fn cardPoll(comptime i: usize) *const fn () void {
    return struct {
        fn f() void {
            cards[i].poll();
        }
    }.f;
}

fn netdevRegister(
    name: [*:0]const u8,
    mac: [*]const u8,
    send: *const fn (data: [*]const u8, len: usize) callconv(.c) bool,
    link_up: *const fn () callconv(.c) bool,
    poll: *const fn () callconv(.c) void,
) callconv(.c) ?*anyopaque {
    inline for (0..MAX_CARDS) |i| {
        if (!cards_taken[i]) {
            cards_taken[i] = true;
            cards[i] = .{ .send = send, .link_up = link_up, .poll = poll };
            if (netdev.register(.{
                .name = std.mem.span(name),
                .mac = mac[0..6].*,
                .send = cardSend(i),
                .link_up = cardLinkUp(i),
                .poll = cardPoll(i),
            })) |card| return card;
            cards_taken[i] = false;
        }
    }
    return null;
}

fn netdevDeliver(card: ?*anyopaque, data: [*]const u8, len: usize) callconv(.c) void {
    if (card) |c| netdev.deliver(@ptrCast(@alignCast(c)), data[0..len]);
}

fn netdevLinkChanged(card: ?*anyopaque, up: bool) callconv(.c) void {
    if (card) |c| netdev.linkChanged(@ptrCast(@alignCast(c)), up);
}
