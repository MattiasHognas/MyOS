//! `/test/vmrace`: one address space changed by several threads at once,
//! to exercise the address-space lock and the flushes that are done after
//! it is let go (`user_memory.zig`, "Unmapping after the lock";
//! `docs/locking.md`).
//!
//! Five parts, three threads beside the main one, each part bounded by
//! time or by a few rounds:
//!
//!   same range   the main thread unmaps a range and maps it again over
//!                and over (`MAP_FIXED`), and forks now and then, while
//!                the others fault in it and write and read their marks;
//!   churn        every thread maps, touches and unmaps memory of its own
//!                without asking for an address, so that each is given
//!                addresses another has just unmapped, and reads the
//!                others' while they are being unmapped;
//!   neighbours   the main thread unmaps, maps again, protects and gives
//!                back the ranges on both sides of one the others write
//!                to, which shares their page tables;
//!   protect      the main thread makes a range read-only while the
//!                others try to write to it: once `mprotect` has returned,
//!                no write may land;
//!   together     all four unmap one range at once, and once a thread's
//!                `munmap` has returned it reaches nothing there; then
//!                some map it again at its address while others unmap it.
//!
//! What is read is always zero, a fault, or a mark of the thread whose
//! place it is: never a freed page's poison or another use's contents.
//!
//! With the argument `device` it runs only this part, which needs the
//! test kernel's fake device (a private call):
//!
//!   device       the others read a device's mapping while the main
//!                thread unmaps it, maps memory over it, or unmaps more
//!                device mappings at once than an unmap keeps the holds
//!                of until its flush; the memory becomes another
//!                program's as the last hold goes, and no thread ever
//!                reads that.
//!
//! Exits with 0, or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const FUTEX = abi.FUTEX;

const PAGE = 4096;
const HUGE = 2 * 1024 * 1024;
const WORKERS = 3;
const RW = abi.PROT.READ | abi.PROT.WRITE;

const CLONE_VM = 0x100;
const CLONE_FS = 0x200;
const CLONE_FILES = 0x400;
const CLONE_SIGHAND = 0x800;
const CLONE_THREAD = 0x10000;
const CLONE_PARENT_SETTID = 0x100000;
const CLONE_CHILD_CLEARTID = 0x200000;
const THREAD_FLAGS = CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD | CLONE_PARENT_SETTID | CLONE_CHILD_CLEARTID;

const SIGSEGV = 11;
const SA_SIGINFO = 0x4;
const SA_RESTORER = 0x0400_0000;

// clone_raw(flags, stack, ptid, ctid, tls) -> tid, as in `/test/threads`;
// the restorer for signal handlers; and the two accesses that may fault,
// with where the handler sends them on: a read gives FAULTED, a write
// returns it.
comptime {
    asm (
        \\.section .text
        \\.global vr_clone
        \\vr_clone:
        \\  mov %rcx, %r10
        \\  mov $56, %eax
        \\  syscall
        \\  test %rax, %rax
        \\  jnz 1f
        \\  pop %rdi
        \\  pop %rax
        \\  call *%rax
        \\  mov %eax, %edi
        \\  mov $60, %eax
        \\  syscall
        \\  ud2
        \\1:
        \\  ret
        \\.global vr_restorer
        \\vr_restorer:
        \\  mov $15, %eax
        \\  syscall
        \\  ud2
        \\.global vr_read
        \\vr_read:
        \\  mov $-1, %rax
        \\.global vr_read_at
        \\vr_read_at:
        \\  mov (%rdi), %rax
        \\.global vr_read_end
        \\vr_read_end:
        \\  ret
        \\.global vr_write
        \\vr_write:
        \\.global vr_write_at
        \\vr_write_at:
        \\  mov %rsi, (%rdi)
        \\  xor %eax, %eax
        \\  ret
        \\.global vr_write_failed
        \\vr_write_failed:
        \\  mov $-1, %rax
        \\  ret
    );
}
extern fn vr_clone(flags: u64, stack: u64, ptid: u64, ctid: u64, tls: u64) callconv(.c) u64;
extern fn vr_restorer() callconv(.c) void;
extern fn vr_read(addr: u64) callconv(.c) u64;
extern fn vr_write(addr: u64, value: u64) callconv(.c) u64;
extern const vr_read_at: u8;
extern const vr_read_end: u8;
extern const vr_write_at: u8;
extern const vr_write_failed: u8;

