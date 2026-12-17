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
const evdev = @import("../kernel/input/evdev.zig");
const pcinput = @import("../kernel/pcinput.zig");
const clock = @import("../kernel/clock.zig");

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
    .pci_config_read = &pciConfigRead,
    .netdev_counters = &netdevCounters,
    .input_register = &inputRegister,
    .input_report = &inputReport,
    .clock_ns = &clockNs,
    .block_register = &blockRegister,
    .block_complete = &blockComplete,
    .block_ready = &blockReady,
    .block_counters = &blockCounters,
    .gpu_register = &gpuRegister,
    .gpu_complete = &gpuComplete,
    .gpu_outputs = &gpuOutputs,
    .gpu_data = &gpuData,
    .gpu_counters = &gpuCounters,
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

fn msixSetup(d: pci.Device, entry: u16, handler: *const fn () callconv(.c) void) callconv(.c) bool {
    const table = msix.find(d) orelse return false;
    const vector = idt.claimVector(msixTrampoline) orelse return false;
    msix_handlers[vector] = handler;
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

fn pciConfigRead(d: pci.Device, offset: u16, size: u8) callconv(.c) u32 {
    if (offset >= 256 or offset % @max(size, 1) != 0) return 0xFFFF_FFFF;
    const off: u8 = @intCast(offset);
    return switch (size) {
        1 => pci.read8(d, off),
        2 => pci.read16(d, off),
        4 => pci.read32(d, off),
        else => 0xFFFF_FFFF,
    };
}

/// A driver in the kernel's ring keeps its counters where it likes: the
/// kernel reads those of the drivers that are processes only.
fn netdevCounters(_: ?*anyopaque) callconv(.c) ?*driver.NetCounters {
    return null;
}

/// An input device of a driver in the kernel's ring: the input layer's,
/// as a process's is made (`pcinput.register`).
fn inputRegister(desc: *const driver.InputDescription) callconv(.c) ?*anyopaque {
    return pcinput.register(desc);
}

fn inputReport(dev: ?*anyopaque, typ: u16, code: u16, value: i32) callconv(.c) void {
    if (dev) |d| evdev.report(@ptrCast(@alignCast(d)), typ, code, value);
}

fn clockNs() callconv(.c) u64 {
    return clock.nanos();
}

// A disk's driver in the kernel's ring has the block layer's own calls
// (`block/device.zig`): the rings of a disk are for a driver in a
// process (`pcblock.zig`).

fn blockRegister(_: *const driver.BlockDescription, _: *const fn (req: *const driver.BlockRequest) callconv(.c) bool) callconv(.c) ?*anyopaque {
    return null;
}

fn blockComplete(_: ?*anyopaque, _: u32, _: u16) callconv(.c) void {}

fn blockReady(_: ?*anyopaque) callconv(.c) void {}

fn blockCounters(_: ?*anyopaque) callconv(.c) ?*driver.BlockCounters {
    return null;
}

// A display's driver runs as a process only (`pcgpu.zig`): in the
// kernel's ring there is none.

fn gpuRegister(_: *const driver.GpuDescription, _: *const fn (req: *const driver.GpuRequest) callconv(.c) bool) callconv(.c) ?*anyopaque {
    return null;
}

fn gpuComplete(_: ?*anyopaque, _: u32, _: u32, _: u64) callconv(.c) void {}

fn gpuOutputs(_: ?*anyopaque, _: *const driver.GpuOutputs) callconv(.c) void {}

fn gpuData(_: ?*anyopaque) callconv(.c) ?[*]u8 {
    return null;
}

fn gpuCounters(_: ?*anyopaque) callconv(.c) ?*driver.GpuCounters {
    return null;
}
