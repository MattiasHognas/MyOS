//! The channels (`src/drivers/nvidia_chan.zig`) against the card's
//! model: GSP-RM's side in `nvidia_chan_model.zig`, the memory part
//! stood in by `nvidia_mem_stub.zig`. The engines found as GSP-RM lists
//! them, the golden context made, channels of the graphics and copy
//! engines allocated, bound and scheduled with their objects; work
//! submitted, run by the model's engine and seen done by its semaphore
//! and non-stall interrupt; the ring wrapping; an MMU fault and a
//! robust-channel error killing a channel and freeing it on GSP-RM;
//! refusals; teardown leaving nothing held on either side; random
//! sequences of all of it.

const std = @import("std");
const nv = @import("nvidia");
const t = @import("nvidia_test.zig");
const cm = @import("nvidia_chan_model.zig");
const Stub = @import("nvidia_mem_stub.zig").Stub;
const Model = @import("nvidia_model.zig").Model;
const rm = nv.rm;
const ch = nv.chan;
const regs = nv.regs;
const memory = nv.memif;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const gpa = std.testing.allocator;

pub const Rm = rm.Rm(Model);
pub const Fifo = ch.Fifo(Model);

pub const VRAM_SIZE = 64 << 20;

/// A card booted to GSP-RM running with the channels' model, the RM
/// layer, the memory stand-in, and (once `start`ed) the fifo.
pub const Rig = struct {
    files: t.Made,
    rig: *t.Rig,
    d: t.Drv,
    buf: []u8,
    rm: Rm,
    stub: Stub,
    model: *cm.ChanModel,
    fifo: Fifo,

    pub fn init() !*Rig {
        const b = try gpa.create(Rig);
        errdefer gpa.destroy(b);
        b.files = try t.made();
        b.rig = try t.Rig.init();
        b.rig.m.fmc_image = b.files.fmc_image;
        b.rig.m.gsp_noise = 0;
        b.model = try cm.ChanModel.create(gpa, &b.rig.m, b.stub.view());
        b.d = b.rig.driver();
        try b.d.start(b.files.files());
        b.buf = try gpa.alloc(u8, rm.RPC_BUF);
        b.rm = b.d.rmLayer(b.buf);
        b.stub = try Stub.init(gpa, &b.rig.m, &b.rm, VRAM_SIZE);
        const info = b.d.info.?;
        b.fifo = Fifo.init(&b.rm, b.stub.mem(), .{ .client = info.h_internal_client, .device = info.h_internal_device, .subdevice = info.h_internal_subdevice });
        return b;
    }

    pub fn m(b: *Rig) *Model {
        return &b.rig.m;
    }

    pub fn deinit(b: *Rig) void {
        b.stub.deinit();
        b.model.destroy();
        gpa.free(b.buf);
        b.rig.deinit();
        b.files.deinit();
        gpa.destroy(b);
    }

    /// Nothing held on either side, no rule broken.
    pub fn empty(b: *Rig) !void {
        try expectEqual(@as(u32, 0), b.fifo.inUse());
        try expectEqual(@as(usize, 0), b.stub.held());
        try expectEqual(@as(u32, 0), b.rm.held());
        try expectEqual(@as(usize, 0), b.m().rm.held());
        try expectEqual(@as(u32, 0), b.d.x.refused);
        try t.clean(b.m());
    }
};

/// A program's address space as the render node makes it, with the
/// driver's range in it.
const Space = struct {
    vas: memory.VaSpace,
    va: ch.VaRange,

    fn init(b: *Rig) !Space {
        return .{ .vas = try b.stub.mem().newVaSpace(), .va = ch.VaRange.init(1 << 32, 1 << 40) };
    }
    fn deinit(s: *Space, b: *Rig) void {
        b.stub.mem().freeVaSpace(s.vas);
    }
};

