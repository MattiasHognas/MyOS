//! The NVMe driver written against the driver interface (`driver.zig`),
//! for a controller whose driver is a process (`nvme_main.zig`): its
//! disk is the kernel's (`kernel/pcblock.zig`), and its requests come
//! through the rings the two share, each a run of bus addresses the
//! kernel mapped in the device's domain.
//!
//! **One thread, several queue pairs.** The process's one thread does
//! everything: it takes requests as the kernel hands them over (`submit`,
//! from the interface's wait), puts each in an I/O submission queue, rings
//! each queue's doorbell once for the batch, takes completions when MSI-X
//! entry 0 says some came (every queue's completions interrupt through
//! it) and when it looks anyway on its way back to waiting, and ends the
//! requests, which the interface tells the kernel of in one call per
//! batch. Up to `IO_QUEUES` queue pairs of 64 entries are made, as many
//! as the controller grants: they are for depth (the kernel may have 256
//! requests out), not for CPUs, as one thread drives them all; a request
//! goes to the first queue with a command ID free, so a light load rings
//! one doorbell.
//!
//! **A request's data** is one run of bus addresses (the kernel mapped
//! its pages there one after the other): with a controller that takes
//! Scatter Gather Lists (SGLS) one Data Block descriptor in the command
//! covers all of it; without, PRP entries of its pages, more than two in
//! a list kept for the command ID, in pages given at the start and
//! mapped for the claim's life. No memory is mapped or allocated per
//! request.
//!
//! **Errors and recovery**, as the driver in the kernel's ring did them
//! and Linux does: a status is decided by `nvme_cmd.decide` (done; failed
//! at once with Do Not Retry; sent again otherwise, up to five times). A
//! command not done in `timeout_ms` (30 s) is aborted and given as long
//! again; then, or for a controller whose status says it is broken
//! (checked every 100 ms while commands are out), or that completes a
//! command not in flight, the controller is reset: disabled (CC.EN off,
//! and waited for: it no longer touches memory), what it did complete
//! taken, every command still out ended by the reset and kept to be sent
//! again, its queues made again, then those commands sent again as a
//! retry. A reset that fails gives the controller up: it is disabled and
//! every request ends with "no device" from then on, until the process is
//! started again. Waits for admin commands poll (they are few: the start,
//! an abort, a reset); the kernel's interface ends the wait at least every
//! 10 ms while requests are out, so their time is watched.
//!
//! A request ended by the driver's end (a kill, a crash) is the kernel's
//! to send again to the next run, which resets the controller as its
//! start does; and the kernel kills a driver that holds a request more
//! than 30 s, so a stuck driver is started again too.
//!
//! **The test kernel's faults.** Only in the build for the tests
//! (`nvme_options.faults`; the driver that ships has none of it): the
//! test kernel writes what it wants into `BlockCounters.test_control`, a
//! sequence number in word 0 last, and the driver takes it in before each
//! request and each time it looks: word 1 a fault's kind in its low byte
//! (1: the status of word 3 put on the completion, as if the controller
//! had sent it; 2: the completion lost) and above it a number the test
//! kernel changes for each fault it asks for, so that a fault is taken
//! in once and not again with the next change of another word; word 2
//! the first block of the reads and writes
//! it is aimed at, word 4 how many completions; word 5 flags (1: I/O
//! doorbells held, so commands never start; 2: a reset fails, as if the
//! controller did not come back; 4: the hold ends at the next reset; 8:
//! the driver waits for its interrupt without looking first, so that
//! the completions come by interrupt);
//! word 6 the I/O timeout in ms (0: the default); word 7 a count of resets
//! asked for, one done for each it went up by.

const std = @import("std");
const driver = @import("driver.zig");
const cmd = @import("nvme_cmd.zig");
const options = @import("nvme_options");

/// What it drives: an NVM Express controller.
pub const MATCH: driver.Match = .{ .class = .{ .class = 0x01, .subclass = 0x08, .progif = 0x02 } };

/// Entries in every submission and completion queue (a page of
/// submission entries), and the commands a queue has out at most.
const QSIZE = 64;
const SLOTS: u16 = QSIZE - 1;
/// I/O queue pairs at most: as many commands out as the kernel has
/// requests (`BLOCK_SLOTS`), nearly.
pub const IO_QUEUES: u16 = 4;
/// The largest request the driver takes: 128 pages, what the kernel maps
/// for one at most.
const MAX_PAGES = 128;
/// A PRP list's room (127 entries after the page PRP1 names), and lists
/// in a page.
const LIST_BYTES = 1024;
const LISTS_PER_PAGE = 4096 / LIST_BYTES;
const LIST_PAGES = (SLOTS + LISTS_PER_PAGE - 1) / LISTS_PER_PAGE;

