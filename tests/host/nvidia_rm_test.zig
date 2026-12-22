//! GSP-RM's object layer (`src/drivers/nvidia_rm.zig`) against the
//! card's model, GSP-RM's side of it in `nvidia_rm_model.zig`: clients,
//! devices, subdevices and events allocated and freed, each refusal with
//! GSP-RM's status, calls and answers larger than one ring element, GSP-RM's
//! own messages handed to their handlers, calls GSP-RM never answers
//! ending in their time, and random sequences of calls that end with
//! nothing held on either side.

const std = @import("std");
const nv = @import("nvidia");
const t = @import("nvidia_test.zig");
const rmm = @import("nvidia_rm_model.zig");
const Model = @import("nvidia_model.zig").Model;
const rm = nv.rm;
const gsp = nv.gsp;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const gpa = std.testing.allocator;

pub const Rm = rm.Rm(Model);

/// A card booted to GSP-RM running, and the object layer over it.
pub const Booted = struct {
    files: t.Made,
    rig: *t.Rig,
    d: t.Drv,
    buf: []u8,
    rm: Rm,

    pub fn init() !*Booted {
        return initWith(null);
    }

    /// The same, the model set by `cfg` before the boot.
    pub fn initWith(cfg: ?*const fn (*Model) void) !*Booted {
        const b = try gpa.create(Booted);
        errdefer gpa.destroy(b);
        b.files = try t.made();
        b.rig = try t.Rig.init();
        b.rig.m.fmc_image = b.files.fmc_image;
        b.rig.m.gsp_noise = 0;
        if (cfg) |f| f(&b.rig.m);
        b.d = b.rig.driver();
        try b.d.start(b.files.files());
        b.buf = try gpa.alloc(u8, rm.RPC_BUF);
        b.rm = b.d.rmLayer(b.buf);
        return b;
    }

    pub fn m(b: *Booted) *Model {
        return &b.rig.m;
    }

    pub fn deinit(b: *Booted) void {
        gpa.free(b.buf);
        b.rig.deinit();
        b.files.deinit();
        gpa.destroy(b);
    }
};

test "nvidia rm: a client, its device and subdevice, allocated as nouveau allocates them and freed" {
    const b = try Booted.init();
    defer b.deinit();
    const c = try b.rm.newClient();
    try expectEqual(rm.CLIENT_BASE, c);
    const dev = try b.rm.newDevice(c);
    try expectEqual(@as(u32, 3), b.rm.held());
    try expectEqual(@as(usize, 3), b.m().rm.held());
    const o = b.m().rm.find(c, rm.SUBDEVICE_HANDLE).?;
    try expectEqual(rm.NV20_SUBDEVICE_0, o.class);
    try expectEqual(rm.DEVICE_HANDLE, o.parent);
    // A second client takes the next number.
    const c2 = try b.rm.newClient();
    try expectEqual(rm.CLIENT_BASE | 1, c2);
    try b.rm.freeDevice(dev);
    try expectEqual(@as(u32, 2), b.rm.held());
    try b.rm.freeAll();
    try expectEqual(@as(u32, 0), b.rm.held());
    try expectEqual(@as(usize, 0), b.m().rm.held());
    try expectEqual(@as(u32, 0), b.d.x.refused);
    try t.clean(b.m());
}

test "nvidia rm: freeing a client or a parent drops what is under it, on both sides" {
    const b = try Booted.init();
    defer b.deinit();
    const c = try b.rm.newClient();
    _ = try b.rm.newDevice(c);
    try b.rm.free(c, rm.DEVICE_HANDLE);
    try expectEqual(@as(u32, 1), b.rm.held());
    try expectEqual(@as(usize, 1), b.m().rm.held());
    _ = try b.rm.newDevice(c);
    try b.rm.free(c, c);
    try expectEqual(@as(u32, 0), b.rm.held());
    try expectEqual(@as(usize, 0), b.m().rm.held());
    try t.clean(b.m());
}