/// What `vr_read` gives for an address that faulted.
const FAULTED = ~@as(u64, 0);

const Context = extern struct {
    regs: [16]u64, // r8 ... rsp, as the kernel lays them out
    rip: u64,
    rest: [15]u64,
};

const UContext = extern struct {
    flags: u64,
    link: u64,
    stack_sp: u64,
    stack_flags: i32,
    stack_size: u64,
    mcontext: Context,
    sigmask: u64,
};

/// SIGSEGV: one of the two accesses that may fault goes on as if it had
/// failed; any other fault is a failed check.
fn onSegv(_: i32, _: *anyopaque, uc: *UContext) callconv(.c) void {
    const rip = uc.mcontext.rip;
    if (rip == @intFromPtr(&vr_read_at)) {
        uc.mcontext.rip = @intFromPtr(&vr_read_end);
    } else if (rip == @intFromPtr(&vr_write_at)) {
        uc.mcontext.rip = @intFromPtr(&vr_write_failed);
    } else _ = lib.syscall(Sys.exit_group, 250, 0, 0);
}

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn futex(addr: *const std.atomic.Value(u32), op: u64, value: u32) u64 {
    return lib.syscall6(Sys.futex, @intFromPtr(addr), op, value, 0, 0, 0);
}

fn nowNs() u64 {
    var ts: abi.TimeSpec = undefined;
    _ = lib.syscall(Sys.clock_gettime, abi.CLOCK.MONOTONIC, @intFromPtr(&ts), 0);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn mapAt(addr: u64, len: u64) u64 {
    return lib.mmap(addr, len, RW, abi.MAP.FIXED);
}

// The worker threads.

const STACK_SIZE = 64 * 1024;
const ThreadFn = *const fn (usize) callconv(.c) u32;

const Handle = struct {
    tid: std.atomic.Value(u32) = .init(0),
    stack: u64 = 0,
};

var handles: [WORKERS]Handle = @splat(.{});
var stop: std.atomic.Value(u32) = .init(0);
/// The first wrong thing a worker saw (a check number), 0 if none.
var wrong: std.atomic.Value(u32) = .init(0);

fn startAll(func: ThreadFn) void {
    stop.store(0, .release);
    for (&handles, 0..) |*h, i| {
        h.stack = lib.mmap(0, STACK_SIZE, RW, abi.MAP.STACK);
        expect(!lib.isError(h.stack), 2);
        const top: [*]u64 = @ptrFromInt(h.stack + STACK_SIZE);
        (top - 1)[0] = @intFromPtr(func);
        (top - 2)[0] = i;
        expect(!lib.isError(vr_clone(THREAD_FLAGS, @intFromPtr(top - 2), @intFromPtr(&h.tid), @intFromPtr(&h.tid), 0)), 3);
    }
}

fn stopAll() void {
    stop.store(1, .release);
    for (&handles) |*h| {
        while (true) {
            const tid = h.tid.load(.acquire);
            if (tid == 0) break;
            _ = futex(&h.tid, FUTEX.WAIT, tid);
        }
        _ = lib.munmap(h.stack, STACK_SIZE);
    }
    const w = wrong.load(.acquire);
    expect(w == 0, w);
}

fn fail(check: u32) void {
    _ = wrong.cmpxchgStrong(0, check, .acq_rel, .monotonic);
}

/// A mark: whose it is in the top byte, a count below.
fn mark(owner: usize, count: u64) u64 {
    return (@as(u64, owner + 1) << 56) | (count & 0xFF_FFFF_FFFF_FFFF);
}

/// Whether `value`, read at the place of `owner`, can be there: zero, a
/// fault, or a mark of that owner.
fn plausible(value: u64, owner: usize) bool {
    return value == 0 or value == FAULTED or value >> 56 == owner + 1;
}

/// Bounded by time, with a few rounds at least: on one CPU the workers
/// leave the main thread a turn per time slice only.
fn more(round: usize, until: u64) bool {
    return round < 4 or nowNs() < until;
}

const PART_NS = 150 * std.time.ns_per_ms;

// Same range: faults racing `munmap` and `mmap` of it.

const SAME_PAGES = 512 + 32; // more than a 2 MiB page, and not aligned to one
var same_area: u64 = 0;

fn sameWorker(index: usize) callconv(.c) u32 {
    var count: u64 = 1;
    var n: usize = index * 97;
    while (stop.load(.acquire) == 0) : (n += 1) {
        const page = (n * 31) % SAME_PAGES;
        const base = same_area + page * PAGE;
        const mine = mark(index, count);
        count += 1;
        if (vr_write(base + index * 64, mine) == 0) {
            const back = vr_read(base + index * 64);
            if (back != mine and back != 0 and back != FAULTED) fail(10);
        }
        for (0..WORKERS + 1) |other| {
            if (!plausible(vr_read(base + other * 64), other)) fail(11);
        }
        const untouched = vr_read(base + 4088); // nobody writes there
        if (untouched != 0 and untouched != FAULTED) fail(12);
    }
    return 0;
}

fn sameRange() void {
    const reservation = lib.mmap(0, SAME_PAGES * PAGE + 2 * HUGE, RW, 0);
    expect(!lib.isError(reservation), 20);
    same_area = std.mem.alignForward(u64, reservation, HUGE) + 16 * PAGE;
    startAll(sameWorker);
    const until = nowNs() + PART_NS;
    var round: usize = 0;
    while (more(round, until)) : (round += 1) {
        expect(lib.munmap(same_area, SAME_PAGES * PAGE) == 0, 21);
        expect(mapAt(same_area, SAME_PAGES * PAGE) == same_area, 22);
        // Fresh memory: zeroes, or what a worker wrote since.
        for (0..SAME_PAGES) |page| {
            const bytes: [*]volatile u64 = @ptrFromInt(same_area + page * PAGE);
            for (0..WORKERS + 1) |other| expect(plausible(bytes[other * 8], other), 23);
        }
        if (round % 4 == 3) {
            const child = lib.syscall(Sys.fork, 0, 0, 0);
            if (child == 0) {
                // The child's copy, as it was: what a worker wrote, or zero.
                for (0..SAME_PAGES) |page| {
                    const bytes: [*]volatile u64 = @ptrFromInt(same_area + page * PAGE);
                    for (0..WORKERS) |other| if (!plausible(bytes[other * 8], other)) lib.exit(1);
                    bytes[WORKERS * 8] = mark(WORKERS, 7); // its own, copied on write
                }
                lib.exit(0);
            }
            var status: i32 = -1;
            expect(lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0) == child, 24);
            expect(status == 0, 25);
        }
    }
    stopAll();
    // The children's writes stayed theirs.
    for (0..SAME_PAGES) |page| {
        const bytes: [*]const u64 = @ptrFromInt(same_area + page * PAGE);
        expect(bytes[WORKERS * 8] == 0, 26);
    }
    expect(lib.munmap(reservation, SAME_PAGES * PAGE + 2 * HUGE) == 0, 27);
}