/// How long an admin command may take (Linux's `admin_timeout`), and the
/// I/O timeout by default (`io_timeout`).
const ADMIN_TIMEOUT_MS = 60_000;
const IO_TIMEOUT_MS = 30_000;
/// How often the controller's status is read while commands are out.
const HEALTH_NS = 100 * std.time.ns_per_ms;

// Controller registers.
const CAP = 0x00;
const CC = 0x14;
const CSTS = 0x1C;
const AQA = 0x24;
const ASQ = 0x28;
const ACQ = 0x30;

/// How a request ended, as the kernel's block layer has it.
const OK: u16 = 0;
const OUT_OF_RANGE: u16 = 1;
const IO_ERROR: u16 = 3;
const READ_ONLY: u16 = 4;
const NO_DEVICE: u16 = 5;

/// A command out on a queue: the request it is, and its time.
const Cmd = struct {
    tag: u32 = 0,
    op: driver.BlockOp = .read,
    count: u32 = 0,
    bytes: u32 = 0,
    lba: u64 = 0,
    iova: u64 = 0,
    sent_again: u8 = 0,
    abort_sent: bool = false,
    /// Ended by a reset: sent again once the controller is back.
    resend: bool = false,
    /// When its time is up (`clock_ns`).
    deadline: u64 = 0,
};

const Queue = struct {
    id: u16,
    sq: [*]volatile cmd.Sqe,
    cq: [*]volatile cmd.Cqe,
    sq_iova: u64,
    cq_iova: u64,
    sq_db: *volatile u32,
    cq_db: *volatile u32,
    sq_cursor: cmd.SqCursor = .{ .size = QSIZE },
    cq_cursor: cmd.CqCursor = .{ .size = QSIZE },
    slots: cmd.Slots(SLOTS) = .{},
    cmds: [SLOTS]Cmd = @splat(.{}),
    /// Commands put in since its doorbell was last rung.
    unrung: bool = false,
    /// The pages of its commands' PRP lists (without SGLs only): their
    /// bus addresses and their addresses here.
    list_iova: [LIST_PAGES]u64 = @splat(0),
    list_addr: [LIST_PAGES]usize = @splat(0),
};

const State = enum { live, resetting, failed };

/// Why the controller is to be reset or given up.
const Why = enum {
    none,
    timeout,
    admin_timeout,
    fatal,
    not_ready,
    bad_completion,
    gone,
    asked,

    fn text(w: Why) []const u8 {
        return switch (w) {
            .none => "",
            .timeout => "a command timed out, and its abort did not end it",
            .admin_timeout => "an admin command timed out",
            .fatal => "it reports a fatal status (CSTS.CFS)",
            .not_ready => "it stopped being ready",
            .bad_completion => "a completion for a command that is not in flight",
            .gone => "it no longer answers",
            .asked => "a reset was asked for",
        };
    }
};

var api: *const driver.Api = undefined;
var regs: usize = 0;
var dstrd: u4 = 0;
var ready_timeout_ms: u64 = 500;
var admin: Queue = undefined;
var queues: [IO_QUEUES]Queue = undefined;
var n_queues: u16 = 0;
var identify_page: u64 = 0;
var has_msix = false;
var use_sgl = false;
var volatile_cache = false;
var namespace: cmd.Namespace = .{ .blocks = 0, .block_size = 0 };
var max_blocks: u32 = 0;
var model_buf: [40]u8 = @splat(' ');
var model: []const u8 = "";

var disk: ?*anyopaque = null;
var own_counters: driver.BlockCounters = .{};
var counters: *driver.BlockCounters = &own_counters;

var state: State = .live;
var wanted: Why = .none;
var in_flight: u32 = 0;
/// Requests ended, counted: whether a look ended some.
var ended: u64 = 0;
var looked_at: u64 = 0;
var next_health: u64 = 0;
var timeout_ms: u64 = IO_TIMEOUT_MS;

var up = false;
/// The controller cannot be driven as it is (not one the driver can
/// use): not started again.
pub var unusable = false;

/// The driver's state has a controller and a disk.
pub fn isUp() bool {
    return up;
}

