//! Kernel test cases of a DRM render node whose driver is a process
//! (`src/kernel/drm/served.zig`), on QEMU's `edu` device behind VT-d or
//! AMD-Vi (the `userdriver` and `userdriver_amd` scenarios):
//! `/test/drmdrv` drives the device from ring 3 and serves
//! `/dev/dri/renderD<n>`, whose driver's range the kernel forwards to it;
//! `/test/drmuse` uses the node as a GPU's Mesa driver would. In order:
//! the node made at the driver's attach; libdrm's `drmGetVersion` naming
//! it, the node in `/sys`, a buffer the driver makes (filled by its
//! device through the IOMMU) mapped by a program, exported as a `dma-buf`
//! and imported by another, its last handle closed and the driver freeing
//! it, an event of the driver's waking a `poll`, sync objects signalled by
//! the driver's submits; under a profile's `limit gpu 1M` a 2 MiB buffer
//! the driver makes refused and smaller ones given; a buffer in the
//! device's BAR mapped by a program, exported as a `dma-buf` that alone
//! holds it once its handle and mapping are gone, imported, mapped by
//! another program that sees the device's answers through it, then freed
//! by the driver, each program's next touch `SIGBUS`; a call the driver
//! never answers ended with `ENODEV` when the driver is killed, and a
//! submit's fence it never signalled signalled with `ENODEV` for the
//! process that waits for it, the buffers of the program still its own,
//! the node then served by the next driver; a buffer in the BAR mapped
//! by a program and through its `dma-buf` by another while the driver is
//! killed, the mappings taken back before the device is claimed again
//! and both programs' touches after `SIGBUS`; the device given back
//! after the last, no buffer of the driver's left, none in its BAR.
//! Returns 0, or the number of the first failing check; null where there
//! is no edu device.

const std = @import("std");
const kernel_root = @import("root");
const pcidev = kernel_root.kernel.pcidev;
const pcnode = kernel_root.kernel.pcnode;
const drm = kernel_root.kernel.drm;
const served = kernel_root.kernel.drm_served;
const process = kernel_root.kernel.process;
const timer = kernel_root.kernel.timer;
const profiles = kernel_root.kernel.profiles;
const profile_table = kernel_root.kernel.profile_table;
const heap = kernel_root.kernel.heap;
const helpers = @import("helpers.zig");

const DRIVER = "/test/drmdrv";
const USER = "/test/drmuse";
const KILLED: u64 = 128 + 9;
/// What `faultedBy` gives for a program killed for its fault on a page
/// no longer there (`SIGBUS`).
const SIGBUSED: u64 = 1000 + 7;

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

/// The node made, served, and its device found by its minor: the attach
/// enters the device there last, after the node has it.
fn drmServed(_: void) bool {
    const n = @atomicLoad(?*pcnode.Node, &slot.drm_node, .acquire) orelse return false;
    const d = n.drm orelse return false;
    return pcnode.isServed(n) and served.byMinor(d.minor) == d;
}

fn unserved(n: *pcnode.Node) bool {
    return !pcnode.isServed(n);
}

/// The call the program makes that the driver never answers, after the
/// one that makes its buffer: out, and counted.
const Held = struct { n: *pcnode.Node, calls: u64 };

/// And its submit's fence, which the driver never signals, out, and its
/// other process waiting for it.
fn heldOut(h: Held) bool {
    return @atomicLoad(u64, &h.n.stats.calls, .monotonic) >= h.calls + 2 and pcnode.outstanding(h.n) == 1 and
        served.fencesOf(h.n.drm.?) == 1 and drm.syncobj.waiting.load(.acquire) >= 1;
}

var table_buf: [256]u8 = undefined;

