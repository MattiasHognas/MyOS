//! GSP-RM's objects in the card's model (`nvidia_model.zig`): what it
//! does with `GSP_RM_ALLOC`, `GSP_RM_CONTROL` and `FREE` once it runs.
//! Clients and the objects under them are kept as GSP-RM keeps them, and
//! each call is checked as GSP-RM checks it: the client, the parent and
//! the handle, the class allowed under that parent, the parameters' size,
//! the control's class against its object's, with GSP-RM's statuses for
//! each refusal. Large commands and answers travel in continuation
//! records. A few controls are built in (an event's notifications, an
//! address space's page directory set and unset); a test adds its own
//! (`addControl`) and classes (`addClass`), as the parts of the driver
//! that use more of GSP-RM do. Knobs make it refuse, fail the RPC, stay
//! silent, or post messages of its own before each answer.

const std = @import("std");
const nv = @import("nvidia");
const gsp = nv.gsp;
const rm = nv.rm;
const Model = @import("nvidia_model.zig").Model;

pub const Obj = struct {
    client: u32,
    parent: u32,
    handle: u32,
    class: u32,
    /// The first bytes of its allocation's parameters.
    params: [64]u8 = @splat(0),
    /// Events whose notifications are on (a subdevice's).
    notify: u64 = 0,
};

pub const ControlFn = *const fn (ctx: ?*anyopaque, m: *Model, obj: *Obj, params: []u8) u32;

pub const Control = struct { ctx: ?*anyopaque, f: ControlFn, size: usize, out_size: ?usize = null };

/// A class allowed under `parents`, its parameters `size` bytes; `check`,
/// if set, refuses (a status) or takes (0) an allocation's parameters
/// as the part of GSP-RM that owns the class does.
pub const ClassRule = struct {
    class: u32,
    parents: []const u32,
    size: usize,
    check: ?CheckFn = null,
    ctx: ?*anyopaque = null,
};

pub const CheckFn = *const fn (ctx: ?*anyopaque, m: *Model, client: u32, parent: *Obj, handle: u32, params: []u8) u32;

pub const Kept = struct { function: u32, seq: u32, bytes: []u8 };

pub const PageDir = struct { client: u32, vaspace: u32, pdb: u64, entries: u32 };

/// `NV_VASPACE_ALLOCATION_PARAMETERS`' size.
pub const VASPACE_PARAMS_SIZE = 48;
pub const NV0080_CTRL_CMD_DMA_SET_PAGE_DIRECTORY: u32 = 0x0080_1813;
pub const NV0080_CTRL_CMD_DMA_UNSET_PAGE_DIRECTORY: u32 = 0x0080_1814;

const builtin_classes = [_]ClassRule{
    .{ .class = rm.NV01_DEVICE_0, .parents = &.{rm.NV01_ROOT}, .size = @sizeOf(rm.DeviceParams) },
    .{ .class = rm.NV20_SUBDEVICE_0, .parents = &.{rm.NV01_DEVICE_0}, .size = @sizeOf(rm.SubdeviceParams) },
    .{ .class = rm.NV01_EVENT_KERNEL_CALLBACK_EX, .parents = &.{ rm.NV20_SUBDEVICE_0, rm.NV01_DEVICE_0 }, .size = @sizeOf(rm.EventParams) },
    .{ .class = rm.FERMI_VASPACE_A, .parents = &.{rm.NV01_DEVICE_0}, .size = VASPACE_PARAMS_SIZE },
};

