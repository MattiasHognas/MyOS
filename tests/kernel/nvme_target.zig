//! Which NVMe disk the NVMe cases and helpers use, and what they see of
//! its driver: the kernel's own driver's disk (`nvme0n1`), or a disk
//! whose driver is a process (`nvme1n1`, the `nvme_proc` scenario), whose
//! counters are the driver's (`driver.BlockCounters`, kept in the memory
//! it shares with the kernel) and whose faults are asked of it through
//! its test control (`pcblock.setTestControl`, which only the test
//! kernel has; what the words mean is `drivers/nvme_driver.zig`'s).

const std = @import("std");
const root = @import("root");
const nvme = root.drivers.nvme;
const pci = root.drivers.pci;
const pcblock = root.kernel.pcblock;
const timer = root.kernel.timer;

/// The disk whose driver is a process, when the cases are on it.
pub var proc_disk: ?*pcblock.Disk = null;

/// The disk's name (`suffix` "": the disk; "p2": its second partition).
pub fn name(comptime suffix: []const u8) []const u8 {
    return if (proc_disk != null) "nvme1n1" ++ suffix else "nvme0n1" ++ suffix;
}

fn counters() pcblock.Counters {
    return pcblock.driverCounters(proc_disk.?) orelse .{};
}

pub fn flushes() u64 {
    return if (proc_disk != null) counters().flushes else nvme.flushes.load(.monotonic);
}

pub fn fuaWrites() u64 {
    return if (proc_disk != null) counters().fua_writes else nvme.fua_writes.load(.monotonic);
}

pub fn retries() u64 {
    return if (proc_disk != null) counters().retries else nvme.retries.load(.monotonic);
}

pub fn aborts() u64 {
    return if (proc_disk != null) counters().aborts else nvme.aborts.load(.monotonic);
}

pub fn resets() u64 {
    return if (proc_disk != null) counters().resets else nvme.resets.load(.monotonic);
}

pub fn failures() u64 {
    return if (proc_disk != null) counters().failures else nvme.failures.load(.monotonic);
}

pub fn lostAborts() u64 {
    return if (proc_disk != null) counters().lost_aborts else nvme.lost_aborts.load(.monotonic);
}

pub fn lostResets() u64 {
    return if (proc_disk != null) counters().lost_resets else nvme.lost_resets.load(.monotonic);
}

pub fn faultsLeft() u64 {
    return if (proc_disk != null) counters().faults_left else nvme.faultsLeft();
}

/// The controller has been given up on.
pub fn failed() bool {
    return if (proc_disk != null) counters().given_up != 0 else nvme.failed();
}

/// The controller may reach memory: its bus mastering on.
pub fn busMastering() bool {
    const d = proc_disk orelse return nvme.busMastering();
    return pci.read16(d.slot.dev, 0x04) & (1 << 2) != 0;
}

/// Commands sent, on every queue.
pub fn commands() u64 {
    if (proc_disk != null) return counters().commands;
    var n: u64 = 0;
    for (0..nvme.ioQueues()) |i| n += nvme.queueStats(i).commands;
    return n;
}

/// Completions taken by the interrupt, and by a thread (or the driver)
/// that looked without it.
pub fn byInterrupt() u64 {
    return if (proc_disk != null) counters().by_interrupt else nvme.ioStats().by_interrupt;
}

pub fn byWaiter() u64 {
    return if (proc_disk != null) counters().by_poll else nvme.ioStats().by_waiter;
}

/// The most commands out at once, counted again from now.
pub fn resetPeak() void {
    if (proc_disk) |d| {
        @atomicStore(u64, &d.stats.peak_sent, @atomicLoad(u32, &d.tags.sent_count, .monotonic), .monotonic);
    } else nvme.resetPeakInFlight();
}

pub fn peak() u64 {
    return if (proc_disk) |d| @atomicLoad(u64, &d.stats.peak_sent, .monotonic) else nvme.ioStats().peak_in_flight;
}

// The faults.

pub const Fault = enum { fail, lose };

