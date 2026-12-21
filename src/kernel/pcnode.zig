//! A device node whose driver is a process: the kernel's side of
//! `/dev/<name>`, whose `open`s and `ioctl`s are forwarded to the driver
//! of the device that made it (what the requests are, and the calls, are
//! `drivers/pcidev_uapi.zig`, "A device node whose driver is the
//! process"). Linux's CUSE does the same for a character device served
//! by a program.
//!
//! **The node.** Made at the first attach (`NODE_ATTACH`) of a driver of
//! its device, in `/dev`, root's 0600, of major `uapi.NODE_MAJOR` and
//! the device's slot's number as its minor; the kernel's from then on,
//! the next driver attaching to the same node by the same name. Opened
//! by its permission bits, as any node: a program needs no right of the
//! device's own to use it.
//!
//! **A call.** Made on the caller's thread: a slot of the shared memory
//! taken (waited for while all `uapi.NODE_SLOTS` are out), the argument
//! copied from the caller into its data, its tag put in the submission
//! ring and the driver told, the answer waited for. An answer that asks
//! for more of the caller's memory (`NODE_RETRY`) has it copied in after
//! the argument and the request sent again; the last (`NODE_DONE`) has
//! the argument and the ranges it names copied out to the caller. Every
//! copy is the caller's thread's in its own address space; the driver
//! never reaches the caller's memory. What the driver wrote is read once
//! into the kernel's own memory and checked (`uapi.nodeLayout`,
//! `uapi.nodeResult`) before it is used. The memory a call copies into is
//! held by the call (`memfd.retain`): a driver that ends meanwhile frees
//! nothing under it.
//!
//! **A driver that ends** (`detach`, from `pcidev.stop`): the requests it
//! had end with `ENODEV`, and so does every later call on a file opened
//! before, whose generation is no longer the node's. An `open` waits up
//! to `WAIT_NS` for a driver; a driver that holds a request more than
//! `HOLD_NS` is killed, and started again by whoever started it.

const std = @import("std");

const abi = @import("abi");
const E = abi.E;
const uapi = @import("../drivers/pcidev_uapi.zig");
const heap = @import("heap.zig");
const memfd = @import("memfd.zig");
const pmm = @import("pmm.zig");
const uaccess = @import("uaccess.zig");
const user_range = @import("user_range.zig");
const pcidev = @import("pcidev.zig");
const process = @import("process.zig");
const thread = @import("thread.zig");
const timer = @import("timer.zig");
const clock = @import("clock.zig");
const cred = @import("cred.zig");
const devtmpfs = @import("fs/devtmpfs.zig");
const WaitQueue = @import("sync/wait_queue.zig").WaitQueue;
const served = @import("drm/served.zig");

const log = std.log.scoped(.pcnode);

fn err(e: E) u64 {
    return abi.err(e);
}

const SLOTS = uapi.NODE_SLOTS;
const SHARED_PAGES: usize = @intCast(uapi.NODE_SIZE / 4096);
const SLOT_PAGES: usize = @intCast(uapi.NODE_SLOT_SIZE / 4096);

/// How long an `open` waits for a driver, and how long a driver may hold
/// a request, by default.
pub const WAIT_NS: u64 = 5 * std.time.ns_per_s;
pub const HOLD_NS: u64 = 10 * std.time.ns_per_s;

/// A request's slot, as the kernel keeps it (under the device's slot's
/// lock).
const Req = struct {
    state: enum(u8) { free, held, sent, answered } = .free,
    /// Raised at each send: an answer's tag names one send only.
    generation: u16 = 0,
    /// Its caller gave up on it: freed when it is answered, or the driver
    /// ends.
    abandoned: bool = false,
    /// Ended by the driver's end, not by an answer.
    no_device: bool = false,
};

/// What the kernel's side did, counted (tests).
pub const Stats = struct {
    attaches: u64 = 0,
    refused: u64 = 0,
    opens: u64 = 0,
    calls: u64 = 0,
    retries: u64 = 0,
    releases: u64 = 0,
    /// Calls ended by the driver's end, or with no driver.
    no_device: u64 = 0,
    /// Answers that could not be (a tag of no request out, a layout
    /// past the data, a result no call returns).
    bad: u64 = 0,
    kicks: u64 = 0,
    /// Drivers killed for a request they held too long.
    kills: u64 = 0,
};