pub const RmModel = struct {
    gpa: std.mem.Allocator,
    objects: std.ArrayList(Obj) = .empty,
    controls: std.AutoHashMapUnmanaged(u32, Control) = .empty,
    classes: std.ArrayList(ClassRule) = .empty,
    page_dirs: std.ArrayList(PageDir) = .empty,
    /// GSP-RM's own objects (its internal client, device and
    /// subdevice), which controls may name but the driver never holds:
    /// not counted in `held`.
    internal: std.ArrayList(Obj) = .empty,
    /// Classes whose objects take another class's controls (a channel
    /// class takes `NVA06F` controls): object class, control class.
    families: std.ArrayList([2]u32) = .empty,
    /// A large command under way: its function, sequence, bytes so far
    /// and the bytes it says it has.
    pending: std.ArrayList(u8) = .empty,
    pending_fn: u32 = 0,
    pending_seq: u32 = 0,
    pending_want: usize = 0,

    // Knobs.
    /// Calls of this function left unanswered.
    mute: ?u32 = null,
    /// Allocations of this class refused with `fail_status`.
    fail_class: ?u32 = null,
    fail_status: u32 = rm.NV_ERR_NO_MEMORY,
    /// Control calls of this command refused with `fail_cmd_status`.
    fail_cmd: ?u32 = null,
    fail_cmd_status: u32 = rm.NV_ERR_INVALID_ARGUMENT,
    /// The RPC header's result on every answer (0: none).
    rpc_result: u32 = 0,
    /// Messages of GSP-RM's own posted before each answer.
    noise: u32 = 0,
    /// The most objects GSP-RM holds: past it, `NO_MEMORY`.
    max_objects: usize = 4096,
    /// Answers to calls of this function kept back, each posted by
    /// `releaseLate`: a GSP-RM that answers after its caller gave up.
    late: ?u32 = null,
    kept: std.ArrayList(Kept) = .empty,
    /// Every answer cut to this many bytes.
    short_answer: ?usize = null,
    /// The parameters' size an allocation's or a control's answer says
    /// it carries, whatever it carries.
    answer_size: ?u32 = null,

    // What happened.
    allocs: u32 = 0,
    ctrls: u32 = 0,
    frees: u32 = 0,
    refused: u32 = 0,

    pub fn deinit(r: *RmModel) void {
        r.objects.deinit(r.gpa);
        r.controls.deinit(r.gpa);
        r.classes.deinit(r.gpa);
        r.page_dirs.deinit(r.gpa);
        r.internal.deinit(r.gpa);
        r.families.deinit(r.gpa);
        r.pending.deinit(r.gpa);
        for (r.kept.items) |k| r.gpa.free(k.bytes);
        r.kept.deinit(r.gpa);
    }

    /// The answers kept back (`late`) posted now, oldest first.
    pub fn releaseLate(r: *RmModel, m: *Model) void {
        for (r.kept.items) |k| {
            m.post(k.function, r.rpc_result, k.seq, k.bytes);
            r.gpa.free(k.bytes);
        }
        r.kept.clearRetainingCapacity();
    }

    pub fn addControl(r: *RmModel, cmd: u32, c: Control) void {
        r.controls.put(r.gpa, cmd, c) catch unreachable;
    }

    pub fn addClass(r: *RmModel, rule: ClassRule) void {
        r.classes.append(r.gpa, rule) catch unreachable;
    }

    pub fn find(r: *RmModel, client: u32, handle: u32) ?*Obj {
        for (r.objects.items) |*o| if (o.client == client and o.handle == handle) return o;
        return null;
    }

    pub fn findInternal(r: *RmModel, client: u32, handle: u32) ?*Obj {
        for (r.internal.items) |*o| if (o.client == client and o.handle == handle) return o;
        return null;
    }

    fn inFamily(r: *const RmModel, class: u32, family: u32) bool {
        for (r.families.items) |f| if (f[0] == class and f[1] == family) return true;
        return false;
    }

    /// The objects GSP-RM holds for clients of the driver.
    pub fn held(r: *const RmModel) usize {
        return r.objects.items.len;
    }

    fn ruleFor(r: *RmModel, class: u32) ?ClassRule {
        for (r.classes.items) |c| if (c.class == class) return c;
        for (builtin_classes) |c| if (c.class == class) return c;
        return null;
    }

    /// A command for this part of GSP-RM: true when it was one.
    pub fn command(r: *RmModel, m: *Model, rpc: gsp.RpcHeader, payload: []const u8) bool {
        switch (rpc.function) {
            rm.FN_GSP_RM_ALLOC, rm.FN_GSP_RM_CONTROL => {
                const size_at: usize = if (rpc.function == rm.FN_GSP_RM_ALLOC) 20 else 16;
                const head: usize = if (rpc.function == rm.FN_GSP_RM_ALLOC) 32 else 24;
                if (payload.len < head) {
                    m.violate("an RM call shorter than its header");
                    return true;
                }
                const want = head + std.mem.readInt(u32, payload[size_at..][0..4], .little);
                if (want > payload.len) {
                    if (payload.len != gsp.MAX_PAYLOAD) m.violate("an RM call shorter than its parameters");
                    r.pending.clearRetainingCapacity();
                    r.pending.appendSlice(r.gpa, payload) catch unreachable;
                    r.pending_fn = rpc.function;
                    r.pending_seq = rpc.sequence;
                    r.pending_want = want;
                    return true;
                }
                if (want != payload.len) m.violate("an RM call longer than its parameters");
                r.call(m, rpc.function, rpc.sequence, payload[0..want]);
                return true;
            },
            gsp.FN_CONTINUATION_RECORD => {
                if (r.pending_want == 0) {
                    m.violate("a continuation record of nothing");
                    return true;
                }
                r.pending.appendSlice(r.gpa, payload) catch unreachable;
                if (r.pending.items.len >= r.pending_want) {
                    if (r.pending.items.len != r.pending_want) m.violate("continuation records past the call");
                    const bytes = r.gpa.dupe(u8, r.pending.items[0..r.pending_want]) catch unreachable;
                    defer r.gpa.free(bytes);
                    r.pending_want = 0;
                    r.call(m, r.pending_fn, r.pending_seq, bytes);
                }
                return true;
            },
            rm.FN_FREE => {
                if (payload.len != @sizeOf(rm.FreeParams)) m.violate("a free of the wrong size");
                var p = std.mem.bytesToValue(rm.FreeParams, payload[0..@sizeOf(rm.FreeParams)]);
                r.frees += 1;
                p.status = r.free(m, p.h_root, p.h_object_old);
                if (p.h_object_parent != 0) m.violate("a free naming a parent");
                r.answer(m, rm.FN_FREE, rpc.sequence, std.mem.asBytes(&p));
                return true;
            },
            else => return false,
        }
    }

    fn call(r: *RmModel, m: *Model, function: u32, seq: u32, bytes: []const u8) void {
        const out = r.gpa.dupe(u8, bytes) catch unreachable;
        defer r.gpa.free(out);
        if (function == rm.FN_GSP_RM_ALLOC) {
            var h = std.mem.bytesToValue(rm.AllocHeader, out[0..32]);
            r.allocs += 1;
            h.status = r.alloc(m, h, out[32..]);
            if (h.status != 0) r.refused += 1;
            @memcpy(out[0..32], std.mem.asBytes(&h));
            if (r.answer_size) |n| std.mem.writeInt(u32, out[20..24], n, .little);
        } else {
            var h = std.mem.bytesToValue(rm.ControlHeader, out[0..24]);
            r.ctrls += 1;
            h.status = r.control(m, h, out[24..]);
            if (h.status != 0) r.refused += 1;
            @memcpy(out[0..24], std.mem.asBytes(&h));
            if (r.answer_size) |n| std.mem.writeInt(u32, out[16..20], n, .little);
        }
        r.answer(m, function, seq, out);
    }

    fn answer(r: *RmModel, m: *Model, function: u32, seq: u32, bytes: []const u8) void {
        if (r.mute) |f| if (f == function) return;
        if (r.late) |f| if (f == function) {
            r.kept.append(r.gpa, .{ .function = function, .seq = seq, .bytes = r.gpa.dupe(u8, bytes) catch unreachable }) catch unreachable;
            return;
        };
        for (0..r.noise) |i| m.post(gsp.EVENT_UCODE_LIBOS_PRINT, 0, 0, if (i % 2 == 0) "print" else "another print");
        m.post(function, r.rpc_result, seq, bytes[0..@min(bytes.len, r.short_answer orelse bytes.len)]);
    }

    fn alloc(r: *RmModel, m: *Model, h: rm.AllocHeader, params: []u8) u32 {
        if (r.fail_class) |c| if (c == h.h_class) return r.fail_status;
        if (r.objects.items.len >= r.max_objects) return rm.NV_ERR_NO_MEMORY;
        if (h.h_class == rm.NV01_ROOT) {
            if (h.h_parent != h.h_client or h.h_object != h.h_client) return rm.NV_ERR_INVALID_OBJECT_PARENT;
            if (params.len != @sizeOf(rm.RootParams)) return rm.NV_ERR_INVALID_PARAM_STRUCT;
            if (std.mem.readInt(u32, params[0..4], .little) != h.h_client) return rm.NV_ERR_INVALID_ARGUMENT;
            if (r.find(h.h_client, h.h_client) != null) return rm.NV_ERR_INSERT_DUPLICATE_NAME;
            r.objects.append(r.gpa, .{ .client = h.h_client, .parent = 0, .handle = h.h_client, .class = 0 }) catch unreachable;
            return rm.NV_OK;
        }
        if (r.find(h.h_client, h.h_client) == null) return rm.NV_ERR_INVALID_CLIENT;
        const parent = r.find(h.h_client, h.h_parent) orelse return rm.NV_ERR_INVALID_OBJECT_PARENT;
        if (r.find(h.h_client, h.h_object) != null) return rm.NV_ERR_INSERT_DUPLICATE_NAME;
        const c = r.ruleFor(h.h_class) orelse return rm.NV_ERR_INVALID_CLASS;
        if (std.mem.indexOfScalar(u32, c.parents, parent.class) == null) return rm.NV_ERR_INVALID_OBJECT_PARENT;
        if (params.len != c.size) return rm.NV_ERR_INVALID_PARAM_STRUCT;
        if (c.check) |f| {
            const s = f(c.ctx, m, h.h_client, parent, h.h_object, params);
            if (s != rm.NV_OK) return s;
        }
        // One device and one subdevice under each parent, as GSP-RM keeps
        // device 0 and subdevice 0.
        if (h.h_class == rm.NV01_DEVICE_0 or h.h_class == rm.NV20_SUBDEVICE_0) {
            for (r.objects.items) |o| if (o.client == h.h_client and o.class == h.h_class and o.parent == h.h_parent) return rm.NV_ERR_IN_USE;
        }
        if (h.h_class == rm.NV01_DEVICE_0 and std.mem.readInt(u32, params[4..8], .little) != h.h_client) return rm.NV_ERR_INVALID_ARGUMENT;
        var o: Obj = .{ .client = h.h_client, .parent = h.h_parent, .handle = h.h_object, .class = h.h_class };
        const n = @min(params.len, o.params.len);
        @memcpy(o.params[0..n], params[0..n]);
        r.objects.append(r.gpa, o) catch unreachable;
        return rm.NV_OK;
    }

    fn control(r: *RmModel, m: *Model, h: rm.ControlHeader, params: []u8) u32 {
        if (r.find(h.h_client, h.h_client) == null and r.findInternal(h.h_client, h.h_client) == null) return rm.NV_ERR_INVALID_CLIENT;
        const o = r.find(h.h_client, h.h_object) orelse r.findInternal(h.h_client, h.h_object) orelse return rm.NV_ERR_INVALID_OBJECT_HANDLE;
        if (r.fail_cmd) |c| if (c == h.cmd) return r.fail_cmd_status;
        if (rm.controlClass(h.cmd) != o.class and !r.inFamily(o.class, rm.controlClass(h.cmd))) return rm.NV_ERR_NOT_SUPPORTED;
        switch (h.cmd) {
            rm.NV2080_CTRL_CMD_EVENT_SET_NOTIFICATION => {
                if (params.len != @sizeOf(rm.SetNotificationParams)) return rm.NV_ERR_INVALID_PARAM_STRUCT;
                const p = std.mem.bytesToValue(rm.SetNotificationParams, params[0..20]);
                if (p.event >= 64) return rm.NV_ERR_INVALID_ARGUMENT;
                switch (p.action) {
                    rm.NOTIFICATION_ACTION_DISABLE => o.notify &= ~(@as(u64, 1) << @intCast(p.event)),
                    rm.NOTIFICATION_ACTION_SINGLE, rm.NOTIFICATION_ACTION_REPEAT => o.notify |= @as(u64, 1) << @intCast(p.event),
                    else => return rm.NV_ERR_INVALID_ARGUMENT,
                }
                return rm.NV_OK;
            },
            NV0080_CTRL_CMD_DMA_SET_PAGE_DIRECTORY => {
                if (params.len != 32) return rm.NV_ERR_INVALID_PARAM_STRUCT;
                const pdb = std.mem.readInt(u64, params[0..8], .little);
                const entries = std.mem.readInt(u32, params[8..12], .little);
                const flags = std.mem.readInt(u32, params[12..16], .little);
                const vas = std.mem.readInt(u32, params[16..20], .little);
                const v = r.find(h.h_client, vas) orelse return rm.NV_ERR_INVALID_OBJECT_HANDLE;
                if (v.class != rm.FERMI_VASPACE_A or v.parent != o.handle) return rm.NV_ERR_INVALID_OBJECT;
                // Only an address space whose page tables are its client's.
                if (std.mem.readInt(u32, v.params[4..8], .little) & (1 << 3) == 0) return rm.NV_ERR_INVALID_STATE;
                if (pdb & 0xfff != 0 or flags & 3 != 0) return rm.NV_ERR_INVALID_ARGUMENT;
                for (r.page_dirs.items) |d| if (d.client == h.h_client and d.vaspace == vas) return rm.NV_ERR_IN_USE;
                r.page_dirs.append(r.gpa, .{ .client = h.h_client, .vaspace = vas, .pdb = pdb, .entries = entries }) catch unreachable;
                if (entries != 2) m.violate("a page directory whose root is not the version 3 format's two entries");
                return rm.NV_OK;
            },
            NV0080_CTRL_CMD_DMA_UNSET_PAGE_DIRECTORY => {
                if (params.len != 8) return rm.NV_ERR_INVALID_PARAM_STRUCT;
                const vas = std.mem.readInt(u32, params[0..4], .little);
                for (r.page_dirs.items, 0..) |d, i| if (d.client == h.h_client and d.vaspace == vas) {
                    _ = r.page_dirs.swapRemove(i);
                    return rm.NV_OK;
                };
                return rm.NV_ERR_INVALID_OBJECT_HANDLE;
            },
            else => {},
        }
        const c = r.controls.get(h.cmd) orelse return rm.NV_ERR_NOT_SUPPORTED;
        if (params.len != c.size) return rm.NV_ERR_INVALID_PARAM_STRUCT;
        return c.f(c.ctx, m, o, params);
    }

    fn free(r: *RmModel, m: *Model, client: u32, handle: u32) u32 {
        if (r.find(client, client) == null) return rm.NV_ERR_INVALID_CLIENT;
        if (r.find(client, handle) == null) return rm.NV_ERR_INVALID_OBJECT_HANDLE;
        r.drop(m, client, handle);
        return rm.NV_OK;
    }

    /// `handle` and everything under it gone; a client takes all of its.
    fn drop(r: *RmModel, m: *Model, client: u32, handle: u32) void {
        var gone: std.ArrayList(u32) = .empty;
        defer gone.deinit(r.gpa);
        gone.append(r.gpa, handle) catch unreachable;
        var changed = true;
        while (changed) {
            changed = false;
            for (r.objects.items) |o| {
                if (o.client != client or std.mem.indexOfScalar(u32, gone.items, o.handle) != null) continue;
                if (handle == client or std.mem.indexOfScalar(u32, gone.items, o.parent) != null) {
                    gone.append(r.gpa, o.handle) catch unreachable;
                    changed = true;
                }
            }
        }
        var i: usize = 0;
        while (i < r.objects.items.len) {
            const o = r.objects.items[i];
            if (o.client == client and std.mem.indexOfScalar(u32, gone.items, o.handle) != null) {
                _ = r.objects.orderedRemove(i);
            } else i += 1;
        }
        var j: usize = 0;
        while (j < r.page_dirs.items.len) {
            const d = r.page_dirs.items[j];
            if (d.client == client and std.mem.indexOfScalar(u32, gone.items, d.vaspace) != null) {
                if (handle != client) m.violate("an address space freed with its page directory set");
                _ = r.page_dirs.swapRemove(j);
            } else j += 1;
        }
    }

    /// Event `id` happened: posted to every event object for it whose
    /// subdevice has its notifications on. How many.
    pub fn fire(r: *RmModel, m: *Model, id: u32, data: []const u8) u32 {
        var n: u32 = 0;
        for (r.objects.items) |o| {
            if (o.class != rm.NV01_EVENT_KERNEL_CALLBACK_EX) continue;
            const idx = std.mem.readInt(u32, o.params[12..16], .little);
            if (idx & 0xffff != id) continue;
            const parent = r.find(o.client, o.parent) orelse continue;
            if (parent.notify & (@as(u64, 1) << @intCast(id)) == 0) continue;
            var buf: [256]u8 = @splat(0);
            const ev: rm.PostEvent = .{
                .h_client = o.client,
                .h_event = o.handle,
                .notify_index = idx,
                .data = 0,
                .info16 = 0,
                .status = 0,
                .event_data_size = @intCast(data.len),
                .notify_list = 0,
            };
            @memcpy(buf[0..rm.POST_EVENT_DATA], std.mem.asBytes(&ev)[0..rm.POST_EVENT_DATA]);
            @memcpy(buf[rm.POST_EVENT_DATA..][0..data.len], data);
            m.post(rm.EVENT_POST_EVENT, 0, 0, buf[0 .. rm.POST_EVENT_DATA + data.len]);
            n += 1;
        }
        return n;
    }
};
