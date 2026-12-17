//! `bench`: the core operations of a kernel, timed the same way on Linux
//! and on MyOS. One static program for x86_64-linux with no C library,
//! so that both kernels run exactly the same instructions; `run.sh` runs
//! it in a Linux guest and a MyOS guest under the same QEMU and KVM.
//!
//! Each benchmark repeats an operation for about `RUN_NS`, `RUNS` times,
//! and reports nanoseconds per operation: the median, the fastest and the
//! slowest of the runs; then times the operation alone, call by call, up
//! to `TAIL_SAMPLES` times (or for about `RUN_NS`), and reports the 99th
//! percentile of those: what one call takes when it is slow. Some also run as 1, 2, 4, ... copies at once
//! (threads of one process, will-it-scale's shape), up to the CPUs there
//! are, and report the time per operation of one copy: flat is perfect
//! scaling.
//!
//! Output is CSV on standard output, ending with `BENCH_DONE`:
//!
//!     bench,<name>,<copies>,<median ns>,<min ns>,<max ns>[,<p99 ns>]
//!
//! (The 99th percentile for one copy only.)
//!
//! Then the web servers of the test fixtures, if the image has them
//! (`/fixtures/go-httpd-static`, Go's `net/http`; `/fixtures/dotnet-webapi`,
//! an ASP.NET Core API on Kestrel): each is started, asked for one small
//! page over and over on a connection that stays open, over the loopback
//! address, by one thread and by several at once (a connection each), and
//! ended. `http_go` and `http_aspnet` are the nanoseconds a request takes,
//! there and back.
//!
//! Then connections made and closed (`tcp_connect`): a connection to a
//! listener of the benchmark's own over the loopback address, a small
//! request and its answer, and the end (the server closes first, as an
//! HTTP/1.0 server does, so its side sits out TIME-WAIT): `socket`,
//! `connect`, the handshake, `accept`, `write` and `read` on both sides,
//! `close` and the FINs. Nanoseconds per connection, by one thread and by
//! several at once (with as many server threads accepting).
//!
//! Then storage (`native_*`, `vfat_*`, `erofs_*`), on the NVMe disk
//! `run.sh` gives the guest: files written and read sequentially and at
//! random, cached and cold, small appends each made durable with `fsync`,
//! small files made, looked at, removed, renamed and given a second name
//! (FAT32 has none), names looked up in a large directory, and a tree
//! walked; on the system's own filesystem (myfs on MyOS, ext4 on
//! Linux), FAT32 and EROFS; then through an overlay of the first over the
//! last (`overlay_*`), with two directories listed as `ls -l` lists them
//! (`ls_bin`, `ls_lib`). Nanoseconds per call (see the section for what a
//! call is in each).
//!
//! Then, where the machine has a network card and the host a peer
//! (`tools/net-peer`, whose port is the second argument: MyOS's run only,
//! the Linux guest has no card), receiving from the host (`tcp_rx_host`):
//! nanoseconds per 64 KiB the peer sends on one connection, every frame
//! through the card's receive queue; and a datagram's time to the peer's
//! echo and back (`udp_rtt_host`), a packet's time through the card.
//!
//! Then it runs the .NET workload of `tools/bench/dotnet` if the image has
//! it (`/dotnet-bench` or `/usr/bin/dotnet-bench`), which prints lines of
//! the same form.
//!
//! Run as process 1 (the Linux guest's `/init`), it mounts `devtmpfs` for
//! a console, and `/proc`, `/sys` and `/tmp`, first, and powers the
//! machine off at the end.

const std = @import("std");
const linux = std.os.linux;

const RUNS = 5;
const RUN_NS: u64 = 150 * std.time.ns_per_ms;
const MAX_COPIES = 8;
const PAGE = 4096;

// Output and time.

var out_buf: [256]u8 = undefined;

fn print(comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(&out_buf, fmt, args) catch return;
    var done: usize = 0;
    while (done < text.len) {
        const rc = linux.write(1, text[done..].ptr, text.len - done);
        if (linux.errno(rc) != .SUCCESS) return;
        done += rc;
    }
}

/// The monotonic clock through a real system call, so that measuring does
/// not depend on whether there is a vDSO.
fn now() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.syscall2(.clock_gettime, @backingInt(linux.CLOCK.MONOTONIC), @intFromPtr(&ts));
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn fail(comptime what: []const u8) noreturn {
    print("bench,error," ++ what ++ "\n", .{});
    exit(1);
}

fn exit(code: u8) noreturn {
    if (linux.getpid() == 1) {
        print("BENCH_DONE\n", .{});
        _ = linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null);
    }
    linux.exit_group(code);
}

// Running a benchmark.

/// An operation, done `n` times per call; returns false on failure.
const Op = *const fn (n: u64) bool;

/// ns per operation of one run of `op`: grow the count until a run takes
/// `RUN_NS`.
fn timeRun(op: Op) f64 {
    var n: u64 = 1;
    while (true) {
        const start = now();
        if (!op(n)) fail("operation failed");
        const took = now() - start;
        if (took >= RUN_NS) return @as(f64, @floatFromInt(took)) / @as(f64, @floatFromInt(n));
        // Aim at RUN_NS from what this took, at least doubling.
        const want = if (took == 0) n * 16 else @max(n * 2, n * RUN_NS / took + 1);
        n = @min(want, n * 64);
    }
}

fn report(name: []const u8, copies: usize, samples: []f64, p99: ?f64) void {
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    if (p99) |tail| {
        print("bench,{s},{d},{d:.1},{d:.1},{d:.1},{d:.1}\n", .{ name, copies, samples[samples.len / 2], samples[0], samples[samples.len - 1], tail });
    } else {
        print("bench,{s},{d},{d:.1},{d:.1},{d:.1}\n", .{ name, copies, samples[samples.len / 2], samples[0], samples[samples.len - 1] });
    }
}

/// Calls timed one by one for the 99th percentile.
const TAIL_SAMPLES = 4096;
var tail_cycles: [TAIL_SAMPLES]u64 = undefined;

fn rdtsc() u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("lfence; rdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
    );
    return (@as(u64, hi) << 32) | lo;
}

/// The 99th percentile of one call of `op` (`op(1)`), in nanoseconds: the
/// calls timed with the TSC, turned into time by the clock over all of
/// them (both guests read the same TSC).
fn tailNs(op: Op) f64 {
    const start_ns = now();
    const start_tsc = rdtsc();
    var n: usize = 0;
    while (n < TAIL_SAMPLES) : (n += 1) {
        const t0 = rdtsc();
        if (!op(1)) fail("operation failed");
        tail_cycles[n] = rdtsc() - t0;
        if (n >= 100 and n % 64 == 0 and now() - start_ns > RUN_NS) break;
    }
    const ns = now() - start_ns;
    const cycles = rdtsc() - start_tsc;
    const per_cycle = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(@max(cycles, 1)));
    const taken = tail_cycles[0..n];
    std.mem.sort(u64, taken, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(taken[n * 99 / 100])) * per_cycle;
}

/// Only the benchmarks whose name contains this, if it is set: the first
/// argument (`run.sh --only`), to profile one alone; several names
/// apart with `|`, those whose name contains any of them.
var only: ?[]const u8 = null;

fn selected(name: []const u8) bool {
    const want = only orelse return true;
    var it = std.mem.splitScalar(u8, want, '|');
    while (it.next()) |one| {
        if (one.len != 0 and std.mem.indexOf(u8, name, one) != null) return true;
    }
    return false;
}

/// Threads kept busy on the CPUs while the benchmark runs (`run.sh
/// --busy N`: "busy=N" as the first word of the selection): plain loops
/// at the same priority as the rest, so that what a disk or a card gives
/// under CPU load can be measured, its driver competing for the CPU.
/// They end with the process.
fn startBusy() void {
    const want = only orelse return;
    if (!std.mem.startsWith(u8, want, "busy=")) return;
    const end = std.mem.indexOfScalar(u8, want, '|') orelse want.len;
    const n = std.fmt.parseInt(usize, want["busy=".len..end], 10) catch fail("busy=N");
    only = if (end < want.len) want[end + 1 ..] else null;
    for (0..n) |_| {
        const t = std.Thread.spawn(.{ .stack_size = 16 * 1024 }, busyMain, .{}) catch fail("busy thread");
        t.detach();
    }
    print("bench,note,{d} threads kept busy\n", .{n});
}

fn busyMain() void {
    var x: u64 = 1;
    while (true) {
        x = x *% 6364136223846793005 +% 1442695040888963407;
        std.mem.doNotOptimizeAway(x);
    }
}

fn bench(name: []const u8, op: Op) void {
    if (!selected(name)) return;
    _ = timeRun(op); // warm up
    var samples: [RUNS]f64 = undefined;
    for (&samples) |*s| s.* = timeRun(op);
    report(name, 1, &samples, tailNs(op));
}

/// `op` on `copies` threads at once, each for about `RUN_NS`; the time
/// per operation of one copy.
fn benchCopies(name: []const u8, op: Op, copies: usize) void {
    if (!selected(name)) return;
    var samples: [RUNS]f64 = undefined;
    for (0..RUNS + 1) |r| {
        var results: [MAX_COPIES]f64 = undefined;
        var threads: [MAX_COPIES]std.Thread = undefined;
        for (0..copies) |i| {
            threads[i] = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, copyMain, .{ op, &results[i] }) catch fail("thread");
        }
        var sum: f64 = 0;
        for (0..copies) |i| {
            threads[i].join();
            sum += results[i];
        }
        if (r > 0) samples[r - 1] = sum / @as(f64, @floatFromInt(copies)); // the first is the warm-up
    }
    report(name, copies, &samples, null);
}

fn copyMain(op: Op, result: *f64) void {
    result.* = timeRun(op);
    httpClose(); // a thread that asked a server has a connection of its own
}

// The operations.

/// The cheapest system call there is.
fn opGetppid(n: u64) bool {
    for (0..n) |_| _ = linux.syscall0(.getppid);
    return true;
}

/// `clock_gettime` as the C library and Go's runtime make it: through the
/// vDSO where the kernel has one.
fn opClockVdso(n: u64) bool {
    var ts: linux.timespec = undefined;
    for (0..n) |_| _ = linux.clock_gettime(.MONOTONIC, &ts);
    return true;
}

/// `clock_gettime` as a system call.
fn opClockSyscall(n: u64) bool {
    var ts: linux.timespec = undefined;
    for (0..n) |_| _ = linux.syscall2(.clock_gettime, @backingInt(linux.CLOCK.MONOTONIC), @intFromPtr(&ts));
    return true;
}

/// A round trip of one byte to another process and back through two
/// pipes: two context switches between address spaces.
fn opPipePingPong(n: u64) bool {
    var to: [2]i32 = undefined;
    var back: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&to, .{})) != .SUCCESS) return false;
    if (linux.errno(linux.pipe2(&back, .{})) != .SUCCESS) return false;
    defer for ([_]i32{ to[0], to[1], back[0], back[1] }) |fd| {
        _ = linux.close(fd);
    };
    const pid = linux.fork();
    if (linux.errno(pid) != .SUCCESS) return false;
    var b: [1]u8 = .{0};
    if (pid == 0) {
        while (true) {
            if (linux.read(to[0], &b, 1) != 1) linux.exit_group(0);
            if (b[0] == 1) linux.exit_group(0);
            _ = linux.write(back[1], &b, 1);
        }
    }
    for (0..n) |_| {
        if (linux.write(to[1], &b, 1) != 1) return false;
        if (linux.read(back[0], &b, 1) != 1) return false;
    }
    b[0] = 1;
    _ = linux.write(to[1], &b, 1);
    var status: i32 = 0;
    _ = linux.wait4(@intCast(pid), &status, 0, null);
    return true;
}

