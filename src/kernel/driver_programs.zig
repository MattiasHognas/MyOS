//! The drivers that run as processes: found in the initrd, matched with
//! the devices that can be handed to a process (`pcidev.zig`), started,
//! and started again whenever one ends.
//!
//! A driver program is a static ELF at `/usr/lib/myos/drivers/<name>`
//! that declares what it is in a section of its own, `.myos_driver`
//! (`driver.Descriptor`): the interface version it was written for and
//! the devices it matches. For each device it matches, a thread of the
//! kernel's watches over one copy of it: it starts the program from the
//! initrd's bytes (what is mounted over the root later does not change
//! it), with the device's node as its argument, waits for its end, and
//! starts it again. A network card gets the kernel's network device
//! before the first start (`pcinet.zig`), so the stack has its card from
//! boot on, and the card's link is down while no driver runs.
//! Input devices (a virtio keyboard, a USB controller's keyboards and
//! mice) get their event devices from their first driver
//! (`pcinput.zig`), and keep them while drivers come and go.
//! An NVMe controller gets the kernel's disk before the first start
//! (`pcblock.zig`), named in the order the controllers were found
//! (`nvme0n1`, `nvme1n1`, ...), registered when its driver first
//! attaches; the test kernel starts its build with the faults the tests
//! make (`/test/nvmedrv`) instead of the one that ships. There is no NVMe
//! driver in the kernel: a machine without an IOMMU has no NVMe disk.
//! A virtio-gpu gets the kernel's display before the first start
//! (`pcgpu.zig`), made DRM's card when its driver first attaches, and
//! made again as it was at each attach after. A Wi-Fi card is made a
//! radio (`pcradio.zig`) and its driver is not started: it is run by
//! hand until it has been tried on the card.
//!
//! Starting again: a moment after the end, longer each time one ends
//! soon after it started (a driver that cannot bring its device up must
//! not take a CPU starting over and over), back to the shortest once one
//! has run a while. A disk's driver that attached is started again after
//! the shortest pause: it brought its device up, and its end was a kill
//! or a crash.
//!
//! Why the kernel and not `init`: the network stack these drivers serve
//! is the kernel's and has its card from boot on; the test kernel and
//! every boot have the same drivers without an `init` of MyOS's (a tree
//! laid over the root may bring one of its own); and the claim's end,
//! which the kernel sees, is the driver's end. What it starts is only
//! what the initrd holds, with nothing taken from user space.

const std = @import("std");

const driver = @import("../drivers/driver.zig");
const pci = @import("../drivers/pci.zig");
const pcisys = @import("pcisys.zig");
const elf_image = @import("elf_image.zig");
const tarfs = @import("fs/tarfs.zig");
const pcidev = @import("pcidev.zig");
const iommu = @import("../drivers/iommu.zig");
const pcinet = @import("pcinet.zig");
const pcinput = @import("pcinput.zig");
const uapi = @import("../drivers/pcidev_uapi.zig");
const process = @import("process.zig");
const thread = @import("thread.zig");
const timer = @import("timer.zig");
const pcblock = @import("pcblock.zig");
const pcgpu = @import("pcgpu.zig");
const pcradio = @import("pcradio.zig");
const build_options = @import("build_options");

const log = std.log.scoped(.drivers);

/// What a driver program drives: a network card, whose card the kernel
/// makes before the driver's first start (`pcinet.zig`), input devices,
/// which its drivers make (`pcinput.zig`), or a disk, which the kernel
/// makes before the first start and registers at its first attach
/// (`pcblock.zig`), or a display, which the kernel makes before the first
/// start and makes DRM's card at its first attach (`pcgpu.zig`), or a
/// Wi-Fi radio, which the kernel makes and whose driver it does not start
/// (`pcradio.zig`: run by hand until it is tried on its card).
const Kind = enum { net, input, disk, display, radio };

/// The driver programs there are, by name.
/// `memlock`: the `RLIMIT_MEMLOCK` it is started with, for one that pins
/// more memory for DMA than the default 8 MiB (raised as whoever starts
/// a user-space driver on Linux raises it, to what the driver derives it
/// needs); null for the default.
const Program = struct { name: []const u8, kind: Kind, memlock: ?u64 = null };
const programs = [_]Program{
    .{ .name = "e1000e", .kind = .net },
    .{ .name = "virtio_net", .kind = .net },
    .{ .name = "virtio_input", .kind = .input },
    .{ .name = "xhci", .kind = .input },
    .{ .name = "nvme", .kind = .disk },
    .{ .name = "virtio_gpu", .kind = .display },
    .{ .name = "rtw89", .kind = .radio },
};
/// Where they are in the initrd (without the leading slash, as the
/// archive names them).
const DIR = "usr/lib/myos/drivers/";

