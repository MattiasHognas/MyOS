//! Counters that are always on: what the kernel spends its time on,
//! cheap enough never to turn off (an `rdtsc` and a few additions to the
//! running CPU's own memory each), so that a slow path is found by
//! looking, not guessing.
//!
//!   /proc/syscalls   per system call, machine-wide: calls, total time,
//!                    and how long they took, in powers of two (every call
//!                    counted, one in `TIME_EVERY` timed)
//!   /proc/lockstat   per lock class (`lock_order.Rank`): acquisitions that
//!                    had to wait, and how long they waited
//!   /proc/<pid>/schedstat  as Linux's: time running, time ready but not
//!                    running, and time slices, summed over its threads
//!
//! Each CPU counts into its own table (`PerCpu.syscall_stats`, made when
//! it comes up; `PerCpu.lock_contended`), so no two CPUs write one line,
//! except that a thread moved at the instant it counts a system call may
//! add it to the CPU it left, racing that CPU: a count lost now and then.
//! Reading adds the CPUs up; a read while counting goes on may be a count
//! behind.
//!
//! Times are TSC cycles, shown in nanoseconds (`clock.tscHz`); without an
//! invariant TSC they are shown as cycles.

const std = @import("std");

const abi = @import("abi");
const cpu = @import("../arch/x86_64/cpu.zig");
const percpu = @import("../arch/x86_64/percpu.zig");
const heap = @import("heap.zig");
const clock = @import("clock.zig");
const lock_order = @import("sync/lock_order.zig");

/// System-call numbers counted: Linux's x86-64 calls are all below.
pub const SYSCALLS = 512;
/// Latency classes: below 2^(BUCKET0+1) cycles, then each a power of two
/// more, the last one everything above.
pub const BUCKETS = 16;
const BUCKET0 = 6;

/// One system call's counts: calls, and of the timed ones their cycles
/// and how they spread over `BUCKETS`.
pub const SyscallStat = struct {
    /// Every call.
    count: u64 = 0,
    /// The calls timed (one in `TIME_EVERY`), their cycles and latencies.
    timed: u64 = 0,
    cycles: u64 = 0,
    buckets: [BUCKETS]u32 = @splat(0),
};

/// One call in this many is timed: reading the TSC twice costs more than
/// a cheap system call does (under KVM above all), so every call is
/// counted and a sample of them timed.
pub const TIME_EVERY = 64;

pub const SyscallTable = [SYSCALLS]SyscallStat;

/// The cycles from `since` to `now`, two readings of the time-stamp
/// counter: 0 if `since` is the later one. That happens when the two
/// were read on different CPUs a moment apart, or `since` was written by
/// another CPU after `now` was read; a plain difference would wrap to
/// nearly 2^64 then, and overflow whatever it is added to.
pub fn cyclesSince(now: u64, since: u64) u64 {
    return now -| since;
}

/// What a thread has had of its CPU by `now`: `run_cycles`, counted up
/// to its last switch, and, if it is on a CPU, the slice it is in, which
/// began at `since` (0: none yet). Read without stopping the thread, so
/// `since` may be later than `now`: no time then.
pub fn runSoFar(run_cycles: u64, on_cpu: bool, since: u64, now: u64) u64 {
    return run_cycles +| (if (on_cpu and since != 0) cyclesSince(now, since) else 0);
}