/// A device's node.
pub const Node = struct {
    slot: *pcidev.Slot,
    minor: u32,
    name: [32]u8 = @splat(0),
    name_len: usize = 0,
    /// Under the slot's lock from here on: the driver, the attach's
    /// number (a file opened under another is the node's no more), its
    /// process, the memory the two share.
    claim: ?*pcidev.Claim = null,
    generation: u32 = 0,
    pid: u64 = 0,
    mem: ?*memfd.Object = null,
    shared: [SHARED_PAGES]u64 = undefined,
    sq_head: u32 = 0,
    cq_tail: u32 = 0,
    rel_head: u32 = 0,
    reqs: [SLOTS]Req = @splat(.{}),
    /// For each slot, the points the last answer to its request named to
    /// wait for, with their statuses: the holder's, as the slot is.
    waits: [SLOTS]Waits = @splat(.{}),
    next_file: u64 = 1,
    /// Threads waiting for an answer, a free slot or a driver.
    waiters: WaitQueue = .{},
    /// How long a driver may hold a request (tests make it shorter).
    hold_ns: u64 = HOLD_NS,
    stats: Stats = .{},
    /// For a DRM node (`drm/served.zig`): its DRM device, the kernel's
    /// from the first attach on, as the node is.
    drm: ?*served.Dev = null,
};

/// An open file of a node.
pub const File = struct {
    node: *Node,
    /// Its number, as the driver is told it.
    id: u64,
    /// The attach it was opened under.
    generation: u32,
};

/// The nodes made, by minor (the device's slot's number).
var nodes: [8]?*Node = @splat(null);

/// The node of minor `minor`, if one was made.
pub fn byMinor(minor: u32) ?*Node {
    if (minor >= nodes.len) return null;
    return @atomicLoad(?*Node, &nodes[minor], .acquire);
}

/// Each node made, for `/dev`'s first fill.
pub fn each(f: *const fn (name: []const u8, minor: u32) void) void {
    for (&nodes) |*n| if (@atomicLoad(?*Node, n, .acquire)) |one| f(one.name[0..one.name_len], one.minor);
}

fn count(field: *u64) void {
    _ = @atomicRmw(u64, field, .Add, 1, .monotonic);
}

fn header(n: *Node) *uapi.NodeHeader {
    return @ptrCast(@alignCast(pmm.physToVirt(n.shared[0])));
}

fn ticksUntil(until: u64) u64 {
    const now = clock.nanos();
    return @max(1, (until -| now) * timer.HZ / std.time.ns_per_s);
}

// The driver's calls (`pcidev.ioctl`).

/// `NODE_ATTACH`: the claim becomes the driver of its device's node,
/// made now if this is the first.
pub fn attach(claim: *pcidev.Claim, arg: u64) u64 {
    var req: uapi.NodeAttach = undefined;
    uaccess.copyFromUser(std.mem.asBytes(&req), arg) catch return err(.FAULT);
    const name = uapi.nodeName(&req) orelse return err(.INVAL);
    const minor = pcidev.indexOf(claim.slot);
    if (minor >= nodes.len) return err(.NODEV);
    _ = attachAs(claim, name, .plain, minor) catch |e| return err(attachErrno(e));
    req.size = uapi.NODE_SIZE;
    req.offset = uapi.NODE_OFFSET;
    uaccess.copyToUser(arg, std.mem.asBytes(&req)) catch return err(.FAULT);
    return 0;
}

pub const Kind = enum { plain, drm };

pub const AttachError = error{ OutOfMemory, Busy, Invalid };

/// The error number of an `attachAs` that failed.
pub fn attachErrno(e: AttachError) E {
    return switch (e) {
        error.OutOfMemory => .NOMEM,
        error.Busy => .BUSY,
        error.Invalid => .INVAL,
    };
}