/// A push buffer of the program's: its memory mapped at `va`.
const Buf = struct {
    sys: memory.Sys,
    va: u64,

    fn init(b: *Rig, s: *Space, size: u64) !Buf {
        const sys = try b.stub.mem().allocSys(size);
        const va = s.va.alloc(size, 0x1000).?;
        try b.stub.mem().map(s.vas, va, .{ .sys = sys.iova }, size, .{});
        return .{ .sys = sys, .va = va };
    }
    fn deinit(x: *Buf, b: *Rig, s: *Space) void {
        b.stub.mem().unmap(s.vas, x.va, x.sys.mem.len);
        s.va.free(x.va);
        b.stub.mem().freeSys(x.sys);
    }
    /// A semaphore release of `value` at `at`, as the program's own push.
    fn release(x: *Buf, off: usize, at: u64, value: u32) ch.Push {
        const w = [_]u32{
            ch.methodHeader(0, ch.NVC36F_SEM_ADDR_LO, 3),
            @truncate(at),
            @truncate(at >> 32),
            value,
            ch.methodHeader(0, ch.NVC36F_SEM_EXECUTE, 1),
            ch.SEM_EXECUTE_RELEASE,
        };
        for (w, 0..) |v, i| std.mem.writeInt(u32, x.sys.mem[off + 4 * i ..][0..4], v, .little);
        return .{ .va = x.va + off, .len = w.len * 4 };
    }
};

test "nvidia chan: the engines as GSP-RM lists them, the golden context made, then all freed" {
    const b = try Rig.init();
    defer b.deinit();
    try b.fifo.start();
    // GR0, its copy engine, and the two copy engines of their own; the
    // graphics engine's second copy engine alone on its runlist and the
    // video decoder left out.
    try expectEqual(@as(u32, 4), b.fifo.n_engines);
    const gr = b.fifo.find(.gr, false).?;
    try expectEqual(@as(u32, 0xa0), gr.nonstall.?);
    const ce = b.fifo.find(.ce, true).?;
    try expectEqual(@as(u32, 2), ce.inst);
    try expectEqual(@as(u32, 2), ce.runlist);
    try expect(b.fifo.find(.ce, false).?.grce);
    try expectEqual(cm.MTHDBUF_SIZE, b.fifo.mthdbuf_size);
    try expect(b.model.golden_done);
    try expectEqual(@as(u32, 1), b.model.promotes);
    // GRAPH_UNITS: 3 GPCs of 3 TPCs.
    try expectEqual(@as(u64, (9 << 8) | 3), b.fifo.graphUnits());
    // The nonstall leaves enabled (not the left-out copy engine's).
    try expectEqual(@as(u32, 0xb), b.model.leaf_en[5]);
    try expectEqual(@as(u32, 0x10), b.model.leaf_en[6]);
    // What stays: the global context buffers and USERD; GSP-RM holds
    // nothing of the golden channel.
    try expectEqual(@as(usize, 0), b.m().rm.held());
    try expect(b.stub.held() > 0);
    b.fifo.stop();
    try b.empty();
}

test "nvidia chan: a graphics channel, its objects, work run and seen done" {
    const b = try Rig.init();
    defer b.deinit();
    try b.fifo.start();
    var s = try Space.init(b);
    const c = try b.fifo.newChannel(.gr, s.vas, &s.va);
    try expectEqual(ch.FIRST_CHID + 1, c.chid);
    const st = b.model.live(c.chid).?;
    try expect(st.bound and st.scheduled and st.promoted);
    // A program's channel: without privilege, its USERD a page of its own.
    try expect(!st.priv);
    try expectEqual(@as(u64, 0), st.userd % 0x1000);
    for (ch.GR_CLASSES) |class| _ = try b.fifo.newObject(c, class);
    for (ch.GR_CLASSES.len..ch.MAX_OBJECTS) |_| _ = try b.fifo.newObject(c, ch.BLACKWELL_COMPUTE_B);
    try expectError(error.NoChannel, b.fifo.newObject(c, ch.BLACKWELL_B));
    var buf = try Buf.init(b, &s, 0x1000);
    const sema = buf.va + 0x800;
    const seq = try b.fifo.submit(c, &.{ buf.release(0, sema, 0x1234), buf.release(64, sema + 4, 0x5678) });
    try expectEqual(@as(u32, 1), seq);
    try expectEqual(@as(u32, 0x1234), std.mem.readInt(u32, buf.sys.mem[0x800..][0..4], .little));
    try expectEqual(@as(u32, 0x5678), std.mem.readInt(u32, buf.sys.mem[0x804..][0..4], .little));
    try expect(!c.isDone(seq));
    try expect(try b.fifo.service());
    try expect(c.isDone(seq));
    try expectEqual(@as(u32, 1), b.fifo.interrupts);
    // The leaf cleared by the driver.
    try expectEqual(@as(u32, 0), b.m().regs.get(regs.VF_INTR_LEAF + 4 * 5).? & 1);
    try expectEqual(@as(u32, 3), st.ran);
    buf.deinit(b, &s);
    b.fifo.freeChannel(c);
    try expectEqual(@as(usize, 3 + 1), b.m().rm.held()); // client, device, subdevice, VA space
    s.deinit(b);
    b.fifo.stop();
    try b.empty();
}

