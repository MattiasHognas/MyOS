//! The render node (`nvidia_drm.zig`) on the kernel's served DRM node
//! (`pcidev_uapi.zig`, "A DRM render node whose driver is the process"):
//! attached as nouveau's, with nouveau's name, description and version
//! (1.4.3), so that Mesa's NVK takes it; then served from the memory the
//! attach shares.
//!
//! - The ring of releases: a file's last `close` closes it in the render
//!   node, a buffer let go of is released (freed once no mapping holds
//!   it).
//! - The submission ring: an `open` answered at once; an `ioctl`'s round
//!   handed to the render node with the request's data in place (its
//!   argument, the ranges an earlier round named), the ids of the handles
//!   and the statuses of the waits the kernel filled in; its answer
//!   written back into the slot (done, or asked again with ranges,
//!   handles and waits) and put in the completion ring, or held: then
//!   answered later, once `poll` finds it done.
//! - The render node's calls on the node (buffers made and freed, fences
//!   signalled) are the node's `ioctl`s; fences only once the answers that
//!   named them are out (`NODE_KICK` first).
//!
//! The node's layout and calls come in as `uapi` (`pcidev_uapi.zig`),
//! which this module does not import, and the system call as `Os`, so
//! the host tests stand in for the kernel.

const std = @import("std");
const drm = @import("nvidia_drm.zig");

pub const NAME = "nouveau";
pub const DESC = "nVidia Riva/TNT/GeForce/Quadro/Tesla/Tegra K1+";
pub const MAJOR = 1;
pub const MINOR = 4;
pub const PATCHLEVEL = 3;
/// The bits of bus address the card's DMA reaches, as nouveau sets them
/// for Pascal and later.
pub const DMA_BITS = 47;

/// The node's `ioctl`: the result, or a negative error number.
pub const Os = struct {
    ctx: ?*anyopaque,
    ioctl: *const fn (ctx: ?*anyopaque, cmd: u32, arg: ?*anyopaque) i64,
};

