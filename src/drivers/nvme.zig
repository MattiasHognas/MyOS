//! NVMe driver: one admin queue pair, an I/O queue pair per CPU,
//! namespace 1.
//!
//! **Queues.** A CPU submits to its own I/O queue pair (CPU i to queue
//! i, `nvme_cmd.queueForCpu`): one per CPU up to the number the
//! controller grants (Set Features, Number of Queues) and at most
//! `nvme_cmd.MAX_IO_QUEUES`, shared round again on a machine with more
//! CPUs. Each queue's completions interrupt through an MSI-X entry of its
//! own, sent to the queue's CPU, where the table has enough entries; with
//! fewer, queues share entries (`nvme_cmd.vectorEntry`), and with one,
//! the admin queue's. Until the other CPUs are up (`spreadInterrupts`)
//! every entry goes to the boot CPU.
//!
//! **Commands in flight.** A queue pair has 64 entries and up to 63
//! commands in flight, each under a command ID of its own
//! (`nvme_cmd.Slots`): a thread takes an ID, puts its command in the
//! submission queue, rings the doorbell and sleeps until the completion
//! with that ID has come, so threads do not wait for each other's I/O.
//! With one fewer command than entries neither queue can fill. A queue's
//! state is behind its spinlock (`nvme_queue` in `docs/locking.md`),
//! never held across a sleep, and never two queues' at once.
//!
//! **Completions by interrupt.** The handler of a CPU takes the new
//! completions of the queues whose interrupts go to it and wakes the
//! threads whose commands they end; that is all it does. Until
//! `useInterrupts` (once the timer runs, the waits need it), and on a
//! controller without MSI-X, the issuing thread polls instead: at boot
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
//! bounce page, a page at a time, its pages looked up the same way.
//! Buffers must be kernel memory: a user page could be unmapped while the
//! controller writes to it.
//!
//! **Errors and recovery** (as Linux does it; only the ABI binds, and
//! there is none here: what a caller sees is the block layer's errors).
//! A status is decided by `nvme_cmd.decide`: success; a status with Do
//! Not Retry fails the request; any other is sent again, up to
//! `nvme_cmd.MAX_RETRIES` times, and only then fails it. So a request
//! fails once, with one error, or not at all: an error the driver gets
//! past never reaches the page cache and the filesystems, which keep an
//! error once they have seen it.
//!
//! A command that does not complete in `timeout_ms` (30 s, Linux's I/O
//! timeout) is aborted (an Abort command for it) and given as long again;
//! if it still has not completed, or an admin command takes longer than
//! `admin_timeout_ms` (60 s, Linux's), or the controller reports a fatal
//! status (CSTS.CFS), stops being ready, or posts a completion for a
//! command not in flight, the controller is reset (`recover`):
//!
//!  1. Bus mastering off, read back: from here the controller can no
//!     longer write to memory, and whatever it wrote before has landed.
//!     CC.EN cleared.
//!  2. Each queue, under its lock: the completions that did land are
//!     taken as usual; every command still in flight is ended with
//!     `DRIVER_RESET` and its thread woken; the completion queue is
//!     zeroed and both cursors start again.
//!  3. CSTS.RDY clear; bus mastering on; the admin queue programmed and
//!     the controller enabled; namespace 1 identified again and checked
//!     unchanged; Set Features and the same I/O queues created again.
//!
//! A thread whose command ended with `DRIVER_RESET` sends it again, once
//! the controller is live, as a retry; no command is started while it is
//! being reset. A command thus ends exactly once in every incarnation it
//! is sent in: by its completion (taken once: its ID is in flight until
//! its thread has read the status) or by the reset, never both, as the
//! reset ends only what is still in flight after the controller can no
//! longer complete anything. What the controller did of a command it
//! never completed (a write, perhaps done) is done again in full: reads
//! and writes are the same when repeated, and the callers never have two
//! writes to the same blocks in flight at once (the page cache writes a
//! page back once at a time). A Flush sent again after the reset covers
//! the writes completed before it, which a controller reset does not
//! take from the controller's cache. Only a reset that fails (the
//! controller does not come back ready, a command of the reset itself
//! fails or times out) gives the controller up: bus mastering off, CC.EN
//! cleared, every command in flight and every later one fails
//! (`error.Failed`), and the memory it was given can be reused because it
//! can no longer write to it. So does a controller that no longer answers
//! at all (CSTS all ones). Only after that does a waiting thread return,
//! so a buffer is never given back while the controller may still write
//! to it.
//!
//! The hardware-independent half (command layout, PRP lists, Identify
//! data, queue arithmetic, command IDs, status codes, the retry policy,
//! the queues and vectors for the CPUs) is `nvme_cmd.zig`. The block layer
//! sees the disk through `nvme_block.zig`.

const std = @import("std");
const build_options = @import("build_options");

const apic = @import("../arch/x86_64/apic.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const idt = @import("../arch/x86_64/idt.zig");
const percpu = @import("../arch/x86_64/percpu.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const pmm = @import("../kernel/pmm.zig");
const clock = @import("../kernel/clock.zig");
const timer = @import("../kernel/timer.zig");
const SpinLock = @import("../kernel/sync/spinlock.zig").SpinLock;
const WaitQueue = @import("../kernel/sync/wait_queue.zig").WaitQueue;
const msix = @import("msix.zig");
const pci = @import("pci.zig");
const driver = @import("driver.zig");
const nvme_block = @import("nvme_block.zig");
const disks = @import("../kernel/block/disks.zig");
const cmd = @import("nvme_cmd.zig");
const blk = @import("../kernel/block/device.zig");
const thread = @import("../kernel/thread.zig");

const log = std.log.scoped(.nvme);

/// The interrupt vectors: MSI-X entry 0 (the admin queue, and every queue
/// where there is no other entry), and the entries of the I/O queues.
/// The same vector on every CPU: the handler looks at the queues whose
/// interrupts go to the CPU it runs on.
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
    /// The controller failed the command, and sending it again did not
    /// help or was not allowed.
    Io,
    /// The controller has been given up on (`failed`).
    Failed,
    /// No page for a PRP list or a bounce page.
    OutOfMemory,
};

/// No first block: a command that is not a read or a write.
const NO_TAG = std.math.maxInt(u64);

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
    /// The MSI-X entry its completions interrupt through, and the CPU
    /// (number) that entry goes to, whose interrupt handler takes them.
    /// `irq_cpu` is read by the handler without the lock.
    msix_entry: u16 = 0,
    irq_cpu: u32 = 0,
    /// The first block of each command in flight that reads or writes
    /// (`NO_TAG` for others): what the test kernel's faults are aimed by.
    tag: [SLOTS]u64 = @splat(NO_TAG),
    /// Commands submitted on it.
    commands: u64 = 0,
    /// Completions taken by the interrupt handler, and by a waiting
    /// thread (polling, or after a wait that ran out first).
    by_interrupt: u64 = 0,
    by_waiter: u64 = 0,
    /// The command of each ID that `startPages` started (nobody waits for
    /// it), and those that ended and are to be told once the lock is let
    /// go (`unlockQueue`).
    started: [SLOTS]?*Started = @splat(null),
    ended: ?*Started = null,
};

/// True once the controller is up and its disk is on its way to being
/// registered: what the boot code and the tests ask.
pub var ready = false;
/// A controller was given to `probe` already.
var probed = false;

var regs: usize = 0;
var device: pci.Device = undefined;
var dstrd: u4 = 0;
var ready_timeout_ms: u64 = 500;
var admin: Queue = undefined;
var io_queues: [cmd.MAX_IO_QUEUES]Queue = undefined;
/// The I/O queues made (`io_queues[0..io_count]`); set once, at `init`.
var io_count: u16 = 0;
/// The I/O queues exist (the interrupt handler may look at them).
var io_ready: bool = false;
var msix_table: ?msix.Table = null;
/// Waits sleep until an interrupt instead of polling (`useInterrupts`).
var interrupts_on: bool = false;
var volatile_cache: bool = false;
/// Namespace 1 as `init` found it; a reset checks it is still so.
var namespace: cmd.Namespace = .{ .blocks = 0, .block_size = 0 };

/// Where the controller stands. Commands are started only while it is
/// `live`; while it is `resetting` only the reset's own.
const State = enum(u8) { live, resetting, failed };
var state: std.atomic.Value(State) = .init(.live);
/// Counts the resets begun. A thread that saw generation g when it
/// submitted knows a reset since then has ended its command.
var generation: std.atomic.Value(u32) = .init(0);