test "nvidia chan: a copy channel takes the copy class alone, on its own engine" {
    const b = try Rig.init();
    defer b.deinit();
    try b.fifo.start();
    var s = try Space.init(b);
    defer s.deinit(b);
    const c = try b.fifo.newChannel(.ce, s.vas, &s.va);
    try expectEqual(@as(u32, 2), c.engine.runlist);
    try expectEqual(@as(u32, 1), b.model.promotes); // no context to promote
    _ = try b.fifo.newObject(c, ch.BLACKWELL_DMA_COPY_B);
    try expectError(error.BadClass, b.fifo.newObject(c, ch.BLACKWELL_B));
    const seq = try b.fifo.submit(c, &.{});
    _ = try b.fifo.service();
    try expect(c.isDone(seq));
    try expectEqual(@as(u32, 1), b.fifo.interrupts);
    b.fifo.freeChannel(c);
    b.fifo.stop();
}

test "nvidia chan: work held by the engine stays pending, then completes in order" {
    const b = try Rig.init();
    defer b.deinit();
    try b.fifo.start();
    var s = try Space.init(b);
    const c = try b.fifo.newChannel(.gr, s.vas, &s.va);
    b.model.hold = true;
    var seqs: [5]u32 = undefined;
    for (&seqs) |*q| q.* = try b.fifo.submit(c, &.{});
    _ = try b.fifo.service();
    for (seqs) |q| try expect(!c.isDone(q));
    b.model.run();
    _ = try b.fifo.service();
    for (seqs) |q| try expect(c.isDone(q));
    try expectEqual(@as(u32, 5), c.semaphore());
    b.fifo.freeChannel(c);
    s.deinit(b);
    b.fifo.stop();
    try b.empty();
}

test "nvidia chan: the ring wraps many times; a full ring is said at once, and waited for only for the driver's own work" {
    const b = try Rig.init();
    defer b.deinit();
    try b.fifo.start();
    var s = try Space.init(b);
    const c = try b.fifo.newChannel(.gr, s.vas, &s.va);
    var buf = try Buf.init(b, &s, 0x1000);
    const sema = buf.va + 0x800;
    var pushes: [100]ch.Push = undefined;
    for (&pushes, 0..) |*p, i| p.* = buf.release(64 * (i % 32), sema, @intCast(i));
    var last: u32 = 0;
    for (0..60) |_| last = try b.fifo.submitWait(c, &pushes);
    _ = try b.fifo.service();
    try expect(c.isDone(last));
    // Held: the ring fills; the next submit is refused at once, with no
    // time passed (a program's work is kept by the render node), and
    // the driver's own after its wait.
    b.model.hold = true;
    var n: u32 = 0;
    while (c.free() >= 101) : (n += 1) _ = try b.fifo.submit(c, &pushes);
    try expect(n >= 9);
    try expect(!c.hasRoom(pushes.len));
    const t0 = b.m().now;
    try expectError(error.RingFull, b.fifo.submit(c, &pushes));
    try expectEqual(t0, b.m().now);
    try expectError(error.RingFull, b.fifo.submitWait(c, &pushes));
    try expect(b.m().now - t0 >= ch.RING_WAIT_US);
    b.model.hold = false;
    b.model.run();
    _ = try b.fifo.service();
    const q = try b.fifo.submit(c, &pushes);
    _ = try b.fifo.service();
    try expect(c.isDone(q));
    try expectError(error.BadPush, b.fifo.submit(c, &.{.{ .va = 2, .len = 4 }}));
    var many: [ch.EXEC_PUSH_MAX + 1]ch.Push = @splat(.{ .va = buf.va, .len = 0 });
    try expectError(error.BadPush, b.fifo.submit(c, &many));
    buf.deinit(b, &s);
    b.fifo.freeChannel(c);
    s.deinit(b);
    b.fifo.stop();
    try b.empty();
}

