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
//! Then, where the machine has a network card and the host a peer
//! (`tools/net-peer`, whose port is the second argument: MyOS's run only,
//! the Linux guest has no card), receiving from the host (`tcp_rx_host`):
//! nanoseconds per 64 KiB the peer sends on one connection, every frame
//! through the card's receive queue.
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

// ---------------------------------------------------------------------------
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

// ---------------------------------------------------------------------------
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
/// argument (`run.sh --only`), to profile one alone.
var only: ?[]const u8 = null;

fn selected(name: []const u8) bool {
    const want = only orelse return true;
    return std.mem.indexOf(u8, name, want) != null;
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

// ---------------------------------------------------------------------------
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

/// Two threads handing a turn back and forth through a futex: a wake-up
/// and a switch between threads of one address space, each way.
var futex_word: std.atomic.Value(u32) = .init(0);
var futex_rounds: u64 = 0;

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
    for (0..futex_rounds) |_| {
        futexWait(0); // until it is this thread's turn (1)
        futexSet(0);
    }
}

fn opFutexPingPong(n: u64) bool {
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

// ---------------------------------------------------------------------------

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
    const path = "/cpuidle-haltpoll.ko.zst";
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(fd) != .SUCCESS) {
        print("bench,note,no cpuidle-haltpoll module: Linux halts its idle CPUs without polling\n", .{});
        return;
    }
    defer _ = linux.close(@intCast(fd));
    const MODULE_INIT_COMPRESSED_FILE = 4;
    // force=1: without it the driver loads only where the host says the
    // CPUs are dedicated to the guest (KVM_HINTS_REALTIME), which QEMU
    // does not say by default.
    const rc = linux.syscall3(.finit_module, fd, @intFromPtr("force=1"), MODULE_INIT_COMPRESSED_FILE);
    if (linux.errno(rc) == .SUCCESS) {
        print("bench,note,cpuidle-haltpoll loaded: Linux polls before halting, as MyOS does\n", .{});
    } else {
        print("bench,note,cpuidle-haltpoll not loaded (errno {d})\n", .{@backingInt(linux.errno(rc))});
    }
}

pub fn main(init: std.process.Init.Minimal) void {
    if (linux.getpid() == 1) becomeConsole();
    const args = init.args.vector;
    if (args.len > 1 and std.mem.span(args[1]).len > 0) only = std.mem.span(args[1]);
    if (args.len > 2) host_port = std.fmt.parseInt(u16, std.mem.span(args[2]), 10) catch 0;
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
    runHostReceive();
    if (selected("dotnet")) runDotnet();
    // MyOS's counters, where there are any (Linux has no such files): where
    // the time of this run went.
    dumpFile("/proc/lockstat");
    dumpFile("/proc/syscalls");
    dumpFile("/proc/profile");
    print("BENCH_DONE\n", .{});
    exit(0);
}

// ---------------------------------------------------------------------------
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

// ---------------------------------------------------------------------------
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

// ---------------------------------------------------------------------------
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