test "nvidia rm: refusals, each with GSP-RM's status" {
    const b = try Booted.init();
    defer b.deinit();
    const c = try b.rm.newClient();
    const dev = try b.rm.newDevice(c);

    // Held already, or under a parent not held: refused before it is sent.
    var sp: rm.SubdeviceParams = .{};
    try expectError(error.HandleInUse, b.rm.allocT(c, dev.device, dev.subdevice, rm.NV20_SUBDEVICE_0, &sp));
    try expectError(error.UnknownObject, b.rm.allocT(c, 0x1234, 0x5678, rm.NV20_SUBDEVICE_0, &sp));
    try expectError(error.UnknownObject, b.rm.free(c, 0x9999));
    const sent = b.m().rm.allocs;

    // A class GSP-RM does not know, one under the wrong parent, a second
    // subdevice, parameters of the wrong size.
    var junk: [8]u8 = @splat(0);
    try expectError(error.RmRefused, b.rm.alloc(c, dev.device, 0x100, 0xbeef, &junk));
    try expectEqual(rm.NV_ERR_INVALID_CLASS, b.rm.last_status);
    try expectError(error.RmRefused, b.rm.allocT(c, c, 0x101, rm.NV20_SUBDEVICE_0, &sp));
    try expectEqual(rm.NV_ERR_INVALID_OBJECT_PARENT, b.rm.last_status);
    try expectError(error.RmRefused, b.rm.allocT(c, dev.device, 0x102, rm.NV20_SUBDEVICE_0, &sp));
    try expectEqual(rm.NV_ERR_IN_USE, b.rm.last_status);
    try expectError(error.RmRefused, b.rm.alloc(c, dev.device, 0x103, rm.NV20_SUBDEVICE_0, &junk));
    try expectEqual(rm.NV_ERR_INVALID_PARAM_STRUCT, b.rm.last_status);
    try expectEqual(sent + 4, b.m().rm.allocs);
    // None of them held.
    try expectEqual(@as(u32, 3), b.rm.held());

    // GSP-RM out of memory, or not ready: told apart.
    b.m().rm.fail_class = rm.NV01_EVENT_KERNEL_CALLBACK_EX;
    var ep: rm.EventParams = .{ .h_parent_client = c, .notify_index = 1 };
    try expectError(error.RmNoMemory, b.rm.allocT(c, dev.subdevice, 0x200, rm.NV01_EVENT_KERNEL_CALLBACK_EX, &ep));
    b.m().rm.fail_status = rm.NV_ERR_NOT_READY;
    try expectError(error.RmBusy, b.rm.allocT(c, dev.subdevice, 0x200, rm.NV01_EVENT_KERNEL_CALLBACK_EX, &ep));
    b.m().rm.fail_class = null;

    // Controls: on an object GSP-RM does not have, of another class, and
    // one it does not know.
    var sn: rm.SetNotificationParams = .{ .event = 1, .action = rm.NOTIFICATION_ACTION_REPEAT };
    try expectError(error.RmRefused, b.rm.controlT(c, 0x7777, rm.NV2080_CTRL_CMD_EVENT_SET_NOTIFICATION, &sn));
    try expectEqual(rm.NV_ERR_INVALID_OBJECT_HANDLE, b.rm.last_status);
    try expectError(error.RmRefused, b.rm.controlT(c, dev.device, rm.NV2080_CTRL_CMD_EVENT_SET_NOTIFICATION, &sn));
    try expectEqual(rm.NV_ERR_NOT_SUPPORTED, b.rm.last_status);
    try expectError(error.RmRefused, b.rm.controlT(c, dev.subdevice, 0x2080_ffff, &sn));
    try expectEqual(rm.NV_ERR_NOT_SUPPORTED, b.rm.last_status);
    try b.rm.controlT(c, dev.subdevice, rm.NV2080_CTRL_CMD_EVENT_SET_NOTIFICATION, &sn);

    // The RPC itself failing.
    b.m().rm.rpc_result = 0x1f;
    try expectError(error.RpcFailed, b.rm.controlT(c, dev.subdevice, rm.NV2080_CTRL_CMD_EVENT_SET_NOTIFICATION, &sn));
    b.m().rm.rpc_result = 0;

    try b.rm.freeAll();
    try expectEqual(@as(usize, 0), b.m().rm.held());
    try t.clean(b.m());
}

