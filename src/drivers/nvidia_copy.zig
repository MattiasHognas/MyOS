//! The display's VRAM (`nvidia_vram.zig`) given by the memory part
//! (`nvidia_memif.zig`), its copies done by a copy engine: a channel of
//! the driver's own (`nvidia_chan.zig`) in an address space of its own,
//! with a copy object (`BLACKWELL_DMA_COPY_B`) on it. A copy maps the
//! block and the system memory into that address space, runs one
//! pitch-linear multi-line copy (the copy engine's `LAUNCH_DMA` as
//! nouveau's `nve0_bo_move_copy` launches it: non-pipelined, flushed,
//! both sides pitch and virtual) and waits for the channel's semaphore,
//! then unmaps both.
//!
//! The copy class's methods are from NVIDIA's `clc7b5.h` (570.144),
//! which `BLACKWELL_DMA_COPY_B` keeps; the host's `SET_OBJECT` from
//! `clc36f.h`.

const std = @import("std");
const chan = @import("nvidia_chan.zig");
const memory = @import("nvidia_memif.zig");
const vram = @import("nvidia_vram.zig");

const PAGE = memory.PAGE;

/// The subchannel the copy object is set on, as nouveau sets its copy
/// engine's.
pub const SUBC: u32 = 4;
pub const NVC36F_SET_OBJECT: u32 = 0x0000;
pub const NVC7B5_LAUNCH_DMA: u32 = 0x0300;
pub const NVC7B5_OFFSET_IN_UPPER: u32 = 0x0400;
pub const NVC7B5_LINE_COUNT: u32 = 0x041c;
/// `LAUNCH_DMA`'s fields.
pub const LAUNCH_NON_PIPELINED: u32 = 2;
pub const LAUNCH_FLUSH: u32 = 1 << 2;
pub const LAUNCH_SRC_PITCH: u32 = 1 << 7;
pub const LAUNCH_DST_PITCH: u32 = 1 << 8;
pub const LAUNCH_MULTI_LINE: u32 = 1 << 9;
/// Both sides physical rather than virtual (not used: both are mapped).
pub const LAUNCH_SRC_PHYSICAL: u32 = 1 << 12;
pub const LAUNCH_DST_PHYSICAL: u32 = 1 << 13;
pub const LAUNCH_COPY: u32 = LAUNCH_NON_PIPELINED | LAUNCH_FLUSH | LAUNCH_SRC_PITCH | LAUNCH_DST_PITCH | LAUNCH_MULTI_LINE;

/// A copy is waited for this long.
pub const COPY_TIMEOUT_US: u64 = 2_000_000;
/// Where the copier's address space maps things.
pub const VA_START: u64 = 1 << 32;
pub const VA_END: u64 = 1 << 40;
/// The words of one copy's push.
pub const PUSH_WORDS = 13;

/// The push of one copy: the object set, the copy's eight parameters
/// from `OFFSET_IN_UPPER` to `LINE_COUNT`, the launch.
pub fn copyPush(class: u32, src: u64, dst: u64, src_pitch: u32, dst_pitch: u32, row_bytes: u32, rows: u32) [PUSH_WORDS]u32 {
    return .{
        chan.methodHeader(SUBC, NVC36F_SET_OBJECT, 1),
        class,
        chan.methodHeader(SUBC, NVC7B5_OFFSET_IN_UPPER, 8),
        @truncate(src >> 32),
        @truncate(src),
        @truncate(dst >> 32),
        @truncate(dst),
        src_pitch,
        dst_pitch,
        row_bytes,
        rows,
        chan.methodHeader(SUBC, NVC7B5_LAUNCH_DMA, 1),
        LAUNCH_COPY,
    };
}