/// Two threads handing a turn back and forth through a futex, both kept
/// to one CPU: each hand-off is a sleep, a wake-up and a switch between
/// threads of one address space, on both kernels alike. On two CPUs the
/// two need not sleep at all, and on MyOS they did not: its wake-up is
/// fast enough that nearly every wait found the word changed already, and
/// the pair went round in user space and `futex` calls that woke nobody
/// (77 ns a round, where Linux slept every time, 1 µs).
var futex_word: std.atomic.Value(u32) = .init(0);
var futex_rounds: u64 = 0;
/// The CPU both threads are kept to.
var futex_cpu: u32 = 0;

/// Keep the calling thread to CPU `cpu_id`.
fn keepTo(cpu_id: u32) bool {
    var mask: [128]u8 = @splat(0);
    mask[cpu_id / 8] = @as(u8, 1) << @intCast(cpu_id % 8);
    return linux.errno(linux.syscall3(.sched_setaffinity, 0, mask.len, @intFromPtr(&mask))) == .SUCCESS;
}

fn futexWait(expect: u32) void {
    while (futex_word.load(.acquire) == expect) {
        _ = linux.futex_4arg(&futex_word.raw, .{ .cmd = .WAIT, .private = true }, expect, null);
    }
}

fn futexSet(v: u32) void {
    futex_word.store(v, .release);
    _ = linux.futex_3arg(&futex_word.raw, .{ .cmd = .WAKE, .private = true }, 1);
}

fn futexPartner() void {
    // Kept by itself, not left to inherit its creator's CPUs.
    _ = keepTo(futex_cpu);
    for (0..futex_rounds) |_| {
        futexWait(0); // until it is this thread's turn (1)
        futexSet(0);
    }
}

fn opFutexPingPong(n: u64) bool {
    var mask: [128]u8 = @splat(0);
    if (linux.errno(linux.syscall3(.sched_getaffinity, 0, mask.len, @intFromPtr(&mask))) != .SUCCESS) return false;
    defer _ = linux.syscall3(.sched_setaffinity, 0, mask.len, @intFromPtr(&mask));
    if (linux.errno(linux.syscall3(.getcpu, @intFromPtr(&futex_cpu), 0, 0)) != .SUCCESS) return false;
    if (!keepTo(futex_cpu)) return false;
    futex_word.store(0, .release);
    futex_rounds = n;
    const t = std.Thread.spawn(.{ .stack_size = 64 * 1024 }, futexPartner, .{}) catch return false;
    for (0..n) |_| {
        futexSet(1);
        futexWait(1);
    }
    t.join();
    return true;
}

/// How late a `clock_nanosleep` of `asked_ns` (relative, on the monotonic
/// clock) ends: `count` sleeps, each timed by the clock, and the time past
/// what was asked reported as a benchmark of its own (`sleep_late_<name>`):
/// the median, the least and the most, and the 99th percentile, in
/// nanoseconds. Linux's default timer slack (50 µs) is in both kernels'
/// figures; a sleep that ends at the next tick of a 10 ms tick is late by
/// up to that.
var late_samples: [1000]u64 = undefined;

fn benchSleepLate(comptime name: []const u8, asked_ns: u64, count: usize) void {
    if (!selected("sleep_late_" ++ name)) return;
    const n: usize = @min(count, late_samples.len); // (a usize: n * 99 is past what @min's own type holds)
    const ts: linux.timespec = .{ .sec = @intCast(asked_ns / std.time.ns_per_s), .nsec = @intCast(asked_ns % std.time.ns_per_s) };
    for (0..n + 5) |i| {
        const t0 = now();
        if (linux.errno(linux.clock_nanosleep(.MONOTONIC, .{ .ABSTIME = false }, &ts, null)) != .SUCCESS) fail("clock_nanosleep");
        const took = now() - t0;
        if (i >= 5) late_samples[i - 5] = took -| asked_ns; // the first five warm up
    }
    const got = late_samples[0..n];
    std.mem.sort(u64, got, {}, std.sort.asc(u64));
    print("bench,sleep_late_" ++ name ++ ",1,{d},{d},{d},{d}\n", .{ got[n / 2], got[0], got[n - 1], got[n * 99 / 100] });
}

/// First touches of fresh anonymous memory, a page each: the page-fault
/// path. Reported per page.
const FAULT_PAGES = 1024;

fn opPageFault(n: u64) bool {
    const len = FAULT_PAGES * PAGE;
    var done: u64 = 0;
    while (done < n) {
        const addr = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (linux.errno(addr) != .SUCCESS) return false;
        const pages = @min(FAULT_PAGES, n - done);
        var i: usize = 0;
        while (i < pages) : (i += 1) @as(*volatile u8, @ptrFromInt(addr + i * PAGE)).* = 1;
        _ = linux.munmap(@ptrFromInt(addr), len);
        done += pages;
    }
    return true;
}

/// A page of a mapping given back with `MADV_DONTNEED` and touched again:
/// what a collector does with memory it frees and reuses (Go's and .NET's
/// way of returning memory). Per page: its share of the call, its fault,
/// and the clearing of a new page.
fn opDontneed(n: u64) bool {
    const len = FAULT_PAGES * PAGE;
    const addr = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (linux.errno(addr) != .SUCCESS) return false;
    defer _ = linux.munmap(@ptrFromInt(addr), len);
    var i: usize = 0;
    while (i < FAULT_PAGES) : (i += 1) @as(*volatile u8, @ptrFromInt(addr + i * PAGE)).* = 1;
    var done: u64 = 0;
    while (done < n) {
        if (linux.errno(linux.madvise(@ptrFromInt(addr), len, linux.MADV.DONTNEED)) != .SUCCESS) return false;
        const pages = @min(FAULT_PAGES, n - done);
        i = 0;
        while (i < pages) : (i += 1) @as(*volatile u8, @ptrFromInt(addr + i * PAGE)).* = 1;
        done += pages;
    }
    return true;
}

/// A page mapped, touched and unmapped: the mapping calls and a fault.
fn opMmapChurn(n: u64) bool {
    for (0..n) |_| {
        const addr = linux.mmap(null, PAGE, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (linux.errno(addr) != .SUCCESS) return false;
        @as(*volatile u8, @ptrFromInt(addr)).* = 1;
        _ = linux.munmap(@ptrFromInt(addr), PAGE);
    }
    return true;
}

fn nothing() void {}

var signals_seen: u64 = 0;

fn onSignal(_: linux.SIG) callconv(.c) void {
    signals_seen += 1;
}

/// A signal sent to the calling thread, its handler run, and the return
/// from it (`rt_sigreturn`): what a runtime pays to interrupt a thread
/// (.NET and Go do it to suspend threads for the garbage collector).
fn opSignal(n: u64) bool {
    const sa: linux.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = linux.sigemptyset(), .flags = 0 };
    if (linux.sigaction(.USR1, &sa, null) != 0) return false;
    const pid = linux.getpid();
    const tid = linux.gettid();
    const before = signals_seen;
    for (0..n) |_| _ = linux.tgkill(pid, tid, .USR1);
    return signals_seen - before == n;
}

/// A thread started and joined.
fn opThreadCreate(n: u64) bool {
    for (0..n) |_| {
        const t = std.Thread.spawn(.{ .stack_size = 64 * 1024 }, nothing, .{}) catch return false;
        t.join();
    }
    return true;
}

/// A process forked, ended and collected.
fn opForkWait(n: u64) bool {
    for (0..n) |_| {
        const pid = linux.fork();
        if (linux.errno(pid) != .SUCCESS) return false;
        if (pid == 0) linux.exit_group(0);
        var status: i32 = 0;
        _ = linux.wait4(@intCast(pid), &status, 0, null);
    }
    return true;
}

/// The CPUs this process may run on.
fn cpuCount() usize {
    var mask: [128]u8 = @splat(0);
    const rc = linux.syscall3(.sched_getaffinity, 0, mask.len, @intFromPtr(&mask));
    if (linux.errno(rc) != .SUCCESS) return 1;
    var n: usize = 0;
    for (mask[0..rc]) |byte| n += @popCount(byte);
    return @max(n, 1);
}

/// As process 1 there is no console yet: mount devtmpfs and open one; and
/// /proc and /sys, which MyOS has and the .NET runtime reads.
fn becomeConsole() void {
    _ = linux.mkdir("/dev", 0o755);
    _ = linux.mount("devtmpfs", "/dev", "devtmpfs", 0, 0);
    _ = linux.mkdir("/proc", 0o555);
    _ = linux.mount("proc", "/proc", "proc", 0, 0);
    _ = linux.mkdir("/sys", 0o555);
    _ = linux.mount("sysfs", "/sys", "sysfs", 0, 0);
    _ = linux.mkdir("/tmp", 0o1777);
    _ = linux.mount("tmpfs", "/tmp", "tmpfs", 0, 0);
    const console = linux.open("/dev/console", .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(console) == .SUCCESS) {
        for ([_]i32{ 0, 1, 2 }) |want| _ = linux.dup2(@intCast(console), want);
    }
    loadHaltpoll();
}

/// A Linux guest of a distribution polls before it halts an idle CPU
/// (`cpuidle-haltpoll`, a module); MyOS does too. Load it, if `run.sh`
/// put it in the image, so that the two are compared alike. Said in the
/// output either way.
fn loadHaltpoll() void {
    // force=1: without it the driver loads only where the host says the
    // CPUs are dedicated to the guest (KVM_HINTS_REALTIME), which QEMU
    // does not say by default.
    const rc = loadModule("/cpuidle-haltpoll.ko.zst", "force=1");
    switch (linux.errno(rc)) {
        .SUCCESS => print("bench,note,cpuidle-haltpoll loaded: Linux polls before halting, as MyOS does\n", .{}),
        .NOENT => print("bench,note,no cpuidle-haltpoll module: Linux halts its idle CPUs without polling\n", .{}),
        else => |e| print("bench,note,cpuidle-haltpoll not loaded (errno {d})\n", .{@backingInt(e)}),
    }
}

/// Load the compressed module at `path` (`finit_module`) with `params`:
/// the system call's result, `ENOENT` if there is no such file.
fn loadModule(path: [*:0]const u8, params: [*:0]const u8) usize {
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(fd) != .SUCCESS) return fd;
    defer _ = linux.close(@intCast(fd));
    const MODULE_INIT_COMPRESSED_FILE = 4;
    return linux.syscall3(.finit_module, fd, @intFromPtr(params), MODULE_INIT_COMPRESSED_FILE);
}