test "nvidia rm: a call GSP-RM never answers ends in its time, and the next works" {
    const b = try Booted.init();
    defer b.deinit();
    const c = try b.rm.newClient();
    b.m().rm.mute = rm.FN_GSP_RM_ALLOC;
    const before = b.m().now;
    var dp: rm.DeviceParams = .{ .h_client_share = c };
    try expectError(error.Timeout, b.rm.allocT(c, c, rm.DEVICE_HANDLE, rm.NV01_DEVICE_0, &dp));
    try expect(b.m().now - before <= rm.CALL_TIMEOUT_US + 100_000);
    try expectEqual(@as(u32, 1), b.rm.held()); // not held here, though GSP-RM has it
    b.m().rm.mute = null;
    try b.rm.free(c, c);
    try expectEqual(@as(usize, 0), b.m().rm.held());
    // A free GSP-RM never answers.
    const c2 = try b.rm.newClient();
    b.m().rm.mute = rm.FN_FREE;
    try expectError(error.Timeout, b.rm.free(c2, c2));
    try expectEqual(@as(u32, 1), b.rm.held());
}

const Seen = struct {
    events: u32 = 0,
    last: [16]u8 = @splat(0),
    prints: u32 = 0,

    fn onEvent(ctx: *anyopaque, ev: *const rm.PostEvent, data: []const u8) void {
        const s: *Seen = @ptrCast(@alignCast(ctx));
        s.events += 1;
        std.debug.assert(ev.notify_index & 0xffff == 7);
        @memcpy(s.last[0..data.len], data);
    }

    fn onPrint(ctx: *anyopaque, function: u32, payload: []const u8) void {
        const s: *Seen = @ptrCast(@alignCast(ctx));
        std.debug.assert(function == gsp.EVENT_UCODE_LIBOS_PRINT and payload.len > 0);
        s.prints += 1;
    }
};

test "nvidia rm: events posted to an event object reach its handler; GSP-RM's other messages theirs" {
    const b = try Booted.init();
    defer b.deinit();
    const c = try b.rm.newClient();
    const dev = try b.rm.newDevice(c);
    var seen: Seen = .{};
    const h = try b.rm.newHandle(c, rm.HANDLE_EVENT);
    try b.rm.newEvent(dev, h, 7, &seen, Seen.onEvent);
    try expectEqual(@as(u64, 1 << 7), b.m().rm.find(c, dev.subdevice).?.notify);
    try expectEqual(@as(u32, 1), b.m().rm.fire(b.m(), 7, "hello event"));
    try expectEqual(@as(u32, 0), b.m().rm.fire(b.m(), 8, "nobody"));
    _ = try b.rm.poll();
    try expectEqual(@as(u32, 1), seen.events);
    try std.testing.expectEqualStrings("hello event", seen.last[0..11]);

    // Messages GSP-RM sends while a call waits: handed on, the call
    // answered all the same.
    b.m().rm.noise = 5;
    var sn: rm.SetNotificationParams = .{ .event = 9, .action = rm.NOTIFICATION_ACTION_REPEAT };
    const unhandled = b.rm.stats.unhandled;
    try b.rm.controlT(c, dev.subdevice, rm.NV2080_CTRL_CMD_EVENT_SET_NOTIFICATION, &sn);
    try expectEqual(unhandled + 5, b.rm.stats.unhandled);
    try b.rm.onMessage(gsp.EVENT_UCODE_LIBOS_PRINT, &seen, Seen.onPrint);
    try b.rm.controlT(c, dev.subdevice, rm.NV2080_CTRL_CMD_EVENT_SET_NOTIFICATION, &sn);
    try expectEqual(@as(u32, 5), seen.prints);
    // An event posted while a call waits, too.
    b.m().rm.noise = 0;
    _ = b.m().rm.fire(b.m(), 7, "during a call!!");
    try b.rm.controlT(c, dev.subdevice, rm.NV2080_CTRL_CMD_EVENT_SET_NOTIFICATION, &sn);
    try expectEqual(@as(u32, 2), seen.events);

    // Freed with its subdevice: its handler goes with it.
    try b.rm.freeDevice(dev);
    _ = b.m().rm.fire(b.m(), 7, "gone");
    _ = try b.rm.poll();
    try expectEqual(@as(u32, 2), seen.events);
    try b.rm.freeAll();
    try t.clean(b.m());
}

