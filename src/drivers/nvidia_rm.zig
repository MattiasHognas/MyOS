//! GSP-RM's objects as the driver asks for them: the three calls every
//! later part of the driver makes (allocate an object of a class under a
//! parent, a control call on an object, free an object) as the RPCs
//! `GSP_RM_ALLOC`, `GSP_RM_CONTROL` and `FREE` on the rings of
//! `nvidia_gsp.zig`, the handles they name, GSP-RM's statuses, and the
//! messages GSP-RM sends on its own (events, notices) handed to whoever
//! asked for them. On top: the root client, the device (`NV01_DEVICE_0`)
//! and subdevice (`NV20_SUBDEVICE_0`) under it, and event objects.
//!
//! Written from nouveau's `rm/r535/alloc.c`, `ctrl.c`, `rpc.c`,
//! `client.c`, `device.c` and `rm/r570/client.c`, with the structures as
//! NVIDIA's open-gpu-kernel-modules has them at 570.144
//! (`g_rpc-structures.h`, `cl0000.h`, `cl0080.h`, `cl2080.h`, `cl0005.h`,
//! `nvstatuscodes.h`); their sizes and offsets are checked at compile
//! time. Where 570.144 changed a structure from 535 (the root client's
//! parameters), 570.144's is the one here.
//!
//! One call at a time, each bounded in time: the command sent (split
//! into continuation records when it is larger than one ring element),
//! then messages taken until GSP-RM's answer to it, every other message
//! on the way given to its handler (`onMessage`, `newEvent`) or counted.
//! A message's bytes are GSP-RM's ring's, valid only during the handler.
//!
//! Every object allocated is kept in a table (`held`), so that freeing
//! a parent drops its children as GSP-RM does, and `freeAll` leaves
//! nothing behind when the driver ends.

const std = @import("std");
const io = @import("nvidia_io.zig");
const gsp = @import("nvidia_gsp.zig");
const regs = @import("nvidia_regs.zig");

pub const Handle = u32;

// Classes (`NV01_ROOT` and the rest: each class's number is its
// parameters' message id).

pub const NV01_ROOT: u32 = 0x0000;
pub const NV01_EVENT_KERNEL_CALLBACK_EX: u32 = 0x007e;
pub const NV01_DEVICE_0: u32 = 0x0080;
pub const NV20_SUBDEVICE_0: u32 = 0x2080;
pub const FERMI_VASPACE_A: u32 = 0x90f1;

// The RPC functions (`NV_VGPU_MSG_FUNCTION_*`) and GSP-RM's own messages
// (`NV_VGPU_MSG_EVENT_*`) this layer knows; the others are part 1's
// (`nvidia_gsp.zig`).

pub const FN_FREE: u32 = 10;
pub const FN_GSP_RM_CONTROL: u32 = 76;
pub const FN_GSP_RM_ALLOC: u32 = 103;
pub const EVENT_POST_EVENT: u32 = gsp.EVENT_POST_EVENT;
pub const EVENT_RC_TRIGGERED: u32 = 0x1004;
pub const EVENT_MMU_FAULT_QUEUED: u32 = 0x1005;

// Handles, as nouveau names them (`rm/handles.h`): a client's carries its
// number in the low 16 bits; the device and subdevice are the same
// under every client.

pub const CLIENT_BASE: Handle = 0xc1d0_0000;
pub const CLIENT_MASK: Handle = 0x0000_ffff;
pub const DEVICE_HANDLE: Handle = 0xde1d_0000;
pub const SUBDEVICE_HANDLE: Handle = 0x5d1d_0000;
/// Prefixes for the handles `newHandle` gives out: the kind of object in
/// the high half, a number in the low.
pub const HANDLE_VASPACE: Handle = 0x90f1_0000;
pub const HANDLE_EVENT: Handle = 0xe7e0_0000;
pub const HANDLE_MEMORY: Handle = 0x3e30_0000;

// GSP-RM's statuses (`NV_STATUS`, from `nvstatuscodes.h`): the ones the
// driver tells apart.