/// The claim made the driver of its device's node of `kind` named `name`
/// (the node made now, of minor `minor`, if this is the first): the
/// memory the two share made, the node's attach counted. `INVAL` for a
/// name that is not the node's, `BUSY` if the claim or the node has a
/// driver already. A plain node is put in `/dev` when it is made; a DRM
/// node is its DRM device's to show (`drm/served.zig`).
pub fn attachAs(claim: *pcidev.Claim, name: []const u8, kind: Kind, minor: u32) AttachError!*Node {
    const s = claim.slot;
    const place = if (kind == .plain) &s.node else &s.drm_node;
    // Made before the lock (the heap is not used under it), dropped if
    // the node was there.
    var fresh: ?*Node = null;
    if (place.* == null) {
        const one = heap.allocator.create(Node) catch return error.OutOfMemory;
        one.* = .{ .slot = s, .minor = minor };
        @memcpy(one.name[0..name.len], name);
        one.name_len = name.len;
        fresh = one;
    }
    const mem = memfd.createAnonymous(uapi.NODE_SIZE) catch {
        if (fresh) |one| heap.allocator.destroy(one);
        return error.OutOfMemory;
    };
    const pages = heap.allocator.alloc(u64, SHARED_PAGES) catch {
        memfd.release(mem);
        if (fresh) |one| heap.allocator.destroy(one);
        return error.OutOfMemory;
    };
    defer heap.allocator.free(pages);
    if (!memfd.makeAll(mem, pages)) {
        memfd.release(mem);
        if (fresh) |one| heap.allocator.destroy(one);
        return error.OutOfMemory;
    }
    var made = false;
    const failed: ?E = blk: {
        const held = s.lock.acquire();
        defer s.lock.release(held);
        if (place.* == null) {
            place.* = fresh;
            made = true;
        }
        const n = place.*.?;
        if (!std.mem.eql(u8, n.name[0..n.name_len], name)) break :blk .INVAL;
        if (claim.node_mem != null or n.claim != null) break :blk .BUSY;
        claim.node_mem = mem;
        claim.served = n;
        memfd.retain(mem); // the node's own hold, given up at the driver's end
        n.mem = mem;
        @memcpy(&n.shared, pages);
        n.sq_head = 0;
        n.cq_tail = 0;
        n.rel_head = 0;
        n.generation += 1;
        n.pid = if (thread.current().process) |p| p.pid else 0;
        n.claim = claim;
        n.stats.attaches += 1;
        break :blk null;
    };
    if (!made) if (fresh) |one| heap.allocator.destroy(one);
    const n = place.*.?;
    if (made and kind == .plain) {
        @atomicStore(?*Node, &nodes[minor], n, .release);
        devtmpfs.servedAdded(n.name[0..n.name_len], minor);
        log.info("/dev/{s}: a node of {s}, served by its driver", .{ name, s.nodeName() });
    }
    if (failed) |e| {
        memfd.release(mem);
        count(&n.stats.refused);
        if (e == .INVAL) log.warn("{s}: a driver named its node {s}, not the node it has: refused", .{ s.nodeName(), name });
        return if (e == .INVAL) error.Invalid else error.Busy;
    }
    if (!made and kind == .plain) log.info("/dev/{s}: driver attached again", .{name});
    {
        // Anyone waiting for a driver.
        const held = s.lock.acquire();
        defer s.lock.release(held);
        _ = n.waiters.wakeAll();
    }
    return n;
}

/// `NODE_KICK`: every answer the driver put in taken in, each tag checked
/// (`EINVAL` if one named no request it has, or its counter cannot be),
/// each caller woken.
pub fn kick(claim: *pcidev.Claim) u64 {
    const s = claim.slot;
    var refused = false;
    {
        const held = s.lock.acquire();
        defer s.lock.release(held);
        const n = claim.served orelse return err(.NODEV);
        if (n.claim != claim) return err(.INVAL);
        n.stats.kicks += 1;
        const h = header(n);
        const head = @atomicLoad(u32, &h.cq_head, .acquire);
        var filled = head -% n.cq_tail;
        if (filled > SLOTS) {
            refused = true;
            filled = 0;
        }
        while (filled != 0) : (filled -= 1) {
            const tag = @atomicLoad(u32, &h.cq[n.cq_tail % SLOTS], .monotonic);
            n.cq_tail +%= 1;
            const i: u32 = tag & 0xFFFF;
            if (i >= SLOTS or n.reqs[i].state != .sent or n.reqs[i].generation != @as(u16, @truncate(tag >> 16))) {
                refused = true;
                continue;
            }
            const r = &n.reqs[i];
            if (r.abandoned) {
                r.* = .{ .generation = r.generation };
            } else r.state = .answered;
        }
        @atomicStore(u32, &h.cq_tail, n.cq_tail, .release);
        _ = n.waiters.wakeAll();
        if (refused) n.stats.bad += 1;
    }
    return if (refused) err(.INVAL) else 0;
}

/// The claim is let go of (`pcidev.stop`): no driver from here on; the
/// requests it had end with `ENODEV`.
pub fn detach(claim: *pcidev.Claim) void {
    const s = claim.slot;
    const n = claim.served orelse return;
    const mem = blk: {
        const held = s.lock.acquire();
        defer s.lock.release(held);
        if (n.claim != claim) return;
        n.claim = null;
        for (&n.reqs) |*r| switch (r.state) {
            .sent => if (r.abandoned) {
                r.* = .{ .generation = r.generation };
            } else {
                r.state = .answered;
                r.no_device = true;
            },
            else => {},
        };
        _ = n.waiters.wakeAll();
        const m = n.mem;
        n.mem = null;
        break :blk m;
    };
    if (mem) |m| memfd.release(m);
    if (n.drm) |d| {
        // Its buffers freed; their memory stays its holders'.
        served.detach(d);
        log.warn("{s}: the driver of its DRM node ended: its calls ended, the node waits for the next", .{s.nodeName()});
    } else log.warn("/dev/{s}: its driver ended: its calls ended, the node waits for the next", .{n.name[0..n.name_len]});
}

// The node's calls, on the caller's thread.

