//! Kernel test cases of an NVMe disk whose driver is a process
//! (`drivers/nvme_driver.zig`, started by the kernel as `/test/nvmedrv`,
//! its build with the test kernel's faults), on the second NVMe
//! controller of the `nvme_proc` scenario, behind VT-d, beside the
//! first. The NVMe cases of the first disk run here too (`main.zig`,
//! through `nvme_target.zig`); these are the ones that kill the driver
//! or give the controller up: many large requests at once, a myfs volume written
//! while the driver is killed again and again, and a controller given up
//! on and brought back by the driver started again. Each returns 0, or
//! the number of the first failing check.

const std = @import("std");
const kernel_root = @import("root");
const pmm = kernel_root.kernel.pmm;
const pcblock = kernel_root.kernel.pcblock;
const driver_programs = kernel_root.kernel.driver_programs;
const process = kernel_root.kernel.process;
const thread = kernel_root.kernel.thread;
const timer = kernel_root.kernel.timer;
const vfs = kernel_root.kernel.vfs;
const pagecache = kernel_root.kernel.pagecache;
const myfsfs = kernel_root.kernel.fs.myfsfs;
const blk = kernel_root.kernel.block.device;
const helpers = @import("helpers.zig");
const target = helpers.nvme_target;

/// The second NVMe controller's disk (`nvme1n1`), if the machine has one.
pub fn disk() ?*pcblock.Disk {
    for (pcblock.all()) |*d| if (std.mem.eql(u8, d.nameOf(), "nvme1n1")) return d;
    return null;
}

/// The driver killed, and waited for until the next has attached and
/// serves the disk (up to 20 s). False if it did not come back.
pub fn killDriver(d: *pcblock.Disk) bool {
    const pid = pcblock.driverPid(d);
    if (pid == 0) return false;
    _ = process.signalPid(pid, 9);
    var waited: u64 = 0;
    while (pcblock.driverPid(d) == pid or !pcblock.isReady(d)) : (waited += 1) {
        if (waited >= 20_000) return false;
        timer.sleepMs(1);
    }
    return true;
}

// Many large requests at once.

const MANY = 256;
const MANY_PAGES = pcblock.MAX_PAGES;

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

var ends: [MANY]End = undefined;
var many_pages: [MANY_PAGES]*const blk.Page = undefined;
var many_phys: [MANY_PAGES]u64 = undefined;

/// 256 reads of 128 pages each (512 KiB, the most one request has),
/// queued while no driver runs (the driver killed), so that the next
/// gets all of them as it attaches: the kernel puts them in the ring a
/// few at a time, its lock held only for those; the driver spreads them
/// over all its queues (63 commands each), looking for their ends
/// before it waits; each ends once, without an error. The longest hold
/// of the lock is printed (`MYOS_NVME_PUMP_MAX_NS`).
pub fn many(d: *pcblock.Disk) u32 {
    const dev = d.device.load(.acquire) orelse return 1;
    const phys = &many_phys;
    var got: usize = 0;
    defer for (phys[0..got]) |p| pmm.free(p);
    while (got < MANY_PAGES) : (got += 1) {
        phys[got] = pmm.alloc() orelse return 2;
        many_pages[got] = @ptrCast(@alignCast(pmm.physToVirt(phys[got])));
    }
    const piece = d.piece;
    if (piece * dev.block_size != MANY_PAGES * 4096) return 3;
    for (&ends) |*e| e.* = .{};
    if (pcblock.driverCounters(d) == null) return 4;
    // No driver: the requests wait for the next.
    const pid = pcblock.driverPid(d);
    _ = process.signalPid(pid, 9);
    var waited: u64 = 0;
    while (pcblock.driverPid(d) == pid) : (waited += 1) {
        if (waited >= 10_000) return 5;
        timer.sleepMs(1);
    }
    @atomicStore(u64, &d.stats.pump_max_ns, 0, .monotonic);
    for (0..MANY) |k| {
        const lba = (k * piece) % (dev.blocks - piece);
        dev.startPages(lba, piece, &many_pages, false, &ends[k].ending) catch return 6;
    }
    waited = 0;
    while (true) : (waited += 1) {
        const all = for (&ends) |*e| {
            if (e.times.load(.acquire) == 0) break false;
        } else true;
        if (all) break;
        if (waited >= 60_000) return 7;
        timer.sleepMs(1);
    }
    for (&ends) |*e| if (e.times.load(.acquire) != 1 or e.code.load(.acquire) != 0) return 8;
    // The driver that took them is the one started after the kill: its
    // counters are its own, from its start.
    const c = pcblock.driverCounters(d) orelse return 9;
    for (c.queue_commands[0..@intCast(c.queues)]) |n| if (n == 0) return 10;
    if (c.queues < 2) return 11;
    // It looked for their ends before it waited for its interrupt.
    if (c.poll_ns == 0) return 13;
    kernel_root.print("MYOS_NVME_PUMP_MAX_NS {d}\n", .{@atomicLoad(u64, &d.stats.pump_max_ns, .monotonic)});
    if (!pcblock.isReady(d)) return 12;
    return 0;
}

// A myfs volume written while the driver is killed.

