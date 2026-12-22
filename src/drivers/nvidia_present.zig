//! The GB20x's display behind the kernel's DRM card: the requests of the
//! display rings (`pcidev_uapi.zig`, "A display whose driver is the
//! process"; `driver.GpuRequest`) served with the display of
//! `nvidia_disp.zig`, as virtio-gpu's driver serves them with its
//! device. The kernel keeps what DRM is (its objects, its rules, master,
//! events, the modes from each output's EDID, `kernel/pcgpu.zig`); this
//! side keeps the card.
//!
//! - The outputs: each of the card's outputs that a head can drive, in
//!   GSP-RM's order, is one of the kernel's (output `i` on head `i`).
//!   What each is goes up with `outputs`: connected or not, its EDID's
//!   bytes, and the size of its preferred mode.
//! - `GPU_CREATE_2D`: a resource of the kernel's pages (one run of bus
//!   addresses), 4 bytes a pixel. With a VRAM copy (`Vram.copyIn`) a
//!   linear surface of its size is taken in VRAM for it; without one the
//!   display scans the pages out where they are (through PCI, coherently).
//! - `GPU_TRANSFER_2D`: the rectangle copied from the pages into the
//!   VRAM surface (nothing to do for pages scanned out where they are).
//! - `GPU_SCANOUT`: the output's head set to the mode of the scanout's
//!   size, the first such of the output's EDID (as the kernel lists them:
//!   the preferred first), showing the resource; resource 0 turns the
//!   head off. A head already at that mode only flips.
//! - `GPU_FLUSH`: the resource shown again on every head that scans it
//!   out; the request ends once each of those flips is shown, at the
//!   head's vblank. A head takes one flip at a time: a flush sent while
//!   the one before it is not shown yet waits for that vblank first.
//!   Requests end in the order they came: one after a flush waits for it.
//! - `GPU_DESTROY`: the resource let go of. A head that still shows it
//!   is turned off first; a head that was just flipped away from it
//!   reads it until that flip is shown, so the request ends, and the
//!   VRAM surface goes back to the allocator, only then. Where the head
//!   cannot be turned off the request ends with `GPU_NO_DEVICE` and the
//!   surface is kept from the allocator until the driver's end.
//!
//! The 3D side is not offered (`GPU_F_3D` not set): its requests end as
//! unknown.
//!
//! The kernel's scanout says only the size: of an EDID with two modes of
//! one size (two refresh rates), the first is set. docs/todo.md.

const std = @import("std");
const edid = @import("drm_edid");
const evo = @import("nvidia_evo.zig");
const node = @import("nvidia_node.zig");
const disp_mod = @import("nvidia_disp.zig");
const vram_mod = @import("nvidia_vram.zig");

const Vram = vram_mod.Vram;
const Block = vram_mod.Block;

/// DRM's mode as the kernel's EDID parser gives it (`uapi.ModeInfo`).
pub const ModeInfo = @typeInfo(@typeInfo(@TypeOf(edid.modes)).@"fn".param_types[1].?).pointer.child;
/// Linux's `DRM_MODE_FLAG_*` that matter here.
pub const FLAG_NHSYNC: u32 = 1 << 1;
pub const FLAG_NVSYNC: u32 = 1 << 3;
pub const FLAG_INTERLACE: u32 = 1 << 4;
pub const FLAG_DBLSCAN: u32 = 1 << 5;
pub const FLAG_DBLCLK: u32 = 1 << 12;

/// A picture to tell a working output by, `w` by `h` pixels of
/// `XRGB8888` in `px`: eight colour bars (white, yellow, cyan, green,
/// magenta, red, blue, black) over the upper three quarters, a grey
/// ramp from black to white below them, and a white line one pixel wide
/// around the edge, which shows whether the whole mode is on the screen.
pub fn testPattern(px: []u32, w: u32, h: u32) void {
    const bars = [8]u32{ 0x00ff_ffff, 0x00ff_ff00, 0x0000_ffff, 0x0000_ff00, 0x00ff_00ff, 0x00ff_0000, 0x0000_00ff, 0x0000_0000 };
    std.debug.assert(px.len >= @as(usize, w) * h);
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        const row = px[@as(usize, y) * w ..][0..w];
        for (row, 0..) |*p, xi| {
            const x: u32 = @intCast(xi);
            if (x == 0 or y == 0 or x == w - 1 or y == h - 1) {
                p.* = 0x00ff_ffff;
            } else if (y < h / 4 * 3) {
                p.* = bars[@intCast(@min(7, @as(u64, x) * 8 / w))];
            } else {
                const g: u32 = @intCast(@as(u64, x) * 255 / (w - 1));
                p.* = g << 16 | g << 8 | g;
            }
        }
    }
}