/// A control of the test's own whose parameters span several ring
/// elements: GSP-RM adds one to every byte.
fn bigControl(_: ?*anyopaque, _: *Model, _: *rmm.Obj, params: []u8) u32 {
    for (params) |*p| p.* +%= 1;
    return rm.NV_OK;
}

test "nvidia rm: a call and its answer larger than one ring element, in continuation records" {
    const b = try Booted.init();
    defer b.deinit();
    const c = try b.rm.newClient();
    const dev = try b.rm.newDevice(c);
    const size = 3 * gsp.MAX_ELEMENT + 1234;
    b.m().rm.addControl(0x2080_7001, .{ .ctx = null, .f = bigControl, .size = size });
    const params = try gpa.alloc(u8, size);
    defer gpa.free(params);
    for (params, 0..) |*p, i| p.* = @truncate(i * 7);
    const before = b.m().commands.items.len;
    try b.rm.control(c, dev.subdevice, 0x2080_7001, params);
    for (params, 0..) |p, i| try expectEqual(@as(u8, @truncate(i * 7 + 1)), p);
    // The first element, then the continuation records.
    const cmds = b.m().commands.items[before..];
    try expectEqual(rm.FN_GSP_RM_CONTROL, cmds[0]);
    try expect(cmds.len == 4);
    for (cmds[1..]) |f| try expectEqual(gsp.FN_CONTINUATION_RECORD, f);
    // Past the layer's buffer: refused before anything is sent.
    const huge = try gpa.alloc(u8, rm.RPC_BUF);
    defer gpa.free(huge);
    try expectError(error.TooLarge, b.rm.control(c, dev.subdevice, 0x2080_7001, huge));
    try b.rm.freeAll();
    try t.clean(b.m());
}

test "nvidia rm: GSP-RM's object table full" {
    const b = try Booted.init();
    defer b.deinit();
    b.m().rm.max_objects = 1;
    const c = try b.rm.newClient();
    try expectError(error.RmNoMemory, b.rm.newDevice(c));
    try expectEqual(@as(u32, 1), b.rm.held());
    b.m().rm.max_objects = 2;
    // The device made, the subdevice refused: the device freed again.
    try expectError(error.RmNoMemory, b.rm.newDevice(c));
    try expectEqual(@as(u32, 1), b.rm.held());
    try expectEqual(@as(usize, 1), b.m().rm.held());
    try b.rm.freeAll();
}

