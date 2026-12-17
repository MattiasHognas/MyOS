//! Which NVMe disk the NVMe cases and helpers use, and what they see of
//! its driver, which is a process: the first controller's disk
//! (`nvme0n1`), or the second's (`nvme1n1`, the `nvme_proc` scenario).
//! Its counters are the driver's (`driver.BlockCounters`, kept in the
//! memory it shares with the kernel), and its faults are asked of it
//! through its test control (`pcblock.setTestControl`, which only the test
//! kernel has; what the words mean is `drivers/nvme_driver.zig`'s).

const std = @import("std");
const root = @import("root");
const pci = root.drivers.pci;
const pcblock = root.kernel.pcblock;
const timer = root.kernel.timer;

/// The second controller's disk, when the cases are on it.
pub var proc_disk: ?*pcblock.Disk = null;

/// The disk the cases are on: `proc_disk`, else `nvme0n1`; null if the
/// machine has neither.
pub fn disk() ?*pcblock.Disk {
    if (proc_disk) |d| return d;
    for (pcblock.all()) |*d| if (std.mem.eql(u8, d.nameOf(), "nvme0n1")) return d;
    return null;
}

/// The disk's name (`suffix` "": the disk; "p2": its second partition).
pub fn name(comptime suffix: []const u8) []const u8 {
    return if (proc_disk != null) "nvme1n1" ++ suffix else "nvme0n1" ++ suffix;
}

fn counters() pcblock.Counters {
    const d = disk() orelse return .{};
    return pcblock.driverCounters(d) orelse .{};
}

pub fn flushes() u64 {
    return counters().flushes;
}

pub fn fuaWrites() u64 {
    return counters().fua_writes;
}

pub fn retries() u64 {
    return counters().retries;
}

pub fn aborts() u64 {
    return counters().aborts;
}

pub fn resets() u64 {
    return counters().resets;
}

pub fn failures() u64 {
    return counters().failures;
}

pub fn lostAborts() u64 {
    return counters().lost_aborts;
}

pub fn lostResets() u64 {
    return counters().lost_resets;
}

pub fn faultsLeft() u64 {
    return counters().faults_left;
}

/// The controller has been given up on.
pub fn failed() bool {
    return counters().given_up != 0;
}

/// The controller may reach memory: its bus mastering on.
pub fn busMastering() bool {
    const d = disk() orelse return false;
    return pci.read16(d.slot.dev, 0x04) & (1 << 2) != 0;
}

/// Commands sent, on every queue.
pub fn commands() u64 {
    return counters().commands;
}

/// Completions taken by the interrupt, and by the driver looking without
/// it.
pub fn byInterrupt() u64 {
    return counters().by_interrupt;
}

pub fn byWaiter() u64 {
    return counters().by_poll;
}

/// The most commands out at once, counted again from now.
pub fn resetPeak() void {
    const d = disk() orelse return;
    @atomicStore(u64, &d.stats.peak_sent, @atomicLoad(u32, &d.tags.sent_count, .monotonic), .monotonic);
}

pub fn peak() u64 {
    const d = disk() orelse return 0;
    return @atomicLoad(u64, &d.stats.peak_sent, .monotonic);
}

// The faults.

pub const Fault = enum { fail, lose };

/// The words of the driver's test control as the cases last set them
/// (`nvme_driver.zig`): fault kind, block, status, count, flags, I/O
/// timeout, resets asked for.
var control: [7]u64 = @splat(0);
/// The driver they were set for: one started again starts with none.
var control_pid: u64 = 0;
/// Counted up for each fault asked for (`injectFault`).
var fault_number: u32 = 0;

/// The control as the driver now running has it.
fn current() void {
    const pid = pcblock.driverPid(disk().?);
    if (pid != control_pid) {
        control = @splat(0);
        control_pid = pid;
    }
}

/// The control told to the driver, and waited for until it took it in
/// (up to 5 s).
fn tell() bool {
    const d = disk() orelse return false;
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
    if (disk() == null) return false;
    current();
    // (The number above the kind makes it a new fault, taken in once.)
    fault_number +%= 1;
    control[0] = @as(u64, if (kind == .fail) 1 else 2) | @as(u64, fault_number) << 8;
    control[1] = lba;
    control[2] = status;
    control[3] = count;
    return tell();
}

/// The I/O timeout, in ms.
pub fn setTimeout(ms: u64) bool {
    if (disk() == null) return false;
    current();
    control[5] = if (ms == 30_000) 0 else ms;
    return tell();
}

fn setFlag(bit: u64, on: bool) bool {
    if (disk() == null) return false;
    current();
    if (on) control[4] |= bit else control[4] &= ~bit;
    return tell();
}

/// I/O doorbells held: commands put in the queues never start.
pub fn hold(on: bool) bool {
    return setFlag(1, on);
}

/// A reset fails after the controller has stopped.
pub fn failReinit(on: bool) bool {
    return setFlag(2, on);
}

/// Completions taken by the interrupt: the driver waits for it without
/// looking first.
pub fn byInterruptOnly(on: bool) bool {
    return setFlag(8, on);
}

/// The controller reset now (with `release_hold`, the hold ends inside
/// the reset), and returned from once it is done.
pub fn resetNow(release_hold: bool) bool {
    if (disk() == null) return false;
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
    if (disk() == null) return false;
    current();
    const asked = control[6];
    control = @splat(0);
    control[6] = asked;
    return tell();
}

/// The most blocks of one request the disk's driver is given.
pub fn pieceBlocks() u32 {
    const d = disk() orelse return 0;
    return d.piece;
}