fn log(level: driver.Level, comptime fmt: []const u8, args: anytype) void {
    var buf: [200]u8 = undefined;
    const line = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch
        std.fmt.bufPrintSentinel(&buf, "(a log line too long)", .{}, 0) catch unreachable;
    api.log(level, line.ptr);
}

fn reg32(off: usize) *volatile u32 {
    return @ptrFromInt(regs + off);
}

fn reg64(off: usize) *volatile u64 {
    return @ptrFromInt(regs + off);
}

fn now() u64 {
    return api.clock_ns();
}

/// Bring the controller `d` up and its disk to the kernel; on failure the
/// controller is left disabled and the process ends (the kernel starts
/// it again unless `unusable`).
pub fn probe(a: *const driver.Api, d: driver.Device, _: driver.Boot) void {
    api = a;
    if (a.version != driver.VERSION) {
        unusable = true;
        return;
    }
    init(d) catch |e| {
        log(.err, "the controller could not be brought up: {s}", .{@errorName(e)});
        if (regs != 0) reg32(CC).* = reg32(CC).* & ~@as(u32, 1);
        return;
    };
    var desc: driver.BlockDescription = .{ .block_size = namespace.block_size, .max_blocks = max_blocks, .blocks = namespace.blocks };
    @memcpy(desc.model[0..model.len], model);
    disk = api.block_register(&desc, &submit) orelse {
        log(.err, "the kernel did not take the disk", .{});
        reg32(CC).* = reg32(CC).* & ~@as(u32, 1);
        return;
    };
    if (api.block_counters(disk)) |c| counters = c;
    counters.queues = n_queues;
    counters.one_descriptor = @intFromBool(use_sgl);
    if (api.thread_spawn(&mainLoop) == null) return;
    api.block_ready(disk);
    up = true;
    log(.info, "{d} blocks of {d} bytes; up to {d} KiB a request; {s}write cache; {d} I/O queue pairs; data by {s}", .{
        namespace.blocks,                                   namespace.block_size,
        @as(u64, max_blocks) * namespace.block_size / 1024, if (volatile_cache) "" else "no ",
        n_queues,                                           if (use_sgl) "one SGL descriptor" else "PRP lists",
    });
}

fn init(d: driver.Device) !void {
    const bar = api.pci_bar(d, 0);
    if (bar == 0) {
        unusable = true;
        return error.NoRegisters;
    }
    const first = api.map_registers(bar, 0x1000);
    if (first == 0) return error.NoRegisters;
    const cap = @as(*volatile u64, @ptrFromInt(first)).*;
    dstrd = @truncate(cap >> 32); // CAP.DSTRD
    if ((cap & 0xFFFF) + 1 < QSIZE or (cap >> 37) & 1 == 0 or (cap >> 48) & 0xF != 0) {
        // Queues too small, no NVM command set, pages above 4 KiB only.
        unusable = true;
        return error.Unsupported;
    }
    ready_timeout_ms = cmd.readyTimeoutMs(cap);
    regs = api.map_registers(bar, cmd.doorbellOffset(IO_QUEUES, true, dstrd) + 4);
    if (regs == 0) return error.NoRegisters;
    api.pci_bus_master(d);

    // Stopped, then the admin queues set up while it is disabled. One
    // that is still becoming ready is let finish first.
    if (reg32(CC).* & 1 != 0) waitReady(true) catch {};
    reg32(CC).* = reg32(CC).* & ~@as(u32, 1);
    try waitReady(false);
    try makeQueue(&admin, 0);
    try enable();
    has_msix = api.msix_setup(d, 0, &onInterrupt);
    if (!has_msix) log(.warn, "no MSI-X: completions are looked for every 10 ms", .{});

    identify_page = api.alloc_page();
    if (identify_page == 0) return error.OutOfMemory;
    const id: *const [4096]u8 = @ptrFromInt(api.page_address(identify_page));
    try adminOk(.{ .cdw0 = cmd.admin.identify, .nsid = 0, .prp1 = identify_page, .cdw10 = 1 }); // CNS 1: the controller
    const ctrl = cmd.parseController(id) catch |e| {
        unusable = true;
        return e;
    };
    try adminOk(identifyNamespace());
    namespace = cmd.parseNamespace(id) catch |e| {
        unusable = true;
        return e;
    };
    max_blocks = @min(cmd.maxBlocks(ctrl.max_transfer, namespace.block_size), MAX_PAGES * 4096 / namespace.block_size);
    volatile_cache = ctrl.volatile_cache;
    use_sgl = ctrl.sgl;
    model = cmd.modelText(&ctrl.model, &model_buf);
    n_queues = try makeIoQueues(IO_QUEUES);
    if (!use_sgl) for (queues[0..n_queues]) |*q| {
        for (&q.list_iova, &q.list_addr) |*iova, *addr| {
            iova.* = api.alloc_page();
            if (iova.* == 0) return error.OutOfMemory;
            addr.* = api.page_address(iova.*);
        }
    };
}