/// A slot taken for a call, and what its copies need: the memory held,
/// the slot's pages.
const Taken = struct {
    n: *Node,
    i: u32,
    mem: *memfd.Object,
    pages: [SLOT_PAGES]u64,

    fn req(t: *const Taken) *uapi.NodeRequest {
        return @ptrCast(@alignCast(pmm.physToVirt(t.pages[0])));
    }

    /// Bytes of the data at `off` as the kernel sees them, a piece of one
    /// page at a time: `f(piece, at)` for each, `at` from 0.
    fn eachPiece(t: *const Taken, off: u64, len: u64, ctx: anytype, comptime f: anytype) bool {
        var done: u64 = 0;
        while (done < len) {
            const pos = uapi.NODE_HEADER + off + done;
            const page = pos / 4096;
            const in_page = pos % 4096;
            const piece = @min(len - done, 4096 - in_page);
            const bytes = pmm.physToVirt(t.pages[@intCast(page)])[@intCast(in_page)..][0..@intCast(piece)];
            if (!f(ctx, bytes, done)) return false;
            done += piece;
        }
        return true;
    }

    /// `len` bytes of the caller's at `address` into the data at `off`.
    fn fromCaller(t: *const Taken, off: u64, address: u64, len: u64) bool {
        if (len == 0) return true;
        if (!user_range.valid(address, len)) return false;
        return t.eachPiece(off, len, address, struct {
            fn f(a: u64, bytes: []u8, at: u64) bool {
                uaccess.copyFromUser(bytes, a + at) catch return false;
                return true;
            }
        }.f);
    }

    /// `len` bytes of the data at `off` to the caller's at `address`.
    fn toCaller(t: *const Taken, off: u64, address: u64, len: u64) bool {
        if (len == 0) return true;
        if (!user_range.valid(address, len)) return false;
        return t.eachPiece(off, len, address, struct {
            fn f(a: u64, bytes: []u8, at: u64) bool {
                uaccess.copyToUser(a + at, bytes) catch return false;
                return true;
            }
        }.f);
    }

    /// `bytes` into the data at `off`.
    fn put(t: *const Taken, off: u64, bytes: []const u8) void {
        _ = t.eachPiece(off, bytes.len, bytes, struct {
            fn f(src: []const u8, piece: []u8, at: u64) bool {
                @memcpy(piece, src[@intCast(at)..][0..piece.len]);
                return true;
            }
        }.f);
    }

    fn zero(t: *const Taken, off: u64, len: u64) void {
        _ = t.eachPiece(off, len, {}, struct {
            fn f(_: void, bytes: []u8, _: u64) bool {
                @memset(bytes, 0);
                return true;
            }
        }.f);
    }
};

const TakeError = error{ NoDevice, Interrupted };

/// A free slot for a call of `f`, waited for: held by the caller with the
/// memory it copies into. `NoDevice` if `f` is of a driver that ended.
fn take(n: *Node, generation: u32) TakeError!Taken {
    const held = n.slot.lock.acquire();
    defer n.slot.lock.release(held);
    while (true) {
        if (n.claim == null or n.generation != generation) return error.NoDevice;
        for (&n.reqs, 0..) |*r, k| {
            if (r.state != .free) continue;
            r.state = .held;
            r.no_device = false;
            r.abandoned = false;
            const m = n.mem.?;
            memfd.retain(m);
            var t: Taken = .{ .n = n, .i = @intCast(k), .mem = m, .pages = undefined };
            const first: usize = @intCast(uapi.nodeSlot(@intCast(k)) / 4096);
            @memcpy(&t.pages, n.shared[first..][0..SLOT_PAGES]);
            return t;
        }
        if (!n.waiters.waitKillable(&n.slot.lock)) return error.Interrupted;
    }
}

/// The slot given back, its memory let go of.
fn giveBack(t: *const Taken) void {
    {
        const held = t.n.slot.lock.acquire();
        defer t.n.slot.lock.release(held);
        const r = &t.n.reqs[t.i];
        // (One its caller gave up on stays the driver's until answered.)
        if (r.state == .held or r.state == .answered) r.* = .{ .generation = r.generation };
        _ = t.n.waiters.wakeAll();
    }
    memfd.release(t.mem);
}

const Sent = enum { answered, no_device, interrupted };