// Churn: mappings made and unmapped by every thread, at addresses the
// kernel chooses, so that one is given addresses another has just let go.

const CHURN_PAGES = 4;
var published: [WORKERS + 1]std.atomic.Value(u64) = @splat(.init(0));

fn churn(index: usize, until: ?u64) void {
    var count: u64 = 1;
    var round: usize = 0;
    while (if (until) |u| more(round, u) else stop.load(.acquire) == 0) : (round += 1) {
        const at = lib.mmap(0, CHURN_PAGES * PAGE, RW, 0);
        if (lib.isError(at)) {
            fail(30);
            return;
        }
        // A new mapping is zeroes, whatever was at its addresses before.
        for (0..CHURN_PAGES) |page| {
            const words: [*]volatile u64 = @ptrFromInt(at + page * PAGE);
            if (words[0] != 0 or words[511] != 0) fail(31);
            words[0] = mark(index, count);
        }
        published[index].store(at, .release);
        // The others' mappings, which they may be unmapping now (and a
        // third thread mapping again: then its mark).
        for (0..WORKERS + 1) |other| {
            const theirs = published[other].load(.acquire);
            if (theirs == 0) continue;
            const seen = vr_read(theirs);
            if (seen != 0 and seen != FAULTED and (seen >> 56 == 0 or seen >> 56 > WORKERS + 1)) fail(32);
        }
        for (0..CHURN_PAGES) |page| {
            const words: [*]volatile u64 = @ptrFromInt(at + page * PAGE);
            if (words[0] != mark(index, count)) fail(33);
        }
        count += 1;
        published[index].store(0, .release);
        if (lib.munmap(at, CHURN_PAGES * PAGE) != 0) fail(34);
    }
}