pub const NV_OK: u32 = 0x00;
pub const NV_ERR_BUFFER_TOO_SMALL: u32 = 0x02;
pub const NV_ERR_BUSY_RETRY: u32 = 0x03;
pub const NV_ERR_IN_USE: u32 = 0x17;
pub const NV_ERR_INSERT_DUPLICATE_NAME: u32 = 0x19;
pub const NV_ERR_INSUFFICIENT_RESOURCES: u32 = 0x1a;
pub const NV_ERR_INVALID_ARGUMENT: u32 = 0x1f;
pub const NV_ERR_INVALID_CLASS: u32 = 0x22;
pub const NV_ERR_INVALID_CLIENT: u32 = 0x23;
pub const NV_ERR_INVALID_LIMIT: u32 = 0x2e;
pub const NV_ERR_INVALID_OBJECT: u32 = 0x31;
pub const NV_ERR_INVALID_OBJECT_HANDLE: u32 = 0x33;
pub const NV_ERR_INVALID_OBJECT_PARENT: u32 = 0x36;
pub const NV_ERR_INVALID_OFFSET: u32 = 0x37;
pub const NV_ERR_INVALID_PARAM_STRUCT: u32 = 0x3a;
pub const NV_ERR_INVALID_STATE: u32 = 0x40;
pub const NV_ERR_NO_MEMORY: u32 = 0x51;
pub const NV_ERR_NOT_READY: u32 = 0x55;
pub const NV_ERR_NOT_SUPPORTED: u32 = 0x56;
pub const NV_ERR_OBJECT_NOT_FOUND: u32 = 0x57;
pub const NV_ERR_TIMEOUT_RETRY: u32 = 0x66;
pub const NV_ERR_GENERIC: u32 = 0xffff;

/// A status's name, for the log.
pub fn statusName(status: u32) []const u8 {
    return switch (status) {
        NV_OK => "NV_OK",
        NV_ERR_BUFFER_TOO_SMALL => "BUFFER_TOO_SMALL",
        NV_ERR_BUSY_RETRY => "BUSY_RETRY",
        NV_ERR_IN_USE => "IN_USE",
        NV_ERR_INSERT_DUPLICATE_NAME => "INSERT_DUPLICATE_NAME",
        NV_ERR_INSUFFICIENT_RESOURCES => "INSUFFICIENT_RESOURCES",
        NV_ERR_INVALID_ARGUMENT => "INVALID_ARGUMENT",
        NV_ERR_INVALID_CLASS => "INVALID_CLASS",
        NV_ERR_INVALID_CLIENT => "INVALID_CLIENT",
        NV_ERR_INVALID_LIMIT => "INVALID_LIMIT",
        NV_ERR_INVALID_OBJECT => "INVALID_OBJECT",
        NV_ERR_INVALID_OBJECT_HANDLE => "INVALID_OBJECT_HANDLE",
        NV_ERR_INVALID_OBJECT_PARENT => "INVALID_OBJECT_PARENT",
        NV_ERR_INVALID_OFFSET => "INVALID_OFFSET",
        NV_ERR_INVALID_PARAM_STRUCT => "INVALID_PARAM_STRUCT",
        NV_ERR_INVALID_STATE => "INVALID_STATE",
        NV_ERR_NO_MEMORY => "NO_MEMORY",
        NV_ERR_NOT_READY => "NOT_READY",
        NV_ERR_NOT_SUPPORTED => "NOT_SUPPORTED",
        NV_ERR_OBJECT_NOT_FOUND => "OBJECT_NOT_FOUND",
        NV_ERR_TIMEOUT_RETRY => "TIMEOUT_RETRY",
        NV_ERR_GENERIC => "GENERIC",
        else => "another error",
    };
}

pub const Error = gsp.QueueError || io.Error || error{
    /// GSP-RM said try again later (`NOT_READY`, `BUSY_RETRY`,
    /// `TIMEOUT_RETRY`); the status in `last_status`.
    RmBusy,
    /// GSP-RM had no memory for it (`NO_MEMORY`).
    RmNoMemory,
    /// GSP-RM refused the call; its status in `last_status`.
    RmRefused,
    /// The RPC itself failed (its header's result not 0).
    RpcFailed,
    /// An answer shorter than its header, or a large one broken off.
    BadReply,
    /// A handle already held, or none free.
    HandleInUse,
    /// The table of objects is full.
    NoHandles,
    /// A handle this layer does not hold.
    UnknownObject,
    /// More handlers than the tables hold.
    NoHandlerRoom,
};