pub fn main(init: std.process.Init.Minimal) void {
    if (linux.getpid() == 1) becomeConsole();
    const args = init.args.vector;
    if (args.len > 1 and std.mem.span(args[1]).len > 0) only = std.mem.span(args[1]);
    startBusy();
    if (args.len > 2) host_port = std.fmt.parseInt(u16, std.mem.span(args[2]), 10) catch 0;
    // A fourth argument "overlay": the kernel has an overlay at `FS_MNT`,
    // and only its benchmarks are run (`runOverlay`).
    if (args.len > 3 and std.mem.eql(u8, std.mem.span(args[3]), "overlay")) {
        overlay_given = true;
        runOverlay(cpuCount());
        dumpFile("/proc/lockstat");
        dumpFile("/proc/syscalls");
        dumpFile("/proc/profile");
        print("BENCH_DONE\n", .{});
        exit(0);
    }
    // "overlay-cold": a run of a listing from the disk (`runOverlayCold`).
    if (args.len > 3 and std.mem.eql(u8, std.mem.span(args[3]), "overlay-cold")) {
        overlay_given = true;
        exit(runOverlayCold());
    }
    var uts: linux.utsname = undefined;
    _ = linux.uname(&uts);
    const cpus = cpuCount();
    print("bench,kernel,{s} {s},cpus {d}\n", .{ std.mem.sliceTo(&uts.sysname, 0), std.mem.sliceTo(&uts.release, 0), cpus });

    bench("getppid", opGetppid);
    bench("clock_gettime", opClockVdso);
    bench("clock_gettime_syscall", opClockSyscall);
    bench("pipe_pingpong", opPipePingPong);
    bench("futex_pingpong", opFutexPingPong);
    bench("page_fault", opPageFault);
    bench("mmap_churn", opMmapChurn);
    bench("madv_dontneed", opDontneed);
    bench("signal_roundtrip", opSignal);
    bench("thread_create", opThreadCreate);
    bench("fork_wait", opForkWait);
    benchSleepLate("100us", 100 * std.time.ns_per_us, 1000);
    benchSleepLate("1ms", std.time.ns_per_ms, 300);
    benchSleepLate("5ms", 5 * std.time.ns_per_ms, 100);

    // Several copies at once: what the kernel's locks and caches do with
    // threads of one process on several CPUs.
    var copies: usize = 2;
    while (copies <= @min(cpus, MAX_COPIES)) : (copies *= 2) {
        benchCopies("getppid", opGetppid, copies);
        benchCopies("page_fault", opPageFault, copies);
        benchCopies("mmap_churn", opMmapChurn, copies);
        benchCopies("madv_dontneed", opDontneed, copies);
    }
    runHttp(cpus);
    runConnections(cpus);
    runStorage(cpus);
    runOverlay(cpus);
    runHostReceive();
    runHostEcho();
    if (selected("dotnet")) runDotnet();
    // MyOS's counters, where there are any (Linux has no such files): where
    // the time of this run went.
    dumpFile("/proc/lockstat");
    dumpFile("/proc/syscalls");
    dumpFile("/proc/profile");
    print("BENCH_DONE\n", .{});
    exit(0);
}

// The web servers.

const HTTP_PORT = 8080;
/// The calling thread's connection to the server (-1: none yet).
threadlocal var http_fd: i32 = -1;
threadlocal var http_buf: [8192]u8 = undefined;
/// The page that is asked for.
var http_path: []const u8 = "/";

/// As process 1 of a Linux guest: the loopback interface is there but
/// down. Up with it (MyOS's is always up).
fn loopbackUp() void {
    const fd: i32 = @intCast(linux.socket(linux.AF.INET, linux.SOCK.DGRAM, 0));
    if (fd < 0) return;
    defer _ = linux.close(fd);
    // `struct ifreq`: the name, then (for these two calls) the flags.
    var request: [40]u8 = @splat(0);
    @memcpy(request[0..2], "lo");
    const SIOCGIFFLAGS = 0x8913;
    const SIOCSIFFLAGS = 0x8914;
    if (linux.errno(linux.ioctl(fd, SIOCGIFFLAGS, @intFromPtr(&request))) != .SUCCESS) return;
    request[16] |= 1; // IFF_UP
    _ = linux.ioctl(fd, SIOCSIFFLAGS, @intFromPtr(&request));
}

/// A connection to the server on the loopback address, or -1.
fn httpConnect() i32 {
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    if (linux.errno(rc) != .SUCCESS) return -1;
    const fd: i32 = @intCast(rc);
    const one: u32 = 1;
    _ = linux.setsockopt(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, std.mem.asBytes(&one), 4);
    const address: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, HTTP_PORT), .addr = std.mem.nativeToBig(u32, 0x7F00_0001) };
    if (linux.errno(linux.connect(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.in))) != .SUCCESS) {
        _ = linux.close(fd);
        return -1;
    }
    return fd;
}

fn httpClose() void {
    if (http_fd >= 0) _ = linux.close(http_fd);
    http_fd = -1;
}

/// Ask for `path` on the connection `fd` and read the whole answer (its
/// length is told by `Content-Length`, or it comes in chunks that end
/// with an empty one). False if the server does not say 200.
fn httpRequest(fd: i32, path: []const u8) bool {
    var request: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&request, "GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Asked-By: bench\r\n\r\n", .{path}) catch return false;
    var sent: usize = 0;
    while (sent < text.len) {
        const n = linux.write(fd, text[sent..].ptr, text.len - sent);
        if (linux.errno(n) != .SUCCESS or n == 0) return false;
        sent += n;
    }
    const buf = &http_buf;
    var have: usize = 0;
    var body_at: ?usize = null;
    var length: ?usize = null;
    var chunked = false;
    while (true) {
        if (body_at) |at| {
            if (length) |len| {
                if (have >= at + len) return true;
            } else if (chunked) {
                if (have >= at + 5 and std.mem.endsWith(u8, buf[0..have], "0\r\n\r\n")) return true;
            } else return true; // no body said
        }
        if (have == buf.len) return false;
        const n = linux.read(fd, buf[have..].ptr, buf.len - have);
        if (linux.errno(n) != .SUCCESS or n == 0) return false;
        have += n;
        if (body_at == null) {
            const end = std.mem.indexOf(u8, buf[0..have], "\r\n\r\n") orelse continue;
            const head = buf[0..end];
            if (!std.mem.startsWith(u8, head, "HTTP/1.1 200")) return false;
            body_at = end + 4;
            var lines = std.mem.splitSequence(u8, head, "\r\n");
            while (lines.next()) |line| {
                if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                    length = std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " "), 10) catch return false;
                } else if (std.ascii.startsWithIgnoreCase(line, "transfer-encoding:")) {
                    chunked = std.mem.indexOf(u8, line, "chunked") != null;
                }
            }
        }
    }
}

/// One request and its answer, on this thread's connection.
fn opHttp(n: u64) bool {
    if (http_fd < 0) http_fd = httpConnect();
    if (http_fd < 0) return false;
    for (0..n) |_| {
        if (!httpRequest(http_fd, http_path)) return false;
    }
    return true;
}

/// Start each web server the image has, measure it and end it.
fn runHttp(cpus: usize) void {
    const Server = struct { name: []const u8, exe: [*:0]const u8, path: []const u8 };
    const servers = [_]Server{
        .{ .name = "http_go", .exe = "/fixtures/go-httpd-static", .path = "/bench" },
        .{ .name = "http_aspnet", .exe = "/fixtures/dotnet-webapi/webapi", .path = "/api/hello/bench" },
    };
    var up = false;
    for (servers) |server| {
        if (!selected(server.name)) continue;
        if (linux.errno(linux.access(server.exe, 1)) != .SUCCESS) {
            print("bench,note,{s} left out: the image has no {s}\n", .{ server.name, std.mem.span(server.exe) });
            continue;
        }
        if (!up and linux.getpid() == 1) loopbackUp();
        up = true;
        const pid = linux.fork();
        if (linux.errno(pid) != .SUCCESS) continue;
        if (pid == 0) {
            // "0": no test peer to tell; it serves until asked to quit.
            const argv = [_:null]?[*:0]const u8{ server.exe, "0" };
            const envp = [_:null]?[*:0]const u8{ "HOME=/tmp", "TMPDIR=/tmp", "Logging__LogLevel__Default=Warning" };
            _ = linux.execve(server.exe, &argv, &envp);
            linux.exit_group(127);
        }
        // Until it listens (a runtime takes a while to start).
        const deadline = now() + 120 * std.time.ns_per_s;
        while (http_fd < 0 and now() < deadline) {
            http_fd = httpConnect();
            if (http_fd < 0) {
                const pause: linux.timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
                _ = linux.nanosleep(&pause, null);
            }
        }
        if (http_fd < 0) {
            print("bench,error,{s} never listened\n", .{server.name});
            _ = linux.kill(@intCast(pid), linux.SIG.KILL);
        } else {
            http_path = server.path;
            // Warm: a runtime that compiles as it goes is measured when
            // it has compiled what is asked for (two seconds of asking).
            const warm = now() + 2 * std.time.ns_per_s;
            while (now() < warm) {
                if (!opHttp(200)) fail("a web server stopped answering");
            }
            bench(server.name, opHttp);
            var copies: usize = 2;
            while (copies <= @min(cpus, MAX_COPIES)) : (copies *= 2) benchCopies(server.name, opHttp, copies);
            _ = httpRequest(http_fd, "/quit");
            httpClose();
        }
        var status: i32 = 0;
        _ = linux.wait4(@intCast(pid), &status, 0, null);
        if (status != 0) print("bench,error,{s} ended with status {d}\n", .{ server.name, status });
    }
}

// Connections made and closed.

const CONNECT_PORT = 8090;
/// The listening socket the server threads accept on.
var connect_listener: i32 = -1;
const CONNECT_REQUEST = "GET / HTTP/1.0\r\n\r\n";
const CONNECT_ANSWER = "HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nok";

fn loopbackAddress(port: u16) linux.sockaddr.in {
    return .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7F00_0001) };
}

/// A server thread: takes a connection, reads the request, answers and
/// closes, for ever (the process ends with it).
fn connectServer() void {
    var buf: [256]u8 = undefined;
    while (true) {
        const rc = linux.accept4(connect_listener, null, null, 0);
        if (linux.errno(rc) != .SUCCESS) continue;
        const fd: i32 = @intCast(rc);
        var have: usize = 0;
        while (have < CONNECT_REQUEST.len) {
            const n = linux.read(fd, buf[have..].ptr, buf.len - have);
            if (linux.errno(n) != .SUCCESS or n == 0) break;
            have += n;
        }
        if (have >= CONNECT_REQUEST.len) _ = linux.write(fd, CONNECT_ANSWER, CONNECT_ANSWER.len);
        _ = linux.close(fd);
    }
}