test "nvidia chan: a push at an address not mapped faults the channel: killed, freed on GSP-RM" {
    const b = try Rig.init();
    defer b.deinit();
    try b.fifo.start();
    var s = try Space.init(b);
    const c = try b.fifo.newChannel(.gr, s.vas, &s.va);
    const other = try b.fifo.newChannel(.gr, s.vas, &s.va);
    _ = try b.fifo.newObject(c, ch.BLACKWELL_B);
    const seq = try b.fifo.submit(c, &.{.{ .va = 0x7_0000_0000, .len = 64 }});
    try expect(try b.fifo.service());
    try expect(c.killed);
    try expectEqual(@as(i32, -19), c.err);
    try expect(!c.isDone(seq));
    try expect(!c.alive);
    try expectEqual(@as(u32, 1), b.fifo.rc_seen);
    try expect(b.model.live(c.chid) == null);
    try expectError(error.Killed, b.fifo.submit(c, &.{}));
    try expectError(error.Killed, b.fifo.newObject(c, ch.BLACKWELL_B));
    // The other channel runs on.
    const q = try b.fifo.submit(other, &.{});
    _ = try b.fifo.service();
    try expect(other.isDone(q));
    b.fifo.freeChannel(c);
    b.fifo.freeChannel(other);
    s.deinit(b);
    b.fifo.stop();
    try b.empty();
}

test "nvidia chan: GSP-RM's robust-channel error, while work is held: killed, the rest unharmed" {
    const b = try Rig.init();
    defer b.deinit();
    try b.fifo.start();
    var s = try Space.init(b);
    const c = try b.fifo.newChannel(.gr, s.vas, &s.va);
    b.model.hold = true;
    const seq = try b.fifo.submit(c, &.{});
    b.model.rc(c.chid, cm.EXCEPT_GR);
    try expect(try b.fifo.service());
    try expect(c.killed and !c.alive);
    b.model.run(); // the engine has nothing more of it
    _ = try b.fifo.service();
    try expect(!c.isDone(seq));
    // An error naming a channel the driver does not have is taken quietly.
    b.model.rc(40, cm.EXCEPT_GR);
    _ = try b.fifo.service();
    try expectEqual(@as(u32, 2), b.fifo.rc_seen);
    b.fifo.freeChannel(c);
    s.deinit(b);
    b.fifo.stop();
    try b.empty();
}

test "nvidia chan: refusals: a channel GSP-RM refuses, no VA left, memory out; nothing left behind" {
    const b = try Rig.init();
    defer b.deinit();
    try b.fifo.start();
    var s = try Space.init(b);
    b.m().rm.fail_class = ch.BLACKWELL_CHANNEL_GPFIFO_B;
    try expectError(error.RmNoMemory, b.fifo.newChannel(.gr, s.vas, &s.va));
    b.m().rm.fail_class = null;
    b.m().rm.fail_cmd = ch.NVA06F_CTRL_CMD_BIND;
    try expectError(error.RmRefused, b.fifo.newChannel(.gr, s.vas, &s.va));
    b.m().rm.fail_cmd = ch.NV2080_CTRL_CMD_GPU_PROMOTE_CTX;
    try expectError(error.RmRefused, b.fifo.newChannel(.gr, s.vas, &s.va));
    b.m().rm.fail_cmd = null;
    b.stub.vram_budget = 2;
    try expectError(error.OutOfMemory, b.fifo.newChannel(.gr, s.vas, &s.va));
    b.stub.vram_budget = null;
    b.stub.map_budget = 1;
    try expectError(error.OutOfMemory, b.fifo.newChannel(.gr, s.vas, &s.va));
    b.stub.map_budget = null;
    var tiny = ch.VaRange.init(1 << 32, (1 << 32) + 0x1000);
    try expectError(error.NoVa, b.fifo.newChannel(.gr, s.vas, &tiny));
    try expectEqual(@as(u32, 0), b.fifo.inUse());
    try expectEqual(@as(u32, 0), s.va.inUse());
    try expectEqual(@as(usize, 4), b.m().rm.held());
    // Channel ids run out.
    var made: u32 = 0;
    while (b.fifo.newChannel(.ce, s.vas, &s.va)) |_| made += 1 else |e| try expectEqual(error.NoChannel, e);
    try expectEqual(ch.MAX_CHANNELS - 2, made);
    b.fifo.stop();
    s.deinit(b);
    try b.empty();
}