fn churnWorker(index: usize) callconv(.c) u32 {
    churn(index, null);
    return 0;
}

fn churnPart() void {
    startAll(churnWorker);
    churn(WORKERS, nowNs() + PART_NS);
    stopAll();
}

// Neighbours: the ranges on both sides of one being written to
// change, and share its page tables.

const SIDE_PAGES = 64;
const MIDDLE_PAGES = 8;
var middle: u64 = 0;

fn middleWorker(index: usize) callconv(.c) u32 {
    var count: u64 = 1;
    while (stop.load(.acquire) == 0) : (count += 1) {
        for (0..MIDDLE_PAGES) |page| {
            // Plain accesses: a fault here is a failed check (`onSegv`).
            const words: [*]volatile u64 = @ptrFromInt(middle + page * PAGE);
            const before = words[index * 8];
            if (count > 1 and before != mark(index, count - 1)) fail(40);
            words[index * 8] = mark(index, count);
            for (0..WORKERS) |other| if (!plausible(words[other * 8], other)) fail(41);
        }
    }
    return 0;
}

fn neighbours() void {
    const total = 2 * SIDE_PAGES + MIDDLE_PAGES;
    const reservation = lib.mmap(0, total * PAGE + 2 * HUGE, RW, 0);
    expect(!lib.isError(reservation), 50);
    // The middle across a 2 MiB boundary: each side shares a page table
    // with it.
    middle = std.mem.alignForward(u64, reservation + SIDE_PAGES * PAGE, HUGE) - MIDDLE_PAGES / 2 * PAGE;
    const low = middle - SIDE_PAGES * PAGE;
    const high = middle + MIDDLE_PAGES * PAGE;
    const side = SIDE_PAGES * PAGE;
    startAll(middleWorker);
    const until = nowNs() + PART_NS;
    var round: usize = 0;
    while (more(round, until)) : (round += 1) {
        for ([_]u64{ low, high }) |at| {
            const words: [*]volatile u64 = @ptrFromInt(at);
            words[0] = 5;
            words[side / 8 - 1] = 5; // the page next to the middle
        }
        expect(lib.munmap(low, side) == 0, 51);
        expect(mapAt(low, side) == low, 52);
        expect(lib.mprotect(high, side, abi.PROT.READ) == 0, 53);
        expect(lib.mprotect(high, side, RW) == 0, 54);
        expect(lib.syscall(Sys.madvise, high, side, abi.MADV.DONTNEED) == 0, 55);
        const words: [*]volatile u64 = @ptrFromInt(high);
        expect(words[0] == 0, 56); // given back: zero
        expect(lib.munmap(high, side) == 0, 57);
        expect(mapAt(high, side) == high, 58);
        if (round % 4 == 3) {
            const child = lib.syscall(Sys.fork, 0, 0, 0);
            if (child == 0) {
                for (0..MIDDLE_PAGES) |page| {
                    const w: [*]volatile u64 = @ptrFromInt(middle + page * PAGE);
                    for (0..WORKERS) |other| if (!plausible(w[other * 8], other)) lib.exit(1);
                    w[WORKERS * 8] = mark(WORKERS, 7);
                }
                lib.exit(0);
            }
            var status: i32 = -1;
            expect(lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0) == child, 59);
            expect(status == 0, 60);
        }
    }
    stopAll();
    for (0..MIDDLE_PAGES) |page| {
        const w: [*]const u64 = @ptrFromInt(middle + page * PAGE);
        expect(w[WORKERS * 8] == 0, 61); // the children's writes stayed theirs
        for (0..WORKERS) |other| expect(w[other * 8] >> 56 == other + 1, 62); // nothing lost
    }
    expect(lib.munmap(reservation, total * PAGE + 2 * HUGE) == 0, 63);
}