/// A connection made, a request and its answer, and the connection
/// closed: the answer is read to its end (the server's FIN).
fn opConnect(n: u64) bool {
    var buf: [256]u8 = undefined;
    const address = loopbackAddress(CONNECT_PORT);
    for (0..n) |_| {
        const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
        if (linux.errno(rc) != .SUCCESS) return false;
        const fd: i32 = @intCast(rc);
        defer _ = linux.close(fd);
        if (linux.errno(linux.connect(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return false;
        if (linux.write(fd, CONNECT_REQUEST, CONNECT_REQUEST.len) != CONNECT_REQUEST.len) return false;
        var have: usize = 0;
        while (true) {
            const got = linux.read(fd, buf[have..].ptr, buf.len - have);
            if (linux.errno(got) != .SUCCESS) return false;
            if (got == 0) break;
            have += got;
        }
        if (have != CONNECT_ANSWER.len) return false;
    }
    return true;
}

/// Listen on the loopback address with a server thread for each copy
/// there will be, and measure `opConnect` by 1, 2, 4, ... threads.
fn runConnections(cpus: usize) void {
    if (!selected("tcp_connect")) return;
    if (linux.getpid() == 1) loopbackUp();
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    if (linux.errno(rc) != .SUCCESS) return print("bench,error,tcp_connect: no socket\n", .{});
    connect_listener = @intCast(rc);
    const one: u32 = 1;
    _ = linux.setsockopt(connect_listener, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one), 4);
    const address = loopbackAddress(CONNECT_PORT);
    if (linux.errno(linux.bind(connect_listener, @ptrCast(&address), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return print("bench,error,tcp_connect: bind\n", .{});
    if (linux.errno(linux.listen(connect_listener, 128)) != .SUCCESS) return print("bench,error,tcp_connect: listen\n", .{});
    for (0..@min(cpus, MAX_COPIES)) |_| {
        _ = std.Thread.spawn(.{ .stack_size = 64 * 1024 }, connectServer, .{}) catch return print("bench,error,tcp_connect: thread\n", .{});
    }
    bench("tcp_connect", opConnect);
    var copies: usize = 2;
    while (copies <= @min(cpus, MAX_COPIES)) : (copies *= 2) benchCopies("tcp_connect", opConnect, copies);
}

// Receiving from the host, through the network card.

/// The port of the host's end of the network (`tools/net-peer`), reached
/// as 10.0.2.2 through QEMU's user networking: the second argument, which
/// MyOS's bench scenario gives when the machine has a card and the host a
/// peer (0: none, and the benchmark is left out).
var host_port: u16 = 0;
var source_fd: i32 = -1;
var source_buf: [65536]u8 = undefined;
const SOURCE_CHUNK = 65536;

/// 64 KiB from the host for each operation: a byte asks for it, and it is
/// read whole. Every frame of it comes in through the card's receive
/// queue: its interrupt, the card's thread, the stack, the socket.
fn opHostReceive(n: u64) bool {
    for (0..n) |_| {
        if (linux.write(source_fd, "x", 1) != 1) return false;
        var have: usize = 0;
        while (have < SOURCE_CHUNK) {
            const got = linux.read(source_fd, &source_buf, SOURCE_CHUNK - have);
            if (linux.errno(got) != .SUCCESS or got == 0) return false;
            have += got;
        }
    }
    return true;
}

/// `tcp_rx_host`: nanoseconds per 64 KiB received from the host on one
/// connection (the peer's source).
fn runHostReceive() void {
    if (!selected("tcp_rx_host") or host_port == 0) return;
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    if (linux.errno(rc) != .SUCCESS) return print("bench,error,tcp_rx_host: no socket\n", .{});
    source_fd = @intCast(rc);
    defer _ = linux.close(source_fd);
    const address: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, host_port), .addr = std.mem.nativeToBig(u32, 0x0A00_0202) };
    if (linux.errno(linux.connect(source_fd, @ptrCast(&address), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return print("bench,error,tcp_rx_host: connect\n", .{});
    if (linux.write(source_fd, "source\n", 7) != 7) return print("bench,error,tcp_rx_host: write\n", .{});
    bench("tcp_rx_host", opHostReceive);
}

// A datagram to the host and back, through the network card.

var echo_fd: i32 = -1;
var echo_buf: [64]u8 = @splat(0x5A);

/// One datagram of 64 bytes to the host's UDP echo and its answer: a
/// frame out through the card's transmit queue and one in through its
/// receive queue. A datagram lost on the way (a second without its
/// answer) is sent again.
fn opHostEcho(n: u64) bool {
    for (0..n) |_| {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            if (tries == 5) return false;
            if (linux.write(echo_fd, &echo_buf, echo_buf.len) != echo_buf.len) return false;
            var got_buf: [64]u8 = undefined;
            const got = linux.read(echo_fd, &got_buf, got_buf.len);
            if (linux.errno(got) == .SUCCESS and got == echo_buf.len) break;
            if (linux.errno(got) != .AGAIN) return false;
        }
    }
    return true;
}

/// `udp_rtt_host`: nanoseconds for a datagram to the host and back (the
/// peer's UDP echo, on the same port as its TCP one): a packet's time,
/// both ways, through the card.
fn runHostEcho() void {
    if (!selected("udp_rtt_host") or host_port == 0) return;
    const rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM, 0);
    if (linux.errno(rc) != .SUCCESS) return print("bench,error,udp_rtt_host: no socket\n", .{});
    echo_fd = @intCast(rc);
    defer _ = linux.close(echo_fd);
    const timeout: linux.timeval = .{ .sec = 1, .usec = 0 };
    _ = linux.setsockopt(echo_fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&timeout), @sizeOf(linux.timeval));
    const address: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, host_port), .addr = std.mem.nativeToBig(u32, 0x0A00_0202) };
    if (linux.errno(linux.connect(echo_fd, @ptrCast(&address), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return print("bench,error,udp_rtt_host: connect\n", .{});
    bench("udp_rtt_host", opHostEcho);
}

/// Each line of `path`, prefixed with `counters,<path>,`.
fn dumpFile(path: [*:0]const u8) void {
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(fd) != .SUCCESS) return;
    defer _ = linux.close(@intCast(fd));
    var buf: [16384]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const n = linux.read(@intCast(fd), buf[len..].ptr, buf.len - len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        len += n;
    }
    var lines = std.mem.splitScalar(u8, buf[0..len], '\n');
    while (lines.next()) |line| {
        if (line.len != 0) print("counters,{s},{s}\n", .{ std.mem.span(path), line });
    }
}

/// The .NET workload (`tools/bench/dotnet`), where the image has it: it
/// prints its own lines.
fn runDotnet() void {
    for ([_][*:0]const u8{ "/dotnet-bench", "/usr/bin/dotnet-bench" }) |path| {
        if (linux.errno(linux.access(path, 1)) != .SUCCESS) continue;
        const pid = linux.fork();
        if (linux.errno(pid) != .SUCCESS) return;
        if (pid == 0) {
            const argv = [_:null]?[*:0]const u8{path};
            const envp = [_:null]?[*:0]const u8{ "HOME=/", "TMPDIR=/tmp" };
            _ = linux.execve(path, &argv, &envp);
            linux.exit_group(127);
        }
        var status: i32 = 0;
        _ = linux.wait4(@intCast(pid), &status, 0, null);
        if (status != 0) print("bench,error,dotnet-bench status {d}\n", .{status});
        return;
    }
}

// Storage.
//
// The NVMe disk `run.sh` gives both guests (`/dev/nvme0n1`, a raw file of
// the host's), with four partitions made on the host: 1 a myfs volume, 2
// an ext4 one, 3 a FAT32 one, 4 an EROFS one holding the files below.
// Each kernel mounts what it has at `/mnt` (MyOS: myfs, FAT32, EROFS;
// Linux: ext4, FAT32, EROFS) and works in `/mnt/bench`. myfs and ext4 are
// both measured as `native_...`: the system's own journalled or
// copy-on-write filesystem, which a program's data is kept on. A kernel
// that does not have a filesystem (`ENODEV`) leaves its volume out.
//
// Unlike the benchmarks above, these do a fixed amount of work per run
// (a file written whole, so many random reads): a run that grew until it
// took 150 ms would fill the volume or measure only the cache. Each is
// one run to warm up and `RUNS` runs, each after an untimed preparation
// (files made, a `sync`, or the volume unmounted and mounted again: the
// "cold" ones, whose reads come from the disk on both kernels, as
// unmounting drops a filesystem's cached pages on both; Linux's
// `drop_caches` MyOS has not). With 2 and 4 copies, each thread has its
// own files (or directory), and the time is per operation of one copy, as
// above: flat is perfect scaling. The 99th percentile is of one call (of
// `write` and `fsync` together for `fsync_append`) over all five runs.
// A copy's reads stop after 2 s of a run (`FS_LIMIT_NS`), so that one
// very slow case does not take the whole run's time.

const FS_MAX_COPIES = 4;
/// Written whole by `seq_write` (a copy's share of it with several), and
/// the size of each of the files `seq_read` reads.
const SEQ_BYTES = 64 << 20;
const SEQ_CALL = 64 << 10;
/// Each copy's file of `rand_read` and `rand_write`.
const RAND_FILE = 32 << 20;
const RAND_IO = 4096;
const RAND_OPS = 4096;
const RAND_COLD_OPS = 1024;
/// Appends of this many bytes, each followed by `fsync`.
const APPEND_BYTES = 512;
const APPEND_OPS = 128;
/// Files of 1 KiB made, looked at and removed in one directory per copy.
const CREATE_N = 2000;
const CREATE_BYTES = 1024;
/// The large directory `lookup` looks names up in.
const BIG_N = 10000;
const LOOKUP_OPS = 4096;
const LOOKUP_COLD_OPS = 512;
/// The tree `tree_walk` walks: 16 directories of 16 directories of 16
/// empty files.
const TREE_FAN = 16;

const Volume = struct { label: []const u8, device: [*:0]const u8, fstype: [*:0]const u8, writable: bool };
const fs_volumes = [_]Volume{
    .{ .label = "native", .device = "/dev/nvme0n1p1", .fstype = "myfs", .writable = true },
    .{ .label = "native", .device = "/dev/nvme0n1p2", .fstype = "ext4", .writable = true },
    .{ .label = "vfat", .device = "/dev/nvme0n1p3", .fstype = "vfat", .writable = true },
    .{ .label = "erofs", .device = "/dev/nvme0n1p4", .fstype = "erofs", .writable = false },
};
const FS_MNT = "/mnt";
const FS_DIR = "/mnt/bench";

/// The volume being measured.
var fs_volume: *const Volume = &fs_volumes[0];
/// Varies the random offsets and names from run to run.
var fs_seed: u64 = 0;
/// Each copy's buffer: what is written, and what is read into.
var fs_bufs: [FS_MAX_COPIES][SEQ_CALL]u8 align(PAGE) = undefined;

/// Calls timed one by one (one copy only), over all the runs.
const FS_TAIL = 32768;
var fs_tail: [FS_TAIL]u64 = undefined;
var fs_tail_n: usize = 0;
var fs_tail_on = false;

fn tailFrom(t0: u64) void {
    if (!fs_tail_on or fs_tail_n == FS_TAIL) return;
    fs_tail[fs_tail_n] = rdtsc() - t0;
    fs_tail_n += 1;
}

/// A path below the working directory, in `buf`.
fn fsPath(buf: *[128]u8, comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    return (std.mem.printSentinel(buf, FS_DIR ++ "/" ++ fmt, args, 0) catch unreachable).ptr;
}

const Prep = *const fn (copies: usize) bool;
/// What one copy does in a run: the operations done, or null on failure.
const FsOp = *const fn (copy: usize, copies: usize) ?u64;

fn fsBench(comptime what: []const u8, copies: usize, prep: Prep, op: FsOp) void {
    var name_buf: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "{s}_" ++ what, .{fs_volume.label}) catch return;
    if (!selected(name)) return;
    var samples: [RUNS]f64 = undefined;
    fs_tail_n = 0;
    var start_ns: u64 = 0;
    var start_tsc: u64 = 0;
    for (0..RUNS + 1) |r| {
        if (!prep(copies)) return print("bench,error,{s} with {d}: preparing failed\n", .{ name, copies });
        fs_seed +%= 0x9E37_79B9_7F4A_7C15;
        if (r == 1) {
            start_ns = now();
            start_tsc = rdtsc();
        }
        fs_tail_on = copies == 1 and r > 0;
        const per_op = fsTimed(op, copies);
        fs_tail_on = false;
        if (per_op < 0) return print("bench,error,{s} with {d}: an operation failed\n", .{ name, copies });
        if (r > 0) samples[r - 1] = per_op;
    }
    var p99: ?f64 = null;
    if (copies == 1 and fs_tail_n > 0) {
        const per_cycle = @as(f64, @floatFromInt(now() - start_ns)) / @as(f64, @floatFromInt(@max(rdtsc() - start_tsc, 1)));
        const taken = fs_tail[0..fs_tail_n];
        std.mem.sort(u64, taken, {}, std.sort.asc(u64));
        p99 = @as(f64, @floatFromInt(taken[fs_tail_n * 99 / 100])) * per_cycle;
    }
    report(name, copies, &samples, p99);
}

/// One run of `op` by `copies` threads (the calling one if one): ns per
/// operation of one copy, or -1 if one failed.
fn fsTimed(op: FsOp, copies: usize) f64 {
    var results: [FS_MAX_COPIES]f64 = undefined;
    if (copies == 1) {
        fsCopyMain(op, 0, 1, &results[0]);
    } else {
        var threads: [FS_MAX_COPIES]std.Thread = undefined;
        for (0..copies) |i| {
            threads[i] = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, fsCopyMain, .{ op, i, copies, &results[i] }) catch return -1;
        }
        for (0..copies) |i| threads[i].join();
    }
    var sum: f64 = 0;
    for (results[0..copies]) |r| {
        if (r < 0) return -1;
        sum += r;
    }
    return sum / @as(f64, @floatFromInt(copies));
}

/// The longest a copy reads in one run: the reads (`seq_read`,
/// `rand_read`, `lookup`, `tree_walk`) stop there, and the time is per
/// operation done. So a kernel that is very slow at one costs seconds,
/// not the whole run's time limit.
const FS_LIMIT_NS = 2 * std.time.ns_per_s;
/// TSC cycles per `FS_LIMIT_NS` (`runStorage` measures it).
var fs_limit_cycles: u64 = std.math.maxInt(u64);
/// When this copy's run is cut short, in TSC cycles.
threadlocal var fs_deadline: u64 = std.math.maxInt(u64);

fn pastDeadline() bool {
    return rdtsc() > fs_deadline;
}

fn fsCopyMain(op: FsOp, copy: usize, copies: usize, result: *f64) void {
    const start = now();
    fs_deadline = rdtsc() +| fs_limit_cycles;
    defer fs_deadline = std.math.maxInt(u64);
    const ops = op(copy, copies) orelse {
        result.* = -1;
        return;
    };
    result.* = @as(f64, @floatFromInt(now() - start)) / @as(f64, @floatFromInt(@max(ops, 1)));
}

fn ok(rc: usize) bool {
    return linux.errno(rc) == .SUCCESS;
}

/// `newfstatat` (links not followed): the size of what `path` (from the
/// directory `dir`) names, and its mode into `mode`; null if it fails.
fn fsStat(dir: i32, path: [*:0]const u8, mode: ?*u32) ?u64 {
    var st: [144]u8 align(8) = undefined; // x86_64's `struct stat`
    if (!ok(linux.syscall4(.newfstatat, @bitCast(@as(isize, dir)), @intFromPtr(path), @intFromPtr(&st), linux.AT.SYMLINK_NOFOLLOW))) return null;
    if (mode) |m| m.* = std.mem.readInt(u32, st[24..28], .little);
    return std.mem.readInt(u64, st[48..56], .little);
}

fn fsOpen(path: [*:0]const u8, flags: linux.O) ?i32 {
    const rc = linux.open(path, flags, 0o644);
    if (!ok(rc)) return null;
    return @intCast(rc);
}

fn writeAll(fd: i32, data: []const u8) bool {
    var done: usize = 0;
    while (done < data.len) {
        const n = linux.write(fd, data[done..].ptr, data.len - done);
        if (!ok(n) or n == 0) return false;
        done += n;
    }
    return true;
}

fn readFull(fd: i32, buf: []u8) bool {
    var done: usize = 0;
    while (done < buf.len) {
        const n = linux.read(fd, buf[done..].ptr, buf.len - done);
        if (!ok(n) or n == 0) return false;
        done += n;
    }
    return true;
}

/// The volume unmounted and mounted again: nothing of it cached.
fn remount() bool {
    if (!ok(linux.umount2(FS_MNT, 0))) return false;
    return ok(linux.mount(fs_volume.device, FS_MNT, fs_volume.fstype, if (fs_volume.writable) 0 else linux.MS.RDONLY, 0));
}

/// `path` a file of `size` bytes: made if it is not (on a volume that can
/// be written), and on the disk.
fn ensureFile(path: [*:0]const u8, size: u64) bool {
    if (fsStat(linux.AT.FDCWD, path, null) == size) return true;
    if (!fs_volume.writable) return false;
    const fd = fsOpen(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }) orelse return false;
    defer _ = linux.close(fd);
    var left = size;
    while (left > 0) {
        const n = @min(left, SEQ_CALL);
        if (!writeAll(fd, fs_bufs[0][0..n])) return false;
        left -= n;
    }
    return ok(linux.fsync(fd));
}