/// Queue pair `qid`'s memory (once) and its doorbells, its cursors at
/// their start; the controller is not told.
fn makeQueue(q: *Queue, qid: u16) !void {
    const sq = api.alloc_page();
    const cq = api.alloc_page();
    if (sq == 0 or cq == 0) return error.OutOfMemory;
    q.* = .{
        .id = qid,
        .sq = @ptrFromInt(api.page_address(sq)),
        .cq = @ptrFromInt(api.page_address(cq)),
        .sq_iova = sq,
        .cq_iova = cq,
        .sq_db = @ptrFromInt(regs + cmd.doorbellOffset(qid, false, dstrd)),
        .cq_db = @ptrFromInt(regs + cmd.doorbellOffset(qid, true, dstrd)),
    };
}

/// Its cursors at their start and its completions forgotten, for a
/// controller that was reset; its commands are the caller's.
fn rewind(q: *Queue) void {
    @memset(@as([*]volatile u8, @ptrCast(q.cq))[0 .. QSIZE * @sizeOf(cmd.Cqe)], 0);
    q.sq_cursor = .{ .size = QSIZE };
    q.cq_cursor = .{ .size = QSIZE };
    q.unrung = false;
}

fn identifyNamespace() cmd.Sqe {
    return .{ .cdw0 = cmd.admin.identify, .nsid = 1, .prp1 = identify_page, .cdw10 = 0 }; // CNS 0: namespace 1
}

/// Wait up to CAP.TO for CSTS.RDY to be `want_ready`.
fn waitReady(want_ready: bool) !void {
    const deadline = now() + ready_timeout_ms * std.time.ns_per_ms;
    while (true) {
        const csts = reg32(CSTS).*;
        if (csts == 0xFFFF_FFFF) return error.NoController;
        if (((csts & 1) != 0) == want_ready) return;
        if (want_ready and csts & 2 != 0) return error.ControllerFatal;
        if (now() > deadline) return error.Timeout;
        api.thread_yield();
    }
}

/// The admin queue programmed into the disabled controller, and it
/// enabled: 64-byte submission and 16-byte completion entries, 4 KiB
/// pages, the NVM command set.
fn enable() !void {
    reg32(AQA).* = ((QSIZE - 1) << 16) | (QSIZE - 1);
    reg64(ASQ).* = admin.sq_iova;
    reg64(ACQ).* = admin.cq_iova;
    reg32(CC).* = 1 | (6 << 16) | (4 << 20);
    try waitReady(true);
}

/// Ask for `wanted_count` I/O queue pairs and create those granted, their
/// completions interrupting through MSI-X entry 0. How many there are.
fn makeIoQueues(wanted_count: u16) !u16 {
    const granted = adminCommand(.{ .cdw0 = cmd.admin.set_features, .nsid = 0, .cdw10 = cmd.feature.number_of_queues, .cdw11 = cmd.queuesWanted(wanted_count) }) catch |e| return e;
    // A controller that refuses it still has one pair.
    const dw0: u32 = if (granted.status == 0) granted.result else 0;
    const n = cmd.ioQueueCount(wanted_count, @truncate(dw0), @truncate(dw0 >> 16));
    for (queues[0..n], 1..) |*q, qid| {
        if (state == .live and n_queues < qid) try makeQueue(q, @intCast(qid));
        const id: u32 = @intCast(qid);
        const irq: u32 = if (has_msix) (1 << 1) else 0; // IEN, on entry 0
        try adminOk(.{ .cdw0 = cmd.admin.create_cq, .nsid = 0, .prp1 = q.cq_iova, .cdw10 = ((QSIZE - 1) << 16) | id, .cdw11 = irq | 1 });
        try adminOk(.{ .cdw0 = cmd.admin.create_sq, .nsid = 0, .prp1 = q.sq_iova, .cdw10 = ((QSIZE - 1) << 16) | id, .cdw11 = (id << 16) | 1 });
    }
    return n;
}

const Ended = struct { status: u16, result: u32 };

