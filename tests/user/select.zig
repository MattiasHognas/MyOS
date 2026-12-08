//! `/test/select`: `select`, `pselect6` and `ppoll`, which glibc's
//! `select` and `pselect`, apt's wait for its fetch methods and many an
//! event loop are made of. The three sets of `select` written back with
//! what is ready (data, room, an end of file), their count, a descriptor
//! that is not open (`EBADF`), descriptors past the first 64, the wait
//! and what is written back as left of it, a wait ended by another
//! process's write and by a signal; `pselect6` and `ppoll` with a mask
//! that lets a signal in only while they wait. Exits with 0, or with the
//! number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const POLL = abi.POLL;

const SIGUSR1 = 10;
const SA_RESTORER = 0x0400_0000;
const SIG_BLOCK = 0;

comptime {
    asm (
        \\.section .text
        \\.global select_restorer
        \\select_restorer:
        \\  mov $15, %eax
        \\  syscall
        \\  ud2
    );
}
extern fn select_restorer() callconv(.c) void;

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

var usr1_count: std.atomic.Value(u32) = .init(0);
fn onUsr1(_: i32) callconv(.c) void {
    _ = usr1_count.fetchAdd(1, .monotonic);
}

/// A set of descriptors as `select` takes it: 1024 bits.
const Set = [16]u64;

fn setOf(fds: []const u64) Set {
    var s: Set = @splat(0);
    for (fds) |fd| s[fd / 64] |= @as(u64, 1) << @intCast(fd % 64);
    return s;
}

fn has(s: *const Set, fd: u64) bool {
    return s[fd / 64] & (@as(u64, 1) << @intCast(fd % 64)) != 0;
}

fn count(s: *const Set) usize {
    var n: usize = 0;
    for (s) |w| n += @popCount(w);
    return n;
}

fn ptr(p: anytype) u64 {
    return @intFromPtr(p);
}

fn select(nfds: u64, r: ?*Set, w: ?*Set, e: ?*Set, tv: ?*abi.TimeVal) u64 {
    return lib.syscall6(Sys.select, nfds, if (r) |p| ptr(p) else 0, if (w) |p| ptr(p) else 0, if (e) |p| ptr(p) else 0, if (tv) |p| ptr(p) else 0, 0);
}

fn pselect(nfds: u64, r: ?*Set, w: ?*Set, ts: ?*abi.TimeSpec, sig: u64) u64 {
    return lib.syscall6(Sys.pselect6, nfds, if (r) |p| ptr(p) else 0, if (w) |p| ptr(p) else 0, 0, if (ts) |p| ptr(p) else 0, sig);
}

fn ppoll(fds: []abi.PollFd, ts: ?*abi.TimeSpec, mask: u64, size: u64) u64 {
    return lib.syscall6(Sys.ppoll, ptr(fds.ptr), fds.len, if (ts) |p| ptr(p) else 0, mask, size, 0);
}

fn nowMs() u64 {
    var ts: abi.TimeSpec = undefined;
    _ = lib.syscall(Sys.clock_gettime, abi.CLOCK.MONOTONIC, ptr(&ts), 0);
    return @intCast(ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000));
}

fn sleepMs(ms: u64) void {
    const ts: abi.TimeSpec = .{ .sec = 0, .nsec = @intCast(ms * 1_000_000) };
    _ = lib.syscall(Sys.nanosleep, ptr(&ts), 0, 0);
}

/// A child that does `what` after `ms` milliseconds: writes a byte to
/// `arg`, or sends `SIGUSR1` to the process `arg`.
fn later(ms: u64, what: enum { write, signal }, arg: u64) u64 {
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child != 0) return child;
    sleepMs(ms);
    switch (what) {
        .write => _ = lib.syscall(Sys.write, arg, ptr("x"), 1),
        .signal => _ = lib.syscall(Sys.kill, arg, SIGUSR1, 0),
    }
    lib.exit(0);
}

fn reap(child: u64, check: u64) void {
    var status: i32 = -1;
    expect(lib.syscall6(Sys.wait4, child, ptr(&status), 0, 0, 0, 0) == child and status == 0, check);
}