/// Why the controller is to be reset or given up on.
const Why = enum(u8) {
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
/// A problem seen where nothing can be done about it (the interrupt
/// handler, a waiting thread holding a queue's lock): the next thread
/// that can resets the controller (`recover`), or gives it up.
var wanted: std.atomic.Value(Why) = .init(.none);
/// Threads waiting for a reset to end; under `admin.lock`.
var reset_done: WaitQueue = .{};

/// Logical block size of namespace 1, in bytes. Valid after `init`.
pub var sector_size: u32 = 512;
/// Number of logical blocks in namespace 1. Valid after `init`.
pub var sector_count: u64 = 0;
/// The most blocks one command moves (MDTS, at most 2 MiB). Valid after `init`.
pub var max_blocks: u32 = 1;
/// The controller's model number, trimmed (`nvme_cmd.modelText`), for the
/// block device. Valid after `init`.
pub var model: []const u8 = "";
var model_buf: [40]u8 = @splat(' ');
/// How long an I/O command may take before it is aborted, and as long
/// again before the controller is reset: Linux's default
/// (`nvme_core.io_timeout`). Tests lower it.
pub var timeout_ms: u64 = 30_000;
/// The same for admin commands, which go straight to a reset: Linux's
/// (`nvme_core.admin_timeout`). Tests lower it.
pub var admin_timeout_ms: u64 = 60_000;
/// Test kernel only: put I/O commands in the submission queue without
/// ringing its doorbell, so they never start (until another command's
/// doorbell, or the reset, which drops them).
pub var hold_doorbell: bool = false;
/// Test kernel only: a reset fails after the controller has stopped, as
/// if it did not come back.
pub var fail_reinit: bool = false;
/// Test kernel only: the next reset turns `hold_doorbell` off (`resetNow`).
var hold_ends_at_reset: bool = false;
/// The most I/O queue pairs there are (`nvme_cmd.MAX_IO_QUEUES`).
pub const max_io_queues = cmd.MAX_IO_QUEUES;
/// Flush commands sent.
pub var flushes: std.atomic.Value(u64) = .init(0);
/// Writes sent with Force Unit Access (`writeFua`, `writePagesFua`).
pub var fua_writes: std.atomic.Value(u64) = .init(0);
/// Commands sent again (`nvme_cmd.decide`), Abort commands sent,
/// controller resets, and requests failed (each counted once, with the
/// error its caller got).
pub var retries: std.atomic.Value(u64) = .init(0);
pub var aborts: std.atomic.Value(u64) = .init(0);
pub var resets: std.atomic.Value(u64) = .init(0);
pub var failures: std.atomic.Value(u64) = .init(0);

/// Commands in flight on all queues, and the most there were at once.
var in_flight: std.atomic.Value(u32) = .init(0);
var peak_in_flight: std.atomic.Value(u32) = .init(0);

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
    return state.load(.acquire) == .failed;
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

/// The admin queue and the I/O queues made.
fn queueCount() usize {
    return 1 + @as(usize, if (io_ready) io_count else 0);
}

fn queueAt(i: usize) *Queue {
    return if (i == 0) &admin else &io_queues[i - 1];
}

/// Note a problem to be dealt with (`wanted`); the first reason stays.
fn want(why: Why) void {
    _ = wanted.cmpxchgStrong(.none, why, .acq_rel, .acquire);
}

/// Take the new completions of `q`: a command `startPages` started ends
/// (or is sent again: `completedLocked`), and the threads whose commands
/// they end are woken. `q.lock` is held; what ended is told once it is
/// let go (`unlockQueue`). A completion for a command that is not in
/// flight asks for a reset, and wakes every thread waiting on `q` to do it.
fn reapLocked(q: *Queue, by_interrupt: bool) void {
    if (failed()) return; // its queues are not looked at any more
    const r = cmd.reap(q.cq[0..QSIZE], &q.cq_cursor, &q.slots, q.id);
    if (r.consumed != 0) q.cq_db.* = q.cq_cursor.head;
    var done = r.completed;
    if (build_options.is_test) done = injectFaults(q, done);
    const n = @popCount(done);
    if (by_interrupt) q.by_interrupt += n else q.by_waiter += n;
    var it = done;
    while (it != 0) : (it &= it - 1) {
        const cid: u16 = @ctz(it);
        if (q.started[cid]) |s| {
            completedLocked(q, s, cid);
            done &= ~(@as(u64, 1) << @intCast(cid));
        }
    }
    wakeSet(q, done);
    if (r.bad) {
        want(.bad_completion);
        wakeSet(q, busySet(q));
    }
}

/// Wake the threads waiting for the command IDs in `set`.
fn wakeSet(q: *Queue, set_in: u64) void {
    var set = set_in;
    while (set != 0) : (set &= set - 1) _ = q.waiters[@ctz(set)].wakeAll();
}

/// The command IDs in flight on `q`.
fn busySet(q: *const Queue) u64 {
    var set: u64 = 0;
    for (q.slots.state, 0..) |st, i| {
        if (st == .busy) set |= @as(u64, 1) << @intCast(i);
    }
    return set;
}

/// End every command in flight on `q` with `status`, `q.lock` held: those
/// `startPages` started kept to be sent again or failed
/// (`takeStartedLocked`), the threads of the others woken, and those
/// waiting for a command ID.
fn endAllLocked(q: *Queue, status: u16) void {
    takeStartedLocked(q, status);
    wakeSet(q, q.slots.finishAll(status));
    _ = q.free_slot.wakeAll();
}

/// Bus mastering off in the PCI command register, read back: the write
/// has reached the device, and whatever it wrote to memory before has
/// landed (a read's completion does not pass the device's earlier
/// writes). Configuration space is not touched by anyone else after boot.
fn stopDma() void {
    pci.write16(device, 0x04, pci.read16(device, 0x04) & ~@as(u16, 1 << 2));
    _ = pci.read16(device, 0x04);
}

/// What CSTS says is wrong with the controller, or `.none`.
fn healthProblem() Why {
    return switch (cmd.health(reg32(CSTS).*)) {
        .ready => .none,
        .not_ready => .not_ready,
        .fatal => .fatal,
        .gone => .gone,
    };
}

/// How long a thread sleeps at most before it looks at the queue itself
/// (an interrupt that never came) and at the controller's status.
const WAIT_SLICE_TICKS = timer.HZ;
/// How often a polling thread reads the controller's status.
const HEALTH_POLL_NS = 10 * std.time.ns_per_ms;

const Wait = enum {
    /// The command ended (completed, or ended by a reset or the controller
    /// given up).
    done,
    /// Its time ran out.
    timed_out,
    /// The controller is to be reset (`wanted`).
    broken,
};

/// Sleep (or poll) with `q.lock` held until command `cid` is done, its
/// `deadline` (`clock.nanos`) passes, or the controller is found broken.
/// `in_reset`: a command of the reset itself, which is waited for while
/// the controller is being reset; others do not time out then (the reset
/// ends them).
fn waitFor(q: *Queue, cid: u16, deadline: u64, in_reset: bool) Wait {
    var next_health = clock.nanos() + HEALTH_POLL_NS;
    while (!q.slots.isDone(cid)) {
        const st = state.load(.acquire);
        if (st == .failed) {
            endAllLocked(q, cmd.DRIVER_ABORTED); // (`giveUp` has, or is about to)
            break;
        }
        const looking = in_reset or st == .live;
        if (looking and !in_reset and wanted.load(.acquire) != .none) return .broken;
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
        if (looking and (interrupts_on or now >= next_health)) {
            next_health = now + HEALTH_POLL_NS;
            const problem = healthProblem();
            if (problem != .none) {
                want(problem);
                return .broken;
            }
        }
        if (looking and now >= deadline) return .timed_out;
    }
    return .done;
}

/// A free command ID on `q`, waiting for one if all are in flight; null
/// if no command may be started now (the controller is being reset or
/// was given up, or is to be reset). `q.lock` is held.
fn takeSlot(q: *Queue, in_reset: bool) ?u16 {
    while (true) {
        const st = state.load(.acquire);
        if (st == .failed) return null;
        if (!in_reset and (st != .live or wanted.load(.acquire) != .none)) return null;
        if (q.slots.take()) |cid| return cid;
        if (interrupts_on) {
            // Each command in flight ends by its completion, a reset or
            // the controller given up, which all wake this queue.
            _ = q.free_slot.waitTimeout(&q.lock, WAIT_SLICE_TICKS);
        } else {
            q.lock.drop();
            std.atomic.spinLoopHint();
            q.lock.take();
            reapLocked(q, false);
        }
    }
}

/// The status and DW0 a command ended with.
const Ended = struct { status: u16, result: u32 };

/// Send `c_in` once on `q` (its command ID filled in) and wait until it
/// has ended, dealing with its timeout (abort, then reset) and with a
/// broken controller (reset) on the way. Returns null if it could not be
/// started (the controller is not live); else every return is after the
/// controller is done with the command's memory: it completed, or a reset
/// or the controller given up ended it, when it can no longer touch memory.
fn attempt(q: *Queue, c: *const cmd.Sqe, in_reset: bool) ?Ended {
    const held = q.lock.acquire();
    defer unlockQueue(q, held);
    const cid = takeSlot(q, in_reset) orelse return null;
    const gen = generation.load(.acquire);
    submit(q, c, cid);
    const limit_ms = if (q.id == 0) admin_timeout_ms else timeout_ms;
    var abort_sent = false;
    while (true) {
        const w = waitFor(q, cid, clock.nanos() + limit_ms * std.time.ns_per_ms, in_reset);
        if (w == .done) break;
        stalled(q, cid, w, in_reset, gen, &abort_sent);
    }
    return finish(q, cid);
}

/// Put `c_in` in `q` under command ID `cid` and ring the doorbell;
/// `q.lock` is held. (Apart from `attempt`, so that its frame is not on
/// the stack while the thread waits.)
noinline fn submit(q: *Queue, c_in: *const cmd.Sqe, cid: u16) void {
    const now_in_flight = in_flight.fetchAdd(1, .monotonic) + 1;
    _ = peak_in_flight.fetchMax(now_in_flight, .monotonic);
    resubmit(q, c_in, cid);
}

/// `submit` of a command whose ID is in flight already: sent again under
/// it (`completedLocked`).
fn resubmit(q: *Queue, c_in: *const cmd.Sqe, cid: u16) void {
    var c = c_in.*;
    c.cdw0 = (c.cdw0 & 0xFFFF) | (@as(u32, cid) << 16);
    q.tag[cid] = tagOf(c);
    q.sq[q.sq_cursor.push()] = c;
    q.commands += 1;
    // The entry is written before the doorbell (x86 keeps stores in order,
    // also to uncached memory).
    if (!(build_options.is_test and hold_doorbell and q.id != 0)) q.sq_db.* = q.sq_cursor.tail;
}

/// Command `cid` on `q`, sent in generation `gen`, has not ended: its
/// time ran out, or the controller is broken (`w`). With `q.lock` held,
/// which is let go for what is done here; the command keeps its ID, ended
/// by its completion or by what is done here. The first timeout of an
/// I/O command sends an Abort; after that, or for an admin command or a
/// broken controller, the controller is reset; a command of the reset
/// itself gives it up.
noinline fn stalled(q: *Queue, cid: u16, w: Wait, in_reset: bool, gen: u32, abort_sent: *bool) void {
    q.lock.drop();
    defer q.lock.take();
    if (in_reset) {
        giveUp(if (w == .timed_out) .admin_timeout else wanted.load(.acquire));
    } else if (w == .timed_out and q.id != 0 and !abort_sent.*) {
        abort_sent.* = true;
        abort(q.id, cid);
    } else {
        recover(gen, if (w == .broken) .none else if (q.id == 0) .admin_timeout else .timeout);
    }
}

/// Read how command `cid` on `q` ended and give its ID back; `q.lock` is held.
fn finish(q: *Queue, cid: u16) Ended {
    const ended: Ended = .{ .status = q.slots.status[cid], .result = q.slots.result[cid] };
    q.slots.release(cid);
    _ = in_flight.fetchSub(1, .monotonic);
    _ = q.free_slot.wakeOne();
    return ended;
}

/// The first block of a read or a write, else `NO_TAG`.
fn tagOf(c: cmd.Sqe) u64 {
    const op: u8 = @truncate(c.cdw0);
    if (op != cmd.io.read and op != cmd.io.write) return NO_TAG;
    return @as(u64, c.cdw11) << 32 | c.cdw10;
}

/// Ask the controller to abort command `cid` of queue `qid`, which has
/// timed out. Whether it did is seen in the command's own completion
/// (Command Abort Requested), or in its time running out again.
fn abort(qid: u16, cid: u16) void {
    _ = aborts.fetchAdd(1, .monotonic);
    if (build_options.is_test and lost_command.load(.acquire) == lostKey(qid, cid)) _ = lost_aborts.fetchAdd(1, .monotonic);
    log.warn("command {d} on queue {d} timed out after {d} ms: aborting it", .{ cid, qid, timeout_ms });
    _ = execute(.admin, .{ .cdw0 = cmd.admin.abort, .nsid = 0, .cdw10 = qid | (@as(u32, cid) << 16) }) catch {};
}

/// Where a command goes: the admin queue, the calling CPU's I/O queue, or
/// the admin queue as part of a reset (started while the controller is
/// not live, never sent again).
const Target = enum { admin, io, reset };

/// The calling CPU's I/O queue, and which of `io_queues` it is.
fn ioQueue() *Queue {
    return &io_queues[ioQueueIndex()];
}

fn ioQueueIndex() u16 {
    const flags = cpu.saveAndDisableInterrupts();
    const id: u32 = if (percpu.currentIfReady()) |c| c.id else 0;
    cpu.restoreInterrupts(flags);
    return @intCast(cmd.queueForCpu(id, io_count));
}

/// Send `c` to `target` and wait for it to end, sending it again while
/// its status allows (`nvme_cmd.decide`). Returns the completion's DW0.
fn execute(target: Target, c: cmd.Sqe) Error!u32 {
    return executeAgain(target, c, if (target == .reset) cmd.MAX_RETRIES else 0);
}

/// `execute` of a command that was sent `sent_before` times already.
fn executeAgain(target: Target, c: cmd.Sqe, sent_before: u8) Error!u32 {
    var sent_again: u8 = sent_before;
    while (true) {
        if (target != .reset) try awaitLive();
        const q = if (target == .io) ioQueue() else &admin;
        const ended = attempt(q, &c, target == .reset) orelse {
            if (target == .reset) return error.Failed;
            continue; // not started: wait for the controller
        };
        if (try judge(&c, q.id, ended.status, &sent_again)) {
            return ended.result;
        }
    }
}

/// What becomes of a command that ended with `status` after it was sent
/// again `sent_again.*` times: true if it is done, false (counting the
/// try) if it is to be sent again, or the request's error. (Apart from
/// `execute`, whose frame is on the stack while the thread waits.)
noinline fn judge(c: *const cmd.Sqe, qid: u16, status: u16, sent_again: *u8) Error!bool {
    switch (cmd.decide(status, sent_again.*)) {
        .done => return true,
        .retry => {
            sent_again.* += 1;
            _ = retries.fetchAdd(1, .monotonic);
            return false;
        },
        .fail => return failure(c, qid, status),
    }
}

/// The error a request gets for a command that failed with `status`
/// (counted in `failures`: once per failed request).
noinline fn failure(c: *const cmd.Sqe, qid: u16, status: u16) Error {
    _ = failures.fetchAdd(1, .monotonic);
    return switch (cmd.outcome(status)) {
        .ok => unreachable,
        .out_of_range => error.OutOfRange,
        .read_only => error.ReadOnly,
        .aborted => error.Failed,
        .io_error => blk: {
            log.warn("command 0x{x:0>2} on queue {d} failed: status type {d}, code 0x{x:0>2}{s}", .{ c.cdw0 & 0xFF, qid, cmd.statusType(status), cmd.statusCode(status), if (cmd.doNotRetry(status)) " (do not retry)" else "" });
            break :blk error.Io;
        },
    };
}

/// Return once commands may be started: the controller is live, after
/// waiting for a reset that is under way and doing one that is wanted.
/// `error.Failed` if it has been given up.
fn awaitLive() Error!void {
    while (true) {
        switch (state.load(.acquire)) {
            .failed => return error.Failed,
            .live => {
                if (wanted.load(.acquire) == .none) return;
                recover(generation.load(.acquire), .none);
            },
            .resetting => awaitReset(),
        }
    }
}

/// Sleep until the reset under way has ended (or given the controller up).
fn awaitReset() void {
    const held = admin.lock.acquire();
    defer admin.lock.release(held);
    while (state.load(.acquire) == .resetting) {
        if (interrupts_on) {
            _ = reset_done.waitTimeout(&admin.lock, WAIT_SLICE_TICKS);
        } else {
            admin.lock.drop();
            std.atomic.spinLoopHint();
            admin.lock.take();
        }
    }
}

/// Reset the controller (see the file's comment) for a command sent in
/// generation `gen_seen` that ran out of time (`why`), or for what is
/// `wanted`. No lock held. Only one thread resets; the others wait for it.
/// A reset begun since `gen_seen` has ended the command already, so none
/// is done for it unless something else is wanted too. Returns when the
/// controller is live again or given up.
fn recover(gen_seen: u32, why: Why) void {
    if (state.cmpxchgStrong(.live, .resetting, .acq_rel, .acquire) != null) {
        awaitReset();
        return;
    }
    const problem = wanted.load(.acquire);
    if (problem == .none and generation.load(.acquire) != gen_seen) {
        endReset();
        return;
    }
    _ = generation.fetchAdd(1, .acq_rel);
    const reason = if (problem != .none) problem else why;
    if (reason == .gone) return giveUp(reason);
    _ = resets.fetchAdd(1, .monotonic);
    log.warn("resetting the controller: {s}", .{reason.text()});
    reset() catch |e| {
        log.err("the controller's reset failed: {s}", .{@errorName(e)});
        return giveUp(reason);
    };
    log.info("the controller is back; commands in flight are sent again", .{});
    endReset();
}

/// The controller is live again: wake those waiting for it.
fn endReset() void {
    state.store(.live, .release);
    const held = admin.lock.acquire();
    defer admin.lock.release(held);
    _ = reset_done.wakeAll();
}

/// The reset itself, `state` being `resetting` (steps 1 to 3 of the
/// file's comment).
fn reset() !void {
    stopDma();
    reg32(CC).* = reg32(CC).* & ~@as(u32, 1);
    for (0..queueCount()) |i| {
        const q = queueAt(i);
        const held = q.lock.acquire();
        defer unlockQueue(q, held);
        reapLocked(q, false); // what did complete, before the controller stopped
        if (build_options.is_test) lostEndedByReset(q);
        endAllLocked(q, cmd.DRIVER_RESET);
        @memset(@as([*]u8, @ptrCast(@volatileCast(q.cq)))[0..cmd.PAGE], 0);
        q.sq_cursor = .{ .size = QSIZE };
        q.cq_cursor = .{ .size = QSIZE };
    }
    wanted.store(.none, .release);
    if (build_options.is_test and hold_ends_at_reset) {
        hold_doorbell = false;
        hold_ends_at_reset = false;
    }
    try waitReady(false);
    if (build_options.is_test and fail_reinit) return error.TestFailure;
    pci.enableBusMaster(device);
    try enable();
    const page = pmm.allocZeroed() orelse return error.OutOfMemory;
    defer pmm.free(page); // `execute` returns only when the controller is done with it
    _ = try execute(.reset, identifyNamespace(page));
    const ns = try cmd.parseNamespace(pmm.physToVirt(page)[0..4096]);
    if (ns.blocks != namespace.blocks or ns.block_size != namespace.block_size) return error.NamespaceChanged;
    if (try makeIoQueues(.reset, io_count) != io_count) return error.FewerQueues;
    // What the reset ended of the commands nobody waits for, sent again
    // before anything else can be started.
    resendAll();
}

/// Give the controller up (see the file's comment), holding no lock: stop
/// it from touching memory, then end every command in flight and wake
/// every thread waiting.
fn giveUp(why: Why) void {
    if (state.swap(.failed, .acq_rel) != .failed) {
        stopDma();
        reg32(CC).* = reg32(CC).* & ~@as(u32, 1);
        log.err("controller given up on: {s}; nvme0n1 fails every request from now on", .{why.text()});
    }
    for (0..queueCount()) |i| {
        const q = queueAt(i);
        const held = q.lock.acquire();
        defer unlockQueue(q, held);
        endAllLocked(q, cmd.DRIVER_ABORTED);
    }
    failResends();
    const held = admin.lock.acquire();
    defer admin.lock.release(held);
    _ = reset_done.wakeAll();
}

/// The interrupt of one or more queues, on the CPU their MSI-X entry
/// points at: take the completions of each queue whose interrupt comes
/// here.
fn onInterrupt(_: *idt.Frame) void {
    const me = percpu.current().id;
    for (0..queueCount()) |i| {
        const q = queueAt(i);
        if (@atomicLoad(u32, &q.irq_cpu, .acquire) != me) continue;
        const held = q.lock.acquire();
        defer unlockQueue(q, held);
        reapLocked(q, true);
    }
}

/// Wait up to CAP.TO for CSTS.RDY to equal `want_ready`. Returns
/// `error.ControllerFatal` if the controller reports a fatal status while
/// it is to become ready, or `error.Timeout`.
fn waitReady(want_ready: bool) !void {
    const deadline = clock.nanos() + ready_timeout_ms * std.time.ns_per_ms;
    while (true) {
        const csts = reg32(CSTS).*;
        if (csts == 0xFFFF_FFFF) return error.NoController;
        if (((csts & 1) != 0) == want_ready) return;
        if (want_ready and csts & 2 != 0) return error.ControllerFatal; // CSTS.CFS
        if (clock.nanos() > deadline) return error.Timeout;
        std.atomic.spinLoopHint();
    }
}

/// Program the admin queue into the disabled controller and enable it:
/// 64-byte submission and 16-byte completion entries, 4 KiB pages
/// (MPS 0), the NVM command set, round robin.
fn enable() !void {
    reg32(AQA).* = ((QSIZE - 1) << 16) | (QSIZE - 1); // queue sizes, zero-based
    reg64(ASQ).* = admin.sq_phys;
    reg64(ACQ).* = admin.cq_phys;
    reg32(CC).* = 1 | (6 << 16) | (4 << 20);
    try waitReady(true);
}

fn identifyNamespace(page: u64) cmd.Sqe {
    return .{ .cdw0 = cmd.admin.identify, .nsid = 1, .prp1 = page, .cdw10 = 0 }; // CNS 0: namespace 1
}

/// The vector of MSI-X entry `entry`.
fn vectorOf(entry: u16) u8 {
    return if (entry == 0) ADMIN_VECTOR else IO_VECTOR;
}

/// Ask for `wanted_count` I/O queue pairs and create those granted, each
/// completion queue with its MSI-X entry, through `target` (the admin
/// queue, or the reset's). Returns how many there are.
fn makeIoQueues(target: Target, wanted_count: u16) !u16 {
    const granted = execute(target, .{ .cdw0 = cmd.admin.set_features, .nsid = 0, .cdw10 = cmd.feature.number_of_queues, .cdw11 = cmd.queuesWanted(wanted_count) }) catch |e| blk: {
        // A controller that refuses it still has one pair, which is all
        // that is asked of it then.
        if (target == .reset) return e;
        break :blk 0;
    };
    const n = cmd.ioQueueCount(wanted_count, @truncate(granted), @truncate(granted >> 16));
    for (io_queues[0..n], 1..) |*q, qid| {
        const id: u32 = @intCast(qid);
        // Completion queue first (physically contiguous, its interrupt on
        // its MSI-X entry if there is MSI-X), then the submission queue.
        const irq: u32 = if (msix_table != null) (@as(u32, q.msix_entry) << 16) | (1 << 1) else 0; // IV, IEN
        _ = try execute(target, .{ .cdw0 = cmd.admin.create_cq, .nsid = 0, .prp1 = q.cq_phys, .cdw10 = ((QSIZE - 1) << 16) | id, .cdw11 = irq | 1 });
        _ = try execute(target, .{ .cdw0 = cmd.admin.create_sq, .nsid = 0, .prp1 = q.sq_phys, .cdw10 = ((QSIZE - 1) << 16) | id, .cdw11 = (id << 16) | 1 });
    }
    return n;
}

/// After a failed `init`: the controller off and away from memory.
fn abandon() void {
    pci.write16(device, 0x04, pci.read16(device, 0x04) & ~@as(u16, 1 << 2));
    if (regs != 0) reg32(CC).* = reg32(CC).* & ~@as(u32, 1);
    state.store(.failed, .release);
}

/// Initialize the NVMe controller `dev` for `cpus` CPUs (what the
/// bootloader found: the others are not up yet).
///
/// Enables bus mastering, maps the registers and doorbells, resets the
/// controller, sets up the admin queues and MSI-X, reads Identify
/// Controller (MDTS, the write cache) and Identify Namespace for
/// namespace 1 (`sector_count`, `sector_size`, checked: `nvme_cmd.parseNamespace`)
/// and creates an I/O queue pair per CPU (as many as granted). Commands
/// are polled for until `useInterrupts`. On failure the controller is
/// left disabled.
pub fn init(dev: pci.Device, cpus: usize) !void {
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
    // The registers and the doorbells of every queue pair there may be.
    regs = vmm.mapMmio(bar, cmd.doorbellOffset(cmd.MAX_IO_QUEUES, true, dstrd) + 4);

    // Reset, then set up the admin queues while the controller is disabled.
    // One that is still becoming ready is let finish first (the
    // specification leaves turning it off then undefined).
    if (reg32(CC).* & 1 != 0) waitReady(true) catch {};
    reg32(CC).* = reg32(CC).* & ~@as(u32, 1);
    try waitReady(false);
    try makeQueue(&admin, 0);
    try enable();

    // The I/O queues' memory, one pair per CPU there may be (fewer may be
    // granted), and their MSI-X entries.
    const wanted_count: u16 = @intCast(@max(1, @min(cpus, cmd.MAX_IO_QUEUES)));
    var made: u16 = 0;
    errdefer {
        abandon(); // before the queues' memory goes back
        for (io_queues[0..made]) |*q| {
            pmm.free(q.sq_phys);
            pmm.free(q.cq_phys);
        }
    }
    while (made < wanted_count) : (made += 1) try makeQueue(&io_queues[made], made + 1);

    // MSI-X: the admin queue's completions on entry 0, the I/O queues' on
    // entries of their own as far as there are enough, all to this CPU
    // until the others are up (`spreadInterrupts`).
    if (msix.find(dev)) |t| {
        idt.register(ADMIN_VECTOR, onInterrupt);
        idt.register(IO_VECTOR, onInterrupt);
        msix.route(t, 0, ADMIN_VECTOR, apic.id());
        for (io_queues[0..made], 0..) |*q, i| {
            q.msix_entry = cmd.vectorEntry(@intCast(i), t.size);
            msix.route(t, q.msix_entry, vectorOf(q.msix_entry), apic.id());
        }
        msix.enable(t);
        msix_table = t;
    } else log.warn("no MSI-X: completions are polled for", .{});

    const page = pmm.allocZeroed() orelse return error.OutOfMemory;
    defer pmm.free(page); // `execute` returns only when the controller is done with it
    const id: *const [4096]u8 = pmm.physToVirt(page)[0..4096];
    _ = try execute(.admin, .{ .cdw0 = cmd.admin.identify, .nsid = 0, .prp1 = page, .cdw10 = 1 }); // CNS 1: the controller
    const ctrl = try cmd.parseController(id);
    _ = try execute(.admin, identifyNamespace(page));
    const ns = try cmd.parseNamespace(id);
    namespace = ns;
    sector_count = ns.blocks;
    sector_size = ns.block_size;
    max_blocks = cmd.maxBlocks(ctrl.max_transfer, ns.block_size);
    volatile_cache = ctrl.volatile_cache;
    model = cmd.modelText(&ctrl.model, &model_buf);

    io_count = try makeIoQueues(.admin, made);
    // The pages of queues not granted go back.
    for (io_queues[io_count..made]) |*q| {
        pmm.free(q.sq_phys);
        pmm.free(q.cq_phys);
    }
    made = io_count;
    io_ready = true;

    log.info("{d} sectors of {d} bytes ({d} MiB); up to {d} KiB a command; {s}write cache; {d} I/O queue pairs", .{
        sector_count,                              sector_size,                       (std.math.mul(u64, sector_count, sector_size) catch std.math.maxInt(u64)) >> 20,
        @as(u64, max_blocks) * sector_size / 1024, if (volatile_cache) "" else "no ", io_count,
    });
}

/// What the PCI core calls when an NVMe controller turns up: initialize
/// it with a queue pair for each CPU the bootloader found (they are
/// started later), and the disk as a block device, with its partitions.
/// The driver's state is one controller's: a second one found is let go
/// of (`pci.unbind`), for a driver that runs as a process to take behind
/// an IOMMU (`drivers/nvme_driver.zig`), and the first goes on as it was.
pub fn probe(api: *const driver.Api, d: pci.Device, boot: pci.Boot) void {
    _ = api;
    if (probed) {
        // Left to a driver that runs as a process, where there is one.
        pci.unbind(d);
        return log.info("a second NVMe controller ({x:0>2}:{x:0>2}.{d}): left to a driver process, this one has one", .{ d.bus, d.dev, d.func });
    }
    // The test kernel, asked by the host (`tools/bench/run.sh`'s
    // BENCH_NVME=process): the first left to the process too, so that the
    // same disk can be measured through either driver.
    if (build_options.is_test and @import("kernel_tests").nvmeToProcess()) {
        pci.unbind(d);
        return log.info("NVMe controller ({x:0>2}:{x:0>2}.{d}): left to a driver process, as the host asked", .{ d.bus, d.dev, d.func });
    }
    probed = true;
    if (init(d, boot.cpus)) |_| {
        ready = true;
        _ = disks.addDisk(nvme_block.device()) catch |e|
            log.err("nvme0n1 not registered: {s}", .{@errorName(e)});
    } else |e| log.err("nvme init failed: {s}", .{@errorName(e)});
}

/// From now on a thread sleeps until its command's interrupt instead of
/// polling (if the controller has MSI-X). Called once the timer runs:
/// the waits have a timeout.
pub fn useInterrupts() void {
    if (msix_table == null or regs == 0) return;
    interrupts_on = true;
    // Commands nobody waits for (`startPages`) only once their timeouts
    // are watched.
    if (thread.spawn(watchdog, null)) |_| {
        watchdog_running = true;
    } else |_| log.warn("no watchdog: every request waits on its caller's stack", .{});
    log.info("completions by interrupt (vectors {d} and {d})", .{ ADMIN_VECTOR, IO_VECTOR });
}

/// Send each I/O queue's interrupts to its CPU, now that the other CPUs
/// are up (`nvme_cmd.entryCpu`). The admin queue's stay on the boot CPU.
pub fn spreadInterrupts() void {
    const t = msix_table orelse return;
    if (!io_ready) return;
    const online = percpu.count();
    var entries: u16 = 0;
    for (io_queues[0..io_count], 0..) |*q, i| {
        const to = cmd.entryCpu(q.msix_entry, online);
        // The CPU first: an interrupt that comes as the entry changes
        // finds the queue on its new CPU (or the waiting thread takes the
        // completion itself, a second later).
        @atomicStore(u32, &q.irq_cpu, to, .release);
        msix.route(t, q.msix_entry, vectorOf(q.msix_entry), percpu.get(to).apic_id);
        if (q.msix_entry == i + 1) entries += 1;
    }
    log.info("{d} I/O queue pairs for {d} CPUs, {d} with an MSI-X vector of their own", .{ io_count, online, entries });
}

/// Counts for the tests: who took the completions, and the most commands
/// in flight at once.
pub const IoStats = struct { by_interrupt: u64 = 0, by_waiter: u64 = 0, peak_in_flight: u32 = 0 };

/// The I/O queues so far: completions taken by their interrupts and by
/// the threads waiting for them, and the most commands in flight at once
/// (on all queues).
pub fn ioStats() IoStats {
    if (!io_ready) return .{};
    var s: IoStats = .{ .peak_in_flight = peak_in_flight.load(.monotonic) };
    for (0..io_count) |i| {
        const q = queueStats(i);
        s.by_interrupt += q.by_interrupt;
        s.by_waiter += q.by_waiter;
    }
    return s;
}

/// One I/O queue's counts, and the CPU its interrupt goes to.
pub const QueueStats = struct { commands: u64 = 0, by_interrupt: u64 = 0, by_waiter: u64 = 0, irq_cpu: u32 = 0 };

/// I/O queue `i`'s commands and completions so far, and where its
/// interrupts go.
pub fn queueStats(i: usize) QueueStats {
    if (!io_ready or i >= io_count) return .{};
    const q = &io_queues[i];
    const held = q.lock.acquire();
    defer q.lock.release(held);
    return .{ .commands = q.commands, .by_interrupt = q.by_interrupt, .by_waiter = q.by_waiter, .irq_cpu = q.irq_cpu };
}

/// For a hang's report: what each I/O queue has in flight, who took its
/// completions so far (its interrupt, or a thread or the watchdog that
/// looked after waiting), whether a completion lies in the queue that
/// nobody has taken, and where its MSI-X entry points. Takes no lock (the
/// other CPUs are stopped, and one may hold any), and changes nothing.
pub fn dumpForPanic(comptime print: fn (comptime []const u8, anytype) void) void {
    if (!io_ready) return;
    print("nvme: {t}, completions {s}, {d} commands started and not ended, {d} rounds of the watchdog, wanted: {t}\n", .{
        state.load(.monotonic),         if (interrupts_on) "by interrupt" else "polled for",
        started_count.load(.monotonic), watchdog_rounds.load(.monotonic),
        wanted.load(.monotonic),
    });
    for (io_queues[0..io_count]) |*q| {
        const untaken = q.cq[q.cq_cursor.head].status & 1 == q.cq_cursor.phase;
        var entry: [4]u32 = @splat(0);
        if (msix_table) |t| {
            if (q.msix_entry < t.size) for (&entry, 0..) |*word, i| {
                word.* = t.entries[@as(usize, q.msix_entry) * 4 + i];
            };
        }
        print("  queue {d}: {d} commands, {d} in flight, taken by interrupt {d}, by a waiter {d}{s}; interrupt to CPU {d}, MSI-X entry {d}: address 0x{x}, vector {d}{s}\n", .{
            q.id,                                      q.commands,
            @popCount(busySet(q)),                     q.by_interrupt,
            q.by_waiter,                               if (untaken) ", A COMPLETION NOT TAKEN" else "",
            q.irq_cpu,                                 q.msix_entry,
            entry[0],                                  entry[2] & 0xFF,
            if (entry[3] & 1 != 0) ", masked" else "",
        });
    }
}

/// The number of I/O queue pairs (0 before `init`).
pub fn ioQueues() u16 {
    return if (io_ready) io_count else 0;
}

/// The I/O queue CPU number `n` submits to.
pub fn queueOfCpu(n: u32) u16 {
    return cmd.queueForCpu(n, @max(io_count, 1));
}

/// Start counting `IoStats.peak_in_flight` again (tests).
pub fn resetPeakInFlight() void {
    peak_in_flight.store(in_flight.load(.monotonic), .monotonic);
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

    /// The physical address of `virt`; null if it is not mapped as needed.
    pub fn phys(p: KernelPages, virt: u64) ?u64 {
        if (!vmm.permits(vmm.kernel_root, virt, p.writable, false)) return null;
        return vmm.translate(vmm.kernel_root, virt);
    }
};

/// A read, a write, or a write with Force Unit Access.
const Op = enum { read, write, write_fua };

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

/// `write`, on the medium when it returns: with Force Unit Access where
/// the controller has a volatile write cache (without one, every write
/// is). Only this write: what was written before and not flushed may
/// still be in the cache.
pub fn writeFua(lba: u64, count: u32, data: []const u8) Error!void {
    if (volatile_cache) _ = fua_writes.fetchAdd(1, .monotonic);
    return transfer(.write_fua, lba, count, @intFromPtr(data.ptr), data.len);
}

/// Return when everything written is on the medium: a Flush command, if
/// the controller has a volatile write cache.
pub fn flush() Error!void {
    if (!io_ready) return error.Failed;
    if (!volatile_cache) return;
    _ = flushes.fetchAdd(1, .monotonic);
    _ = try execute(.io, .{ .cdw0 = cmd.io.flush, .nsid = 1 });
}

fn transfer(op: Op, lba: u64, count: u32, addr: usize, len: usize) Error!void {
    if (!io_ready) return error.Failed;
    if (count == 0 or count > max_blocks) return error.BadRequest;
    if (len != @as(u64, count) * sector_size) return error.BadRequest;
    if (addr < vmm.KERNEL_BASE) return error.BadRequest;
    if (addr % 4 != 0) return bounced(op, lba, count, addr, len);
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
        // Zero-based; Force Unit Access only where there is a cache to
        // pass (without one, every write is on the medium when it ends).
        .cdw12 = (count - 1) | (if (op == .write_fua and volatile_cache) cmd.io.fua else 0),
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
    _ = try execute(.io, rw(op, lba, count, prps.prp1, prps.prp2));
}

/// Read `count` sectors from `lba` into `pages`, kernel pages not next to
/// each other in memory, in order (each a whole page; the last only as
/// far as the sectors go), as one command: a run of the page cache's
/// pages. At most `max_blocks` sectors. Sleeps until it is done.
pub fn readPages(lba: u64, count: u32, pages: []const *[cmd.PAGE]u8) Error!void {
    return transferPages(.read, lba, count, @ptrCast(pages));
}

/// Write `count` sectors to `lba` from `pages`, as `readPages`.
pub fn writePages(lba: u64, count: u32, pages: []const *const [cmd.PAGE]u8) Error!void {
    return transferPages(.write, lba, count, pages);
}

/// `writePages`, on the medium when it returns, as `writeFua`.
pub fn writePagesFua(lba: u64, count: u32, pages: []const *const [cmd.PAGE]u8) Error!void {
    if (volatile_cache) _ = fua_writes.fetchAdd(1, .monotonic);
    return transferPages(.write_fua, lba, count, pages);
}

/// The pages of a `readPages` or `writePages`, as `nvme_cmd.buildPrps`
/// looks them up: byte `virt` of the transfer is byte `virt % PAGE` of
/// page `virt / PAGE`, which must be mapped (and writable, for a read).
const PagesOf = struct {
    pages: []const *const [cmd.PAGE]u8,
    writable: bool,

    /// The physical address of byte `virt` of the transfer; null if its page
    /// is not mapped as needed.
    pub fn phys(p: PagesOf, virt: u64) ?u64 {
        const i: usize = @intCast(virt / cmd.PAGE);
        if (i >= p.pages.len) return null;
        const at = @intFromPtr(p.pages[i]) + virt % cmd.PAGE;
        return (KernelPages{ .writable = p.writable }).phys(at);
    }
};

fn transferPages(op: Op, lba: u64, count: u32, pages: []const *const [cmd.PAGE]u8) Error!void {
    if (!io_ready) return error.Failed;
    if (count == 0 or count > max_blocks) return error.BadRequest;
    const len = @as(u64, count) * sector_size;
    if (pages.len != std.math.divCeil(u64, len, cmd.PAGE) catch unreachable) return error.BadRequest;
    for (pages) |p| {
        if (@intFromPtr(p) % cmd.PAGE != 0 or @intFromPtr(p) < vmm.KERNEL_BASE) return error.BadRequest;
    }
    var list_phys: u64 = 0;
    var list: []u64 = &.{};
    if (cmd.needsList(0, len)) {
        list_phys = pmm.alloc() orelse return error.OutOfMemory;
        list = @as([*]u64, @ptrCast(@alignCast(pmm.physToVirt(list_phys))))[0 .. cmd.PAGE / 8];
    }
    // After the command: `execute` returns once the controller is done with it.
    defer if (list_phys != 0) pmm.free(list_phys);
    const prps = cmd.buildPrps(0, len, PagesOf{ .pages = pages, .writable = op == .read }, list, list_phys) catch return error.BadRequest;
    _ = try execute(.io, rw(op, lba, count, prps.prp1, prps.prp2));
}

// A request started, and ended by its interrupt

/// What the driver keeps of a command `startPages` started, in the
/// caller's `block.device.Ending` (its eight words): the queue it is on
/// and its ID there, the reset generation it was sent in, what it takes
/// to send it again, how often it was, when its time is up, and its link
/// in the lists of commands ended (to be told) and to be sent again after
/// a reset.
pub const Started = extern struct {
    queue: u8 = 0,
    /// An Abort was sent for it since it was last sent.
    abort_sent: u8 = 0,
    cid: u16 = 0,
    generation: u32 = 0,
    write: u8 = 0,
    sent_again: u8 = 0,
    /// How it ended: 0, or a block-layer error's code (`blk.codeOf`).
    code: u16 = 0,
    count: u32 = 0,
    lba: u64 = 0,
    prp1: u64 = 0,
    prp2: u64 = 0,
    /// The page of its PRP list, or 0.
    list: u64 = 0,
    /// When its time is up (`clock.nanos`): aborted then, and the
    /// controller reset if it is up again.
    deadline: u64 = 0,
    next: ?*Started = null,

    fn ending(s: *Started) *blk.Ending {
        return @fieldParentPtr("driver", @as(*blk.Pending, @ptrCast(s)));
    }
};

comptime {
    std.debug.assert(@sizeOf(Started) == @sizeOf(blk.Pending));
}

/// Commands started and not yet ended, on all queues: while there are
/// any, the watchdog looks at them every `WAIT_SLICE_TICKS`.
var started_count: std.atomic.Value(u32) = .init(0);
/// Commands a reset ended (`DRIVER_RESET`), to be sent again once the
/// controller is back (`resendAll`), or failed if it is given up
/// (`failResends`). Only the thread that resets the controller touches
/// it (one at a time: `recover`), so it has no lock.
var resend_head: ?*Started = null;

/// Start the command `readPages` or `writePages` would send for the same
/// request, and return without waiting for it: the request ends through
/// `e.done`, called once from the interrupt that takes the command's
/// completion (or from the reset or the watchdog that ends it), with the
/// queue's lock let go. A status that asks for it is sent again from
/// there (`nvme_cmd.decide`), a command a reset ended is sent again by the
/// reset, and one that takes too long is aborted and then has the
/// controller reset by the watchdog (`watchdog`), as for a command a
/// thread waits for. So a thread has as many commands in flight as it
/// has started, and waits for none. The pages must stay as they are
/// until `done` has been called.
///
/// `error.Failed` if it cannot be started now without waiting (the
/// controller is being reset, the queue is full, or completions are not
/// taken by interrupt yet): the caller then makes the request the
/// waiting way, which waits for either.
pub fn startPages(write_it: bool, lba: u64, count: u32, pages: []const *const [cmd.PAGE]u8, e: *blk.Ending) Error!void {
    const op: Op = if (write_it) .write else .read;
    if (!io_ready or !interrupts_on or !watchdog_running) return error.Failed;
    if (count == 0 or count > max_blocks) return error.BadRequest;
    const len = @as(u64, count) * sector_size;
    if (pages.len != std.math.divCeil(u64, len, cmd.PAGE) catch unreachable) return error.BadRequest;
    for (pages) |p| {
        if (@intFromPtr(p) % cmd.PAGE != 0 or @intFromPtr(p) < vmm.KERNEL_BASE) return error.BadRequest;
    }
    var list_phys: u64 = 0;
    var list: []u64 = &.{};
    if (cmd.needsList(0, len)) {
        list_phys = pmm.alloc() orelse return error.OutOfMemory;
        list = @as([*]u64, @ptrCast(@alignCast(pmm.physToVirt(list_phys))))[0 .. cmd.PAGE / 8];
    }
    errdefer if (list_phys != 0) pmm.free(list_phys);
    const prps = cmd.buildPrps(0, len, PagesOf{ .pages = pages, .writable = op == .read }, list, list_phys) catch return error.BadRequest;
    const s: *Started = @ptrCast(&e.driver);
    s.* = .{ .write = @intFromBool(write_it), .count = count, .lba = lba, .prp1 = prps.prp1, .prp2 = prps.prp2, .list = list_phys };
    try sendStarted(s);
}

/// The read or write command of `s`.
fn commandOf(s: *const Started) cmd.Sqe {
    return rw(if (s.write != 0) .write else .read, s.lba, s.count, s.prp1, s.prp2);
}

/// Put the command of `s` on the calling CPU's queue, if that can be done
/// without waiting. (Apart from `startPages`: the queue's lock, and
/// nothing of the request's set-up on the stack with it.)
noinline fn sendStarted(s: *Started) Error!void {
    const index = ioQueueIndex();
    const q = &io_queues[index];
    const c = commandOf(s);
    {
        const held = q.lock.acquire();
        defer q.lock.release(held);
        if (state.load(.acquire) != .live or wanted.load(.acquire) != .none) return error.Failed;
        const cid = q.slots.take() orelse return error.Failed;
        s.queue = @intCast(index);
        placeLocked(q, s, cid, &c);
    }
    if (started_count.fetchAdd(1, .acq_rel) == 0) wakeWatchdog();
}

/// `s` sent on `q` under command ID `cid` (taken): its time from now.
/// `q.lock` held.
fn placeLocked(q: *Queue, s: *Started, cid: u16, c: *const cmd.Sqe) void {
    s.cid = cid;
    s.generation = generation.load(.acquire);
    s.deadline = clock.nanos() + timeout_ms * std.time.ns_per_ms;
    s.abort_sent = 0;
    q.started[cid] = s;
    submit(q, c, cid);
}

/// The command of `s` (in flight on `q` as `cid`) has a completion, with
/// `status`: done or failed (then it ends, to be told once the lock is
/// let go: `endedLocked`), or to be sent again (then it is, at once, under
/// the same ID). `q.lock` held; from the interrupt handler, or whoever
/// took the completion.
fn completedLocked(q: *Queue, s: *Started, cid: u16) void {
    const status = q.slots.status[cid];
    var sent_again: u8 = s.sent_again;
    const code: u16 = if (judge(&commandOf(s), q.id, status, &sent_again)) |done| blk: {
        if (done) break :blk 0;
        // Sent again, now: its ID stays its own.
        s.sent_again = sent_again;
        s.deadline = clock.nanos() + timeout_ms * std.time.ns_per_ms;
        s.abort_sent = 0;
        q.slots.reopen(cid);
        resubmit(q, &commandOf(s), cid);
        return;
    } else |err| blk.codeOf(toBlockError(err));
    endedLocked(q, s, cid, code);
}

/// `s` (on `q` as `cid`) has ended with `code`: its ID free again, its PRP
/// list given back, and it on the queue's list of those to be told
/// (`tellEnded`). `q.lock` held.
fn endedLocked(q: *Queue, s: *Started, cid: u16, code: u16) void {
    q.slots.release(cid);
    q.started[cid] = null;
    _ = in_flight.fetchSub(1, .monotonic);
    _ = started_count.fetchSub(1, .acq_rel);
    _ = q.free_slot.wakeOne();
    if (s.list != 0) pmm.free(s.list);
    s.list = 0;
    s.code = code;
    s.next = q.ended;
    q.ended = s;
}

/// Let `q.lock` go, and tell the requests that ended meanwhile (their
/// callbacks may take locks that rank before the queue's: the page
/// cache's).
fn unlockQueue(q: *Queue, held: SpinLock.Held) void {
    var list = q.ended;
    q.ended = null;
    q.lock.release(held);
    // In the order they ended.
    var rev: ?*Started = null;
    while (list) |s| {
        list = s.next;
        s.next = rev;
        rev = s;
    }
    while (rev) |s| {
        rev = s.next;
        s.next = null;
        const e = s.ending();
        e.done(e, s.code);
    }
}

/// The error the block layer gets for the driver's.
fn toBlockError(e: Error) blk.Error {
    return switch (e) {
        error.OutOfRange => error.OutOfRange,
        error.ReadOnly => error.ReadOnly,
        error.Failed => error.NoDevice,
        error.BadRequest, error.Io, error.OutOfMemory => error.Io,
    };
}

/// A reset ends the commands in flight on `q` (`endAllLocked`): those of
/// `startPages` are kept to be sent again once the controller is back
/// (`DRIVER_RESET`), or failed (`DRIVER_ABORTED`: given up). Their IDs
/// are given back. `q.lock` held.
fn takeStartedLocked(q: *Queue, status: u16) void {
    for (&q.started, 0..) |*slot, i| {
        const s = slot.* orelse continue;
        const cid: u16 = @intCast(i);
        if (q.slots.state[cid] == .busy) _ = q.slots.finish(cid, status);
        if (status == cmd.DRIVER_RESET) {
            q.slots.release(cid);
            slot.* = null;
            _ = in_flight.fetchSub(1, .monotonic);
            s.next = resend_head;
            resend_head = s;
        } else endedLocked(q, s, cid, blk.codeOf(error.NoDevice));
    }
}

/// After a reset, the controller back (still `resetting`, so nothing else
/// is started): send the commands it ended again, each on its own queue,
/// as a retry.
fn resendAll() void {
    while (true) {
        const s = blk: {
            const s = resend_head orelse return;
            resend_head = s.next;
            s.next = null;
            break :blk s;
        };
        const q = &io_queues[s.queue];
        const held = q.lock.acquire();
        if (q.slots.take()) |cid| {
            _ = retries.fetchAdd(1, .monotonic);
            placeLocked(q, s, cid, &commandOf(s));
        } else {
            // (Cannot be: the queue was emptied by the reset, and nothing
            // else is started while it is under way.)
            _ = started_count.fetchSub(1, .acq_rel);
            if (s.list != 0) pmm.free(s.list);
            s.list = 0;
            s.code = blk.codeOf(error.Io);
            s.next = q.ended;
            q.ended = s;
        }
        unlockQueue(q, held);
    }
}

/// The controller given up: the commands a reset ended fail.
fn failResends() void {
    while (true) {
        const s = blk: {
            const s = resend_head orelse return;
            resend_head = s.next;
            break :blk s;
        };
        _ = started_count.fetchSub(1, .acq_rel);
        if (s.list != 0) pmm.free(s.list);
        s.list = 0;
        s.next = null;
        const e = s.ending();
        e.done(e, blk.codeOf(error.NoDevice));
    }
}

// The watchdog: what a thread waiting for its command does, for the
// commands nobody waits for.

var watchdog_running: bool = false;
var watchdog_lock: SpinLock = .{ .rank = .nvme_queue };
var watchdog_idle: WaitQueue = .{};

/// The first command started since there were none: the watchdog looks
/// again.
fn wakeWatchdog() void {
    const held = watchdog_lock.acquire();
    defer watchdog_lock.release(held);
    _ = watchdog_idle.wakeAll();
}

/// Rounds the watchdog made, for tests.
pub var watchdog_rounds: std.atomic.Value(u64) = .init(0);

/// While commands of `startPages` are in flight, every `WAIT_SLICE_TICKS`
/// (sooner when one's time is up before then): take the completions
/// whose interrupt did not come, look at the controller's status, abort a
/// command whose time is up (once) and reset the controller for one whose
/// time is up again, or for a problem seen where nothing could be done
/// about it (`wanted`). Sleeps, with no timer, while there are none.
fn watchdog() void {
    var next_ns: u64 = WAIT_SLICE_TICKS * timer.NS_PER_TICK;
    while (true) {
        {
            const held = watchdog_lock.acquire();
            defer watchdog_lock.release(held);
            while (started_count.load(.acquire) == 0) watchdog_idle.wait(&watchdog_lock);
        }
        timer.sleepTicks(std.math.clamp(next_ns / timer.NS_PER_TICK, 1, WAIT_SLICE_TICKS));
        _ = watchdog_rounds.fetchAdd(1, .monotonic);
        next_ns = watchRound();
    }
}

/// One look at the commands in flight (`watchdog`): how long until the
/// next one's time is up (at most a slice).
noinline fn watchRound() u64 {
    const slice: u64 = WAIT_SLICE_TICKS * timer.NS_PER_TICK;
    if (state.load(.acquire) != .live) return slice; // a reset or a give-up deals with them
    const problem = healthProblem();
    if (problem != .none) want(problem);
    var aborts_due: [8]struct { qid: u16, cid: u16 } = undefined;
    var n_aborts: usize = 0;
    var overdue = false;
    var next: u64 = slice;
    const gen = generation.load(.acquire);
    for (io_queues[0..io_count]) |*q| {
        const held = q.lock.acquire();
        reapLocked(q, false);
        const now = clock.nanos();
        for (q.started, 0..) |slot, i| {
            const s = slot orelse continue;
            if (now < s.deadline) {
                next = @min(next, s.deadline - now);
                continue;
            }
            if (s.abort_sent == 0 and n_aborts < aborts_due.len) {
                s.abort_sent = 1;
                s.deadline = now + timeout_ms * std.time.ns_per_ms;
                next = @min(next, timeout_ms * std.time.ns_per_ms);
                aborts_due[n_aborts] = .{ .qid = q.id, .cid = @intCast(i) };
                n_aborts += 1;
            } else if (s.abort_sent != 0) overdue = true;
        }
        unlockQueue(q, held);
    }
    for (aborts_due[0..n_aborts]) |a| abort(a.qid, a.cid);
    if (overdue or wanted.load(.acquire) != .none) recover(gen, if (overdue) .timeout else .none);
    return next;
}

/// Through a bounce page, a page at a time: for a buffer that does not
/// start on a multiple of four bytes. The buffer's pages are looked up
/// first, as the direct path does: mapped, and writable for a read.
fn bounced(op: Op, lba: u64, count: u32, addr: usize, len: usize) Error!void {
    const pages = KernelPages{ .writable = op == .read };
    var p = std.mem.alignBackward(usize, addr, cmd.PAGE);
    while (p < addr + len) : (p += cmd.PAGE) {
        if (pages.phys(p) == null) return error.BadRequest;
    }
    const page = pmm.alloc() orelse return error.OutOfMemory;
    defer pmm.free(page);
    const bounce = pmm.physToVirt(page);
    const per: u32 = @intCast(cmd.PAGE / sector_size);
    var done: u32 = 0;
    while (done < count) {
        const n = @min(count - done, per);
        const bytes = @as(usize, n) * sector_size;
        const at: [*]u8 = @ptrFromInt(addr + @as(usize, done) * sector_size);
        if (op != .read) @memcpy(bounce[0..bytes], at[0..bytes]);
        _ = try execute(.io, rw(op, lba + done, n, page, 0));
        if (op == .read) @memcpy(at[0..bytes], bounce[0..bytes]);
        done += n;
    }
}

// test kernel: faults

/// What the test kernel does to a completion it aims at.
pub const Fault = enum {
    /// Its status becomes the one given, as if the controller had sent it.
    fail,
    /// It is taken off the queue and forgotten: a completion lost.
    lose,
};

var fault_kind: Fault = .fail;
var fault_lba: u64 = NO_TAG;
var fault_status: u16 = 0;
var faults_left: std.atomic.Value(u32) = .init(0);

/// Test kernel only: do `kind` to the next `count` completions of reads
/// and writes that start at block `lba` (on any queue), with `status`
/// for `fail` (15 bits: SC, SCT, CRD, More, DNR).
pub fn injectFault(kind: Fault, lba: u64, count: u32, status: u16) void {
    if (!build_options.is_test) return;
    faults_left.store(0, .release);
    fault_kind = kind;
    fault_lba = lba;
    fault_status = status;
    faults_left.store(count, .release);
}

/// Test kernel only: the command whose completion was lost last
/// (`lostKey`; 0 for none), while that incarnation of it is in flight;
/// the Abort commands sent for it, and the resets that ended it. A test
/// counts these exactly, and the driver's totals (`aborts`, `resets`)
/// only at least: the command sent again after the reset is another
/// incarnation, which on a loaded host may itself take longer than a
/// test's short `timeout_ms`, and be aborted rightly.
var lost_command: std.atomic.Value(u32) = .init(0);
pub var lost_aborts: std.atomic.Value(u64) = .init(0);
pub var lost_resets: std.atomic.Value(u64) = .init(0);

fn lostKey(qid: u16, cid: u16) u32 {
    return (@as(u32, qid) << 16 | cid) + 1;
}

/// In a reset, `q.lock` held, before it ends what is in flight: the lost
/// command among them is ended by this reset.
fn lostEndedByReset(q: *Queue) void {
    const key = lost_command.load(.acquire);
    if (key == 0 or (key - 1) >> 16 != q.id) return;
    const cid: u16 = @truncate(key - 1);
    if (q.slots.state[cid] != .busy) return;
    _ = lost_resets.fetchAdd(1, .monotonic);
    lost_command.store(0, .release);
}

/// The faults `injectFault` asked for that have not been done yet.
pub fn faultsLeft() u32 {
    return faults_left.load(.acquire);
}

/// Test kernel only: reset the controller now, as if it had failed; with
/// `release_hold`, `hold_doorbell` is turned off during the reset, while
/// no command can be started, so that none is held after it.
pub fn resetNow(release_hold: bool) void {
    if (!build_options.is_test) return;
    hold_ends_at_reset = release_hold;
    want(.asked);
    recover(generation.load(.acquire), .asked);
}

/// Take one of the faults left, if any.
fn takeFault() bool {
    var n = faults_left.load(.acquire);
    while (n != 0) {
        n = faults_left.cmpxchgWeak(n, n - 1, .acq_rel, .acquire) orelse return true;
    }
    return false;
}

/// Do the faults asked for to the commands of `set_in`, just completed on
/// `q`; returns those still completed.
fn injectFaults(q: *Queue, set_in: u64) u64 {
    if (faults_left.load(.acquire) == 0) return set_in;
    var set = set_in;
    var it = set_in;
    while (it != 0) : (it &= it - 1) {
        const cid: u16 = @ctz(it);
        if (q.tag[cid] != fault_lba or !takeFault()) continue;
        switch (fault_kind) {
            .fail => q.slots.status[cid] = fault_status,
            .lose => {
                lost_command.store(lostKey(q.id, cid), .release);
                q.slots.reopen(cid);
                set &= ~(@as(u64, 1) << @intCast(cid));
            },
        }
    }
    return set;
}