/// `/test/drmuse limited` run under a profile of `limit gpu 1M` that
/// reads `/dev`: null, or the number of the failing check.
fn limited(minor: []const u8) ?u32 {
    var w = profile_table.Writer.init(&table_buf);
    w.program(USER, &.{"/dev"}, &.{}, &.{}, &.{}, .{ .gpu = 1 << 20 }) catch return 50;
    const bytes = heap.allocator.dupe(u8, w.bytes()) catch return 51;
    _ = profiles.load(bytes) catch return 52;
    defer profiles.unload();
    const code = helpers.runProgramArgs(USER, &.{ USER, "exec-limited", minor }, &.{}) orelse return 53;
    if (code != 0) {
        kernel_root.print("  /test/drmuse limited failed check {d}\n", .{code});
        return 54;
    }
    return null;
}

/// The call `drmuse bar` makes that the driver never answers: out. It is
/// the third the driver is asked: after the one that gives the buffer and
/// the one its other program asks about it (which is out for a moment
/// too, and must be answered before the driver is killed).
fn barHeld(h: Held) bool {
    return @atomicLoad(u64, &h.n.stats.calls, .monotonic) >= h.calls + 3 and pcnode.outstanding(h.n) == 1;
}

/// How `p` ended: its exit status, or 1000 and the signal it was killed
/// with for a fault of its program.
fn faultedBy(p: *process.Process) u64 {
    process.retain(p);
    defer process.release(p);
    const code = helpers.waitUntilGone(p);
    const sig = p.term_signal.load(.acquire);
    return if (code == 255 and sig != 0) 1000 + @as(u64, sig) else code;
}

fn zappedPast(a: struct { *served.Dev, u64 }) bool {
    return served.statsOf(a[0])[0].zapped > a[1];
}

fn noZaps(_: void) bool {
    return slot.zaps.load(.seq_cst) == 0;
}

/// No buffer in a BAR left: their driver, programs and `dma-buf`s gone.
fn noBarBuffers(_: void) bool {
    return drm.bar_mem.liveCount() == 0;
}

fn noBuffers(d: *served.Dev) bool {
    return served.statsOf(d)[1] == 0;
}

fn noClaim(_: void) bool {
    return @atomicLoad(?*pcidev.Claim, &slot.claim, .acquire) == null;
}

pub fn run() ?u32 {
    slot = eduSlot() orelse return null;
    path = std.fmt.bufPrint(&path_buf, "{s}", .{slot.path[0..slot.path_len]}) catch return 1;
    return steps();
}