// Protect: no write lands once `mprotect` has made the range read-only.

const PROTECT_PAGES = 16;
var protected: u64 = 0;
/// How often each writer has tried to write.
var tries: [WORKERS]std.atomic.Value(u64) = @splat(.init(0));

/// Wait until every writer has tried `n` more times. (Not a number of
/// `yield`s: on one CPU each yield waits out a time slice of every
/// writer, and 25 of them a round made this part take 15 s there.)
fn writersTry(n: u64) void {
    var from: [WORKERS]u64 = undefined;
    for (&from, &tries) |*f, *t| f.* = t.load(.acquire);
    while (true) {
        var behind = false;
        for (from, &tries) |f, *t| {
            if (t.load(.acquire) - f < n) behind = true;
        }
        if (!behind) return;
        lib.yield();
    }
}

fn writer(index: usize) callconv(.c) u32 {
    var count: u64 = 1;
    var n: usize = index;
    while (stop.load(.acquire) == 0) : (n += 1) {
        const at = protected + (n % PROTECT_PAGES) * PAGE + index * 64;
        if (vr_write(at, mark(index, count)) == 0) count += 1;
        _ = tries[index].fetchAdd(1, .monotonic);
    }
    return 0;
}

fn protectPart() void {
    protected = lib.mmap(0, PROTECT_PAGES * PAGE, RW, 0);
    expect(!lib.isError(protected), 70);
    var snapshot: [PROTECT_PAGES * WORKERS]u64 = undefined;
    startAll(writer);
    const until = nowNs() + PART_NS;
    var round: usize = 0;
    while (more(round, until)) : (round += 1) {
        expect(lib.mprotect(protected, PROTECT_PAGES * PAGE, abi.PROT.READ) == 0, 71);
        for (0..PROTECT_PAGES) |page| {
            const words: [*]const volatile u64 = @ptrFromInt(protected + page * PAGE);
            for (0..WORKERS) |w| snapshot[page * WORKERS + w] = words[w * 8];
        }
        writersTry(4 * PROTECT_PAGES); // the writers keep trying: every page, several times
        for (0..PROTECT_PAGES) |page| {
            const words: [*]const volatile u64 = @ptrFromInt(protected + page * PAGE);
            for (0..WORKERS) |w| expect(words[w * 8] == snapshot[page * WORKERS + w], 72);
        }
        expect(lib.mprotect(protected, PROTECT_PAGES * PAGE, RW) == 0, 73);
        writersTry(PROTECT_PAGES); // and write again, every page
    }
    stopAll();
    expect(lib.munmap(protected, PROTECT_PAGES * PAGE) == 0, 74);
}

// Together: every thread unmaps the same range at once; then some map
// it again at its address while the others unmap it.