/// The slot's request, filled in, sent to the driver and its answer
/// waited for. A driver that holds it past `hold_ns` is killed.
fn send(t: *const Taken, generation: u32) Sent {
    const n = t.n;
    var kill: u64 = 0;
    const out: Sent = blk: {
        const held = n.slot.lock.acquire();
        defer n.slot.lock.release(held);
        const r = &n.reqs[t.i];
        const c = n.claim orelse break :blk .no_device;
        if (n.generation != generation) break :blk .no_device;
        r.generation +%= 1;
        const tag = @as(u32, r.generation) << 16 | t.i;
        @atomicStore(u32, &t.req().tag, tag, .monotonic);
        r.state = .sent;
        const h = header(n);
        @atomicStore(u32, &h.sq[n.sq_head % SLOTS], tag, .monotonic);
        n.sq_head +%= 1;
        @atomicStore(u32, &h.sq_head, n.sq_head, .release);
        pcidev.eventLocked(c);
        const until = clock.nanos() + n.hold_ns;
        while (r.state == .sent) {
            if (clock.nanos() >= until) {
                r.abandoned = true;
                kill = n.pid;
                n.stats.kills += 1;
                break :blk .no_device;
            }
            switch (n.waiters.waitTimeoutKillable(&n.slot.lock, ticksUntil(until))) {
                .interrupted => if (r.state == .sent) {
                    r.abandoned = true;
                    break :blk .interrupted;
                },
                else => {},
            }
        }
        r.state = .held;
        break :blk if (r.no_device) .no_device else .answered;
    };
    if (kill != 0) {
        log.warn("/dev/{s}: its driver (process {d}) has held a request too long: killed", .{ n.name[0..n.name_len], kill });
        _ = process.signalPid(kill, 9);
    }
    return out;
}

/// The caller's process and effective user, as the driver is told.
fn fillCaller(q: *uapi.NodeRequest) void {
    const me = thread.current();
    q.pid = if (me.process) |p| @truncate(p.pid) else 0;
    q.uid = me.cred.uid[cred.EFFECTIVE];
}

pub const OpenError = error{ NoDevice, Interrupted, OutOfMemory, Refused };

/// `open` of the node of minor `minor`: a driver waited for, the open
/// told it, a new open file if it said yes (`Refused`, its error number
/// in `refused`, if not).
pub fn open(minor: u32, flags: u64, refused: *u64) OpenError!*File {
    return openNode(byMinor(minor) orelse return error.NoDevice, flags, refused);
}

/// `open` of the node `n`, as `open`.
pub fn openNode(n: *Node, flags: u64, refused: *u64) OpenError!*File {
    const f = heap.allocator.create(File) catch return error.OutOfMemory;
    errdefer heap.allocator.destroy(f);
    {
        const held = n.slot.lock.acquire();
        defer n.slot.lock.release(held);
        const until = clock.nanos() + WAIT_NS;
        while (n.claim == null) {
            if (clock.nanos() >= until) {
                n.stats.no_device += 1;
                return error.NoDevice;
            }
            if (n.waiters.waitTimeoutKillable(&n.slot.lock, ticksUntil(until)) == .interrupted) return error.Interrupted;
        }
        f.* = .{ .node = n, .id = n.next_file, .generation = n.generation };
        n.next_file += 1;
    }
    count(&n.stats.opens);
    const t = take(n, f.generation) catch |e| return switch (e) {
        error.NoDevice => error.NoDevice,
        error.Interrupted => error.Interrupted,
    };
    defer giveBack(&t);
    const q = t.req();
    q.* = .{ .tag = 0, .op = uapi.NODE_OPEN, .file = f.id, .cmd = 0, .flags = @truncate(flags), .arg = 0, .in_len = 0, .round = 0, .pid = 0, .uid = 0 };
    fillCaller(q);
    switch (send(&t, f.generation)) {
        .answered => {},
        .no_device => {
            count(&n.stats.no_device);
            return error.NoDevice;
        },
        .interrupted => return error.Interrupted,
    }
    const result = uapi.nodeResult(@atomicLoad(i64, &q.result, .monotonic));
    if (result < 0) {
        refused.* = @bitCast(result);
        return error.Refused;
    }
    return f;
}

/// The open file's last descriptor gone: the driver told in the ring of
/// releases if it is the one the file was opened under, and the file
/// freed.
pub fn close(f: *File) void {
    const n = f.node;
    {
        const held = n.slot.lock.acquire();
        defer n.slot.lock.release(held);
        if (n.claim) |c| if (n.generation == f.generation) pushRelease(n, c, f.id);
    }
    heap.allocator.destroy(f);
}

/// `ioctl` on an open file of the node: forwarded to its driver, the
/// argument and the ranges it asks for copied in, those it gives copied
/// out (see the file's comment).
pub fn ioctl(f: *File, request: u64, arg: u64) u64 {
    return ioctlWith(f, request, arg, null);
}