/// An admin command, its completion polled for (admin commands are few):
/// its status and DW0. `error.Timeout` after `ADMIN_TIMEOUT_MS`, and
/// `error.BadCompletion` for a completion of a command not out; either
/// way the caller resets or gives up, which takes the command back.
fn adminCommand(c_in: cmd.Sqe) !Ended {
    const q = &admin;
    const cid = q.slots.take() orelse return error.Busy;
    var c = c_in;
    c.cdw0 = (c.cdw0 & 0xFFFF) | (@as(u32, cid) << 16);
    q.sq[q.sq_cursor.push()] = c;
    q.sq_db.* = q.sq_cursor.tail;
    const deadline = now() + ADMIN_TIMEOUT_MS * std.time.ns_per_ms;
    var next_look = now() + std.time.ns_per_ms;
    while (!q.slots.isDone(cid)) {
        const r = cmd.reap(q.cq[0..QSIZE], &q.cq_cursor, &q.slots, 0);
        if (r.consumed != 0) q.cq_db.* = q.cq_cursor.head;
        if (r.bad) return error.BadCompletion;
        if (q.slots.isDone(cid)) break;
        const t = now();
        if (t > deadline) return error.Timeout;
        if (t >= next_look) {
            next_look = t + std.time.ns_per_ms;
            if (cmd.health(reg32(CSTS).*) == .gone) return error.NoController;
        }
        api.thread_yield();
    }
    const e: Ended = .{ .status = q.slots.status[cid], .result = q.slots.result[cid] };
    q.slots.release(cid);
    return e;
}

/// `adminCommand` that must succeed.
fn adminOk(c: cmd.Sqe) !void {
    const e = try adminCommand(c);
    if (e.status != 0) {
        log(.warn, "admin command 0x{x:0>2} failed: status type {d}, code 0x{x:0>2}", .{ c.cdw0 & 0xFF, cmd.statusType(e.status), cmd.statusCode(e.status) });
        return error.AdminFailed;
    }
}

// Requests

/// A request the kernel hands over: true when taken (and perhaps ended at
/// once), false when there is no room now (it is handed over again later).
fn submit(req: *const driver.BlockRequest) callconv(.c) bool {
    if (options.faults) takeControl();
    switch (state) {
        .failed => {
            complete(req.tag, NO_DEVICE);
            return true;
        },
        .resetting => return false,
        .live => if (wanted != .none) return false,
    }
    const bs = namespace.block_size;
    switch (req.op) {
        .flush => if (!volatile_cache) {
            complete(req.tag, OK);
            return true;
        },
        .read, .write, .write_fua => if (req.count == 0 or req.count > max_blocks or
            req.bytes != @as(u64, req.count) * bs or req.iova % 4 != 0)
        {
            complete(req.tag, IO_ERROR);
            return true;
        },
        _ => {
            complete(req.tag, IO_ERROR);
            return true;
        },
    }
    for (queues[0..n_queues]) |*q| {
        const cid = q.slots.take() orelse continue;
        q.cmds[cid] = .{ .tag = req.tag, .op = req.op, .count = req.count, .bytes = req.bytes, .lba = req.lba, .iova = req.iova };
        if (req.op == .flush) counters.flushes += 1;
        if (req.op == .write_fua and volatile_cache) counters.fua_writes += 1;
        in_flight += 1;
        counters.peak_in_flight = @max(counters.peak_in_flight, in_flight);
        send(q, cid);
        return true;
    }
    return false;
}

/// The command of `cid` put in `q`'s submission queue, its time from now;
/// its doorbell rung later, once for the batch (`ringDoorbells`). While
/// the controller is being reset, kept to be sent once it is back.
fn send(q: *Queue, cid: u16) void {
    const c = &q.cmds[cid];
    if (state != .live) {
        c.resend = true;
        return;
    }
    var s = commandOf(q, cid);
    s.cdw0 = (s.cdw0 & 0xFFFF) | (@as(u32, cid) << 16);
    q.sq[q.sq_cursor.push()] = s;
    q.unrung = true;
    c.deadline = now() + timeout_ms * std.time.ns_per_ms;
    c.abort_sent = false;
    counters.commands += 1;
    if (q.id <= counters.queue_commands.len) counters.queue_commands[q.id - 1] += 1;
}