const TOGETHER_PAGES = 16;
const TOGETHER_ROUNDS = 40;
var together: u64 = 0;
var arrived: std.atomic.Value(u64) = .init(0);

/// Wait until all four threads have come here `k` times.
fn barrier(k: u64) void {
    _ = arrived.fetchAdd(1, .acq_rel);
    while (arrived.load(.acquire) < k * (WORKERS + 1)) lib.yield();
}

fn togetherRounds(index: usize) void {
    var k: u64 = 0;
    for (0..TOGETHER_ROUNDS) |round| {
        // Everyone has the range in its TLB.
        k += 1;
        barrier(k);
        for (0..TOGETHER_PAGES) |page| {
            if (vr_read(together + page * PAGE) == FAULTED) fail(80);
        }
        k += 1;
        barrier(k);
        // All unmap it at once: once one's `munmap` has returned, nothing
        // of it is left to reach, whoever else is unmapping it still.
        if (lib.munmap(together, TOGETHER_PAGES * PAGE) != 0) fail(81);
        for (0..TOGETHER_PAGES) |page| {
            if (vr_read(together + page * PAGE) != FAULTED) fail(82);
        }
        k += 1;
        barrier(k);
        // Half map it again at its address, half unmap it: what a thread
        // reads back of its own write is its write, zero or a fault.
        if ((index + round) % 2 == 0) {
            if (mapAt(together, TOGETHER_PAGES * PAGE) != together) fail(83);
        } else if (lib.munmap(together, TOGETHER_PAGES * PAGE) != 0) fail(84);
        for (0..TOGETHER_PAGES) |page| {
            const at = together + page * PAGE + index * 64;
            const mine = mark(index, round + 1);
            if (vr_write(at, mine) == 0) {
                const back = vr_read(at);
                if (back != mine and back != 0 and back != FAULTED) fail(85);
            }
        }
        k += 1;
        barrier(k);
        // The main thread maps it for the next round.
        if (index == WORKERS) {
            if (mapAt(together, TOGETHER_PAGES * PAGE) != together) fail(86);
            for (0..TOGETHER_PAGES) |page| @as(*volatile u64, @ptrFromInt(together + page * PAGE)).* = 1;
        }
    }
}

fn togetherWorker(index: usize) callconv(.c) u32 {
    togetherRounds(index);
    return 0;
}

fn togetherPart() void {
    together = lib.mmap(0, TOGETHER_PAGES * PAGE, RW, 0);
    expect(!lib.isError(together), 87);
    for (0..TOGETHER_PAGES) |page| @as(*volatile u64, @ptrFromInt(together + page * PAGE)).* = 1;
    arrived.store(0, .release);
    startAll(togetherWorker);
    togetherRounds(WORKERS);
    stopAll();
    expect(lib.munmap(together, TOGETHER_PAGES * PAGE) == 0, 88);
}

// Device: a device's memory given to another program as its mapping goes.

/// What the test kernel's fake device holds (`tests/kernel/helpers.zig`,
/// `setFakeDeviceCall`): its own contents while mapped, and what another
/// program's look like once its last mapping is gone.
const SYS_FAKE_DEVICE = Sys.PRIVATE_BASE + 0x130;
const FAKE_OWN: u64 = 0x0D0D_0D0D_0D0D_0D0D;
const FAKE_OTHER: u64 = 0x0BAD_0BAD_0BAD_0BAD;
const DEVICE_ROUNDS = 12;
/// More device mappings than one unmap keeps the holds of until its
/// flush (`vm_regions.Kept.MAX`): unmapped the other way, under the lock.
const DEVICE_MANY = 5;

var device_area: u64 = 0;
var device_pages: std.atomic.Value(u64) = .init(0);
/// Bumped as each round starts; a worker that has read every page of the
/// round's mapping sets its bit in `device_seen`.
var device_round: std.atomic.Value(u64) = .init(0);
var device_seen: std.atomic.Value(u64) = .init(0);

