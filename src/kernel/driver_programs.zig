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
//!
//! Starting again: a moment after the end, longer each time one ends
//! soon after it started (a driver that cannot bring its device up must
//! not take a CPU starting over and over), back to the shortest once one
//! has run a while.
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

const log = std.log.scoped(.drivers);

/// What a driver program drives: a network card, whose card the kernel
/// makes before the driver's first start (`pcinet.zig`), or input
/// devices, which its drivers make (`pcinput.zig`).
const Kind = enum { net, input };

/// The driver programs there are, by name.
const programs = [_]struct { name: []const u8, kind: Kind }{
    .{ .name = "e1000e", .kind = .net },
    .{ .name = "virtio_net", .kind = .net },
    .{ .name = "virtio_input", .kind = .input },
    .{ .name = "xhci", .kind = .input },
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
pub fn find(tar: []const u8) void {
    var cards: usize = 0;
    for (programs) |program| {
        const name = program.name;
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, DIR ++ "{s}", .{name}) catch unreachable;
        const fs = tarfs.use(tar);
        const node = fs.lookup(fs.ctx, path) orelse {
            log.warn("no driver program /{s}", .{path});
            continue;
        };
        const image: []const u8 = @as([*]const u8, @ptrFromInt(node.ctx))[0..node.size];
        const desc = descriptorOf(image) catch |e| {
            log.err("/{s}: {s}: not starting it", .{ path, @errorName(e) });
            continue;
        };
        for (pcidev.all()) |*s| {
            if (!matches(&desc, s.dev) or n_running == MAX_RUNNING) continue;
            const r = &running[n_running];
            r.* = .{ .name = name, .image = image, .slot = s, .card = null };
            if (program.kind == .net) {
                var card_name: [16]u8 = undefined;
                const n = std.fmt.bufPrint(&card_name, "{s}{d}", .{ name, cards }) catch name;
                r.card = pcinet.make(s, n) orelse {
                    log.warn("{s}: no card for it", .{s.nodeName()});
                    continue;
                };
                cards += 1;
            }
            // Input devices: their event devices come with the driver.
            if (program.kind == .input) {
                r.inputs = pcinput.make(s) orelse {
                    log.warn("{s}: no input for it", .{s.nodeName()});
                    continue;
                };
            }
            n_running += 1;
        }
        // A device the program matches that cannot be handed out has no
        // driver: one that runs in the kernel's ring is never made.
        for (pci.devices()) |d| {
            if (!matches(&desc, d)) continue;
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
        const p = process.spawn(r.name, r.image, .{ .argv = &.{ r.name, path_buf[0..node_path.len] } }) catch |e| {
            log.err("{s} for {s} could not be started: {s}", .{ r.name, r.slot.nodeName(), @errorName(e) });
            timer.sleepMs(RESTART_MAX_MS);
            continue;
        };
        const began = timer.now();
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
        pause_ms = if (ran_ms >= RAN_LONG_MS) RESTART_MIN_MS else @min(pause_ms * 2, RESTART_MAX_MS);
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
