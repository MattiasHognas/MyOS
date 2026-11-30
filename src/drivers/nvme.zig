//! NVMe driver: one admin queue pair, one I/O queue pair, namespace 1.
//!
//! **Commands in flight.** A queue pair has 64 entries and up to 63
//! commands in flight, each under a command ID of its own
//! (`nvme_cmd.Slots`): a thread takes an ID, puts its command in the
//! submission queue, rings the doorbell and sleeps until the completion
//! with that ID has come, so threads on several CPUs do not wait for each
//! other's I/O. With one fewer command than entries neither queue can
//! fill: each command in flight takes at most one submission entry (until
//! the controller fetches it) and one completion entry. A queue's state
//! is behind its spinlock (`nvme_queue` in `docs/locking.md`), never held
//! across a sleep.
//!
//! **Completions by interrupt.** Each queue's completions raise an MSI-X
//! vector of its own (entry 0 for the admin queue, 1 for the I/O queue,
//! both to the boot CPU). The handler takes the queue's new completions
//! and wakes the threads whose commands they end; that is all it does.
//! Until `useInterrupts` (once the timer runs, the waits need it), and on
//! a controller without MSI-X, the issuing thread polls instead: at boot
//! that is the controller's setup and the partition table.
//!
//! **DMA.** A transfer of up to `max_blocks` blocks (MDTS, at most 2 MiB)
//! is one command. The controller reads or writes the caller's buffer
//! itself, page by page through PRP entries, so a buffer need not be
//! physically contiguous: each page is looked up in the kernel's page
//! tables, which must map it (writable, for a read). A list of PRP
//! entries, when a transfer spans more than two pages, is a page of its
//! own for the command. Only a buffer that does not start on a multiple
//! of four bytes, which PRP entries cannot point at, goes through a
//! bounce page, a page at a time. Buffers must be kernel memory: a user
//! page could be unmapped while the controller writes to it.
//!
//! **Failure.** A command that does not complete within `timeout_ms`
//! (30 s, Linux's), a controller that reports a fatal status (CSTS.CFS)
//! or stops being ready, and a completion for a command that is not in
//! flight all end the same way: the controller is stopped from touching
//! memory (bus mastering off in its PCI command register, then CC.EN
//! cleared), every command in flight fails, and so does every later one
//! (`error.Failed`). No reset and retry: the device is marked failed, and
//! the memory it was given can be reused because it can no longer write
//! to it. Only after that does a waiting thread return, so a buffer is
//! never given back while the controller may still write to it.
//!
//! The hardware-independent half (command layout, PRP lists, Identify
//! data, queue arithmetic, command IDs, status codes) is `nvme_cmd.zig`.
//! The block layer sees the disk through `nvme_block.zig`.

const std = @import("std");
const build_options = @import("build_options");