fn commandOf(q: *Queue, cid: u16) cmd.Sqe {
    const c = &q.cmds[cid];
    if (c.op == .flush) return .{ .cdw0 = cmd.io.flush, .nsid = 1 };
    const fua = c.op == .write_fua and volatile_cache;
    var s: cmd.Sqe = .{
        .cdw0 = if (c.op == .read) cmd.io.read else cmd.io.write,
        .nsid = 1,
        .cdw10 = @truncate(c.lba),
        .cdw11 = @truncate(c.lba >> 32),
        .cdw12 = (c.count - 1) | (if (fua) cmd.io.fua else 0),
    };
    const p = if (use_sgl) cmd.sglData(c.iova, c.bytes) else blk: {
        const page = cid / LISTS_PER_PAGE;
        const off = (cid % LISTS_PER_PAGE) * LIST_BYTES;
        const list: [*]u64 = @ptrFromInt(q.list_addr[page] + off);
        // (The request was checked: at most 128 pages, the list's room.)
        break :blk cmd.runPrps(c.iova, c.bytes, list[0 .. LIST_BYTES / 8], q.list_iova[page] + off) catch unreachable;
    };
    if (use_sgl) s.cdw0 |= cmd.PSDT_SGL;
    s.prp1 = p.prp1;
    s.prp2 = p.prp2;
    return s;
}

/// Each queue with commands put in since: its doorbell rung, once.
fn ringDoorbells() void {
    if (options.faults and hold_doorbell) return;
    for (queues[0..n_queues]) |*q| {
        if (!q.unrung) continue;
        q.unrung = false;
        q.sq_db.* = q.sq_cursor.tail;
        counters.doorbells += 1;
    }
}

/// MSI-X entry 0: completions came.
fn onInterrupt() callconv(.c) void {
    if (state == .live) reapAll(true);
}

/// Every I/O queue's new completions taken; true if there were any.
fn reapAll(by_interrupt: bool) void {
    for (queues[0..n_queues]) |*q| reapQueue(q, by_interrupt);
}

fn reapQueue(q: *Queue, by_interrupt: bool) void {
    const r = cmd.reap(q.cq[0..QSIZE], &q.cq_cursor, &q.slots, q.id);
    if (r.consumed != 0) q.cq_db.* = q.cq_cursor.head;
    var done = r.completed;
    if (options.faults) done = injectFaults(q, done);
    if (by_interrupt) counters.by_interrupt += @popCount(done) else counters.by_poll += @popCount(done);
    var it = done;
    while (it != 0) : (it &= it - 1) completed(q, @ctz(it));
    if (r.bad and wanted == .none) wanted = .bad_completion;
}

/// The command of `cid` has a completion: done, failed, or sent again.
fn completed(q: *Queue, cid: u16) void {
    const c = &q.cmds[cid];
    const status = q.slots.status[cid];
    switch (cmd.decide(status, c.sent_again)) {
        .done => end(q, cid, OK),
        .retry => {
            c.sent_again += 1;
            counters.retries += 1;
            q.slots.reopen(cid);
            send(q, cid);
        },
        .fail => {
            counters.failures += 1;
            const code: u16 = switch (cmd.outcome(status)) {
                .ok => OK,
                .out_of_range => OUT_OF_RANGE,
                .read_only => READ_ONLY,
                .aborted => NO_DEVICE,
                .io_error => IO_ERROR,
            };
            if (code == IO_ERROR) log(.warn, "a command on queue {d} failed: status type {d}, code 0x{x:0>2}{s}", .{ q.id, cmd.statusType(status), cmd.statusCode(status), if (cmd.doNotRetry(status)) " (do not retry)" else "" });
            end(q, cid, code);
        },
    }
}

/// The request of `cid` ended with `code`, its command ID free again.
fn end(q: *Queue, cid: u16, code: u16) void {
    const tag = q.cmds[cid].tag;
    q.cmds[cid].resend = false;
    q.slots.release(cid);
    in_flight -= 1;
    complete(tag, code);
}

/// A request ended, to be told to the kernel before the thread waits.
fn complete(tag: u32, code: u16) void {
    ended += 1;
    api.block_complete(disk, tag, code);
}

// The thread

fn mainLoop() callconv(.c) void {
    while (true) api.wait_while(&look, null);
}

/// What the thread does each time it comes to wait: the completions that
/// came without their interrupt taken, the doorbells of the commands put
/// in rung, the commands' time watched. True when it ended requests (the
/// kernel is to be told before the thread waits).
fn look(_: ?*anyopaque) callconv(.c) bool {
    if (options.faults) takeControl();
    if (state == .live) {
        reapAll(false);
        ringDoorbells();
        watch();
        ringDoorbells();
    }
    const more = ended != looked_at;
    looked_at = ended;
    return more;
}