/// The most drivers watched over: one per device handed out.
const MAX_RUNNING = 8;

/// One driver program over one device.
pub const Running = struct {
    name: []const u8,
    image: []const u8,
    slot: *pcidev.Slot,
    card: ?*pcinet.Card,
    /// The input devices it drives, for an input driver (`pcinput.zig`).
    inputs: ?*pcinput.Group = null,
    /// The disk it drives, for a disk's driver (`pcblock.zig`).
    disk: ?*pcblock.Disk = null,
    /// The display it drives, for a display's driver (`pcgpu.zig`).
    gpu: ?*pcgpu.Gpu = null,
    /// Its `RLIMIT_MEMLOCK` (`Program.memlock`).
    memlock: ?u64 = null,
    /// The process now (0 while none runs), and how many times one has
    /// been started.
    pid: std.atomic.Value(u64) = .init(0),
    starts: std.atomic.Value(u64) = .init(0),
    /// The driver said its device cannot be driven as it is (`uapi.DRIVER_UNUSABLE`).
    given_up: std.atomic.Value(bool) = .init(false),
};

var running: [MAX_RUNNING]Running = undefined;
var n_running: usize = 0;
var next_watch: std.atomic.Value(usize) = .init(0);

/// The drivers being watched over, for tests.
pub fn all() []Running {
    return running[0..n_running];
}

pub const Error = error{
    NotFound,
    /// No descriptor, or not a driver's.
    BadDescriptor,
    /// Written for another interface version.
    BadVersion,
};

/// What the driver program `binary` declares about itself.
pub fn descriptorOf(binary: []const u8) Error!driver.Descriptor {
    const sec = elf_image.findSection(binary, ".myos_driver") orelse return error.BadDescriptor;
    const size: usize = @sizeOf(driver.Descriptor);
    if (sec.size < size or sec.offset > binary.len or binary.len - sec.offset < size) return error.BadDescriptor;
    var d: driver.Descriptor = undefined;
    @memcpy(std.mem.asBytes(&d), binary[@intCast(sec.offset)..][0..size]);
    if (d.magic != driver.DESCRIPTOR_MAGIC) return error.BadDescriptor;
    if (d.version != driver.VERSION) return error.BadVersion;
    if (d.kind == .ids and d.n_ids > driver.MAX_DEVICE_IDS) return error.BadDescriptor;
    return d;
}

/// Whether the descriptor `d` matches `dev`.
pub fn matches(d: *const driver.Descriptor, dev: pci.Device) bool {
    const m: driver.Match = switch (d.kind) {
        .ids => .{ .ids = .{ .vendor = d.vendor, .ids = d.ids[0..d.n_ids] } },
        .class => .{ .class = .{ .class = d.class, .subclass = d.subclass, .progif = d.progif } },
    };
    return pci.matches(m, dev);
}

/// Find the driver programs in the initrd `tar` and the devices each
/// matches, and make a card of the kernel's for each network card among
/// them and an input for each input device. After the devices that can be
/// handed out are found, before the network stack takes its card.
/// What the kernel makes for device `s` before its driver `program`
/// starts: a card, a disk, a display or input devices, in `r`. False,
/// with a line said, when it cannot be made. Apart from `find`, whose
/// frame it would make too large.
noinline fn makeDevice(program: Program, s: *pcidev.Slot, r: *Running, cards: *usize, nvme_disks: *usize) bool {
    const name = program.name;
    switch (program.kind) {
        .net => {
            var card_name: [16]u8 = undefined;
            const n = std.fmt.bufPrint(&card_name, "{s}{d}", .{ name, cards.* }) catch name;
            r.card = pcinet.make(s, n) orelse {
                log.warn("{s}: no card for it", .{s.nodeName()});
                return false;
            };
            cards.* += 1;
        },
        .disk => {
            r.disk = makeDisk(s, nvme_disks.*) orelse {
                log.warn("{s}: no disk for it", .{s.nodeName()});
                return false;
            };
            nvme_disks.* += 1;
        },
        .display => r.gpu = pcgpu.make(s) orelse {
            log.warn("{s}: no display for it", .{s.nodeName()});
            return false;
        },
        // Input devices: their event devices come with the driver.
        .input => r.inputs = pcinput.make(s) orelse {
            log.warn("{s}: no input for it", .{s.nodeName()});
            return false;
        },
        // Made in `find`, never watched over.
        .radio => return false,
    }
    return true;
}