/// What a DRM node's call asks of DRM's side (`drm/served.zig`), for the
/// handles and buffers in its answers.
pub const Buffers = struct {
    ctx: *anyopaque,
    /// The driver's id of the buffer the caller's handle `handle` is on,
    /// 0 for none of this driver's.
    resolve: *const fn (ctx: *anyopaque, handle: u32) u64,
    /// The caller's handle on the buffer the driver names `id` (the one
    /// it has, or a new one) and the offset its file maps it at.
    /// `NoBuffer` if the driver has no such buffer (its answer is bad),
    /// `OutOfMemory` for no memory or past the caller's limit (the call
    /// ends with `ENOMEM`).
    give: *const fn (ctx: *anyopaque, id: u64) GiveError!Given,
    /// A handle `give` made (`Given.fresh`) taken back: a later give of
    /// the same answer failed, and the call gives the caller none.
    take_back: *const fn (ctx: *anyopaque, handle: u32) void,
    /// The points of the caller's sync objects an answer `NODE_RETRY`
    /// named, waited for: each one's status in `status`; `EINTR` for a
    /// signal, which ends the call.
    wait: *const fn (ctx: *anyopaque, waits: []const uapi.NodeWait, status: []i32) ?E,
    /// The driver's fences the last answer named put in the caller's
    /// sync objects; an error ends the call with it (none put in then).
    signal: *const fn (ctx: *anyopaque, signals: []const uapi.NodeSignal) ?E,
};

/// What `Buffers.give` gave: the handle, whether it made it now, and the
/// offset.
pub const Given = struct { handle: u32, offset: u64, fresh: bool = false };
pub const GiveError = error{ NoBuffer, OutOfMemory };

/// `ioctl`, and for a DRM node the handles its answers name and the
/// buffers they give (`buffers`).
pub fn ioctlWith(f: *File, request: u64, arg: u64, buffers: ?*const Buffers) u64 {
    const n = f.node;
    const cmd: u32 = @truncate(request); // `cmd` is an `unsigned int`
    const size: u64 = uapi.iocSize(cmd);
    const dir = uapi.iocDir(cmd);
    count(&n.stats.calls);
    const t = take(n, f.generation) catch |e| return switch (e) {
        error.NoDevice => blk: {
            count(&n.stats.no_device);
            break :blk err(.NODEV);
        },
        error.Interrupted => err(.INTR),
    };
    defer giveBack(&t);
    const q = t.req();
    var ranges: [uapi.NODE_RANGES]uapi.NodeRange = undefined;
    var n_ranges: usize = 0;
    var at: [uapi.NODE_RANGES]u64 = undefined;
    var handles: [uapi.NODE_HANDLES]u32 = undefined;
    var n_handles: usize = 0;
    const waits = &n.waits[t.i];
    waits.n = 0;
    var round: u32 = 0;
    while (true) : (round += 1) {
        // The argument, and the ranges the last answer asked for.
        if (dir & uapi.NODE_IOC_WRITE != 0) {
            if (!t.fromCaller(0, arg, size)) return err(.FAULT);
        } else t.zero(0, size);
        const in_len = uapi.nodeLayout(size, ranges[0..n_ranges], &at) orelse return err(.IO);
        for (ranges[0..n_ranges], at[0..n_ranges]) |r, off| {
            if (!t.fromCaller(off, r.address, r.len)) return err(.FAULT);
        }
        startRound(q, f.id, cmd, arg, @intCast(in_len), round, buffers, handles[0..n_handles], waits);
        switch (send(&t, f.generation)) {
            .answered => {},
            .no_device => {
                count(&n.stats.no_device);
                return err(.NODEV);
            },
            .interrupted => return err(.INTR),
        }
        // The answer read once, into the kernel's memory.
        const answer = @atomicLoad(u32, &q.answer, .monotonic);
        const said = @atomicLoad(u32, &q.n_ranges, .monotonic);
        const result = @atomicLoad(i64, &q.result, .monotonic);
        if (said > uapi.NODE_RANGES) return bad(n);
        n_ranges = said;
        for (ranges[0..n_ranges], 0..) |*r, k| r.* = .{
            .address = @atomicLoad(u64, &q.ranges[k].address, .monotonic),
            .len = @atomicLoad(u64, &q.ranges[k].len, .monotonic),
        };
        if (answer == uapi.NODE_RETRY) {
            if (round + 1 >= uapi.NODE_ROUNDS) return bad(n);
            if (buffers) |b| if (retryNames(n, q, b, &handles, &n_handles, waits)) |end| return end;
            count(&n.stats.retries);
            continue;
        }
        if (answer != uapi.NODE_DONE) return bad(n);
        const r = uapi.nodeResult(result);
        if (r != result) count(&n.stats.bad);
        if (r < 0) return @bitCast(r);
        // What it gives back: the argument, then the ranges.
        _ = uapi.nodeLayout(size, ranges[0..n_ranges], &at) orelse return bad(n);
        if (buffers) |b| if (signalAndGive(n, &t, q, b, @intCast(size), dir)) |end| return end;
        if (dir & uapi.NODE_IOC_READ != 0 and !t.toCaller(0, arg, size)) return err(.FAULT);
        for (ranges[0..n_ranges], at[0..n_ranges]) |one, off| {
            if (!t.toCaller(off, one.address, one.len)) return err(.FAULT);
        }
        return @bitCast(r);
    }
}