/// Resources the driver keeps at once: well above what the kernel makes
/// for a display (two or three framebuffers an output).
pub const MAX_RESOURCES = 64;
/// Requests whose ends wait (behind a flush): as many as the ring has
/// (`pcidev_uapi.GPU_SLOTS`).
pub const MAX_PENDING = 256;
/// The outputs a display of the kernel's has at most
/// (`pcidev_uapi.GPU_MAX_OUTPUTS`).
pub const MAX_OUTPUTS = 16;
/// The most modes looked at of an EDID.
const MAX_MODES = 64;

/// A mode as the head takes it, from DRM's: progressive modes only.
pub fn timingsOf(m: *const ModeInfo) ?evo.Timings {
    if (m.flags & (FLAG_INTERLACE | FLAG_DBLSCAN | FLAG_DBLCLK) != 0) return null;
    const t: evo.Timings = .{
        .clock = m.clock,
        .hdisplay = m.hdisplay,
        .hsync_start = m.hsync_start,
        .hsync_end = m.hsync_end,
        .htotal = m.htotal,
        .vdisplay = m.vdisplay,
        .vsync_start = m.vsync_start,
        .vsync_end = m.vsync_end,
        .vtotal = m.vtotal,
        .nhsync = m.flags & FLAG_NHSYNC != 0,
        .nvsync = m.flags & FLAG_NVSYNC != 0,
    };
    return if (evo.validTimings(t)) t else null;
}

/// The mode of `bytes` (an EDID) for a scanout of `w` by `h`: the first
/// of that size in the order the kernel lists them, that the head can be
/// set to and that is at most `max_khz`.
pub fn modeFor(bytes: []const u8, w: u32, h: u32, max_khz: u32) ?evo.Timings {
    if (!edid.valid(bytes)) return null;
    var buf: [MAX_MODES]ModeInfo = undefined;
    const n = edid.modes(edid.trimmed(bytes), &buf);
    for (buf[0..n]) |*m| {
        if (m.hdisplay != w or m.vdisplay != h or m.clock > max_khz) continue;
        if (timingsOf(m)) |t| return t;
    }
    return null;
}

/// The size of an EDID's preferred mode (its first), or null.
pub fn preferredSize(bytes: []const u8) ?struct { w: u32, h: u32 } {
    if (!edid.valid(bytes)) return null;
    var buf: [MAX_MODES]ModeInfo = undefined;
    const n = edid.modes(edid.trimmed(bytes), &buf);
    if (n == 0) return null;
    return .{ .w = buf[0].hdisplay, .h = buf[0].vdisplay };
}

pub const Resource = struct {
    id: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    /// The kernel's pages: their bus address and size, rows `width * 4`
    /// bytes apart.
    iova: u64 = 0,
    bytes: u64 = 0,
    /// Its surface in VRAM, when there is a copy into it.
    block: ?Block = null,
    pitch: u32 = 0,

    fn stride(r: *const Resource) u32 {
        return r.width * 4;
    }
};

/// Where ends go: `driver.Api.gpu_complete` in the driver program, a
/// list in the tests.
pub const Sink = struct {
    ctx: *anyopaque,
    complete: *const fn (ctx: *anyopaque, tag: u32, status: u32) void,
};

const Pending = struct {
    tag: u32,
    status: u32,
    /// Heads whose flips must be shown before it ends.
    heads: u32,
    /// VRAM given back when it ends: a destroyed resource's surface a
    /// head showed until one of those flips.
    block: ?Block = null,
};