pub fn find(tar: []const u8) void {
    var cards: usize = 0;
    var nvme_disks: usize = 0;
    for (programs) |program| {
        const name = program.name;
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, DIR ++ "{s}", .{name}) catch unreachable;
        const fs = tarfs.use(tar);
        const node = fs.lookup(fs.ctx, path) orelse {
            log.warn("no driver program /{s}", .{path});
            continue;
        };
        const image: []const u8 = testImage(tar, name) orelse @as([*]const u8, @ptrFromInt(node.ctx))[0..node.size];
        const desc = descriptorOf(image) catch |e| {
            log.err("/{s}: {s}: not starting it", .{ path, @errorName(e) });
            continue;
        };
        for (pcidev.all()) |*s| {
            // A radio: made, its driver not started (run by hand).
            if (program.kind == .radio) {
                if (matches(&desc, s.dev) and pcradio.make(s) == null) log.warn("{s}: no radio for it", .{s.nodeName()});
                continue;
            }
            if (!matches(&desc, s.dev) or n_running == MAX_RUNNING) continue;
            const r = &running[n_running];
            r.* = .{ .name = name, .image = image, .slot = s, .card = null, .memlock = program.memlock };
            if (!makeDevice(program, s, r, &cards, &nvme_disks)) continue;
            n_running += 1;
            pcisys.setDriver(s.dev, name);
        }
        // A device the program matches that cannot be handed out has no
        // driver: one that runs in the kernel's ring is never made.
        for (pci.devices()) |d| {
            if (!matches(&desc, d) or pci.isBound(d)) continue;
            const handed = for (pcidev.all()) |*s| {
                if (s.dev.bus == d.bus and s.dev.dev == d.dev and s.dev.func == d.func) break true;
            } else false;
            if (!handed) log.warn("{x:0>2}:{x:0>2}.{d} ({s}) is left without a driver: {s}. " ++
                "Enable the IOMMU in the firmware settings (AMD-Vi or VT-d, often named \"IOMMU\" or \"SVM/VT-d\")", .{
                d.bus,                                                                            d.dev, d.func, name,
                if (iommu.vendor() == .none) "no IOMMU is on" else "the IOMMU does not cover it",
            });
        }
    }
}

/// The disk of NVMe controller `s`, `nvme<number>n1`. (A function of its
/// own: `find`'s frame stays small.)
noinline fn makeDisk(s: *pcidev.Slot, number: usize) ?*pcblock.Disk {
    var disk_name: [16]u8 = undefined;
    const n = std.fmt.bufPrint(&disk_name, "nvme{d}n1", .{number}) catch return null;
    return pcblock.make(s, n);
}

/// The test kernel's build of a driver program, in place of the one
/// that ships, where there is one: `/test/nvmedrv`, NVMe's with the test
/// kernel's faults (`drivers/nvme_main.zig`). Not in the benchmark's
/// kernel, which measures the driver as it ships.
fn testImage(tar: []const u8, name: []const u8) ?[]const u8 {
    if (!build_options.is_test or build_options.bench or !std.mem.eql(u8, name, "nvme")) return null;
    const fs = tarfs.use(tar);
    const node = fs.lookup(fs.ctx, "test/nvmedrv") orelse return null;
    return @as([*]const u8, @ptrFromInt(node.ctx))[0..node.size];
}

/// Start the drivers `find` found, each with a thread of the kernel's
/// that watches over it. After `/dev` is mounted.
pub fn start() void {
    for (running[0..n_running]) |*r| {
        _ = thread.spawn(watch, null) catch {
            log.err("{s}: no thread to watch over its driver", .{r.slot.nodeName()});
            continue;
        };
    }
}

/// The shortest and the longest wait before a driver is started again,
/// and how long one must have run for the wait to be the shortest again.
const RESTART_MIN_MS = 50;
const RESTART_MAX_MS = 10_000;
const RAN_LONG_MS = 10_000;