pub fn Copy(comptime Bus: type) type {
    return struct {
        const Self = @This();
        pub const FifoT = chan.Fifo(Bus);
        pub const Error = chan.Error || error{ CopyTimeout, BadCopy };

        fifo: *FifoT,
        mem: memory.Mem,
        vas: ?memory.VaSpace = null,
        va: chan.VaRange = chan.VaRange.init(VA_START, VA_END),
        ch: ?*FifoT.Channel = null,
        push: ?memory.Sys = null,
        push_va: u64 = 0,
        /// Copies done (tests).
        copies: u32 = 0,

        pub fn init(fifo: *FifoT, mem: memory.Mem) Self {
            return .{ .fifo = fifo, .mem = mem };
        }

        /// The address space, the copy channel and its object, the push
        /// buffer mapped. The channels must run (`Fifo.start`).
        pub fn start(c: *Self) Error!void {
            errdefer c.stop();
            c.vas = try c.mem.newVaSpace();
            c.ch = try c.fifo.newChannelAs(.ce, c.vas.?, &c.va, true);
            _ = try c.fifo.newObject(c.ch.?, chan.BLACKWELL_DMA_COPY_B);
            c.push = try c.mem.allocSys(PAGE);
            c.push_va = c.va.alloc(PAGE, PAGE) orelse return error.NoVa;
            c.mem.map(c.vas.?, c.push_va, .{ .sys = c.push.?.iova }, PAGE, .{ .read_only = true }) catch |e| {
                c.va.free(c.push_va);
                c.push_va = 0;
                return e;
            };
        }

        /// Everything let go of.
        pub fn stop(c: *Self) void {
            if (c.push_va != 0) {
                c.mem.unmap(c.vas.?, c.push_va, PAGE);
                c.va.free(c.push_va);
                c.push_va = 0;
            }
            if (c.push) |p| c.mem.freeSys(p);
            c.push = null;
            if (c.ch) |ch| c.fifo.freeChannel(ch);
            c.ch = null;
            if (c.vas) |v| c.mem.freeVaSpace(v);
            c.vas = null;
        }

        /// `rows` rows of `row_bytes` from system memory at bus address
        /// `src` (rows `src_pitch` apart) into `dst` from `dst_off` on
        /// (rows `dst_pitch` apart): done when it returns.
        pub fn copyIn(c: *Self, dst: vram.Block, dst_off: u64, dst_pitch: u32, src: u64, src_pitch: u32, row_bytes: u32, rows: u32) Error!void {
            if (rows == 0 or row_bytes == 0) return;
            const ch = c.ch orelse return error.NoEngine;
            const vas = c.vas.?;
            if (row_bytes > dst_pitch or row_bytes > src_pitch) return error.BadCopy;
            const dst_end = dst_off + @as(u64, rows - 1) * dst_pitch + row_bytes;
            if (dst_end > dst.size) return error.BadCopy;
            const dst_va = try c.mapped(vas, .{ .vram = dst.addr }, dst.size);
            defer c.unmapped(vas, dst_va, dst.size);
            const src_lo = src & ~(PAGE - 1);
            const src_len = std.mem.alignForward(u64, src - src_lo + @as(u64, rows - 1) * src_pitch + row_bytes, PAGE);
            const src_va = try c.mapped(vas, .{ .sys = src_lo }, src_len);
            defer c.unmapped(vas, src_va, src_len);
            const words = copyPush(chan.BLACKWELL_DMA_COPY_B, src_va + (src - src_lo), dst_va + dst_off, src_pitch, dst_pitch, row_bytes, rows);
            const p = c.push.?.mem;
            for (words, 0..) |w, i| std.mem.writeInt(u32, p[4 * i ..][0..4], w, .little);
            const seq = try c.fifo.submitWait(ch, &.{.{ .va = c.push_va, .len = PUSH_WORDS * 4 }});
            const x = c.fifo.rm.x;
            const until = x.nowUs() + COPY_TIMEOUT_US;
            while (!ch.isDone(seq)) {
                _ = try c.fifo.service();
                if (ch.killed) return error.Killed;
                if (ch.isDone(seq)) break;
                if (x.nowUs() >= until) return error.CopyTimeout;
                x.delayUs(10);
            }
            c.copies += 1;
        }

        fn mapped(c: *Self, vas: memory.VaSpace, target: memory.Target, size: u64) Error!u64 {
            const len = std.mem.alignForward(u64, size, PAGE);
            const at = c.va.alloc(len, 64 << 10) orelse return error.NoVa;
            c.mem.map(vas, at, target, len, .{}) catch |e| {
                c.va.free(at);
                return e;
            };
            return at;
        }

        fn unmapped(c: *Self, vas: memory.VaSpace, at: u64, size: u64) void {
            c.mem.unmap(vas, at, std.mem.alignForward(u64, size, PAGE));
            c.va.free(at);
        }

        /// The display's VRAM: blocks with a CPU view from the memory
        /// part, copies by this engine once it runs (`start`), none before.
        pub fn displayVram(c: *Self) vram.Vram {
            return .{ .ctx = c, .vtable = if (c.ch != null) &vt_copy else &vt_plain };
        }

        const vt_copy: vram.Vram.VTable = .{ .alloc = vAlloc, .free = vFree, .copyIn = vCopy };
        const vt_plain: vram.Vram.VTable = .{ .alloc = vAlloc, .free = vFree };

        fn self(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        fn vAlloc(ctx: *anyopaque, size: u64, alignment: u64) vram.Error!vram.Block {
            const c = self(ctx);
            const v = c.mem.allocVram(size, alignment, true) catch return error.NoVram;
            return .{ .addr = v.offset, .size = v.size, .cpu = v.cpu.? };
        }

        fn vFree(ctx: *anyopaque, b: vram.Block) void {
            const c = self(ctx);
            c.mem.freeVram(.{ .offset = b.addr, .size = b.size, .cpu = b.cpu });
        }

        fn vCopy(ctx: *anyopaque, dst: vram.Block, dst_off: u64, dst_pitch: u32, src: u64, src_pitch: u32, row_bytes: u32, rows: u32) vram.Error!void {
            const c = self(ctx);
            c.copyIn(dst, dst_off, dst_pitch, src, src_pitch, row_bytes, rows) catch return error.CopyFailed;
        }
    };
}