/// A round's request written: its header, the caller's ids, the driver's
/// ids for the handles the last answer asked for, and the points it
/// waited for with their statuses. Apart from `ioctlWith`, whose frame
/// it would grow.
noinline fn startRound(q: *uapi.NodeRequest, file: u64, cmd: u32, arg: u64, in_len: u32, round: u32, buffers: ?*const Buffers, handles: []const u32, waits: *const Waits) void {
    q.* = .{ .tag = 0, .op = uapi.NODE_IOCTL, .file = file, .cmd = cmd, .flags = 0, .arg = arg, .in_len = in_len, .round = round, .pid = 0, .uid = 0 };
    fillCaller(q);
    if (buffers) |b| for (handles, 0..) |h, k| {
        @atomicStore(u64, &q.ids[k], b.resolve(b.ctx, h), .monotonic);
    };
    for (waits.list[0..waits.n], 0..) |one, k| q.waits[k] = one;
    q.n_waits = @intCast(waits.n);
}

/// An answer `NODE_RETRY`'s names: the handles it asks the driver's ids
/// for, read once into `handles`, and the points it waits for, waited
/// for (`waitAll`). Null, or what the call returns. Apart from
/// `ioctlWith`, whose frame it would grow.
noinline fn retryNames(n: *Node, q: *uapi.NodeRequest, b: *const Buffers, handles: *[uapi.NODE_HANDLES]u32, n_handles: *usize, waits: *Waits) ?u64 {
    const asked = @atomicLoad(u32, &q.n_handles, .monotonic);
    if (asked > uapi.NODE_HANDLES) return bad(n);
    n_handles.* = asked;
    for (handles[0..asked], 0..) |*h, k| h.* = @atomicLoad(u32, &q.handles[k], .monotonic);
    return waitAll(n, q, b, waits);
}

/// The last answer's fences put in the caller's sync objects
/// (`signalAll`), then its buffers given (`giveAll`). Null, or what the
/// call returns. Apart from `ioctlWith`, whose frame it would grow.
noinline fn signalAndGive(n: *Node, t: *const Taken, q: *uapi.NodeRequest, b: *const Buffers, size: u32, dir: u32) ?u64 {
    if (signalAll(n, q, b)) |end| return end;
    return giveAll(n, t, b, size, dir);
}

/// The points an answer named to wait for, with their statuses.
const Waits = struct { list: [uapi.NODE_SYNCS]uapi.NodeWait = undefined, n: usize = 0 };

/// An answer `NODE_RETRY`'s points to wait for, taken (`takeWaits`) and
/// waited for, each one's status put in `w` for the request asked again.
/// Null, or what the call returns: an error, or the driver's answer bad.
fn waitAll(n: *Node, q: *uapi.NodeRequest, b: *const Buffers, w: *Waits) ?u64 {
    if (!takeWaits(q, &w.list, &w.n)) return bad(n);
    if (w.n == 0) return null;
    var status: [uapi.NODE_SYNCS]i32 = @splat(0);
    if (b.wait(b.ctx, w.list[0..w.n], status[0..w.n])) |e| return err(e);
    for (w.list[0..w.n], status[0..w.n]) |*one, s| one.status = s;
    return null;
}

/// The last answer's fences put in the caller's sync objects: read once,
/// checked, then given to `Buffers.signal`. Null, or what the call returns.
fn signalAll(n: *Node, q: *uapi.NodeRequest, b: *const Buffers) ?u64 {
    var signals: [uapi.NODE_SYNCS]uapi.NodeSignal = undefined;
    const said = @atomicLoad(u32, &q.n_signals, .monotonic);
    if (said > uapi.NODE_SYNCS) return bad(n);
    for (signals[0..said], 0..) |*s, k| {
        s.* = readOnce(uapi.NodeSignal, &q.signals[k]);
        if (!uapi.nodeSignalValid(s)) return bad(n);
    }
    if (said != 0) if (b.signal(b.ctx, signals[0..said])) |e| return err(e);
    return null;
}

/// The points an answer `NODE_RETRY` names to wait for, read once into
/// `waits` and checked: false for more than `NODE_SYNCS` or a flag unknown.
fn takeWaits(q: *uapi.NodeRequest, waits: *[uapi.NODE_SYNCS]uapi.NodeWait, n_waits: *usize) bool {
    const said = @atomicLoad(u32, &q.n_waits, .monotonic);
    if (said > uapi.NODE_SYNCS) return false;
    for (waits[0..said], 0..) |*w, k| {
        w.* = readOnce(uapi.NodeWait, &q.waits[k]);
        w.status = 0;
        w.pad = 0;
        if (!uapi.nodeWaitValid(w)) return false;
    }
    n_waits.* = said;
    return true;
}

/// A structure of the shared memory read once, field by field, into the
/// kernel's.
fn readOnce(comptime T: type, p: *const T) T {
    var v: T = undefined;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, ty| {
        @field(v, name) = @atomicLoad(ty, &@field(p, name), .monotonic);
    }
    return v;
}