/// A thread of the kernel's over one driver: started, waited for, started
/// again.
fn watch() void {
    const r = &running[next_watch.fetchAdd(1, .monotonic)];
    var path_buf: [32]u8 = undefined;
    const node_path = r.slot.path[0..r.slot.path_len];
    @memcpy(path_buf[0..node_path.len], node_path);
    var pause_ms: u64 = RESTART_MIN_MS;
    while (true) {
        const p = process.spawn(r.name, r.image, .{ .argv = &.{ r.name, path_buf[0..node_path.len] }, .memlock = r.memlock }) catch |e| {
            log.err("{s} for {s} could not be started: {s}", .{ r.name, r.slot.nodeName(), @errorName(e) });
            timer.sleepMs(RESTART_MAX_MS);
            continue;
        };
        const began = timer.now();
        const attaches_before = if (r.disk) |d| @atomicLoad(u64, &d.stats.attaches, .acquire) else if (r.gpu) |g| pcgpu.attaches(g) else 0;
        r.pid.store(p.pid, .release);
        const n = r.starts.fetchAdd(1, .acq_rel) + 1;
        if (n == 1) log.info("{s} started for {s} (process {d})", .{ r.name, r.slot.nodeName(), p.pid }) else log.info("{s} started again for {s} (process {d}, start {d})", .{ r.name, r.slot.nodeName(), p.pid, n });
        const status = process.wait(p);
        r.pid.store(0, .release);
        if (r.card) |c| pcinet.lost(c);
        if (status == uapi.DRIVER_UNUSABLE) {
            log.warn("{s} for {s} cannot drive the device as it is: not starting it again", .{ r.name, r.slot.nodeName() });
            r.given_up.store(true, .release);
            return;
        }
        const ran_ms = (timer.now() - began) * (1000 / timer.HZ);
        // A disk's or a display's driver that attached served its device:
        // started again after the shortest pause, as one that ran long (it
        // was killed, or died, not one that cannot bring its device up).
        const attached = if (r.disk) |d| d.stats.attaches != attaches_before else if (r.gpu) |g| pcgpu.attaches(g) != attaches_before else false;
        pause_ms = if (ran_ms >= RAN_LONG_MS or attached) RESTART_MIN_MS else @min(pause_ms * 2, RESTART_MAX_MS);
        log.warn("{s} for {s} ended (status {d}) after {d} ms: starting it again in {d} ms", .{ r.name, r.slot.nodeName(), status, ran_ms, pause_ms });
        timer.sleepMs(pause_ms);
    }
}

/// Wait until every driver of input devices has attached all it found at
/// its start (`pcinput.ready`: their event devices made), for up to `ms`
/// milliseconds: false if one has not by then. For the boot, so that the
/// first program finds the input devices there as it finds the others,
/// and for the test kernel.
pub fn waitInputs(ms: u64) bool {
    const until = timer.now() + ms * timer.HZ / 1000;
    while (true) {
        const up = for (running[0..n_running]) |*r| {
            if (r.inputs) |g| if (!r.given_up.load(.acquire) and !pcinput.ready(g)) break false;
        } else true;
        if (up) return true;
        if (timer.now() >= until) return false;
        timer.sleepTicks(1);
    }
}

/// Wait until every card with a driver has it attached and its link up
/// as the stack has it (told, not only said by the driver),
/// for up to `ms` milliseconds: false if one has not by then. For the
/// test kernel's network cases and benchmarks, which start as soon as
/// the kernel has booted.
pub fn waitCards(ms: u64) bool {
    const until = timer.now() + ms * timer.HZ / 1000;
    while (true) {
        const up = for (running[0..n_running]) |*r| {
            if (r.card) |c| if (!r.given_up.load(.acquire) and !pcinet.stackHasLink(c)) break false;
        } else true;
        if (up) return true;
        if (timer.now() >= until) return false;
        timer.sleepTicks(1);
    }
}

/// Wait until every disk with a driver has it attached and serving, and
/// is registered with its partitions, for up to `ms` milliseconds
/// (a controller's CAP.TO can be several seconds): false if one has not
/// by then. For the boot, before the system's image is looked for on
/// the disks, and for the test kernel.
pub fn waitDisks(ms: u64) bool {
    const until = timer.now() + ms * timer.HZ / 1000;
    while (true) {
        const up = for (running[0..n_running]) |*r| {
            if (r.disk) |d| if (!r.given_up.load(.acquire) and (!pcblock.isReady(d) or d.device.load(.acquire) == null)) break false;
        } else true;
        if (up) return true;
        if (timer.now() >= until) return false;
        timer.sleepTicks(1);
    }
}

/// Wait until every display with a driver has been made DRM's card with
/// its outputs (`pcgpu.isReady`), for up to `ms` milliseconds: false if
/// one has not by then. For the boot, so that the first program finds
/// the card it will draw on, and for the test kernel.
pub fn waitDisplay(ms: u64) bool {
    const until = timer.now() + ms * timer.HZ / 1000;
    while (true) {
        const up = for (running[0..n_running]) |*r| {
            if (r.gpu) |g| if (!r.given_up.load(.acquire) and !pcgpu.isReady(g)) break false;
        } else true;
        if (up) return true;
        if (timer.now() >= until) return false;
        timer.sleepTicks(1);
    }
}

/// The display's driver killed (test kernel: a driver that ends, and the
/// display made again by the next). Its process, 0 for none.
pub fn killDisplayDriver() u64 {
    for (running[0..n_running]) |*r| {
        const g = r.gpu orelse continue;
        const pid = pcgpu.driverPid(g);
        if (pid != 0) _ = process.signalPid(pid, 9);
        return pid;
    }
    return 0;
}