/// What GSP-RM's status means for the caller.
pub fn statusError(status: u32) Error {
    return switch (status) {
        NV_ERR_NOT_READY, NV_ERR_BUSY_RETRY, NV_ERR_TIMEOUT_RETRY => error.RmBusy,
        NV_ERR_NO_MEMORY => error.RmNoMemory,
        else => error.RmRefused,
    };
}

// The structures, as `extern struct`s with C's layout.

/// `rpc_gsp_rm_alloc_v03_00`: the header before an allocation's
/// parameters, in the command and in its answer.
pub const AllocHeader = extern struct {
    h_client: Handle,
    h_parent: Handle,
    h_object: Handle,
    h_class: u32,
    status: u32 = 0,
    params_size: u32,
    flags: u32 = 0,
    reserved: [4]u8 = @splat(0),
};

/// `rpc_gsp_rm_control_v03_00`: the header before a control call's
/// parameters.
pub const ControlHeader = extern struct {
    h_client: Handle,
    h_object: Handle,
    cmd: u32,
    status: u32 = 0,
    params_size: u32,
    flags: u32 = 0,
};

/// `rpc_free_v03_00` (`NVOS00_PARAMETERS_v03_00`).
pub const FreeParams = extern struct {
    h_root: Handle,
    h_object_parent: Handle = 0,
    h_object_old: Handle,
    status: u32 = 0,
};

/// `rpc_post_event_v17_00`: an event GSP-RM posts on its own; its data
/// follows at `POST_EVENT_DATA` (the structure's flexible array begins
/// right after `notify_list`, before the padding).
pub const PostEvent = extern struct {
    h_client: Handle,
    h_event: Handle,
    notify_index: u32,
    data: u32,
    info16: u16,
    status: u32,
    event_data_size: u32,
    notify_list: u8,
};
pub const POST_EVENT_DATA: usize = 29;

/// `NV0000_ALLOC_PARAMETERS` at 570.144 (`pOsPidInfo` new since 535).
pub const RootParams = extern struct {
    h_client: Handle,
    process_id: u32 = 0xffff_ffff,
    process_name: [100]u8 = @splat(0),
    os_pid_info: u64 align(8) = 0,
};

/// `NV0080_ALLOC_PARAMETERS`.
pub const DeviceParams = extern struct {
    device_id: u32 = 0,
    h_client_share: Handle,
    h_target_client: Handle = 0,
    h_target_device: Handle = 0,
    flags: u32 = 0,
    va_space_size: u64 align(8) = 0,
    va_start_internal: u64 = 0,
    va_limit_internal: u64 = 0,
    va_mode: u32 = 0,
};

/// `NV2080_ALLOC_PARAMETERS`.
pub const SubdeviceParams = extern struct {
    sub_device_id: u32 = 0,
};

/// `NV0005_ALLOC_PARAMETERS`: an event object, whose notifications come
/// back as `POST_EVENT` messages.
pub const EventParams = extern struct {
    h_parent_client: Handle,
    h_src_resource: Handle = 0,
    h_class: u32 = NV01_EVENT_KERNEL_CALLBACK_EX,
    notify_index: u32,
    data: u64 align(8) = 0,
};
/// What `notify_index` carries besides the event's number: posted to RM's
/// own client (`NV01_EVENT_CLIENT_RM`).
pub const NV01_EVENT_CLIENT_RM: u32 = 0x0400_0000;

/// `NV2080_CTRL_CMD_EVENT_SET_NOTIFICATION` and its parameters: an
/// event's notifications on (repeated) or off.
pub const NV2080_CTRL_CMD_EVENT_SET_NOTIFICATION: u32 = 0x2080_0301;
pub const SetNotificationParams = extern struct {
    event: u32,
    action: u32,
    notify_state: u8 = 0,
    info32: u32 = 0,
    info16: u16 = 0,
};
pub const NOTIFICATION_ACTION_DISABLE: u32 = 0;
pub const NOTIFICATION_ACTION_SINGLE: u32 = 1;
pub const NOTIFICATION_ACTION_REPEAT: u32 = 2;