pub fn Served(comptime DrmT: type, comptime uapi: type) type {
    return struct {
        const Self = @This();

        d: *DrmT,
        os: Os,
        shared: [*]u8,
        /// Answers put in and not yet told (`NODE_KICK`).
        untold: u32 = 0,
        /// Requests and releases taken (tests and the log).
        requests: u64 = 0,
        releases: u64 = 0,
        refused: u64 = 0,

        /// `DRM_ATTACH`'s argument.
        pub fn attachArgs() uapi.DrmAttach {
            var a: uapi.DrmAttach = .{ .name = @splat(0), .major = MAJOR, .minor = MINOR, .patchlevel = PATCHLEVEL, .dma_bits = DMA_BITS };
            @memcpy(a.name[0..NAME.len], NAME);
            @memcpy(a.desc[0..DESC.len], DESC);
            return a;
        }

        /// Served from `shared` (the attach's memory, mapped), the render
        /// node's calls on the node made through `os`.
        pub fn init(d: *DrmT, os: Os, shared: [*]u8) Self {
            return .{ .d = d, .os = os, .shared = shared };
        }

        /// The render node's view of the node, for `Drm.setup`.
        pub fn node(s: *Self) drm.Node {
            return .{ .ctx = s, .vt = &node_vt };
        }

        fn header(s: *Self) *uapi.NodeHeader {
            return @ptrCast(@alignCast(s.shared));
        }

        fn slotOf(s: *Self, slot: u32) *uapi.NodeRequest {
            return @ptrCast(@alignCast(s.shared + uapi.nodeSlot(slot)));
        }

        /// Whether the kernel put in requests or releases not yet taken.
        pub fn pending(s: *Self) bool {
            const h = s.header();
            return @atomicLoad(u32, &h.sq_head, .acquire) != h.sq_tail or
                @atomicLoad(u32, &h.rel_head, .acquire) != h.rel_tail;
        }

        /// Every release and request the kernel put in, taken; the answers
        /// told; then the fences their work already finished signalled.
        pub fn serve(s: *Self) void {
            const h = s.header();
            s.takeReleases(h);
            while (@atomicLoad(u32, &h.sq_head, .acquire) != h.sq_tail) {
                s.takeReleases(h);
                const tag = h.sq[h.sq_tail % uapi.NODE_SLOTS];
                @atomicStore(u32, &h.sq_tail, h.sq_tail +% 1, .release);
                s.handle(tag);
            }
            s.tell();
            s.d.flushSignals();
        }

        /// The card looked at: work done, held requests answered, their
        /// fences signalled once those answers are out.
        pub fn poll(s: *Self) void {
            s.d.service();
            while (s.d.takeDone()) |x| s.answer(x.slot, &x.answer);
            s.tell();
            s.d.flushSignals();
        }

        fn takeReleases(s: *Self, h: *uapi.NodeHeader) void {
            while (@atomicLoad(u32, &h.rel_head, .acquire) != h.rel_tail) {
                const entry = h.rel[h.rel_tail % uapi.NODE_RELEASES];
                @atomicStore(u32, &h.rel_tail, h.rel_tail +% 1, .release);
                s.releases += 1;
                if (entry & uapi.NODE_RELEASE_BUFFER != 0) {
                    s.d.release(entry & ~uapi.NODE_RELEASE_BUFFER);
                } else s.d.close(entry);
            }
        }

        fn handle(s: *Self, tag: u32) void {
            s.requests += 1;
            const slot = tag & 0xFFFF;
            const q = s.slotOf(slot);
            switch (q.op) {
                uapi.NODE_OPEN => {
                    q.answer = uapi.NODE_DONE;
                    q.n_ranges = 0;
                    q.n_handles = 0;
                    q.n_gives = 0;
                    q.n_waits = 0;
                    q.n_signals = 0;
                    q.result = s.d.open(q.file);
                    s.put(tag);
                },
                uapi.NODE_IOCTL => {
                    var req: drm.Request = .{
                        .slot = slot % drm.SLOTS,
                        .file = q.file,
                        .cmd = q.cmd,
                        .round = q.round,
                        .data = (s.shared + uapi.nodeData(slot))[0..uapi.NODE_DATA],
                    };
                    for (&req.ids, q.ids) |*o, i| o.* = i;
                    for (&req.waits, q.waits) |*o, w| o.* = .{ .handle = w.handle, .flags = w.flags, .point = w.point, .status = w.status };
                    var a: drm.Answer = .{};
                    s.d.ioctl(&req, &a);
                    if (a.kind == .hold) return;
                    s.answer(slot, &a);
                },
                else => {
                    s.refused += 1;
                    q.answer = uapi.NODE_DONE;
                    q.result = -drm.EINVAL;
                    s.put(tag);
                },
            }
        }

        /// An answer written into its slot and put in the completion ring.
        fn answer(s: *Self, slot: u32, a: *const drm.Answer) void {
            const q = s.slotOf(slot);
            q.answer = if (a.kind == .retry) uapi.NODE_RETRY else uapi.NODE_DONE;
            q.result = a.result;
            q.n_ranges = a.n_ranges;
            for (a.ranges[0..a.n_ranges], 0..) |r, i| q.ranges[i] = .{ .address = r.address, .len = r.len };
            q.n_handles = a.n_handles;
            for (a.handles[0..a.n_handles], 0..) |hd, i| q.handles[i] = hd;
            q.n_gives = a.n_gives;
            for (a.gives[0..a.n_gives], 0..) |g, i| q.gives[i] = .{ .id = g.id, .handle_at = g.handle_at, .offset_at = g.offset_at };
            q.n_waits = a.n_waits;
            for (a.waits[0..a.n_waits], 0..) |w, i| q.waits[i] = .{ .handle = w.handle, .flags = w.flags, .point = w.point };
            q.n_signals = a.n_signals;
            for (a.signals[0..a.n_signals], 0..) |g, i| q.signals[i] = .{ .handle = g.handle, .flags = g.flags, .point = g.point, .fence = g.fence };
            s.put(q.tag);
        }

        fn put(s: *Self, tag: u32) void {
            const h = s.header();
            @atomicStore(u32, &h.cq[h.cq_head % uapi.NODE_SLOTS], tag, .monotonic);
            @atomicStore(u32, &h.cq_head, h.cq_head +% 1, .release);
            s.untold += 1;
        }

        fn tell(s: *Self) void {
            if (s.untold == 0) return;
            s.untold = 0;
            _ = s.os.ioctl(s.os.ctx, uapi.NODE_KICK, null);
        }

        const node_vt: drm.Node.VTable = .{ .bufferNew = bufferNew, .bufferBar = bufferBar, .bufferFree = bufferFree, .fenceSignal = fenceSignal };

        fn self(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        fn bufferNew(ctx: *anyopaque, id: u64, size: u64) drm.Node.Error!u64 {
            const s = self(ctx);
            var b: uapi.DrmBuffer = .{ .size = size, .id = id };
            if (s.os.ioctl(s.os.ctx, uapi.DRM_BUFFER_NEW, &b) != 0) return error.Refused;
            return b.iova;
        }

        fn bufferBar(ctx: *anyopaque, id: u64, bar: u32, at: u64, size: u64) drm.Node.Error!void {
            const s = self(ctx);
            var b: uapi.DrmBarBuffer = .{ .id = id, .bar = bar, .at = at, .size = size };
            if (s.os.ioctl(s.os.ctx, uapi.DRM_BUFFER_BAR, &b) != 0) return error.Refused;
        }

        fn bufferFree(ctx: *anyopaque, id: u64) void {
            const s = self(ctx);
            var v = id;
            _ = s.os.ioctl(s.os.ctx, uapi.DRM_BUFFER_FREE, &v);
        }

        fn fenceSignal(ctx: *anyopaque, id: u64, err: i32) void {
            const s = self(ctx);
            var f: uapi.DrmFence = .{ .id = id, .err = err };
            _ = s.os.ioctl(s.os.ctx, uapi.DRM_FENCE_SIGNAL, &f);
        }
    };
}