/// The buffers a DRM node's last answer gives the caller: each read once
/// and checked (`uapi.drmGiveAt`), its handle and offset written into the
/// argument where it says. Null, or what the call returns: `EIO` for an
/// answer that cannot be (too many, a place outside the argument, a
/// buffer the driver has not), `ENOMEM` for a buffer the caller may not
/// hold (`Buffers.give`). A failed answer gives the caller no handle:
/// those its earlier gives made are taken back.
fn giveAll(n: *Node, t: *const Taken, b: *const Buffers, size: u32, dir: u32) ?u64 {
    const q = t.req();
    const n_gives = @atomicLoad(u32, &q.n_gives, .monotonic);
    if (n_gives > uapi.NODE_GIVES) return bad(n);
    var gives: [uapi.NODE_GIVES]uapi.NodeGive = undefined;
    for (gives[0..n_gives], 0..) |*g, k| {
        g.* = .{
            .id = @atomicLoad(u64, &q.gives[k].id, .monotonic),
            .handle_at = @atomicLoad(u32, &q.gives[k].handle_at, .monotonic),
            .offset_at = @atomicLoad(u32, &q.gives[k].offset_at, .monotonic),
        };
        if (!uapi.drmGiveAt(g.handle_at, 4, size, dir) or !uapi.drmGiveAt(g.offset_at, 8, size, dir)) return bad(n);
    }
    var made: [uapi.NODE_GIVES]u32 = undefined;
    var n_made: usize = 0;
    for (gives[0..n_gives]) |g| {
        const given = b.give(b.ctx, g.id) catch |e| {
            for (made[0..n_made]) |h| b.take_back(b.ctx, h);
            return switch (e) {
                error.NoBuffer => bad(n),
                error.OutOfMemory => err(.NOMEM),
            };
        };
        if (given.fresh) {
            made[n_made] = given.handle;
            n_made += 1;
        }
        if (g.handle_at != uapi.NODE_NOWHERE) t.put(g.handle_at, std.mem.asBytes(&given.handle));
        if (g.offset_at != uapi.NODE_NOWHERE) t.put(g.offset_at, std.mem.asBytes(&given.offset));
    }
    return null;
}

/// For a DRM node: the driver told that the last handle on its buffer
/// `id`, made under its attach `generation`, is gone (an entry of the
/// ring of releases, `uapi.NODE_RELEASE_BUFFER`); nothing if that driver
/// has ended.
pub fn bufferGone(n: *Node, generation: u32, id: u64) void {
    const held = n.slot.lock.acquire();
    defer n.slot.lock.release(held);
    const c = n.claim orelse return;
    if (n.generation != generation) return;
    pushRelease(n, c, uapi.NODE_RELEASE_BUFFER | id);
}

/// An entry put in the ring of releases, the driver told; counted as
/// lost if the ring is full. Under the slot's lock, with a driver.
fn pushRelease(n: *Node, c: *pcidev.Claim, entry: u64) void {
    const h = header(n);
    const tail = @atomicLoad(u32, &h.rel_tail, .acquire);
    if (n.rel_head -% tail >= uapi.NODE_RELEASES) {
        @atomicStore(u64, &h.rel_lost, @atomicLoad(u64, &h.rel_lost, .monotonic) + 1, .monotonic);
        return;
    }
    @atomicStore(u64, &h.rel[n.rel_head % uapi.NODE_RELEASES], entry, .monotonic);
    n.rel_head +%= 1;
    @atomicStore(u32, &h.rel_head, n.rel_head, .release);
    n.stats.releases += 1;
    pcidev.eventLocked(c);
}

/// Whether `f` is of the driver that serves its node now: false once
/// that driver has ended.
pub fn current(f: *const File) bool {
    const n = f.node;
    const held = n.slot.lock.acquire();
    defer n.slot.lock.release(held);
    return n.claim != null and n.generation == f.generation;
}

/// The attach the node is served under now, 0 for none.
pub fn generationOf(n: *Node) u32 {
    const held = n.slot.lock.acquire();
    defer n.slot.lock.release(held);
    return if (n.claim != null) n.generation else 0;
}
fn bad(n: *Node) u64 {
    count(&n.stats.bad);
    return err(.IO);
}

/// For the tests: whether a driver serves the node, and its process.
pub fn isServed(n: *Node) bool {
    const held = n.slot.lock.acquire();
    defer n.slot.lock.release(held);
    return n.claim != null;
}

/// For the tests: the requests the driver has now (sent, not answered).
pub fn outstanding(n: *Node) u32 {
    const held = n.slot.lock.acquire();
    defer n.slot.lock.release(held);
    var k: u32 = 0;
    for (n.reqs) |r| {
        if (r.state == .sent) k += 1;
    }
    return k;
}
