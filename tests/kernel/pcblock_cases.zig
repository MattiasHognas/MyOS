//! Kernel test cases of a disk whose driver is a process
//! (`src/kernel/pcblock.zig`), on QEMU's `edu` device behind VT-d or
//! AMD-Vi (the `userdriver` and `userdriver_amd` scenarios): the kernel
//! makes a disk for the device, and `/test/blockdrv` drives it from ring
//! 3, its data moved by the device's DMA through the bus addresses of
//! each request (each DMA takes QEMU 100 ms, so the data is a few pages
//! a check; where it is not what is tested the driver ends requests
//! without moving any). In order: the disk registered at the first
//! attach; reads and writes of the page cache's pages and of a buffer
//! that is not whole pages, read back; the device writing into a
//! write's pages, reading past them and reading them once ended, each
//! stopped; an attach of another geometry refused; ends with tags of no
//! request the driver has, and a counter that cannot be, refused; a
//! driver killed with requests it took and did not end, which its next
//! run ends once each, none lost; every slot in flight and no more; a
//! driver that holds a request too long killed by the kernel; the rings'
//! counters past their wrap; requests copied through the disk's pool,
//! a driver killed with some of them; a request with no driver ended with
//! `NoDevice` once it waited too long. Returns 0, or the number of the
//! first failing check; null where there is no edu device.

const std = @import("std");
const kernel_root = @import("root");
const pmm = kernel_root.kernel.pmm;
const pcidev = kernel_root.kernel.pcidev;
const pcblock = kernel_root.kernel.pcblock;
const process = kernel_root.kernel.process;
const timer = kernel_root.kernel.timer;
const heap = kernel_root.kernel.heap;
const iommu = kernel_root.drivers.iommu;
const blk = kernel_root.kernel.block.device;
const helpers = @import("helpers.zig");

const PROGRAM = "/test/blockdrv";
const KILLED: u64 = 128 + 9;

/// A request started without waiting, and how often and how it ended.
const End = struct {
    ending: blk.Ending = .{ .done = onEnd },
    times: std.atomic.Value(u32) = .init(0),
    code: std.atomic.Value(u16) = .init(0xFFFF),
};

fn onEnd(e: *blk.Ending, code: u16) callconv(.c) void {
    const x: *End = @fieldParentPtr("ending", e);
    x.code.store(code, .release);
    _ = x.times.fetchAdd(1, .acq_rel);
}

/// Here, not on the stack: one for every slot and one more.
var ends: [257]End = undefined;

var slot: *pcidev.Slot = undefined;
var disk: *pcblock.Disk = undefined;
var path_buf: [32]u8 = undefined;
var path: []const u8 = undefined;

fn eduSlot() ?*pcidev.Slot {
    for (pcidev.all()) |*s| {
        if (s.dev.vendor == 0x1234 and s.dev.device == 0x11e8) return s;
    }
    return null;
}