const FILE_BYTES = 96 * 1024;
const KILLS = 10;
var file_buf: [FILE_BYTES]u8 = undefined;
var check_buf: [4096]u8 = undefined;
var writer_files: std.atomic.Value(u32) = .init(0);
var writer_errors: std.atomic.Value(u32) = .init(0);
var writer_stop: std.atomic.Value(bool) = .init(false);
var writer_done: std.atomic.Value(bool) = .init(false);

fn fileByte(file: u32, at: usize) u8 {
    return @truncate(at *% 13 +% file *% 101 +% (at >> 9));
}

/// The names the files are written under, one after the other, a file
/// taking the place of the one written `NAMES` before it (the volume is
/// 31 MiB).
const NAMES = 48;

fn fileName(buf: []u8, file: u32) []const u8 {
    return std.fmt.bufPrint(buf, "/mnt/killed/f{d}", .{file % NAMES}) catch unreachable;
}

fn writerFailed(what: []const u8, file: u32, e: anyerror) void {
    kernel_root.print("  the writer's {s} of file {d} failed: {s}\n", .{ what, file, @errorName(e) });
    _ = writer_errors.fetchAdd(1, .monotonic);
}

/// Files written one after the other, a sync after every fourth, until
/// told to stop.
fn writer() void {
    defer writer_done.store(true, .release);
    var name_buf: [40]u8 = undefined;
    var file: u32 = 0;
    while (!writer_stop.load(.acquire)) : (file += 1) {
        for (&file_buf, 0..) |*b, i| b.* = fileByte(file, i);
        if (file >= NAMES) vfs.unlink(fileName(&name_buf, file)) catch |e| return writerFailed("unlink", file, e);
        const node = vfs.create(fileName(&name_buf, file)) catch |e| return writerFailed("create", file, e);
        defer vfs.release(&node);
        const n = vfs.write(&node, 0, &file_buf) catch |e| return writerFailed("write", file, e);
        if (n != file_buf.len) return writerFailed("write", file, error.Short);
        if (file % 4 == 3) vfs.syncAt("/mnt") catch |e| return writerFailed("sync", file, e);
        writer_files.store(file + 1, .release);
    }
}

/// The disk's myfs volume (its fourth partition) mounted, files written
/// to it by a thread while the driver is killed every 200 ms or so
/// (each time its next run takes the requests it had: `KILLS` times),
/// then synced and unmounted, the page cache emptied, mounted again and
/// every file read back whole. The volume is checked by `fsck-myfs` on
/// the host after the machine stops.
pub fn killedUnderWrites(d: *pcblock.Disk) u32 {
    myfsfs.mount("nvme1n1p4", "/mnt", false) catch return 1;
    var mounted = true;
    defer if (mounted) {
        myfsfs.unmount("/mnt") catch {};
    };
    vfs.mkdir("/mnt/killed") catch |e| if (e != error.Exists) return 2;
    writer_files.store(0, .monotonic);
    writer_errors.store(0, .monotonic);
    writer_stop.store(false, .monotonic);
    writer_done.store(false, .monotonic);
    _ = thread.spawn(writer, null) catch return 3;
    const starts_before = startsOf(d);
    var kills: u32 = 0;
    while (kills < KILLS) : (kills += 1) {
        timer.sleepMs(200);
        if (!killDriver(d)) {
            writer_stop.store(true, .release);
            while (!writer_done.load(.acquire)) timer.sleepMs(10);
            return 4;
        }
    }
    writer_stop.store(true, .release);
    var waited: u64 = 0;
    while (!writer_done.load(.acquire)) : (waited += 1) {
        if (waited >= 60_000) return 5;
        timer.sleepMs(1);
    }
    if (writer_errors.load(.acquire) != 0) return 6;
    if (startsOf(d) < starts_before + KILLS) return 7;
    const files = writer_files.load(.acquire);
    if (files < 2) return 8;
    vfs.syncAt("/mnt") catch return 9;
    myfsfs.unmount("/mnt") catch return 10;
    mounted = false;
    if (pagecache.dropAll() != 0) return 11;
    myfsfs.mount("nvme1n1p4", "/mnt", false) catch return 12;
    mounted = true;
    if (readBack(files)) |r| return r;
    kernel_root.print("  {d} files written while the driver was killed {d} times\n", .{ files, KILLS });
    return 0;
}

/// The files the writer finished last, under each name, read back whole: null, or the number
/// of the first failing check.
fn readBack(files: u32) ?u32 {
    var name_buf: [40]u8 = undefined;
    for (files -| NAMES..files) |f| {
        const file: u32 = @intCast(f);
        const node = vfs.lookup(fileName(&name_buf, file)) orelse return 13;
        defer vfs.release(&node);
        var at: usize = 0;
        while (at < FILE_BYTES) : (at += check_buf.len) {
            if ((vfs.readChecked(&node, at, &check_buf) catch return 14) != check_buf.len) return 15;
            for (check_buf[0..], at..) |b, i| if (b != fileByte(file, i)) return 16;
        }
    }
    return null;
}

fn startsOf(d: *pcblock.Disk) u64 {
    for (driver_programs.all()) |*r| if (r.disk == d) return r.starts.load(.acquire);
    return 0;
}