const apic = @import("../arch/x86_64/apic.zig");
const idt = @import("../arch/x86_64/idt.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const pmm = @import("../kernel/pmm.zig");
const clock = @import("../kernel/clock.zig");
const timer = @import("../kernel/timer.zig");
const SpinLock = @import("../kernel/sync/spinlock.zig").SpinLock;
const WaitQueue = @import("../kernel/sync/wait_queue.zig").WaitQueue;
const msix = @import("msix.zig");
const pci = @import("pci.zig");
const cmd = @import("nvme_cmd.zig");

const log = std.log.scoped(.nvme);

/// The interrupt vectors of the admin and the I/O queue's completions.
pub const ADMIN_VECTOR: u8 = 57;
pub const IO_VECTOR: u8 = 58;

/// Entries in every submission and completion queue.
const QSIZE = 64;
/// Commands a queue has in flight at most: one fewer than its entries.
const SLOTS: u16 = QSIZE - 1;

// Controller registers.
const CAP = 0x00;
const CC = 0x14;
const CSTS = 0x1C;
const AQA = 0x24;
const ASQ = 0x28;
const ACQ = 0x30;

pub const Error = error{
    /// Not a request the driver can make: no blocks, more than
    /// `max_blocks`, a buffer of another size or not mapped in the
    /// kernel's memory.
    BadRequest,
    /// The controller says the blocks are not on the namespace.
    OutOfRange,
    /// The controller says the namespace cannot be written.
    ReadOnly,
    /// The controller failed the command.
    Io,
    /// The controller has been given up on (`failed`).
    Failed,
    /// No page for a PRP list or a bounce page.
    OutOfMemory,
};

/// A submission/completion queue pair and the commands in flight on it.
const Queue = struct {
    id: u16,
    sq: [*]volatile cmd.Sqe,
    cq: [*]volatile cmd.Cqe,
    sq_phys: u64,
    cq_phys: u64,
    /// Doorbell: tell the controller about new commands.
    sq_db: *volatile u32,
    /// Doorbell: tell the controller we consumed completions.
    cq_db: *volatile u32,
    sq_cursor: cmd.SqCursor = .{ .size = QSIZE },
    cq_cursor: cmd.CqCursor = .{ .size = QSIZE },
    slots: cmd.Slots(SLOTS) = .{},
    /// The thread waiting for each command ID's completion.
    waiters: [SLOTS]WaitQueue = @splat(.{}),
    /// Threads waiting for a command ID to be free.
    free_slot: WaitQueue = .{},
    lock: SpinLock = .{ .rank = .nvme_queue },
    /// Completions taken by the interrupt handler, and by a waiting
    /// thread (polling, or after a wait that ran out first).
    by_interrupt: u64 = 0,
    by_waiter: u64 = 0,
    /// The most commands that were in flight at once.
    peak_in_flight: u16 = 0,
};

var regs: usize = 0;
var device: pci.Device = undefined;
var dstrd: u4 = 0;
var ready_timeout_ms: u64 = 500;
var admin: Queue = undefined;
var io: Queue = undefined;
/// The I/O queue exists (its interrupt handler may look at it).
var io_ready: bool = false;
var have_msix: bool = false;
/// Waits sleep until an interrupt instead of polling (`useInterrupts`).
var interrupts_on: bool = false;
var failed_flag: std.atomic.Value(bool) = .init(false);
var volatile_cache: bool = false;

/// Logical block size of namespace 1, in bytes. Valid after `init`.
pub var sector_size: u32 = 512;
/// Number of logical blocks in namespace 1. Valid after `init`.
pub var sector_count: u64 = 0;
/// The most blocks one command moves (MDTS, at most 2 MiB). Valid after `init`.
pub var max_blocks: u32 = 1;
/// How long a command may take before the controller is given up on:
/// Linux's default for I/O (`nvme_core.io_timeout`). Tests lower it.
pub var timeout_ms: u64 = 30_000;
/// Test kernel only: put commands in the submission queue without
/// ringing its doorbell, so they never start (the timeout's test).
pub var hold_doorbell: bool = false;
/// Flush commands sent.
pub var flushes: std.atomic.Value(u64) = .init(0);

/// Return a pointer to the 32-bit controller register at byte offset `off`.
pub fn reg32(off: usize) *volatile u32 {
    return @ptrFromInt(regs + off);
}

/// Return a pointer to the 64-bit controller register at byte offset `off`.
fn reg64(off: usize) *volatile u64 {
    return @ptrFromInt(regs + off);
}

/// True once the controller has been given up on.
pub fn failed() bool {
    return failed_flag.load(.acquire);
}

/// Set up queue pair `qid` (0 = admin) in `q`, in place: its memory and
/// its doorbells. The controller is not told; that is up to the caller.
fn makeQueue(q: *Queue, qid: u16) error{OutOfMemory}!void {
    const sq = pmm.allocZeroed() orelse return error.OutOfMemory;
    const cq = pmm.allocZeroed() orelse {
        pmm.free(sq);
        return error.OutOfMemory;
    };
    q.* = .{
        .id = qid,
        .sq = @ptrCast(@alignCast(pmm.physToVirt(sq))),
        .cq = @ptrCast(@alignCast(pmm.physToVirt(cq))),
        .sq_phys = sq,
        .cq_phys = cq,
        .sq_db = @ptrFromInt(regs + cmd.doorbellOffset(qid, false, dstrd)),
        .cq_db = @ptrFromInt(regs + cmd.doorbellOffset(qid, true, dstrd)),
    };
}

/// Take the new completions of `q` and wake the threads whose commands
/// they end. `q.lock` is held. A completion for a command that is not in
/// flight fails the controller.
fn reapLocked(q: *Queue, by_interrupt: bool) void {
    if (failed()) return; // its queues are not looked at any more
    const r = cmd.reap(q.cq[0..QSIZE], &q.cq_cursor, &q.slots, q.id);
    if (r.consumed != 0) q.cq_db.* = q.cq_cursor.head;
    const n = @popCount(r.completed);
    if (by_interrupt) q.by_interrupt += n else q.by_waiter += n;
    wakeSet(q, r.completed);
    if (r.bad) failLocked(q, "a completion for a command that is not in flight");
}

/// Wake the threads waiting for the command IDs in `set`.
fn wakeSet(q: *Queue, set_in: u64) void {
    var set = set_in;
    while (set != 0) : (set &= set - 1) _ = q.waiters[@ctz(set)].wakeAll();
}

/// Give up on the controller (see the file's comment), with `q.lock`
/// held: stop it from touching memory, then fail every command in flight
/// on `q`. Commands on the other queue fail when their threads next look
/// (`waitFor`).
fn failLocked(q: *Queue, why: []const u8) void {
    if (!failed_flag.swap(true, .acq_rel)) {
        // Bus mastering off, read back: the write has reached the device,
        // and whatever it wrote to memory before has landed (a read's
        // completion does not pass the device's earlier writes).
        // Configuration space is not touched by anyone else after boot.
        pci.write16(device, 0x04, pci.read16(device, 0x04) & ~@as(u16, 1 << 2));
        _ = pci.read16(device, 0x04);
        reg32(CC).* = reg32(CC).* & ~@as(u32, 1);
        log.err("controller given up on: {s}; nvme0n1 fails every request from now on", .{why});
    }
    wakeSet(q, q.slots.finishAll(cmd.DRIVER_ABORTED));
    _ = q.free_slot.wakeAll();
}

/// Check the controller's status; fail it if it is not ready and well.
fn checkHealth(q: *Queue) void {
    switch (cmd.health(reg32(CSTS).*)) {
        .ready => {},
        .not_ready => failLocked(q, "it stopped being ready"),
        .fatal => failLocked(q, "it reports a fatal status (CSTS.CFS)"),
        .gone => failLocked(q, "it no longer answers"),
    }
}

/// How long a thread sleeps at most before it looks at the queue itself
/// (an interrupt that never came) and at the controller's status.
const WAIT_SLICE_TICKS = timer.HZ;
/// How often a polling thread reads the controller's status.
const HEALTH_POLL_NS = 10 * std.time.ns_per_ms;

/// Sleep (or poll) with `q.lock` held until command `cid` is done: it
/// completed, or the controller was given up on (also for its timeout).
/// Returns its status.
fn waitFor(q: *Queue, cid: u16) u16 {
    const deadline = clock.nanos() + timeout_ms * std.time.ns_per_ms;
    var next_health = clock.nanos() + HEALTH_POLL_NS;
    while (!q.slots.isDone(cid)) {
        if (failed()) {
            failLocked(q, "");
            break;
        }
        if (interrupts_on) {
            const left_ms = (deadline -| clock.nanos()) / std.time.ns_per_ms;
            _ = q.waiters[cid].waitTimeout(&q.lock, @min(WAIT_SLICE_TICKS, timer.msToTicks(left_ms) + 1));
            if (q.slots.isDone(cid)) break;
        } else {
            q.lock.drop();
            std.atomic.spinLoopHint();
            q.lock.take();
        }
        reapLocked(q, false);
        if (q.slots.isDone(cid)) break;
        const now = clock.nanos();
        if (interrupts_on or now >= next_health) {
            next_health = now + HEALTH_POLL_NS;
            checkHealth(q);
            if (q.slots.isDone(cid)) break;
        }
        if (now >= deadline) failLocked(q, "a command timed out");
    }
    return q.slots.status[cid];
}

/// A free command ID on `q`, waiting for one if all are in flight.
/// `q.lock` is held.
fn takeSlot(q: *Queue) Error!u16 {
    while (true) {
        if (failed()) return error.Failed;
        if (q.slots.take()) |cid| {
            q.peak_in_flight = @max(q.peak_in_flight, q.slots.in_use);
            return cid;
        }
        if (interrupts_on) {
            // Each command in flight ends by its completion or the
            // controller's failure, which both wake this queue.
            _ = q.free_slot.waitTimeout(&q.lock, WAIT_SLICE_TICKS);
        } else {
            q.lock.drop();
            std.atomic.spinLoopHint();
            q.lock.take();
            reapLocked(q, false);
        }
    }
}

/// Submit `c` on `q` (its command ID is filled in) and wait for it to end.
/// Every return is after the controller is done with the command's
/// memory: it completed, or the controller can no longer touch memory.
fn execute(q: *Queue, c_in: cmd.Sqe) Error!void {
    const held = q.lock.acquire();
    defer q.lock.release(held);
    const cid = try takeSlot(q);
    var c = c_in;
    c.cdw0 = (c.cdw0 & 0xFFFF) | (@as(u32, cid) << 16);
    q.sq[q.sq_cursor.push()] = c;
    // The entry is written before the doorbell (x86 keeps stores in order,
    // also to uncached memory).
    if (!(build_options.is_test and hold_doorbell)) q.sq_db.* = q.sq_cursor.tail;
    const status = waitFor(q, cid);
    q.slots.release(cid);
    _ = q.free_slot.wakeOne();
    return switch (cmd.outcome(status)) {
        .ok => {},
        .out_of_range => error.OutOfRange,
        .read_only => error.ReadOnly,
        .aborted => error.Failed,
        .io_error => blk: {
            log.warn("command 0x{x:0>2} on queue {d} failed: status type {d}, code 0x{x:0>2}{s}", .{ c.cdw0 & 0xFF, q.id, cmd.statusType(status), cmd.statusCode(status), if (cmd.doNotRetry(status)) " (do not retry)" else "" });
            break :blk error.Io;
        },
    };
}

fn onAdminInterrupt(_: *idt.Frame) void {
    const held = admin.lock.acquire();
    defer admin.lock.release(held);
    reapLocked(&admin, true);
}

fn onIoInterrupt(_: *idt.Frame) void {
    if (!io_ready) return;
    const held = io.lock.acquire();
    defer io.lock.release(held);
    reapLocked(&io, true);
}

/// Wait up to CAP.TO for CSTS.RDY to equal `want`. Returns
/// `error.ControllerFatal` if the controller reports a fatal status while
/// it is to become ready, or `error.Timeout`.
fn waitReady(want: bool) !void {
    const deadline = clock.nanos() + ready_timeout_ms * std.time.ns_per_ms;
    while (true) {
        const csts = reg32(CSTS).*;
        if (csts == 0xFFFF_FFFF) return error.NoController;
        if (((csts & 1) != 0) == want) return;
        if (want and csts & 2 != 0) return error.ControllerFatal; // CSTS.CFS
        if (clock.nanos() > deadline) return error.Timeout;
        std.atomic.spinLoopHint();
    }
}

/// After a failed `init`: the controller off and away from memory.
fn abandon() void {
    pci.write16(device, 0x04, pci.read16(device, 0x04) & ~@as(u16, 1 << 2));
    if (regs != 0) reg32(CC).* = reg32(CC).* & ~@as(u32, 1);
    failed_flag.store(true, .release);
}

/// Initialize the NVMe controller `dev` (found by the caller with `pci.find`).
///
/// Enables bus mastering, maps the registers and doorbells, resets the
/// controller, sets up the admin queues and MSI-X, reads Identify
/// Controller (MDTS, the write cache) and Identify Namespace for
/// namespace 1 (`sector_count`, `sector_size`, checked: `nvme_cmd.parseNamespace`)
/// and creates I/O queue pair 1. Commands are polled for until
/// `useInterrupts`. On failure the controller is left disabled.
pub fn init(dev: pci.Device) !void {
    device = dev;
    pci.enableBusMaster(dev);
    errdefer abandon();
    const bar = pci.bar(dev, 0);
    const cap = @as(*volatile u64, @ptrFromInt(vmm.mapMmio(bar, 0x1000))).*;
    dstrd = @truncate(cap >> 32); // CAP.DSTRD
    if ((cap & 0xFFFF) + 1 < QSIZE) return error.QueueTooSmall; // CAP.MQES
    if ((cap >> 37) & 1 == 0) return error.NoNvmCommandSet; // CAP.CSS bit 0
    if ((cap >> 48) & 0xF != 0) return error.PageSizeUnsupported; // CAP.MPSMIN above 4 KiB
    ready_timeout_ms = cmd.readyTimeoutMs(cap);
    // The registers and the doorbells of the two queue pairs.
    regs = vmm.mapMmio(bar, cmd.doorbellOffset(1, true, dstrd) + 4);

    // Reset, then set up the admin queues while the controller is disabled.
    // One that is still becoming ready is let finish first (the
    // specification leaves turning it off then undefined).
    if (reg32(CC).* & 1 != 0) waitReady(true) catch {};
    reg32(CC).* = reg32(CC).* & ~@as(u32, 1);
    try waitReady(false);
    try makeQueue(&admin, 0);
    reg32(AQA).* = ((QSIZE - 1) << 16) | (QSIZE - 1); // queue sizes, zero-based
    reg64(ASQ).* = admin.sq_phys;
    reg64(ACQ).* = admin.cq_phys;
    // Enabled: 64-byte submission and 16-byte completion entries, 4 KiB
    // pages (MPS 0), the NVM command set, round robin.
    reg32(CC).* = 1 | (6 << 16) | (4 << 20);
    try waitReady(true);

    // MSI-X: the admin queue's completions on entry 0, the I/O queue's on
    // entry 1, both to this CPU.
    if (msix.find(dev)) |t| {
        if (t.size >= 2) {
            idt.register(ADMIN_VECTOR, onAdminInterrupt);
            idt.register(IO_VECTOR, onIoInterrupt);
            msix.route(t, 0, ADMIN_VECTOR, apic.id());
            msix.route(t, 1, IO_VECTOR, apic.id());
            msix.enable(t);
            have_msix = true;
        }
    }
    if (!have_msix) log.warn("no MSI-X with two vectors: completions are polled for", .{});

    const page = pmm.allocZeroed() orelse return error.OutOfMemory;
    defer pmm.free(page); // `execute` returns only when the controller is done with it
    const id: *const [4096]u8 = pmm.physToVirt(page)[0..4096];
    try execute(&admin, .{ .cdw0 = cmd.admin.identify, .nsid = 0, .prp1 = page, .cdw10 = 1 }); // CNS 1: the controller
    const ctrl = try cmd.parseController(id);
    try execute(&admin, .{ .cdw0 = cmd.admin.identify, .nsid = 1, .prp1 = page, .cdw10 = 0 }); // CNS 0: namespace 1
    const ns = try cmd.parseNamespace(id);
    sector_count = ns.blocks;
    sector_size = ns.block_size;
    max_blocks = cmd.maxBlocks(ctrl.max_transfer, ns.block_size);
    volatile_cache = ctrl.volatile_cache;

    // I/O queue pair 1: completion queue first (physically contiguous,
    // with its interrupt on vector 1 if there is MSI-X), then the
    // submission queue that uses it.
    try makeQueue(&io, 1);
    const irq: u32 = if (have_msix) (1 << 16) | (1 << 1) else 0; // IV 1, IEN
    try execute(&admin, .{ .cdw0 = cmd.admin.create_cq, .nsid = 0, .prp1 = io.cq_phys, .cdw10 = ((QSIZE - 1) << 16) | 1, .cdw11 = irq | 1 });
    try execute(&admin, .{ .cdw0 = cmd.admin.create_sq, .nsid = 0, .prp1 = io.sq_phys, .cdw10 = ((QSIZE - 1) << 16) | 1, .cdw11 = (1 << 16) | 1 });
    io_ready = true;

    log.info("{d} sectors of {d} bytes ({d} MiB); up to {d} KiB a command; {s}write cache", .{
        sector_count,                           sector_size, (std.math.mul(u64, sector_count, sector_size) catch std.math.maxInt(u64)) >> 20,
        @as(u64, max_blocks) * sector_size / 1024, if (volatile_cache) "" else "no ",
    });
}

/// From now on a thread sleeps until its command's interrupt instead of
/// polling (if the controller has MSI-X). Called once the timer runs:
/// the waits have a timeout.
pub fn useInterrupts() void {
    if (!have_msix or regs == 0) return;
    interrupts_on = true;
    log.info("completions by interrupt (vectors {d} and {d})", .{ ADMIN_VECTOR, IO_VECTOR });
}

pub const IoStats = struct { by_interrupt: u64 = 0, by_waiter: u64 = 0, peak_in_flight: u16 = 0 };

/// The I/O queue so far: completions taken by its interrupt and by the
/// threads waiting for them, and the most commands in flight at once.
pub fn ioStats() IoStats {
    if (!io_ready) return .{};
    const held = io.lock.acquire();
    defer io.lock.release(held);
    return .{ .by_interrupt = io.by_interrupt, .by_waiter = io.by_waiter, .peak_in_flight = io.peak_in_flight };
}

/// Start counting `IoStats.peak_in_flight` again (tests).
pub fn resetPeakInFlight() void {
    if (!io_ready) return;
    const held = io.lock.acquire();
    defer io.lock.release(held);
    io.peak_in_flight = @intCast(io.slots.in_use);
}

/// True while the controller may read and write memory (its PCI command
/// register's bus-master bit).
pub fn busMastering() bool {
    return pci.read16(device, 0x04) & (1 << 2) != 0;
}

/// The kernel's page tables, as `nvme_cmd.buildPrps` looks pages up: a
/// page the controller is to write to must be writable.
const KernelPages = struct {
    writable: bool,

    pub fn phys(p: KernelPages, virt: u64) ?u64 {
        if (!vmm.permits(vmm.kernel_root, virt, p.writable, false)) return null;
        return vmm.translate(vmm.kernel_root, virt);
    }
};

const Op = enum { read, write };

/// Read `count` sectors starting at `lba` from namespace 1 into `buf`,
/// which is exactly `count * sector_size` bytes of kernel memory; at most
/// `max_blocks` sectors. Sleeps until the command is done.
pub fn read(lba: u64, count: u32, buf: []u8) Error!void {
    return transfer(.read, lba, count, @intFromPtr(buf.ptr), buf.len);
}

/// Write `data` (exactly `count * sector_size` bytes of kernel memory) to
/// `count` sectors from `lba`; as `read`. The data may sit in the
/// controller's write cache until `flush`.
pub fn write(lba: u64, count: u32, data: []const u8) Error!void {
    return transfer(.write, lba, count, @intFromPtr(data.ptr), data.len);
}

/// Return when everything written is on the medium: a Flush command, if
/// the controller has a volatile write cache.
pub fn flush() Error!void {
    if (!io_ready) return error.Failed;
    if (!volatile_cache) return;
    _ = flushes.fetchAdd(1, .monotonic);
    return execute(&io, .{ .cdw0 = cmd.io.flush, .nsid = 1 });
}

fn transfer(op: Op, lba: u64, count: u32, addr: usize, len: usize) Error!void {
    if (!io_ready) return error.Failed;
    if (count == 0 or count > max_blocks) return error.BadRequest;
    if (len != @as(u64, count) * sector_size) return error.BadRequest;
    if (addr < vmm.KERNEL_BASE) return error.BadRequest;
    if (addr % 4 != 0) return bounced(op, lba, count, addr);
    return direct(op, lba, count, addr, len);
}

/// The command for `count` sectors at `lba` with data pointer `prps`.
fn rw(op: Op, lba: u64, count: u32, prp1: u64, prp2: u64) cmd.Sqe {
    return .{
        .cdw0 = if (op == .read) cmd.io.read else cmd.io.write,
        .nsid = 1,
        .prp1 = prp1,
        .prp2 = prp2,
        .cdw10 = @truncate(lba),
        .cdw11 = @truncate(lba >> 32),
        .cdw12 = count - 1, // zero-based
    };
}

/// One command straight to and from the caller's pages.
fn direct(op: Op, lba: u64, count: u32, addr: usize, len: usize) Error!void {
    var list_phys: u64 = 0;
    var list: []u64 = &.{};
    if (cmd.needsList(addr, len)) {
        list_phys = pmm.alloc() orelse return error.OutOfMemory;
        list = @as([*]u64, @ptrCast(@alignCast(pmm.physToVirt(list_phys))))[0 .. cmd.PAGE / 8];
    }
    // After the command: `execute` returns once the controller is done with it.
    defer if (list_phys != 0) pmm.free(list_phys);
    const prps = cmd.buildPrps(addr, len, KernelPages{ .writable = op == .read }, list, list_phys) catch return error.BadRequest;
    return execute(&io, rw(op, lba, count, prps.prp1, prps.prp2));
}

/// Through a bounce page, a page at a time: for a buffer that does not
/// start on a multiple of four bytes.
fn bounced(op: Op, lba: u64, count: u32, addr: usize) Error!void {
    const page = pmm.alloc() orelse return error.OutOfMemory;
    defer pmm.free(page);
    const bounce = pmm.physToVirt(page);
    const per: u32 = @intCast(cmd.PAGE / sector_size);
    var done: u32 = 0;
    while (done < count) {
        const n = @min(count - done, per);
        const bytes = @as(usize, n) * sector_size;
        const at: [*]u8 = @ptrFromInt(addr + @as(usize, done) * sector_size);
        if (op == .write) @memcpy(bounce[0..bytes], at[0..bytes]);
        try execute(&io, rw(op, lba + done, n, page, 0));
        if (op == .read) @memcpy(at[0..bytes], bounce[0..bytes]);
        done += n;
    }
}