pub fn main() noreturn {
    var p: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, ptr(&p), 0, 0) == 0, 1);
    const rd: u64 = @intCast(p[0]);
    const wr: u64 = @intCast(p[1]);
    const nfds = @max(rd, wr) + 1;
    var byte: [8]u8 = undefined;

    // --- select: nothing to read, room to write; the sets say which.
    {
        var r = setOf(&.{rd});
        var tv: abi.TimeVal = .{ .sec = 0, .usec = 0 };
        expect(select(nfds, &r, null, null, &tv) == 0 and count(&r) == 0, 2); // not ready: its bit is gone
        expect(tv.sec == 0 and tv.usec == 0, 3);
        r = setOf(&.{rd});
        var w = setOf(&.{wr});
        var e = setOf(&.{ rd, wr });
        expect(select(nfds, &r, &w, &e, &tv) == 1 and count(&r) == 0 and has(&w, wr) and count(&w) == 1 and count(&e) == 0, 4);
        // Something to read: counted in each set it is ready in.
        expect(lib.syscall(Sys.write, wr, ptr("ab"), 2) == 2, 5);
        r = setOf(&.{rd});
        w = setOf(&.{wr});
        expect(select(nfds, &r, &w, null, null) == 2 and has(&r, rd) and has(&w, wr), 6);
        // Bits from `nfds` up are not looked at, and stay.
        r = setOf(&.{ rd, 900 });
        expect(select(nfds, &r, null, null, null) == 1 and has(&r, rd) and has(&r, 900), 7);
        // No sets at all: a sleep.
        tv = .{ .sec = 0, .usec = 30_000 };
        const before = nowMs();
        expect(select(0, null, null, null, &tv) == 0 and nowMs() - before >= 20 and tv.sec == 0 and tv.usec == 0, 8);
        expect(lib.read(rd, byte[0..2]) == 2, 9);
    }

    // --- Its refusals.
    {
        var tv: abi.TimeVal = .{ .sec = 0, .usec = 0 };
        var r = setOf(&.{ rd, 500 });
        expect(select(501, &r, null, null, &tv) == lib.err(.BADF), 10); // 500 is not open
        expect(has(&r, 500) and has(&r, rd), 11); // and the set is as it was
        expect(select(~@as(u64, 0), &r, null, null, &tv) == lib.err(.INVAL), 12); // -1
        tv = .{ .sec = 0, .usec = 1_000_000 };
        r = setOf(&.{rd});
        expect(select(nfds, &r, null, null, &tv) == lib.err(.INVAL), 13);
        tv = .{ .sec = -1, .usec = 0 };
        expect(select(nfds, &r, null, null, &tv) == lib.err(.INVAL), 14);
        expect(select(nfds, @ptrFromInt(0x1000_0000), null, null, null) == lib.err(.FAULT), 15);
        expect(select(nfds, &r, null, null, @ptrFromInt(0x1000_0000)) == lib.err(.FAULT), 16);
        // More than a process can have open: as many as it can.
        tv = .{ .sec = 0, .usec = 0 };
        var big: [64]u64 = @splat(0);
        expect(lib.syscall6(Sys.select, 4096, ptr(&big), 0, 0, ptr(&tv), 0) == 0, 17);
    }

    // --- A wait that times out, and one that another process ends: what
    // was left of the time is written back.
    {
        var r = setOf(&.{rd});
        var tv: abi.TimeVal = .{ .sec = 0, .usec = 50_000 };
        const before = nowMs();
        expect(select(nfds, &r, null, null, &tv) == 0 and count(&r) == 0, 20);
        expect(nowMs() - before >= 40 and tv.sec == 0 and tv.usec == 0, 21);
        const child = later(30, .write, wr);
        r = setOf(&.{rd});
        tv = .{ .sec = 20, .usec = 0 };
        expect(select(nfds, &r, null, null, &tv) == 1 and has(&r, rd), 22);
        expect(tv.sec >= 10 and tv.sec < 20 and tv.usec >= 0 and tv.usec < 1_000_000, 23);
        expect(lib.read(rd, byte[0..1]) == 1, 24);
        reap(child, 25);
    }

    // --- Descriptors past the first 64 (the sets are longer than a word).
    {
        expect(lib.syscall(Sys.dup2, rd, 200, 0) == 200 and lib.syscall(Sys.dup2, wr, 333, 0) == 333, 30);
        var r = setOf(&.{ rd, 200 });
        var w = setOf(&.{333});
        var tv: abi.TimeVal = .{ .sec = 0, .usec = 0 };
        expect(select(334, &r, &w, null, &tv) == 1 and count(&r) == 0 and has(&w, 333), 31);
        expect(lib.syscall(Sys.write, 333, ptr("c"), 1) == 1, 32);
        r = setOf(&.{ rd, 200 });
        w = setOf(&.{333});
        expect(select(334, &r, &w, null, null) == 3 and has(&r, rd) and has(&r, 200) and has(&w, 333), 33);
        expect(lib.read(200, byte[0..1]) == 1, 34);
        // Woken through the long sets too.
        const child = later(30, .write, 333);
        r = setOf(&.{200});
        expect(select(201, &r, null, null, null) == 1 and has(&r, 200), 35);
        expect(lib.read(rd, byte[0..1]) == 1, 36);
        reap(child, 37);
        _ = lib.close(200);
        _ = lib.close(333);
    }

    // --- pselect6: its time is a timespec, written back; its sixth
    // argument points at a mask's address and size.
    const act = abi.SigAction{ .handler = ptr(&onUsr1), .flags = SA_RESTORER, .restorer = ptr(&select_restorer), .mask = 0 };
    expect(lib.syscall6(Sys.rt_sigaction, SIGUSR1, ptr(&act), 0, abi.SIGSET_SIZE, 0, 0) == 0, 40);
    const usr1: u64 = 1 << (SIGUSR1 - 1);
    expect(lib.syscall6(Sys.rt_sigprocmask, SIG_BLOCK, ptr(&usr1), 0, abi.SIGSET_SIZE, 0, 0) == 0, 41);
    const me = lib.syscall(Sys.getpid, 0, 0, 0);
    const none: u64 = 0;
    {
        var r = setOf(&.{rd});
        var ts: abi.TimeSpec = .{ .sec = 0, .nsec = 30_000_000 };
        const before = nowMs();
        expect(pselect(nfds, &r, null, &ts, 0) == 0 and count(&r) == 0 and nowMs() - before >= 20, 42);
        expect(ts.sec == 0 and ts.nsec == 0, 43);
        // No mask given (a null address): the signal stays blocked, and
        // the wait runs out.
        var child = later(10, .signal, me);
        var sig = [2]u64{ 0, abi.SIGSET_SIZE };
        r = setOf(&.{rd});
        ts = .{ .sec = 0, .nsec = 60_000_000 };
        expect(pselect(nfds, &r, null, &ts, ptr(&sig)) == 0 and usr1_count.load(.monotonic) == 0, 44);
        reap(child, 45);
        // With a mask that lets it in: it is pending, so the call ends
        // at once, the handler runs, and the thread's own mask is back.
        sig = .{ ptr(&none), abi.SIGSET_SIZE };
        r = setOf(&.{rd});
        ts = .{ .sec = 20, .nsec = 0 };
        expect(pselect(nfds, &r, null, &ts, ptr(&sig)) == lib.err(.INTR) and usr1_count.load(.monotonic) == 1, 46);
        expect(has(&r, rd), 47); // interrupted: the sets are as they were
        var now_mask: u64 = 0;
        expect(lib.syscall6(Sys.rt_sigprocmask, SIG_BLOCK, 0, ptr(&now_mask), abi.SIGSET_SIZE, 0, 0) == 0 and now_mask & usr1 != 0, 48);
        // And one that comes while it waits.
        child = later(30, .signal, me);
        r = setOf(&.{rd});
        ts = .{ .sec = 20, .nsec = 0 };
        expect(pselect(nfds, &r, null, &ts, ptr(&sig)) == lib.err(.INTR) and usr1_count.load(.monotonic) == 2, 49);
        reap(child, 50);
        // Ready with a mask: the count, and no signal was let in.
        expect(lib.syscall(Sys.write, wr, ptr("d"), 1) == 1, 51);
        r = setOf(&.{rd});
        expect(pselect(nfds, &r, null, null, ptr(&sig)) == 1 and has(&r, rd) and usr1_count.load(.monotonic) == 2, 52);
        expect(lib.read(rd, byte[0..1]) == 1, 53);
        // A mask of another size, a time that is none, addresses that are none.
        sig = .{ ptr(&none), 4 };
        expect(pselect(nfds, &r, null, null, ptr(&sig)) == lib.err(.INVAL), 54);
        ts = .{ .sec = 0, .nsec = 1_000_000_000 };
        expect(pselect(nfds, &r, null, &ts, 0) == lib.err(.INVAL), 55);
        expect(pselect(nfds, &r, null, null, 0x1000_0000) == lib.err(.FAULT), 56);
        sig = .{ 0x1000_0000, abi.SIGSET_SIZE };
        expect(pselect(nfds, &r, null, null, ptr(&sig)) == lib.err(.FAULT), 57);
    }

    // --- ppoll: poll with a timespec and a mask.
    {
        var fds = [2]abi.PollFd{
            .{ .fd = @intCast(rd), .events = POLL.IN, .revents = 0 },
            .{ .fd = @intCast(wr), .events = POLL.OUT, .revents = 0 },
        };
        var ts: abi.TimeSpec = .{ .sec = 0, .nsec = 0 };
        expect(ppoll(&fds, &ts, 0, 0) == 1 and fds[0].revents == 0 and fds[1].revents == POLL.OUT, 60);
        ts = .{ .sec = 0, .nsec = 30_000_000 };
        const before = nowMs();
        expect(ppoll(fds[0..1], &ts, 0, 0) == 0 and nowMs() - before >= 20 and ts.sec == 0 and ts.nsec == 0, 61);
        // Ended by a write, with time left; a null time waits for ever.
        var child = later(30, .write, wr);
        ts = .{ .sec = 20, .nsec = 0 };
        expect(ppoll(fds[0..1], &ts, 0, 0) == 1 and fds[0].revents == POLL.IN, 62);
        expect(ts.sec >= 10 and ts.sec < 20 and ts.nsec >= 0 and ts.nsec < 1_000_000_000, 63);
        expect(ppoll(fds[0..1], null, 0, 0) == 1, 64);
        expect(lib.read(rd, byte[0..1]) == 1, 65);
        reap(child, 66);
        // The mask lets the signal in while it waits, and is taken back.
        child = later(30, .signal, me);
        ts = .{ .sec = 20, .nsec = 0 };
        expect(ppoll(fds[0..1], &ts, ptr(&none), abi.SIGSET_SIZE) == lib.err(.INTR) and usr1_count.load(.monotonic) == 3, 67);
        reap(child, 68);
        var now_mask: u64 = 0;
        expect(lib.syscall6(Sys.rt_sigprocmask, SIG_BLOCK, 0, ptr(&now_mask), abi.SIGSET_SIZE, 0, 0) == 0 and now_mask & usr1 != 0, 69);
        // Its refusals.
        expect(ppoll(fds[0..1], null, ptr(&none), 4) == lib.err(.INVAL), 70);
        ts = .{ .sec = -1, .nsec = 0 };
        expect(ppoll(fds[0..1], &ts, 0, 0) == lib.err(.INVAL), 71);
        expect(lib.syscall6(Sys.ppoll, ptr(&fds), 1, 0x1000_0000, 0, 0, 0) == lib.err(.FAULT), 72);
        expect(lib.syscall6(Sys.ppoll, ptr(&fds), 1, 0, 0x1000_0000, abi.SIGSET_SIZE, 0) == lib.err(.FAULT), 73);
        expect(lib.syscall6(Sys.ppoll, 0x1000_0000, 1, 0, 0, 0, 0) == lib.err(.FAULT), 74);
        expect(lib.syscall6(Sys.ppoll, ptr(&fds), 5000, 0, 0, 0, 0) == lib.err(.INVAL), 75);
    }

    // --- The writing end closed: the reader is ready, for the end of the
    // file (select's read set takes a hang-up as that).
    {
        _ = lib.close(wr);
        var r = setOf(&.{rd});
        expect(select(rd + 1, &r, null, null, null) == 1 and has(&r, rd), 80);
        expect(lib.read(rd, byte[0..1]) == 0, 81);
        _ = lib.close(rd);
        r = setOf(&.{rd});
        var tv: abi.TimeVal = .{ .sec = 0, .usec = 0 };
        expect(select(rd + 1, &r, null, null, &tv) == lib.err(.BADF), 82);
    }
    lib.exit(0);
}