test "nvidia rm: 3,000 random calls, both sides agreeing at every step and holding nothing at the end" {
    const b = try Booted.init();
    defer b.deinit();
    var rng = std.Random.DefaultPrng.init(0x2080);
    const rand = rng.random();
    var clients: std.ArrayList(u32) = .empty;
    defer clients.deinit(gpa);
    var seen: Seen = .{};
    for (0..3000) |_| {
        const roll = rand.uintLessThan(u32, 100);
        if (roll < 12 or clients.items.len == 0) {
            if (clients.items.len < 20) try clients.append(gpa, try b.rm.newClient());
        } else {
            const c = clients.items[rand.uintLessThan(usize, clients.items.len)];
            const has_dev = b.rm.classOf(c, rm.SUBDEVICE_HANDLE) != null;
            const dev: rm.Device = .{ .client = c, .device = rm.DEVICE_HANDLE, .subdevice = rm.SUBDEVICE_HANDLE };
            if (roll < 30) {
                if (b.rm.classOf(c, rm.DEVICE_HANDLE) != null) try expectError(error.HandleInUse, b.rm.newDevice(c)) else _ = try b.rm.newDevice(c);
            } else if (roll < 50 and has_dev) {
                const h = try b.rm.newHandle(c, rm.HANDLE_EVENT);
                b.rm.newEvent(dev, h, rand.uintLessThan(u32, 64), &seen, Seen.onEvent) catch |e| try expectEqual(error.NoHandlerRoom, e);
            } else if (roll < 60 and has_dev) {
                var sn: rm.SetNotificationParams = .{ .event = rand.uintLessThan(u32, 70), .action = rand.uintLessThan(u32, 4) };
                b.rm.controlT(c, dev.subdevice, rm.NV2080_CTRL_CMD_EVENT_SET_NOTIFICATION, &sn) catch |e| {
                    try expectEqual(error.RmRefused, e);
                    try expectEqual(rm.NV_ERR_INVALID_ARGUMENT, b.rm.last_status);
                };
            } else if (roll < 75 and has_dev) {
                // Free a random object of this client's (not the client).
                var pick: ?u32 = null;
                for (b.rm.objects) |o| if (o.used and o.client == c and o.handle != c and rand.boolean()) {
                    pick = o.handle;
                };
                if (pick) |h| try b.rm.free(c, h);
            } else if (roll < 85) {
                try b.rm.free(c, c);
                _ = clients.swapRemove(std.mem.indexOfScalar(u32, clients.items, c).?);
            } else {
                var junk: [4]u8 = @splat(0);
                try expectError(error.RmRefused, b.rm.alloc(c, c, try b.rm.newHandle(c, 0x1110_0000), 0x4242, &junk));
            }
        }
        try expectEqual(@as(usize, b.rm.held()), b.m().rm.held());
    }
    try b.rm.freeAll();
    try expectEqual(@as(u32, 0), b.rm.held());
    try expectEqual(@as(usize, 0), b.m().rm.held());
    try expectEqual(@as(u32, 0), b.d.x.refused);
    try t.clean(b.m());
}

// Answers that come late, short or wrong, and messages that never stop.

fn markA(_: ?*anyopaque, _: *Model, _: *rmm.Obj, params: []u8) u32 {
    @memset(params, 0xaa);
    return rm.NV_OK;
}

fn markB(_: ?*anyopaque, _: *Model, _: *rmm.Obj, params: []u8) u32 {
    @memset(params, 0xbb);
    return rm.NV_OK;
}