/// The commands' time, and the controller's health, while commands are
/// out; a reset when one is wanted.
fn watch() void {
    if (wanted != .none) return recover(wanted);
    if (in_flight == 0) return;
    const t = now();
    if (t >= next_health) {
        next_health = t + HEALTH_NS;
        const why: Why = switch (cmd.health(reg32(CSTS).*)) {
            .ready => .none,
            .not_ready => .not_ready,
            .fatal => .fatal,
            .gone => .gone,
        };
        if (why != .none) return recover(why);
    }
    var due: [8]struct { q: u16, cid: u16 } = undefined;
    var n_due: usize = 0;
    var overdue = false;
    for (queues[0..n_queues], 0..) |*q, qi| {
        for (q.slots.state, 0..) |st, i| {
            if (st != .busy) continue;
            const c = &q.cmds[i];
            if (t < c.deadline) continue;
            if (!c.abort_sent and n_due < due.len) {
                c.abort_sent = true;
                c.deadline = t + timeout_ms * std.time.ns_per_ms;
                due[n_due] = .{ .q = @intCast(qi), .cid = @intCast(i) };
                n_due += 1;
            } else if (c.abort_sent) overdue = true;
        }
    }
    for (due[0..n_due]) |a| abort(&queues[a.q], a.cid);
    if (wanted != .none) return recover(wanted);
    if (overdue) recover(.timeout);
}

/// An Abort for command `cid` of `q`, whose time ran out. Whether it was
/// aborted is seen in the command's own completion, or in its time
/// running out again.
fn abort(q: *Queue, cid: u16) void {
    counters.aborts += 1;
    if (options.faults and lost_key == keyOf(q.id, cid)) counters.lost_aborts += 1;
    log(.warn, "command {d} on queue {d} timed out after {d} ms: aborting it", .{ cid, q.id, timeout_ms });
    const e = adminCommand(.{ .cdw0 = cmd.admin.abort, .nsid = 0, .cdw10 = q.id | (@as(u32, cid) << 16) }) catch |err| {
        wanted = if (err == error.NoController) .gone else .admin_timeout;
        return;
    };
    _ = e;
}

/// Reset the controller for `why`, or give it up.
fn recover(why: Why) void {
    wanted = .none;
    if (why == .gone) return giveUp(why);
    counters.resets += 1;
    log(.warn, "resetting the controller: {s}", .{why.text()});
    reset() catch |e| {
        log(.err, "the controller's reset failed: {s}", .{@errorName(e)});
        return giveUp(why);
    };
    log(.info, "the controller is back; commands out are sent again", .{});
}

/// The reset (see the file's comment).
fn reset() !void {
    state = .resetting;
    reg32(CC).* = reg32(CC).* & ~@as(u32, 1);
    try waitReady(false);
    // It no longer touches memory: what it completed before taken, the
    // rest ended by the reset, to be sent again (or failed after the
    // retries allowed).
    for (queues[0..n_queues]) |*q| {
        reapQueue(q, false);
        for (q.slots.state, 0..) |st, i| {
            if (st != .busy) continue;
            const cid: u16 = @intCast(i);
            const c = &q.cmds[cid];
            if (options.faults and lost_key == keyOf(q.id, cid)) {
                counters.lost_resets += 1;
                lost_key = 0;
            }
            switch (cmd.decide(cmd.DRIVER_RESET, c.sent_again)) {
                .retry => {
                    c.sent_again += 1;
                    counters.retries += 1;
                    c.resend = true;
                },
                else => {
                    _ = q.slots.finish(cid, cmd.DRIVER_RESET);
                    counters.failures += 1;
                    end(q, cid, IO_ERROR);
                },
            }
        }
        rewind(q);
    }
    _ = admin.slots.finishAll(cmd.DRIVER_RESET);
    for (&admin.slots.state, 0..) |st, i| if (st == .done) admin.slots.release(@intCast(i));
    rewind(&admin);
    if (options.faults) {
        if (hold_ends_at_reset) {
            hold_doorbell = false;
            hold_ends_at_reset = false;
        }
        if (fail_reinit) return error.TestFailure;
    }
    try enable();
    try adminOk(identifyNamespace());
    const id: *const [4096]u8 = @ptrFromInt(api.page_address(identify_page));
    const ns = try cmd.parseNamespace(id);
    if (ns.blocks != namespace.blocks or ns.block_size != namespace.block_size) return error.NamespaceChanged;
    if (try makeIoQueues(n_queues) != n_queues) return error.FewerQueues;
    state = .live;
    for (queues[0..n_queues]) |*q| {
        for (q.slots.state, 0..) |st, i| {
            if (st == .busy and q.cmds[i].resend) {
                q.cmds[i].resend = false;
                send(q, @intCast(i));
            }
        }
    }
    ringDoorbells();
}