fn deviceWorker(index: usize) callconv(.c) u32 {
    var seen_round: u64 = 0;
    while (stop.load(.acquire) == 0) {
        const round = device_round.load(.acquire);
        const pages = device_pages.load(.acquire);
        var all_own = pages != 0;
        for (0..pages) |page| {
            const value = vr_read(device_area + page * PAGE);
            // Never the memory's next owner's: once the hold is given up,
            // no translation of the old mapping is left on any CPU.
            if (value == FAKE_OTHER) fail(90);
            if (value != FAKE_OWN) all_own = false;
            if (value != FAKE_OWN and value != FAULTED and value != 0) fail(91);
        }
        if (all_own and round != seen_round and round == device_round.load(.acquire)) {
            seen_round = round;
            _ = device_seen.fetchOr(@as(u64, 1) << @intCast(index), .acq_rel);
        }
    }
    return 0;
}

fn mapDevice(pages: u64) void {
    for (0..pages) |page| {
        const at = device_area + page * PAGE;
        expect(lib.syscall(SYS_FAKE_DEVICE, at, 0, 0) == at, 92);
        expect(@as(*volatile u64, @ptrFromInt(at)).* == FAKE_OWN, 93);
    }
    device_seen.store(0, .release);
    device_pages.store(pages, .release);
    _ = device_round.fetchAdd(1, .acq_rel);
    // Every worker reads it (has it in its TLB) before it goes.
    const deadline = nowNs() + 2 * std.time.ns_per_s;
    while (device_seen.load(.acquire) != (1 << WORKERS) - 1 and nowNs() < deadline) lib.yield();
}

/// Workers keep reading a device's mapping while the main thread unmaps
/// it (`munmap`, its holds kept until the flush), maps memory over it
/// (`MAP_FIXED`, flushed under the lock), and unmaps more device
/// mappings at once than are kept (flushed under the lock): none of
/// them ever reads what the memory holds after the last hold is gone.
fn devicePart() void {
    const reservation = lib.mmap(0, (DEVICE_MANY + 2) * PAGE, abi.PROT.NONE, 0);
    expect(!lib.isError(reservation), 94);
    device_area = reservation + PAGE;
    expect(lib.munmap(device_area, DEVICE_MANY * PAGE) == 0, 95);
    startAll(deviceWorker);
    for (0..DEVICE_ROUNDS) |round| {
        switch (round % 3) {
            0 => {
                mapDevice(1);
                expect(lib.munmap(device_area, PAGE) == 0, 96);
            },
            1 => {
                mapDevice(1);
                expect(mapAt(device_area, PAGE) == device_area, 97);
                expect(lib.munmap(device_area, PAGE) == 0, 98);
            },
            else => {
                mapDevice(DEVICE_MANY);
                expect(lib.munmap(device_area, DEVICE_MANY * PAGE) == 0, 99);
            },
        }
        device_pages.store(0, .release);
    }
    stopAll();
    expect(lib.munmap(reservation, (DEVICE_MANY + 2) * PAGE) == 0, 100);
}

pub fn main() noreturn {
    const act = abi.SigAction{ .handler = @intFromPtr(&onSegv), .flags = SA_SIGINFO | SA_RESTORER, .restorer = @intFromPtr(&vr_restorer), .mask = 0 };
    expect(lib.syscall6(Sys.rt_sigaction, SIGSEGV, @intFromPtr(&act), 0, abi.SIGSET_SIZE, 0, 0) == 0, 1);
    const args = lib.argv();
    if (args.len > 1 and std.mem.eql(u8, std.mem.span(args[1]), "device")) {
        devicePart();
        _ = lib.syscall(Sys.exit_group, 0, 0, 0);
        unreachable;
    }
    sameRange();
    churnPart();
    neighbours();
    protectPart();
    togetherPart();
    _ = lib.syscall(Sys.exit_group, 0, 0, 0);
    unreachable;
}