fn start(mode: []const u8, fresh: bool) ?*process.Process {
    const args: []const []const u8 = if (fresh) &.{ PROGRAM, path, mode, "fresh" } else &.{ PROGRAM, path, mode };
    return process.spawnPath(PROGRAM, .{ .argv = args }) catch null;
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

const Span = struct { from: usize, n: usize, times: u32 };

fn endedTimes(arg: Span) bool {
    for (ends[arg.from..][0..arg.n]) |*e| if (e.times.load(.acquire) < arg.times) return false;
    return true;
}

fn ready(_: void) bool {
    return pcblock.isReady(disk);
}

fn registered(_: void) bool {
    return disk.device.load(.acquire) != null;
}

fn noClaim(_: void) bool {
    return @atomicLoad(?*pcidev.Claim, &slot.claim, .acquire) == null;
}

/// Pages of the page allocator, and what is in them.
fn pageOf(phys: u64) *blk.Page {
    return @ptrCast(@alignCast(pmm.physToVirt(phys)));
}

fn fill(p: *blk.Page, seed: u8) void {
    for (p, 0..) |*b, i| b.* = @truncate(i *% 31 +% seed);
}

fn holds(p: *const blk.Page, seed: u8) bool {
    for (p, 0..) |b, i| if (b != @as(u8, @truncate(i *% 31 +% seed))) return false;
    return true;
}

pub fn run() ?u32 {
    slot = eduSlot() orelse return null;
    path = std.fmt.bufPrint(&path_buf, "{s}", .{slot.path[0..slot.path_len]}) catch return 1;
    disk = slot.disk orelse (pcblock.make(slot, "pcblk0") orelse return 2);
    var pages: [8]u64 = undefined;
    for (&pages) |*p| p.* = pmm.alloc() orelse return 3;
    defer for (pages) |p| pmm.free(p);
    // Each request's own pages mapped, as the steps test, but where they
    // test the pool.
    disk.pool_max_set = 0;
    const r = steps(&pages);
    // Whatever failed, no driver left behind.
    disk.wait_ns = pcblock.WAIT_NS;
    disk.hold_ns = pcblock.HOLD_NS;
    disk.pool_max_set = null;
    return r;
}

fn steps(pages: *[8]u64) u32 {
    const s = &disk.stats;
    const faults_before = slot.faults;

    // The first driver: the disk registered as it said it is.
    var p = start("serve", true) orelse return 10;
    if (!waitFor(10_000, ready, {})) return 11;
    if (!waitFor(10_000, registered, {})) return 12;
    const dev = disk.device.load(.acquire).?;
    if (dev.block_size != 512 or dev.blocks != 4096 or !std.mem.eql(u8, dev.model, "MyOS fake disk")) return 13;

    // Pages written as they are (three, one request), and a buffer that
    // is not whole pages (copied); read back both ways.
    for (0..3) |k| fill(pageOf(pages[k]), @intCast(k + 1));
    const w3 = [3]*const blk.Page{ pageOf(pages[0]), pageOf(pages[1]), pageOf(pages[2]) };
    dev.writePages(8, 24, &w3) catch return 14;
    const buf = heap.allocator.alloc(u8, 1025) catch return 15;
    defer heap.allocator.free(buf);
    for (buf[1..], 0..) |*b, i| b.* = @truncate(i *% 7 +% 5);
    dev.write(100, 2, buf[1..]) catch return 16;
    dev.flush() catch return 17;
    for (3..6) |k| @memset(pageOf(pages[k]), 0);
    const r3 = [3]*blk.Page{ pageOf(pages[3]), pageOf(pages[4]), pageOf(pages[5]) };
    dev.readPages(8, 24, &r3) catch return 18;
    for (0..3) |k| if (!holds(pageOf(pages[3 + k]), @intCast(k + 1))) return 19;
    const back = heap.allocator.alloc(u8, 1025) catch return 20;
    defer heap.allocator.free(back);
    dev.read(100, 2, back[1..]) catch return 21;
    if (!std.mem.eql(u8, back[1..], buf[1..])) return 22;
    if (s.bad_tags != 0 or s.bad_counters != 0 or slot.faults != faults_before) return 23;
    if (kill(p) != KILLED) return 24;

    // The device reaching outside a write's pages: stopped; the page as
    // it was, written as it was.
    fill(pageOf(pages[6]), 0x40);
    p = start("stray", false) orelse return 30;
    const w1 = [1]*const blk.Page{pageOf(pages[6])};
    dev.writePages(300, 8, &w1) catch return 31;
    if (helpers.waitUntilGone(p) != 0) return 32;
    if (!holds(pageOf(pages[6]), 0x40)) return 33;
    if (slot.faults < faults_before + 3) return 34;

    // Another geometry: refused.
    const refused = s.refused;
    if (!waitFor(2_000, noClaim, {})) return 40;
    p = start("geometry", false) orelse return 41;
    if (helpers.waitUntilGone(p) != 0) return 42;
    if (s.refused != refused + 1) return 43;

    // Tags of no request the driver has, and a counter that cannot be.
    const bad_tags = s.bad_tags;
    const bad_status = s.bad_status;
    const bad_counters = s.bad_counters;
    for (ends[0..2]) |*e| e.* = .{};
    p = start("badtags", false) orelse return 50;
    const one = [1]*const blk.Page{pageOf(pages[7])};
    dev.startPages(400, 8, &one, true, &ends[0].ending) catch return 51;
    dev.startPages(408, 8, &one, false, &ends[1].ending) catch return 52;
    if (helpers.waitUntilGone(p) != 0) return 53;
    if (ends[0].times.load(.acquire) != 1 or ends[0].code.load(.acquire) != 0) return 54;
    if (ends[1].times.load(.acquire) != 1 or ends[1].code.load(.acquire) != blk.codeOf(error.Io)) return 55;
    if (s.bad_tags != bad_tags + 4 or s.bad_status != bad_status + 1 or s.bad_counters != bad_counters + 1) return 56;

    // A driver killed with requests it took: its next run ends each of
    // them once, the data whole.
    // A request ended while the driver has another: ended by the
    // kernel's thread, its pages unmapped before.
    if (late(dev, pages)) |n| return n;

    if (death(dev, pages)) |n| return n;

    // Every slot in flight and no more, held by a driver until the
    // kernel kills it; the next ends them all, and as many again, the
    // rings' counters past their wrap.
    if (full(dev, pages)) |n| return n;

    // Requests copied through the pool, a driver killed with some.
    if (pooled(dev, pages)) |n| return n;

    // No driver: a request ends with `NoDevice` once it waited too long.
    const no_device = s.no_device;
    disk.wait_ns = 500 * std.time.ns_per_ms;
    const r1 = [1]*blk.Page{pageOf(pages[7])};
    if (dev.readPages(0, 8, &r1)) |_| return 90 else |e| if (e != error.NoDevice) return 91;
    if (s.no_device != no_device + 1) return 92;
    if (disk.tags.free_count != 256) return 93;
    return 0;
}

/// The pages of the window's requests still mapped, as each of `late`'s
/// two requests ended.
var mapped_at_end: [2]std.atomic.Value(u64) = .{ .init(0), .init(0) };

fn onLateEnd(e: *blk.Ending, code: u16) callconv(.c) void {
    const x: *End = @fieldParentPtr("ending", e);
    const k: usize = if (x == &ends[0]) 0 else 1;
    mapped_at_end[k].store(@as(*volatile u64, &disk.window.ids.used).*, .release);
    onEnd(e, code);
}

/// Two writes of a page each, served one after the other: the first
/// ends while the driver has the second, so the kernel's thread ends it
/// (`pcblock.finish`, from `ender`); as it ends, its page is no longer
/// mapped (the second's alone is), and as the second ends, none is.
fn late(dev: *const blk.Device, pages: *[8]u64) ?u32 {
    const s = &disk.stats;
    const p = start("serve", false) orelse return 120;
    if (!waitFor(10_000, ready, {})) return 121;
    const deferred = s.deferred;
    for (0..2) |k| {
        ends[k] = .{ .ending = .{ .done = onLateEnd } };
        mapped_at_end[k].store(99, .monotonic);
        fill(pageOf(pages[k]), @intCast(0x60 + k));
    }
    for (0..2) |k| {
        const one = [1]*const blk.Page{pageOf(pages[k])};
        dev.startPages(600 + 8 * k, 8, &one, true, &ends[k].ending) catch return 122;
    }
    if (!waitFor(10_000, endedTimes, Span{ .from = 0, .n = 2, .times = 1 })) return 123;
    for (ends[0..2]) |*e| if (e.code.load(.acquire) != 0) return 124;
    if (s.deferred == deferred) return 125;
    if (mapped_at_end[0].load(.acquire) != 1) return 126;
    if (mapped_at_end[1].load(.acquire) != 0) return 127;
    if (kill(p) != KILLED) return 128;
    if (!waitFor(2_000, noClaim, {})) return 129;
    return null;
}

fn death(dev: *const blk.Device, pages: *[8]u64) ?u32 {
    const s = &disk.stats;
    var p = start("hold-2", false) orelse return 60;
    const sent = s.sent;
    const resent = s.resent;
    const requeued = s.requeued;
    const ended = s.ended;
    for (0..4) |k| {
        ends[k] = .{};
        fill(pageOf(pages[k]), @intCast(0x80 + k));
    }
    for (0..4) |k| {
        const one = [1]*const blk.Page{pageOf(pages[k])};
        dev.startPages(200 + 8 * k, 8, &one, true, &ends[k].ending) catch return 61;
    }
    if (!waitFor(10_000, endedTimes, Span{ .from = 0, .n = 2, .times = 1 })) return 62;
    timer.sleepMs(200); // the other two taken, and held
    if (ends[2].times.load(.acquire) != 0 or ends[3].times.load(.acquire) != 0) return 63;
    if (kill(p) != KILLED) return 64;
    if (s.requeued != requeued + 2) return 65;
    if (ends[2].times.load(.acquire) != 0) return 66;
    p = start("serve", false) orelse return 67;
    if (!waitFor(10_000, endedTimes, Span{ .from = 0, .n = 4, .times = 1 })) return 68;
    for (ends[0..4]) |*e| if (e.times.load(.acquire) != 1 or e.code.load(.acquire) != 0) return 69;
    if (s.sent != sent + 6 or s.resent != resent + 2 or s.ended != ended + 4) return 70;
    // Read back, with the stray driver's write.
    for (0..4) |k| {
        const one = [1]*blk.Page{pageOf(pages[4])};
        dev.readPages(200 + 8 * k, 8, &one) catch return 71;
        if (!holds(pageOf(pages[4]), @intCast(0x80 + k))) return 72;
    }
    const one = [1]*blk.Page{pageOf(pages[4])};
    dev.readPages(300, 8, &one) catch return 73;
    if (!holds(pageOf(pages[4]), 0x40)) return 74;
    if (kill(p) != KILLED) return 75;
    return null;
}

/// Requests copied through the disk's pool: four writes of a page, the
/// last two taken by a driver that is killed with them; their pages
/// changed after they were made, which changes nothing written (their
/// data was copied into the pool then); the next run sends them again
/// from the pool, and each reads back as it was, through the pool too.
/// The device is given the pool's bus addresses only, and none faults.
fn pooled(dev: *const blk.Device, pages: *[8]u64) ?u32 {
    const s = &disk.stats;
    disk.pool_max_set = pcblock.POOL_MOST;
    defer disk.pool_max_set = 0;
    const before = s.pooled;
    const faults = slot.faults;
    var p = start("hold-2", false) orelse return 100;
    if (!waitFor(10_000, ready, {})) return 101;
    if (@atomicLoad(u32, &disk.pool_max, .monotonic) == 0) return 102;
    for (0..4) |k| {
        ends[k] = .{};
        fill(pageOf(pages[k]), @intCast(0xA0 + k));
    }
    for (0..4) |k| {
        const one = [1]*const blk.Page{pageOf(pages[k])};
        dev.startPages(500 + 8 * k, 8, &one, true, &ends[k].ending) catch return 103;
    }
    if (!waitFor(10_000, endedTimes, Span{ .from = 0, .n = 2, .times = 1 })) return 104;
    timer.sleepMs(200); // the other two taken, and held
    if (ends[2].times.load(.acquire) != 0 or ends[3].times.load(.acquire) != 0) return 105;
    for (2..4) |k| fill(pageOf(pages[k]), 0x11);
    if (kill(p) != KILLED) return 106;
    p = start("serve", false) orelse return 107;
    if (!waitFor(10_000, endedTimes, Span{ .from = 0, .n = 4, .times = 1 })) return 108;
    for (ends[0..4]) |*e| if (e.code.load(.acquire) != 0) return 109;
    for (0..4) |k| {
        const one = [1]*blk.Page{pageOf(pages[4])};
        @memset(pageOf(pages[4]), 0);
        dev.readPages(500 + 8 * k, 8, &one) catch return 110;
        if (!holds(pageOf(pages[4]), @intCast(0xA0 + k))) return 111;
    }
    if (s.pooled < before + 8) return 112;
    if (slot.faults != faults) return 113;
    if (kill(p) != KILLED) return 114;
    if (!waitFor(2_000, noClaim, {})) return 115;
    return null;
}

fn full(dev: *const blk.Device, pages: *[8]u64) ?u32 {
    const s = &disk.stats;
    disk.hold_ns = 500 * std.time.ns_per_ms;
    const kills = s.watchdog_kills;
    const resent = s.resent;
    var p = start("hold-0", false) orelse return 80;
    const one = [1]*const blk.Page{pageOf(pages[7])};
    for (ends[0..257]) |*e| e.* = .{};
    for (0..256) |k| dev.startPages(8 * (k % 512), 8, &one, false, &ends[k].ending) catch return 81;
    // No slot is free: not started.
    if (dev.startPages(0, 8, &one, false, &ends[256].ending)) |_| return 82 else |_| {}
    // Killed by the kernel, the requests to the next driver.
    if (helpers.waitUntilGone(p) != KILLED) return 83;
    if (s.watchdog_kills != kills + 1) return 84;
    disk.hold_ns = pcblock.HOLD_NS;
    p = start("nodata", false) orelse return 85;
    if (!waitFor(10_000, endedTimes, Span{ .from = 0, .n = 256, .times = 1 })) return 86;
    if (s.resent != resent + 256) return 87;
    for (0..256) |k| {
        ends[k] = .{};
        dev.startPages(8 * (k % 512), 8, &one, true, &ends[k].ending) catch return 88;
    }
    if (!waitFor(10_000, endedTimes, Span{ .from = 0, .n = 256, .times = 1 })) return 89;
    for (ends[0..256]) |*e| if (e.times.load(.acquire) != 1 or e.code.load(.acquire) != 0) return 94;
    // A request larger than the driver takes: cut in two.
    const sent = s.sent;
    var twelve: [12]*const blk.Page = undefined;
    for (&twelve) |*x| x.* = pageOf(pages[7]);
    dev.writePages(1000, 96, &twelve) catch return 95;
    if (s.sent != sent + 2) return 96;
    if (kill(p) != KILLED) return 97;
    if (!waitFor(2_000, noClaim, {})) return 98;
    return null;
}