/// The words of the driver's test control as the cases last set them
/// (`nvme_driver.zig`): fault kind, block, status, count, flags, I/O
/// timeout, resets asked for.
var control: [7]u64 = @splat(0);
/// The driver they were set for: one started again starts with none.
var control_pid: u64 = 0;

/// The control as the driver now running has it.
fn current() void {
    const pid = pcblock.driverPid(proc_disk.?);
    if (pid != control_pid) {
        control = @splat(0);
        control_pid = pid;
    }
}

/// The control told to the driver, and waited for until it took it in
/// (up to 5 s).
fn tell() bool {
    const d = proc_disk.?;
    const seq = pcblock.setTestControl(d, control);
    if (seq == 0) return false;
    var waited: u64 = 0;
    while (waited < 5000) : (waited += 1) {
        const c = pcblock.driverCounters(d) orelse return false;
        if (c.control_seen >= seq) return true;
        timer.sleepMs(1);
    }
    return false;
}

/// Do `kind` to the next `count` completions of reads and writes from
/// block `lba`, with `status` for `fail`.
pub fn injectFault(kind: Fault, lba: u64, count: u32, status: u16) bool {
    if (proc_disk == null) {
        nvme.injectFault(if (kind == .fail) .fail else .lose, lba, count, status);
        return true;
    }
    current();
    control[0] = if (kind == .fail) 1 else 2;
    control[1] = lba;
    control[2] = status;
    control[3] = count;
    return tell();
}

/// The I/O timeout, in ms.
pub fn setTimeout(ms: u64) bool {
    if (proc_disk == null) {
        nvme.timeout_ms = ms;
        return true;
    }
    current();
    control[5] = if (ms == 30_000) 0 else ms;
    return tell();
}

fn setFlag(bit: u64, on: bool) bool {
    current();
    if (on) control[4] |= bit else control[4] &= ~bit;
    return tell();
}

/// I/O doorbells held: commands put in the queues never start.
pub fn hold(on: bool) bool {
    if (proc_disk == null) {
        nvme.hold_doorbell = on;
        return true;
    }
    return setFlag(1, on);
}

/// A reset fails after the controller has stopped.
pub fn failReinit(on: bool) bool {
    if (proc_disk == null) {
        nvme.fail_reinit = on;
        return true;
    }
    return setFlag(2, on);
}

/// Completions taken by the interrupt: the driver waits for it without
/// looking first (the kernel's driver always does).
pub fn byInterruptOnly(on: bool) bool {
    if (proc_disk == null) return true;
    return setFlag(8, on);
}

/// The controller reset now (with `release_hold`, the hold ends inside
/// the reset), and returned from once it is done.
pub fn resetNow(release_hold: bool) bool {
    if (proc_disk == null) {
        nvme.resetNow(release_hold);
        return true;
    }
    const before = resets();
    current();
    if (release_hold) control[4] |= 4 else control[4] &= ~@as(u64, 4);
    control[6] += 1;
    if (!tell()) return false;
    var waited: u64 = 0;
    while (resets() == before) : (waited += 1) {
        if (waited >= 5000) return false;
        timer.sleepMs(1);
    }
    if (release_hold) control[4] &= ~@as(u64, 5);
    return true;
}

/// Everything as it ships: no fault, no hold, the default timeout. (A
/// driver started again starts so too.)
pub fn clear() bool {
    if (proc_disk == null) {
        nvme.timeout_ms = 30_000;
        nvme.hold_doorbell = false;
        nvme.fail_reinit = false;
        return true;
    }
    current();
    const asked = control[6];
    control = @splat(0);
    control[6] = asked;
    return tell();
}

/// The most blocks of one command the disk's driver is given.
pub fn pieceBlocks() u32 {
    return if (proc_disk) |d| d.piece else nvme.max_blocks;
}

/// Rounds of the watchdog of the kernel's driver (a process's driver
/// watches its commands itself: none).
pub fn watchdogRounds() u64 {
    return if (proc_disk != null) 0 else nvme.watchdog_rounds.load(.monotonic);
}