comptime {
    std.debug.assert(@sizeOf(AllocHeader) == 32);
    std.debug.assert(@sizeOf(ControlHeader) == 24);
    std.debug.assert(@sizeOf(FreeParams) == 16);
    std.debug.assert(@offsetOf(PostEvent, "status") == 20);
    std.debug.assert(@offsetOf(PostEvent, "notify_list") == 28);
    std.debug.assert(@sizeOf(RootParams) == 120);
    std.debug.assert(@offsetOf(RootParams, "os_pid_info") == 112);
    std.debug.assert(@sizeOf(DeviceParams) == 56);
    std.debug.assert(@offsetOf(DeviceParams, "va_space_size") == 24);
    std.debug.assert(@offsetOf(DeviceParams, "va_mode") == 48);
    std.debug.assert(@sizeOf(SubdeviceParams) == 4);
    std.debug.assert(@sizeOf(EventParams) == 24);
    std.debug.assert(@sizeOf(SetNotificationParams) == 20);
    std.debug.assert(@offsetOf(SetNotificationParams, "info16") == 16);
}

/// How much of each call's header GSP-RM's answer carries back as it was
/// sent (the answer is the command's own message with the status and the
/// parameters filled in): an allocation's client, parent, object and
/// class; a control's client, object and command; a free's root, parent
/// and object.
pub const ALLOC_ECHO: usize = @offsetOf(AllocHeader, "status");
pub const CONTROL_ECHO: usize = @offsetOf(ControlHeader, "status");
pub const FREE_ECHO: usize = @offsetOf(FreeParams, "status");

/// The control call's class: its command's high 16 bits (`0x2080xxxx` on
/// a subdevice, `0x0080xxxx` on a device, `0x90f1xxxx` on an address
/// space).
pub fn controlClass(cmd: u32) u32 {
    return cmd >> 16;
}

// Limits, each well above what the driver uses.

/// Objects held at once, across all clients.
pub const MAX_OBJECTS = 1024;
/// Handlers of GSP-RM's own messages, by function.
pub const MAX_HANDLERS = 16;
/// Handlers of event objects' notifications.
pub const MAX_EVENTS = 64;
/// The bytes of one call, its header included: four ring elements' worth.
pub const RPC_BUF: usize = 4 * gsp.MAX_ELEMENT;
/// A call answered within this, as part 1's messages.
pub const CALL_TIMEOUT_US: u64 = 5_000_000;

pub const Object = struct {
    client: Handle = 0,
    parent: Handle = 0,
    handle: Handle = 0,
    class: u32 = 0,
    used: bool = false,
};

/// A handler of one kind of GSP-RM's own messages: its payload, valid
/// during the call only.
pub const Handler = struct {
    function: u32,
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, function: u32, payload: []const u8) void,
};

/// A handler of an event object's notifications.
pub const EventHandler = struct {
    client: Handle,
    event: Handle,
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, ev: *const PostEvent, data: []const u8) void,
};

/// A device and its subdevice, under one client.
pub const Device = struct {
    client: Handle,
    device: Handle,
    subdevice: Handle,
};

pub const Stats = struct {
    /// Calls answered.
    calls: u32 = 0,
    /// Messages of GSP-RM's own taken while waiting or polling.
    messages: u32 = 0,
    /// Of them, handed to no handler.
    unhandled: u32 = 0,
    /// Events posted to an event object of ours.
    events: u32 = 0,
    /// Late answers to calls given up on, dropped.
    stale: u32 = 0,
};