/// Give the controller up: disabled, every request out ended with "no
/// device", and every later one too.
fn giveUp(why: Why) void {
    if (state != .failed) {
        reg32(CC).* = reg32(CC).* & ~@as(u32, 1);
        log(.err, "controller given up on: {s}; every request fails from now on", .{why.text()});
    }
    state = .failed;
    counters.given_up = 1;
    for (queues[0..n_queues]) |*q| {
        for (q.slots.state, 0..) |st, i| {
            if (st == .free) continue;
            const cid: u16 = @intCast(i);
            if (st == .busy) _ = q.slots.finish(cid, cmd.DRIVER_ABORTED);
            counters.failures += 1;
            end(q, cid, NO_DEVICE);
        }
    }
}

// The test kernel's faults (`nvme_options.faults` only).

var control_seq: u64 = 0;
var resets_asked: u64 = 0;
/// Word 1 as last taken in: a fault is taken in when it changes.
var fault_word: u64 = 0;
var fault_kind: u64 = 0;
var fault_lba: u64 = 0;
var fault_status: u16 = 0;
var faults_left: u64 = 0;
var hold_doorbell = false;
var fail_reinit = false;
var hold_ends_at_reset = false;
var look_off = false;
/// The command whose completion was lost last (`keyOf`; 0: none): the
/// aborts sent for it and the resets that ended it are counted
/// (`lost_aborts`, `lost_resets`).
var lost_key: u32 = 0;

fn keyOf(qid: u16, cid: u16) u32 {
    return (@as(u32, qid) << 16 | cid) + 1;
}

/// What the test kernel asked for, taken in when it changed.
fn takeControl() void {
    const ctl = &counters.test_control;
    const seq = @atomicLoad(u64, &ctl[0], .acquire);
    if (seq == control_seq) return;
    control_seq = seq;
    const fault = @atomicLoad(u64, &ctl[1], .monotonic);
    if (fault != fault_word) {
        fault_word = fault;
        fault_kind = fault & 0xFF;
        fault_lba = @atomicLoad(u64, &ctl[2], .monotonic);
        fault_status = @truncate(@atomicLoad(u64, &ctl[3], .monotonic));
        faults_left = @atomicLoad(u64, &ctl[4], .monotonic);
    }
    const flags = @atomicLoad(u64, &ctl[5], .monotonic);
    hold_doorbell = flags & 1 != 0;
    fail_reinit = flags & 2 != 0;
    hold_ends_at_reset = flags & 4 != 0;
    look_off = flags & 8 != 0;
    const t = @atomicLoad(u64, &ctl[6], .monotonic);
    timeout_ms = if (t != 0) t else IO_TIMEOUT_MS;
    const asked = @atomicLoad(u64, &ctl[7], .monotonic);
    if (asked != resets_asked) {
        resets_asked = asked;
        if (wanted == .none) wanted = .asked;
    }
    counters.faults_left = faults_left;
    @atomicStore(u64, &counters.control_seen, seq, .release);
}

/// Whether the driver looks for its ends before it waits for its
/// interrupt (`driver_proc.zig`'s `block_look`): always, but when the
/// test kernel asks it not to.
pub fn lookWanted() bool {
    return !(options.faults and look_off);
}

/// The faults asked for done to the completions `set_in` of `q`: those
/// still completed.
fn injectFaults(q: *Queue, set_in: u64) u64 {
    if (faults_left == 0) return set_in;
    var set = set_in;
    var it = set_in;
    while (it != 0) : (it &= it - 1) {
        const cid: u16 = @ctz(it);
        const c = &q.cmds[cid];
        if (c.op == .flush or c.lba != fault_lba or faults_left == 0) continue;
        faults_left -= 1;
        counters.faults_left = faults_left;
        switch (fault_kind) {
            1 => q.slots.status[cid] = fault_status,
            2 => {
                lost_key = keyOf(q.id, cid);
                q.slots.reopen(cid);
                set &= ~(@as(u64, 1) << @intCast(cid));
            },
            else => {},
        }
    }
    return set;
}
