//! `/test/preempt`: make long syscalls while another copy of this program
//! does the same, so the timer preempts each of them in the middle of a
//! syscall. Every call goes through `checked.call`, which notices a register
//! that came back wrong, and the data read must be the same every time.
//!
//! Under the kernel case's probes (`tests/kernel/helpers.zig`,
//! `PROBE_TICKS`) it runs until the timer has been seen where the case
//! wants it, counted in ticks, not in time: first only reading (nearly all
//! of its time in the kernel) until three ticks came inside a syscall, then
//! only computing (all of it in ring 3) until three came there. A CPU that
//! runs it takes a tick at least every 10 ms of its running, so that ends
//! in a few dozen of its ticks however busy the host is. (It read a fixed
//! amount before, a millisecond under KVM, shorter than a tick: a CPU set
//! its timer a tick ahead when it came out of idle to run it, so most runs
//! took no tick at all, and in a 10 s limit a busy host left 2.) Without
//! the probes (the number unknown) it reads a fixed amount.
//!
//! Exits with 0 if every check passes, otherwise with the number of the
//! first failing check.

const std = @import("std");
const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const Sys = lib.Sys;

const checked = @import("checked.zig");

/// Bytes to read in total when the kernel does not count ticks.
const TARGET_BYTES = 3 * 1024 * 1024;

/// Test-only syscall: the ticks the probes saw inside syscalls (low half)
/// and in ring 3 (high half). Must match `tests/kernel/helpers.zig`.
const PROBE_TICKS = Sys.PRIVATE_BASE + 0x103;

/// Ticks wanted in each place.
const WANTED = 3;

/// Given up after this long by the program's own clock: only a kernel
/// whose timer never comes takes that long (a few hundred ms otherwise).
const GIVE_UP_NS = 30 * std.time.ns_per_s;

var buf: [64 * 1024]u8 = undefined;

/// Stop with exit status `code`.
fn fail(code: u64) noreturn {
    lib.exit(code);
}

/// Read `/test/hello` to the end in large reads and return a checksum of it
/// (if `sum`) and its size.
fn readAll(total: *u64, sum: bool) u64 {
    const fd = checked.call3(Sys.open, @intFromPtr("/test/hello"), 0, 0, .{ .flags = 0x4C5 }) orelse fail(1);
    if (lib.isError(fd)) fail(2);
    var h: u64 = 0xcbf29ce484222325;
    while (true) {
        const n = checked.call3(Sys.read, fd, @intFromPtr(&buf), buf.len, .{ .flags = 0x891 }) orelse fail(3);
        if (lib.isError(n) or n > buf.len) fail(4);
        if (n == 0) break;
        if (sum) h = hash(h, buf[0..n]);
        total.* += n;
    }
    if (checked.call3(Sys.close, fd, 0, 0, .{}) != 0) fail(5);
    return h;
}

/// FNV-1a of `bytes` on from `h`, eight bytes a step.
fn hash(start: u64, bytes: []const u8) u64 {
    var h = start;
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) h = (h ^ std.mem.readInt(u64, bytes[i..][0..8], .little)) *% 0x100000001b3;
    for (bytes[i..]) |b| h = (h ^ b) *% 0x100000001b3;
    return h;
}

/// The probes' counts: inside syscalls, in ring 3.
fn ticks() struct { syscall: u32, user: u32 } {
    const r = lib.syscall(PROBE_TICKS, 0, 0, 0);
    return .{ .syscall = @truncate(r), .user = @truncate(r >> 32) };
}

fn nanos() u64 {
    var ts: [2]u64 = undefined;
    _ = lib.syscall(Sys.clock_gettime, 1, @intFromPtr(&ts), 0); // CLOCK_MONOTONIC
    return ts[0] * std.time.ns_per_s + ts[1];
}

/// Program entry point.
pub fn main() noreturn {
    var total: u64 = 0;
    const first = readAll(&total, true);
    if (total == 0) fail(6);
    if (lib.syscall(PROBE_TICKS, 0, 0, 0) == lib.err(.NOSYS)) {
        while (total < TARGET_BYTES) {
            if (readAll(&total, true) != first) fail(7);
        }
        lib.exit(0);
    }
    const give_up = nanos() + GIVE_UP_NS;
    // In the kernel: reads alone, each of the whole file (hashing it would
    // be most of the time, in ring 3; it is hashed at the end).
    const size = total;
    while (ticks().syscall < WANTED) {
        var got: u64 = 0;
        _ = readAll(&got, false);
        if (got != size) fail(7);
        if (nanos() > give_up) fail(8);
    }
    // In ring 3: the file's last piece hashed over and over, no call
    // between but the look at the counts.
    var h: u64 = 0;
    while (ticks().user < WANTED) {
        for (0..64) |_| h = hash(h, &buf);
        if (nanos() > give_up) fail(9);
    }
    std.mem.doNotOptimizeAway(h);
    if (readAll(&total, true) != first) fail(7);
    lib.exit(0);
}