pub fn Rm(comptime Bus: type) type {
    return struct {
        const Self = @This();
        pub const IoT = io.Io(Bus);

        x: *IoT,
        q: *gsp.Queues,
        /// One call's bytes, sent and answered (`RPC_BUF`).
        buf: []u8,
        objects: [MAX_OBJECTS]Object = @splat(.{}),
        handlers: [MAX_HANDLERS]?Handler = @splat(null),
        events: [MAX_EVENTS]?EventHandler = @splat(null),
        next_handle: u32 = 1,
        /// The last status GSP-RM refused a call with.
        last_status: u32 = 0,
        timeout_us: u64 = CALL_TIMEOUT_US,
        stats: Stats = .{},

        pub fn init(x: *IoT, q: *gsp.Queues, buf: []u8) Self {
            std.debug.assert(buf.len >= gsp.MAX_ELEMENT);
            return .{ .x = x, .q = q, .buf = buf };
        }

        // The calls.

        /// An object of `class` under `parent`, named `handle`, with
        /// `params` (GSP-RM's answer copied back into them). For the
        /// root client, `parent` and `handle` are the client.
        pub fn alloc(rm: *Self, client: Handle, parent: Handle, handle: Handle, class: u32, params: []u8) Error!void {
            if (rm.find(client, handle) != null) return error.HandleInUse;
            if (class != NV01_ROOT and rm.find(client, parent) == null) return error.UnknownObject;
            const slot = rm.freeSlot() orelse return error.NoHandles;
            const hdr: AllocHeader = .{
                .h_client = client,
                .h_parent = parent,
                .h_object = handle,
                .h_class = class,
                .params_size = @intCast(params.len),
            };
            const reply = try rm.transact(FN_GSP_RM_ALLOC, class, handle, std.mem.asBytes(&hdr), params, @offsetOf(AllocHeader, "params_size"), ALLOC_ECHO);
            const got = std.mem.bytesToValue(AllocHeader, reply[0..@sizeOf(AllocHeader)]);
            if (got.status != NV_OK) {
                rm.last_status = got.status;
                rm.x.last.rpc_status = got.status;
                rm.x.rpcRefused(got.status);
                return statusError(got.status);
            }
            copyBack(params, reply[@sizeOf(AllocHeader)..]);
            rm.objects[slot] = .{
                .client = client,
                .parent = if (class == NV01_ROOT) 0 else parent,
                .handle = handle,
                .class = class,
                .used = true,
            };
        }

        /// A control call `cmd` on `object` with `params`, GSP-RM's answer
        /// copied back into them.
        pub fn control(rm: *Self, client: Handle, object: Handle, cmd: u32, params: []u8) Error!void {
            const hdr: ControlHeader = .{
                .h_client = client,
                .h_object = object,
                .cmd = cmd,
                .params_size = @intCast(params.len),
            };
            const reply = try rm.transact(FN_GSP_RM_CONTROL, cmd, object, std.mem.asBytes(&hdr), params, @offsetOf(ControlHeader, "params_size"), CONTROL_ECHO);
            const got = std.mem.bytesToValue(ControlHeader, reply[0..@sizeOf(ControlHeader)]);
            if (got.status != NV_OK) {
                rm.last_status = got.status;
                rm.x.last.rpc_status = got.status;
                rm.x.rpcRefused(got.status);
                return statusError(got.status);
            }
            copyBack(params, reply[@sizeOf(ControlHeader)..]);
        }

        /// A control call whose answer is copied back whatever its
        /// status: what GSP-RM says beside a failure (a time to wait
        /// before trying again).
        pub fn controlOutT(rm: *Self, client: Handle, object: Handle, cmd: u32, params: anytype) Error!void {
            gsp.scrub(params);
            const bytes = std.mem.asBytes(params);
            const hdr: ControlHeader = .{
                .h_client = client,
                .h_object = object,
                .cmd = cmd,
                .params_size = @intCast(bytes.len),
            };
            const reply = try rm.transact(FN_GSP_RM_CONTROL, cmd, object, std.mem.asBytes(&hdr), bytes, @offsetOf(ControlHeader, "params_size"), CONTROL_ECHO);
            const got = std.mem.bytesToValue(ControlHeader, reply[0..@sizeOf(ControlHeader)]);
            copyBack(bytes, reply[@sizeOf(ControlHeader)..]);
            if (got.status != NV_OK) {
                rm.last_status = got.status;
                rm.x.last.rpc_status = got.status;
                rm.x.rpcRefused(got.status);
                return statusError(got.status);
            }
        }

        /// A control call with a parameter structure, in and out; what
        /// lies between its fields is sent as 0 (`gsp.scrub`).
        pub fn controlT(rm: *Self, client: Handle, object: Handle, cmd: u32, params: anytype) Error!void {
            gsp.scrub(params);
            return rm.control(client, object, cmd, std.mem.asBytes(params));
        }

        /// An allocation with a parameter structure.
        pub fn allocT(rm: *Self, client: Handle, parent: Handle, handle: Handle, class: u32, params: anytype) Error!void {
            gsp.scrub(params);
            return rm.alloc(client, parent, handle, class, std.mem.asBytes(params));
        }

        /// `handle` freed, and what this layer holds under it; the client
        /// itself frees all of the client's.
        pub fn free(rm: *Self, client: Handle, handle: Handle) Error!void {
            if (rm.find(client, handle) == null) return error.UnknownObject;
            const p: FreeParams = .{ .h_root = client, .h_object_old = handle };
            const reply = try rm.transact(FN_FREE, 0, handle, std.mem.asBytes(&p), &.{}, null, FREE_ECHO);
            if (reply.len >= @sizeOf(FreeParams)) {
                const got = std.mem.bytesToValue(FreeParams, reply[0..@sizeOf(FreeParams)]);
                if (got.status != NV_OK) {
                    rm.last_status = got.status;
                    rm.x.rpcRefused(got.status);
                    // GSP-RM no longer has it: it is not held here either.
                    if (got.status == NV_ERR_INVALID_OBJECT_HANDLE or got.status == NV_ERR_INVALID_CLIENT) rm.drop(client, handle);
                    return statusError(got.status);
                }
            }
            rm.drop(client, handle);
        }

        /// GSP-RM's messages waiting, each handed on: how many (at most a
        /// ring's worth a call).
        pub fn poll(rm: *Self) Error!u32 {
            var n: u32 = 0;
            // No more than a ring's worth a call: a GSP-RM that posts as
            // fast as they are read does not keep the caller here.
            while (n < gsp.QUEUE_ENTRIES) {
                const msg = (try rm.q.pop()) orelse break;
                rm.dispatch(msg);
                n += 1;
            }
            return n;
        }

        // The objects most callers want.

        /// A root client of the driver's own, under a free client number.
        pub fn newClient(rm: *Self) Error!Handle {
            var id: u32 = 0;
            while (id <= CLIENT_MASK) : (id += 1) {
                const h = CLIENT_BASE | id;
                if (rm.find(h, h) == null) {
                    var p: RootParams = .{ .h_client = h };
                    try rm.allocT(h, h, h, NV01_ROOT, &p);
                    return h;
                }
            }
            return error.NoHandles;
        }

        /// The device and its subdevice under `client` (nouveau's
        /// `r535_gsp_device_ctor`); neither held if either fails.
        pub fn newDevice(rm: *Self, client: Handle) Error!Device {
            var dp: DeviceParams = .{ .h_client_share = client };
            try rm.allocT(client, client, DEVICE_HANDLE, NV01_DEVICE_0, &dp);
            var sp: SubdeviceParams = .{};
            rm.allocT(client, DEVICE_HANDLE, SUBDEVICE_HANDLE, NV20_SUBDEVICE_0, &sp) catch |e| {
                rm.free(client, DEVICE_HANDLE) catch {};
                return e;
            };
            return .{ .client = client, .device = DEVICE_HANDLE, .subdevice = SUBDEVICE_HANDLE };
        }

        /// The subdevice, then the device.
        pub fn freeDevice(rm: *Self, dev: Device) Error!void {
            var first: ?Error = null;
            rm.free(dev.client, dev.subdevice) catch |e| {
                first = e;
            };
            rm.free(dev.client, dev.device) catch |e| {
                if (first == null) first = e;
            };
            if (first) |e| return e;
        }

        /// An event object `handle` under the subdevice for event `id`,
        /// its notifications on and handed to `handler` (nouveau's
        /// `r535_gsp_device_event_ctor`).
        pub fn newEvent(rm: *Self, dev: Device, handle: Handle, id: u32, ctx: *anyopaque, call: *const fn (*anyopaque, *const PostEvent, []const u8) void) Error!void {
            const slot = for (&rm.events, 0..) |*e, i| {
                if (e.* == null) break i;
            } else return error.NoHandlerRoom;
            var ep: EventParams = .{ .h_parent_client = dev.client, .notify_index = NV01_EVENT_CLIENT_RM | id };
            try rm.allocT(dev.client, dev.subdevice, handle, NV01_EVENT_KERNEL_CALLBACK_EX, &ep);
            var sn: SetNotificationParams = .{ .event = id, .action = NOTIFICATION_ACTION_REPEAT };
            rm.controlT(dev.client, dev.subdevice, NV2080_CTRL_CMD_EVENT_SET_NOTIFICATION, &sn) catch |e| {
                rm.free(dev.client, handle) catch {};
                return e;
            };
            rm.events[slot] = .{ .client = dev.client, .event = handle, .ctx = ctx, .call = call };
        }

        /// A handler for GSP-RM's own messages of `function`.
        pub fn onMessage(rm: *Self, function: u32, ctx: *anyopaque, call: *const fn (*anyopaque, u32, []const u8) void) Error!void {
            for (&rm.handlers) |*h| {
                if (h.* == null) {
                    h.* = .{ .function = function, .ctx = ctx, .call = call };
                    return;
                }
            }
            return error.NoHandlerRoom;
        }

        /// A handle under `client` of the kind `prefix` names that it does
        /// not hold.
        pub fn newHandle(rm: *Self, client: Handle, prefix: Handle) Error!Handle {
            var tries: u32 = 0;
            while (tries <= 0xffff) : (tries += 1) {
                const h = (prefix & 0xffff_0000) | (rm.next_handle & 0xffff);
                rm.next_handle +%= 1;
                if (rm.find(client, h) == null) return h;
            }
            return error.NoHandles;
        }

        /// Every client freed (and with them every object): for the
        /// driver's end. The first failure returned after the rest were
        /// tried; the table is empty either way.
        pub fn freeAll(rm: *Self) Error!void {
            var first: ?Error = null;
            for (&rm.objects) |*o| {
                if (o.used and o.class == NV01_ROOT) {
                    const c = o.handle;
                    rm.free(c, c) catch |e| {
                        if (first == null) first = e;
                        rm.drop(c, c);
                    };
                }
            }
            if (first) |e| return e;
        }

        /// The objects held.
        pub fn held(rm: *const Self) u32 {
            var n: u32 = 0;
            for (rm.objects) |o| n += @intFromBool(o.used);
            return n;
        }

        /// The class of a held object.
        pub fn classOf(rm: *const Self, client: Handle, handle: Handle) ?u32 {
            const i = rm.find(client, handle) orelse return null;
            return rm.objects[i].class;
        }

        // Inside.

        fn find(rm: *const Self, client: Handle, handle: Handle) ?usize {
            for (rm.objects, 0..) |o, i| {
                if (o.used and o.client == client and o.handle == handle) return i;
            }
            return null;
        }

        fn freeSlot(rm: *const Self) ?usize {
            for (rm.objects, 0..) |o, i| if (!o.used) return i;
            return null;
        }

        /// `handle` and everything under it out of the table, with their
        /// event handlers.
        fn drop(rm: *Self, client: Handle, handle: Handle) void {
            const i = rm.find(client, handle) orelse return;
            rm.dropAt(i);
            var changed = true;
            while (changed) {
                changed = false;
                for (&rm.objects, 0..) |*o, j| {
                    if (!o.used or o.client != client or o.class == NV01_ROOT) continue;
                    if (o.parent == handle and handle == client) {
                        rm.dropAt(j);
                        changed = true;
                    } else if (rm.find(client, o.parent) == null) {
                        rm.dropAt(j);
                        changed = true;
                    }
                }
            }
        }

        fn dropAt(rm: *Self, i: usize) void {
            const o = rm.objects[i];
            for (&rm.events) |*e| {
                if (e.*) |ev| if (ev.client == o.client and (ev.event == o.handle or o.class == NV01_ROOT)) {
                    e.* = null;
                };
            }
            rm.objects[i] = .{};
        }

        /// A message of GSP-RM's own, handed to its handler.
        fn dispatch(rm: *Self, msg: gsp.Message) void {
            rm.stats.messages += 1;
            rm.x.messageTaken(msg.function, msg.payload);
            if (msg.function == EVENT_POST_EVENT and msg.payload.len >= POST_EVENT_DATA) {
                var ev: PostEvent = undefined;
                @memcpy(std.mem.asBytes(&ev)[0..POST_EVENT_DATA], msg.payload[0..POST_EVENT_DATA]);
                const data_len = @min(ev.event_data_size, msg.payload.len - POST_EVENT_DATA);
                for (rm.events) |e| {
                    if (e) |h| if (h.client == ev.h_client and h.event == ev.h_event) {
                        rm.stats.events += 1;
                        h.call(h.ctx, &ev, msg.payload[POST_EVENT_DATA..][0..data_len]);
                        return;
                    };
                }
            }
            for (rm.handlers) |h| {
                if (h) |x| if (x.function == msg.function) {
                    x.call(x.ctx, msg.function, msg.payload);
                    return;
                };
            }
            rm.stats.unhandled += 1;
        }

        /// A command into the ring, waiting (bounded) while it is full and
        /// taking GSP-RM's messages meanwhile; the doorbell rung.
        fn push(rm: *Self, function: u32, payload: []const u8, end: u64) Error!void {
            while (true) {
                if (rm.q.push(function, payload, false)) |_| break else |e| switch (e) {
                    error.QueueFull => {
                        _ = try rm.poll();
                        if (rm.x.nowUs() >= end) return error.Timeout;
                        rm.x.delayUs(100);
                    },
                    else => return e,
                }
            }
            rm.x.w32(regs.GSP_QUEUE_HEAD, 0);
            if (rm.x.refused != 0) return error.WriteGuard;
        }

        /// One call: `head` and `params` sent as `function` (continuation
        /// records after the first element when they do not fit one), then
        /// GSP-RM's answer to it taken whole into `buf`. `size_at`: where
        /// in the answer's header its parameters' size is, which tells how
        /// many continuation records follow; null for a fixed answer.
        /// `echo`: how many of the header's first bytes (the handles, the
        /// class or command) the answer carries back unchanged. A message
        /// of the same function that names others is the late answer to
        /// a call given up on before: dropped (`stats.stale`), as are its
        /// continuation records. The time limit is looked at after every
        /// message, so that GSP-RM's own messages do not stretch it.
        fn transact(rm: *Self, function: u32, what: u32, object: u32, head: []const u8, params: []const u8, size_at: ?usize, echo: usize) Error![]u8 {
            const len = head.len + params.len;
            if (len > rm.buf.len) return error.TooLarge;
            @memcpy(rm.buf[0..head.len], head);
            @memcpy(rm.buf[head.len..len], params);
            const end = rm.x.nowUs() + rm.timeout_us;
            rm.x.rpcSent(function, what, object, len);
            var at: usize = 0;
            var first = true;
            while (first or at < len) {
                const n = @min(len - at, gsp.MAX_PAYLOAD);
                try rm.push(if (first) function else gsp.FN_CONTINUATION_RECORD, rm.buf[at..][0..n], end);
                at += n;
                first = false;
            }
            // The answer's first element.
            var got: usize = 0;
            while (true) {
                const popped = try rm.q.pop();
                if (popped) |msg| blk: {
                    if (msg.function == function) {
                        if (msg.payload.len >= echo and !std.mem.eql(u8, msg.payload[0..echo], head[0..echo])) {
                            rm.stats.stale += 1;
                            rm.x.messageTaken(msg.function, msg.payload);
                            break :blk;
                        }
                        if (msg.result != 0) {
                            rm.last_status = msg.result;
                            rm.x.rpcAnswered(msg.result, msg.payload.len);
                            return error.RpcFailed;
                        }
                        if (msg.payload.len < head.len) return error.BadReply;
                        got = @min(msg.payload.len, rm.buf.len);
                        @memcpy(rm.buf[0..got], msg.payload[0..got]);
                        break;
                    }
                    rm.dispatch(msg);
                }
                if (rm.x.nowUs() >= end) return error.Timeout;
                if (popped == null) rm.x.delayUs(100);
            }
            // The rest of a large answer, in continuation records that
            // follow at once.
            const want: usize = if (size_at) |off|
                head.len + std.mem.readInt(u32, rm.buf[off..][0..4], .little)
            else
                got;
            if (want > rm.buf.len) return error.TooLarge;
            while (got < want) {
                const msg = (try rm.q.pop()) orelse {
                    if (rm.x.nowUs() >= end) return error.Timeout;
                    rm.x.delayUs(100);
                    continue;
                };
                if (msg.function != gsp.FN_CONTINUATION_RECORD) return error.BadReply;
                const n = @min(msg.payload.len, want - got);
                @memcpy(rm.buf[got..][0..n], msg.payload[0..n]);
                got += n;
            }
            rm.stats.calls += 1;
            rm.x.rpcAnswered(0, got);
            return rm.buf[0..@max(got, head.len)];
        }

        fn copyBack(params: []u8, reply: []const u8) void {
            const n = @min(params.len, reply.len);
            @memcpy(params[0..n], reply[0..n]);
        }
    };
}