test "nvidia rm: the late answer to a call given up on is dropped, not taken for the next call's" {
    const b = try Booted.init();
    defer b.deinit();
    const c = try b.rm.newClient();
    const dev = try b.rm.newDevice(c);
    b.m().rm.addControl(0x2080_7001, .{ .ctx = null, .f = markA, .size = 8 });
    b.m().rm.addControl(0x2080_7002, .{ .ctx = null, .f = markB, .size = 8 });
    b.rm.timeout_us = 20_000;

    // A control GSP-RM answers only after the driver gave up on it.
    b.m().rm.late = rm.FN_GSP_RM_CONTROL;
    var p: [8]u8 = @splat(0);
    try expectError(error.Timeout, b.rm.control(c, dev.subdevice, 0x2080_7001, &p));
    try expectEqual(@as([8]u8, @splat(0)), p);
    b.m().rm.late = null;
    b.m().rm.releaseLate(b.m());
    // The next control of another command: its own answer, the late one
    // dropped on the way.
    try b.rm.control(c, dev.subdevice, 0x2080_7002, &p);
    try expectEqual(@as([8]u8, @splat(0xbb)), p);
    try expectEqual(@as(u32, 1), b.rm.stats.stale);

    // The same command on another object: told apart by the object.
    b.m().rm.addControl(0x0080_7001, .{ .ctx = null, .f = markA, .size = 8 });
    b.m().rm.addControl(0x0080_7002, .{ .ctx = null, .f = markB, .size = 8 });
    b.m().rm.late = rm.FN_GSP_RM_CONTROL;
    try expectError(error.Timeout, b.rm.control(c, dev.device, 0x0080_7001, &p));
    b.m().rm.late = null;
    b.m().rm.releaseLate(b.m());
    @memset(&p, 0);
    try b.rm.control(c, dev.device, 0x0080_7002, &p);
    try expectEqual(@as([8]u8, @splat(0xbb)), p);
    try expectEqual(@as(u32, 2), b.rm.stats.stale);

    // An allocation's late answer: GSP-RM has the object, the driver does
    // not hold it, and the next allocation is answered by its own.
    b.m().rm.late = rm.FN_GSP_RM_ALLOC;
    var ep: rm.EventParams = .{ .h_parent_client = c, .notify_index = rm.NV01_EVENT_CLIENT_RM | 3 };
    try expectError(error.Timeout, b.rm.allocT(c, dev.subdevice, 0x300, rm.NV01_EVENT_KERNEL_CALLBACK_EX, &ep));
    b.m().rm.late = null;
    b.m().rm.releaseLate(b.m());
    // Refused by its own answer (a class GSP-RM does not know), where the
    // late one said the other allocation was made.
    var junk: [8]u8 = @splat(0);
    try expectError(error.RmRefused, b.rm.alloc(c, dev.device, 0x301, 0xbeef, &junk));
    try expectEqual(rm.NV_ERR_INVALID_CLASS, b.rm.last_status);
    try expect(b.rm.classOf(c, 0x300) == null and b.rm.classOf(c, 0x301) == null);
    try expectEqual(@as(u32, 3), b.rm.stats.stale);

    // A free's: the late answer names another object.
    const c2 = try b.rm.newClient();
    const dev2 = try b.rm.newDevice(c2);
    b.m().rm.late = rm.FN_FREE;
    try expectError(error.Timeout, b.rm.free(c2, dev2.subdevice));
    b.m().rm.late = null;
    b.m().rm.releaseLate(b.m());
    // The device's free is answered by its own (GSP-RM frees it).
    try b.rm.free(c2, dev2.device);
    try expectEqual(@as(u32, 4), b.rm.stats.stale);
    try expect(b.rm.classOf(c2, dev2.device) == null);

    // Late answers with nothing waiting for them are dropped by the next
    // call too, however many.
    b.m().rm.late = rm.FN_GSP_RM_CONTROL;
    for (0..3) |_| try expectError(error.Timeout, b.rm.control(c, dev.subdevice, 0x2080_7001, &p));
    b.m().rm.late = null;
    b.m().rm.releaseLate(b.m());
    @memset(&p, 0);
    try b.rm.control(c, dev.subdevice, 0x2080_7002, &p);
    try expectEqual(@as([8]u8, @splat(0xbb)), p);
    try expectEqual(@as(u32, 7), b.rm.stats.stale);

    b.rm.timeout_us = rm.CALL_TIMEOUT_US;
    try b.rm.freeAll();
    try t.clean(b.m());
}