/// The first `len` bytes of `path` read, so that they are cached.
fn readPrefix(path: [*:0]const u8, len: u64) bool {
    const fd = fsOpen(path, .{ .ACCMODE = .RDONLY }) orelse return false;
    defer _ = linux.close(fd);
    var left = len;
    while (left > 0) {
        const n = @min(left, SEQ_CALL);
        if (!readFull(fd, fs_bufs[0][0..n])) return false;
        left -= n;
    }
    return true;
}

fn next64(state: *u64) u64 {
    state.* ^= state.* << 13;
    state.* ^= state.* >> 7;
    state.* ^= state.* << 17;
    return state.*;
}

fn seedFor(copy: usize) u64 {
    return (fs_seed ^ ((copy + 1) *% 0xBF58_476D_1CE4_E5B9)) | 1;
}

// Sequential.

fn prepSeqWrite(_: usize) bool {
    var buf: [128]u8 = undefined;
    for (0..FS_MAX_COPIES) |i| _ = linux.unlink(fsPath(&buf, "w{d}", .{i}));
    linux.sync();
    return true;
}

/// A file written whole (its share of `SEQ_BYTES`) in 64 KiB calls, and
/// `fsync`: per call, the `fsync` shared out (the 99th percentile is of
/// the writes alone).
fn opSeqWrite(copy: usize, copies: usize) ?u64 {
    var buf: [128]u8 = undefined;
    const fd = fsOpen(fsPath(&buf, "w{d}", .{copy}), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }) orelse return null;
    defer _ = linux.close(fd);
    const calls = SEQ_BYTES / copies / SEQ_CALL;
    for (0..calls) |_| {
        const t0 = rdtsc();
        if (linux.write(fd, &fs_bufs[copy], SEQ_CALL) != SEQ_CALL) return null;
        tailFrom(t0);
    }
    if (!ok(linux.fsync(fd))) return null;
    return calls;
}

fn prepSeqFiles(copies: usize) bool {
    var buf: [128]u8 = undefined;
    for (0..copies) |i| if (!ensureFile(fsPath(&buf, "seq{d}", .{i}), SEQ_BYTES)) return false;
    return true;
}

fn prepSeqCached(copies: usize) bool {
    if (!prepSeqFiles(copies)) return false;
    var buf: [128]u8 = undefined;
    for (0..copies) |i| if (!readPrefix(fsPath(&buf, "seq{d}", .{i}), SEQ_BYTES / copies)) return false;
    return true;
}

fn prepSeqCold(copies: usize) bool {
    return prepSeqFiles(copies) and remount();
}

/// A copy's share of `SEQ_BYTES` read from the start of its file in
/// 64 KiB calls.
fn opSeqRead(copy: usize, copies: usize) ?u64 {
    var buf: [128]u8 = undefined;
    const fd = fsOpen(fsPath(&buf, "seq{d}", .{copy}), .{ .ACCMODE = .RDONLY }) orelse return null;
    defer _ = linux.close(fd);
    const calls = SEQ_BYTES / copies / SEQ_CALL;
    for (0..calls) |k| {
        if (pastDeadline()) return k;
        const t0 = rdtsc();
        if (linux.read(fd, &fs_bufs[copy], SEQ_CALL) != SEQ_CALL) return null;
        tailFrom(t0);
    }
    return calls;
}

// Random, 4 KiB at a time.

fn prepRandFiles(copies: usize) bool {
    var buf: [128]u8 = undefined;
    for (0..copies) |i| if (!ensureFile(fsPath(&buf, "rnd{d}", .{i}), RAND_FILE)) return false;
    return true;
}

fn prepRandCached(copies: usize) bool {
    if (!prepRandFiles(copies)) return false;
    var buf: [128]u8 = undefined;
    for (0..copies) |i| if (!readPrefix(fsPath(&buf, "rnd{d}", .{i}), RAND_FILE)) return false;
    linux.sync();
    return true;
}

fn prepRandCold(copies: usize) bool {
    return prepRandFiles(copies) and remount();
}

fn randRead(copy: usize, comptime ops: u64) ?u64 {
    var buf: [128]u8 = undefined;
    const fd = fsOpen(fsPath(&buf, "rnd{d}", .{copy}), .{ .ACCMODE = .RDONLY }) orelse return null;
    defer _ = linux.close(fd);
    var state = seedFor(copy);
    for (0..ops) |k| {
        if (pastDeadline()) return k;
        const at: i64 = @intCast(next64(&state) % (RAND_FILE / RAND_IO) * RAND_IO);
        const t0 = rdtsc();
        if (linux.pread(fd, &fs_bufs[copy], RAND_IO, at) != RAND_IO) return null;
        tailFrom(t0);
    }
    return ops;
}

/// 4 KiB `pread`s at random places of the copy's file.
fn opRandRead(copy: usize, _: usize) ?u64 {
    return randRead(copy, RAND_OPS);
}

fn opRandReadCold(copy: usize, _: usize) ?u64 {
    return randRead(copy, RAND_COLD_OPS);
}

/// 4 KiB `pwrite`s over random blocks of the copy's file, then `fsync`:
/// per write, the `fsync` shared out (the 99th percentile is of the
/// writes alone).
fn randWrite(copy: usize, comptime ops: u64) ?u64 {
    var buf: [128]u8 = undefined;
    const fd = fsOpen(fsPath(&buf, "rnd{d}", .{copy}), .{ .ACCMODE = .WRONLY }) orelse return null;
    defer _ = linux.close(fd);
    var state = seedFor(copy);
    for (0..ops) |_| {
        const at: i64 = @intCast(next64(&state) % (RAND_FILE / RAND_IO) * RAND_IO);
        const t0 = rdtsc();
        if (linux.pwrite(fd, &fs_bufs[copy], RAND_IO, at) != RAND_IO) return null;
        tailFrom(t0);
    }
    if (!ok(linux.fsync(fd))) return null;
    return ops;
}

fn opRandWrite(copy: usize, _: usize) ?u64 {
    return randWrite(copy, RAND_OPS);
}

fn opRandWriteCold(copy: usize, _: usize) ?u64 {
    return randWrite(copy, RAND_COLD_OPS);
}

// The database's shape: small appends, each made durable.

fn prepAppend(copies: usize) bool {
    var buf: [128]u8 = undefined;
    for (0..FS_MAX_COPIES) |i| _ = linux.unlink(fsPath(&buf, "a{d}", .{i}));
    for (0..copies) |i| {
        const fd = fsOpen(fsPath(&buf, "a{d}", .{i}), .{ .ACCMODE = .WRONLY, .CREAT = true }) orelse return false;
        _ = linux.close(fd);
    }
    linux.sync();
    return true;
}

/// `APPEND_BYTES` appended and `fsync`ed, `APPEND_OPS` times.
fn opAppend(copy: usize, _: usize) ?u64 {
    var buf: [128]u8 = undefined;
    const fd = fsOpen(fsPath(&buf, "a{d}", .{copy}), .{ .ACCMODE = .WRONLY, .APPEND = true }) orelse return null;
    defer _ = linux.close(fd);
    for (0..APPEND_OPS) |_| {
        const t0 = rdtsc();
        if (linux.write(fd, &fs_bufs[copy], APPEND_BYTES) != APPEND_BYTES) return null;
        if (!ok(linux.fsync(fd))) return null;
        tailFrom(t0);
    }
    return APPEND_OPS;
}

// Many small files in one directory (one per copy).

