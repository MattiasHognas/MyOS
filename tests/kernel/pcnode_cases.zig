//! Kernel test cases of a device node whose driver is a process
//! (`src/kernel/pcnode.zig`), on QEMU's `edu` device behind VT-d or
//! AMD-Vi (the `userdriver` and `userdriver_amd` scenarios):
//! `/test/nodedrv` drives the device from ring 3 and serves
//! `/dev/edunode`, whose `ioctl`s the kernel does not know and forwards
//! to it; `/test/nodeuse` uses the node as any program uses a device's
//! node. In order: the node made at the driver's attach; the program's
//! calls through the device, pointers in an argument read and written by
//! the kernel for the driver, a page of the kernel's that the driver has
//! the device write to left as it was (the IOMMU stopped it, and told
//! it); a call the driver never answers ended with `ENODEV` when the
//! driver is killed, the node then waiting for the next driver, which
//! serves it; the device given back after the last. Returns 0, or the
//! number of the first failing check; null where there is no edu device.

const std = @import("std");
const kernel_root = @import("root");
const pmm = kernel_root.kernel.pmm;
const pcidev = kernel_root.kernel.pcidev;
const pcnode = kernel_root.kernel.pcnode;
const process = kernel_root.kernel.process;
const timer = kernel_root.kernel.timer;
const heap = kernel_root.kernel.heap;
const helpers = @import("helpers.zig");

const DRIVER = "/test/nodedrv";
const USER = "/test/nodeuse";
const KILLED: u64 = 128 + 9;

var slot: *pcidev.Slot = undefined;
var path_buf: [32]u8 = undefined;
var path: []const u8 = undefined;

fn eduSlot() ?*pcidev.Slot {
    for (pcidev.all()) |*s| {
        if (s.dev.vendor == 0x1234 and s.dev.device == 0x11e8) return s;
    }
    return null;
}

fn start() ?*process.Process {
    return process.spawnPath(DRIVER, .{ .argv = &.{ DRIVER, path } }) catch null;
}

fn kill(p: *process.Process) u64 {
    _ = process.signalPid(p.pid, 9);
    return helpers.waitUntilGone(p);
}

/// Wait up to `ms` milliseconds for `cond(arg)`.
fn waitFor(ms: u64, comptime cond: anytype, arg: anytype) bool {
    var waited: u64 = 0;
    while (!cond(arg)) : (waited += 10) {
        if (waited >= ms) return false;
        timer.sleepMs(10);
    }
    return true;
}

fn served(_: void) bool {
    const n = @atomicLoad(?*pcnode.Node, &slot.node, .acquire) orelse return false;
    return pcnode.isServed(n);
}

fn unserved(n: *pcnode.Node) bool {
    return !pcnode.isServed(n);
}

/// The call the program makes that the driver never answers: out, and
/// counted.
const Held = struct { n: *pcnode.Node, calls: u64 };

fn heldOut(h: Held) bool {
    return @atomicLoad(u64, &h.n.stats.calls, .monotonic) > h.calls and pcnode.outstanding(h.n) == 1;
}

fn noClaim(_: void) bool {
    return @atomicLoad(?*pcidev.Claim, &slot.claim, .acquire) == null;
}

/// A page of the kernel's at a bus address the edu device's DMA reaches
/// (its addresses are 28 bits) and above any its domain is given (those
/// begin at 1 MiB and are 8 MiB at most, a page apart each): held, its
/// physical address; 0 if none was among the first 64 MiB taken.
fn farPage() u64 {
    const tried = heap.allocator.alloc(u64, 16384) catch return 0;
    defer heap.allocator.free(tried);
    var n: usize = 0;
    defer for (tried[0..n]) |p| pmm.free(p);
    while (n < tried.len) {
        const p = pmm.alloc() orelse return 0;
        if (p >= 32 << 20 and p < 256 << 20) return p;
        tried[n] = p;
        n += 1;
    }
    return 0;
}

/// Where the device is told to write when no such page was found: an
/// address its domain never has, whose memory is not looked at.
const FAR_ADDRESS: u64 = 0x0E00_0000;

pub fn run() ?u32 {
    slot = eduSlot() orelse return null;
    path = std.fmt.bufPrint(&path_buf, "{s}", .{slot.path[0..slot.path_len]}) catch return 1;
    return steps();
}

fn steps() u32 {
    const faults_before = slot.faults;

    // The driver: its node made.
    var p = start() orelse return 10;
    if (!waitFor(10_000, served, {})) return 11;
    const n = slot.node.?;
    if (!std.mem.eql(u8, n.name[0..n.name_len], "edunode")) return 12;
    if (pcnode.byMinor(pcidev.indexOf(slot)) != n) return 13;

    // Used by a program; the page it has the device write left as it was.
    const page = farPage();
    defer if (page != 0) pmm.free(page);
    if (page != 0) @memset(pmm.physToVirt(page)[0..4096], 0x5A);
    var hex: [24]u8 = undefined;
    const arg = std.fmt.bufPrint(&hex, "{x}", .{if (page != 0) page else FAR_ADDRESS}) catch return 21;
    const retries = n.stats.retries;
    const code = helpers.runProgramArgs(USER, &.{ USER, "use", arg }, &.{}) orelse return 22;
    if (code != 0) {
        kernel_root.print("  /test/nodeuse use failed check {d}\n", .{code});
        return 23;
    }
    if (page != 0) for (pmm.physToVirt(page)[0..4096]) |b| if (b != 0x5A) return 24;
    if (slot.faults <= faults_before) return 25;
    if (n.stats.retries < retries + 1) return 26;
    if (n.stats.releases < 2) return 27;

    // A call the driver never answers: ended by its kill; the program
    // opens the node again, which waits for the next driver.
    const calls = @atomicLoad(u64, &n.stats.calls, .monotonic);
    const user = process.spawnPath(USER, .{ .argv = &.{ USER, "pending" } }) catch return 30;
    if (!waitFor(10_000, heldOut, Held{ .n = n, .calls = calls })) {
        _ = kill(user);
        _ = kill(p);
        return 31;
    }
    if (kill(p) != KILLED) return 32;
    if (!waitFor(5_000, unserved, n)) return 33;
    p = start() orelse return 34;
    const pending = helpers.waitUntilGone(user);
    if (pending != 0) {
        kernel_root.print("  /test/nodeuse pending failed check {d}\n", .{pending});
        _ = kill(p);
        return 35;
    }
    if (slot.node != n or n.generation < 2) return 36;

    // The last driver killed: the device given back, the node left
    // without a driver.
    if (kill(p) != KILLED) return 40;
    if (!waitFor(5_000, noClaim, {})) return 41;
    if (pcnode.isServed(n)) return 42;
    if (pcnode.outstanding(n) != 0) return 43;
    return 0;
}