/// The display ring's side over `Disp(Bus)`. `Abi` names the driver
/// interface's two files as the program imports them: `driver`
/// (`driver.zig`) and `uapi` (`pcidev_uapi.zig`).
pub fn Present(comptime Bus: type, comptime Abi: type) type {
    return struct {
        const Self = @This();
        const driver = Abi.driver;
        const uapi = Abi.uapi;
        comptime {
            std.debug.assert(MAX_PENDING == uapi.GPU_SLOTS and MAX_OUTPUTS == uapi.GPU_MAX_OUTPUTS);
        }
        pub const DispT = disp_mod.Disp(Bus);

        d: *DispT,
        sink: Sink,
        resources: [MAX_RESOURCES]Resource = @splat(.{}),
        /// The resource each output's head shows (0: none), and the one
        /// it showed before its last flip, which the head reads until
        /// that flip is shown.
        scanout: [MAX_OUTPUTS]u32 = @splat(0),
        before: [MAX_OUTPUTS]u32 = @splat(0),
        pending: [MAX_PENDING]Pending = undefined,
        pending_head: u32 = 0,
        pending_n: u32 = 0,
        n_outputs: u32 = 0,
        /// The kernel's output `i` is the display's output `out[i]` on
        /// head `head[i]`.
        out: [MAX_OUTPUTS]u8 = @splat(0),
        head: [MAX_OUTPUTS]u3 = @splat(0),
        /// Surfaces of destroyed resources whose head could not be
        /// turned off: the card may read them still, so they are kept
        /// from the allocator until the driver's end. `lost` counts them,
        /// those there was no room to note too (never given back).
        kept: [MAX_RESOURCES]?Block = @splat(null),
        lost: u32 = 0,

        pub fn init(d: *DispT, sink: Sink) Self {
            var p: Self = .{ .d = d, .sink = sink };
            // Output i on the i-th head that has a window.
            var h: u32 = 0;
            for (0..d.n_outputs) |i| {
                while (h < d.num_heads and d.windows[h] == null) h += 1;
                if (h >= d.num_heads or p.n_outputs == MAX_OUTPUTS) break;
                p.out[p.n_outputs] = @intCast(i);
                p.head[p.n_outputs] = @intCast(h);
                p.n_outputs += 1;
                h += 1;
            }
            return p;
        }

        /// What the display is, for `gpu_register`.
        pub fn description(p: *const Self) driver.GpuDescription {
            return .{ .outputs = @max(p.n_outputs, 1), .features = uapi.GPU_F_EDID, .n_capsets = 0, .dma_bits = node.DMA_BITS };
        }

        /// Each output's state asked again and written into `o`.
        pub fn outputs(p: *Self, o: *driver.GpuOutputs) disp_mod.Error!void {
            o.* = .{};
            o.n = @max(p.n_outputs, 1);
            for (0..p.n_outputs) |i| {
                try p.d.detect(p.out[i]);
                const src = p.d.output(p.out[i]);
                const dst = &o.outputs[i];
                dst.enabled = @intFromBool(src.connected);
                dst.edid_len = src.edid_len;
                @memcpy(dst.edid[0..src.edid_len], src.edid[0..src.edid_len]);
                if (preferredSize(src.edid[0..src.edid_len])) |s| {
                    dst.width = s.w;
                    dst.height = s.h;
                } else if (src.connected) {
                    dst.width = 1024;
                    dst.height = 768;
                }
            }
        }

        // Requests.

        /// A request of the kernel's, served; false when it cannot be
        /// taken now (no room to hold its end).
        pub fn submit(p: *Self, req: *const driver.GpuRequest) bool {
            if (p.pending_n == MAX_PENDING) return false;
            var heads: u32 = 0;
            var block: ?Block = null;
            const status: u32 = switch (req.op) {
                uapi.GPU_CREATE_2D => p.create(req),
                uapi.GPU_DESTROY => p.destroy(req.resource, &heads, &block),
                uapi.GPU_TRANSFER_2D => p.transfer(req),
                uapi.GPU_SCANOUT => p.setScanout(req, &heads),
                uapi.GPU_FLUSH => p.flush(req, &heads),
                else => uapi.GPU_UNKNOWN,
            };
            p.pending[(p.pending_head + p.pending_n) % MAX_PENDING] = .{ .tag = req.tag, .status = status, .heads = heads, .block = block };
            p.pending_n += 1;
            _ = p.endReady();
            return true;
        }

        /// The flips shown taken in, and the requests that may end now
        /// ended. How many ended.
        pub fn poll(p: *Self) disp_mod.Error!u32 {
            const shown = try p.d.poll();
            if (shown != 0) p.settled(shown);
            return p.endReady();
        }

        /// Whether requests wait for a flip.
        pub fn waiting(p: *const Self) bool {
            return p.pending_n != 0;
        }

        /// The heads in `heads` have nothing in flight that a request
        /// held waits for: their flips are shown, or they were turned
        /// off, or an update is about to go to them (`Disp.flip` and a
        /// mode set go only once the flip before is shown). So a request
        /// waits for a head only while the flip it sent itself, or the
        /// one that replaces what it frees, is the one in flight.
        fn settled(p: *Self, heads: u32) void {
            for (0..p.pending_n) |k| {
                const e = &p.pending[(p.pending_head + k) % MAX_PENDING];
                e.heads &= ~heads;
            }
        }

        fn bit(h: u32) u32 {
            return @as(u32, 1) << @intCast(h);
        }

        fn endReady(p: *Self) u32 {
            var n: u32 = 0;
            while (p.pending_n != 0) {
                const e = &p.pending[p.pending_head];
                // A head whose flip shows already (a mode set's) counts.
                var heads = e.heads;
                var h: u32 = 0;
                while (heads != 0) : (h += 1) {
                    if (heads & bit(h) != 0) {
                        heads &= ~bit(h);
                        if (p.d.flipDone(h)) p.settled(bit(h));
                    }
                }
                if (e.heads != 0) break;
                if (e.block) |b| p.d.vram.free(b);
                p.sink.complete(p.sink.ctx, e.tag, e.status);
                p.pending_head = (p.pending_head + 1) % MAX_PENDING;
                p.pending_n -= 1;
                n += 1;
            }
            return n;
        }

        fn find(p: *Self, id: u32) ?*Resource {
            if (id == 0) return null;
            for (&p.resources) |*r| if (r.id == id) return r;
            return null;
        }

        fn create(p: *Self, req: *const driver.GpuRequest) u32 {
            if (req.resource == 0 or p.find(req.resource) != null) return uapi.GPU_REFUSED;
            if (req.w == 0 or req.h == 0 or req.w > 0x7fff or req.h > 0x7fff) return uapi.GPU_REFUSED;
            if (req.bytes < @as(u64, req.w) * req.h * 4) return uapi.GPU_REFUSED;
            const slot = for (&p.resources) |*r| {
                if (r.id == 0) break r;
            } else return uapi.GPU_REFUSED;
            var r: Resource = .{ .id = req.resource, .width = req.w, .height = req.h, .iova = req.iova, .bytes = req.bytes };
            if (p.d.vram.canCopy()) {
                r.pitch = evo.linearPitch(req.w);
                if (r.pitch > evo.MAX_PITCH) return uapi.GPU_REFUSED;
                const size = std.mem.alignForward(u64, @as(u64, r.pitch) * req.h, 4096);
                r.block = p.d.vram.alloc(size, 0x1_0000) catch return uapi.GPU_REFUSED;
                @memset(r.block.?.cpu, 0);
            } else {
                r.pitch = r.stride();
            }
            slot.* = r;
            return uapi.GPU_OK;
        }

        /// The resource let go of. A head that shows it is turned off
        /// first. A head that showed it until a flip still in flight
        /// reads it until that flip is shown: the request ends then
        /// (`heads`), and its surface in VRAM is given back then
        /// (`block`), not before. A head that cannot be turned off may
        /// read it for good: its surface is kept from the allocator
        /// (`kept`) and the request ends as without a device.
        fn destroy(p: *Self, id: u32, heads: *u32, block: *?Block) u32 {
            const r = p.find(id) orelse return uapi.GPU_REFUSED;
            var status: u32 = uapi.GPU_OK;
            for (0..p.n_outputs) |i| {
                const h: u32 = p.head[i];
                if (p.scanout[i] == id) {
                    if (p.d.disable(h)) |_| {
                        p.settled(bit(h));
                    } else |_| {
                        status = uapi.GPU_NO_DEVICE;
                    }
                    p.scanout[i] = 0;
                } else if (p.before[i] == id and !p.d.flipDone(h)) {
                    heads.* |= bit(h);
                }
            }
            if (r.block) |b| {
                if (status != uapi.GPU_OK) {
                    p.keep(b);
                } else if (heads.* != 0) {
                    block.* = b;
                } else p.d.vram.free(b);
            }
            r.* = .{};
            return status;
        }

        fn keep(p: *Self, b: Block) void {
            p.lost += 1;
            for (&p.kept) |*k| {
                if (k.* == null) {
                    k.* = b;
                    return;
                }
            }
        }

        fn transfer(p: *Self, req: *const driver.GpuRequest) u32 {
            const r = p.find(req.resource) orelse return uapi.GPU_REFUSED;
            if (req.w == 0 or req.h == 0) return uapi.GPU_OK;
            if (@as(u64, req.x) + req.w > r.width or @as(u64, req.y) + req.h > r.height) return uapi.GPU_REFUSED;
            const b = r.block orelse return uapi.GPU_OK;
            const src = r.iova + @as(u64, req.y) * r.stride() + @as(u64, req.x) * 4;
            const dst_off = @as(u64, req.y) * r.pitch + @as(u64, req.x) * 4;
            p.d.vram.copyIn(b, dst_off, r.pitch, src, r.stride(), req.w * 4, req.h) catch return uapi.GPU_REFUSED;
            return uapi.GPU_OK;
        }

        fn surfaceOf(r: *const Resource, x: u32, y: u32) disp_mod.Surface {
            return .{
                .addr = if (r.block) |b| b.addr else r.iova,
                .target = if (r.block != null) .vram else .pci_coherent,
                .width = r.width,
                .height = r.height,
                .pitch = r.pitch,
                .src_x = x,
                .src_y = y,
            };
        }

        fn setScanout(p: *Self, req: *const driver.GpuRequest, heads: *u32) u32 {
            if (req.head >= p.n_outputs) return uapi.GPU_REFUSED;
            const i = req.head;
            const h: u32 = p.head[i];
            if (req.resource == 0) {
                p.d.disable(h) catch return uapi.GPU_NO_DEVICE;
                p.settled(bit(h));
                p.scanout[i] = 0;
                return uapi.GPU_OK;
            }
            const r = p.find(req.resource) orelse return uapi.GPU_REFUSED;
            if (@as(u64, req.x) + req.w > r.width or @as(u64, req.y) + req.h > r.height) return uapi.GPU_REFUSED;
            const s = surfaceOf(r, req.x, req.y);
            if (!s.valid()) return uapi.GPU_REFUSED;
            const o = p.d.output(p.out[i]);
            const t = modeFor(o.edid[0..o.edid_len], req.w, req.h, maxKhz(o)) orelse return uapi.GPU_REFUSED;
            const head = &p.d.heads[h];
            if (head.active and std.meta.eql(head.timings, t)) {
                p.d.flip(h, s) catch return uapi.GPU_NO_DEVICE;
                p.settled(bit(h));
                p.before[i] = p.scanout[i];
            } else {
                if (head.active) {
                    p.d.disable(h) catch return uapi.GPU_NO_DEVICE;
                    p.settled(bit(h));
                    p.scanout[i] = 0;
                }
                p.d.modeSet(h, p.out[i], t, s) catch |e| {
                    // The head is off after a mode set that failed.
                    p.settled(bit(h));
                    p.scanout[i] = 0;
                    return switch (e) {
                        error.Unsupported, error.BadArgument, error.NoSor, error.LinkTraining, error.AuxFailed => uapi.GPU_REFUSED,
                        else => uapi.GPU_NO_DEVICE,
                    };
                };
                p.settled(bit(h));
                p.before[i] = 0;
            }
            p.scanout[i] = r.id;
            heads.* |= bit(h);
            return uapi.GPU_OK;
        }

        fn flush(p: *Self, req: *const driver.GpuRequest, heads: *u32) u32 {
            const r = p.find(req.resource) orelse return uapi.GPU_REFUSED;
            for (0..p.n_outputs) |i| {
                if (p.scanout[i] != r.id) continue;
                const h: u32 = p.head[i];
                const cur = p.d.heads[h].surface orelse continue;
                p.d.flip(h, surfaceOf(r, cur.src_x, cur.src_y)) catch return uapi.GPU_NO_DEVICE;
                p.settled(bit(h));
                p.before[i] = r.id;
                heads.* |= bit(h);
            }
            return uapi.GPU_OK;
        }

        /// The output's highest pixel clock here.
        fn maxKhz(o: *const disp_mod.Output) u32 {
            return switch (o.protocol) {
                .tmds => disp_mod.TMDS_MAX_KHZ,
                .dp => o.sink.maxKhz(),
                .none => 0,
            };
        }

        /// Every resource let go of and every head off: the driver's end.
        /// The requests still held end as `GPU_NO_DEVICE`. The heads are
        /// turned off before any surface is given back; what was kept
        /// from the allocator is given back too, whether or not the card
        /// followed: nothing takes VRAM after the driver's end.
        pub fn deinit(p: *Self) void {
            for (0..p.pending_n) |k| {
                const e = p.pending[(p.pending_head + k) % MAX_PENDING];
                p.sink.complete(p.sink.ctx, e.tag, if (e.heads != 0) uapi.GPU_NO_DEVICE else e.status);
            }
            for (0..p.n_outputs) |i| {
                p.d.disable(p.head[i]) catch {};
                p.scanout[i] = 0;
            }
            while (p.pending_n != 0) {
                if (p.pending[p.pending_head].block) |b| p.d.vram.free(b);
                p.pending_head = (p.pending_head + 1) % MAX_PENDING;
                p.pending_n -= 1;
            }
            for (&p.resources) |*r| {
                if (r.block) |b| p.d.vram.free(b);
                r.* = .{};
            }
            for (&p.kept) |*k| {
                if (k.*) |b| p.d.vram.free(b);
                k.* = null;
            }
        }
    };
}