/// The copy's directory emptied of what `opCreate` makes (and the names
/// `opRename` and `opLink` give its files), and there.
fn emptyCreateDir(copy: usize) bool {
    var buf: [128]u8 = undefined;
    for (0..CREATE_N) |j| {
        _ = linux.unlink(fsPath(&buf, "c{d}/C{d:0>7}", .{ copy, j }));
        _ = linux.unlink(fsPath(&buf, "c{d}/R{d:0>7}", .{ copy, j }));
        _ = linux.unlink(fsPath(&buf, "c{d}/L{d:0>7}", .{ copy, j }));
    }
    const rc = linux.mkdir(fsPath(&buf, "c{d}", .{copy}), 0o755);
    return ok(rc) or linux.errno(rc) == .EXIST;
}

fn prepCreate(copies: usize) bool {
    for (0..copies) |i| if (!emptyCreateDir(i)) return false;
    linux.sync();
    return true;
}

/// The files of `opCreate` there (made if they are not, untimed).
fn prepCreated(copies: usize) bool {
    var buf: [128]u8 = undefined;
    for (0..copies) |i| {
        if (fsStat(linux.AT.FDCWD, fsPath(&buf, "c{d}/C{d:0>7}", .{ i, CREATE_N - 1 }), null) != null) continue;
        if (!emptyCreateDir(i)) return false;
        if (opCreate(i, copies) == null) return false;
    }
    linux.sync();
    return true;
}

/// `CREATE_N` files made (`open` with `O_CREAT | O_EXCL`, 1 KiB written,
/// `close`), each timed alone for the percentile.
fn opCreate(copy: usize, _: usize) ?u64 {
    var buf: [128]u8 = undefined;
    for (0..CREATE_N) |j| {
        const path = fsPath(&buf, "c{d}/C{d:0>7}", .{ copy, j });
        const t0 = rdtsc();
        const fd = fsOpen(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }) orelse return null;
        const wrote = linux.write(fd, &fs_bufs[copy], CREATE_BYTES);
        _ = linux.close(fd);
        if (wrote != CREATE_BYTES) return null;
        tailFrom(t0);
    }
    return CREATE_N;
}

/// `stat` of each of them, in order.
fn opStat(copy: usize, _: usize) ?u64 {
    var buf: [128]u8 = undefined;
    for (0..CREATE_N) |j| {
        const path = fsPath(&buf, "c{d}/C{d:0>7}", .{ copy, j });
        const t0 = rdtsc();
        if (fsStat(linux.AT.FDCWD, path, null) != CREATE_BYTES) return null;
        tailFrom(t0);
    }
    return CREATE_N;
}

/// Each of them removed.
fn opUnlink(copy: usize, _: usize) ?u64 {
    var buf: [128]u8 = undefined;
    for (0..CREATE_N) |j| {
        const path = fsPath(&buf, "c{d}/C{d:0>7}", .{ copy, j });
        const t0 = rdtsc();
        if (!ok(linux.unlink(path))) return null;
        tailFrom(t0);
    }
    return CREATE_N;
}

/// The files of `opCreate` there by their own names, with none of the
/// names `opRename` gives them (given back, untimed).
fn prepRenamable(copies: usize) bool {
    var buf: [128]u8 = undefined;
    var to: [128]u8 = undefined;
    for (0..copies) |i| {
        if (fsStat(linux.AT.FDCWD, fsPath(&buf, "c{d}/R{d:0>7}", .{ i, CREATE_N - 1 }), null) == null) continue;
        for (0..CREATE_N) |j| {
            if (!ok(linux.rename(fsPath(&buf, "c{d}/R{d:0>7}", .{ i, j }), fsPath(&to, "c{d}/C{d:0>7}", .{ i, j })))) return false;
        }
    }
    return prepCreated(copies);
}

/// Each of them renamed to a name of its own in the same directory, as
/// `dpkg` puts each file it unpacked in its place.
fn opRename(copy: usize, _: usize) ?u64 {
    var buf: [128]u8 = undefined;
    var to: [128]u8 = undefined;
    for (0..CREATE_N) |j| {
        const from = fsPath(&buf, "c{d}/C{d:0>7}", .{ copy, j });
        const new = fsPath(&to, "c{d}/R{d:0>7}", .{ copy, j });
        const t0 = rdtsc();
        if (!ok(linux.rename(from, new))) return null;
        tailFrom(t0);
    }
    return CREATE_N;
}

/// The files of `opCreate` there, with none of the second names `opLink`
/// gives them (taken away, untimed).
fn prepLinkable(copies: usize) bool {
    if (!prepRenamable(copies)) return false;
    var buf: [128]u8 = undefined;
    for (0..copies) |i| {
        for (0..CREATE_N) |j| _ = linux.unlink(fsPath(&buf, "c{d}/L{d:0>7}", .{ i, j }));
    }
    linux.sync();
    return true;
}

/// Each of them given a second name in the same directory (`link`).
fn opLink(copy: usize, _: usize) ?u64 {
    var buf: [128]u8 = undefined;
    var to: [128]u8 = undefined;
    for (0..CREATE_N) |j| {
        const from = fsPath(&buf, "c{d}/C{d:0>7}", .{ copy, j });
        const new = fsPath(&to, "c{d}/L{d:0>7}", .{ copy, j });
        const t0 = rdtsc();
        if (!ok(linux.link(from, new))) return null;
        tailFrom(t0);
    }
    return CREATE_N;
}

// A large directory.

fn prepBig(_: usize) bool {
    var buf: [128]u8 = undefined;
    if (fsStat(linux.AT.FDCWD, fsPath(&buf, "big/B{d:0>7}", .{BIG_N - 1}), null) != null) return true;
    if (!fs_volume.writable) return false;
    const rc = linux.mkdir(fsPath(&buf, "big", .{}), 0o755);
    if (!ok(rc) and linux.errno(rc) != .EXIST) return false;
    for (0..BIG_N) |j| {
        const fd = fsOpen(fsPath(&buf, "big/B{d:0>7}", .{j}), .{ .ACCMODE = .WRONLY, .CREAT = true }) orelse return false;
        _ = linux.close(fd);
    }
    linux.sync();
    return true;
}

fn prepBigCold(copies: usize) bool {
    return prepBig(copies) and remount();
}

fn lookup(copy: usize, comptime ops: u64) ?u64 {
    var buf: [128]u8 = undefined;
    var state = seedFor(copy);
    for (0..ops) |k| {
        if (pastDeadline()) return k;
        const path = fsPath(&buf, "big/B{d:0>7}", .{next64(&state) % BIG_N});
        const t0 = rdtsc();
        if (fsStat(linux.AT.FDCWD, path, null) == null) return null;
        tailFrom(t0);
    }
    return ops;
}

/// `stat` of names taken at random from the `BIG_N` of one directory.
fn opLookup(copy: usize, _: usize) ?u64 {
    return lookup(copy, LOOKUP_OPS);
}

fn opLookupCold(copy: usize, _: usize) ?u64 {
    return lookup(copy, LOOKUP_COLD_OPS);
}

/// `readlinkat` of names taken at random from the `BIG_N`, as `lookup`
/// takes them: regular files, so each call walks the path and is refused
/// with EINVAL. The walk alone, without what `stat` copies out.
fn opReadlink(copy: usize, _: usize) ?u64 {
    var buf: [128]u8 = undefined;
    var target: [64]u8 = undefined;
    var state = seedFor(copy);
    for (0..LOOKUP_OPS) |k| {
        if (pastDeadline()) return k;
        const path = fsPath(&buf, "big/B{d:0>7}", .{next64(&state) % BIG_N});
        const t0 = rdtsc();
        const rc = linux.readlinkat(linux.AT.FDCWD, path, &target, target.len);
        tailFrom(t0);
        if (linux.errno(rc) != .INVAL) return null;
    }
    return LOOKUP_OPS;
}

/// `fstat` of one open file of the `BIG_N`: `stat` without the walk.
fn opFstat(copy: usize, _: usize) ?u64 {
    var buf: [128]u8 = undefined;
    const fd = fsOpen(fsPath(&buf, "big/B{d:0>7}", .{copy}), .{ .ACCMODE = .RDONLY }) orelse return null;
    defer _ = linux.close(fd);
    var st: [144]u8 align(8) = undefined;
    for (0..LOOKUP_OPS) |_| {
        const t0 = rdtsc();
        if (!ok(linux.syscall2(.fstat, @intCast(fd), @intFromPtr(&st)))) return null;
        tailFrom(t0);
    }
    return LOOKUP_OPS;
}

/// `stat` of names that are not in the directory of the `BIG_N`, taken at
/// random from as many: each refused with ENOENT.
fn opStatNoent(copy: usize, _: usize) ?u64 {
    var buf: [128]u8 = undefined;
    var st: [144]u8 align(8) = undefined;
    var state = seedFor(copy);
    for (0..LOOKUP_OPS) |k| {
        if (pastDeadline()) return k;
        const path = fsPath(&buf, "big/N{d:0>7}", .{next64(&state) % BIG_N});
        const t0 = rdtsc();
        const rc = linux.syscall4(.newfstatat, @bitCast(@as(isize, linux.AT.FDCWD)), @intFromPtr(path), @intFromPtr(&st), linux.AT.SYMLINK_NOFOLLOW);
        tailFrom(t0);
        if (linux.errno(rc) != .NOENT) return null;
    }
    return LOOKUP_OPS;
}

// A tree walked.

fn prepTree(_: usize) bool {
    var buf: [128]u8 = undefined;
    if (fsStat(linux.AT.FDCWD, fsPath(&buf, "tree/D{d:0>2}/E{d:0>2}/F{d:0>2}", .{ TREE_FAN - 1, TREE_FAN - 1, TREE_FAN - 1 }), null) != null) return true;
    if (!fs_volume.writable) return false;
    _ = linux.mkdir(fsPath(&buf, "tree", .{}), 0o755);
    for (0..TREE_FAN) |a| {
        _ = linux.mkdir(fsPath(&buf, "tree/D{d:0>2}", .{a}), 0o755);
        for (0..TREE_FAN) |b| {
            _ = linux.mkdir(fsPath(&buf, "tree/D{d:0>2}/E{d:0>2}", .{ a, b }), 0o755);
            for (0..TREE_FAN) |c| {
                const fd = fsOpen(fsPath(&buf, "tree/D{d:0>2}/E{d:0>2}/F{d:0>2}", .{ a, b, c }), .{ .ACCMODE = .WRONLY, .CREAT = true }) orelse return false;
                _ = linux.close(fd);
            }
        }
    }
    linux.sync();
    return true;
}

fn prepTreeCold(copies: usize) bool {
    return prepTree(copies) and remount();
}