fn steps() u32 {
    const gems_before = drm.counts().gems;
    const files_before = drm.counts().files;

    // The driver: its node made, of the device's number.
    var p = start() orelse return 10;
    if (!waitFor(10_000, drmServed, {})) {
        _ = kill(p);
        return 11;
    }
    const n = slot.drm_node.?;
    const d = n.drm.?;
    if (d.minor != served.FIRST_MINOR + pcidev.indexOf(slot)) return 12;
    if (served.byMinor(d.minor) != d) return 13;

    // Used by programs.
    var minor_buf: [12]u8 = undefined;
    const minor = std.fmt.bufPrint(&minor_buf, "{d}", .{d.minor}) catch return 20;
    const code = helpers.runProgramArgs(USER, &.{ USER, "use", minor, slot.nodeName() }, &.{}) orelse return 21;
    if (code != 0) {
        kernel_root.print("  /test/drmuse use failed check {d}\n", .{code});
        _ = kill(p);
        return 22;
    }
    const s, const bufs = served.statsOf(d);
    // The buffer made, given three times (made, and named back to the
    // maker and to the importer with their offsets), freed; the event
    // sent.
    if (s.buffers < 1 or s.given < 3 or s.freed < 1 or s.events < 1) return 23;
    // The submits' fences made, each signalled by the driver.
    if (s.fences < 5 or s.signalled != s.fences or served.fencesOf(d) != 0) return 26;
    if (bufs != 0) return 24;
    if (drm.counts().gems != gems_before or drm.counts().files != files_before) return 25;

    // Its buffers charged to the program they are made for, under its
    // profile's `limit gpu`.
    if (limited(minor)) |e| {
        _ = kill(p);
        return e;
    }
    // The last buffer freed by the driver once the program is gone.
    if (!waitFor(5_000, noBuffers, d) or drm.counts().gems != gems_before or drm.accountsLive() != 0) {
        _ = kill(p);
        return 27;
    }

    // A buffer in the device's BAR, mapped by a program, then freed by
    // the driver: the program's next touch of it faults.
    const zapped_before = served.statsOf(d)[0].zapped;
    const freed = faultedBy(process.spawnPath(USER, .{ .argv = &.{ USER, "barfree", minor } }) catch return 60);
    if (freed != SIGBUSED) {
        kernel_root.print("  /test/drmuse barfree ended with {d}\n", .{freed});
        _ = kill(p);
        return 61;
    }
    if (served.statsOf(d)[0].zapped != zapped_before + 1 or served.statsOf(d)[0].bar_buffers < 2) {
        _ = kill(p);
        return 62;
    }
    if (!waitFor(5_000, noBuffers, d) or drm.counts().gems != gems_before or drm.accountsLive() != 0) {
        _ = kill(p);
        return 63;
    }

    // A call the driver never answers: ended by its kill; the buffer the
    // program made stays its own; the node opened again waits for the
    // next driver.
    const calls = @atomicLoad(u64, &n.stats.calls, .monotonic);
    const user = process.spawnPath(USER, .{ .argv = &.{ USER, "pending", minor } }) catch return 30;
    if (!waitFor(10_000, heldOut, Held{ .n = n, .calls = calls })) {
        _ = kill(user);
        _ = kill(p);
        return 31;
    }
    if (kill(p) != KILLED) return 32;
    if (!waitFor(5_000, unserved, n)) return 33;
    if (served.statsOf(d)[1] != 0) return 34;
    // Its fence never signalled was signalled at its end.
    if (served.fencesOf(d) != 0 or served.statsOf(d)[0].orphaned != 1) return 38;
    p = start() orelse return 35;
    const pending = helpers.waitUntilGone(user);
    if (pending != 0) {
        kernel_root.print("  /test/drmuse pending failed check {d}\n", .{pending});
        _ = kill(p);
        return 36;
    }
    if (slot.drm_node != n or n.drm != d or n.generation < 2) return 37;

    // A buffer in the BAR mapped by a program while the driver is killed:
    // the mapping taken back before the device is claimed again, so the
    // next driver has the BAR; the program's touch after faults.
    const zapped = served.statsOf(d)[0].zapped;
    const bar_calls = @atomicLoad(u64, &n.stats.calls, .monotonic);
    const holder = process.spawnPath(USER, .{ .argv = &.{ USER, "bar", minor } }) catch return 70;
    if (!waitFor(10_000, barHeld, Held{ .n = n, .calls = bar_calls })) {
        _ = kill(holder);
        _ = kill(p);
        return 71;
    }
    if (kill(p) != KILLED) return 72;
    if (!waitFor(5_000, zappedPast, .{ d, zapped })) return 73;
    if (!waitFor(5_000, noZaps, {})) return 74;
    p = start() orelse return 75;
    const touched = faultedBy(holder);
    if (touched != SIGBUSED) {
        kernel_root.print("  /test/drmuse bar ended with {d}\n", .{touched});
        _ = kill(p);
        return 76;
    }
    if (!waitFor(10_000, drmServed, {}) or n.generation < 3) {
        _ = kill(p);
        return 77;
    }

    // The last driver killed: the device given back, no buffer of it left
    // and none of the programs'.
    if (kill(p) != KILLED) return 40;
    if (!waitFor(5_000, noClaim, {})) return 41;
    if (pcnode.isServed(n)) return 42;
    if (served.statsOf(d)[1] != 0) return 43;
    if (drm.counts().gems != gems_before or drm.counts().files != files_before) return 44;
    if (drm.syncobj.live.load(.acquire) != 0) return 45;
    if (!waitFor(5_000, noBarBuffers, {})) return 46;
    return 0;
}