test "nvidia chan: the start refused at each control leaves nothing held" {
    const cmds = [_]u32{
        ch.NV2080_CTRL_CMD_FIFO_GET_DEVICE_INFO_TABLE,
        ch.NV2080_CTRL_CMD_INTERNAL_INTR_GET_KERNEL_TABLE,
        ch.NV2080_CTRL_CMD_CE_GET_FAULT_METHOD_BUFFER_SIZE,
        ch.NV2080_CTRL_CMD_INTERNAL_STATIC_KGR_GET_CONTEXT_BUFFERS_INFO,
        ch.NV2080_CTRL_CMD_GPU_GET_FERMI_GPC_INFO,
        ch.NV2080_CTRL_CMD_GPU_PROMOTE_CTX,
    };
    for (cmds) |cmd| {
        const b = try Rig.init();
        defer b.deinit();
        b.m().rm.fail_cmd = cmd;
        try expectError(error.RmRefused, b.fifo.start());
        try b.empty();
    }
    const b = try Rig.init();
    defer b.deinit();
    b.m().rm.fail_class = ch.BLACKWELL_B;
    try expectError(error.RmNoMemory, b.fifo.start());
    try b.empty();
}

test "nvidia chan: the driver's end with channels running and work pending frees everything" {
    const b = try Rig.init();
    defer b.deinit();
    try b.fifo.start();
    var s = try Space.init(b);
    b.model.hold = true;
    for (0..6) |i| {
        const c = try b.fifo.newChannel(if (i % 2 == 0) .gr else .ce, s.vas, &s.va);
        _ = try b.fifo.newObject(c, ch.BLACKWELL_DMA_COPY_B);
        _ = try b.fifo.submit(c, &.{});
    }
    b.fifo.stop();
    try expectEqual(@as(usize, 4), b.m().rm.held());
    s.deinit(b);
    try b.empty();
}

test "nvidia chan: 300 random steps over channels, submits, faults and errors end with nothing held" {
    const b = try Rig.init();
    defer b.deinit();
    try b.fifo.start();
    var s = try Space.init(b);
    var buf = try Buf.init(b, &s, 0x2000);
    var rng = std.Random.DefaultPrng.init(0xc4a7);
    const rand = rng.random();
    var chans: [8]?*Fifo.Channel = @splat(null);
    var last: [8]u32 = @splat(0);
    for (0..300) |n| {
        const i = rand.uintLessThan(usize, chans.len);
        switch (rand.uintLessThan(u32, 10)) {
            0, 1 => if (chans[i] == null) {
                chans[i] = b.fifo.newChannel(if (rand.boolean()) .gr else .ce, s.vas, &s.va) catch null;
                last[i] = 0;
            },
            2 => if (chans[i]) |c| {
                b.fifo.freeChannel(c);
                chans[i] = null;
            },
            3 => if (chans[i]) |c| {
                if (!c.killed) b.model.rc(c.chid, cm.EXCEPT_GR);
            },
            4 => b.model.hold = rand.boolean(),
            5 => if (chans[i]) |c| {
                _ = b.fifo.submit(c, &.{.{ .va = 0x9_0000_0000, .len = 8 }}) catch {};
            },
            else => if (chans[i]) |c| {
                var pushes: [4]ch.Push = undefined;
                const k = rand.uintLessThan(usize, pushes.len + 1);
                for (pushes[0..k], 0..) |*p, j| p.* = buf.release(64 * j, buf.va + 0x1000 + 4 * i, @intCast(n));
                if (b.fifo.submit(c, pushes[0..k])) |q| last[i] = q else |e| switch (e) {
                    error.Killed, error.RingFull => {},
                    else => return e,
                }
            },
        }
        if (!b.model.hold) b.model.run();
        _ = try b.fifo.service();
        for (chans, 0..) |o, j| if (o) |c| {
            // Done work is never undone; a killed channel's never done.
            if (!c.killed and !b.model.hold and b.model.rung.items.len == 0 and last[j] != 0) try expect(c.isDone(last[j]));
            try expect(c.killed or c.alive);
            try expectEqual(!c.killed, b.model.live(c.chid) != null);
        };
    }
    for (chans) |o| if (o) |c| b.fifo.freeChannel(c);
    buf.deinit(b, &s);
    s.deinit(b);
    b.fifo.stop();
    try b.empty();
}

