//! The GB20x's driver once GSP-RM runs: its parts joined over one object
//! layer (`nvidia_rm.zig`).
//!
//! - **Memory** (`nvidia_mem.zig`): the VRAM heap, BAR 1's windows (the
//!   CPU's view of BAR 1 given by the caller), the GPU's page tables.
//! - **Channels** (`nvidia_chan.zig`) over the memory's interface
//!   (`Memory.memif`), and the driver's own copy channel
//!   (`nvidia_copy.zig`).
//! - **The render node** (`nvidia_drm.zig`, nouveau's uAPI for NVK) on the
//!   kernel's served DRM node (`nvidia_node.zig`).
//! - **The display** (`nvidia_disp.zig`, `nvidia_present.zig`) with its
//!   VRAM from the memory and its pictures copied in by the copy channel.
//!
//! Each part is started in that order and is optional past the memory: a
//! part that fails is left out and the others are served. `look` serves
//! what came in, `busy` says whether the card has work whose end the
//! driver watches for, and `stop` lets go of everything, last part first,
//! so that GSP-RM holds nothing of the driver's and VRAM is all free.
//!
//! The driver interface and the node's layout come in as `Abi` (its
//! `driver` and `uapi`), as `nvidia_present.zig` takes them.

const std = @import("std");
const nvd = @import("nvidia_driver.zig");
const rm = @import("nvidia_rm.zig");
const mem = @import("nvidia_mem.zig");
const chan = @import("nvidia_chan.zig");
const copy = @import("nvidia_copy.zig");
const drm = @import("nvidia_drm.zig");
const node = @import("nvidia_node.zig");
const disp = @import("nvidia_disp.zig");
const present = @import("nvidia_present.zig");
const regs = @import("nvidia_regs.zig");