test "nvidia rm: an answer shorter than its header, one that says more than the layer holds, a failed RPC" {
    const b = try Booted.init();
    defer b.deinit();
    const c = try b.rm.newClient();
    const dev = try b.rm.newDevice(c);
    b.m().rm.addControl(0x2080_7001, .{ .ctx = null, .f = markA, .size = 8 });
    var p: [8]u8 = @splat(0);

    // Cut short of the control's header (24 bytes), at each length.
    for ([_]usize{ 0, 4, 11, 12, 23 }) |n| {
        b.m().rm.short_answer = n;
        try expectError(error.BadReply, b.rm.control(c, dev.subdevice, 0x2080_7001, &p));
    }
    // An allocation's header is 32.
    b.m().rm.short_answer = 31;
    var ep: rm.EventParams = .{ .h_parent_client = c, .notify_index = rm.NV01_EVENT_CLIENT_RM | 3 };
    try expectError(error.BadReply, b.rm.allocT(c, dev.subdevice, 0x300, rm.NV01_EVENT_KERNEL_CALLBACK_EX, &ep));
    try expect(b.rm.classOf(c, 0x300) == null);
    b.m().rm.short_answer = null;
    // The header alone, its parameters missing: taken, nothing copied past it.
    b.m().rm.short_answer = 24;
    b.m().rm.answer_size = 0;
    @memset(&p, 0);
    try b.rm.control(c, dev.subdevice, 0x2080_7001, &p);
    try expectEqual(@as([8]u8, @splat(0)), p);
    b.m().rm.short_answer = null;

    // Parameters said to be larger than the layer's buffer: refused, and
    // nothing waited for.
    b.m().rm.answer_size = rm.RPC_BUF;
    const before = b.m().now;
    try expectError(error.TooLarge, b.rm.control(c, dev.subdevice, 0x2080_7001, &p));
    try expect(b.m().now - before < 10_000);
    // Larger than what came, within the buffer: the rest never comes,
    // and the call ends in its time.
    b.rm.timeout_us = 20_000;
    b.m().rm.answer_size = 3 * gsp.MAX_ELEMENT;
    try expectError(error.Timeout, b.rm.control(c, dev.subdevice, 0x2080_7001, &p));
    b.m().rm.answer_size = null;
    b.rm.timeout_us = rm.CALL_TIMEOUT_US;

    // The RPC itself failed: the header's result kept, whatever follows.
    b.m().rm.rpc_result = 0x55;
    try expectError(error.RpcFailed, b.rm.control(c, dev.subdevice, 0x2080_7001, &p));
    try expectEqual(@as(u32, 0x55), b.rm.last_status);
    b.m().rm.rpc_result = 0;

    // And the calls after each of these work.
    try b.rm.control(c, dev.subdevice, 0x2080_7001, &p);
    try expectEqual(@as([8]u8, @splat(0xaa)), p);

    // A free whose RPC failed: still held here, not known freed.
    b.m().rm.rpc_result = 0x55;
    try expectError(error.RpcFailed, b.rm.free(c, dev.subdevice));
    try expect(b.rm.classOf(c, dev.subdevice) != null);
    b.m().rm.rpc_result = 0;
    try b.rm.freeAll();
    try t.clean(b.m());
}

test "nvidia rm: GSP-RM's own messages without end do not stretch a call's time, nor keep a poll" {
    const b = try Booted.init();
    defer b.deinit();
    const c = try b.rm.newClient();
    const dev = try b.rm.newDevice(c);
    b.m().rm.addControl(0x2080_7001, .{ .ctx = null, .f = markA, .size = 8 });
    var p: [8]u8 = @splat(0);
    // A print every time the ring is read empty, and the call's answer
    // never: the call still ends in its time.
    b.m().gsp_flood = true;
    b.m().rm.mute = rm.FN_GSP_RM_CONTROL;
    b.rm.timeout_us = 3_000;
    const before = b.m().now;
    const messages = b.rm.stats.messages;
    try expectError(error.Timeout, b.rm.control(c, dev.subdevice, 0x2080_7001, &p));
    try expect(b.m().now - before <= 3_000 + 1_000);
    try expect(b.rm.stats.messages > messages + 100);
    // A poll takes a ring's worth at most and returns.
    for (0..4) |_| try expect((try b.rm.poll()) <= gsp.QUEUE_ENTRIES);
    // With the answer coming, the call is answered among them.
    b.m().rm.mute = null;
    b.rm.timeout_us = rm.CALL_TIMEOUT_US;
    try b.rm.control(c, dev.subdevice, 0x2080_7001, &p);
    try expectEqual(@as([8]u8, @splat(0xaa)), p);
    b.m().gsp_flood = false;
    try b.rm.freeAll();
    try t.clean(b.m());
}