test "nvidia chan: a push whose address and length no entry can say is refused, whatever the numbers" {
    const b = try Rig.init();
    defer b.deinit();
    try b.fifo.start();
    var s = try Space.init(b);
    const c = try b.fifo.newChannel(.gr, s.vas, &s.va);
    const max = std.math.maxInt(u64);
    const bad = [_]ch.Push{
        // The sum of these wraps.
        .{ .va = max - 3, .len = 8 },
        .{ .va = max & ~@as(u64, 3), .len = 0x7f_fffc },
        .{ .va = 1 << 63, .len = 4 },
        // At and across the end of what an entry's 40 bits say.
        .{ .va = 1 << 40, .len = 0 },
        .{ .va = (1 << 40) - 4, .len = 8 },
        .{ .va = 1 << 47, .len = 4 },
        // Not words, or more of them than an entry's 21 bits count.
        .{ .va = 0x1000, .len = 6 },
        .{ .va = 0x1002, .len = 4 },
        .{ .va = 0x1000, .len = 1 << 23 },
        .{ .va = 0x1000, .len = 0xffff_fffc },
    };
    for (bad) |p| {
        try expect(!ch.pushOk(p));
        try expectError(error.BadPush, b.fifo.submit(c, &.{p}));
        try expectError(error.BadPush, b.fifo.submit(c, &.{ .{ .va = 0x1000, .len = 4 }, p }));
    }
    // The last words below the end are fine.
    try expect(ch.pushOk(.{ .va = (1 << 40) - 8, .len = 8 }));
    try expect(ch.pushOk(.{ .va = 0, .len = 0x7f_fffc }));
    // Nothing of the refused work reached the ring.
    try expectEqual(@as(u32, 0), c.put);
    b.fifo.freeChannel(c);
    s.deinit(b);
    b.fifo.stop();
    try b.empty();
}

test "nvidia chan: a channel GSP-RM does not free keeps its ring, its memory and its id" {
    const b = try Rig.init();
    defer b.deinit();
    try b.fifo.start();
    var s = try Space.init(b);
    const c = try b.fifo.newChannel(.gr, s.vas, &s.va);
    const chid = c.chid;
    const ring = c.ring.?;
    const inst = c.inst.?;
    const held = b.stub.held();
    // GSP-RM takes the free and never answers.
    b.m().rm.mute = rm.FN_FREE;
    b.fifo.freeChannel(c);
    b.m().rm.mute = null;
    try expectEqual(@as(u32, 1), b.fifo.lost);
    try expect(c.used and c.lost and c.killed and !c.alive);
    try expectEqual(@as(u32, 0), b.fifo.inUse());
    // All it had is still there, mapped, and the memory part was told.
    try expectEqual(held, b.stub.held());
    try expect(b.stub.lost);
    try expect(b.stub.mappingAt(s.vas.client, c.ring_va) != null);
    // The next channel gets another id, another ring and instance block.
    const d = try b.fifo.newChannel(.gr, s.vas, &s.va);
    try expect(d.chid != chid);
    try expect(d.ring.?.iova != ring.iova);
    try expect(d.inst.?.offset != inst.offset);
    try expect(d.ring_va != c.ring_va);
    // What that one gives back is kept out of use too.
    const kept = b.stub.kept;
    b.fifo.freeChannel(d);
    try expect(b.stub.kept > kept);
    // Work on the lost one: none.
    try expectError(error.Killed, b.fifo.submit(c, &.{}));
    b.fifo.stop();
    try expect(c.used);
    try t.clean(b.m());
}