/// The time-stamp counter.
pub inline fn rdtsc() u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("rdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

fn bucketOf(cycles: u64) usize {
    const log = if (cycles == 0) 0 else 63 - @clz(cycles);
    return @min(BUCKETS - 1, log -| BUCKET0);
}

/// Make the running CPU's table of system calls: when it comes up, so
/// that its memory is there from the start, not taken in the middle of
/// some program's call. Without memory for it, the CPU counts nothing.
pub fn initCpu() void {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const c = percpu.currentIfReady() orelse return;
    if (c.syscall_stats != null) return;
    const t = heap.allocator.create(SyscallTable) catch return;
    t.* = @splat(.{});
    c.syscall_stats = t;
}

/// A system call `number` is about to be made: count it on this CPU, and
/// return the TSC if it is one of those timed (to give to `syscallEnd`).
/// Interrupts stay on: turning them off and on again costs more than the
/// counting. A thread moved to another CPU between finding the table and
/// adding to it may lose a count to the other CPU's own: statistics.
pub fn syscallStart(number: u64) ?u64 {
    if (number >= SYSCALLS) return null;
    const c = percpu.currentIfReady() orelse return null;
    const table: *SyscallTable = @ptrCast(@alignCast(c.syscall_stats orelse return null));
    const s = &table[@intCast(number)];
    s.count += 1;
    if (s.count % TIME_EVERY != 0) return null;
    return rdtsc();
}

/// The timed call `number`, started at `start`, has returned.
pub fn syscallEnd(number: u64, start: u64) void {
    const cycles = rdtsc() -% start;
    const c = percpu.currentIfReady() orelse return;
    const table: *SyscallTable = @ptrCast(@alignCast(c.syscall_stats orelse return));
    const s = &table[@intCast(number)];
    s.timed += 1;
    s.cycles += cycles;
    s.buckets[bucketOf(cycles)] += 1;
}

/// A lock of `rank` was taken after waiting `cycles` for it. Interrupts
/// are off (the lock is being taken).
pub fn contended(rank: lock_order.Rank, cycles: u64) void {
    const c = percpu.currentIfReady() orelse return;
    const i = @backingInt(rank);
    c.lock_contended[i] +%= 1;
    c.lock_wait_cycles[i] +%= cycles;
}

/// Cycles as nanoseconds, if the TSC's rate is known.
pub fn toNs(cycles: u64) u64 {
    const hz = clock.tscHz();
    if (hz == 0) return cycles;
    return @intCast(@as(u128, cycles) * std.time.ns_per_s / hz);
}

/// The name Linux gives system call `n`, where MyOS knows it.
pub fn syscallName(n: usize) ?[]const u8 {
    const names = comptime blk: {
        @setEvalBranchQuota(100_000);
        var table: [SYSCALLS]?[]const u8 = @splat(null);
        for (std.meta.declarations(abi.Sys)) |d| {
            const v = @field(abi.Sys, d);
            if (@TypeOf(v) != comptime_int or v < 0 or v >= SYSCALLS) continue;
            if (table[v] == null) table[v] = d;
        }
        break :blk table;
    };
    return names[n];
}

/// The text of `/proc/syscalls`: a line for each call made since boot,
/// with its total and average time in nanoseconds and the count in each
/// latency class (the first below 128 cycles, each next one twice as
/// long), all CPUs added up.
pub fn syscallReport(allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "# number name calls total_ns avg_ns buckets(<128 cycles, then x2 each; of the calls timed, one in 64)\n");
    const sums = try allocator.create(SyscallTable);
    defer allocator.destroy(sums);
    sums.* = @splat(.{});
    for (0..percpu.count()) |i| {
        const table: *const SyscallTable = @ptrCast(@alignCast(percpu.get(i).syscall_stats orelse continue));
        for (table, sums) |s, *sum| {
            sum.count += s.count;
            sum.timed += s.timed;
            sum.cycles += s.cycles;
            for (s.buckets, &sum.buckets) |b, *sb| sb.* += b;
        }
    }
    for (sums, 0..) |s, n| {
        if (s.count == 0) continue;
        // The total from the calls timed, as if every call took their average.
        const avg = if (s.timed == 0) 0 else s.cycles / s.timed;
        try out.print(allocator, "{d} {s} {d} {d} {d}", .{ n, syscallName(n) orelse "?", s.count, toNs(avg * s.count), toNs(avg) });
        for (s.buckets) |b| try out.print(allocator, " {d}", .{b});
        try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

/// The text of `/proc/lockstat`: for each lock class that had to wait,
/// how often and for how long in all, all CPUs added up.
pub fn lockReport(allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "# class contended wait_ns\n");
    // A loop, not unrolled: each unrolled `print` would add to the frame.
    for (std.enums.values(lock_order.Rank)) |rank| {
        var n: u64 = 0;
        var cycles: u64 = 0;
        for (0..percpu.count()) |i| {
            const c = percpu.get(i);
            n += c.lock_contended[@backingInt(rank)];
            cycles += c.lock_wait_cycles[@backingInt(rank)];
        }
        try out.print(allocator, "{s} {d} {d}\n", .{ @tagName(rank), n, toNs(cycles) });
    }
    return out.toOwnedSlice(allocator);
}