/// The entries below the directory `fd`, each `stat`ed (`getdents64`,
/// then `newfstatat` of each name), into directories too; null on failure.
/// Cut short at the deadline.
fn walk(fd: i32, depth: usize) ?u64 {
    var dents: [4096]u8 align(8) = undefined;
    var count: u64 = 0;
    while (true) {
        const got = linux.getdents64(fd, &dents, dents.len);
        if (!ok(got)) return null;
        if (got == 0) return count;
        var at: usize = 0;
        while (at < got) {
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            const name: [*:0]const u8 = @ptrCast(&dents[at + 19]);
            at += reclen;
            const n = std.mem.span(name);
            if (std.mem.eql(u8, n, ".") or std.mem.eql(u8, n, "..")) continue;
            var mode: u32 = 0;
            _ = fsStat(fd, name, &mode) orelse return null;
            count += 1;
            if (pastDeadline()) return count;
            if (mode & 0o170000 == 0o040000 and depth < 8) {
                const rc = linux.openat(fd, name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
                if (!ok(rc)) return null;
                const sub: i32 = @intCast(rc);
                defer _ = linux.close(sub);
                count += walk(sub, depth + 1) orelse return null;
            }
        }
    }
}

/// The whole tree walked: per entry.
fn opWalk(_: usize, _: usize) ?u64 {
    const fd = fsOpen(FS_DIR ++ "/tree", .{ .ACCMODE = .RDONLY, .DIRECTORY = true }) orelse return null;
    defer _ = linux.close(fd);
    const n = walk(fd, 0) orelse return null;
    const all = TREE_FAN + TREE_FAN * TREE_FAN + TREE_FAN * TREE_FAN * TREE_FAN;
    if (n > all or (n < all and !pastDeadline())) return null;
    return n;
}

/// `stat("../x")` from an open directory of the tree, the names next to
/// it in turn: a path that leaves the directory it is given from by
/// `..`, and is walked from the directory above.
fn opStatUp(_: usize, _: usize) ?u64 {
    const fd = fsOpen(FS_DIR ++ "/tree/D00/E00", .{ .ACCMODE = .RDONLY, .DIRECTORY = true }) orelse return null;
    defer _ = linux.close(fd);
    var buf: [16]u8 = undefined;
    var ops: u64 = 0;
    while (ops < LOOKUP_OPS) : (ops += 1) {
        const path = (std.mem.printSentinel(&buf, "../E{d:0>2}", .{ops % TREE_FAN}, 0) catch unreachable).ptr;
        const t0 = rdtsc();
        _ = fsStat(fd, path, null) orelse return null;
        tailFrom(t0);
        if (ops % 256 == 255 and pastDeadline()) return ops + 1;
    }
    return ops;
}

/// `stat("x")` of the names in the working directory, a directory of
/// the tree, in turn: a path walked by its text from the working
/// directory. With several copies the threads have the one working
/// directory (it is left there: the caller goes back to the root).
fn opStatCwd(_: usize, _: usize) ?u64 {
    var dir_buf: [128]u8 = undefined;
    if (!ok(linux.chdir(fsPath(&dir_buf, "tree/D00/E00", .{})))) return null;
    var buf: [16]u8 = undefined;
    var ops: u64 = 0;
    while (ops < LOOKUP_OPS) : (ops += 1) {
        const path = (std.mem.printSentinel(&buf, "F{d:0>2}", .{ops % TREE_FAN}, 0) catch unreachable).ptr;
        const t0 = rdtsc();
        _ = fsStat(linux.AT.FDCWD, path, null) orelse return null;
        tailFrom(t0);
        if (ops % 256 == 255 and pastDeadline()) return ops + 1;
    }
    return ops;
}

/// The names of the storage benchmarks, without the volume's label.
const fs_names = [_][]const u8{
    "seq_write", "seq_read",   "seq_read_cold", "rand_read",   "rand_read_cold", "rand_write",     "rand_write_cold", "fsync_append",
    "create",    "stat",       "unlink",        "lookup",      "lookup_cold",    "tree_walk_cold", "tree_walk",       "rename",
    "link",      "ls_bin",     "ls_lib",        "ls_bin_cold", "ls_lib_cold",    "stat_up",        "stat_cwd",        "readlink",
    "fstat",     "stat_noent",
};

/// Whether any benchmark of `label` is selected.
fn fsSelected(label: []const u8) bool {
    for (fs_names) |what| {
        var buf: [64]u8 = undefined;
        if (selected(std.fmt.bufPrint(&buf, "{s}_{s}", .{ label, what }) catch continue)) return true;
    }
    return false;
}

/// The copy counts measured: 1, 2, 4, as far as the CPUs go.
fn fsCopies(cpus: usize, i: usize) ?usize {
    const c = @as(usize, 1) << @intCast(i);
    return if (c <= @min(cpus, FS_MAX_COPIES)) c else null;
}

/// Before the first storage benchmark, once: the disk there (Linux's
/// modules), the buffers filled, the mount point, and the TSC's rate for
/// the deadline (`fs_limit_cycles`).
var storage_ready = false;
fn storageReady() void {
    if (storage_ready) return;
    storage_ready = true;
    if (linux.getpid() == 1) linuxStorage();
    for (&fs_bufs) |*b| {
        for (b, 0..) |*x, i| x.* = @truncate(i *% 131 +% 7);
    }
    _ = linux.mkdir(FS_MNT, 0o755);
    const n0 = now();
    const c0 = rdtsc();
    const pause: linux.timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
    _ = linux.nanosleep(&pause, null);
    fs_limit_cycles = @intFromFloat(@as(f64, FS_LIMIT_NS) * @as(f64, @floatFromInt(rdtsc() - c0)) / @as(f64, @floatFromInt(now() - n0)));
}

/// Mount each volume this kernel has a filesystem for, measure it, and
/// unmount it.
fn runStorage(cpus: usize) void {
    var any = false;
    for (fs_volumes) |v| any = any or fsSelected(v.label);
    if (!any) return;
    storageReady();
    for (&fs_volumes) |*v| {
        if (!fsSelected(v.label)) continue;
        const rc = linux.mount(v.device, FS_MNT, v.fstype, if (v.writable) 0 else linux.MS.RDONLY, 0);
        if (!ok(rc)) {
            // ENODEV: the other kernel's filesystem.
            if (linux.errno(rc) != .NODEV) print("bench,note,{s} on {s} not mounted (errno {d})\n", .{ std.mem.span(v.fstype), std.mem.span(v.device), @backingInt(linux.errno(rc)) });
            continue;
        }
        print("bench,note,storage: {s} is {s} on {s}\n", .{ v.label, std.mem.span(v.fstype), std.mem.span(v.device) });
        fs_volume = v;
        if (v.writable) _ = linux.mkdir(FS_DIR, 0o755);
        storageSet(cpus);
        if (!ok(linux.umount2(FS_MNT, 0))) print("bench,error,{s}: not unmounted\n", .{std.mem.span(v.fstype)});
    }
}

fn storageSet(cpus: usize) void {
    const w = fs_volume.writable;
    var i: usize = 0;
    while (fsCopies(cpus, i)) |c| : (i += 1) {
        if (w) fsBench("seq_write", c, prepSeqWrite, opSeqWrite);
        fsBench("seq_read", c, prepSeqCached, opSeqRead);
        fsBench("seq_read_cold", c, prepSeqCold, opSeqRead);
    }
    i = 0;
    while (fsCopies(cpus, i)) |c| : (i += 1) {
        fsBench("rand_read", c, prepRandCached, opRandRead);
        fsBench("rand_read_cold", c, prepRandCold, opRandReadCold);
        if (w) fsBench("rand_write", c, prepRandCached, opRandWrite);
    }
    if (w) fsBench("rand_write_cold", 1, prepRandCold, opRandWriteCold);
    if (w) {
        i = 0;
        while (fsCopies(cpus, i)) |c| : (i += 1) fsBench("fsync_append", c, prepAppend, opAppend);
        i = 0;
        while (fsCopies(cpus, i)) |c| : (i += 1) {
            fsBench("create", c, prepCreate, opCreate);
            fsBench("stat", c, prepCreated, opStat);
            fsBench("unlink", c, prepCreated, opUnlink);
            // (FAT32 has no second names.)
            if (!std.mem.eql(u8, fs_volume.label, "vfat")) {
                fsBench("rename", c, prepRenamable, opRename);
                fsBench("link", c, prepLinkable, opLink);
            }
        }
    }
    i = 0;
    while (fsCopies(cpus, i)) |c| : (i += 1) fsBench("lookup", c, prepBig, opLookup);
    fsBench("lookup_cold", 1, prepBigCold, opLookupCold);
    probes();
    fsBench("tree_walk_cold", 1, prepTreeCold, opWalk);
    fsBench("tree_walk", 1, prepTree, opWalk);
    fsBench("stat_up", 1, prepTree, opStatUp);
    i = 0;
    while (fsCopies(cpus, i)) |c| : (i += 1) fsBench("stat_cwd", c, prepTree, opStatCwd);
    _ = linux.chdir("/");
}

/// The parts of a `stat` of the large directory, one copy each: the walk
/// alone (`readlink`), the inode's answer alone (`fstat`), and a name that
/// is not there (`stat_noent`).
fn probes() void {
    probe_warm = false;
    fsBench("readlink", 1, prepProbe, opReadlink);
    fsBench("fstat", 1, prepProbe, opFstat);
    fsBench("stat_noent", 1, prepProbe, opStatNoent);
}

/// Whether the names the probes ask for were all asked for once since
/// the volume was mounted.
var probe_warm = false;

/// The large directory there, and each of its names and each name the
/// probes look for and do not find asked for once, untimed: so the
/// probes measure cached names, as `stat` does, not the first lookups
/// after `lookup_cold` mounted the volume again.
fn prepProbe(copies: usize) bool {
    if (!prepBig(copies)) return false;
    if (probe_warm) return true;
    var buf: [128]u8 = undefined;
    for (0..BIG_N) |j| {
        _ = fsStat(linux.AT.FDCWD, fsPath(&buf, "big/B{d:0>7}", .{j}), null);
        _ = fsStat(linux.AT.FDCWD, fsPath(&buf, "big/N{d:0>7}", .{j}), null);
    }
    probe_warm = true;
    return true;
}

// An overlay: a writable filesystem laid over a read-only one.

/// What `overlay_*` measures: the EROFS volume's tree with a directory of
/// the system's own filesystem laid over it, empty at first, as an
/// installed system's root is (MyOS: its state volume's tree over the
/// image; Linux: overlayfs with an ext4 upper directory). Names of the
/// lower layer looked up by absolute paths and by paths from open
/// directories (`lookup`, `tree_walk`: the 10,000 names and the tree the
/// EROFS volume holds), and files made, looked at and removed on the
/// upper one through it (`create`, `stat`, `unlink`, `rename`, `link`).
const overlay_volume: Volume = .{ .label = "overlay", .device = "overlay", .fstype = "overlay", .writable = true };
const OVERLAY_LOWER = "/lower";
const OVERLAY_UPPER = "/upper";
/// The kernel laid the overlay at `FS_MNT` before this run (MyOS's
/// `mount` makes none: the test kernel's "bench" scenario does, and runs
/// the program a second time for it).
var overlay_given = false;

/// Linux's overlayfs at `FS_MNT`: the EROFS volume below, a new directory
/// of the ext4 volume above.
fn overlayMount() bool {
    _ = linux.mkdir(OVERLAY_LOWER, 0o755);
    _ = linux.mkdir(OVERLAY_UPPER, 0o755);
    const e = linux.errno(loadModule("/modules/overlay.ko.zst", ""));
    if (e != .SUCCESS and e != .EXIST and e != .NOENT) print("bench,note,overlay.ko not loaded (errno {d})\n", .{@backingInt(e)});
    if (!ok(linux.mount("/dev/nvme0n1p4", OVERLAY_LOWER, "erofs", linux.MS.RDONLY, 0))) return false;
    if (!ok(linux.mount("/dev/nvme0n1p2", OVERLAY_UPPER, "ext4", 0, 0))) return false;
    _ = linux.mkdir(OVERLAY_UPPER ++ "/up", 0o755);
    _ = linux.mkdir(OVERLAY_UPPER ++ "/work", 0o755);
    const options = "lowerdir=" ++ OVERLAY_LOWER ++ ",upperdir=" ++ OVERLAY_UPPER ++ "/up,workdir=" ++ OVERLAY_UPPER ++ "/work";
    return ok(linux.mount("overlay", FS_MNT, "overlay", 0, @intFromPtr(options)));
}

fn runOverlay(cpus: usize) void {
    if (!fsSelected(overlay_volume.label)) return;
    const mine = linux.getpid() == 1;
    if (!mine and !overlay_given) return;
    storageReady();
    if (mine and !overlayMount()) return print("bench,note,overlay not mounted\n", .{});
    print("bench,note,storage: overlay is a directory of the native filesystem over erofs\n", .{});
    fs_volume = &overlay_volume;
    var i: usize = 0;
    while (fsCopies(cpus, i)) |c| : (i += 1) {
        fsBench("create", c, prepCreate, opCreate);
        fsBench("stat", c, prepCreated, opStat);
        fsBench("unlink", c, prepCreated, opUnlink);
        fsBench("rename", c, prepRenamable, opRename);
        fsBench("link", c, prepLinkable, opLink);
    }
    i = 0;
    while (fsCopies(cpus, i)) |c| : (i += 1) fsBench("lookup", c, prepBig, opLookup);
    probes();
    fsBench("tree_walk", 1, prepTree, opWalk);
    i = 0;
    while (fsCopies(cpus, i)) |c| : (i += 1) fsBench("stat_cwd", c, prepTree, opStatCwd);
    _ = linux.chdir("/");
    i = 0;
    while (fsCopies(cpus, i)) |c| : (i += 1) {
        fsBench("ls_bin", c, prepLsBin, opLsBin);
        fsBench("ls_lib", c, prepLsLib, opLsLib);
    }
    // (MyOS's from the disk: `runOverlayCold`, a laying afresh each.)
    if (!mine) return;
    fsBench("ls_bin_cold", 1, prepLsBinCold, opLsBinCold);
    fsBench("ls_lib_cold", 1, prepLsLibCold, opLsLibCold);
    _ = linux.umount2(FS_MNT, 0);
    _ = linux.umount2(OVERLAY_UPPER, 0);
    _ = linux.umount2(OVERLAY_LOWER, 0);
}

// `ls -l` of a userland's directories, through the overlay.

/// A directory `ls_bin` or `ls_lib` lists: made on the top through the
/// overlay, in a directory the EROFS volume has too with names of its own
/// (`run.sh`), some of them the top's as well; so it is merged over the
/// two, as a userland's `/usr/bin` is over the image's. Its shape is
/// Debian 13's as the seed has it (`tools/seed`): `/usr/bin` 227 files,
/// a second name of one of them and 20 symbolic links;
/// `/usr/lib/x86_64-linux-gnu` 62 files, 38 links and 5 directories. The
/// image's own: 29 names in `/usr/bin` and 18 in the other, 20 and 10 of
/// them the top's too (`run.sh` makes them).
const LsDir = struct {
    path: [*:0]const u8,
    files: usize,
    /// Second names of the first files (`h0000`, ...).
    hard: usize,
    /// Symbolic links to the files (`l0000`, ...).
    links: usize,
    dirs: usize,
    /// Names the lower layer alone has.
    lower_only: usize,

    fn entries(d: LsDir) u64 {
        return d.files + d.hard + d.links + d.dirs + d.lower_only;
    }
};
const ls_bin: LsDir = .{ .path = FS_DIR ++ "/deb/bin", .files = 227, .hard = 1, .links = 20, .dirs = 0, .lower_only = 9 };
const ls_lib: LsDir = .{ .path = FS_DIR ++ "/deb/lib", .files = 62, .hard = 0, .links = 38, .dirs = 5, .lower_only = 8 };
/// Listings a run makes of a directory cached (one from the disk).
const LS_ROUNDS = 40;

/// The directory's names on the top (made if they are not, untimed);
/// the names the lower layer has too become the top's (a file opened to
/// be written over: a copy of its metadata).
fn prepLs(d: *const LsDir) bool {
    var buf: [128]u8 = undefined;
    var to: [128]u8 = undefined;
    const p = std.mem.span(d.path);
    const last = std.fmt.bufPrintSentinel(&buf, "{s}/l{d:0>4}", .{ p, d.links - 1 }, 0) catch return false;
    if (fsStat(linux.AT.FDCWD, last.ptr, null) != null) return true;
    for (0..d.files) |j| {
        const f = std.fmt.bufPrintSentinel(&buf, "{s}/f{d:0>4}", .{ p, j }, 0) catch return false;
        const fd = fsOpen(f.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }) orelse return false;
        _ = linux.close(fd);
    }
    for (0..d.hard) |j| {
        const f = std.fmt.bufPrintSentinel(&buf, "{s}/f{d:0>4}", .{ p, j }, 0) catch return false;
        const h = std.fmt.bufPrintSentinel(&to, "{s}/h{d:0>4}", .{ p, j }, 0) catch return false;
        if (!ok(linux.link(f.ptr, h.ptr))) return false;
    }
    for (0..d.dirs) |j| {
        const n = std.fmt.bufPrintSentinel(&buf, "{s}/d{d:0>4}", .{ p, j }, 0) catch return false;
        if (!ok(linux.mkdir(n.ptr, 0o755))) return false;
    }
    for (0..d.links) |j| {
        const target = std.fmt.bufPrintSentinel(&to, "f{d:0>4}", .{j % d.files}, 0) catch return false;
        const l = std.fmt.bufPrintSentinel(&buf, "{s}/l{d:0>4}", .{ p, j }, 0) catch return false;
        if (!ok(linux.symlink(target.ptr, l.ptr))) return false;
    }
    linux.sync();
    return true;
}