test "nvidia chan: a killed channel GSP-RM does not free when it is reset is kept the same" {
    const b = try Rig.init();
    defer b.deinit();
    try b.fifo.start();
    var s = try Space.init(b);
    const c = try b.fifo.newChannel(.gr, s.vas, &s.va);
    const held = b.stub.held();
    b.m().rm.mute = rm.FN_FREE;
    b.model.rc(c.chid, cm.EXCEPT_GR);
    _ = try b.fifo.service();
    b.m().rm.mute = null;
    try expect(c.killed and c.lost);
    b.fifo.freeChannel(c);
    try expect(c.used);
    try expectEqual(held, b.stub.held());
    b.fifo.stop();
    try t.clean(b.m());
}

// The numbers below are the reference's, written out: nouveau's
// `nvif_chan506f_gpfifo_push` for a GPFIFO entry, `cl906f.h`'s method
// header, `clc36f.h`'s host methods, `gv100_fence_emit32` for the fence,
// `nvif/chanc36f.c` for USERD, and 570.144's `NV_CHANNEL_ALLOC_PARAMS`
// laid out as C lays it out.

test "nvidia chan: a GPFIFO entry, a method header and the fence, bit for bit" {
    // The low word the address; the high word its bits 39:32, "not the
    // main buffer" in bit 9, the length in words from bit 10, "no
    // prefetch" in bit 31.
    try expectEqual(@as(u64, 0x0000_2000_1234_5678), ch.gpEntry(0x1234_5678, 0x20, true, false));
    try expectEqual(@as(u64, 0x8000_42ab_0000_1000), ch.gpEntry(0xab_0000_1000, 0x40, false, true));
    try expectEqual(@as(u64, 0x7fff_feff_ffff_fffc), ch.gpEntry((1 << 40) - 4, 0x7f_fffc, false, false));
    // A header: the method's address in words in 11:0, the subchannel in
    // 15:13, the count in 28:16, "incrementing" (1) in 31:29.
    try expectEqual(@as(u32, 0x2003_0017), ch.methodHeader(0, 0x5c, 3));
    try expectEqual(@as(u32, 0x2001_e040), ch.methodHeader(7, 0x100, 1));
    // The fence: the semaphore's address (0x5c, 0x60: its low word, then
    // bits 39:32) and payload (0x64); released (1) once the engine is
    // idle (bit 20), a 32-bit payload, no timestamp (0x6c); a system
    // memory barrier (0x28 to 0x34, operation 5 in 31:27 of the last);
    // the non-stall interrupt (0x20).
    try expectEqual([13]u32{
        0x2003_0017, 0x9abc_d000, 0x12,        77,
        0x2001_001b, 0x0010_0001, 0x2004_000a, 0,
        0,           0,           0x2800_0000, 0x2001_0008,
        0,
    }, ch.fenceWords(0x12_9abc_d000, 77));
    try expectEqual(@as(u32, 13), ch.FENCE_WORDS);
    // USERD: GP_GET at 0x88, GP_PUT at 0x8c.
    try expectEqual(@as(usize, 0x88), ch.USERD_GP_GET);
    try expectEqual(@as(usize, 0x8c), ch.USERD_GP_PUT);
    // The most pushes of one EXEC, from a ring of 1024 entries of which
    // nouveau uses 1023: 1023 / 2 - 1.
    try expectEqual(@as(u32, 510), ch.EXEC_PUSH_MAX);
}