pub fn Card(comptime Bus: type, comptime Abi: type) type {
    return struct {
        const Self = @This();
        pub const DriverT = nvd.Driver(Bus);
        pub const RmT = rm.Rm(Bus);
        pub const MemT = mem.Memory(Bus);
        pub const FifoT = chan.Fifo(Bus);
        pub const CopyT = copy.Copy(Bus);
        pub const DrmT = drm.Drm(Bus);
        pub const NodeT = node.Served(DrmT, Abi.uapi);
        pub const DispT = disp.Disp(Bus);
        pub const PresentT = present.Present(Bus, Abi);

        r: RmT,
        memory: MemT,
        fifo: FifoT,
        copier: CopyT,
        render: DrmT,
        served: NodeT,
        display: DispT,
        presenter: PresentT,
        /// GSP-RM's own client, device and subdevice, which the internal
        /// controls go to.
        internal: rm.Device = .{ .client = 0, .device = 0, .subdevice = 0 },
        /// The parts that run.
        on: struct { memory: bool = false, channels: bool = false, copies: bool = false, node: bool = false, display: bool = false } = .{},

        /// The object layer over the booted driver and the memory on it;
        /// `bar1` is the CPU's view of BAR 1 (all of it, as configuration
        /// space sizes it). In place: the parts are large.
        pub fn startMemory(c: *Self, d: *DriverT, rpc_buf: []u8, bar1: []u8) MemT.Error!void {
            c.on = .{};
            c.r = d.rmLayer(rpc_buf);
            c.memory.init(&d.x, &c.r, &d.info.?, d.memLayout(bar1.len)) catch |e| {
                d.x.forgetVram();
                return e;
            };
            c.memory.bar1_cpu = bar1;
            const info = &d.info.?;
            c.internal = .{ .client = info.h_internal_client, .device = info.h_internal_device, .subdevice = info.h_internal_subdevice };
            c.on.memory = true;
        }

        /// The channels, then the driver's copy channel (without which the
        /// display scans out of system memory). Whether the copies run.
        pub fn startChannels(c: *Self, d: *DriverT) chan.Error!bool {
            std.debug.assert(c.on.memory);
            _ = d;
            c.fifo = FifoT.init(&c.r, c.memory.memif(), c.internal);
            try c.fifo.start();
            c.on.channels = true;
            c.copier = CopyT.init(&c.fifo, c.memory.memif());
            c.copier.start() catch return false;
            c.on.copies = true;
            return true;
        }

        /// The render node served from the node's memory (`shared`, after
        /// `DRM_ATTACH`), its calls through `os`; `window` is the bytes the
        /// node's buffers may hold (the attach's answer).
        pub fn startNode(c: *Self, d: *DriverT, os: node.Os, shared: [*]u8, window: u64) void {
            std.debug.assert(c.on.channels);
            c.served = NodeT.init(&c.render, os, shared);
            const rep = &d.report;
            c.render.setup(&c.fifo, c.memory.memif(), c.served.node(), .{
                .vendor = d.pci.vendor,
                .device = d.pci.device,
                .chipset = @intCast(regs.chipId(rep.boot42) & 0x1ff),
                .revision = @as(u8, rep.rev_major) << 4 | rep.rev_minor,
                .fb_size = rep.fb_size,
                .gart_size = window,
                .bar1_size = c.memory.layout.bar1_size,
            });
            c.on.node = true;
        }

        /// The display brought up, its requests' ends told to `sink`.
        pub fn startDisplay(c: *Self, sink: present.Sink) disp.Error!void {
            std.debug.assert(c.on.memory);
            const v = if (c.on.copies) c.copier.displayVram() else blk: {
                c.copier = CopyT.init(&c.fifo, c.memory.memif());
                break :blk c.copier.displayVram();
            };
            c.display = DispT.init(&c.r, v, c.internal);
            try c.display.start();
            c.presenter = PresentT.init(&c.display, sink);
            c.on.display = true;
        }

        /// What came in served and the card looked at: the node's
        /// requests and releases, work done, flips shown. Whether the
        /// outputs changed (a hot-plug), for the caller to tell again.
        /// `QueueBroken` once a message of GSP-RM's could not be read
        /// (`gsp.Queues.pop`): the driver ends.
        pub fn look(c: *Self) disp.Error!bool {
            // GSP-RM's ring can no longer be read: nothing more is
            // served, and the caller lets go of the card.
            if (c.on.memory and c.r.q.broken) return error.QueueBroken;
            if (c.on.node) {
                if (c.served.pending()) c.served.serve();
                c.served.poll();
            }
            if (!c.on.display) return false;
            _ = try c.presenter.poll();
            return c.display.takeChanged() != 0;
        }

        /// Whether the card has work whose end the driver watches for:
        /// flips waiting for their vblank, the render node's jobs and held
        /// requests.
        pub fn busy(c: *const Self) bool {
            if (c.on.display and c.presenter.waiting()) return true;
            if (!c.on.node) return false;
            if (c.render.jobsPending() != 0) return true;
            for (c.render.slots) |s| if (s.held != .no) return true;
            return false;
        }

        /// Everything let go of, last part first: the display, the render
        /// node's files and buffers, the copy channel, the channels, the
        /// memory, GSP-RM's objects. The first failure, after the rest.
        pub fn stop(c: *Self) (MemT.Error || rm.Error)!void {
            if (c.on.display) {
                c.presenter.deinit();
                c.display.deinit();
            }
            if (c.on.node) {
                for (c.render.files) |f| if (f.used) c.render.close(f.file);
                for (c.render.bos) |b| if (b.id != 0) c.render.release(b.id);
                c.render.flushSignals();
            }
            if (c.on.copies) c.copier.stop();
            if (c.on.channels) c.fifo.stop();
            var first: ?(MemT.Error || rm.Error) = null;
            if (c.on.memory) {
                c.memory.deinit() catch |e| {
                    first = e;
                };
                c.r.freeAll() catch |e| {
                    if (first == null) first = e;
                };
            }
            c.on = .{};
            if (first) |e| return e;
        }
    };
}