fn prepLsBin(_: usize) bool {
    return prepLs(&ls_bin);
}

fn prepLsLib(_: usize) bool {
    return prepLs(&ls_lib);
}

fn prepLsBinCold(_: usize) bool {
    return prepLs(&ls_bin) and overlayRemount();
}

fn prepLsLibCold(_: usize) bool {
    return prepLs(&ls_lib) and overlayRemount();
}

/// What `ls -l` asks of the kernel for a directory: its entries
/// (`getdents64`, in a buffer of 32 KiB as the C library's `readdir`),
/// each `lstat`ed, and a symbolic link's target read. The entries listed,
/// or null on failure or if they are not the directory's.
fn lsOnce(d: *const LsDir) ?u64 {
    const fd = fsOpen(d.path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }) orelse return null;
    defer _ = linux.close(fd);
    var dents: [32768]u8 align(8) = undefined;
    var target: [256]u8 = undefined;
    var count: u64 = 0;
    while (true) {
        const got = linux.getdents64(fd, &dents, dents.len);
        if (!ok(got)) return null;
        if (got == 0) break;
        var at: usize = 0;
        while (at < got) {
            const reclen = std.mem.readInt(u16, dents[at + 16 ..][0..2], .little);
            const name: [*:0]const u8 = @ptrCast(&dents[at + 19]);
            at += reclen;
            const n = std.mem.span(name);
            if (std.mem.eql(u8, n, ".") or std.mem.eql(u8, n, "..")) continue;
            var mode: u32 = 0;
            _ = fsStat(fd, name, &mode) orelse return null;
            if (mode & 0o170000 == 0o120000 and !ok(linux.readlinkat(fd, name, &target, target.len))) return null;
            count += 1;
        }
    }
    return if (count == d.entries()) count else null;
}

/// `LS_ROUNDS` listings: per entry.
fn lsRounds(d: *const LsDir) ?u64 {
    var all: u64 = 0;
    for (0..LS_ROUNDS) |_| all += lsOnce(d) orelse return null;
    return all;
}

fn opLsBin(_: usize, _: usize) ?u64 {
    return lsRounds(&ls_bin);
}

fn opLsLib(_: usize, _: usize) ?u64 {
    return lsRounds(&ls_lib);
}

fn opLsBinCold(_: usize, _: usize) ?u64 {
    return lsOnce(&ls_bin);
}

fn opLsLibCold(_: usize, _: usize) ?u64 {
    return lsOnce(&ls_lib);
}

/// Linux's overlay and its two volumes unmounted and mounted again:
/// nothing of them cached.
fn overlayRemount() bool {
    if (!ok(linux.umount2(FS_MNT, 0))) return false;
    if (!ok(linux.umount2(OVERLAY_UPPER, 0))) return false;
    if (!ok(linux.umount2(OVERLAY_LOWER, 0))) return false;
    return overlayMount();
}

/// The listings from the disk through MyOS's overlay, which a program
/// cannot mount again: one run a start of this program, which says with
/// `COLD_AGAIN` that the kernel is to lay the overlay afresh, from
/// unmounted volumes, and start it once more (the test kernel's "bench"
/// scenario). Where it is, and the runs so far, are kept in
/// `COLD_STATE` between the starts. The exit status.
const COLD_AGAIN = 3;
const COLD_STATE = "/tmp/bench-cold";
const ColdState = extern struct { case: u64 = 0, run: u64 = 0, samples: [RUNS + 1]f64 = undefined };
const cold_cases = [_]struct { what: []const u8, d: *const LsDir, op: FsOp }{
    .{ .what = "ls_bin_cold", .d = &ls_bin, .op = opLsBinCold },
    .{ .what = "ls_lib_cold", .d = &ls_lib, .op = opLsLibCold },
};

fn runOverlayCold() u8 {
    fs_volume = &overlay_volume;
    storageReady();
    var s: ColdState = .{};
    const in = linux.open(COLD_STATE, .{ .ACCMODE = .RDONLY }, 0);
    if (ok(in)) {
        const fd: i32 = @intCast(in);
        if (!readFull(fd, std.mem.asBytes(&s))) s = .{};
        _ = linux.close(fd);
    }
    var name_buf: [64]u8 = undefined;
    while (s.case < cold_cases.len) : (s.case += 1) {
        const name = std.fmt.bufPrint(&name_buf, "overlay_{s}", .{cold_cases[s.case].what}) catch unreachable;
        if (selected(name)) break;
    }
    if (s.case == cold_cases.len) {
        _ = linux.unlink(COLD_STATE);
        return 0;
    }
    const c = cold_cases[s.case];
    const name = std.fmt.bufPrint(&name_buf, "overlay_{s}", .{c.what}) catch unreachable;
    // (The first run, as `fsBench`'s, is not counted: made here if the
    // tree was not there.)
    if (s.run == 0 and !prepLs(c.d)) {
        print("bench,error,{s} with 1: preparing failed\n", .{name});
        return 1;
    }
    const per_op = fsTimed(c.op, 1);
    if (per_op < 0) {
        print("bench,error,{s} with 1: an operation failed\n", .{name});
        return 1;
    }
    s.samples[s.run] = per_op;
    s.run += 1;
    if (s.run == RUNS + 1) {
        report(name, 1, s.samples[1..], null);
        s.case += 1;
        s.run = 0;
    }
    const out = fsOpen(COLD_STATE, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }) orelse return 1;
    defer _ = linux.close(out);
    if (!writeAll(out, std.mem.asBytes(&s))) return 1;
    return COLD_AGAIN;
}

/// As process 1 of a Linux guest: the NVMe driver and the filesystems
/// that are modules of the host's kernel (`run.sh` puts them in the
/// image's `/modules`; ext4 is built in), loaded in the order they
/// depend on each other, and the disk's partitions waited for.
fn linuxStorage() void {
    const modules = [_][*:0]const u8{
        "/modules/nvme-keyring.ko.zst", "/modules/nvme-auth.ko.zst", "/modules/nvme-core.ko.zst", "/modules/nvme.ko.zst",
        "/modules/fat.ko.zst",          "/modules/vfat.ko.zst",      "/modules/erofs.ko.zst",
    };
    for (modules) |m| {
        const e = linux.errno(loadModule(m, ""));
        if (e != .SUCCESS and e != .EXIST) print("bench,note,{s} not loaded (errno {d})\n", .{ std.mem.span(m), @backingInt(e) });
    }
    const deadline = now() + 20 * std.time.ns_per_s;
    while (now() < deadline) {
        if (ok(linux.access("/dev/nvme0n1p4", 0))) return;
        const pause: linux.timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
        _ = linux.nanosleep(&pause, null);
    }
    print("bench,note,no /dev/nvme0n1p4 after 20 s: no disk to measure\n", .{});
}