test "nvidia chan: a channel's allocation parameters where 570.144 has them" {
    var p: ch.ChannelAllocParams = .{};
    p.gp_fifo_offset = 0x1122_3344_5566_7788;
    p.gp_fifo_entries = 0xa1a2_a3a4;
    p.flags = 0xb1b2_b3b4;
    p.h_va_space = 0xc1c2_c3c4;
    p.engine_type = 0xd1d2_d3d4;
    p.instance_mem = .{ .base = 0x0102_0304_0506_0708, .size = 0x1000, .address_space = 2, .cache_attrib = 1 };
    p.userd_mem = .{ .base = 0x1112_1314_1516_1718, .size = 0x200, .address_space = 2, .cache_attrib = 1 };
    p.ramfc_mem = .{ .base = 0x2122_2324_2526_2728, .size = 0x200, .address_space = 2, .cache_attrib = 1 };
    p.mthdbuf_mem = .{ .base = 0x3132_3334_3536_3738, .size = 0x5000, .address_space = 1, .cache_attrib = 0 };
    p.internal_flags = 0xe1e2_e3e4;
    p.tpc_config_id = 0xf1f2_f3f4;
    const bytes = std.mem.asBytes(&p);
    try expectEqual(@as(usize, 368), bytes.len);
    const rd32 = struct {
        fn f(x: []const u8, at: usize) u32 {
            return std.mem.readInt(u32, x[at..][0..4], .little);
        }
    }.f;
    const rd64 = struct {
        fn f(x: []const u8, at: usize) u64 {
            return std.mem.readInt(u64, x[at..][0..8], .little);
        }
    }.f;
    try expectEqual(@as(u64, 0x1122_3344_5566_7788), rd64(bytes, 8));
    try expectEqual(@as(u32, 0xa1a2_a3a4), rd32(bytes, 16));
    try expectEqual(@as(u32, 0xb1b2_b3b4), rd32(bytes, 20));
    try expectEqual(@as(u32, 0xc1c2_c3c4), rd32(bytes, 28));
    try expectEqual(@as(u32, 0xd1d2_d3d4), rd32(bytes, 128));
    // Four descriptions of memory, 24 bytes each: base, size, address
    // space (1: system, 2: the card's), cache attribute.
    try expectEqual(@as(u64, 0x0102_0304_0506_0708), rd64(bytes, 144));
    try expectEqual(@as(u64, 0x1000), rd64(bytes, 152));
    try expectEqual(@as(u32, 2), rd32(bytes, 160));
    try expectEqual(@as(u32, 1), rd32(bytes, 164));
    try expectEqual(@as(u64, 0x1112_1314_1516_1718), rd64(bytes, 168));
    try expectEqual(@as(u64, 0x2122_2324_2526_2728), rd64(bytes, 192));
    try expectEqual(@as(u64, 0x3132_3334_3536_3738), rd64(bytes, 216));
    try expectEqual(@as(u64, 0x5000), rd64(bytes, 224));
    try expectEqual(@as(u32, 1), rd32(bytes, 232));
    try expectEqual(@as(u32, 0xe1e2_e3e4), rd32(bytes, 244));
    try expectEqual(@as(u32, 0xf1f2_f3f4), rd32(bytes, 360));
    // What is not set is zero: the handles nouveau leaves at 0, the
    // notifiers it does not give.
    for ([_]usize{ 0, 4, 24, 132, 136, 140, 240, 296, 300 }) |at| try expectEqual(@as(u32, 0), rd32(bytes, at));
    for (bytes[32..128]) |x| try expectEqual(@as(u8, 0), x);
    for (bytes[248..296]) |x| try expectEqual(@as(u8, 0), x);
    // The flags nouveau gives channel 13, privileged: its USERD the
    // sixth (5) of page 1, the page fixed (bit 21), privileged (bit 5).
    try expectEqual(@as(u32, (1 << 21) | (1 << 12) | (5 << 8) | (1 << 5)), ch.channelFlags(13, 0, true));
    try expectEqual(@as(u32, 13), ch.flagsChid((1 << 21) | (1 << 12) | (5 << 8)));
    // The classes and controls by number.
    try expectEqual(@as(u32, 0xca6f), ch.BLACKWELL_CHANNEL_GPFIFO_B);
    try expectEqual(@as(u32, 0xcab5), ch.BLACKWELL_DMA_COPY_B);
    try expectEqual(@as(u32, 0xa06f_0104), ch.NVA06F_CTRL_CMD_BIND);
    try expectEqual(@as(u32, 0xa06f_0103), ch.NVA06F_CTRL_CMD_GPFIFO_SCHEDULE);
    try expectEqual(@as(u32, 0x2080_012b), ch.NV2080_CTRL_CMD_GPU_PROMOTE_CTX);
}
